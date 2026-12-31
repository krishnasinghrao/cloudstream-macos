package com.lagradost.macos

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withTimeoutOrNull
import java.net.URI
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/**
 * Anti-bot clearance bridge between the Kotlin daemon and the Swift
 * `WebViewSolverService` (Architecture.md §5.2, plan WS-1.3).
 *
 * Flow:
 * 1. `SolveInterceptor` (on the OkHttp clients providers use) detects a
 *    challenge (403/503 + Cloudflare markers) and registers a pending task,
 *    parking the request.
 * 2. The Swift client polls `GET /solve/pending`, runs the URL through an
 *    offscreen WKWebView, and POSTs the clearance cookies to
 *    `/solve-callback`. A check that wants a person is offered to them, and
 *    `/solve-passed` says that they answered it.
 * 3. The interceptor retries the original request with the cookies; they also
 *    stay cached per host for subsequent requests.
 *
 * Cookies live in-memory only (SEC-02 posture: no credential-like data on
 * disk). Metrics track created/solved tasks for /diagnostics.
 */
object SolveBridge {
    data class SolvedChallenge(val taskId: String, val cookies: String)

    data class PendingTask(
        val taskId: String,
        val targetUrl: String,
        val createdAt: Long,
        val deferred: CompletableDeferred<SolvedChallenge>,
        /**
         * The browser the app's solver presents: always [SOLVER_USER_AGENT],
         * which every request that then carries the clearance sends too.
         */
        val userAgent: String? = SOLVER_USER_AGENT,
        /**
         * False for a worker's challenge: its cookies go back to that worker only
         * and never into the engine's shared cache, which engine-side and
         * repository requests read.
         */
        val shared: Boolean = true,
        /** The installation whose worker asked, for the log; null for the engine's own requests. */
        val installation: String? = null,
    ) {
        val ageMs: Long get() = System.currentTimeMillis() - createdAt
    }

    /**
     * The browser every challenge is solved as, and every request that then
     * carries the clearance presents. The app's solver is WebKit: a page told
     * it is Chrome on Windows (the extension's own agent) runs Safari's engine,
     * and Cloudflare holds such a mismatched browser at the check, so not one
     * challenge in the 12 Dec 2026 log cleared. Clearance is bound to the agent
     * that earned it, so the retried request and later requests to the site
     * send this one too, as Android's CloudflareKiller sends its WebView's.
     */
    const val SOLVER_USER_AGENT =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    private val pending = ConcurrentHashMap<String, PendingTask>()

    /** Solves in progress in this process, by origin: requests to one site share one. */
    private val inFlight = ConcurrentHashMap<String, CompletableDeferred<String?>>()

    /** Requests that joined another request's solve, for tests to wait on. */
    internal val joins = java.util.concurrent.atomic.AtomicInteger()

    /**
     * Runs [solve] for [url]'s origin, or waits for the one already running
     * for it. A page load fires several challenged requests to one site at
     * once; each used to park its own challenge, so the app ran three or four
     * attempts at the same site side by side. [solve] caches what it gets
     * before returning, so a request challenged just after a solve ended
     * finds that clearance here instead of starting another: [sent] is the
     * clearance the request was refused with, if any.
     *
     * Within one process, so one worker never waits on another worker's
     * solve. The app may still answer two workers' tasks for one site with
     * the same fresh clearance; only `cf_clearance` crosses, and it is bound
     * to the solver's browser, not to a worker.
     */
    suspend fun solveOnce(url: String, sent: String? = null, solve: suspend () -> String?): String? {
        val key = origin(url) ?: return solve()
        cookieHeaderFor(url)?.takeIf { it != sent }?.let {
            DaemonLog.info("solve.reused")
            return it
        }
        val mine = CompletableDeferred<String?>()
        val running = inFlight.putIfAbsent(key, mine)
        if (running != null) {
            DaemonLog.info("solve.joined")
            joins.incrementAndGet()
            return running.await()
        }
        return try {
            val cookies = try { solve() } catch (e: kotlinx.coroutines.CancellationException) { throw e } catch (e: Exception) {
                DaemonLog.warn("solve.error", mapOf("error" to e.javaClass.simpleName))
                null
            }
            mine.complete(cookies)
            cookies
        } finally {
            mine.complete(null)
            inFlight.remove(key, mine)
        }
    }

    /** Set in worker processes: forwards a challenge to the control plane and returns clearance cookies. */
    @Volatile var remoteSolver: (suspend (targetUrl: String, userAgent: String?) -> String?)? = null

    /**
     * Control plane: solves a challenge on behalf of a worker. Cookies go only
     * to the requester (not the shared cache). The page always presents
     * [SOLVER_USER_AGENT]: a worker cannot choose which browser the app's
     * WebKit claims to be.
     */
    suspend fun solveForWorker(targetUrl: String, installation: String? = null): String? {
        // The app's WebKit opens the target outside the worker sandbox.
        WebDestination.requireRemote(targetUrl, "Challenge target")
        if (recentlyFailed(targetUrl, installation)) return null
        val task = newTask(targetUrl, shared = false, installation)
        val solution = awaitSolution(task) ?: return null
        return solution.cookies
    }

    private data class CookieEntry(val header: String, val expiresAt: Long)
    private val solvedCookies = object : LinkedHashMap<String, CookieEntry>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, CookieEntry>?): Boolean = size > 128
    }
    private const val SOLVE_TIMEOUT_MS = 90_000L
    private const val COOKIE_LIFETIME_MS = 5 * 60_000L
    private const val MAX_PENDING = 32

    /** A log line's fields: the task, and whose request it was when a worker's. Never the site. */
    private fun fields(taskId: String, installation: String?) =
        mapOf("taskId" to taskId) + listOfNotNull(installation?.let { "installation" to it })

    fun newTask(targetUrl: String, shared: Boolean = true, installation: String? = null): PendingTask = synchronized(pending) {
        require(origin(targetUrl) != null) { "Challenge target must be an HTTPS URL" }
        listPending()
        check(pending.size < MAX_PENDING) { "Too many pending challenges" }
        val taskId = UUID.randomUUID().toString()
        val task = PendingTask(taskId, targetUrl, System.currentTimeMillis(), CompletableDeferred(), SOLVER_USER_AGENT, shared, installation)
        pending[taskId] = task
        Metrics.recordSolveCreated()
        // How many others wait for the same site: the app answers them together.
        val sameSite = pending.values.count { origin(it.targetUrl) == origin(targetUrl) } - 1
        DaemonLog.info("solve.parked", fields(taskId, installation) + ("sameSite" to sameSite))
        PendingSignal.parkedSolve()
        task
    }

    fun listPending(): List<PendingTask> {
        pending.values.filter { it.ageMs > SOLVE_TIMEOUT_MS }.forEach { cancel(it) }
        return pending.values.sortedBy { it.createdAt }
    }

    /** A callback can only solve its original target, never populate another origin. */
    fun complete(taskId: String, targetUrl: String?, cookies: String): Boolean = synchronized(pending) {
        if (!validCookieHeader(cookies)) return false
        val task = pending[taskId] ?: return false
        if (targetUrl != null && targetUrl != task.targetUrl) return false
        if (task.ageMs > SOLVE_TIMEOUT_MS) { cancel(task); return false }
        val origin = origin(task.targetUrl) ?: return false
        if (task.deferred.isCompleted) return false
        // Cached before the waiting request resumes, so a request challenged
        // just after finds it ([solveOnce]).
        if (task.shared) cache(origin, cookies)
        if (!task.deferred.complete(SolvedChallenge(taskId, cookies))) return false
        pending.remove(taskId, task)
        // An earlier attempt at this site failed; this one says it can be passed.
        forgetFailures(origin)
        Metrics.recordSolveSolved()
        DaemonLog.info("solve.completed", fields(taskId, task.installation))
        true
    }

    /**
     * The app's solver gave up on this task (its 30 s attempt timed out, or
     * the page could not load): end the parked request now as unsolved
     * instead of holding it for [SOLVE_TIMEOUT_MS], during which the app
     * would be handed the same task again.
     */
    fun fail(taskId: String): Boolean = synchronized(pending) {
        val task = pending[taskId] ?: return false
        cancel(task)
        origin(task.targetUrl)?.let {
            val site = Site(it, task.installation)
            failedUntil[site] = System.currentTimeMillis() + failedForMs
            skipped.remove(site)
        }
        DaemonLog.info("solve.failed", fields(taskId, task.installation))
        true
    }

    suspend fun awaitSolution(task: PendingTask): SolvedChallenge? = try {
        withTimeoutOrNull(SOLVE_TIMEOUT_MS) {
            // A task cancelled by clearCachedCookies (app locked) ends as unsolved,
            // never as a CancellationException escaping into an OkHttp interceptor.
            try { task.deferred.await() } catch (e: kotlinx.coroutines.CancellationException) {
                if (task.deferred.isCancelled && isActive) null else throw e
            }
        }
    } finally {
        cancel(task)
    }

    fun cancel(task: PendingTask) {
        pending.remove(task.taskId, task)
        task.deferred.cancel()
    }

    fun cookieHeaderFor(url: String): String? {
        val key = origin(url) ?: return null
        return synchronized(solvedCookies) {
            val entry = solvedCookies[key] ?: return@synchronized null
            if (entry.expiresAt <= System.currentTimeMillis()) {
                solvedCookies.remove(key)
                null
            } else entry.header
        }
    }

    /** A site as one extension uses it; [installation] is null for the engine's own requests. */
    private data class Site(val origin: String, val installation: String?)

    /**
     * Sites whose last challenge the app gave up on, until when. Another
     * challenge from the same extension ends at once as unsolved instead of
     * waiting for an attempt that would most likely time out again. Other
     * extensions may still try: one that asks for a page which can't be passed
     * must not take the site away from all.
     */
    private val failedUntil = ConcurrentHashMap<Site, Long>()
    internal var failedForMs = 5 * 60_000L

    /** True while [url]'s origin is in its back-off after a challenge of [installation]'s failed. */
    fun recentlyFailed(url: String, installation: String? = null): Boolean {
        val key = Site(origin(url) ?: return false, installation)
        val until = failedUntil[key] ?: return false
        if (until > System.currentTimeMillis()) {
            // An extension may ask such a site hundreds of times in a row (543
            // lines in one day's log): the 1st, 10th, 100th... are logged.
            val count = skipped.merge(key, 1, Int::plus) ?: 1
            if (count.toString().trimEnd('0') == "1") {
                DaemonLog.info("solve.skipped", mapOf("reason" to "failed_recently", "count" to count) +
                    listOfNotNull(installation?.let { "installation" to it }))
            }
            return true
        }
        failedUntil.remove(key, until)
        skipped.remove(key)
        return false
    }

    /** Requests to a site in its back-off since the last attempt, for the log. */
    private val skipped = ConcurrentHashMap<Site, Int>()

    /** The site's check was passed: it is open to every extension again. */
    private fun forgetFailures(origin: String) {
        failedUntil.keys.removeAll { it.origin == origin }
        skipped.keys.removeAll { it.origin == origin }
    }

    /**
     * The person answered the site's check in the app: its next challenge goes
     * to the app again, which holds the clearance. False for an address that
     * can't have a check.
     */
    fun passedByPerson(targetUrl: String): Boolean {
        val key = origin(targetUrl) ?: return false
        forgetFailures(key)
        rejected.remove(key)
        DaemonLog.info("solve.passed_by_person")
        return true
    }

    private const val REJECTED_FOR_MS = 10 * 60_000L
    /** Origins whose fresh clearance was still challenged, until when. */
    private val rejected = ConcurrentHashMap<String, Long>()

    /** The site challenged a request that carried a fresh clearance: stop solving it for a while. */
    fun rejectClearance(url: String) {
        val key = origin(url) ?: return
        rejected[key] = System.currentTimeMillis() + REJECTED_FOR_MS
        synchronized(solvedCookies) { solvedCookies.remove(key) }
    }

    fun clearanceRejected(url: String): Boolean {
        val key = origin(url) ?: return false
        val until = rejected[key] ?: return false
        if (until > System.currentTimeMillis()) return true
        rejected.remove(key, until)
        return false
    }

    /** SEC-08: Purges cached clearance cookies and cancels pending solve tasks when app is locked. */
    fun clearCachedCookies() {
        synchronized(solvedCookies) {
            solvedCookies.clear()
        }
        rejected.clear()
        failedUntil.clear()
        skipped.clear()
        synchronized(pending) {
            pending.values.forEach { it.deferred.cancel() }
            pending.clear()
        }
        inFlight.values.forEach { it.complete(null) }
        inFlight.clear()
    }

    internal fun applySolvedCookies(targetUrl: String, cookies: String) {
        require(validCookieHeader(cookies)) { "Invalid clearance cookie header" }
        val key = requireNotNull(origin(targetUrl)) { "Challenge target must use HTTPS" }
        cache(key, cookies)
    }

    private fun cache(origin: String, cookies: String) = synchronized(solvedCookies) {
        solvedCookies[origin] = CookieEntry(cookies, System.currentTimeMillis() + COOKIE_LIFETIME_MS)
    }

    internal fun validCookieHeader(value: String): Boolean =
        value.isNotBlank() && value.length <= 4096 && value.all { it.code in 32..126 } &&
            value.split(';').map { it.trim() }.filter { it.isNotEmpty() }.let { parts ->
                parts.isNotEmpty() && parts.all { part ->
                    val pair = part.split('=', limit = 2)
                    pair.size == 2 && pair[0].matches(Regex("[!#$%&'*+.^_`|~0-9A-Za-z-]+"))
                }
            }

    private fun origin(url: String): String? = try {
        val uri = URI(url)
        val host = uri.host?.lowercase()
        if (!uri.scheme.equals("https", true) || host == null || uri.userInfo != null) null
        else "https://$host:${if (uri.port == -1) 443 else uri.port}"
    } catch (_: Exception) { null }
}
