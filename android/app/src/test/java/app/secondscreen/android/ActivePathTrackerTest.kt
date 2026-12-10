package app.secondscreen.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ActivePathTrackerTest {
    @Test
    fun activatesOnceWhileThePathStaysActive() {
        val tracker = ActivePathTracker<String>()
        val usb = "usb"
        assertTrue(tracker.select(usb))
        assertFalse(tracker.select(usb))
        assertEquals(usb, tracker.current)
    }

    @Test
    fun activatesAgainAfterThePathLeftReady() {
        // The Mac restarted: the same USB path says hello again, goes back to ready and must be activated again.
        val tracker = ActivePathTracker<String>()
        val usb = "usb"
        assertTrue(tracker.select(usb))
        tracker.forget(usb)
        assertNull(tracker.current)
        assertTrue(tracker.select(usb))
    }

    @Test
    fun forgettingAnotherPathKeepsTheActiveOne() {
        val tracker = ActivePathTracker<String>()
        tracker.select("usb")
        tracker.forget("wifi")
        assertEquals("usb", tracker.current)
        assertTrue(tracker.select("wifi"))
    }
}
