package com.lagradost.macos

/**
 * SEC-08: Synchronizes daemon control plane with native application lock state.
 * When locked:
 * - In-memory clearance cookies in [SolveBridge] are purged.
 * - Incoming data and provider requests are rejected with 423 Locked, except
 *   the routes that [staysOpen] names and relay reads: downloads continue behind the lock.
 */
object DaemonLock {
    private val downloadPaths = setOf("/links", "/links/verify/start", "/links/verify/stop", "/media/relay", "/media/relay/revoke")

    /**
     * What finding a download's links may need from the app: an anti-bot check
     * or a page in an offscreen web view. They carry task ids and addresses an
     * extension asked for, never the library. A changed network carries nothing.
     */
    private val linkSupportPaths = setOf(
        "/solve/pending", "/solve-callback", "/solve-failed",
        "/media/pending", "/media/observe", "/media/complete",
        "/webview/pending", "/webview/complete", "/webview/event", "/webview/egress",
        "/network/changed",
    )

    /** Routes that answer while the app is locked or its state awaits recovery; `/lock` itself is how it unlocks. */
    fun staysOpen(path: String): Boolean = path == "/lock" || path in downloadPaths || path in linkSupportPaths

    @Volatile
    var isLocked: Boolean = false
        private set

    fun setLocked(locked: Boolean) {
        isLocked = locked
        if (locked) {
            // The app closes the player behind the lock: nothing stays pinned.
            com.lagradost.macos.worker.WorkerPool.unpinAll()
            SolveBridge.clearCachedCookies()
            DaemonLog.info("app.locked", mapOf("action" to "purge_caches"))
        } else {
            DaemonLog.info("app.unlocked", emptyMap())
        }
    }

    /** Reset state for tests. */
    internal fun resetForTest() {
        isLocked = false
    }
}
