package com.lagradost.macos

import com.sun.net.httpserver.HttpsConfigurator
import com.sun.net.httpserver.HttpsServer
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.OkHttpClient
import okhttp3.Request
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.*

/**
 * Plan T4.6 / N09: a Cloudflare-style challenge is parked for the app's WebKit
 * solver and the request is retried with the clearance cookie — in-process,
 * and from a worker through the engine (ADR-0016).
 */
class ChallengePathTest {
    private lateinit var server: HttpsServer
    private val executor = Executors.newFixedThreadPool(4)
    private val challenged = AtomicInteger()
    private lateinit var client: OkHttpClient
    private val url get() = "https://localhost:${server.address.port}/page"

    @BeforeTest fun before() {
        server = HttpsServer.create(InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0)
        server.httpsConfigurator = HttpsConfigurator(RepositoryTransportTest.tls.first)
        server.executor = executor
        server.createContext("/page") { exchange ->
            val cleared = exchange.requestHeaders.getFirst("Cookie")?.contains("cf_clearance=ok") == true
            val body = (if (cleared) "real content" else "<title>Just a moment...</title><script>cf_chl_opt</script>").toByteArray()
            if (!cleared) { challenged.incrementAndGet(); exchange.responseHeaders.add("Server", "cloudflare") }
            exchange.sendResponseHeaders(if (cleared) 200 else 503, body.size.toLong())
            exchange.responseBody.use { it.write(body) }
        }
        server.createContext("/stubborn") { exchange ->
            // Challenges even with a clearance (as a site that also checks the TLS fingerprint does).
            challenged.incrementAndGet()
            val body = "<title>Just a moment...</title><script>cf_chl_opt</script>".toByteArray()
            exchange.responseHeaders.add("Server", "cloudflare")
            exchange.sendResponseHeaders(503, body.size.toLong())
            exchange.responseBody.use { it.write(body) }
        }
        server.start()
        client = OkHttpClient.Builder()
            .sslSocketFactory(RepositoryTransportTest.tls.first.socketFactory, RepositoryTransportTest.tls.second)
            .addInterceptor(SolveInterceptor()).build()
    }

    @AfterTest fun after() {
        SolveBridge.remoteSolver = null
        SolveBridge.clearCachedCookies()
        server.stop(0)
        executor.shutdownNow()
    }

    private fun fetch(): Pair<Int, String> = client.newCall(Request.Builder().url(url).build()).execute().use { it.code to it.body.string() }

    @Test fun `in-process challenge is parked for the app solver and retried with its cookie`() = runBlocking<Unit> {
        val request = async(kotlinx.coroutines.Dispatchers.IO) { fetch() }
        // The app polls /solve/pending (started before bootstrap) and completes the task.
        val task = withTimeout(10_000) {
            while (true) { SolveBridge.listPending().firstOrNull { it.targetUrl == url }?.let { return@withTimeout it }; delay(20) }
            @Suppress("UNREACHABLE_CODE") error("unreachable")
        }
        assertTrue(SolveBridge.complete(task.taskId, url, "cf_clearance=ok"))
        assertEquals(200 to "real content", request.await())
        assertEquals(1, challenged.get())
    }

    @Test fun `a site that rejects a fresh clearance is not solved again for a while`() = runBlocking<Unit> {
        val stubborn = "https://localhost:${server.address.port}/stubborn"
        var solves = 0
        SolveBridge.remoteSolver = { _, _ -> solves++; "cf_clearance=ok" }
        fun get() = client.newCall(Request.Builder().url(stubborn).build()).execute().use { it.code }
        assertEquals(503, get())
        assertEquals(1, solves, "solved once, retried, still challenged")
        assertTrue(SolveBridge.clearanceRejected(stubborn))
        repeat(3) { assertEquals(503, get()) }
        assertEquals(1, solves, "no further solves while the site rejects clearance")
    }

    @Test fun `a worker's challenge crosses to the engine and only the requester gets the cookie`() = runBlocking<Unit> {
        // Worker side: the interceptor forwards to the engine instead of parking locally.
        val forwarded = mutableListOf<String>()
        val agents = mutableListOf<String?>()
        SolveBridge.remoteSolver = { target, agent -> forwarded += target; agents += agent; "cf_clearance=ok" }
        assertEquals(200 to "real content", fetch())
        assertEquals(listOf(url), forwarded)
        assertEquals(SolveBridge.SOLVER_USER_AGENT, agents.single(),
            "the app's WebKit solves as Safari, never as the extension's Chrome agent")
        assertTrue(SolveBridge.listPending().none { it.targetUrl == url }, "the worker never parks locally")

        // Engine side: the worker's request appears in the queue the app polls; the answer returns to it.
        SolveBridge.remoteSolver = null
        val target = "https://challenge-worker.invalid/x"
        val answer = async(kotlinx.coroutines.Dispatchers.IO) { SolveBridge.solveForWorker(target) }
        val task = withTimeout(10_000) {
            while (true) { SolveBridge.listPending().firstOrNull { it.targetUrl == target }?.let { return@withTimeout it }; delay(20) }
            @Suppress("UNREACHABLE_CODE") error("unreachable")
        }
        assertEquals(SolveBridge.SOLVER_USER_AGENT, task.userAgent, "the app's solver presents the one agent the engine sends with the clearance")
        assertTrue(SolveBridge.complete(task.taskId, target, "cf_clearance=w"))
        assertEquals("cf_clearance=w", answer.await())
    }

    @Test fun `an authenticated challenged request keeps its session cookie and gains clearance`() = runBlocking<Unit> {
        val seen = java.util.concurrent.CopyOnWriteArrayList<String>()
        server.createContext("/account") { exchange ->
            val cookie = exchange.requestHeaders.getFirst("Cookie").orEmpty()
            seen += cookie
            val cleared = "cf_clearance=ok" in cookie
            val body = (if (cleared) "account" else "<title>Just a moment...</title><script>cf_chl_opt</script>").toByteArray()
            if (!cleared) exchange.responseHeaders.add("Server", "cloudflare")
            exchange.sendResponseHeaders(if (cleared) 200 else 503, body.size.toLong())
            exchange.responseBody.use { it.write(body) }
        }
        val account = "https://localhost:${server.address.port}/account"
        fun fetchAccount(cookie: String) = client.newCall(Request.Builder().url(account).header("Cookie", cookie).build())
            .execute().use { it.code to it.body.string() }
        SolveBridge.remoteSolver = { _, _ -> "cf_clearance=ok; __cf_bm=fresh" }
        assertEquals(200 to "account", fetchAccount("session=login; cf_clearance=stale; theme=dark"))
        assertEquals("session=login; cf_clearance=ok; theme=dark; __cf_bm=fresh", seen.last(),
            "login cookies survive the retry; only solver cookies are replaced")

        // A later authenticated request receives cached clearance without losing or overriding its own cookies.
        seen.clear()
        assertEquals(200 to "account", fetchAccount("session=other"))
        assertEquals(listOf("session=other; cf_clearance=ok; __cf_bm=fresh"), seen.toList())

        // Clearance is cached for this origin only, and never carries the login cookie.
        assertNull(SolveBridge.cookieHeaderFor("https://other.invalid/account"))
        assertFalse(SolveBridge.cookieHeaderFor(account)!!.contains("session"))
    }

    @Test fun `the retry and later requests to a cleared site present the solver's browser`() = runBlocking<Unit> {
        val agents = java.util.concurrent.CopyOnWriteArrayList<String>()
        server.createContext("/agent") { exchange ->
            agents += exchange.requestHeaders.getFirst("User-Agent").orEmpty()
            val cleared = exchange.requestHeaders.getFirst("Cookie")?.contains("cf_clearance=ok") == true
            val body = (if (cleared) "real content" else "<title>Just a moment...</title><script>cf_chl_opt</script>").toByteArray()
            if (!cleared) exchange.responseHeaders.add("Server", "cloudflare")
            exchange.sendResponseHeaders(if (cleared) 200 else 503, body.size.toLong())
            exchange.responseBody.use { it.write(body) }
        }
        val target = "https://localhost:${server.address.port}/agent"
        fun get() = client.newCall(Request.Builder().url(target).header("User-Agent", "Chrome/149").build())
            .execute().use { it.code }
        SolveBridge.remoteSolver = { _, _ -> "cf_clearance=ok" }
        assertEquals(200, get())
        assertEquals(200, get())
        assertEquals(listOf("Chrome/149", SolveBridge.SOLVER_USER_AGENT, SolveBridge.SOLVER_USER_AGENT), agents.toList(),
            "only the first, challenged request keeps the extension's agent")
    }

    @Test fun `requests to one site that are challenged together share one solve`() = runBlocking<Unit> {
        val solves = AtomicInteger()
        val release = kotlinx.coroutines.CompletableDeferred<Unit>()
        SolveBridge.remoteSolver = { _, _ -> solves.incrementAndGet(); release.await(); "cf_clearance=ok" }
        val requests = (1..4).map { async(kotlinx.coroutines.Dispatchers.IO) { fetch() } }
        withTimeout(10_000) { while (challenged.get() < 4) delay(20) }
        delay(100)
        release.complete(Unit)
        requests.forEach { assertEquals(200 to "real content", it.await()) }
        assertEquals(1, solves.get(), "one solve for the site, not one per request")
    }

    @Test fun `in the engine, requests to one site challenged together park one check`() = runBlocking<Unit> {
        val requests = (1..4).map { async(kotlinx.coroutines.Dispatchers.IO) { fetch() } }
        withTimeout(10_000) { while (challenged.get() < 4) delay(20) }
        delay(200)
        val parked = SolveBridge.listPending().filter { it.targetUrl == url }
        assertEquals(1, parked.size, "one check for the site, not one per request")
        assertEquals(SolveBridge.SOLVER_USER_AGENT, parked.single().userAgent)
        assertTrue(SolveBridge.complete(parked.single().taskId, url, "cf_clearance=ok"))
        requests.forEach { assertEquals(200 to "real content", it.await()) }
    }

    @Test fun `when the shared solve fails, every request waiting on it goes on without a clearance`() = runBlocking<Unit> {
        val solves = AtomicInteger()
        val release = kotlinx.coroutines.CompletableDeferred<Unit>()
        SolveBridge.remoteSolver = { _, _ -> solves.incrementAndGet(); release.await(); error("solver gone") }
        val joinsBefore = SolveBridge.joins.get()
        val requests = (1..3).map { async(kotlinx.coroutines.Dispatchers.IO) { fetch() } }
        // Fail the solve only once the other two are waiting on it: a request
        // challenged after the failure would rightly start a solve of its own.
        withTimeout(10_000) { while (solves.get() < 1 || SolveBridge.joins.get() - joinsBefore < 2) delay(20) }
        release.complete(Unit)
        withTimeout(10_000) { requests.forEach { assertEquals(503, it.await().first) } }
        assertEquals(1, solves.get(), "the failure is shared, not retried per request")
    }

    @Test fun `a site whose check can't be passed is asked once, and its answer is kept`() {
        SolveBridge.remoteSolver = { _, _ -> null }
        val (code, body) = fetch()
        assertEquals(503, code)
        assertTrue("cf_chl_opt" in body, "the first answer, whole")
        assertEquals(1, challenged.get())
    }

    @Test fun `a check known only by its title is solved, and nothing in the retry names this app`() {
        val seen = java.util.concurrent.CopyOnWriteArrayList<Set<String>>()
        server.createContext("/title") { exchange ->
            seen += exchange.requestHeaders.keys.toSet()
            val cleared = exchange.requestHeaders.getFirst("Cookie")?.contains("cf_clearance=ok") == true
            val body = (if (cleared) "real content" else "<title>Just a moment...</title>").toByteArray()
            if (!cleared) exchange.responseHeaders.add("Server", "cloudflare")
            exchange.sendResponseHeaders(if (cleared) 200 else 503, body.size.toLong())
            exchange.responseBody.use { it.write(body) }
        }
        SolveBridge.remoteSolver = { _, _ -> "cf_clearance=ok" }
        val request = Request.Builder().url("https://localhost:${server.address.port}/title").build()
        assertEquals(200, client.newCall(request).execute().use { it.code })
        assertEquals(2, seen.size)
        assertTrue(seen.flatten().none { it.startsWith("X-", ignoreCase = true) }, seen.toString())
    }

    @Test fun `cookie merge is by name and rejected clearance is not sent`() = runBlocking<Unit> {
        assertEquals("a=1; b=9; c=3", SolveInterceptor.mergeCookies("a=1; b=2", "b=9; c=3", overlayWins = true))
        assertEquals("a=1; b=2; c=3", SolveInterceptor.mergeCookies("a=1; b=2", "b=9; c=3", overlayWins = false))
        assertEquals("b=9", SolveInterceptor.mergeCookies(null, "b=9", overlayWins = true))
        assertEquals("flag; a=1; b=9", SolveInterceptor.mergeCookies("flag; a=1; a=dup", "b=9", overlayWins = true))
        // A solver answer with control bytes is neither cached nor retried with.
        SolveBridge.remoteSolver = { _, _ -> "cf_clearance=ok\r\nX-Injected: 1" }
        assertEquals(503, fetch().first)
        assertNull(SolveBridge.cookieHeaderFor(url))
    }

    @Test fun `Android CloudflareKiller class resolves challenges and exposes saved headers`() {
        val killer = com.lagradost.cloudstream3.network.CloudflareKiller()
        val builder = client.newBuilder()
        builder.interceptors().clear()
        client = builder.addInterceptor(killer).build()
        SolveBridge.remoteSolver = { _, _ -> "cf_clearance=ok" }
        assertEquals(200 to "real content", fetch())
        assertEquals(1, challenged.get())
        assertEquals("ok", killer.savedCookies["localhost"]?.get("cf_clearance"))
        assertEquals("cf_clearance=ok", killer.getCookieHeaders(url)["Cookie"])
        assertEquals(SolveBridge.SOLVER_USER_AGENT, killer.getCookieHeaders(url)["User-Agent"])
        assertEquals(200 to "real content", fetch())
        assertEquals(1, challenged.get())
    }

    @Test fun `clearance cookie headers tolerate empty parts but need one valid pair`() {
        assertTrue(SolveBridge.validCookieHeader("cf_clearance=ok;"))
        assertTrue(SolveBridge.validCookieHeader("cf_clearance=ok; ; __cf_bm=x"))
        assertFalse(SolveBridge.validCookieHeader(";"))
        assertFalse(SolveBridge.validCookieHeader("cf_clearance"))
        assertFalse(SolveBridge.validCookieHeader("bad name=x"))
    }
}
