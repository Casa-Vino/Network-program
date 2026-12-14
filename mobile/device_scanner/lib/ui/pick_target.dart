import 'dart:async';

import 'package:flutter/material.dart';

import '../services/discovery_beacon.dart';
import '../services/file_server.dart';
import '../services/keep_awake.dart';
import '../services/pusher.dart';
import 'manual_address.dart';

/// Discovers nearby drop boxes and pushes the given files to the chosen one.
class PickTargetScreen extends StatefulWidget {
  const PickTargetScreen({super.key, required this.files});
  final List<SharedFile> files;

  @override
  State<PickTargetScreen> createState() => _PickTargetScreenState();
}

class _PickTargetScreenState extends State<PickTargetScreen> {
  final _discovery = ShareDiscovery();
  StreamSubscription<List<ShareInfo>>? _sub;
  List<ShareInfo> _boxes = [];
  String? _error;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    try {
      await _discovery.start();
      _sub = _discovery.stream.listen((s) {
        if (mounted) {
          setState(() => _boxes = s.where((e) => e.role == 'dropbox').toList());
        }
      });
    } catch (e) {
      if (mounted) setState(() => _error = 'Discovery failed: $e');
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    _discovery.stop();
    super.dispose();
  }

  Future<void> _send(ShareInfo box) async {
    final totalBytes = widget.files.fold<int>(0, (s, f) => s + f.size);
    // (filesDone, bytesCompleted)
    final progress = ValueNotifier<(int, int)>((0, 0));
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        title: Text('Sending to ${box.name}'),
        content: ValueListenableBuilder<(int, int)>(
          valueListenable: progress,
          builder: (_, v, __) {
            final (done, bytes) = v;
            final frac =
                totalBytes > 0 ? (bytes / totalBytes).clamp(0.0, 1.0) : null;
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                LinearProgressIndicator(value: frac),
                const SizedBox(height: 8),
                Text('$done / ${widget.files.length} files • '
                    '${_fmt(bytes)} / ${_fmt(totalBytes)}'
                    '${frac != null ? "  (${(frac * 100).toStringAsFixed(0)}%)" : ""}'),
              ],
            );
          },
        ),
      ),
    );

    String? err;
    VerifyResult? verify;
    await KeepAwake.acquire();
    try {
      await pushFiles(box, widget.files, onProgress: (done, total, bytes) {
        progress.value = (done, bytes);
      });
      verify = await verifyPush(box, widget.files);
    } catch (e) {
      err = '$e';
    } finally {
      await KeepAwake.release();
      progress.dispose();
    }

    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).pop(); // close progress
    if (err != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Send failed: $err')));
      return;
    }

    final v = verify!;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(v.allOk ? 'Backup verified ✓' : 'Backup incomplete'),
        content: Text(
          v.allOk
              ? '${v.ok} / ${v.total} files on ${box.name} — all present, '
                  'all sizes match.'
              : '${v.ok} / ${v.total} verified on ${box.name}.\n\n'
                  '${v.missing.length} missing, ${v.mismatched.length} wrong '
                  'size.\n\nTap "Send to a device" again to finish — files '
                  'already received are skipped.',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('OK')),
        ],
      ),
    );
    if (mounted) Navigator.of(context).pop(); // leave the picker
  }

  Future<void> _manual() async {
    final info = await connectByAddress(context, _discovery,
        hint: 'On the receiving device, turn on the drop box — its address '
            'is shown there. Type it here.');
    if (info == null || !mounted) return;
    if (info.role != 'dropbox') {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('${info.name} is sharing files, not accepting them. '
              'Turn on "Act as a drop box" on it.')));
      return;
    }
    await _send(info);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Send to a device'),
        actions: [
          IconButton(
            tooltip: 'Search again',
            icon: const Icon(Icons.refresh),
            onPressed: () => _discovery.sweep(),
          ),
          IconButton(
            tooltip: 'Connect by address',
            icon: const Icon(Icons.dialpad),
            onPressed: _manual,
          ),
        ],
      ),
      body: _error != null
          ? Center(
              child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(_error!, textAlign: TextAlign.center)))
          : _boxes.isEmpty
              ? _waiting(context)
              : ListView.separated(
                  itemCount: _boxes.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (_, i) {
                    final b = _boxes[i];
                    return ListTile(
                      leading: const Icon(Icons.move_to_inbox),
                      title: Text(b.name),
                      subtitle: Text(b.ip),
                      trailing: const Icon(Icons.send),
                      onTap: () => _send(b),
                    );
                  },
                ),
    );
  }

  Widget _waiting(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
                width: 36, height: 36, child: CircularProgressIndicator()),
            const SizedBox(height: 18),
            Text('Looking for devices accepting files…',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              'On the destination device, open Receive and turn on '
              '"Act as a drop box". It will appear here.',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 16),
            Text(kDiscoveryTips, style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _manual,
              icon: const Icon(Icons.dialpad),
              label: const Text('Connect by address'),
            ),
          ],
        ),
      ),
    );
  }

  String _fmt(int b) {
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    if (b < 1024 * 1024 * 1024) return '${(b / 1048576).toStringAsFixed(1)} MB';
    return '${(b / 1073741824).toStringAsFixed(2)} GB';
  }
}
