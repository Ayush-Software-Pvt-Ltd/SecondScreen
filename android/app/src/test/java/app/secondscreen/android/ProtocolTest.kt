package app.secondscreen.android

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer

class ProtocolTest {
    @Test
    fun framingRoundTrip() {
        val output = ByteArrayOutputStream()
        val writer = MessageWriter(output)
        writer.write(Wire.PING, BinaryMessages.ping(42))
        writer.write(Wire.BYE, "bye".toByteArray())
        val reader = MessageReader(ByteArrayInputStream(output.toByteArray()))
        val ping = reader.read()
        assertEquals(Wire.PING, ping.type)
        assertEquals(42L, BinaryMessages.parsePing(ping.payload))
        val bye = reader.read()
        assertEquals(Wire.BYE, bye.type)
        assertEquals("bye", String(bye.payload))
    }

    /** Same bytes the Mac's VideoFramePacket.serialized() produces (see the Swift ProtocolTests). */
    @Test
    fun parsesVideoFramePacket() {
        val nal = byteArrayOf(0, 0, 0, 3, 0x26, 0x01, 0x7F, 0, 0, 0, 2, 0x02, 0x03)
        val vps = byteArrayOf(0x40, 0x01, 0x0C)
        val sps = byteArrayOf(0x42, 0x01)
        val buffer = ByteBuffer.allocate(4 + 8 + 8 + 1 + 1 + 2 + vps.size + 2 + sps.size + nal.size)
        buffer.putInt(7).putLong(1234).putLong(99_000).put(1).put(2)
        buffer.putShort(vps.size.toShort()).put(vps).putShort(sps.size.toShort()).put(sps).put(nal)
        val packet = VideoFramePacket.parse(buffer.array())
        assertEquals(7L, packet.streamId)
        assertEquals(1234L, packet.frameId)
        assertEquals(99_000L, packet.captureTimeNanos)
        assertTrue(packet.isKeyframe)
        assertEquals(2, packet.parameterSets.size)
        assertArrayEquals(vps, packet.parameterSets[0])
        assertEquals(nal.size, packet.nalLength)

        NalUnits.toAnnexBInPlace(packet.nalData, packet.nalOffset)
        val converted = packet.nalData.copyOfRange(packet.nalOffset, packet.nalData.size)
        assertArrayEquals(byteArrayOf(0, 0, 0, 1, 0x26, 0x01, 0x7F, 0, 0, 0, 1, 0x02, 0x03), converted)
    }

    @Test
    fun skipsStaleBytesBeforeSyncMarker() {
        val output = ByteArrayOutputStream()
        output.write(byteArrayOf(9, 8, 'S'.code.toByte(), 'E'.code.toByte(), 7)) // stale tail with a false start
        output.write(Wire.SYNC_MARKER)
        MessageWriter(output).write(Wire.HELLO, "{}".toByteArray())
        val reader = MessageReader(AccessoryInputStream(ByteArrayInputStream(output.toByteArray())))
        assertEquals(5L, reader.skipToSyncMarker())
        assertEquals(Wire.HELLO, reader.read().type)
    }

    @Test
    fun reportsSyncMarkerAtMessageBoundary() {
        val output = ByteArrayOutputStream()
        MessageWriter(output).write(Wire.PING, BinaryMessages.ping(1))
        output.write(Wire.SYNC_MARKER)
        MessageWriter(output).write(Wire.HELLO, "{}".toByteArray())
        val reader = MessageReader(ByteArrayInputStream(output.toByteArray()))
        assertEquals(Wire.PING, reader.read().type)
        assertEquals(Wire.SYNC, reader.read().type)
        assertEquals(Wire.HELLO, reader.read().type)
    }

    @Test(expected = ProtocolException::class)
    fun rejectsUnknownMessageType() {
        MessageReader(ByteArrayInputStream(byteArrayOf(0x7E, 0, 0, 0, 0))).read()
    }

    @Test
    fun accessoryStreamAlwaysRequestsFullTransfers() {
        val requested = ArrayList<Int>()
        val source = object : java.io.InputStream() {
            var remaining = 40_000
            override fun read() = throw UnsupportedOperationException()
            override fun read(b: ByteArray, off: Int, len: Int): Int {
                requested.add(len)
                if (remaining == 0) return -1
                val count = minOf(len, remaining, 10_000)
                remaining -= count
                return count
            }
        }
        val stream = AccessoryInputStream(source)
        val sink = ByteArray(25_000)
        var total = 0
        while (true) {
            val count = stream.read(sink, 0, sink.size)
            if (count < 0) break
            total += count
        }
        assertEquals(40_000, total)
        assertTrue(requested.all { it == AccessoryInputStream.TRANSFER_SIZE })
    }

    @Test
    fun annexBParameterSets() {
        val result = NalUnits.annexB(listOf(byteArrayOf(1, 2), byteArrayOf(3)))
        assertArrayEquals(byteArrayOf(0, 0, 0, 1, 1, 2, 0, 0, 0, 1, 3), result)
    }

    @Test(expected = ProtocolException::class)
    fun rejectsCorruptNalLength() {
        val data = byteArrayOf(0, 0, 0, 9, 1, 2)
        NalUnits.toAnnexBInPlace(data, 0)
    }

    @Test
    fun clockSyncPrefersShortestRoundTrip() {
        val clock = ClockSync()
        clock.add(pingSentAt = 1_000, remoteRespondedAt = 10_600, receivedAt = 2_000) // rtt 1000, offset 9100
        clock.add(pingSentAt = 5_000, remoteRespondedAt = 14_150, receivedAt = 5_100) // rtt 100, offset 9100
        assertEquals(9_100L, clock.offset)
        assertEquals(5_000L, clock.localTime(14_100))
    }
}
