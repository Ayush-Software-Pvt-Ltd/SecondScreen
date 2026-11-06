package app.secondscreen.android

import android.content.Context
import android.util.Log
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Logs to logcat and to a small file in app storage. Some vendors (for example MagicOS) hide app logs from logcat;
 * the file can be read with `adb shell run-as app.secondscreen.android cat files/secondscreen.log` on debug builds.
 */
object AppLog {
    private var file: File? = null
    private val format = SimpleDateFormat("HH:mm:ss.SSS", Locale.US)

    fun init(context: Context) {
        val log = File(context.filesDir, "secondscreen.log")
        if (log.length() > 1_000_000) {
            log.renameTo(File(context.filesDir, "secondscreen.old.log"))
        }
        file = log
    }

    fun i(tag: String, message: String) {
        Log.i(tag, message)
        write("I", tag, message)
    }

    fun w(tag: String, message: String, error: Throwable? = null) {
        Log.w(tag, message, error)
        write("W", tag, message + (error?.let { ": $it" } ?: ""))
    }

    fun e(tag: String, message: String, error: Throwable? = null) {
        Log.e(tag, message, error)
        write("E", tag, message + (error?.let { ": $it" } ?: ""))
    }

    @Synchronized
    private fun write(level: String, tag: String, message: String) {
        val target = file ?: return
        runCatching { target.appendText("${format.format(Date())} $level/$tag: $message\n") }
    }
}
