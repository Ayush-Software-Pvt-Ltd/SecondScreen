package app.secondscreen.android

import android.os.ParcelFileDescriptor
import java.io.BufferedInputStream
import java.io.Closeable
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket

/** A reliable byte stream to the Mac. */
interface Transport : Closeable {
    val input: InputStream
    val output: OutputStream
    val description: String
}

/**
 * Reads from the accessory driver in fixed 16 KiB requests (the driver's transfer size); any other request size can
 * fail with EINVAL on some kernels. Callers' reads of any size are served from the internal buffer.
 */
class AccessoryInputStream(private val source: InputStream) : InputStream() {
    private val buffer = ByteArray(TRANSFER_SIZE)
    private var position = 0
    private var limit = 0

    override fun read(): Int {
        if (!fill()) return -1
        return buffer[position++].toInt() and 0xFF
    }

    override fun read(target: ByteArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        if (!fill()) return -1
        val count = minOf(length, limit - position)
        System.arraycopy(buffer, position, target, offset, count)
        position += count
        return count
    }

    override fun available(): Int = limit - position

    override fun close() = source.close()

    private fun fill(): Boolean {
        while (position >= limit) {
            val count = source.read(buffer, 0, TRANSFER_SIZE)
            if (count < 0) return false
            position = 0
            limit = count
        }
        return true
    }

    companion object {
        const val TRANSFER_SIZE = 16 * 1024
    }
}

/** Android Open Accessory bulk endpoints. */
class AccessoryTransport(private val descriptor: ParcelFileDescriptor) : Transport {
    private val fileInput = FileInputStream(descriptor.fileDescriptor)
    override val input: InputStream = AccessoryInputStream(fileInput)
    override val output: OutputStream = FileOutputStream(descriptor.fileDescriptor)
    override val description = "USB"

    override fun close() {
        // Closing the descriptor unblocks a pending read with an IOException.
        runCatching { descriptor.close() }
        runCatching { fileInput.close() }
        runCatching { output.close() }
    }
}

/**
 * TCP to the Mac: over Wi-Fi (wrapped in NoiseTransport), or the developer connection (emulator via 10.0.2.2, or
 * `adb reverse tcp:47800 tcp:47800`).
 */
class TcpTransport(address: InetSocketAddress) : Transport {
    constructor(host: String, port: Int) : this(InetSocketAddress(host, port))

    private val socket = Socket().apply {
        tcpNoDelay = true
        keepAlive = true
        // DSCP AF41: Wi-Fi access points put it in the video queue.
        runCatching { trafficClass = 0x88 }
        connect(address, 5_000)
        soTimeout = 8_000 // until the handshake completes
    }
    override val input: InputStream = BufferedInputStream(socket.getInputStream(), 64 * 1024)
    override val output: OutputStream = socket.getOutputStream()
    override val description = "TCP ${address.hostString}:${address.port}"

    /** After the handshake, reads block until data arrives; liveness is handled by heartbeats. */
    fun setHandshakeDone() {
        socket.soTimeout = 0
    }

    override fun close() {
        runCatching { socket.close() }
    }
}
