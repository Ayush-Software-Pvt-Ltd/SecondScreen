package app.secondscreen.android

import android.os.Handler
import android.os.Looper
import org.json.JSONObject
import java.util.Base64
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

/**
 * One connection to the Mac over one physical path (USB or Wi-Fi): greeting, approval or pairing, heartbeats and
 * message dispatch. Several paths to the same Mac are combined by DisplayCoordinator.
 *
 * Listener callbacks run on the main thread, except video and audio, which run on the reader thread.
 */
class PathConnection(
    val link: Link,
    private val transport: Transport,
    private val identity: LocalIdentity,
    private val trust: HostTrustStore,
    private val helloBase: JSONObject,
    private val listener: Listener,
) {
    enum class Link(val label: String, val preference: Int) {
        USB("USB", 0),
        LOCAL("Local", 1),
        WIFI("Wi-Fi", 2),
    }

    enum class State { CONNECTING, AWAITING_APPROVAL, PAIRING, READY, DENIED, CLOSED }

    interface Listener {
        fun onPathState(path: PathConnection, state: State, message: String?)
        fun onPathStreamStart(path: PathConnection, config: StreamConfig)
        fun onPathStreamStop(path: PathConnection)
        fun onPathVideoFrame(path: PathConnection, packet: VideoFramePacket)
        fun onPathPairingCode(path: PathConnection, code: String)
        /** Reader thread. */
        fun onPathAudioStart(path: PathConnection, config: AudioConfig)
        /** Reader thread. */
        fun onPathAudioFrame(path: PathConnection, packet: AudioFramePacket)
        /** Reader thread. */
        fun onPathAudioStop(path: PathConnection)
    }

    private val noise = transport as? NoiseTransport
    private val reader = MessageReader(transport.input)
    private val writer = MessageWriter(transport.output)
    private val main = Handler(Looper.getMainLooper())
    // Writes can block (USB) and must never run on the reader or main thread.
    private val writes = Executors.newSingleThreadExecutor { Thread(it, "SecondScreen ${link.label} writer").apply { priority = Thread.MAX_PRIORITY } }
    private val timers = Executors.newSingleThreadScheduledExecutor { Thread(it, "SecondScreen ${link.label} timers") }
    private var heartbeat: ScheduledFuture<*>? = null
    @Volatile private var lastReceivedAt = System.nanoTime()
    @Volatile private var sessionToken = ""
    @Volatile private var pendingHostKey: ByteArray? = null
    private var pairing: PairingSession? = null

    val clock = ClockSync()
    @Volatile var state = State.CONNECTING
        private set
    @Volatile var hostId: String? = null
        private set
    @Volatile var hostName: String? = null
        private set
    val isReady: Boolean get() = state == State.READY

    fun start() {
        Thread({ readLoop() }, "SecondScreen ${link.label} reader").apply { priority = Thread.MAX_PRIORITY }.start()
        sendHello()
        heartbeat = timers.scheduleWithFixedDelay({ tick() }, 250, 500, TimeUnit.MILLISECONDS)
    }

    fun close(reason: String? = null) {
        if (state == State.CLOSED) return
        val previous = state
        state = State.CLOSED
        heartbeat?.cancel(false)
        if (reason != null && previous != State.DENIED) {
            runCatching { writes.submit { runCatching { writer.writeJson(Wire.BYE, JSONObject().put("reason", reason)) } }.get(300, TimeUnit.MILLISECONDS) }
        }
        transport.close()
        writes.shutdownNow()
        timers.shutdownNow()
        main.post { listener.onPathState(this, State.CLOSED, reason) }
    }

    fun activate() = sendJson(Wire.ACTIVATE, JSONObject().put("active", true))

    fun sendDisplayInfo(info: JSONObject) = sendJson(Wire.DISPLAY_INFO, info)

    fun acknowledge(streamId: Long, frameId: Long) = send(Wire.FRAME_ACK, BinaryMessages.frameAck(streamId, frameId))

    fun requestKeyframe(streamId: Long, reason: String) =
        sendJson(Wire.KEYFRAME_REQUEST, JSONObject().put("streamId", streamId).put("reason", reason))

    fun sendStats(json: JSONObject) = sendJson(Wire.STATS, json)

    fun respondToPairing(accepted: Boolean) {
        val session = pairing ?: return
        process(session.userResponded(accepted))
    }

    private fun sendHello() {
        sessionToken = UUID.randomUUID().toString()
        val hello = JSONObject(helloBase.toString())
            .put("deviceId", identity.deviceId)
            .put("session", sessionToken)
        if (noise == null) {
            // Over the cable, share our key so this Mac recognizes the tablet on Wi-Fi without a pairing code.
            hello.put("publicKey", identity.publicKeyBase64)
        }
        send(Wire.HELLO, hello.toString().toByteArray())
    }

    private fun readLoop() {
        try {
            if (noise == null) {
                val skipped = reader.skipToSyncMarker()
                if (skipped > 0) AppLog.i(TAG, "${link.label}: skipped $skipped stale bytes before the Mac's greeting")
            }
            while (state != State.CLOSED) {
                val message = reader.read()
                lastReceivedAt = System.nanoTime()
                handle(message)
            }
        } catch (error: Exception) {
            if (state != State.CLOSED) {
                AppLog.i(TAG, "${link.label} connection ended: $error")
                close()
            }
        }
    }

    private fun handle(message: WireMessage) {
        when (message.type) {
            Wire.SYNC -> Unit
            Wire.PING -> send(Wire.PONG, BinaryMessages.pong(BinaryMessages.parsePing(message.payload), System.nanoTime()))
            Wire.PONG -> {
                val (sentAt, respondedAt) = BinaryMessages.parsePong(message.payload)
                clock.add(sentAt, respondedAt, System.nanoTime())
            }
            Wire.HELLO -> handleHello(JSONObject(String(message.payload)))
            Wire.SESSION_STATE -> handleSessionState(JSONObject(String(message.payload)))
            Wire.PAIR -> pairing?.let { process(it.handle(JSONObject(String(message.payload)))) }
            Wire.STREAM_START -> {
                val config = StreamConfig.parse(JSONObject(String(message.payload)))
                main.post { listener.onPathStreamStart(this, config) }
            }
            Wire.STREAM_STOP -> main.post { listener.onPathStreamStop(this) }
            Wire.VIDEO_FRAME -> if (isReady) listener.onPathVideoFrame(this, VideoFramePacket.parse(message.payload))
            Wire.AUDIO_START -> if (isReady) listener.onPathAudioStart(this, AudioConfig.parse(JSONObject(String(message.payload))))
            Wire.AUDIO_FRAME -> if (isReady) listener.onPathAudioFrame(this, AudioFramePacket.parse(message.payload))
            Wire.AUDIO_STOP -> listener.onPathAudioStop(this)
            Wire.BYE -> {
                val reason = runCatching { JSONObject(String(message.payload)).optString("reason") }.getOrNull()
                AppLog.i(TAG, "${link.label}: the Mac said goodbye ($reason)")
                close()
            }
            else -> Unit
        }
    }

    private fun handleHello(json: JSONObject) {
        val id = json.optString("deviceId")
        hostName = json.optString("name", "your Mac")
        if (noise != null) {
            // On Wi-Fi the Mac's identity is its Noise key; its HELLO must agree.
            if (id != noise.remoteDeviceId) {
                AppLog.w(TAG, "Wi-Fi: host identity does not match its key")
                close()
                return
            }
            hostId = id
            return
        }
        hostId = id
        json.optString("publicKey").takeIf { it.isNotEmpty() }?.let { encoded ->
            val key = runCatching { Base64.getDecoder().decode(encoded) }.getOrNull()
            if (key != null && key.size == 32 && Fingerprint.deviceId(key) == id) pendingHostKey = key
        }
        val answersUs = json.optString("replyTo") == sessionToken
        if (state == State.READY && !answersUs) {
            // An unsolicited greeting during a session: the Mac app restarted. Introduce ourselves again.
            AppLog.i(TAG, "${link.label}: the Mac restarted the connection; saying hello again")
            setState(State.CONNECTING, null)
            main.post { listener.onPathStreamStop(this) }
            sendHello()
        } else if (state != State.READY) {
            AppLog.i(TAG, "${link.label}: connected to ${json.optString("name")} (${json.optString("model")})")
        }
    }

    private fun handleSessionState(json: JSONObject) {
        val value = json.getString("state")
        AppLog.i(TAG, "${link.label}: session state $value")
        when (value) {
            "ready" -> {
                if (state == State.READY) return
                val noise = noise
                if (noise != null && !trust.isTrusted(noise.remoteStaticKey)) {
                    setState(State.DENIED, "${hostName ?: "This Mac"} remembers this tablet, but the tablet does not remember it. Connect the cable once, or forget the tablet on the Mac and pair again.")
                    close()
                    return
                }
                // The Mac approved us over the cable: remember its key so Wi-Fi works without a code.
                pendingHostKey?.let { key -> trust.trust(key, hostName ?: "Mac") }
                setState(State.READY, null)
            }
            "awaitingApproval" -> setState(State.AWAITING_APPROVAL, null)
            "pairing" -> {
                val noise = noise
                if (noise == null || pairing != null) return
                val session = PairingSession(noise.handshakeHash)
                pairing = session
                setState(State.PAIRING, null)
                process(session.start())
            }
            "denied" -> {
                setState(State.DENIED, json.optString("message").ifBlank { null })
                close()
            }
        }
    }

    private fun process(events: List<PairingSession.Event>) {
        for (event in events) {
            when (event) {
                is PairingSession.Event.Send -> sendJson(Wire.PAIR, event.message)
                is PairingSession.Event.ShowCode -> main.post { listener.onPathPairingCode(this, event.code) }
                PairingSession.Event.Paired -> {
                    noise?.let { trust.trust(it.remoteStaticKey, hostName ?: "Mac") }
                    AppLog.i(TAG, "Paired with ${hostName ?: "the Mac"} over Wi-Fi")
                }
                is PairingSession.Event.Failed -> {
                    setState(State.DENIED, event.reason)
                    close()
                }
            }
        }
    }

    private fun setState(newState: State, message: String?) {
        if (state == State.CLOSED) return
        state = newState
        main.post { listener.onPathState(this, newState, message) }
    }

    private fun tick() {
        if (state == State.CLOSED) return
        val silence = (System.nanoTime() - lastReceivedAt) / 1_000_000_000.0
        if (silence > 4.0) {
            AppLog.w(TAG, "${link.label}: no data from the Mac for ${"%.1f".format(silence)} s")
            close()
            return
        }
        send(Wire.PING, BinaryMessages.ping(System.nanoTime()))
    }

    private fun sendJson(type: Int, json: JSONObject) = send(type, json.toString().toByteArray())

    private fun send(type: Int, payload: ByteArray) {
        if (state == State.CLOSED) return
        runCatching {
            writes.execute {
                try {
                    writer.write(type, payload)
                } catch (error: Exception) {
                    if (state != State.CLOSED) {
                        AppLog.i(TAG, "${link.label} write failed: $error")
                        close()
                    }
                }
            }
        }
    }

    companion object {
        private const val TAG = "SecondScreenPath"
    }
}
