package app.secondscreen.android

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.os.BatteryManager
import android.os.Build
import android.provider.Settings
import android.util.DisplayMetrics
import org.json.JSONObject
import java.util.UUID
import kotlin.math.abs
import kotlin.math.roundToInt

/** Facts about this tablet that the Mac needs. */
object DeviceProfile {
    private const val PREFS = "secondscreen"

    /** Random, stable per installation. */
    fun deviceId(context: Context): String {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        prefs.getString("device_id", null)?.let { return it }
        val id = UUID.randomUUID().toString().replace("-", "")
        prefs.edit().putString("device_id", id).apply()
        return id
    }

    /** The name the user gave the tablet, e.g. "Kams' HONOR MagicPad2". */
    fun deviceName(context: Context): String {
        Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME)?.takeIf { it.isNotBlank() }?.let { return it }
        val manufacturer = Build.MANUFACTURER.replaceFirstChar { it.uppercase() }
        return if (Build.MODEL.startsWith(manufacturer, ignoreCase = true)) Build.MODEL else "$manufacturer ${Build.MODEL}"
    }

    fun model(): String = "${Build.MANUFACTURER} ${Build.MODEL}"

    data class Decoder(val codec: String, val mimeType: String, val name: String, val maxWidth: Int, val maxHeight: Int)

    /** Hardware decoders, HEVC first. */
    val decoders: List<Decoder> by lazy {
        val infos = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter { !it.isEncoder && it.isHardwareAccelerated && !it.isAlias }
        listOf("hevc" to "video/hevc", "h264" to "video/avc").mapNotNull { (codec, mime) ->
            infos.firstOrNull { info -> info.supportedTypes.any { it.equals(mime, ignoreCase = true) } }?.let { info ->
                val video = info.getCapabilitiesForType(mime).videoCapabilities ?: return@let null
                Decoder(codec, mime, info.name, video.supportedWidths.upper, video.supportedHeights.upper)
            }
        }
    }

    fun decoder(codec: String): Decoder? = decoders.firstOrNull { it.codec == codec }

    fun supportsLowLatency(decoder: Decoder): Boolean = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && runCatching {
        MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.first { it.name == decoder.name }
            .getCapabilitiesForType(decoder.mimeType)
            .isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)
    }.getOrDefault(false)

    /** The full panel in the current orientation (the app always runs immersive full screen). */
    fun displayInfo(activity: Activity): JSONObject {
        val (width, height) = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val bounds = activity.windowManager.maximumWindowMetrics.bounds
            bounds.width() to bounds.height()
        } else {
            val real = DisplayMetrics()
            @Suppress("DEPRECATION")
            activity.windowManager.defaultDisplay.getRealMetrics(real)
            real.widthPixels to real.heightPixels
        }
        val metrics = activity.resources.displayMetrics
        val xdpi = metrics.xdpi.takeIf { it > 50 } ?: metrics.densityDpi.toFloat()
        val ydpi = metrics.ydpi.takeIf { it > 50 } ?: metrics.densityDpi.toFloat()
        val best = decoders.firstOrNull()
        return JSONObject().apply {
            put("pixelWidth", width)
            put("pixelHeight", height)
            put("widthMillimeters", (width / xdpi * 25.4 * 10).roundToInt() / 10.0)
            put("heightMillimeters", (height / ydpi * 25.4 * 10).roundToInt() / 10.0)
            put("refreshRate", 60.0)
            put("codecs", jsonArrayOf(decoders.map { it.codec }.ifEmpty { listOf("h264") }))
            if (best != null) {
                put("maxDecodeWidth", best.maxWidth)
                put("maxDecodeHeight", best.maxHeight)
            }
            put("orientation", if (width >= height) "landscape" else "portrait")
            put("audio", jsonArrayOf(listOf(Wire.AUDIO_CODEC)))
        }
    }

    data class Battery(val percent: Int, val charging: Boolean, val watts: Double?)

    fun battery(context: Context): Battery? {
        val intent: Intent = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED)) ?: return null
        val level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
        val scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, 100)
        if (level < 0 || scale <= 0) return null
        val status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
        val charging = status == BatteryManager.BATTERY_STATUS_CHARGING || status == BatteryManager.BATTERY_STATUS_FULL
        var watts: Double? = null
        if (charging) {
            val manager = context.getSystemService(BatteryManager::class.java)
            val current = manager?.getIntProperty(BatteryManager.BATTERY_PROPERTY_CURRENT_NOW) ?: Int.MIN_VALUE
            val millivolts = intent.getIntExtra(BatteryManager.EXTRA_VOLTAGE, 0)
            if (current != Int.MIN_VALUE && current != 0 && millivolts > 0) {
                // Vendors report microamps (spec) or milliamps, positive or negative while charging.
                val amps = if (abs(current) > 20_000) abs(current) / 1_000_000.0 else abs(current) / 1_000.0
                val value = amps * millivolts / 1000.0
                if (value in 0.1..120.0) watts = value
            }
        }
        return Battery((level * 100f / scale).roundToInt(), charging, watts)
    }
}
