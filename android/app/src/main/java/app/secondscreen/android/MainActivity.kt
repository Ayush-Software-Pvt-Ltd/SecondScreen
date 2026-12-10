package app.secondscreen.android

import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.hardware.usb.UsbAccessory
import android.hardware.usb.UsbManager
import android.media.AudioManager
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import org.json.JSONObject
import kotlin.concurrent.thread

/**
 * Shows the Mac's virtual display full screen. Connects over USB (Android Open Accessory; Android opens the app when
 * the Mac switches the tablet into accessory mode) and over Wi-Fi to a Mac it trusts, and moves the picture to
 * whichever path is best.
 */
class MainActivity : Activity(), SurfaceHolder.Callback, DisplayCoordinator.Ui, VideoDecoder.Listener {
    private lateinit var video: SurfaceView
    private lateinit var idle: View
    private lateinit var status: TextView
    private lateinit var spinner: ProgressBar
    private lateinit var battery: TextView
    private lateinit var hud: View
    private lateinit var hudText: TextView
    private lateinit var pairingPanel: View
    private lateinit var pairingTitle: TextView
    private lateinit var pairingCode: TextView
    private lateinit var pairingConfirm: Button
    private lateinit var hostsPanel: View
    private lateinit var hostsList: LinearLayout

    private val main = Handler(Looper.getMainLooper())
    private val usbManager by lazy { getSystemService(UsbManager::class.java) }
    private lateinit var renderer: GlRenderer
    private lateinit var coordinator: DisplayCoordinator
    private lateinit var discovery: HostDiscovery
    private var decoder: VideoDecoder? = null
    private var stream: StreamConfig? = null
    private var lastStatus: DisplayCoordinator.Status? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var started = false
    private var userDisconnected = false
    private var permissionRequested = false
    private var openingAccessory = false

    private val usbReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            when (intent.action) {
                UsbManager.ACTION_USB_ACCESSORY_DETACHED -> {
                    AppLog.i(TAG, "USB cable disconnected")
                    coordinator.closeLink(PathConnection.Link.USB, "cable disconnected")
                }
                ACTION_USB_PERMISSION -> {
                    permissionRequested = false
                    if (intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)) connectUsbIfPossible()
                }
            }
        }
    }

    private val batteryTicker = object : Runnable {
        override fun run() {
            updateBattery()
            main.postDelayed(this, 5_000)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        AppLog.init(this)
        AppLog.i(TAG, "Started (${Build.MANUFACTURER} ${Build.MODEL}, Android ${Build.VERSION.RELEASE}), intent ${intent?.action}")
        setContentView(R.layout.activity_main)
        // The volume buttons control the Mac's sound playing here, not the ringer.
        volumeControlStream = AudioManager.STREAM_MUSIC
        video = findViewById(R.id.video)
        idle = findViewById(R.id.idle)
        status = findViewById(R.id.status)
        spinner = findViewById(R.id.spinner)
        battery = findViewById(R.id.battery)
        hud = findViewById(R.id.hud)
        hudText = findViewById(R.id.hudText)
        pairingPanel = findViewById(R.id.pairingPanel)
        pairingTitle = findViewById(R.id.pairingTitle)
        pairingCode = findViewById(R.id.pairingCode)
        pairingConfirm = findViewById(R.id.pairingConfirm)
        hostsPanel = findViewById(R.id.hostsPanel)
        hostsList = findViewById(R.id.hostsList)

        renderer = GlRenderer()
        coordinator = DisplayCoordinator(this, this)
        renderer.onFrameShown = { frameId, shownAt -> coordinator.frameShown(frameId, shownAt) }
        discovery = HostDiscovery(this) { hosts -> coordinator.hostsChanged(hosts) }

        findViewById<Button>(R.id.disconnect).setOnClickListener {
            userDisconnected = true
            coordinator.stop("disconnected on the tablet")
            discovery.stop()
        }
        findViewById<Button>(R.id.pairingCancel).setOnClickListener {
            coordinator.respondToPairing(false)
            pairingPanel.visibility = View.GONE
        }
        pairingConfirm.setOnClickListener {
            coordinator.respondToPairing(true)
            pairingConfirm.isEnabled = false
            pairingTitle.text = getString(R.string.pairing_waiting, lastStatus?.hostName ?: "your Mac")
        }
        video.holder.addCallback(this)
        video.setOnClickListener { revealHud() }
        findViewById<View>(R.id.idleCard).setOnClickListener { if (userDisconnected) resume() }

        window.attributes = window.attributes.apply {
            layoutInDisplayCutoutMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
            } else {
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
            preferredDisplayModeId = preferredSixtyHertzMode()
        }
        enterImmersive()

        val filter = IntentFilter().apply {
            addAction(UsbManager.ACTION_USB_ACCESSORY_DETACHED)
            addAction(ACTION_USB_PERMISSION)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(usbReceiver, filter, RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            registerReceiver(usbReceiver, filter)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        AppLog.i(TAG, "New intent ${intent.action}")
        setIntent(intent)
        if (intent.action == UsbManager.ACTION_USB_ACCESSORY_ATTACHED) {
            userDisconnected = false
            connectUsbIfPossible()
        }
    }

    override fun onStart() {
        super.onStart()
        started = true
        AppLog.i(TAG, "Activity started")
        main.post(batteryTicker)
        if (!userDisconnected) resume()
    }

    override fun onStop() {
        super.onStop()
        started = false
        AppLog.i(TAG, "Activity stopped")
        main.removeCallbacks(batteryTicker)
        // A display that is not visible should not keep the Mac's virtual display alive.
        coordinator.stop("tablet app closed")
        discovery.stop()
        releaseWifiLock()
    }

    override fun onDestroy() {
        unregisterReceiver(usbReceiver)
        decoder?.release(wait = true)
        decoder = null
        renderer.release()
        super.onDestroy()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) enterImmersive()
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        enterImmersive()
        // Rotation: tell the Mac, which switches the virtual display between landscape and portrait.
        main.postDelayed({ coordinator.displayInfoChanged() }, 150)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == LOCAL_NETWORK_REQUEST && started) discovery.start()
    }

    // MARK: - Connections

    private fun resume() {
        userDisconnected = false
        coordinator.start()
        startWifiDiscovery()
        connectDebugTcpIfRequested()
        connectUsbIfPossible()
    }

    private fun startWifiDiscovery() {
        // Android 17 asks the user before apps may use the local network.
        if (Build.VERSION.SDK_INT >= 37 && checkSelfPermission(LOCAL_NETWORK_PERMISSION) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(LOCAL_NETWORK_PERMISSION), LOCAL_NETWORK_REQUEST)
            return
        }
        discovery.start()
    }

    override fun onUsbPathClosed() {
        // The cable is still in accessory mode when the Mac app restarts, and Android sends no new attach event for
        // it: without this the tablet would never talk to the restarted Mac over USB. A real unplug makes
        // findAccessory() return null, which ends the retries.
        main.postDelayed({ connectUsbIfPossible() }, 1_000)
    }

    private fun connectUsbIfPossible() {
        if (!started || userDisconnected || coordinator.hasUsb || openingAccessory) return
        val accessory = findAccessory() ?: return
        AppLog.i(TAG, "Accessory ${accessory.manufacturer} ${accessory.model} v${accessory.version}, permission ${usbManager.hasPermission(accessory)}")
        if (!usbManager.hasPermission(accessory)) {
            if (!permissionRequested) {
                permissionRequested = true
                val request = Intent(ACTION_USB_PERMISSION).setPackage(packageName)
                usbManager.requestPermission(accessory, PendingIntent.getBroadcast(this, 0, request, PendingIntent.FLAG_MUTABLE))
            }
            return
        }
        val descriptor = runCatching { usbManager.openAccessory(accessory) }.getOrNull()
        if (descriptor == null) {
            AppLog.w(TAG, "openAccessory returned null; retrying")
            openingAccessory = true
            main.postDelayed({ openingAccessory = false; connectUsbIfPossible() }, 1_000)
            return
        }
        coordinator.addTransport(PathConnection.Link.USB, AccessoryTransport(descriptor))
    }

    /**
     * The currently attached SecondScreen accessory. Uses the system's attached list (authoritative, unlike an old
     * launch intent) and compares only public fields: UsbAccessory.equals reads the serial number, which throws a
     * SecurityException until the user granted USB permission (for example right after installing).
     */
    private fun findAccessory(): UsbAccessory? = runCatching {
        usbManager.accessoryList?.firstOrNull { it.manufacturer == "SecondScreen" && it.model == "SecondScreen Display" }
    }.getOrElse {
        AppLog.w(TAG, "Could not list USB accessories", it)
        null
    }

    /** Debuggable builds only: connect to the Mac's developer listener (emulator 10.0.2.2, or adb reverse). */
    private fun connectDebugTcpIfRequested() {
        val debuggable = applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0
        val host = intent?.extras?.getString(EXTRA_TCP_HOST) ?: return
        if (!debuggable) return
        val port = intent?.extras?.getInt(EXTRA_TCP_PORT, Wire.LOCAL_TCP_PORT) ?: Wire.LOCAL_TCP_PORT
        thread(name = "SecondScreen debug connect") {
            val transport = runCatching { TcpTransport(host, port).also { it.setHandshakeDone() } }.getOrElse {
                AppLog.w(TAG, "TCP connect to $host:$port failed: $it")
                return@thread
            }
            main.post { if (started) coordinator.addTransport(PathConnection.Link.LOCAL, transport) else transport.close() }
        }
    }

    // MARK: - DisplayCoordinator.Ui

    override fun helloBase(): JSONObject = JSONObject()
        .put("protocolVersion", Wire.PROTOCOL_VERSION)
        .put("appVersion", packageManager.getPackageInfo(packageName, 0).versionName ?: "1.0")
        .put("name", DeviceProfile.deviceName(this))
        .put("model", DeviceProfile.model())
        .put("platform", "android")
        .put("role", "display")

    override fun displayInfo(): JSONObject = DeviceProfile.displayInfo(this)

    override fun battery(): DeviceProfile.Battery? = DeviceProfile.battery(this)

    override fun onStatus(status: DisplayCoordinator.Status) {
        lastStatus = status
        val host = status.hostName ?: "your Mac"
        when (status.phase) {
            DisplayCoordinator.Phase.WAITING -> setStatus(getString(if (userDisconnected) R.string.status_disconnected else R.string.status_waiting_cable), busy = !userDisconnected)
            DisplayCoordinator.Phase.CONNECTING -> setStatus(getString(R.string.status_connecting), busy = true)
            DisplayCoordinator.Phase.AWAITING_APPROVAL -> setStatus(getString(R.string.status_awaiting_approval), busy = true)
            DisplayCoordinator.Phase.PAIRING -> setStatus(getString(R.string.status_pairing, host), busy = false)
            DisplayCoordinator.Phase.STARTING -> setStatus(getString(R.string.status_connected_starting, host, status.standbyLinks.firstOrNull()?.label ?: "USB"), busy = true)
            DisplayCoordinator.Phase.STREAMING -> setStatus(getString(R.string.status_connected_starting, host, status.activeLink?.label ?: ""), busy = true)
            DisplayCoordinator.Phase.DENIED -> setStatus(status.message ?: getString(R.string.status_denied), busy = false)
        }
        renderPairableHosts(status.pairableHosts)
        updateWifiLock(status)
        updateHud()
    }

    override fun onStreamStart(config: StreamConfig) {
        AppLog.i(TAG, "Stream ${config.streamId}: ${config.codec} ${config.width}x${config.height} ${config.colorSpace}")
        stream = config
        decoder?.release(wait = true)
        decoder = null
        renderer.setStream(config.width, config.height)
        video.visibility = View.VISIBLE
        idle.visibility = View.GONE
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        startDecoderIfReady()
    }

    override fun onStreamStop() {
        decoder?.release()
        decoder = null
        stream = null
        renderer.clear()
        video.visibility = View.GONE
        idle.visibility = View.VISIBLE
        hud.visibility = View.GONE
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    override fun submitFrame(packet: VideoFramePacket) {
        val current = decoder
        if (current != null) current.submit(packet) else coordinator.requestKeyframe("decoder not ready")
    }

    override fun onPairingCode(hostName: String, code: String?) {
        if (code == null) {
            pairingPanel.visibility = View.GONE
            return
        }
        pairingTitle.text = getString(R.string.pairing_title, hostName)
        pairingCode.text = PairingCrypto.formatted(code)
        pairingConfirm.isEnabled = true
        pairingPanel.visibility = View.VISIBLE
        hostsPanel.visibility = View.GONE
    }

    // MARK: - VideoDecoder.Listener (decoder thread)

    override fun onFrameDecoded(frameId: Long) = coordinator.acknowledge(frameId)

    override fun onBufferGeometry(width: Int, height: Int, cropLeft: Int, cropTop: Int) {
        renderer.setBufferGeometry(width, height, cropLeft, cropTop)
    }

    override fun onKeyframeNeeded(reason: String) = coordinator.requestKeyframe(reason)

    // MARK: - Surface

    override fun surfaceCreated(holder: SurfaceHolder) {
        renderer.attach(holder.surface)
        when {
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.S ->
                holder.surface.setFrameRate(60f, Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE, Surface.CHANGE_FRAME_RATE_ALWAYS)
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.R ->
                holder.surface.setFrameRate(60f, Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE)
        }
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        renderer.resize()
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        renderer.detach()
    }

    /** The decoder renders into the GL renderer's texture, independent of the window surface's lifecycle. */
    private fun startDecoderIfReady() {
        val config = stream ?: return
        if (decoder != null) return
        decoder = VideoDecoder(renderer.decoderSurface, config, this)
        coordinator.requestKeyframe("decoder started")
    }

    // MARK: - UI

    private fun setStatus(text: String, busy: Boolean) {
        status.text = text
        spinner.visibility = if (busy) View.VISIBLE else View.GONE
    }

    private fun renderPairableHosts(hosts: List<DiscoveredHost>) {
        if (hosts.isEmpty() || pairingPanel.visibility == View.VISIBLE) {
            hostsPanel.visibility = View.GONE
            return
        }
        hostsList.removeAllViews()
        val density = resources.displayMetrics.density
        for (host in hosts) {
            val row = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setBackgroundResource(R.drawable.host_row_background)
                setPadding((16 * density).toInt(), (10 * density).toInt(), (10 * density).toInt(), (10 * density).toInt())
            }
            row.addView(TextView(this).apply {
                text = host.name
                setTextColor(getColor(R.color.text_primary))
                textSize = 16f
            }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
            row.addView(Button(this).apply {
                text = getString(R.string.pair)
                isAllCaps = false
                setTextColor(getColor(android.R.color.white))
                setBackgroundResource(R.drawable.button_primary)
                stateListAnimator = null
                minWidth = 0
                minHeight = 0
                setPadding((18 * density).toInt(), 0, (18 * density).toInt(), 0)
                setOnClickListener { coordinator.pair(host) }
            }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, (38 * density).toInt()))
            hostsList.addView(row, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = (8 * density).toInt()
            })
        }
        hostsPanel.visibility = View.VISIBLE
    }

    private fun updateBattery() {
        val state = DeviceProfile.battery(this) ?: return
        battery.visibility = View.VISIBLE
        battery.text = when {
            !state.charging -> getString(R.string.battery_not_charging, state.percent)
            state.watts != null -> getString(R.string.battery_charging_watts, state.percent, state.watts)
            else -> getString(R.string.battery_charging, state.percent)
        }
    }

    private fun updateHud() {
        val status = lastStatus ?: return
        val latency = status.latencyMs?.let { if (it < 10) "%.1f".format(it) else "%.0f".format(it) } ?: "–"
        val active = status.activeLink?.label ?: "–"
        val link = status.standbyLinks.firstOrNull()?.let { getString(R.string.hud_standby, active, it.label) } ?: active
        hudText.text = getString(R.string.hud_stats, status.hostName ?: "Mac", link, status.fps, latency)
    }

    private val hideHud = Runnable {
        hud.animate().alpha(0f).setDuration(250).withEndAction { hud.visibility = View.GONE }.start()
    }

    private fun revealHud() {
        updateHud()
        hud.visibility = View.VISIBLE
        hud.animate().alpha(1f).setDuration(150).start()
        main.removeCallbacks(hideHud)
        main.postDelayed(hideHud, 3_000)
    }

    /** Keeps the Wi-Fi radio out of power save while the picture may arrive over Wi-Fi (much steadier latency). */
    private fun updateWifiLock(status: DisplayCoordinator.Status) {
        val needed = started && (status.activeLink == PathConnection.Link.WIFI || PathConnection.Link.WIFI in status.standbyLinks)
        if (needed && wifiLock == null) {
            val manager = applicationContext.getSystemService(WifiManager::class.java)
            wifiLock = manager.createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "SecondScreen").apply {
                setReferenceCounted(false)
                acquire()
            }
        } else if (!needed) {
            releaseWifiLock()
        }
    }

    private fun releaseWifiLock() {
        wifiLock?.let { if (it.isHeld) it.release() }
        wifiLock = null
    }

    private fun enterImmersive() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.insetsController?.let {
                it.hide(WindowInsets.Type.systemBars())
                it.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        } else {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY or View.SYSTEM_UI_FLAG_FULLSCREEN or
                View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or View.SYSTEM_UI_FLAG_LAYOUT_STABLE or
                View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
        }
    }

    /** 60 Hz keeps the panel in step with the 60 fps stream and saves power on 120/144 Hz panels. */
    private fun preferredSixtyHertzMode(): Int {
        val display = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) display else {
            @Suppress("DEPRECATION")
            windowManager.defaultDisplay
        }
        if (display == null) return 0
        val current = display.mode
        return display.supportedModes
            .filter { it.physicalWidth == current.physicalWidth && it.physicalHeight == current.physicalHeight }
            .minByOrNull { kotlin.math.abs(it.refreshRate - 60f) }?.modeId ?: 0
    }

    companion object {
        private const val TAG = "SecondScreen"
        private const val ACTION_USB_PERMISSION = "app.secondscreen.android.USB_PERMISSION"
        private const val LOCAL_NETWORK_PERMISSION = "android.permission.ACCESS_LOCAL_NETWORK"
        private const val LOCAL_NETWORK_REQUEST = 1
        const val EXTRA_TCP_HOST = "tcp_host"
        const val EXTRA_TCP_PORT = "tcp_port"
    }
}
