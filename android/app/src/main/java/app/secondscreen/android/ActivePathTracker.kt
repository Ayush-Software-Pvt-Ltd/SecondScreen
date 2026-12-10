package app.secondscreen.android

/**
 * Remembers which path the Mac was told to send video over. The Mac only streams after an ACTIVATE for a path, and a
 * path that leaves the ready state (it closed, or the Mac restarted and the path greets again) starts a new Mac
 * session that has not been activated, so it must be [forget]-ten and activated again once it is ready.
 */
class ActivePathTracker<T : Any> {
    var current: T? = null
        private set

    /** Makes [best] the active path; true when it still has to be activated. */
    fun select(best: T): Boolean {
        if (best === current) return false
        current = best
        return true
    }

    fun forget(path: T) {
        if (current === path) current = null
    }

    fun clear() {
        current = null
    }
}
