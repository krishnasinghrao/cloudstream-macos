package com.lagradost.macos.worker

import com.lagradost.macos.DaemonLog
import com.lagradost.macos.OperationFailures
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.isActive
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.KSerializer
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import java.io.BufferedInputStream
import java.io.DataInputStream
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

/** A worker call failed for a reason other than the provider's own error. */
internal class WorkerFailure(val kind: Kind, message: String, val code: String? = null,
    val failure: com.lagradost.macos.models.OperationFailureDto? = null) : RuntimeException(message) {
    enum class Kind { TIMEOUT, CRASHED, ERROR }
    companion object {
        /** [code] of a CRASHED failure whose process exited on an OutOfMemoryError. */
        const val OUT_OF_MEMORY = "out_of_memory"
    }
}

/**
 * One running worker process: request multiplexing, streamed events, hard
 * deadlines (cancel, then kill after [CANCEL_GRACE_MS]) and exit detection.
 */
internal class WorkerClient(
    private val installationId: String,
    command: List<String>,
    workingDirectory: File,
    /** The worker's complete environment; the engine's own is never inherited. */
    environment: Map<String, String> = WorkerLauncher.isolatedEnvironment(WorkerLauncher.canonical(workingDirectory.path)),
    /** Solves an anti-bot challenge for this worker; returns cookies or null. */
    private val solve: suspend (SolveRequest) -> String?,
    /** Has the app resolve a WebViewResolver page for this worker; bounded by the worker's live calls. */
    private val resolveMedia: suspend (com.lagradost.macos.MediaResolveSpec) -> com.lagradost.macos.MediaResolveOutcome? = { null },
    /** Serves this worker's extension-created WebViews. */
    private val webView: suspend (com.lagradost.macos.WebViewRequest) -> com.lagradost.macos.WebViewResponse = {
        com.lagradost.macos.WebViewResponse(alive = false)
    },
    /** Routes this worker's nested extraction to other extensions. */
    private val extract: suspend (ExtractRequest) -> com.lagradost.macos.models.LinksResponseDto = {
        com.lagradost.macos.models.LinksResponseDto(provider = "extractor")
    },
    /** Whether another extension ships an extractor that names the address's very host. */
    private val claimsExactly: (url: String) -> Boolean = { false },
    /** Called once when the process exits; [expected] is false for crashes and kills. */
    private val onExit: (client: WorkerClient, expected: Boolean, reason: String) -> Unit,
    /** Called when the worker is marked for recycling and has no call left. */
    private val onRecycleDue: () -> Unit = {},
) {
    private class Pending(val deferred: CompletableDeferred<JsonElement>, val onEvent: ((JsonElement) -> Unit)?,
        /** Monotonic deadline of the call. */
        val deadlineAt: Long) {
        @Volatile var abandonedAt = 0L
        /** The caller stopped waiting: the worker was asked to cancel and its answer is discarded. */
        @Volatile var callerCancelled = false
    }

    private fun monotonicMs() = System.nanoTime() / 1_000_000

    /** Time left on the latest-ending live call: work a worker starts on its own (a challenge) must fit in it. */
    private fun liveCallRemainingMs(): Long {
        val now = monotonicMs()
        return pending.values.filter { it.abandonedAt == 0L && !it.callerCancelled }.maxOfOrNull { it.deadlineAt - now } ?: 0L
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    // Cancellation/kill deadlines must not compete with bridge IO or a writer.
    private val deadlines = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val process: Process
    private val output: FrameWriter
    private val pending = ConcurrentHashMap<Long, Pending>()
    private val ids = AtomicLong(0)
    private val stopping = AtomicBoolean(false)
    /** Challenges, pages and extractions this worker is waiting on, withdrawn when no caller is left to use them. */
    private val withdrawable = ConcurrentHashMap.newKeySet<Deferred<*>>()
    /** All requests this worker started and waits on; set before the reader starts. */
    private val requestsInFlight = java.util.concurrent.atomic.AtomicInteger(0)
    private val exited = AtomicBoolean(false)
    private val killRequested = AtomicBoolean(false)
    @Volatile private var killReason: String? = null
    /** The process exited because its heap was exhausted (set before [onExit] runs). */
    @Volatile var outOfMemory = false
        private set
    @Volatile var lastUsed: Long = System.currentTimeMillis()
        private set
    private val recycle = AtomicReference<String?>(null)
    /** Why the worker is to stop once it is idle (see [requestRecycle]), or null. */
    val recycleReason: String? get() = recycle.get()
    val recycleRequested: Boolean get() = recycleReason != null

    /** Calls in flight (including abandoned calls still being cancelled). */
    val activeCalls: Int get() = pending.size
    val alive: Boolean get() = process.isAlive && !exited.get()
    val acceptingCalls: Boolean get() = alive && !stopping.get() && !killRequested.get()
    val pid: Long get() = process.pid()

    /**
     * Whether this worker's stderr lines are kept, fixed when it starts: a
     * line its pump reads late (after the worker exited) is treated as the
     * worker was started, not by whatever [verboseStderr] says by then.
     */
    private val keepStderrLines = verboseStderr
    private val stderrPump: Thread
    /** The last stderr lines, cut but as printed, in memory only: diagnostics for a failed stage (MCP `extensions_health`). */
    private val stderrTail = ArrayDeque<String>()

    /**
     * The newest [STDERR_TAIL_LINES] stderr lines, oldest first, redacted like
     * log lines. Redacted here and not as they arrive: it is the costly part,
     * and an extension that prints a lot would wait for it on a full pipe.
     */
    fun recentStderr(): List<String> = synchronized(stderrTail) { stderrTail.toList() }
        .mapNotNull { OperationFailures.sanitizedLine(it, STDERR_TAIL_CHARS) }

    init {
        process = ProcessBuilder(command).directory(workingDirectory).apply {
            environment().clear()
            environment().putAll(environment)
        }.start()
        output = FrameWriter(process.outputStream, "worker-in-${installationId.take(8)}",
            onFailure = { kill("Protocol write failed: ${it.javaClass.simpleName}") })
        Thread({ readLoop() }, "worker-out-${installationId.take(8)}").apply { isDaemon = true }.start()
        stderrPump = Thread({ pumpStderr() }, "worker-err-${installationId.take(8)}").apply { isDaemon = true; start() }
        // On a thread of its own: it waits for the last lines, and the pool that
        // reports exits has few threads. Held up there, the calls of another worker
        // that ended would wait with it.
        process.onExit().thenRun { Thread({ handleExit() }, "worker-exit-${installationId.take(8)}").apply { isDaemon = true }.start() }
    }

    /**
     * Sends a request and waits for its result. On deadline the call fails with
     * [WorkerFailure.Kind.TIMEOUT]; the worker is asked to cancel and is killed
     * if it has not answered within [CANCEL_GRACE_MS]. A caller that stops
     * waiting only asks the worker to cancel (see [cancelForCaller]).
     */
    suspend fun call(type: String, payload: JsonElement, timeoutMs: Long, onEvent: ((JsonElement) -> Unit)? = null): JsonElement {
        require(timeoutMs > 0) { "Worker call deadline must be positive" }
        if (!acceptingCalls) throw WorkerFailure(WorkerFailure.Kind.CRASHED, killReason ?: "The extension process is not running.")
        lastUsed = System.currentTimeMillis()
        val id = ids.incrementAndGet()
        val entry = Pending(CompletableDeferred(), onEvent, monotonicMs() + timeoutMs)
        pending[id] = entry
        // handleExit sets [exited] before it drains [pending]: every interleaving
        // is either completed by that drain or sees the flag here.
        if (exited.get()) {
            pending.remove(id, entry)
            throw WorkerFailure(WorkerFailure.Kind.CRASHED, killReason ?: "The extension process is not running.")
        }
        // Arm this before serialization/enqueueing, rather than after a pipe
        // write. Deferred completion and process kill do not acquire its lock.
        val deadline = deadlines.launch {
            delay(timeoutMs)
            if (pending[id] === entry && entry.abandonedAt == 0L) {
                abandon(id, entry, "The extension did not respond within ${timeoutMs / 1000} s.")
                entry.deferred.completeExceptionally(WorkerFailure(WorkerFailure.Kind.TIMEOUT, "The extension did not respond in time."))
            }
        }
        // Also for a call its caller left: the answer ends the wait, not the full deadline.
        entry.deferred.invokeOnCompletion { deadline.cancel() }
        var finished = false
        try {
            try {
                output.send(Frame(id, type, payload))
            } catch (closed: IllegalStateException) {
                // The writer closes when the process exits; report it as the crash it is.
                throw WorkerFailure(WorkerFailure.Kind.CRASHED, killReason ?: "The extension process is not running.")
            }
            val result = entry.deferred.await()
            finished = true
            return result
        } catch (cancelled: CancellationException) {
            if (!finished) cancelForCaller(id, entry)
            throw cancelled
        } finally {
            // A call its caller left keeps its deadline: overrunning it still kills.
            if (!entry.callerCancelled) deadline.cancel()
            lastUsed = System.currentTimeMillis()
            if (finished || (entry.abandonedAt == 0L && !entry.callerCancelled)) pending.remove(id, entry)
            noteCallEnded()
        }
    }

    /**
     * The caller stopped waiting (the player closed, the episode changed, a
     * search was left). The worker is asked to stop the call, which may still
     * finish; its answer is then discarded. It is never killed for this, so
     * the worker's other calls carry on and the exit is not counted against
     * the extension. The call stays busy until it ends, and its own
     * deadline still applies: a call that overruns it is killed as before.
     * Past [MAX_ABANDONED_CALLS] such calls the worker is recycled once idle.
     */
    private fun cancelForCaller(id: Long, entry: Pending) {
        synchronized(entry) {
            if (pending[id] !== entry || entry.abandonedAt != 0L || entry.callerCancelled) return
            entry.callerCancelled = true
        }
        if (pending.values.count { it.callerCancelled } > MAX_ABANDONED_CALLS) requestRecycle("abandoned_calls")
        runCatching { send(Frame(0, Op.CANCEL, FrameCodec.json.encodeToJsonElement(CancelRequest.serializer(), CancelRequest(id)))) }
        withdrawUnused()
    }

    /** The worker is to stop as soon as it is idle, for [reason]; the first one given is kept. */
    fun requestRecycle(reason: String) {
        if (recycle.compareAndSet(null, reason)) {
            DaemonLog.info("worker.recycle_requested", mapOf("installation" to installationId, "reason" to reason))
        }
    }

    /**
     * Once no caller waits on any of this worker's calls (the last one was
     * answered or ran out of time, the user skipped on, the player closed),
     * what it asked for serves nobody. Its challenges, pages and extractions
     * are withdrawn, so the app's solver and page slots, and this worker's
     * own, go to requests someone wants; the worker is told at once and a call
     * it still runs ends sooner.
     */
    private fun withdrawUnused() {
        if (liveCallRemainingMs() > 0) return
        val open = withdrawable.filter { it.isActive }
        if (open.isEmpty()) return
        open.forEach { it.cancel() }
        DaemonLog.info("worker.requests_withdrawn", mapOf("installation" to installationId, "count" to open.size))
    }

    private fun noteCallEnded() {
        withdrawUnused()
        if (recycleRequested && pending.isEmpty() && !stopping.get()) onRecycleDue()
    }

    /** Asks the worker to stop [id]; kills the process if it keeps running past the grace period. */
    private fun abandon(id: Long, entry: Pending, reason: String) {
        synchronized(entry) {
            if (pending[id] !== entry || entry.abandonedAt != 0L) return
            entry.abandonedAt = monotonicMs()
        }
        deadlines.launch {
            delay(CANCEL_GRACE_MS)
            if (pending[id] === entry) kill("A call ignored cancellation ($reason)")
        }
        runCatching { send(Frame(0, Op.CANCEL, FrameCodec.json.encodeToJsonElement(CancelRequest.serializer(), CancelRequest(id)))) }
        withdrawUnused()
    }

    fun kill(reason: String) {
        if (!process.isAlive || !killRequested.compareAndSet(false, true)) return
        killReason = reason
        DaemonLog.warn("worker.killed", mapOf("installation" to installationId, "reason" to reason))
        // Process.destroyForcibly also closes streams. A ProcessHandle sends
        // the signal without waiting for a buffered writer's monitor.
        process.toHandle().destroyForcibly()
    }

    /** Orderly stop: shutdown frame, then force after a short wait. Never blocks the caller long. */
    fun stop() {
        if (!stopping.compareAndSet(false, true)) return
        deadlines.launch {
            delay(STOP_WAIT_MS)
            if (process.isAlive) process.toHandle().destroyForcibly()
        }
        runCatching { send(Frame(0, Op.SHUTDOWN)) }
    }

    /** Waits up to [timeoutMs] for the process to exit; ends it if not. True when it exited by itself. */
    fun awaitExit(timeoutMs: Long): Boolean {
        val exited = runCatching { process.waitFor(timeoutMs, java.util.concurrent.TimeUnit.MILLISECONDS) }.getOrDefault(false)
        if (!exited && process.isAlive) process.toHandle().destroyForcibly()
        return exited
    }

    private fun send(frame: Frame) = output.send(frame)

    private val strayOutputReported = AtomicBoolean(false)

    /** Output that reached the protocol pipe outside a frame was skipped; worth one warning per worker. */
    private fun reportStrayOutput(bytes: Long) {
        if (strayOutputReported.compareAndSet(false, true)) {
            DaemonLog.warn("worker.stray_output", mapOf("installation" to installationId, "bytes" to bytes))
        }
    }

    /** Only used by the reader thread: when the running minute began, and the worker's log lines in it. */
    private var logMinuteAt = 0L
    private var logLines = 0

    /** Writes a line the worker has for the log: only the known ones, so many a minute, under its installation. */
    private fun writeLogLine(payload: JsonElement) {
        val line = runCatching { FrameCodec.json.decodeFromJsonElement(WorkerLogLine.serializer(), payload) }.getOrNull() ?: return
        val now = monotonicMs()
        if (now - logMinuteAt > 60_000) { logMinuteAt = now; logLines = 0 }
        if (line.event !in WorkerLogLine.EVENTS || ++logLines > LOG_LINES_PER_MINUTE) return
        DaemonLog.info(line.event, WorkerLogLine.fields(line) + ("installation" to installationId))
    }

    private fun readLoop() {
        val input = DataInputStream(BufferedInputStream(process.inputStream))
        try {
            while (true) {
                val frame = FrameCodec.read(input, ::reportStrayOutput) ?: break
                when {
                    frame.type == Op.SOLVE && frame.id < 0 -> serve(frame, SolveRequest.serializer(), ::answerSolve)
                    frame.type == Op.EXTRACT && frame.id < 0 -> serve(frame, ExtractRequest.serializer(), ::answerExtract)
                    frame.type == Op.MEDIA && frame.id < 0 -> serve(frame, com.lagradost.macos.MediaResolveSpec.serializer(), ::answerMedia)
                    frame.type == Op.WEBVIEW && frame.id < 0 -> serve(frame, com.lagradost.macos.WebViewRequest.serializer(), ::answerWebView)
                    frame.type == Op.EVENT && frame.id == 0L -> writeLogLine(frame.payload)
                    frame.type == Op.EVENT -> pending[frame.id]?.takeIf { it.abandonedAt == 0L && !it.callerCancelled }?.onEvent?.let { handler ->
                        runCatching { handler(frame.payload) }.onFailure {
                            if (it is com.lagradost.macos.RejectedMediaResourceException) {
                                // Preserve the terminal resource rejection before
                                // retiring the sender; do not relabel it as a
                                // retryable worker crash or expose raw values.
                                pending.remove(frame.id)?.deferred?.completeExceptionally(it)
                            }
                            kill("Invalid event from extension: ${it.javaClass.simpleName}")
                        }
                    }
                    frame.type == Op.RESULT -> {
                        pending.remove(frame.id)?.deferred?.complete(frame.payload)
                        noteCallEnded()
                    }
                    frame.type == Op.ERROR -> {
                        val failure = frame.failure?.let { OperationFailures.fromWorker(it, installationId, null) }
                        // Why a setting was refused is the one text taken over as it is.
                        val message = failure?.publicMessage
                            ?: frame.error?.takeIf { frame.code == "invalid_request" }?.let { OperationFailures.plainLine(it.take(2_000), 300) }
                            ?: "The extension reported an error."
                        pending.remove(frame.id)?.deferred?.completeExceptionally(
                            WorkerFailure(WorkerFailure.Kind.ERROR, message, frame.code?.take(64), failure))
                        noteCallEnded()
                    }
                    else -> kill("Unexpected frame '${frame.type.take(32)}'")
                }
            }
        } catch (failure: Throwable) {
            // Errors too: a deeply nested frame overflows the decoder's stack, and nobody else would end the worker.
            if (!stopping.get()) kill("Protocol error: ${failure.javaClass.simpleName}")
        } finally {
            runCatching { input.close() }
        }
    }

    /**
     * Answers a request the worker started. It is decoded here, on the reader
     * thread, so that one waiting its turn holds what was asked for and none
     * of the padding a frame may carry. Past [MAX_WORKER_REQUESTS] they are
     * refused at once. Never a kill: a title with many mirrors asks for many
     * at a time.
     */
    private fun <T : Any> serve(frame: Frame, serializer: KSerializer<T>, answer: suspend (id: Long, request: T) -> Unit) {
        val id = frame.id
        val request = runCatching { FrameCodec.json.decodeFromJsonElement(serializer, frame.payload) }.getOrNull()
        if (request == null || addressLength(request) > MAX_ADDRESS_CHARS) return refuse(id, "Invalid request", "invalid")
        if (requestsInFlight.incrementAndGet() > MAX_WORKER_REQUESTS) {
            requestsInFlight.decrementAndGet()
            return refuse(id, "Too many requests", "capacity")
        }
        scope.launch { try { answer(id, request) } finally { requestsInFlight.decrementAndGet() } }
    }

    /** The text of a request that names one address (a challenge, an extraction). */
    private fun addressLength(request: Any): Int = when (request) {
        is SolveRequest -> request.targetUrl.length + (request.userAgent?.length ?: 0)
        is ExtractRequest -> request.url.length + (request.referer?.length ?: 0) + request.visited.sumOf { it.length }
        else -> 0
    }

    private fun refuse(id: Long, message: String, code: String) {
        runCatching { send(Frame(id, Op.ERROR, error = message, code = code)) }
    }

    private fun <T> respond(id: Long, serializer: KSerializer<T>, value: T) {
        runCatching { send(Frame(id, Op.RESULT, FrameCodec.json.encodeToJsonElement(serializer, value))) }
    }

    /** Challenges the app solves at once for this worker: of its places one stays free for the other extensions. */
    private val solveSlots = Semaphore(MAX_SOLVES)

    private suspend fun answerSolve(id: Long, request: SolveRequest) {
        // A site that just failed its check is refused at once, not after the checks that run.
        if (com.lagradost.macos.SolveBridge.recentlyFailed(request.targetUrl, installationId)) {
            return respond(id, SolveResult.serializer(), SolveResult())
        }
        // A challenge outliving every call that could use it would only hold a solver slot.
        val budget = liveCallRemainingMs()
        val solved = if (budget < MIN_SOLVE_BUDGET_MS) null else try {
            admitted(solveSlots, budget) { remaining -> SolveResult(withTimeoutOrNull(remaining) { solve(request) }) }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) { null }
        respond(id, SolveResult.serializer(), solved ?: SolveResult())
    }

    /** [block], or null when it was withdrawn ([withdrawUnused]). */
    private suspend fun <T> awaitWithdrawable(block: suspend () -> T): T? = coroutineScope {
        val attempt = async { block() }
        withdrawable += attempt
        try {
            // A caller that left before the request was even parked.
            if (liveCallRemainingMs() <= 0) attempt.cancel()
            try { attempt.await() } catch (cancelled: CancellationException) {
                if (attempt.isCancelled && isActive) null else throw cancelled
            }
        } finally { withdrawable -= attempt }
    }

    /**
     * Runs [work] with what is left of [budgetMs] once one of [slots] is free.
     * Null when it was withdrawn, also while it still waited: the next call's
     * requests must not queue behind those of a title the user left. Refused
     * ([com.lagradost.macos.WorkerCapacityException]) when no slot came free in
     * time for the work to be worth starting.
     */
    private suspend fun <T : Any> admitted(slots: Semaphore, budgetMs: Long, work: suspend (remainingMs: Long) -> T): T? =
        awaitWithdrawable {
            val started = monotonicMs()
            var acquired = false
            try {
                // Not its result: the time may run out just as the slot is taken.
                withTimeoutOrNull(budgetMs - MIN_SOLVE_BUDGET_MS) {
                    slots.acquire()
                    acquired = true
                }
                if (!acquired) throw com.lagradost.macos.WorkerCapacityException()
                // The slot came free because the caller left: this one is being withdrawn too.
                if (liveCallRemainingMs() <= 0) throw CancellationException("No call is left")
                work(budgetMs - (monotonicMs() - started))
            } finally { if (acquired) slots.release() }
        }

    /** Pages resolved at once for this worker; further requests wait their turn within their deadline. */
    private val mediaSlots = Semaphore(MAX_MEDIA)

    private suspend fun answerMedia(id: Long, spec: com.lagradost.macos.MediaResolveSpec) {
        val budget = liveCallRemainingMs()
        // A page load outside any call, or with no time left, could not reach anyone.
        if (budget < MIN_SOLVE_BUDGET_MS) return refuse(id, "Page resolution refused", "no_live_call")
        try {
            val outcome: JsonElement? = admitted(mediaSlots, budget) { remaining ->
                // A page load may not outlive every call that could use its result.
                val limit = (remaining - com.lagradost.macos.OperationBudget.WORKER_MARGIN_MS).coerceAtLeast(1_000)
                resolveMedia(spec.copy(timeoutMs = minOf(spec.timeoutMs, limit)))?.let {
                    FrameCodec.json.encodeToJsonElement(com.lagradost.macos.MediaResolveOutcome.serializer(), it)
                } ?: JsonNull
            }
            if (outcome == null) refuse(id, "Page resolution withdrawn", "no_live_call")
            else respond(id, JsonElement.serializer(), outcome)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            refuse(id, "Page resolution failed", codeFor(failure))
        }
    }

    private fun codeFor(failure: Exception) =
        if (failure is com.lagradost.macos.WorkerCapacityException) "capacity" else "provider_failure"

    private val webViewsInFlight = java.util.concurrent.atomic.AtomicInteger(0)

    /** Sessions are bounded by WebViewSessionBridge; this bounds one worker's requests in flight. */
    private suspend fun answerWebView(id: Long, request: com.lagradost.macos.WebViewRequest) {
        if (webViewsInFlight.incrementAndGet() > MAX_WEBVIEW) {
            webViewsInFlight.decrementAndGet()
            return refuse(id, "WebView request refused", "capacity")
        }
        try {
            respond(id, com.lagradost.macos.WebViewResponse.serializer(), webView(request))
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            refuse(id, "WebView request failed", codeFor(failure))
        } finally { webViewsInFlight.decrementAndGet() }
    }

    /** Extractions run at once for this worker; a title's further mirrors wait their turn within their deadline. */
    private val extractSlots = Semaphore(MAX_NESTED_EXTRACTS)
    private val extractRefusalReported = AtomicBoolean(false)

    private suspend fun answerExtract(id: Long, request: ExtractRequest) {
        val live = liveCallRemainingMs()
        if (live < MIN_SOLVE_BUDGET_MS) return refuse(id, "Extraction request refused", "no_live_call")
        // Asked for nearly every mirror and mostly answered with no: never behind the extractions that run.
        if (request.exactOnly && !claimsExactly(request.url)) return refuse(id, "No extractor names this host", "unclaimed")
        val budget = minOf(request.budgetMs ?: com.lagradost.macos.OperationBudget.DEFAULT_MS, live)
        try {
            val response = admitted(extractSlots, budget) { remaining -> extract(request.copy(budgetMs = remaining)) }
            if (response == null) refuse(id, "Extraction withdrawn", "no_live_call")
            else respond(id, com.lagradost.macos.models.LinksResponseDto.serializer(), response)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            val code = codeFor(failure)
            // The extension only sees a mirror without links: say once that some were never tried.
            if (code == "capacity" && extractRefusalReported.compareAndSet(false, true)) {
                DaemonLog.warn("worker.extract_refused", mapOf("installation" to installationId, "limit" to MAX_NESTED_EXTRACTS))
            }
            refuse(id, "Extraction failed", code)
        }
    }

    /**
     * Extension stderr is untrusted and often carries tokens. Its last lines
     * are held in memory; only with [verboseStderr] does it reach the log,
     * redacted at write time by [DaemonLog].
     */
    private fun pumpStderr() {
        var minuteAt = 0L
        var linesInMinute = 0
        try {
            process.errorStream.reader().use { reader ->
                val lines = BoundedLines(reader, STDERR_LINE_CHARS)
                while (true) {
                    val line = lines.next() ?: break
                    // The sandbox denies CFPreferences reads by design; macOS logs each one.
                    if ("Couldn't read values in CFPrefsPlistSource" in line) continue
                    if (line.isNotBlank()) {
                        synchronized(stderrTail) {
                            stderrTail.addLast(line)
                            while (stderrTail.size > STDERR_TAIL_LINES) stderrTail.removeFirst()
                        }
                    }
                    if (!keepStderrLines) continue
                    val now = monotonicMs()
                    if (now - minuteAt > 60_000) { minuteAt = now; linesInMinute = 0 }
                    if (++linesInMinute <= STDERR_LINES_PER_MINUTE) {
                        DaemonLog.debug("worker.stderr", mapOf("installation" to installationId, "line" to line.take(500)))
                    }
                }
            }
        } catch (_: java.io.IOException) {
            // Exit handling closes the stream once its drain time is up.
        }
    }

    private fun handleExit() {
        if (!exited.compareAndSet(false, true)) return
        val code = runCatching { process.exitValue() }.getOrNull()
        // The engine stops workers with a shutdown frame or SIGKILL, never
        // SIGTERM: a SIGTERM exit (143) is the system or the app ending the
        // whole process group at shutdown, not a crash of the extension.
        val terminated = killReason == null && code == SIGTERM_EXIT
        val expected = (stopping.get() || terminated) && killReason == null
        outOfMemory = killReason == null && code == OUT_OF_MEMORY_EXIT
        val reason = killReason ?: when {
            terminated -> "The extension process was stopped by the system."
            expected -> "stopped"
            outOfMemory -> "The extension ran out of memory."
            else -> "The extension process exited (code $code)."
        }
        val failureCode = if (outOfMemory) WorkerFailure.OUT_OF_MEMORY else null
        // Remove-then-complete per key: an entry added mid-drain is either seen
        // here or sees [exited] in call(); none is cleared without completing.
        for (key in pending.keys.toList()) {
            pending.remove(key)?.deferred?.completeExceptionally(WorkerFailure(WorkerFailure.Kind.CRASHED, reason, failureCode))
        }
        scope.cancel()
        deadlines.cancel()
        runCatching { output.close() }
        runCatching { process.inputStream.close() }
        // Lines still in the pipe at exit are the ones that explain a crash:
        // let the pump drain them (bounded: a child may hold stderr open).
        runCatching { stderrPump.join(STDERR_DRAIN_MS) }
        runCatching { process.errorStream.close() }
        onExit(this, expected, reason)
    }

    companion object {
        /**
         * Opt-in for keeping extension stderr lines in the engine log
         * (`-Dcs.extensionLogs=verbose`, for extension developers).
         */
        @Volatile var verboseStderr: Boolean = System.getProperty("cs.extensionLogs") == "verbose"
        const val CANCEL_GRACE_MS = 3_000L
        /** Calls left running by their callers before the worker is recycled once idle. */
        const val MAX_ABANDONED_CALLS = 4
        /** 128 + SIGTERM: how the JVM reports termination by that signal. */
        internal const val SIGTERM_EXIT = 143
        /** How the JVM exits under `-XX:+ExitOnOutOfMemoryError`. */
        internal const val OUT_OF_MEMORY_EXIT = 3
        private const val STOP_WAIT_MS = 2_000L
        private const val STDERR_LINES_PER_MINUTE = 60
        const val LOG_LINES_PER_MINUTE = 20
        private const val STDERR_TAIL_LINES = 20
        /** How much of a line is read at all; the rest is skipped. */
        private const val STDERR_LINE_CHARS = 2_000
        private const val STDERR_TAIL_CHARS = 300
        private const val STDERR_DRAIN_MS = 1_000L
        /** Requests of its own (challenges, extraction, pages, WebViews) one worker may have in flight. */
        const val MAX_WORKER_REQUESTS = 128
        /** Text a request that names one address may hold, so that many waiting ones stay small. */
        private const val MAX_ADDRESS_CHARS = 64 * 1024
        private const val MAX_SOLVES = 2
        private const val MIN_SOLVE_BUDGET_MS = 2_000L
        /** Nested extractions one worker may have running. */
        const val MAX_NESTED_EXTRACTS = 4
        /** WebViewResolver pages one worker may have open. */
        const val MAX_MEDIA = 2
        /** A poll per session (four per installation) plus commands. */
        const val MAX_WEBVIEW = 8
    }
}

/**
 * The lines of [reader], each cut to its first [max] characters. What follows
 * up to the line break is read and dropped, so text without one costs no more
 * memory than any other line.
 */
internal class BoundedLines(private val reader: java.io.Reader, private val max: Int) {
    private val buffer = CharArray(8 * 1024)
    private var position = 0
    private var available = 0

    /** The next line without its line break, or null at the end. */
    fun next(): String? {
        val line = StringBuilder()
        var begun = false
        while (true) {
            if (position == available) {
                position = 0
                available = reader.read(buffer).coerceAtLeast(0)
                if (available == 0) return if (begun) line.toString() else null
            }
            begun = true
            var end = position
            while (end < available && buffer[end] != '\n') end++
            line.append(buffer, position, minOf(end - position, max - line.length))
            val complete = end < available
            position = if (complete) end + 1 else end
            if (complete) return line.toString().removeSuffix("\r")
        }
    }
}
