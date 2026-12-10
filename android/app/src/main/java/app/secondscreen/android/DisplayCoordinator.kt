package app.secondscreen.android

import android.content.Context
import android.os.Handler
import android.os.Looper
import org.json.JSONObject
import java.net.InetSocketAddress
import java.util.EnumMap
import kotlin.concurrent.thread

/**
 * Combines every path to the Mac (USB and Wi-Fi) into one display, like the Mac receiver does for Thunderbolt and
 * Wi-Fi: video flows over the best path (USB first), the others stay connected, and when the active path drops the
 * next one takes over without restarting the stream.
 *
 * Runs on the main thread, except the frame entry points documented below.
 */
class DisplayCoordinator(context: Context, private val ui: Ui) : PathConnection.Listener {
    interface Ui {
        fun onStatus(status: Status)
        /** The USB path ended without the cable being unplugged (the Mac app quit or restarted): open it again. */
        fun onUsbPathClosed()
        fun onStreamStart(config: StreamConfig)
        fun onStreamStop()
        /** Reader thread. */
        fun submitFrame(packet: VideoFramePacket)
        fun onPairingCode(hostName: String, code: String?)
        fun displayInfo(): JSONObject
        fun battery(): DeviceProfile.Battery?
        fun helloBase(): JSONObject
    }

    enum class Phase { WAITING, CONNECTING, AWAITING_APPROVAL, PAIRING, STARTING, STREAMING, DENIED }

    data class Status(
        val phase: Phase,
        val hostName: String?,
        val activeLink: PathConnection.Link?,
        val standbyLinks: List<PathConnection.Link>,
        val fps: Int,
        val latencyMs: Double?,
        /** Macs on this Wi-Fi that this tablet has not paired with (offered for pairing). */
        val pairableHosts: List<DiscoveredHost>,
        val message: String?,
    )

    private val audio = AudioPlayer()
    private val identity = LocalIdentity.get(context)
    private val trust = HostTrustStore(context)
    private val main = Handler(Looper.getMainLooper())
    private val paths = EnumMap<PathConnection.Link, PathConnection>(PathConnection.Link::class.java)
    private val activePath = ActivePathTracker<PathConnection>()
    private val active: PathConnection? get() = activePath.current
    private var stream: StreamConfig? = null
    private var discovered: Map<String, DiscoveredHost> = emptyMap()
    private var pairingTarget: String? = null
    private var wifiConnecting = false
    private var wifiRetryAt = 0L
    private var wifiBackoff = 1_000L
    private var deniedMessage: String? = null
    private var stopStreamScheduled = false
    private var running = false

    // Frame bookkeeping, shared with the reader, decoder and render threads.
    private val frameLock = Any()
    private var currentStreamId = -1L
    private var lastFrameId = 0L
    private val frameOrigin = object : LinkedHashMap<Long, PathConnection>() {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<Long, PathConnection>?) = size > 240
    }
    private val captureTimes = object : LinkedHashMap<Long, Long>() {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<Long, Long>?) = size > 240
    }
    private var shownFrames = 0
    private val latencies = ArrayList<Double>()
    private var lastFps = 0
    private var lastLatency: Double? = null

    private val statsTicker = object : Runnable {
        override fun run() {
            reportStats()
            maintainWifi()
            main.postDelayed(this, 1_000)
        }
    }

    fun start() {
        if (running) return
        running = true
        main.post(statsTicker)
        publish()
    }

    fun stop(reason: String) {
        running = false
        main.removeCallbacks(statsTicker)
        paths.values.toList().forEach { it.close(reason) }
        paths.clear()
        activePath.clear()
        endStream()
        publish()
    }

    val hasUsb: Boolean get() = paths[PathConnection.Link.USB] != null

    /** Adds a USB (or developer loopback) connection. */
    fun addTransport(link: PathConnection.Link, transport: Transport) {
        paths.remove(link)?.close()
        val path = PathConnection(link, transport, identity, trust, ui.helloBase(), this)
        paths[link] = path
        deniedMessage = null
        path.start()
        AppLog.i(TAG, "Connected over ${transport.description}")
        publish()
    }

    fun closeLink(link: PathConnection.Link, reason: String) {
        paths[link]?.close(reason)
    }

    fun hostsChanged(hosts: Map<String, DiscoveredHost>) {
        discovered = hosts
        maintainWifi()
        publish()
    }

    /** The user chose to pair with a Mac found on Wi-Fi. */
    fun pair(host: DiscoveredHost) {
        pairingTarget = host.id
        deniedMessage = null
        wifiRetryAt = 0
        maintainWifi()
        publish()
    }

    fun respondToPairing(accepted: Boolean) {
        paths[PathConnection.Link.WIFI]?.respondToPairing(accepted)
        if (!accepted) pairingTarget = null
        ui.onPairingCode("", null)
    }

    fun displayInfoChanged() {
        val info = ui.displayInfo()
        paths.values.filter { it.isReady }.forEach { it.sendDisplayInfo(info) }
    }

    // MARK: - Wi-Fi

    /** The Mac to keep a Wi-Fi path to: the one on the cable, the one being paired, or a trusted one nearby. */
    private fun wifiTarget(): DiscoveredHost? {
        val cableHost = paths[PathConnection.Link.USB]?.hostId
        val preferred = cableHost ?: pairingTarget
        if (preferred != null) return discovered[preferred]
        return discovered.values.firstOrNull { trust.host(it.id) != null }
    }

    private fun maintainWifi() {
        if (!running) return
        val target = wifiTarget()
        val current = paths[PathConnection.Link.WIFI]
        if (current != null) {
            if (target == null || current.hostId != null && current.hostId != target.id) current.close("switching Macs")
            return
        }
        if (target == null || wifiConnecting || System.currentTimeMillis() < wifiRetryAt) return
        // Connect only to Macs we trust, or the one the user asked to pair with: never start pairing on our own.
        if (trust.host(target.id) == null && target.id != pairingTarget) return
        val address = target.preferredAddress ?: return
        wifiConnecting = true
        AppLog.i(TAG, "Connecting to ${target.name} over Wi-Fi (${address.hostAddress}:${target.port})")
        publish()
        thread(name = "SecondScreen Wi-Fi connect") {
            val result = runCatching {
                val tcp = TcpTransport(InetSocketAddress(address, target.port))
                try {
                    NoiseTransport(tcp, identity.privateKey).also { tcp.setHandshakeDone() }
                } catch (error: Exception) {
                    tcp.close()
                    throw error
                }
            }
            main.post {
                wifiConnecting = false
                result.onSuccess { transport ->
                    if (!running || paths[PathConnection.Link.WIFI] != null || transport.remoteDeviceId != target.id) {
                        transport.close()
                        return@post
                    }
                    wifiBackoff = 1_000
                    addTransport(PathConnection.Link.WIFI, transport)
                }.onFailure { error ->
                    AppLog.w(TAG, "Wi-Fi connection to ${target.name} failed: $error")
                    wifiRetryAt = System.currentTimeMillis() + wifiBackoff
                    wifiBackoff = minOf(wifiBackoff * 2, 8_000)
                }
                publish()
            }
        }
    }

    // MARK: - PathConnection.Listener

    override fun onPathState(path: PathConnection, state: PathConnection.State, message: String?) {
        if (paths[path.link] !== path) return
        when (state) {
            PathConnection.State.READY -> {
                deniedMessage = null
                if (path.link == PathConnection.Link.WIFI) pairingTarget = null
                path.sendDisplayInfo(ui.displayInfo())
                chooseActive()
                maintainWifi() // the cable told us which Mac this is
            }
            PathConnection.State.DENIED -> deniedMessage = message
            PathConnection.State.CLOSED -> {
                paths.remove(path.link)
                if (path.link == PathConnection.Link.USB && running && deniedMessage == null) ui.onUsbPathClosed()
                if (path.link == PathConnection.Link.WIFI) {
                    wifiRetryAt = System.currentTimeMillis() + wifiBackoff
                    wifiBackoff = minOf(wifiBackoff * 2, 8_000)
                    ui.onPairingCode("", null)
                }
                if (active === path) {
                    activePath.forget(path)
                    AppLog.i(TAG, "${path.link.label} path closed; switching to the next path")
                    chooseActive()
                }
                if (paths.values.none { it.isReady }) scheduleStreamStop()
            }
            else -> Unit
        }
        // A path that left READY (for example the Mac restarted and the path says hello again) no longer carries
        // video: forget it, so the next READY activates it again instead of being skipped as "already active".
        if (state != PathConnection.State.READY && state != PathConnection.State.CLOSED && active === path) {
            activePath.forget(path)
            endStream()
        }
        publish()
    }

    private fun chooseActive() {
        val best = paths.values.filter { it.isReady }.minByOrNull { it.link.preference } ?: return
        stopStreamScheduled = false
        if (activePath.select(best)) {
            AppLog.i(TAG, "Video path -> ${best.link.label}")
            best.activate()
        }
        publish()
    }

    private fun scheduleStreamStop() {
        if (stopStreamScheduled) return
        stopStreamScheduled = true
        // Give a replacement path a moment before leaving full screen.
        main.postDelayed({
            if (stopStreamScheduled && paths.values.none { it.isReady }) endStream()
            stopStreamScheduled = false
            publish()
        }, 4_000)
    }

    private fun endStream() {
        audio.stop()
        if (stream == null) return
        stream = null
        synchronized(frameLock) {
            currentStreamId = -1
            lastFrameId = 0
            frameOrigin.clear()
            captureTimes.clear()
        }
        ui.onStreamStop()
    }

    override fun onPathStreamStart(path: PathConnection, config: StreamConfig) {
        val current = stream
        val isNew = current == null || current.streamId != config.streamId || current.width != config.width ||
            current.height != config.height || current.codec != config.codec
        if (!isNew) return // the same stream continuing on another path
        stream = config
        synchronized(frameLock) {
            currentStreamId = config.streamId
            lastFrameId = 0
        }
        ui.onStreamStart(config)
        publish()
    }

    override fun onPathStreamStop(path: PathConnection) {
        if (path === active) endStream()
        publish()
    }

    /** Reader thread. Frame ids increase across paths, so late frames from a previous path are dropped. */
    override fun onPathVideoFrame(path: PathConnection, packet: VideoFramePacket) {
        synchronized(frameLock) {
            if (packet.streamId != currentStreamId || packet.frameId <= lastFrameId) return
            lastFrameId = packet.frameId
            frameOrigin[packet.frameId] = path
            captureTimes[packet.frameId] = packet.captureTimeNanos
        }
        ui.submitFrame(packet)
    }

    override fun onPathAudioStart(path: PathConnection, config: AudioConfig) =
        audio.start(config, cable = path.link != PathConnection.Link.WIFI)

    override fun onPathAudioFrame(path: PathConnection, packet: AudioFramePacket) = audio.push(packet)

    override fun onPathAudioStop(path: PathConnection) = audio.stop()

    override fun onPathPairingCode(path: PathConnection, code: String) {
        ui.onPairingCode(path.hostName ?: "your Mac", code)
        publish()
    }

    // MARK: - Frames (decoder and render threads)

    fun acknowledge(frameId: Long) {
        val (path, streamId) = synchronized(frameLock) { frameOrigin.remove(frameId) to currentStreamId }
        (path ?: active)?.takeIf { streamId >= 0 }?.acknowledge(streamId, frameId)
    }

    fun frameShown(frameId: Long, shownAtNanos: Long) {
        val capture = synchronized(frameLock) { captureTimes.remove(frameId) } ?: return
        val local = active?.clock?.localTime(capture) ?: return
        val latency = (shownAtNanos - local) / 1_000_000.0
        synchronized(latencies) {
            shownFrames++
            if (latency in 0.0..2000.0) latencies.add(latency)
        }
    }

    fun requestKeyframe(reason: String) {
        val streamId = synchronized(frameLock) { currentStreamId }
        if (streamId >= 0) active?.requestKeyframe(streamId, reason)
    }

    // MARK: - Status

    private fun reportStats() {
        val (fps, latency) = synchronized(latencies) {
            val median = latencies.sorted().let { if (it.isEmpty()) null else it[it.size / 2] }
            val result = shownFrames to median
            shownFrames = 0
            latencies.clear()
            result
        }
        lastFps = fps
        lastLatency = latency
        val active = active ?: return publish()
        val json = JSONObject().put("fps", fps.toDouble()).put("droppedFrames", 0)
        latency?.let { json.put("latencyMs", it) }
        ui.battery()?.let {
            json.put("batteryPercent", it.percent).put("charging", it.charging)
            it.watts?.let { watts -> json.put("chargingWatts", watts) }
        }
        active.sendStats(json)
        publish()
    }

    private fun publish() {
        val states = paths.values.map { it.state }
        val phase = when {
            stream != null && active != null -> Phase.STREAMING
            PathConnection.State.PAIRING in states -> Phase.PAIRING
            PathConnection.State.AWAITING_APPROVAL in states -> Phase.AWAITING_APPROVAL
            PathConnection.State.READY in states -> Phase.STARTING
            wifiConnecting || PathConnection.State.CONNECTING in states -> Phase.CONNECTING
            deniedMessage != null -> Phase.DENIED
            else -> Phase.WAITING
        }
        val readyPaths = paths.values.filter { it.isReady }
        val pairable = if (paths.isEmpty() && !wifiConnecting) discovered.values.filter { trust.host(it.id) == null }.sortedBy { it.name } else emptyList()
        ui.onStatus(Status(
            phase = phase,
            hostName = active?.hostName ?: paths.values.firstNotNullOfOrNull { it.hostName },
            activeLink = active?.link,
            standbyLinks = readyPaths.filter { it !== active }.map { it.link }.sortedBy { it.preference },
            fps = lastFps,
            latencyMs = lastLatency,
            pairableHosts = pairable,
            message = deniedMessage,
        ))
    }

    companion object {
        private const val TAG = "SecondScreenCoordinator"
    }
}
