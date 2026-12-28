package com.lagradost.macos.worker

import com.lagradost.cloudstream3.MainAPI
import com.lagradost.cloudstream3.TvType
import com.lagradost.cloudstream3.VPNStatus
import com.lagradost.cloudstream3.plugins.BasePlugin
import com.lagradost.macos.ArtifactStore
import com.lagradost.macos.AtomicFiles
import com.lagradost.macos.CloudDirs
import com.lagradost.macos.DaemonLog
import com.lagradost.macos.DaemonState
import com.lagradost.macos.ExtensionRuntime
import com.lagradost.macos.NetworkSetup
import com.lagradost.macos.PluginBridge
import com.lagradost.macos.PreparedExtension
import com.lagradost.macos.ProviderOverrides
import com.lagradost.macos.SafeFiles
import com.lagradost.macos.SolveBridge
import com.lagradost.macos.URLSanitizer
import com.lagradost.macos.models.DetailsDto
import com.lagradost.macos.models.HomePageDto
import com.lagradost.macos.models.HomePageListDto
import com.lagradost.macos.models.LinksResponseDto
import com.lagradost.macos.models.SearchResultDto
import com.lagradost.macos.models.StreamLinkDto
import com.lagradost.macos.models.SubtitleDto
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.KSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.JsonElement
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.concurrent.ConcurrentHashMap

/**
 * One installation generation hosted by a worker process. The worker starts on
 * first use (or immediately when metadata must be learned) and can be stopped
 * and restarted transparently until the generation is retired.
 */
internal class WorkerHandle(
    val record: DaemonState.InstalledExtension,
    private val artifact: File,
    private val launcher: WorkerLauncher,
    private val reuseTranslation: Boolean,
    /** Leaves room for the wait for a slot and the launch, so that INIT's own deadline ends a start that hangs. */
    private val startupTimeoutMs: Long = INIT_TIMEOUT_MS + WorkerPool.DEFAULT_CAPACITY_WAIT_MS + 5_000,
    private val homePreparation: (() -> File)? = null,
    private val workerCommand: (File, File) -> List<String> = { home, file ->
        WorkerPool.heapFor(record.id, record.artifactHash)?.let { launcher.command(home, file, it) } ?: launcher.command(home, file)
    },
    private val initTimeoutMs: Long = INIT_TIMEOUT_MS,
) {
    private val lifecycleLock = Any()
    /** Its worker was stopped for working while nobody asked it for anything: not started ahead until it is asked again. */
    @Volatile var restless = false
    private val callers = java.util.concurrent.atomic.AtomicInteger()
    val awaitingOrActiveCalls: Int get() = callers.get()
    private val expected = java.util.concurrent.atomic.AtomicInteger()
    /** A call is about to come: a search that asks this extension still has it in its queue. */
    val expectsCall: Boolean get() = expected.get() > 0
    /** When a title of this extension was last opened or resolved, 0 before: its next call likely comes from the same title. */
    @Volatile var lastTitleUse = 0L
        private set

    /** One queued call ([expectCall]); closing it twice does nothing. */
    inner class ExpectedCall internal constructor() : AutoCloseable {
        private val open = java.util.concurrent.atomic.AtomicBoolean(true)
        override fun close() {
            if (!open.compareAndSet(true, false)) return
            expected.decrementAndGet()
            WorkerPool.changed()
        }
    }

    /**
     * Says that a call will follow, until the returned value is closed: the
     * pool then stops another worker rather than this one, which would only
     * be started again a moment later.
     */
    fun expectCall(): ExpectedCall {
        expected.incrementAndGet()
        return ExpectedCall()
    }
    @Volatile private var client: WorkerClient? = null
    /** The stderr tail of the last worker that exited, so a crash can still be diagnosed. */
    @Volatile private var exitedStderr: List<String> = emptyList()
    @Volatile var retired = false
        private set
    @Volatile var initResult: InitResult? = null
        private set
    /**
     * The names of the providers the app was given for this generation, or null
     * until the first start of one whose receipt lists nothing. A start that
     * registers others does not change them: the app keeps calling these until
     * the generation is replaced.
     */
    @Volatile private var givenProviders: Set<String>? = record.providerDescriptors
        .takeIf { it.isNotEmpty() || record.extractorDescriptors.isNotEmpty() }?.map { it.name }?.toSet()
    /** The last start registered others: the next one with the known ones says so too. */
    @Volatile private var differenceReported = false
    /** The HTTP cache size the running worker was started with; it keeps that one (see [sendNetwork]). */
    @Volatile private var startedCacheMb = 0

    val installationId: String get() = record.id
    val running: Boolean get() = client?.alive == true
    val activeCalls: Int get() = client?.activeCalls ?: 0
    val lastUsed: Long get() = client?.lastUsed ?: 0L
    val pid: Long? get() = client?.takeIf { it.alive }?.pid

    /** The running worker's last stderr lines, else those of the last one that exited; redacted. */
    fun recentStderr(): List<String> = client?.recentStderr()?.takeIf { it.isNotEmpty() } ?: exitedStderr

    /** Starts are shared and run outside any caller's scope, so a caller's own
     * deadline never cancels (and kills) a worker that is still loading. */
    @Volatile private var starting: kotlinx.coroutines.Deferred<WorkerClient>? = null
    /** Callers waiting for [starting]; guarded by [lifecycleLock]. */
    private var awaitingStart = 0

    /**
     * True once nobody waits for the start any more (a search replaced while
     * typing). Asked by a start that has no slot yet: it must not stop another
     * extension's worker for nobody. The next caller begins a new start.
     */
    internal fun abandonsStart(): Boolean = synchronized(lifecycleLock) {
        (awaitingStart == 0).also { if (it) starting = null }
    }

    private val partsReported = java.util.concurrent.atomic.AtomicBoolean(false)

    /**
     * The running worker, starting it if needed. [waitForCapacity] false refuses
     * at once when the pool is full instead of waiting [WorkerPool.capacityWaitMs].
     * One in-flight start is shared by every caller, so the wait policy of the
     * caller that began it applies to all of them; a nested caller that joins a
     * waiting start may wait, which is never worse than its own fast refusal.
     * A start in progress goes before a worker it has already published, which
     * may still be waiting for the settings changed since it was launched.
     */
    suspend fun ensure(waitForCapacity: Boolean = true): WorkerClient {
        val start = synchronized(lifecycleLock) {
            check(!retired) { "This extension version was replaced or removed." }
            val shared = starting?.takeIf { !it.isCompleted } ?: run {
                client?.takeIf { it.acceptingCalls }?.let { return it }
                WorkerPool.scope.async { startWithEnoughMemory(waitForCapacity) }.also { starting = it }
            }
            awaitingStart++
            shared
        }
        return try { start.await() } catch (stopped: CancellationException) {
            // The caller's own cancellation or deadline goes on as it is. The
            // shared start ending is this extension's failure: as a
            // cancellation it would end everything the caller does, such as a
            // search across every other extension.
            currentCoroutineContext().ensureActive()
            throw if (stopped is TimeoutCancellationException) {
                WorkerFailure(WorkerFailure.Kind.TIMEOUT, "The extension took too long to start.")
            } else {
                WorkerFailure(WorkerFailure.Kind.CRASHED, "The extension was stopped while starting.")
            }
        } finally {
            synchronized(lifecycleLock) { awaitingStart-- }
        }
    }

    /**
     * An extension that ran out of memory while loading is started once more at
     * once with the raised cap: every start with the default one would end the
     * same way, and nothing else would ask for it again.
     */
    private suspend fun startWithEnoughMemory(waitForCapacity: Boolean): WorkerClient {
        val raisedBefore = WorkerPool.heapFor(record.id, record.artifactHash) != null
        return try {
            withTimeout(startupTimeoutMs) { start(waitForCapacity) }
        } catch (failure: WorkerFailure) {
            if (failure.code != WorkerFailure.OUT_OF_MEMORY || raisedBefore || retired) throw failure
            // Admission waits for the old process's exit, which raises the cap.
            withTimeout(startupTimeoutMs) { start(waitForCapacity) }
        }
    }

    private suspend fun start(waitForCapacity: Boolean): WorkerClient {
        // Nothing asks for a worker in safe mode; whatever still does runs no extension code.
        if (com.lagradost.macos.DaemonRuntime.safeMode) error("Safe mode is on; extensions are not started.")
        if (!launcher.sandboxed && com.lagradost.macos.DaemonRuntime.policy.requireSandbox) {
            throw com.lagradost.macos.PolicyException("Your organization requires extensions to run in the macOS sandbox, which is not available on this Mac.")
        }
        var reservation: WorkerPool.Reservation? = null
        var started: WorkerClient? = null
        var published = false
        var withdrawEgress: () -> Unit = {}
        // What this generation's last start learned. The receipt this handle
        // was built from never changes, so it still says what was known before.
        val known = initResult
        val current = if (known == null) record
            else record.copy(jarHashes = known.jarHashes, compatibility = known.compatibility ?: record.compatibility)
        // How much of a first request is the extension's own start.
        val begun = System.nanoTime()
        try {
            currentCoroutineContext().ensureActive()
            val slot = WorkerPool.admit(this, if (waitForCapacity) WorkerPool.capacityWaitMs else 0L).also { reservation = it }
            val admitted = System.nanoTime()
            val home = homePreparation?.invoke() ?: prepareHome()
            val prepared = System.nanoTime()
            currentCoroutineContext().ensureActive()
            check(!retired) { "This extension version was replaced or removed." }
            // Its own way out, which ends with the process.
            val proxy = WorkerEgressProxy.active
            val egress = proxy.issue(record.id)
            withdrawEgress = { proxy.revoke(egress) }
            // Of this process alone: an old one ending late must not close the WebViews of its successor.
            val views = "${record.id}:${java.util.UUID.randomUUID()}"
            val worker = WorkerClient(record.id, workerCommand(home, artifact), launcher.workingDirectory(home), launcher.environment(home),
                // The worker's agent is not used: the app's WebKit always solves as SolveBridge.SOLVER_USER_AGENT.
                solve = { request -> SolveBridge.solveForWorker(request.targetUrl, record.id) },
                extract = { request -> com.lagradost.macos.ExtractorRouter.answer(record.id, request) },
                resolveMedia = { spec -> com.lagradost.macos.MediaResolveBridge.resolve(spec) },
                webView = { request -> com.lagradost.macos.WebViewSessionBridge.handle(views, request) },
                onExit = { exited, expected, reason ->
                    // Its WebViews end with the process that drove them.
                    com.lagradost.macos.WebViewSessionBridge.release(views)
                    proxy.revoke(egress)
                    exitedStderr = exited.recentStderr()
                    synchronized(lifecycleLock) { if (client === exited) client = null }
                    // Before the slot is free: the next start reads it.
                    val raised = exited.outOfMemory && WorkerPool.raiseHeap(record.id, record.artifactHash)
                    WorkerPool.release(slot)
                    // A first shortage while loading is answered with another start, so it doesn't count.
                    val startsAgain = raised && !synchronized(lifecycleLock) { published }
                    if (!expected && !retired && !startsAgain) WorkerPool.recordCrash(record.id, record.generation, reason)
                },
                onRecycleDue = { WorkerPool.recycleIfIdle(this) }).also { started = it }
            check(WorkerPool.attach(slot, worker)) { "The extension startup was stopped." }
            val network = NetworkSetup.current
            startedCacheMb = network.httpCacheMb
            val providerConfig = ProviderOverrides.workerConfig(record.id)
            val request = InitRequest(current, artifact.canonicalPath, reuseTranslation || current.jarHashes.isNotEmpty(),
                network, providerConfig, egress = egress)
            val spawned = System.nanoTime()
            val answer = try {
                worker.call(Op.INIT, FrameCodec.json.encodeToJsonElement(InitRequest.serializer(), request), initTimeoutMs)
            } catch (failure: WorkerFailure) {
                // Killed before the planned stop below, which would make this
                // look like an ordinary exit: an extension that hangs on every
                // load must use up its crash budget.
                if (failure.kind == WorkerFailure.Kind.TIMEOUT) worker.kill("The extension did not finish loading in time.")
                throw failure
            }
            val result = FrameCodec.json.decodeFromJsonElement(InitResult.serializer(), answer)
            val initialized = System.nanoTime()
            validate(result)
            currentCoroutineContext().ensureActive()
            if (result.jarHashes != current.jarHashes) WorkerPool.onTranslation(record.id, record.generation, result.jarHashes)
            result.compatibility?.takeIf { it != current.compatibility }?.let { WorkerPool.onAssessment(record.id, record.generation, it) }
            synchronized(lifecycleLock) {
                check(!retired && WorkerPool.publish(slot, worker)) { "The extension startup was stopped." }
                initResult = result
                client = worker
                published = true
            }
            val now = System.nanoTime()
            DaemonLog.info("worker.started", mapOf("installation" to record.id, "extension" to record.internalName, "pid" to worker.pid, "sandboxed" to launcher.sandboxed,
                // ms: from the request for a worker to its first answer;
                // waitMs: the part spent waiting for a free slot.
                "ms" to (now - begun) / 1_000_000, "waitMs" to (admitted - begun) / 1_000_000,
                // ms since this extension's last process ended, absent for the
                // first start: a small one is a restart that wasn't needed.
                "sinceStopMs" to WorkerPool.sinceStop(record.id, before = begun),
                // Where the rest went: preparing its home, launching the
                // process, the INIT call (which waits for the JVM to boot), and
                // the worker's own account of that call (boot, network,
                // runtime, load), so a slow start can be traced to its part.
                "homeMs" to (prepared - admitted) / 1_000_000, "spawnMs" to (spawned - prepared) / 1_000_000,
                "initMs" to (initialized - spawned) / 1_000_000) +
                result.phasesMs.entries.associate { (name, ms) -> "${name}Ms" to ms })
            // Said once for a version: every later start of it lacks the same parts.
            val leftOut = PluginBridge.partsTooLarge(result.unsupportedFeatures)
            if (leftOut.isNotEmpty() && partsReported.compareAndSet(false, true)) {
                DaemonLog.warn("extension.parts_left_out", mapOf("installation" to record.id, "extension" to record.internalName,
                    "reason" to "too_large_to_translate", "count" to leftOut.size, "parts" to leftOut.joinToString(", ")))
            }
            val registered = result.providers.map { it.name }.toSet()
            val given = givenProviders
            if (given == null) {
                givenProviders = registered
            } else if (given != registered) {
                // Said at every such start: learning them again may have failed after the last one.
                DaemonLog.info("worker.providers_changed", mapOf("installation" to record.id,
                    "added" to (registered - given).size, "removed" to (given - registered).size))
                differenceReported = true
                WorkerPool.onProvidersChanged(record.id, record.generation, registered)
            } else if (differenceReported) {
                // The ones that were missing are back: they must not count as missing twice in a row later.
                differenceReported = false
                WorkerPool.onProvidersChanged(record.id, record.generation, registered)
            }
            try {
                applyLaterChanges(worker, registered, network, providerConfig)
            } catch (failure: Throwable) {
                // It may still hold the old login or address: it can only start again with the new ones.
                if (client === worker) stop()
                throw failure
            }
            return worker
        } finally {
            if (!published) {
                val worker = started
                if (worker == null) {
                    withdrawEgress()
                    reservation?.let(WorkerPool::release)
                } else {
                    reservation?.let(WorkerPool::markStopping)
                    worker.stop() // The process-exit callback owns release.
                }
            }
        }
    }

    /**
     * Settings changed while the worker was starting: it was sent the ones
     * from before, and changes go straight only to a running worker. Called
     * once it counts as running, so a change is seen either here or there.
     * Repeated until nothing differs, because a change sent directly in the
     * meantime may have been overtaken by the older one sent here.
     */
    private suspend fun applyLaterChanges(worker: WorkerClient, providers: Set<String>,
        sentNetwork: DaemonState.NetworkSettings, sentConfig: Map<String, ProviderConfig>) {
        var network = sentNetwork
        var config = sentConfig
        while (true) {
            val newNetwork = NetworkSetup.current
            val newConfig = ProviderOverrides.workerConfig(record.id)
            if (newNetwork == network && newConfig == config) return
            if (newNetwork != network) sendNetwork(worker, newNetwork)
            // A setting for a provider it no longer registers reaches nobody, as in INIT.
            for (name in (config.keys + newConfig.keys).filter { it in providers && config[it] != newConfig[it] }) {
                val new = newConfig[name]
                val request = ConfigureRequest(name, new?.url, new?.credentials,
                    clearCredentials = new?.credentials == null && config[name]?.credentials != null)
                worker.call(Op.CONFIGURE, FrameCodec.json.encodeToJsonElement(ConfigureRequest.serializer(), request), RECONFIGURE_TIMEOUT_MS)
            }
            network = newNetwork
            config = newConfig
        }
    }

    /**
     * Gives [worker] changed network settings, all but another cache size: an
     * extension may hold clients it built on the open cache, and every request
     * through them would fail once it is closed. The new size is read by the
     * next process, so this one is recycled as soon as it is idle.
     */
    private suspend fun sendNetwork(worker: WorkerClient, settings: DaemonState.NetworkSettings) {
        if (settings.httpCacheMb != startedCacheMb) worker.requestRecycle("cache_size")
        worker.call(Op.NETWORK, FrameCodec.json.encodeToJsonElement(DaemonState.NetworkSettings.serializer(),
            settings.copy(httpCacheMb = startedCacheMb)), RECONFIGURE_TIMEOUT_MS)
    }

    /** Changed network settings for the running worker, if there is one: a later start reads them itself. */
    suspend fun applyNetwork(settings: DaemonState.NetworkSettings) {
        val worker = client ?: return
        val slot = WorkerPool.acquireCall(this, worker) ?: return
        // Releasing the call also recycles the worker when that is due and it is idle.
        try { sendNetwork(worker, settings) } finally { WorkerPool.releaseCall(slot) }
    }

    /**
     * The app is given [names] for this generation, more than its start
     * registered: a later start is compared with those.
     */
    fun expectProviders(names: Set<String>) { givenProviders = names }

    private fun validate(result: InitResult) {
        val names = result.providers.map { it.name }
        require(names.size <= 128 && names.distinct().size == names.size && names.all { it.isNotBlank() && it.length <= 200 }) {
            "The extension registered invalid providers."
        }
        require(result.extractors.size <= 256 && result.extractors.all { it.name.length <= 200 && it.mainUrl.length <= 2_000 }) {
            "The extension registered invalid extractors."
        }
        require(result.jarHashes.all { com.lagradost.macos.RepositoryService.normalizedHash(it) == it }) { "Invalid translation digest" }
    }

    /** Worker home: translation cache, Context storage and temp; migrates pre-worker data once. */
    private fun prepareHome(): File {
        val home = homeFor(record.id)
        // The extension owns what is in its home. A link it left in place of
        // one of these folders would take the engine's own work below out of
        // the home. Parents first, so no path here goes through a link.
        for (path in listOf("tmp", "extension-data", "extension-data/${record.id}", "cache", "cache/plugins", "cache/http")) {
            SafeFiles.dropUnlessRealDirectory(File(home, path))
        }
        val data = File(home, "extension-data/${record.id}")
        val legacy = File(CloudDirs.extensionDataDir, record.id)
        com.lagradost.macos.OwnerOnly.mkdirs(File(home, "tmp"))
        if (!data.exists() && legacy.isDirectory) {
            com.lagradost.macos.OwnerOnly.mkdirs(data.parentFile)
            runCatching { Files.move(legacy.toPath(), data.toPath(), StandardCopyOption.ATOMIC_MOVE) }
        }
        // Keep only this generation's (and the rollback generation's) translations.
        val keep = listOfNotNull(record.artifactHash, record.previous?.artifactHash).map { ArtifactStore.translationKey(it) }
        val translations = File(home, "cache/plugins")
        if (SafeFiles.isRealDirectory(File(home, "cache")) && SafeFiles.isRealDirectory(translations)) {
            translations.listFiles()?.filter { file -> keep.none { file.name.startsWith(it) } }?.forEach { it.delete() }
        }
        return home
    }

    suspend fun <T> call(type: String, request: JsonElement, serializer: KSerializer<T>, timeoutMs: Long,
        waitForCapacity: Boolean = true, onEvent: ((JsonElement) -> Unit)? = null): T {
        callers.incrementAndGet()
        restless = false
        WorkerPool.noteDemand()
        if (type == Op.DETAILS || type == Op.LINKS) lastTitleUse = System.currentTimeMillis()
        try {
            while (true) {
                currentCoroutineContext().ensureActive()
                val worker = ensure(waitForCapacity)
                val slot = WorkerPool.acquireCall(this, worker)
                // Eviction won the admission race; back off briefly, then restart safely.
                if (slot == null) { delay(ADMISSION_RETRY_MS); continue }
                try {
                    val result = worker.call(type, request, timeoutMs, onEvent)
                    return FrameCodec.json.decodeFromJsonElement(serializer, result)
                } finally { WorkerPool.releaseCall(slot) }
            }
        } finally { callers.decrementAndGet() }
    }

    fun stop() {
        val worker = synchronized(lifecycleLock) {
            // A published startup may still be returning to its awaiters.
            // Eviction must let them obtain the worker and retry call admission,
            // rather than cancelling their request with that startup's Job.
            if (client == null) starting?.cancel()
            starting = null
            client = null
            WorkerPool.stop(this)
        }
        worker?.stop()
    }

    /** The generation is being replaced or removed: stop for good. */
    fun retire() {
        synchronized(lifecycleLock) { retired = true }
        stop()
    }

    companion object {
        const val INIT_TIMEOUT_MS = 60_000L
        private const val RECONFIGURE_TIMEOUT_MS = 10_000L
        /** Pause before retrying call admission after losing a race with eviction. */
        const val ADMISSION_RETRY_MS = 20L
        fun homeFor(installationId: String): File {
            require(com.lagradost.macos.RepositoryService.normalizedHash(installationId) == installationId) { "Invalid installation identity" }
            val home = File(CloudDirs.home, "workers/$installationId")
            // The sandbox grants the extension this folder by its resolved
            // path: a link left in its place would grant whatever it points to.
            SafeFiles.dropUnlessRealDirectory(home.parentFile)
            if (SafeFiles.dropUnlessRealDirectory(home)) {
                com.lagradost.macos.AuditLog.record("extension.home_replaced", mapOf("installation" to installationId), "system")
                DaemonLog.warn("worker.home_replaced", mapOf("installation" to installationId))
            }
            return com.lagradost.macos.OwnerOnly.mkdirs(home)
        }
    }
}

/** Running-worker cap, idle stop and crash budget (ADR-0016). */
internal object WorkerPool {
    /** This Mac's physical memory, or null when the management module is missing. */
    private val physicalMemoryBytes: Long? = try {
        (java.lang.management.ManagementFactory.getOperatingSystemMXBean() as? com.sun.management.OperatingSystemMXBean)
            ?.totalMemorySize?.takeIf { it > 0 }
    } catch (_: LinkageError) { null }
    /** The running cap and overflow for this Mac (see [limitsFor]). */
    private val defaultLimits = limitsFor(physicalMemoryBytes)

    @Volatile var maxRunning = defaultLimits.first
    /** An idle worker stops after this long; see [keepWarm] for the recent ones. */
    @Volatile var idleStopMs = 5 * 60_000L
    /**
     * The most recently used workers stay this long instead: a worker's cold
     * start costs about 9 s even with the class archive (13 Dec log), and the
     * extensions just used are the ones a user comes back to. The rest still
     * stop after [idleStopMs], and the memory checks apply to all of them.
     */
    @Volatile var warmIdleStopMs = DEFAULT_WARM_IDLE_STOP_MS
    /**
     * The best-ranked extensions (WorkerWarmth: use, library titles, recency)
     * stay running this long when idle, and are started ahead.
     */
    const val DEFAULT_WARM_IDLE_STOP_MS = 3 * 60 * 60_000L
    /** How many of the best-ranked workers [warmIdleStopMs] covers, by this Mac's memory. */
    @Volatile var keepWarm = WorkerWarmth.keepWarmCount(physicalMemoryBytes, defaultLimits.first)
    /**
     * With no call to any extension for this long, nobody uses the app: it is
     * minimized, or open behind other work. Nothing is kept warm then, and
     * nothing started ahead. The first call after it brings the warm ones back.
     */
    @Volatile var restAfterMs = DEFAULT_REST_AFTER_MS
    const val DEFAULT_REST_AFTER_MS = 15 * 60_000L
    @Volatile private var lastDemand = System.currentTimeMillis()

    fun isResting(now: Long = System.currentTimeMillis()): Boolean = now - lastDemand > restAfterMs

    /** An extension is asked for something. */
    internal fun noteDemand(now: Long = System.currentTimeMillis()) {
        val rested = isResting(now)
        lastDemand = now
        if (rested && !shuttingDown) scope.launch { WorkerWarmth.wake() }
    }

    /**
     * An idle worker that uses more of a processor core than this is stopped,
     * warm or not: an extension's own timers and threads go on after its last
     * call.
     */
    @Volatile var maxIdleCpuShare = DEFAULT_MAX_IDLE_CPU_SHARE
    const val DEFAULT_MAX_IDLE_CPU_SHARE = 0.05
    /** By PID: the time used when it was last looked at, and when. Only the reaper uses it. */
    private val idleCpu = HashMap<Long, Pair<Long, Long>>()

    /**
     * Which of [idle] worked through the time since the last look, in percent
     * of a core. One that was called since then starts over.
     */
    private fun busyWhileIdle(idle: List<Pair<Reservation, Long>>, usage: Map<Long, ProcessUsage>, now: Long): Map<Reservation, Int> {
        val before = HashMap(idleCpu)
        idleCpu.clear()
        return idle.mapNotNull { (slot, pid) ->
            val used = usage[pid]?.cpuMs ?: return@mapNotNull null
            idleCpu[pid] = used to now
            val (then, at) = before[pid] ?: return@mapNotNull null
            val elapsed = now - at
            if (elapsed < MIN_CPU_WINDOW_MS || (slot.client?.lastUsed ?: now) > at) return@mapNotNull null
            val share = (used - then).toDouble() / elapsed
            if (share > maxIdleCpuShare) slot to (share * 100).toInt() else null
        }.toMap()
    }
    private const val MIN_CPU_WINDOW_MS = 30_000L

    /**
     * An idle worker whose resident memory has grown past this is restarted:
     * long sessions with many loaded classes and caches
     * otherwise keep it. Never while a call is running or waiting, nor within
     * [RECYCLE_GRACE_MS] of its last call. A JVM worker that has done any work
     * holds 260–360 MB, so the old 256 MB stopped it after almost every use.
     */
    @Volatile var maxIdleResidentBytes = DEFAULT_MAX_IDLE_RESIDENT_BYTES
    const val DEFAULT_MAX_IDLE_RESIDENT_BYTES = 512L * 1024 * 1024
    /** A worker that answered this recently is likely to be asked again. */
    const val RECENT_USE_MS = 2 * 60_000L
    const val RECYCLE_GRACE_MS = RECENT_USE_MS
    /** What a process holds in memory, and the processor time it has used since it began. */
    internal data class ProcessUsage(val residentBytes: Long, val cpuMs: Long = 0)
    /** Usage of each process by PID, measured together; unknown ones are absent (tests replace it). */
    @Volatile internal var processUsage: (List<Long>) -> Map<Long, ProcessUsage> = ::measuredUsage
    /** Workers allowed past [maxRunning] while every running one is busy. */
    @Volatile var overflow = defaultLimits.second
    /**
     * How many of [overflow] may also be used rather than stop a worker that
     * was used in the last [RECENT_USE_MS]: while someone types, every search
     * asks all extensions again within a second or two, and stopping one
     * only to start it for the next search cost 0.6 to 1.9 s each time (549
     * starts in one day's log, 296 of them within 5 s of the same extension's
     * stop). The peak is the same as with every worker busy; the extra ones
     * stop again once unused ([trimSurplus]).
     */
    @Volatile var burst = burstFor(defaultLimits.first)
    /** 8 at once already hold a wide search, so only smaller Macs need it. */
    fun burstFor(maxRunning: Int): Int = if (maxRunning < 8) 2 else 0

    /**
     * Running workers and overflow by physical memory. A JVM worker that has
     * done any work holds 260–360 MB, so 8 plus 4 could hold 3–4 GB of an
     * 8 GB Mac during a wide search. Under 12 GB: 4 plus 2 (about 2 GB at
     * most); under 24 GB: 6 plus 3; otherwise, or when memory is unknown,
     * 8 plus 4 as before.
     */
    fun limitsFor(physicalBytes: Long?): Pair<Int, Int> {
        val gib = 1024L * 1024 * 1024
        return when {
            physicalBytes == null -> 8 to 4
            physicalBytes < 12 * gib -> 4 to 2
            physicalBytes < 24 * gib -> 6 to 3
            else -> 8 to 4
        }
    }

    /** Current worker-pool budget and usage for diagnostics and MCP clients. */
    fun limitsSnapshot(): com.lagradost.macos.models.WorkerLimitsDto =
        com.lagradost.macos.models.WorkerLimitsDto(
            maxRunning = maxRunning,
            overflow = overflow,
            runningWorkers = runningCount(),
            keepWarm = keepWarm,
            physicalMemoryBytes = physicalMemoryBytes,
            maxIdleResidentBytes = maxIdleResidentBytes,
            idleStopMs = idleStopMs,
            warmIdleStopMs = warmIdleStopMs,
        )
    /**
     * How long a start may wait for a busy worker to finish before capacity is
     * refused. Kept near the shortest normal operation budget, so search and
     * home requests don't spend their whole budget queued.
     */
    @Volatile var capacityWaitMs = DEFAULT_CAPACITY_WAIT_MS
    const val DEFAULT_CAPACITY_WAIT_MS = 10_000L
    /** Bumped whenever a slot or a call is released, so waiting starts re-check. */
    private val capacityChanged = MutableStateFlow(0L)
    const val CRASH_BUDGET = 3
    const val CRASH_WINDOW_MS = 60 * 60_000L

    /** Called when a worker retranslated (dex2jar output is not byte-reproducible) so the receipt can reuse it next time. */
    @Volatile var onTranslation: (installationId: String, generation: String, jarHashes: List<String>) -> Unit = { _, _, _ -> }

    /** Called when a worker start produced a different compatibility assessment than the receipt holds. */
    @Volatile var onAssessment: (installationId: String, generation: String, report: com.lagradost.macos.CapabilityReport) -> Unit = { _, _, _ -> }

    /**
     * Called with what a start registered, at every start that registered
     * other providers than the app was given for the generation (an extension
     * may read its sites from a list that changes), so that they can be
     * learned again, and at the first one after it that registered those.
     */
    @Volatile var onProvidersChanged: (installationId: String, generation: String, registered: Set<String>) -> Unit = { _, _, _ -> }

    /** Called when a generation of an extension exceeds its crash budget. */
    @Volatile var onQuarantine: (installationId: String, generation: String, reason: String) -> Unit = { _, _, _ -> }

    internal enum class State { STARTING, RUNNING, STOPPING, RELEASED }
    internal class Reservation(val handle: WorkerHandle) {
        @Volatile var state = State.STARTING
        @Volatile var client: WorkerClient? = null
        var calls = 0
        val released = CompletableDeferred<Unit>()
    }
    private val poolLock = Any()
    private val reservations = linkedMapOf<WorkerHandle, Reservation>()

    /** Installations with a worker starting, running or stopping: their homes are in use. */
    fun activeInstallationIds(): Set<String> = synchronized(poolLock) { reservations.keys.mapTo(HashSet()) { it.record.id } }
    /** By installation and generation ([crashKey]): an update starts with its own budget. */
    private val crashes = ConcurrentHashMap<String, MutableList<Long>>()
    /** Set once the engine begins to exit; worker exits after it are not crashes. */
    @Volatile var shuttingDown = false
        private set
    val isShuttingDown: Boolean get() = shuttingDown

    /** Whether [installationId]'s worker runs or starts for a call, is pinned, or was used within [recentMs]. */
    fun isInUse(installationId: String, recentMs: Long, now: Long = System.currentTimeMillis()): Boolean = synchronized(poolLock) {
        reservations.values.any { slot ->
            slot.handle.record.id == installationId && slot.state != State.RELEASED &&
                (slot.calls > 0 || slot.handle.awaitingOrActiveCalls > 0 || isPinned(slot.handle, now) || now - (slot.client?.lastUsed ?: 0L) < recentMs)
        }
    }

    internal val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    init {
        DaemonLog.info("worker.pool_limits", mapOf("maxRunning" to maxRunning, "overflow" to overflow,
            "memoryGiB" to physicalMemoryBytes?.let { it / (1024 * 1024 * 1024) }))
        scope.launch {
            while (true) {
                delay(60_000)
                reapIdle()
            }
        }
    }

    /**
     * Admits a starting worker. Past [maxRunning] an idle worker is stopped
     * ([idleVictim]), one used in the last [RECENT_USE_MS] only once [burst]
     * more run; when all are busy (e.g. a provider waiting on a routed
     * extractor) or about to be asked, up to [overflow] more may run. Beyond
     * that the start waits up to [maxWaitMs] for a worker to become idle or
     * exit, and only then is refused with a retryable capacity failure. A
     * [maxWaitMs] of 0 refuses immediately (nested extraction: the caller is
     * the busy capacity). A start that waits for a slot nobody asks for any
     * more is given up.
     */
    suspend fun admit(handle: WorkerHandle, maxWaitMs: Long = capacityWaitMs): Reservation {
        var waitingSince = 0L
        while (true) {
            currentCoroutineContext().ensureActive()
            if (handle.abandonsStart()) throw CancellationException("Nobody waits for this extension any more.")
            // Read before the check, so a release after it is never missed.
            val seen = capacityChanged.value
            var victim: Reservation? = null
            var idleMs = 0L
            val waitFor = synchronized(poolLock) {
                check(!handle.retired) { "This extension version was replaced or removed." }
                val previous = reservations[handle]
                if (previous != null) previous
                else {
                    val base = maxRunning.coerceAtLeast(1)
                    val most = base + overflow.coerceAtLeast(0)
                    if (reservations.size < base) return reserve(handle)
                    val now = System.currentTimeMillis()
                    val idle = idleVictim(now, expectingCall = false)
                    victim = when {
                        idle == null -> null
                        reservations.size < minOf(base + burst.coerceAtLeast(0), most) && usedRecently(idle, now) -> return reserve(handle)
                        else -> idle
                    }
                    if (victim == null) {
                        if (reservations.size < most) {
                            DaemonLog.warn("worker.cap_exceeded", mapOf("reserved" to reservations.size))
                            return reserve(handle)
                        }
                        // Those with a queued call are left to answer it first, but not for long:
                        // it may itself be waiting for what this start holds.
                        val clock = System.nanoTime()
                        if (waitingSince == 0L) waitingSince = clock
                        val waitedMs = (clock - waitingSince) / 1_000_000
                        if (maxWaitMs <= 0 || waitedMs >= EXPECTED_CALL_WAIT_MS) victim = idleVictim(now, expectingCall = true)
                        if (victim == null && waitedMs >= maxWaitMs.coerceAtLeast(0)) {
                            DaemonLog.warn("worker.capacity_refused", mapOf("reserved" to reservations.size))
                            throw com.lagradost.macos.WorkerCapacityException()
                        }
                    }
                    victim?.also {
                        it.state = State.STOPPING
                        idleMs = now - (it.client?.lastUsed ?: now)
                    }
                }
            }
            if (waitFor == null) {
                // Every worker is busy: wait for a release, re-checking periodically
                // because call counts inside workers change without a pool event.
                withTimeoutOrNull(CAPACITY_RECHECK_MS) { capacityChanged.first { it != seen } }
                continue
            }
            victim?.let {
                DaemonLog.info("worker.evicted", mapOf("installation" to it.handle.installationId, "idleMs" to idleMs))
                it.handle.stop()
            }
            // Stopping processes still consume capacity. A caller's cancellation
            // cancels only this wait, never the process-exit-owned reservation.
            waitFor.released.await()
        }
    }

    /** The caller holds [poolLock]. */
    private fun reserve(handle: WorkerHandle): Reservation {
        val slot = Reservation(handle).also { reservations[handle] = it }
        changed() // A search waiting for its turn to start this one goes ahead.
        if (reservations.size > maxRunning.coerceAtLeast(1)) trimLater()
        return slot
    }

    private fun usedRecently(slot: Reservation, now: Long) = now - (slot.client?.lastUsed ?: now) < RECENT_USE_MS

    /**
     * The idle worker to stop for another one, or null: among those with a
     * queued call only if [expectingCall], else never one of them. First any
     * unused for [RECENT_USE_MS]; of the recent ones the extensions worth
     * keeping running (WorkerWarmth) and the one whose title is open go last.
     * The caller holds [poolLock].
     */
    private fun idleVictim(now: Long, expectingCall: Boolean): Reservation? {
        val idle = reservations.values.filter { isIdle(it) && !isPinned(it.handle, now) && it.handle.expectsCall == expectingCall }
        if (idle.size < 2) return idle.firstOrNull()
        val warm = WorkerWarmth.ranked(reservations.values.filter { it.state == State.RUNNING }.map { it.handle }, now)
            .take(keepWarm.coerceAtLeast(0)).toSet()
        return idle.minWithOrNull(compareBy<Reservation>(
            { usedRecently(it, now) },
            { now - it.handle.lastTitleUse < RECENT_USE_MS },
            { it.handle in warm },
            { it.client?.lastUsed ?: 0L },
        ))
    }

    private val trimming = java.util.concurrent.atomic.AtomicBoolean(false)

    /** One watch at a time stops what a burst left, and ends once there is no surplus. */
    private fun trimLater() {
        if (!trimming.compareAndSet(false, true)) return
        scope.launch {
            try {
                while (reservedCount() > maxRunning.coerceAtLeast(1)) {
                    delay(TRIM_CHECK_MS)
                    trimSurplus()
                }
            } finally { trimming.set(false) }
        }
    }

    /** Stops workers past [maxRunning] that were not used for [RECENT_USE_MS]; returns their installation ids. */
    internal fun trimSurplus(now: Long = System.currentTimeMillis()): List<String> {
        val victims = synchronized(poolLock) {
            val surplus = reservations.values.count { it.state != State.STOPPING } - maxRunning.coerceAtLeast(1)
            reservations.values.filter { isIdle(it) && !it.handle.expectsCall && !isPinned(it.handle, now) && !usedRecently(it, now) }
                .sortedBy { it.client?.lastUsed ?: 0L }.take(surplus.coerceAtLeast(0)).onEach { it.state = State.STOPPING }
        }
        victims.forEach {
            DaemonLog.info("worker.idle_stop", mapOf("installation" to it.handle.installationId, "reason" to "surplus"))
            it.handle.stop()
        }
        return victims.map { it.handle.installationId }
    }

    /** Something a waiting start or search depends on changed. */
    internal fun changed() = capacityChanged.update { it + 1 }

    /** Whether [handle]'s worker runs or has a slot to start in: a call to it starts no other. */
    fun isActive(handle: WorkerHandle): Boolean = synchronized(poolLock) {
        reservations[handle]?.let { it.state == State.STARTING || it.state == State.RUNNING } == true
    }

    /** Returns once [handle]'s worker runs or is starting ([isActive]), whoever asked for it. */
    suspend fun awaitActive(handle: WorkerHandle) { capacityChanged.first { isActive(handle) } }

    /** When each extension's last process ended ([System.nanoTime]). */
    private val stoppedAt = ConcurrentHashMap<String, Long>()

    /** Milliseconds from [installationId]'s last process end to [before], or null when none ended before it. */
    internal fun sinceStop(installationId: String, before: Long): Long? =
        stoppedAt[installationId]?.let { (before - it) / 1_000_000 }?.coerceAtLeast(0)

    private const val TRIM_CHECK_MS = 30_000L
    /** How long a start waits for workers that have a queued call before it may stop one of them. */
    private const val EXPECTED_CALL_WAIT_MS = 2_000L
    private const val CAPACITY_RECHECK_MS = 500L

    fun attach(slot: Reservation, worker: WorkerClient): Boolean = synchronized(poolLock) {
        if (reservations[slot.handle] !== slot || slot.state != State.STARTING) false
        else { slot.client = worker; true }
    }

    fun publish(slot: Reservation, worker: WorkerClient): Boolean = synchronized(poolLock) {
        if (reservations[slot.handle] !== slot || slot.state != State.STARTING || !worker.acceptingCalls) false
        else { slot.state = State.RUNNING; true }
    }

    fun markStopping(slot: Reservation) = synchronized(poolLock) {
        if (reservations[slot.handle] === slot) slot.state = State.STOPPING
    }

    fun stop(handle: WorkerHandle): WorkerClient? = synchronized(poolLock) {
        reservations[handle]?.let { it.state = State.STOPPING; it.client }
    }

    fun release(slot: Reservation) {
        synchronized(poolLock) {
            if (reservations[slot.handle] === slot) reservations.remove(slot.handle)
            slot.state = State.RELEASED
        }
        stoppedAt[slot.handle.installationId] = System.nanoTime()
        slot.released.complete(Unit)
        changed()
    }

    fun acquireCall(handle: WorkerHandle, worker: WorkerClient): Reservation? = synchronized(poolLock) {
        reservations[handle]?.takeIf { it.state == State.RUNNING && it.client === worker && worker.acceptingCalls }
            ?.also { it.calls++ }
    }

    fun releaseCall(slot: Reservation) {
        synchronized(poolLock) { slot.calls-- }
        changed()
        if (slot.client?.recycleRequested == true) recycleIfIdle(slot.handle)
    }

    /** Running, with no call admitted, waiting or still running in the worker (abandoned calls included). */
    private fun isIdle(slot: Reservation) =
        slot.state == State.RUNNING && slot.calls == 0 && slot.handle.awaitingOrActiveCalls == 0 && slot.client?.activeCalls == 0

    /**
     * A worker marked for recycling (callers left too many calls running in
     * it; the cache size changed) stops as soon as it is idle: a
     * planned stop, never a kill, so it is not counted against the extension.
     */
    fun recycleIfIdle(handle: WorkerHandle) {
        val slot = synchronized(poolLock) {
            reservations[handle]?.takeIf { isIdle(it) && !isPinned(it.handle) && it.client?.recycleRequested == true }
                ?.also { it.state = State.STOPPING }
        } ?: return
        DaemonLog.info("worker.recycled", mapOf("installation" to handle.installationId, "reason" to slot.client?.recycleReason))
        slot.handle.stop()
    }

    private fun snapshot(): List<Reservation> = synchronized(poolLock) { reservations.values.toList() }
    internal fun reservedCount(): Int = synchronized(poolLock) { reservations.size }

    /** Pushes changed network settings; a stopped generation reads them on restart, a changed cache size too ([WorkerHandle.applyNetwork]). */
    fun broadcastNetwork(settings: DaemonState.NetworkSettings) {
        snapshot().filter { it.state == State.RUNNING }.forEach { slot ->
            scope.launch { runCatching { slot.handle.applyNetwork(settings) }.onFailure { slot.handle.stop() } }
        }
    }

    fun runningCount(): Int = snapshot().count { it.client?.alive == true }

    /** Every worker home's HTTP cache directory (each worker keeps the configured size). */
    private fun httpCacheDirs(): List<File> = homesWithCache().map { File(it, "cache/http") }.filter(SafeFiles::isRealDirectory)

    /** Homes whose `cache` is a folder of their own: a link an extension put in place of either is not followed. */
    private fun homesWithCache(): List<File> = File(CloudDirs.home, "workers").listFiles()
        ?.filter { SafeFiles.isRealDirectory(it) && SafeFiles.isRealDirectory(File(it, "cache")) }.orEmpty()

    /** Bytes every worker's HTTP cache holds, counted as OkHttp counts them: entries, not journals. */
    fun httpCacheBytes(): Long = httpCacheDirs().sumOf { dir ->
        dir.listFiles()?.filter { it.isFile && !it.name.startsWith("journal") }?.sumOf { it.length() } ?: 0L
    }

    /**
     * Empties every worker's HTTP cache: a running worker clears its own, which
     * stays open; a home without a worker loses its cache directory. A worker
     * that is starting or stopping is left alone.
     */
    suspend fun clearHttpCaches() {
        val running = snapshot().filter { it.state == State.RUNNING }
        kotlinx.coroutines.coroutineScope {
            running.map { slot ->
                async {
                    runCatching { slot.handle.call(Op.HTTP_CACHE_CLEAR, kotlinx.serialization.json.JsonNull, Long.serializer(), 10_000) }
                        .onFailure { DaemonLog.warn("worker.cache_clear_failed", mapOf("installation" to slot.handle.installationId)) }
                }
            }.forEach { it.await() }
        }
        val active = activeInstallationIds()
        homesWithCache().filter { it.name !in active }.forEach { SafeFiles.deleteTree(File(it, "cache/http")) }
    }

    /**
     * Pins keep the worker of the extension the player is using running while
     * the player is open: a pinned worker is never idle-stopped,
     * recycled or evicted. Each pin lasts at most [PIN_LIFETIME_MS], at most
     * [MAX_PINS] exist, and locking the app drops them all (the player closes).
     */
    const val MAX_PINS = 4
    const val PIN_LIFETIME_MS = 6 * 60 * 60_000L
    private class Pin(val handle: WorkerHandle, val expiresAt: Long)
    /** Guarded by [poolLock]. */
    private val pins = HashMap<String, Pin>()

    /** Returns the pin's id, or null when the pin limit is reached. */
    fun pin(handle: WorkerHandle, now: Long = System.currentTimeMillis()): String? {
        val id = synchronized(poolLock) {
            pins.values.removeAll { it.expiresAt <= now || it.handle.retired }
            if (pins.size >= MAX_PINS || handle.retired) return null
            java.util.UUID.randomUUID().toString().also { pins[it] = Pin(handle, now + PIN_LIFETIME_MS) }
        }
        DaemonLog.info("worker.pinned", mapOf("installation" to handle.installationId))
        return id
    }

    fun unpin(id: String) {
        val pin = synchronized(poolLock) { pins.remove(id) } ?: return
        DaemonLog.info("worker.unpinned", mapOf("installation" to pin.handle.installationId))
    }

    /**
     * Starts [handle]'s worker in the background so the first request finds it
     * running (the Home provider while the app starts). A retired
     * handle, a running worker or a pool that is shutting down is left alone.
     */
    fun warm(handle: WorkerHandle): Boolean {
        if (handle.retired || handle.running || shuttingDown) return false
        scope.launch { runCatching { handle.ensure() } }
        DaemonLog.info("worker.warm", mapOf("installation" to handle.installationId))
        return true
    }

    fun unpinAll() {
        val dropped = synchronized(poolLock) { pins.values.toList().also { pins.clear() } }
        dropped.forEach { DaemonLog.info("worker.unpinned", mapOf("installation" to it.handle.installationId, "reason" to "all")) }
    }

    /** The caller holds [poolLock]. */
    private fun isPinned(handle: WorkerHandle, now: Long = System.currentTimeMillis()) =
        pins.values.any { it.handle === handle && it.expiresAt > now }

    /** Stops idle workers that are due; returns their installation ids. */
    internal fun reapIdle(now: Long = System.currentTimeMillis()): List<String> {
        fun idle(it: Reservation) = isIdle(it) && !isPinned(it.handle, now)
        // Measured outside the pool lock: a process probe may take a moment.
        val candidates = synchronized(poolLock) { reservations.values.filter(::idle).map { it to it.client?.pid } }
        // One probe for every idle worker past its grace period.
        val due = candidates.mapNotNull { (slot, pid) ->
            if (pid == null || now - (slot.client?.lastUsed ?: now) < RECYCLE_GRACE_MS) null else slot to pid
        }
        val usage = if (due.isEmpty()) emptyMap() else processUsage(due.map { it.second })
        val oversized = due.mapNotNull { (slot, pid) ->
            val bytes = usage[pid]?.residentBytes ?: return@mapNotNull null
            if (bytes > maxIdleResidentBytes) slot to bytes else null
        }.toMap()
        val busy = busyWhileIdle(due, usage, now)
        val victims = synchronized(poolLock) {
            val running = reservations.values.filter { it.state == State.RUNNING && it.client != null }
            val warm = if (isResting(now)) emptySet()
                else WorkerWarmth.ranked(running.map { it.handle }, now).take(keepWarm.coerceAtLeast(0)).toSet()
            val recent = running.filter { it.handle in warm }.toSet()
            reservations.values.filter {
                val limit = if (it in recent) warmIdleStopMs else idleStopMs
                idle(it) && (now - (it.client?.lastUsed ?: now) > limit || it in oversized || it in busy || it.client?.recycleRequested == true)
            }
                .onEach { it.state = State.STOPPING }
        }
        victims.forEach {
            val bytes = oversized[it]
            val reason = it.client?.recycleReason
            if (bytes != null) DaemonLog.info("worker.recycled", mapOf("installation" to it.handle.installationId, "residentMb" to bytes / (1024 * 1024)))
            else if (reason != null) DaemonLog.info("worker.recycled", mapOf("installation" to it.handle.installationId, "reason" to reason))
            else if (it in busy) {
                it.handle.restless = true
                DaemonLog.info("worker.idle_stop", mapOf("installation" to it.handle.installationId, "reason" to "busy", "cpuPercent" to busy.getValue(it)))
            } else DaemonLog.info("worker.idle_stop", mapOf("installation" to it.handle.installationId))
            it.handle.stop()
        }
        return victims.map { it.handle.installationId }
    }

    /**
     * `ps` reports resident size in KiB and processor time as
     * `[[days-]hours:]minutes:seconds[.hundredths]`; one call covers every PID,
     * instead of a process per worker each minute. The engine itself is not
     * sandboxed. PIDs that are gone are absent from the result.
     */
    private fun measuredUsage(pids: List<Long>): Map<Long, ProcessUsage> = runCatching {
        // One PID ps can't take would fail the whole call.
        val valid = pids.filter { it in 1..Int.MAX_VALUE }
        if (valid.isEmpty()) return@runCatching emptyMap()
        val process = ProcessBuilder("/bin/ps", "-o", "pid=,rss=,time=", "-p", valid.joinToString(",")).redirectErrorStream(true).start()
        val text = process.inputStream.bufferedReader().use { it.readText() }
        if (!process.waitFor(5, java.util.concurrent.TimeUnit.SECONDS)) { process.destroyForcibly(); return@runCatching emptyMap() }
        text.lineSequence().mapNotNull { line ->
            val fields = line.trim().split(Regex("\\s+"))
            val pid = fields.getOrNull(0)?.toLongOrNull()
            val kib = fields.getOrNull(1)?.toLongOrNull()
            val time = fields.getOrNull(2)?.let(::cpuMsOf)
            if (pid != null && kib != null && time != null && pid in valid) pid to ProcessUsage(kib * 1024, time) else null
        }.toMap()
    }.getOrDefault(emptyMap())

    internal fun cpuMsOf(time: String): Long? {
        val days = time.substringBefore('-', "0").toLongOrNull() ?: return null
        val seconds = time.substringAfter('-').split(':').fold(0.0) { sum, part -> sum * 60 + (part.toDoubleOrNull() ?: return null) }
        return days * 86_400_000 + Math.round(seconds * 1000)
    }

    /**
     * Engine shutdown: recorded before workers are stopped, so their exits —
     * however they end — never count towards quarantine. With [waitMs], waits
     * that long in all for the workers to exit and ends any that have not, so
     * none outlives the engine.
     */
    fun beginShutdown(waitMs: Long = 0) {
        shuttingDown = true
        val owned = synchronized(poolLock) { reservations.values.onEach { it.state = State.STOPPING }.toList() }
        val clients = owned.mapNotNull { it.client }
        clients.forEach { it.stop() }
        if (waitMs <= 0 || clients.isEmpty()) return
        val started = System.nanoTime()
        val deadline = started + waitMs * 1_000_000
        val forced = clients.count { !it.awaitExit(maxOf(0L, (deadline - System.nanoTime()) / 1_000_000)) }
        DaemonLog.info("worker.pool_stopped", mapOf("workers" to clients.size, "forced" to forced,
            "ms" to (System.nanoTime() - started) / 1_000_000))
    }

    /** How long engine shutdown waits for workers to finish their own shutdown. */
    const val SHUTDOWN_WAIT_MS = 1_500L

    /**
     * Extensions that ran out of memory, with the version (artifact hash) that
     * did: it restarts with [WorkerLauncher.RAISED_HEAP_MB], also after the app
     * was quit. Kept in the engine's own folder, where no extension can raise
     * its own cap. An update starts with the default again.
     */
    private val raisedHeap = ConcurrentHashMap<String, String>()
    private val raisedHeapDir: File get() = File(CloudDirs.stateDir, "raised-heap")

    /** The heap cap for [installationId]'s next start, or null for the launcher's default. */
    fun heapFor(installationId: String, artifactHash: String = ""): Int? {
        val raisedFor = raisedHeap[installationId] ?: runCatching {
            File(raisedHeapDir, installationId).takeIf { it.length() == ARTIFACT_HASH_CHARS }?.readText()
        }.getOrNull()?.also { raisedHeap.putIfAbsent(installationId, it) }
        return WorkerLauncher.RAISED_HEAP_MB.takeIf { raisedFor == artifactHash }
    }

    /** Returns false when this version already had the raised cap. */
    fun raiseHeap(installationId: String, artifactHash: String = ""): Boolean {
        if (raisedHeap.put(installationId, artifactHash) == artifactHash) return false
        if (artifactHash.isNotEmpty()) runCatching { AtomicFiles.write(File(raisedHeapDir, installationId).toPath(), artifactHash.toByteArray()) }
        DaemonLog.warn("worker.heap_raised", mapOf("installation" to installationId, "heapMb" to WorkerLauncher.RAISED_HEAP_MB))
        return true
    }

    /** Forgets extensions that are no longer installed. */
    fun forgetRaisedHeaps(installed: Set<String>) {
        raisedHeapDir.listFiles()?.filter { it.name !in installed }?.forEach { it.delete() }
    }

    /** As after an engine restart (tests). */
    internal fun forgetRaisedHeapsInMemory() = raisedHeap.clear()

    private const val ARTIFACT_HASH_CHARS = 64L

    private fun crashKey(installationId: String, generation: String) = "$installationId\u0000$generation"

    fun recordCrash(installationId: String, generation: String, reason: String) {
        if (shuttingDown) {
            DaemonLog.info("worker.exited_at_shutdown", mapOf("installation" to installationId, "reason" to reason))
            return
        }
        val now = System.currentTimeMillis()
        val key = crashKey(installationId, generation)
        val recent = synchronized(crashes) {
            // Only what is too old goes: an update that crashes while it is
            // tried out must not clear the record of the version still in use.
            crashes.values.removeIf { times -> times.none { now - it <= CRASH_WINDOW_MS } }
            val times = crashes.getOrPut(key) { mutableListOf() }
            times += now
            times.removeAll { now - it > CRASH_WINDOW_MS }
            if (times.size >= CRASH_BUDGET) crashes.remove(key)
            times.size
        }
        DaemonLog.warn("worker.crashed", mapOf("installation" to installationId, "reason" to reason, "recent" to recent))
        if (recent >= CRASH_BUDGET) {
            onQuarantine(installationId, generation, "The extension stopped responding or crashed repeatedly ($reason). Retry to load it again.")
        }
    }

    /** Tests only. */
    internal fun resetForTest() {
        val owned = snapshot()
        owned.forEach { it.handle.retire() }
        runBlocking { withTimeout(10_000) { owned.forEach { it.released.await() } } }
        synchronized(crashes) { crashes.clear() }
        raisedHeap.clear()
        stoppedAt.clear()
        forgetRaisedHeaps(emptySet())
        synchronized(poolLock) { pins.clear() }
        shuttingDown = false
        maxRunning = 8
        overflow = 4
        // Tests of a full pool count on it stopping an idle worker at once; those of the burst set it.
        burst = 0
        idleStopMs = 5 * 60_000L
        warmIdleStopMs = 20 * 60_000L
        WorkerWarmth.resetForTest()
        // Tests that idle-stop by [idleStopMs] keep nothing warm; one test sets it.
        keepWarm = 0
        capacityWaitMs = DEFAULT_CAPACITY_WAIT_MS
        maxIdleResidentBytes = DEFAULT_MAX_IDLE_RESIDENT_BYTES
        processUsage = ::measuredUsage
        maxIdleCpuShare = DEFAULT_MAX_IDLE_CPU_SHARE
        restAfterMs = DEFAULT_REST_AFTER_MS
        lastDemand = System.currentTimeMillis()
    }
}

/**
 * Control-plane stand-in for a provider hosted by a worker. Carries the
 * metadata the engine lists and routes by; calls go to the worker, and every
 * response is treated as untrusted input.
 */
internal class RemoteProvider(val handle: WorkerHandle, private val descriptor: ProviderDescriptor) : MainAPI() {
    override var name = descriptor.name
    override var mainUrl = descriptor.mainUrl
    override var lang = descriptor.lang
    override val supportedTypes: Set<TvType> = descriptor.supportedTypes.mapNotNull { runCatching { TvType.valueOf(it) }.getOrNull() }.toSet()
    override val hasMainPage = descriptor.hasMainPage
    override val hasQuickSearch = descriptor.hasQuickSearch
    override val vpnStatus: VPNStatus = runCatching { VPNStatus.valueOf(descriptor.vpnStatus) }.getOrDefault(VPNStatus.None)
    override var canBeOverridden = descriptor.canBeOverridden
    override val searchTimeoutMs = descriptor.searchTimeoutMs
    override val loadTimeoutMs = descriptor.loadTimeoutMs
    override val loadLinksTimeoutMs = descriptor.loadLinksTimeoutMs
    override val getMainPageTimeoutMs = descriptor.mainPageTimeoutMs

    init { sourcePlugin = handle.installationId }

    private val providerId: String get() = "${handle.installationId}:$name"
    private fun ownId(id: String?): String = id?.takeIf { it.startsWith("${handle.installationId}:") && it.length <= 400 } ?: providerId

    private fun json(value: Any): JsonElement = when (value) {
        is SearchRequest -> FrameCodec.json.encodeToJsonElement(SearchRequest.serializer(), value)
        is HomeRequest -> FrameCodec.json.encodeToJsonElement(HomeRequest.serializer(), value)
        is DetailsRequest -> FrameCodec.json.encodeToJsonElement(DetailsRequest.serializer(), value)
        is LinksRequest -> FrameCodec.json.encodeToJsonElement(LinksRequest.serializer(), value)
        is VerifyRequest -> FrameCodec.json.encodeToJsonElement(VerifyRequest.serializer(), value)
        is ConfigureRequest -> FrameCodec.json.encodeToJsonElement(ConfigureRequest.serializer(), value)
        else -> error("Unsupported request")
    }

    /** Null when the provider reported a failure (mirrors the in-process result). */
    suspend fun remoteSearch(query: String, timeoutMs: Long): List<SearchResultDto>? {
        val payload = handle.call(Op.SEARCH, json(SearchRequest(name, query)), SearchResponsePayload.serializer(), timeoutMs)
        payload.failure?.let { throw com.lagradost.macos.OperationException(it) }
        if (payload.error != null) throw com.lagradost.macos.OperationFailures.capture(this, "search", IllegalStateException())
        return payload.results?.let(::fitResults)?.map(::clean)
    }

    suspend fun remoteHome(page: Int, timeoutMs: Long, onShelf: ((com.lagradost.macos.models.HomeShelfDto) -> Unit)? = null): HomePageDto {
        // Each shelf is reported once: a repeat would grow the listener's queue without end.
        val reported = HashSet<Int>()
        val home = handle.call(Op.HOME, json(HomeRequest(name, page)), HomePageDto.serializer(), timeoutMs) { element ->
            val shelf = runCatching { FrameCodec.json.decodeFromJsonElement(com.lagradost.macos.models.HomeShelfDto.serializer(), element) }.getOrNull()
            if (onShelf != null && shelf != null && shelf.index in 0 until MAX_SHELVES && reported.add(shelf.index)) {
                val trimmed = shelf.copy(lists = keptShelves(shelf.lists).map { list -> list.copy(items = list.items.map(::clean)) })
                // A failure past this point is the listener's, never the
                // extension's: the reader stops a worker whose events throw.
                runCatching { onShelf(trimmed) }
            }
        }
        return home.copy(provider = name, providerId = providerId, page = page,
            lists = keptShelves(home.lists).map { list -> list.copy(items = list.items.map(::clean)) },
            failedSections = home.failedSections.take(MAX_SHELVES).map { it.take(MAX_SECTION_NAME) })
    }

    suspend fun remoteDetails(url: String, timeoutMs: Long): DetailsDto? {
        val details = handle.call(Op.DETAILS, json(DetailsRequest(name, url)), DetailsResponsePayload.serializer(), timeoutMs).details
            ?: return null
        val kept = fitDetails(details)
        return kept.copy(provider = name, providerId = providerId, recommendations = kept.recommendations?.map(::clean))
    }

    suspend fun remoteLinks(data: String, timeoutMs: Long, onLink: (StreamLinkDto) -> Unit, onSubtitle: (SubtitleDto) -> Unit, refresh: Boolean = false, budgetMs: Long? = null): LinksResponseDto {
        var links = 0
        var subtitles = 0
        val response = handle.call(Op.LINKS, json(LinksRequest(name, data, refresh, budgetMs)), LinksResponseDto.serializer(), timeoutMs) { element ->
            val event = FrameCodec.json.decodeFromJsonElement(LinkEvent.serializer(), element)
            event.link?.let { if (++links <= MAX_LINKS) onLink(clean(it)) }
            event.subtitle?.let { if (++subtitles <= MAX_SUBTITLES) onSubtitle(clean(it)) }
        }
        return response.copy(provider = name, providerId = providerId,
            links = response.links.take(MAX_LINKS).map(::clean), subtitles = response.subtitles.take(MAX_SUBTITLES).map(::clean),
            skipped = response.skipped.take(LinksResponseDto.MAX_SKIPPED).map {
                it.copy(source = it.source.take(200), name = it.name.take(200),
                    reason = it.reason.takeIf { reason -> reason in setOf("torrent", "drm", "invalid") } ?: "invalid")
            })
    }

    override suspend fun extractorVerifierJob(extractorData: String?) {
        handle.call(Op.VERIFY, json(VerifyRequest(name, extractorData.orEmpty())), Boolean.serializer(), VERIFY_TIMEOUT_MS)
    }

    /** Forwards clone-site URL / credentials after the control plane applied them to this stub. */
    suspend fun configureRemote(url: String?, credentials: String?, clearCredentials: Boolean = false) {
        if (!handle.running) return // applied from the control plane's configuration at the next start
        handle.call(Op.CONFIGURE, json(ConfigureRequest(name, url, credentials, clearCredentials)), Boolean.serializer(), 10_000)
    }

    private fun clean(result: SearchResultDto) = result.copy(providerId = ownId(result.providerId),
        provider = result.provider.take(200))

    private fun clean(link: StreamLinkDto) = cleanLink(link)

    private fun clean(subtitle: SubtitleDto) = cleanSubtitle(subtitle)

    companion object {
        /**
         * What the engine keeps of a homepage. The worker sends no more than
         * this either: a whole channel list would not fit a frame.
         */
        fun keptShelves(lists: List<HomePageListDto>): List<HomePageListDto> =
            lists.take(MAX_SHELVES).map { it.copy(items = it.items.take(MAX_SHELF_ITEMS)) }

        /**
         * What the engine keeps of a search answer, and all a worker sends of
         * it: names cut, a result whose address no request could carry left
         * out, and no more text in all than [MAX_RESULTS_BYTES]. Addresses are
         * opaque: cut, they would name something else.
         */
        fun fitResults(results: List<SearchResultDto>): List<SearchResultDto> {
            var total = 0L
            return results.asSequence()
                .filter { it.url.length <= MAX_RESULT_URL }
                .map { it.copy(name = it.name.take(MAX_NAME)) }
                .filter { result ->
                    val size = encodedBytes(result)
                    (total + size <= MAX_RESULTS_BYTES).also { fits -> if (fits) total += size }
                }
                .take(MAX_RESULTS).toList()
        }

        /**
         * The same for a title. A very long, richly described episode list
         * loses its descriptions, then its stills, then the recommendations,
         * until it fits a frame: without them the title still opens and plays.
         * What identifies a title or an episode is never cut.
         */
        fun fitDetails(details: DetailsDto): DetailsDto {
            var kept = details.copy(
                name = details.name.take(MAX_NAME),
                plot = details.plot?.take(MAX_PLOT),
                episodes = details.episodes.take(MAX_EPISODES).map {
                    it.copy(name = it.name?.take(MAX_NAME), description = it.description?.take(MAX_DESCRIPTION))
                },
                recommendations = details.recommendations?.let(::fitResults),
            )
            for (shorten in SHORTER_DETAILS) {
                if (encodedBytes(kept) <= MAX_DETAILS_BYTES) break
                kept = shorten(kept)
            }
            return kept
        }

        private val SHORTER_DETAILS = listOf<(DetailsDto) -> DetailsDto>(
            { details -> details.copy(episodes = details.episodes.map { it.copy(description = null) }) },
            { details -> details.copy(episodes = details.episodes.map { it.copy(posterUrl = null) }) },
            { details -> details.copy(recommendations = null) },
        )

        /** About the size of the result's JSON, without building it. */
        private fun encodedBytes(result: SearchResultDto): Long = RESULT_KEYS_BYTES + encodedBytes(result.name, result.url, result.provider,
            result.providerId, result.type, result.posterUrl, result.quality, result.language) + encodedBytes(result.posterHeaders)

        private fun encodedBytes(details: DetailsDto): Long =
            encodedBytes(details.url, details.name, details.posterUrl, details.backgroundPosterUrl, details.logoUrl, details.plot,
                details.movieData, details.uniqueUrl) +
                details.tags.sumOf { encodedBytes(it) } +
                details.actors.sumOf { encodedBytes(it.name, it.role, it.image, it.voiceActor, it.voiceActorImage) } +
                details.episodes.sumOf { EPISODE_KEYS_BYTES + encodedBytes(it.data, it.name, it.posterUrl, it.description, it.audio) } +
                details.recommendations.orEmpty().sumOf { encodedBytes(it) } +
                details.trailers.orEmpty().sumOf { encodedBytes(it.url, it.referer) + encodedBytes(it.headers) } +
                encodedBytes(details.syncIds) + encodedBytes(details.posterHeaders)

        private fun encodedBytes(entries: Map<String, String>?): Long = entries.orEmpty().entries.sumOf { encodedBytes(it.key, it.value) }

        /** The bytes the texts take in JSON as UTF-8, escapes included: episode data is often JSON itself. */
        private fun encodedBytes(vararg texts: String?): Long = texts.sumOf { text ->
            var bytes = 0L
            for (char in text.orEmpty()) {
                bytes += when {
                    char == '"' || char == '\\' -> 2
                    char < ' ' -> 6
                    char < '\u0080' -> 1
                    char < '\u0800' || char.isSurrogate() -> 2
                    else -> 3
                }
            }
            bytes
        }

        /**
         * Reject before cleanup: trimming cannot grant a malformed URL authority.
         * URLs are normalised first, which encodes characters in their
         * path, query and fragment and never touches scheme or host.
         */
        fun cleanLink(raw: StreamLinkDto): StreamLinkDto {
            val normalize = com.lagradost.macos.MediaResourcePolicy::normalizedURL
            val link = raw.copy(url = normalize(raw.url), playlist = raw.playlist.map(normalize),
                headers = com.lagradost.macos.MediaResourcePolicy.normalizedHeaders(raw.headers),
                audioTracks = raw.audioTracks.map {
                    it.copy(url = normalize(it.url), headers = com.lagradost.macos.MediaResourcePolicy.normalizedHeaders(it.headers))
                })
            com.lagradost.macos.MediaResourcePolicy.link(link)
            return link.copy(
                url = URLSanitizer.sanitizeStream(link.url),
                playlist = link.playlist.map(URLSanitizer::sanitizeStream),
                audioTracks = link.audioTracks.map { it.copy(url = URLSanitizer.sanitizeStream(it.url)) },
            )
        }

        fun cleanSubtitle(subtitle: SubtitleDto): SubtitleDto {
            val url = com.lagradost.macos.MediaResourcePolicy.normalizedURL(subtitle.url)
            com.lagradost.macos.MediaResourcePolicy.remoteURL(url, "subtitle.url")
            return subtitle.copy(url = URLSanitizer.sanitizeStream(url))
        }

        const val MAX_RESULTS = 500
        const val MAX_SHELVES = 64
        const val MAX_SHELF_ITEMS = 200
        const val MAX_SECTION_NAME = 200
        const val MAX_EPISODES = 20_000
        private const val MAX_NAME = 500
        private const val MAX_PLOT = 20_000
        private const val MAX_DESCRIPTION = 4_000
        /** The engine takes no longer request line, so such a result could never be opened. */
        private const val MAX_RESULT_URL = 64 * 1024
        private const val MAX_RESULTS_BYTES = 4L * 1024 * 1024
        /** Leaves a frame room for the fields counted roughly. */
        private const val MAX_DETAILS_BYTES = 7L * 1024 * 1024
        /** The JSON around one episode's or result's texts: its keys, numbers and punctuation. */
        private const val EPISODE_KEYS_BYTES = 160L
        private const val RESULT_KEYS_BYTES = 200L
        const val MAX_LINKS = 500
        const val MAX_SUBTITLES = 200
        const val VERIFY_TIMEOUT_MS = 6 * 60 * 60 * 1000L
    }
}

/** The worker-hosted generation's unload hook: stops the worker for good. */
internal class WorkerPlugin(val handle: WorkerHandle) : BasePlugin() {
    override fun beforeUnload() = handle.retire()
}

/**
 * [ExtensionRuntime] that hosts each installation in its own sandboxed worker
 * (ADR-0016). Registration publishes [RemoteProvider] stubs through the same
 * staged-publication path as the in-process runtime.
 */
internal class WorkerExtensionRuntime(private val launcher: WorkerLauncher = WorkerLauncher()) : ExtensionRuntime {
    private class Prepared(
        val handle: WorkerHandle,
        override val providerNames: List<String>,
        override val extractorCount: Int,
        override val jarHashes: List<String>,
        override val unsupportedFeatures: List<String>,
        override val providerDescriptors: List<ProviderDescriptor>,
        override val compatibility: com.lagradost.macos.CapabilityReport? = null,
        override val extractorDescriptors: List<ExtractorDescriptor> = emptyList(),
    ) : PreparedExtension {
        /** The handle expects the added ones too, or no later start would report that they are still missing. */
        override fun withProviders(extra: List<ProviderDescriptor>): PreparedExtension {
            val names = providerNames + extra.map { it.name }
            handle.expectProviders(names.toSet())
            return Prepared(handle, names, extractorCount, jarHashes, unsupportedFeatures, providerDescriptors + extra,
                compatibility, extractorDescriptors)
        }
    }

    val sandboxed: Boolean get() = launcher.sandboxed

    override fun prepare(record: DaemonState.InstalledExtension, artifact: File, reuseTranslation: Boolean): PreparedExtension {
        val handle = WorkerHandle(record, artifact, launcher, reuseTranslation)
        // Known metadata: register now, start the worker on first use.
        // Older receipts lack extractor descriptors: learn them once.
        val extractorsKnown = record.extractorCount == 0 || record.extractorDescriptors.isNotEmpty()
        if (reuseTranslation && (record.providerDescriptors.isNotEmpty() || record.extractorDescriptors.isNotEmpty()) &&
            extractorsKnown && record.jarHashes.isNotEmpty()) {
            return Prepared(handle, record.providerDescriptors.map { it.name }, record.extractorCount, record.jarHashes,
                emptyList(), record.providerDescriptors, record.compatibility, record.extractorDescriptors)
        }
        val result = try { runBlocking { handle.ensure(); requireNotNull(handle.initResult) } } catch (failure: WorkerFailure) {
            handle.retire()
            // The worker's typed record names the stage and, for linkage errors, the missing class or member
            // (never URLs or data). Keep it: "failed to start" alone tells neither the user nor support why.
            val cause = failure.failure?.redactedCause?.take(240)
            DaemonLog.warn("worker.init_failed", mapOf("installation" to record.id, "extension" to record.internalName,
                "code" to (failure.failure?.code ?: failure.code),
                "cause" to cause))
            if (failure.code in setOf("unsupported", "unsupported_capability")) throw PluginBridge.UnsupportedExtensionException(failure.message.orEmpty())
            val incompatible = failure.failure?.code in com.lagradost.macos.OperationFailures.INCOMPATIBLE
            throw IllegalStateException(failure.message + (cause?.takeIf { incompatible }?.let { " ($it)" } ?: ""), failure)
        } catch (failure: Throwable) {
            handle.retire()
            throw failure
        }
        return Prepared(handle, result.providers.map { it.name }, result.extractorCount, result.jarHashes,
            result.unsupportedFeatures, result.providers, result.compatibility, result.extractors)
    }

    override fun publish(record: DaemonState.InstalledExtension, prepared: PreparedExtension): AutoCloseable? {
        prepared as Prepared
        val stubs = prepared.providerDescriptors.map { RemoteProvider(prepared.handle, it) }
        ProviderOverrides.apply(stubs)
        val generation = PluginBridge.LoadedPlugin(record.id, record.generation, record.artifactHash, null,
            WorkerPlugin(prepared.handle), stubs, emptyList(), prepared.jarHashes, prepared.unsupportedFeatures)
        return PluginBridge.publish(generation)?.let { AutoCloseable { PluginBridge.retire(it) } }
    }

    override fun discard(prepared: PreparedExtension) { (prepared as Prepared).handle.retire() }

    override fun remove(id: String): AutoCloseable? = PluginBridge.detach(id)?.let { AutoCloseable { PluginBridge.retire(it) } }

    override fun isCurrent(record: DaemonState.InstalledExtension): Boolean =
        PluginBridge.loadedInstallation(record.id)?.generation == record.generation
}
