package com.lagradost.macos

import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive

/**
 * Periodic catalog refresh (plan T3.9). Repository sync is otherwise only
 * user-initiated, so without this job publisher revocations would not be seen
 * and automatic updates would never run. Each top-level repository is synced
 * without user attribution (policy still applies; discovered child repositories
 * refresh through their parent while it is saved), then, when automatic updates are on, its
 * installations are updated one at a time. Never runs in safe mode or recovery.
 */
internal object BackgroundRefresh {
    const val INTERVAL_MS = 6 * 60 * 60 * 1000L
    const val INITIAL_DELAY_MS = 30_000L
    /**
     * An automatic update never replaces an extension that is in use: one
     * running a call, kept for the player, or used in the last [IN_USE_MS].
     * Replacing it stops its worker, so the next search, play or next
     * episode had to start the new version from cold (about 9 s). Held
     * updates are tried again every [DEFERRED_RETRY_MS].
     */
    const val IN_USE_MS = 15 * 60_000L
    const val DEFERRED_RETRY_MS = 20 * 60_000L

    data class Result(val at: Long, val repositories: Int, val syncFailures: Int, val updated: List<String>, val updateFailures: List<String>,
        val deferred: List<String> = emptyList())

    /** Whether an extension is in use (tests replace it). */
    @Volatile internal var inUse: (String) -> Boolean = { id -> com.lagradost.macos.worker.WorkerPool.isInUse(id, IN_USE_MS) }

    @Volatile var last: Result? = null
        private set

    /** Ends only when its own job is cancelled: a time-out inside a run is a CancellationException too. */
    suspend fun loop() {
        delay(INITIAL_DELAY_MS)
        while (true) {
            var deferred = runCatching { runOnce()?.deferred.orEmpty() }.onFailure { failure ->
                currentCoroutineContext().ensureActive()
                DaemonLog.warn("background_refresh.failed", mapOf("error" to failure.javaClass.simpleName))
            }.getOrDefault(emptyList())
            var waited = 0L
            while (deferred.isNotEmpty() && waited + DEFERRED_RETRY_MS < INTERVAL_MS) {
                delay(DEFERRED_RETRY_MS)
                waited += DEFERRED_RETRY_MS
                deferred = runCatching { updateHeld() }.onFailure { currentCoroutineContext().ensureActive() }.getOrDefault(deferred)
            }
            delay(INTERVAL_MS - waited)
        }
    }

    /** Applies automatic updates held back because their extension was in use; returns those still held. */
    suspend fun updateHeld(): List<String> {
        if (DaemonRuntime.safeMode || DaemonState.recoveryError != null || !effectiveSettings().autoUpdate) return emptyList()
        val results = RepositoryService.installations.updateAll(actor = InstallationManager.AUTO_UPDATE_ACTOR) { inUse(it.id) }
        val updated = results.count { !it.deferred && it.error == null }
        if (updated > 0) DaemonLog.info("background_refresh.held_updates", mapOf("updated" to updated))
        return results.filter { it.deferred }.map { it.name }
    }

    suspend fun runOnce(sync: suspend (String) -> Unit = { RepositoryService.sync(it, userInitiated = false) }): Result? {
        if (DaemonRuntime.safeMode || DaemonState.recoveryError != null) return null
        val repos = DaemonState.snapshot().repos
        val known = repos.map { it.url }.toSet()
        // A child whose page is no longer saved has no parent to refresh it.
        val urls = repos.filter { it.discoveredVia == null || it.discoveredVia !in known }.map { it.url }
        var syncFailures = 0
        for (url in urls) {
            try { sync(url) } catch (_: Exception) {
                currentCoroutineContext().ensureActive()
                syncFailures++ // recorded on the repository by sync itself
            }
        }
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
        return Result(System.currentTimeMillis(), urls.size, syncFailures, updated, failed, deferred).also {
            last = it
            DaemonLog.info("background_refresh.done", mapOf("repositories" to it.repositories, "syncFailures" to syncFailures,
                "updated" to updated.size, "updateFailures" to failed.size, "deferred" to deferred.size))
        }
    }

    /** Tests only. */
    internal fun resetForTest() {
        last = null
        inUse = { id -> com.lagradost.macos.worker.WorkerPool.isInUse(id, IN_USE_MS) }
    }
}
