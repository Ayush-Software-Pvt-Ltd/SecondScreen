package app.secondscreen.android

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.Handler
import android.os.Looper
import java.net.Inet4Address
import java.net.InetAddress
import java.util.concurrent.Executor

/** A Mac sharing its screen on this Wi-Fi network (Bonjour service `_secondscreen._tcp`). */
data class DiscoveredHost(val id: String, val name: String, val addresses: List<InetAddress>, val port: Int) {
    /** IPv4 first: link-local IPv6 addresses need a scope that sockets do not always carry. */
    val preferredAddress: InetAddress? get() = addresses.firstOrNull { it is Inet4Address } ?: addresses.firstOrNull()
}

/** Finds Macs on the local network with Android's DNS-SD service. Callbacks run on the main thread. */
class HostDiscovery(context: Context, private val onChange: (Map<String, DiscoveredHost>) -> Unit) {
    private val nsd = context.getSystemService(NsdManager::class.java)
    private val main = Handler(Looper.getMainLooper())
    private val mainExecutor = Executor { main.post(it) }
    private val hosts = HashMap<String, DiscoveredHost>() // by service name
    private val infoCallbacks = HashMap<String, NsdManager.ServiceInfoCallback>()
    private val resolveQueue = ArrayDeque<NsdServiceInfo>()
    private var resolving = false
    private var listener: NsdManager.DiscoveryListener? = null

    fun start() {
        if (listener != null) return
        val discovery = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) = Unit
            override fun onDiscoveryStopped(serviceType: String) = Unit
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                AppLog.w(TAG, "Wi-Fi discovery failed to start ($errorCode)")
                main.post { listener = null }
            }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) = Unit
            override fun onServiceFound(info: NsdServiceInfo) {
                main.post { resolve(info) }
            }
            override fun onServiceLost(info: NsdServiceInfo) {
                main.post { lost(info.serviceName) }
            }
        }
        listener = discovery
        nsd.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, discovery)
    }

    fun stop() {
        listener?.let { runCatching { nsd.stopServiceDiscovery(it) } }
        listener = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            infoCallbacks.values.forEach { runCatching { nsd.unregisterServiceInfoCallback(it) } }
        }
        infoCallbacks.clear()
        resolveQueue.clear()
        resolving = false
        if (hosts.isNotEmpty()) {
            hosts.clear()
            onChange(emptyMap())
        }
    }

    private fun resolve(info: NsdServiceInfo) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            if (infoCallbacks.containsKey(info.serviceName)) return
            val callback = object : NsdManager.ServiceInfoCallback {
                override fun onServiceInfoCallbackRegistrationFailed(errorCode: Int) {
                    AppLog.w(TAG, "Could not resolve ${info.serviceName} ($errorCode)")
                }
                override fun onServiceUpdated(updated: NsdServiceInfo) = upsert(updated, updated.hostAddresses)
                override fun onServiceLost() = lost(info.serviceName)
                override fun onServiceInfoCallbackUnregistered() = Unit
            }
            infoCallbacks[info.serviceName] = callback
            nsd.registerServiceInfoCallback(info, mainExecutor, callback)
        } else {
            // Before Android 14 only one resolve may run at a time.
            resolveQueue.addLast(info)
            resolveNext()
        }
    }

    @Suppress("DEPRECATION")
    private fun resolveNext() {
        if (resolving) return
        val next = resolveQueue.removeFirstOrNull() ?: return
        resolving = true
        nsd.resolveService(next, object : NsdManager.ResolveListener {
            override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) {
                main.post {
                    resolving = false
                    resolveNext()
                }
            }
            override fun onServiceResolved(info: NsdServiceInfo) {
                main.post {
                    resolving = false
                    upsert(info, listOfNotNull(info.host))
                    resolveNext()
                }
            }
        })
    }

    private fun upsert(info: NsdServiceInfo, addresses: List<InetAddress>) {
        val id = info.attributes["id"]?.toString(Charsets.UTF_8) ?: return
        if (addresses.isEmpty() || info.port <= 0) return
        val host = DiscoveredHost(id, info.serviceName, addresses, info.port)
        if (hosts[info.serviceName] != host) {
            hosts[info.serviceName] = host
            AppLog.i(TAG, "Found ${host.name} at ${host.preferredAddress?.hostAddress}:${host.port}")
            publish()
        }
    }

    private fun lost(serviceName: String) {
        if (hosts.remove(serviceName) != null) publish()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            infoCallbacks.remove(serviceName)?.let { runCatching { nsd.unregisterServiceInfoCallback(it) } }
        }
    }

    private fun publish() = onChange(hosts.values.associateBy { it.id })

    companion object {
        private const val TAG = "SecondScreenDiscovery"
        const val SERVICE_TYPE = "_secondscreen._tcp"
    }
}
