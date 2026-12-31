package com.lagradost.macos.worker

import com.lagradost.macos.ArtifactStore
import com.lagradost.macos.CloudDirs
import com.lagradost.macos.DaemonLog
import com.lagradost.macos.DaemonRuntime
import com.lagradost.macos.OperationHealth
import com.lagradost.macos.PluginBridge
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import java.io.File

/**
 * An app update can change how extensions are translated, and the first use of
 * each one then takes 7 to 13 seconds. The translations it made stale are made
 * anew soon after the launch instead: one at a time, those used last first, and
 * only while nothing plays and no extension works. One that fails is left to its
 * first use.
 */
internal object StaleTranslations {
    private const val START_DELAY_MS = 10_000L

    fun start() {
        if (DaemonRuntime.safeMode) return
        WorkerPool.scope.launch {
            delay(START_DELAY_MS)
            renew(PluginBridge.getAllLoadedDescriptors().mapNotNull { (it.plugin as? WorkerPlugin)?.handle })
        }
    }

    internal suspend fun renew(handles: List<WorkerHandle>, recheckMs: Long = 5_000) {
        val due = handles.filter(::isStale).sortedWith(compareByDescending<WorkerHandle> { handle ->
            OperationHealth.forGeneration(handle.installationId, handle.record.generation).firstOrNull { it.ok }?.at
        }.thenByDescending { it.record.installedAt })
        for (handle in due) {
            while (WorkerPool.isBusy()) delay(recheckMs)
            if (WorkerPool.isShuttingDown) return
            if (handle.retired || handle.running || !isStale(handle)) continue
            val began = System.nanoTime()
            val started = runCatching { handle.ensure(waitForCapacity = false) }
            currentCoroutineContext().ensureActive()
            DaemonLog.info("worker.translate_ahead", mapOf("installation" to handle.installationId,
                "ms" to (System.nanoTime() - began) / 1_000_000, "ok" to started.isSuccess))
            WorkerPool.stopIfIdle(handle)
        }
    }

    /** Translated once, but not by this version of the app. */
    private fun isStale(handle: WorkerHandle): Boolean = handle.record.jarHashes.isNotEmpty() &&
        !File(CloudDirs.home, "workers/${handle.installationId}/cache/plugins/${ArtifactStore.translationKey(handle.record.artifactHash)}.jar").isFile
}
