package com.lagradost.macos.worker

import com.lagradost.macos.AtomicFiles
import com.lagradost.macos.CloudDirs
import com.lagradost.macos.DaemonLog
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.ln
import kotlin.math.pow

/**
 * Which extensions are worth keeping running. A worker's cold start costs
 * about 9 s, so the extensions a user leans on are started ahead and kept
 * running, and the rest stop when idle as before. Each extension is ranked by:
 *
 * - how much it is used, with plays counting most and searches least (every
 *   search asks every extension), fading with a half-life of [HALF_LIFE_MS];
 * - how many library titles come from it, which the app reports;
 * - whether it was used in the last hour.
 *
 * Only while the app is used: after [WorkerPool.restAfterMs] without a call
 * nothing is kept or started. How many are kept warm follows the Mac's memory ([keepWarmCount]), and never
 * crowds the pool: warming stops while few running slots are left. An
 * extension that has never been used and has no library titles is never
 * started ahead.
 */
internal object WorkerWarmth {
    const val HALF_LIFE_MS = 7L * 24 * 60 * 60_000
    const val RECENT_MS = 60 * 60_000L
    /** Below this an extension is not started ahead: searches alone (they ask every extension) or one title page are not enough. */
    const val MIN_WARM_SCORE = 2.0
    private const val RECENT_BONUS = 4.0
    private const val MAX_TRACKED = 200

    /** Points an operation adds. */
    fun weight(op: String): Double = when (op) {
        Op.LINKS -> 3.0
        Op.DETAILS, Op.HOME -> 1.0
        Op.SEARCH -> 0.1
        else -> 0.0
    }

    @Serializable
    data class Usage(val score: Double = 0.0, val lastUsed: Long = 0L)

    @Serializable
    private data class Saved(val usage: Map<String, Usage> = emptyMap())

    private val usage = ConcurrentHashMap<String, Usage>()
    /** Library titles by provider name, as the app last reported them. */
    @Volatile var libraryTitles: Map<String, Int> = emptyMap()
    @Volatile private var dirty = false
    @Volatile internal var now: () -> Long = System::currentTimeMillis

    /**
     * Records the user asking [provider] for [op]. Called where a request
     * from the app arrives, not for every call to a worker: the library's
     * background fill, episode checks, a resting pointer and the extension
     * test load pages too, and counting those ranked an extension by the
     * size of its old library instead of by use. Built-in providers have no
     * worker to keep running.
     */
    fun recordUse(provider: com.lagradost.cloudstream3.MainAPI, op: String) {
        (provider as? RemoteProvider)?.let { recordUse(it.handle.installationId, op) }
    }

    fun recordUse(installationId: String, op: String) {
        val points = weight(op)
        if (points <= 0.0) return
        val at = now()
        usage.compute(installationId) { _, previous -> Usage(decayed(previous, at) + points, at) }
        dirty = true
        if (usage.size > MAX_TRACKED) {
            usage.entries.minByOrNull { decayed(it.value, at) }?.let { usage.remove(it.key) }
        }
    }

    fun forget(installationId: String) {
        if (usage.remove(installationId) != null) dirty = true
    }

    private fun decayed(value: Usage?, at: Long): Double {
        value ?: return 0.0
        val age = (at - value.lastUsed).coerceAtLeast(0)
        return value.score * 0.5.pow(age.toDouble() / HALF_LIFE_MS)
    }

    /** The extension's rank score; [providerNames] are its providers, matched against the library. */
    fun score(installationId: String, providerNames: Collection<String>, at: Long = now()): Double {
        val use = usage[installationId]
        val titles = providerNames.sumOf { libraryTitles[it] ?: 0 }
        val recent = if (use != null && at - use.lastUsed <= RECENT_MS) RECENT_BONUS else 0.0
        return decayed(use, at) + 2.0 * ln(1.0 + titles) / ln(2.0) + recent
    }

    /** Extensions kept running by this Mac's memory: about 300 MB each. */
    fun keepWarmCount(physicalBytes: Long?, maxRunning: Int): Int {
        val gib = 1024L * 1024 * 1024
        val byMemory = when {
            physicalBytes == null -> 2
            physicalBytes < 12 * gib -> 2
            physicalBytes < 24 * gib -> 3
            else -> 5
        }
        // Leave room for the extensions a search or a play needs on top.
        return byMemory.coerceAtMost((maxRunning - 2).coerceAtLeast(1))
    }

    /** [handles] best first: score, then most recently used. */
    fun ranked(handles: Collection<WorkerHandle>, at: Long = now()): List<WorkerHandle> =
        handles.map { it to score(it.installationId, it.record.providerNames, at) }
            .sortedWith(compareByDescending<Pair<WorkerHandle, Double>> { it.second }.thenByDescending { it.first.lastUsed })
            .map { it.first }

    /** The installed extensions to start ahead now: ranked, worth it, stopped. */
    fun toWarm(handles: Collection<WorkerHandle>, keep: Int, running: Int, maxRunning: Int, at: Long = now()): List<WorkerHandle> {
        val room = (maxRunning - 1 - running).coerceAtLeast(0)
        return ranked(handles.filter { !it.retired }, at).take(keep)
            .filter { !it.running && !it.restless && score(it.installationId, it.record.providerNames, at) >= MIN_WARM_SCORE }
            .take(room)
    }

    // ---- Persistence: a small file in the engine's state folder.

    private val json = Json { ignoreUnknownKeys = true }
    private val file: File get() = File(CloudDirs.stateDir, "worker-usage.json")

    /**
     * Reads the saved usage. Uses recorded since the engine started (it loads
     * once the extensions are restored, after the app's first requests) are
     * added to the saved ones, not replaced by them.
     */
    fun load() {
        runCatching {
            val stored = file.takeIf { it.isFile && it.length() < 1_000_000 } ?: return
            val saved = json.decodeFromString(Saved.serializer(), stored.readText()).usage.entries.take(MAX_TRACKED)
            val at = now()
            for ((id, value) in saved) {
                if (value.score.isNaN() || value.score < 0) continue
                usage.merge(id, value) { current, old -> Usage(decayed(current, at) + decayed(old, at), maxOf(current.lastUsed, old.lastUsed)) }
            }
        }
    }

    /** Writes usage when it changed; also called as the engine stops, so the last minutes of use are kept. */
    fun save() {
        if (!dirty) return
        dirty = false
        runCatching { AtomicFiles.write(file.toPath(), json.encodeToString(Saved.serializer(), Saved(usage.toMap())).toByteArray()) }
            .onFailure { dirty = true }
    }

    /**
     * Started once the installed extensions are restored: after [startDelayMs]
     * (Home's own provider starts first) and then every [intervalMs], starts the
     * best-ranked stopped extensions one at a time, and saves usage.
     */
    fun start(scope: CoroutineScope, handles: () -> Collection<WorkerHandle>, startDelayMs: Long = 20_000, intervalMs: Long = 10 * 60_000L) {
        load()
        installed = handles
        scope.launch {
            delay(startDelayMs)
            while (true) {
                runCatching { warmNow(handles()) }
                save()
                delay(intervalMs)
            }
        }
    }

    @Volatile private var installed: () -> Collection<WorkerHandle> = { emptyList() }

    /** The app is used again after a rest ([WorkerPool.isResting]): what it leans on starts now, not at the next interval. */
    internal suspend fun wake() {
        runCatching { warmNow(installed()) }
    }

    private suspend fun warmNow(handles: Collection<WorkerHandle>) {
        val pool = WorkerPool
        if (pool.isShuttingDown || pool.isResting()) return
        for (handle in toWarm(handles, pool.keepWarm, pool.runningCount(), pool.maxRunning)) {
            if (pool.runningCount() >= pool.maxRunning - 1) break
            DaemonLog.info("worker.warm_ranked", mapOf("installation" to handle.installationId))
            // One at a time: each start is CPU-heavy for a few seconds.
            runCatching { handle.ensure(waitForCapacity = false) }
        }
    }

    /** Tests only. */
    internal fun resetForTest() {
        usage.clear()
        libraryTitles = emptyMap()
        dirty = false
        now = System::currentTimeMillis
        installed = { emptyList() }
    }
}
