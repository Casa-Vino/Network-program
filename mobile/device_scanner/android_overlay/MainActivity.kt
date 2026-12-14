package com.casavino.device_scanner

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.wifi.WifiManager
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/// Adds a method channel so the Dart side can, while it does LAN discovery or
/// transfers:
///
///  * hold a Wi-Fi MulticastLock — without it Android drops inbound multicast
///    and (on many devices) broadcast, so mDNS and peer beacons come back empty;
///  * bind the process to the Wi-Fi network — otherwise, when mobile data is on
///    and Android considers it the default network (e.g. it judged the Wi-Fi
///    "no internet" or "weak"), sockets to 192.168.x.x go out over cellular
///    and the other device on the same Wi-Fi is never reached.
///
/// Both are reference-counted and undone when the last holder releases.
///
/// Note: the lock helpers are named *Lock to avoid clashing with FlutterActivity's
/// own public release() method.
class MainActivity : FlutterActivity() {
    private val channelName = "device_scanner/multicast"
    private var multicastLock: WifiManager.MulticastLock? = null
    private var holders = 0

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "acquire" -> {
                        acquireLock()
                        result.success(true)
                    }
                    "release" -> {
                        releaseLock()
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun acquireLock() {
        if (multicastLock == null) {
            val wifi =
                applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            val lock = wifi.createMulticastLock("device_scanner")
            lock.setReferenceCounted(false)
            multicastLock = lock
        }
        holders++
        if (holders == 1) {
            try { multicastLock?.acquire() } catch (_: Exception) {}
            bindToLan(true)
        }
    }

    private fun releaseLock() {
        if (holders <= 0) return
        holders--
        if (holders == 0) {
            val lock = multicastLock
            if (lock != null && lock.isHeld) {
                try { lock.release() } catch (_: Exception) {}
            }
            bindToLan(false)
        }
    }

    /// Route this app's sockets over Wi-Fi (or Ethernet) instead of the
    /// system default network. No-op before Android 6 or with no Wi-Fi.
    private fun bindToLan(bind: Boolean) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        try {
            val cm = applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE)
                as ConnectivityManager
            if (!bind) {
                cm.bindProcessToNetwork(null)
                return
            }
            var lan: Network? = null
            @Suppress("DEPRECATION")
            for (n in cm.allNetworks) {
                val caps = cm.getNetworkCapabilities(n) ?: continue
                if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                    lan = n
                    break
                }
                if (lan == null && caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) {
                    lan = n
                }
            }
            if (lan != null) cm.bindProcessToNetwork(lan)
        } catch (_: Exception) {
        }
    }

    override fun onDestroy() {
        holders = 1
        releaseLock()
        super.onDestroy()
    }
}
