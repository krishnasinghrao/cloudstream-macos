package com.lagradost.macos

import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive

/**
 * Periodic catalog refresh. Repository sync is otherwise only
 * user-initiated, so without this job publisher revocations would not be seen
 * and automatic updates would never run. Each top-level repository is synced
 * without user attribution (policy still applies; discovered child repositories
 * refresh through their parent while it is saved) once its catalog is [INTERVAL_MS]
 * old, however often the app is opened. Then, when automatic updates are on, its
 * installations are updated one at a time. Never runs in safe mode or recovery.
 */
internal object BackgroundRefresh {
    const val INTERVAL_MS = 6 * 60 * 60 * 1000L
    const val INITIAL_DELAY_MS = 30_000L
    /**
     * How often it looks whether something is due. A repository that failed is
     * asked again after this long, and an update that waited is tried again:
     * it never replaces an extension that runs a call or is kept for the player.
     */
    const val CHECK_MS = 20 * 60_000L

    data class Result(val at: Long, val repositories: Int, val syncFailures: Int, val updated: List<String>, val updateFailures: List<String>,
        val deferred: List<String> = emptyList())

    /** Whether an extension is in use (tests replace it). */
    @Volatile internal var inUse: (String) -> Boolean = { id -> com.lagradost.macos.worker.WorkerPool.isInUse(id) }

    /** The last run that synced or updated something. */
    @Volatile var last: Result? = null
        private set

    /** Updates may be due without a sync: at the first run, and while one waits for its extension. */
    @Volatile private var updatesDue = true

    /** Ends only when its own job is cancelled: a time-out inside a run is a CancellationException too. */
    suspend fun loop() {
        delay(INITIAL_DELAY_MS)
        while (true) {
            runCatching { runOnce() }.onFailure { failure ->
                currentCoroutineContext().ensureActive()
                DaemonLog.warn("background_refresh.failed", mapOf("error" to failure.javaClass.simpleName))
            }
            delay(CHECK_MS)
        }
    }

    /** Also due when the clock was set back past the last time. */
    private fun isDue(repo: DaemonState.PersistedRepository, now: Long) =
        now - repo.lastSyncedAt !in 0 until INTERVAL_MS && now - repo.lastAttemptAt !in 0 until CHECK_MS

    /** Null when nothing was synced or updated. */
    suspend fun runOnce(now: Long = System.currentTimeMillis(),
        sync: suspend (String) -> Unit = { RepositoryService.sync(it, userInitiated = false) }): Result? {
        if (DaemonRuntime.safeMode || DaemonState.recoveryError != null) return null
        val repos = DaemonState.snapshot().repos
        val known = repos.map { it.url }.toSet()
        // A child whose page is no longer saved has no parent to refresh it.
        val topLevel = repos.filter { it.discoveredVia == null || it.discoveredVia !in known }
        val urls = topLevel.filter { isDue(it, now) }.map { it.url }
        var syncFailures = 0
        for (url in urls) {
            try { sync(url) } catch (_: Exception) {
                currentCoroutineContext().ensureActive()
                syncFailures++ // recorded on the repository by sync itself
            }
        }
        if (urls.isEmpty() && !updatesDue) return null
        val updated = mutableListOf<String>()
        val failed = mutableListOf<String>()
        val deferred = mutableListOf<String>()
        if (effectiveSettings().autoUpdate) {
            for (result in RepositoryService.installations.updateAll(actor = InstallationManager.AUTO_UPDATE_ACTOR) { inUse(it.id) }) {
                when {
                    result.deferred -> deferred += result.name
                    result.error == null -> updated += result.name
                    else -> failed += result.name
                }
            }
        }
        updatesDue = deferred.isNotEmpty()
        // One that only waited is no result.
        if (urls.isEmpty() && updated.isEmpty() && failed.isEmpty()) return null
        return Result(System.currentTimeMillis(), urls.size, syncFailures, updated, failed, deferred).also {
            // The app announces the updates of the last result; a run without any must not hide them.
            if (updated.isNotEmpty() || last?.updated.isNullOrEmpty()) last = it
            DaemonLog.info("background_refresh.done", mapOf("repositories" to it.repositories, "notDue" to topLevel.size - urls.size,
                "syncFailures" to syncFailures, "updated" to updated.size, "updateFailures" to failed.size, "deferred" to deferred.size))
        }
    }

    /** Tests only. */
    internal fun resetForTest() {
        last = null
        updatesDue = true
        inUse = { id -> com.lagradost.macos.worker.WorkerPool.isInUse(id) }
    }
}
