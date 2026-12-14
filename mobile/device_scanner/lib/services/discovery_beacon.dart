import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'multicast_lock.dart';
import 'net_config.dart';
import 'net_util.dart';

/// Peer discovery for "send to a nearby device" without typing URLs.
///
/// Two complementary mechanisms, so one blocked path doesn't leave the list
/// empty:
///
///  1. **UDP broadcast beacons** (pure dart:io, no Bonjour/Avahi) to
///     255.255.255.255 *and* each interface's real subnet broadcast address.
///  2. **Unicast sweep**: many home routers, mesh systems and "client/AP
///     isolation" settings silently drop broadcast between Wi-Fi clients while
///     still forwarding ordinary unicast. So listeners also probe every host on
///     the subnet with `GET /devscan.json` on the app's well-known ports, which
///     every sharing/drop-box server answers (no token needed for that path).
///
/// Plus [ShareDiscovery.probe] for a typed-in address, when all else fails.
const int kDiscoveryPort = 50808;
const String _magic = 'DEVSCAN1';

/// Ports the sharing (8080) and drop-box (8081) servers try first. The sweep
/// probes these; a server that fell back to a random port is still found by
/// broadcast or by typing ip:port.
const List<int> kServicePorts = [8080, 8081];

/// Best-effort friendly name for this device.
String deviceName() {
  var n = '';
  try {
    n = Platform.localHostname.trim();
  } catch (_) {}
  if (n.isEmpty || n.toLowerCase() == 'localhost') {
    final os = Platform.isAndroid
        ? 'Android'
        : Platform.isWindows
            ? 'Windows'
            : Platform.isMacOS
                ? 'Mac'
                : Platform.isLinux
                    ? 'Linux'
                    : 'Unknown';
    n = '$os device';
  }
  return n;
}

/// A sharing device seen on the network.
class ShareInfo {
  ShareInfo({
    required this.name,
    required this.ip,
    required this.port,
    required this.token,
    required this.files,
    required this.size,
    required this.lastSeen,
    this.role = 'share',
    this.ttlSeconds = 7,
  });

  final String name;
  final String ip;
  final int port;
  final String token;
  final int files;
  final int size;
  final String role; // 'share' (serves files) or 'dropbox' (accepts uploads)
  DateTime lastSeen;

  /// How long this entry stays listed without being seen again. Broadcast
  /// beacons repeat every 2 s; swept/manual entries are refreshed less often.
  int ttlSeconds;

  String get key => '$ip:$port';
  String get baseUrl => 'http://$ip:$port/$token';

  static ShareInfo? fromJson(Map<String, dynamic> j, String ip,
      {int? port, int ttlSeconds = 7}) {
    if (j['magic'] != _magic) return null;
    final p = (j['port'] as num?)?.toInt() ?? port;
    if (p == null || j['token'] == null) return null;
    return ShareInfo(
      name: (j['name'] ?? 'Device').toString(),
      ip: ip,
      port: p,
      token: j['token'].toString(),
      files: (j['files'] as num?)?.toInt() ?? 0,
      size: (j['size'] as num?)?.toInt() ?? 0,
      role: (j['role'] ?? 'share').toString(),
      lastSeen: DateTime.now(),
      ttlSeconds: ttlSeconds,
    );
  }
}

/// Directed broadcast addresses for every private IPv4 interface, using the
/// real subnet mask where known (falls back to /24).
Future<List<String>> _broadcastTargets() async {
  final out = <String>{'255.255.255.255'};
  try {
    final cfg = await readNetConfig();
    for (final iface in cfg.interfaces) {
      for (final ip in iface.ipv4) {
        final b = _directedBroadcast(ip, iface.prefix ?? 24);
        if (b != null) out.add(b);
      }
    }
  } catch (_) {}
  final ip = await localIPv4();
  if (ip != null && ip.contains('.')) {
    final b = _directedBroadcast(ip, 24);
    if (b != null) out.add(b);
  }
  return out.toList();
}

String? _directedBroadcast(String ip, int prefix) {
  final p = ip.split('.');
  if (p.length != 4 || prefix < 8 || prefix > 30) return null;
  final n = p.map(int.tryParse).toList();
  if (n.any((e) => e == null)) return null;
  final v = (n[0]! << 24) | (n[1]! << 16) | (n[2]! << 8) | n[3]!;
  final mask = (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF;
  final b = (v & mask) | (~mask & 0xFFFFFFFF);
  return '${(b >> 24) & 0xFF}.${(b >> 16) & 0xFF}.${(b >> 8) & 0xFF}.${b & 0xFF}';
}

/// Advertises this device while it is sharing.
class ShareBeacon {
  RawDatagramSocket? _sock;
  Timer? _timer;
  int? _port;

  /// Payloads of the beacons currently running in this app, by server port.
  /// The HTTP servers answer `GET /devscan.json` from this, which is what the
  /// unicast sweep and manual "enter address" look for.
  static final Map<int, Map<String, dynamic>> _active = {};

  static Map<String, dynamic>? payloadForPort(int port) => _active[port];

  Future<void> start({
    required String name,
    required int port,
    required String token,
    required int fileCount,
    required int totalSize,
    String role = 'share',
  }) async {
    final info = <String, dynamic>{
      'magic': _magic,
      'name': name,
      'port': port,
      'token': token,
      'files': fileCount,
      'size': totalSize,
      'role': role,
    };
    _port = port;
    _active[port] = info;

    await MulticastLock.acquire(); // multicast lock + bind to Wi-Fi (Android)
    _sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    _sock!.broadcastEnabled = true;

    final payload = utf8.encode(jsonEncode(info));
    var targets = await _broadcastTargets();
    var ticks = 0;

    Future<void> beacon() async {
      // Re-read interfaces now and then (Wi-Fi may roam / renew its lease).
      if (++ticks % 15 == 0) targets = await _broadcastTargets();
      for (final t in targets) {
        try {
          _sock?.send(payload, InternetAddress(t), kDiscoveryPort);
        } catch (_) {}
      }
    }

    await beacon();
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => beacon());
  }

  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    if (_port != null) _active.remove(_port);
    _port = null;
    if (_sock != null) {
      _sock!.close();
      _sock = null;
      await MulticastLock.release();
    }
  }
}

/// Listens for sharing devices and emits the current list.
class ShareDiscovery {
  RawDatagramSocket? _sock;
  Timer? _expiry;
  Timer? _sweepTimer;
  bool _sweeping = false;
  bool _stopped = false;
  bool _locked = false;
  Set<String> _selfIps = {};
  final Map<String, ShareInfo> _shares = {};
  final _controller = StreamController<List<ShareInfo>>.broadcast();

  /// True while a unicast sweep is in progress (for UI).
  bool get sweeping => _sweeping;

  /// Human-readable note about what discovery could not do (for UI).
  String? warning;

  Stream<List<ShareInfo>> get stream => _controller.stream;

  Future<void> start() async {
    _selfIps = await _ownIps();
    await MulticastLock.acquire();
    _locked = true;
    try {
      _sock = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4, kDiscoveryPort,
          reuseAddress: true);
      _sock!.broadcastEnabled = true;
      _sock!.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = _sock?.receive();
        if (dg == null) return;
        try {
          if (_selfIps.contains(dg.address.address)) return; // our own beacon
          final j = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
          final info = ShareInfo.fromJson(j, dg.address.address);
          if (info != null) _add(info);
        } catch (_) {}
      });
    } on SocketException catch (e) {
      // Port busy (another screen/app listening). Sweep still works.
      warning = 'Broadcast listening unavailable (${e.osError?.message ?? e.message}); '
          'using network sweep only.';
    }

    _expiry = Timer.periodic(const Duration(seconds: 3), (_) {
      final now = DateTime.now();
      final before = _shares.length;
      _shares.removeWhere(
          (_, v) => now.difference(v.lastSeen).inSeconds > v.ttlSeconds);
      if (_shares.length != before) _emit();
    });

    // First sweep soon after opening, then periodically.
    Timer(const Duration(seconds: 2), sweep);
    _sweepTimer = Timer.periodic(const Duration(seconds: 20), (_) => sweep());
  }

  /// Probe every host on our subnet(s) for a sharing/drop-box server.
  Future<void> sweep() async {
    if (_sweeping || _stopped) return;
    _sweeping = true;
    _emit();
    try {
      _selfIps = await _ownIps();
      // Prefer the Wi-Fi/LAN subnet; skip e.g. a phone's cellular interface.
      var nets = await defaultScanNets(maxHostsPerNet: 1024);
      final lan = await localIPv4();
      final onLan = nets.where((n) => n.hosts.contains(lan)).toList();
      if (onLan.isNotEmpty) nets = onLan;
      final hosts = <String>[];
      for (final net in nets) {
        hosts.addAll(net.hosts.where((h) => !_selfIps.contains(h)));
      }
      final client = HttpClient()
        ..connectionTimeout = const Duration(milliseconds: 900)
        ..idleTimeout = const Duration(seconds: 1);
      var i = 0;
      Future<void> worker() async {
        while (!_stopped && i < hosts.length) {
          final h = hosts[i++];
          for (final p in kServicePorts) {
            final info = await _fetch(client, h, p, ttl: 45);
            if (info != null) _add(info);
          }
        }
      }

      await Future.wait(List.generate(48, (_) => worker()));
      client.close(force: true);
    } catch (_) {
    } finally {
      _sweeping = false;
      _emit();
    }
  }

  /// Check a typed address: "192.168.1.23", "192.168.1.23:8081", or a full
  /// http:// URL. Returns what was found (also added to the list), or null.
  Future<ShareInfo?> probe(String input) async {
    var s = input.trim();
    if (s.isEmpty) return null;
    if (!s.contains('://')) s = 'http://$s';
    final uri = Uri.tryParse(s);
    if (uri == null || uri.host.isEmpty) return null;
    final ports = uri.hasPort ? [uri.port] : kServicePorts;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 3);
    try {
      for (final p in ports) {
        final info = await _fetch(client, uri.host, p,
            ttl: 24 * 3600, timeout: const Duration(seconds: 4));
        if (info != null) {
          _add(info);
          return info;
        }
      }
    } finally {
      client.close(force: true);
    }
    return null;
  }

  static Future<ShareInfo?> _fetch(HttpClient client, String host, int port,
      {required int ttl, Duration timeout = const Duration(seconds: 2)}) async {
    try {
      final req = await client
          .getUrl(Uri.parse('http://$host:$port/devscan.json'))
          .timeout(timeout);
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode != HttpStatus.ok) {
        await resp.drain<void>();
        return null;
      }
      final body =
          await resp.transform(utf8.decoder).join().timeout(timeout);
      final j = jsonDecode(body) as Map<String, dynamic>;
      return ShareInfo.fromJson(j, host, port: port, ttlSeconds: ttl);
    } catch (_) {
      return null;
    }
  }

  void _add(ShareInfo info) {
    final prev = _shares[info.key];
    // Keep the longer-lived TTL if a broadcast refreshes a swept/manual entry.
    if (prev != null && prev.ttlSeconds > info.ttlSeconds) {
      info.ttlSeconds = prev.ttlSeconds;
    }
    _shares[info.key] = info;
    _emit();
  }

  static Future<Set<String>> _ownIps() async {
    final ips = <String>{};
    try {
      for (final ni in await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: true)) {
        for (final a in ni.addresses) {
          ips.add(a.address);
        }
      }
    } catch (_) {}
    final ip = await localIPv4();
    if (ip != null) ips.add(ip);
    return ips;
  }

  void _emit() {
    final list = _shares.values.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    if (!_controller.isClosed) _controller.add(list);
  }

  Future<void> stop() async {
    _stopped = true;
    _expiry?.cancel();
    _sweepTimer?.cancel();
    _sock?.close();
    _sock = null;
    if (_locked) {
      _locked = false;
      await MulticastLock.release();
    }
    await _controller.close();
  }
}
