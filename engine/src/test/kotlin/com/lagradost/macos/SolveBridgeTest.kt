package com.lagradost.macos

import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import okhttp3.ResponseBody.Companion.toResponseBody
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

class SolveBridgeTest {

    @Test
    fun `pending tasks are listed and completed`() = runBlocking {
        val task = SolveBridge.newTask("https://challenged.example/page")
        assertTrue(SolveBridge.listPending().any { it.taskId == task.taskId })

        val completed = SolveBridge.complete(task.taskId, "https://challenged.example/page", "cf_clearance=abc")
        assertTrue(completed)

        val solution = SolveBridge.awaitSolution(task)
        assertNotNull(solution)
        assertEquals("cf_clearance=abc", solution.cookies)

        assertEquals("cf_clearance=abc", SolveBridge.cookieHeaderFor("https://challenged.example/other"))
    }

    @Test
    fun `a worker's solved cookies go only to that worker, never into the shared cache (L3)`() = runBlocking {
        val answer = async { SolveBridge.solveForWorker("https://worker-only.example/page") }
        val task = kotlinx.coroutines.withTimeout(5_000) {
            var found: SolveBridge.PendingTask? = null
            while (found == null) { found = SolveBridge.listPending().firstOrNull { it.targetUrl == "https://worker-only.example/page" }; kotlinx.coroutines.delay(10) }
            found
        }
        assertFalse(task.shared)
        assertTrue(SolveBridge.complete(task.taskId, null, "cf_clearance=worker"))
        assertEquals("cf_clearance=worker", answer.await(), "the requesting worker receives its cookies")
        kotlin.test.assertNull(SolveBridge.cookieHeaderFor("https://worker-only.example/other"),
            "engine-side and repository requests never reuse a worker's clearance")
    }

    @Test
    fun `locking the app releases requests waiting on a shared solve`() = runBlocking {
        val started = kotlinx.coroutines.CompletableDeferred<Unit>()
        val leader = async(kotlinx.coroutines.Dispatchers.Default) {
            SolveBridge.solveOnce("https://locked.example/a") { started.complete(Unit); kotlinx.coroutines.awaitCancellation() }
        }
        started.await()
        var secondSolve = false
        val joiner = async(kotlinx.coroutines.Dispatchers.Default) {
            SolveBridge.solveOnce("https://locked.example/b") { secondSolve = true; null }
        }
        kotlinx.coroutines.delay(100)
        SolveBridge.clearCachedCookies()
        kotlin.test.assertNull(kotlinx.coroutines.withTimeout(2_000) { joiner.await() })
        assertFalse(secondSolve, "the second request joined the running solve")
        leader.cancel()
    }

    @Test
    fun `a request challenged just after a solve uses that clearance instead of starting another`() = runBlocking {
        SolveBridge.applySolvedCookies("https://late.example/a", "cf_clearance=fresh")
        var solves = 0
        assertEquals("cf_clearance=fresh", SolveBridge.solveOnce("https://late.example/b") { solves++; "cf_clearance=other" })
        assertEquals(0, solves, "sent without the clearance, so the cached one is tried first")
        assertEquals("cf_clearance=new", SolveBridge.solveOnce("https://late.example/b", sent = "cf_clearance=fresh") { solves++; "cf_clearance=new" })
        assertEquals(1, solves, "refused with that same clearance, so the site is solved again")
        SolveBridge.clearCachedCookies()
    }

    @Test
    fun `unknown taskId is not completable`() {
        assertFalse(SolveBridge.complete("nonexistent", null, "cookies"))
    }

    @Test
    fun `blank cookies are rejected`() = runBlocking {
        val task = SolveBridge.newTask("https://x.example")
        assertFalse(SolveBridge.complete(task.taskId, null, "  "))
        SolveBridge.complete(task.taskId, null, "a=b") // cleanup so later tests are unaffected
        Unit
    }

    @Test
    fun `cookies are host-scoped`() = runBlocking {
        val task = SolveBridge.newTask("https://host-a.example/x")
        SolveBridge.complete(task.taskId, null, "a=1")
        assertNotNull(SolveBridge.cookieHeaderFor("https://host-a.example/y"))
        assertEquals(null, SolveBridge.cookieHeaderFor("https://host-b.example/y"))
    }

    @Test
    fun `manual cookie application is host-scoped`() {
        SolveBridge.applySolvedCookies("https://manual.example/a", "m=1")
        assertEquals("m=1", SolveBridge.cookieHeaderFor("https://manual.example/b"))
    }
    @Test fun `callback cannot retarget cookies or inject headers`() = runBlocking {
        val task = SolveBridge.newTask("https://original.example/path")
        assertFalse(SolveBridge.complete(task.taskId, "https://other.example/path", "a=1"))
        assertFalse(SolveBridge.complete(task.taskId, null, "a=1\r\nInjected: value"))
        assertTrue(SolveBridge.listPending().any { it.taskId == task.taskId })
        assertTrue(SolveBridge.complete(task.taskId, null, "a=1"))
        assertEquals("a=1", SolveBridge.cookieHeaderFor("https://original.example/other"))
        assertEquals(null, SolveBridge.cookieHeaderFor("http://original.example/path"))
        assertEquals(null, SolveBridge.cookieHeaderFor("https://original.example:8443/path"))
    }

    /** The app's solver gave up; the parked request ends now, not after 90 s, and is not offered again. */
    @Test fun `a failed solve ends the parked request at once and leaves the list`() = runBlocking {
        val started = System.currentTimeMillis()
        val answer = async { SolveBridge.solveForWorker("https://gave-up.example/page") }
        val task = kotlinx.coroutines.withTimeout(5_000) {
            var found: SolveBridge.PendingTask? = null
            while (found == null) { found = SolveBridge.listPending().firstOrNull { it.targetUrl == "https://gave-up.example/page" }; kotlinx.coroutines.delay(10) }
            found
        }
        assertTrue(SolveBridge.fail(task.taskId))
        kotlin.test.assertNull(kotlinx.coroutines.withTimeout(5_000) { answer.await() }, "unsolved, not a cancellation")
        assertTrue(System.currentTimeMillis() - started < 5_000)
        assertFalse(SolveBridge.listPending().any { it.taskId == task.taskId }, "not handed to the solver again")
        assertFalse(SolveBridge.fail(task.taskId), "an ended task is unknown")
        assertFalse(SolveBridge.complete(task.taskId, null, "cf_clearance=late"), "a late clearance cannot revive it")
    }

    @Test fun `a site whose challenge just failed is not parked again until its back-off ends`() = runBlocking<Unit> {
        val saved = SolveBridge.failedForMs
        try {
            SolveBridge.failedForMs = 400
            suspend fun parked(url: String): SolveBridge.PendingTask = kotlinx.coroutines.withTimeout(5_000) {
                var found: SolveBridge.PendingTask? = null
                while (found == null) { found = SolveBridge.listPending().firstOrNull { it.targetUrl == url }; kotlinx.coroutines.delay(10) }
                found
            }
            val first = async { SolveBridge.solveForWorker("https://backoff.example/a") }
            assertTrue(SolveBridge.fail(parked("https://backoff.example/a").taskId))
            kotlin.test.assertNull(first.await())

            // Same site, another page: ends at once, nothing handed to the solver.
            val started = System.currentTimeMillis()
            kotlin.test.assertNull(kotlinx.coroutines.withTimeout(2_000) { SolveBridge.solveForWorker("https://backoff.example/b") })
            assertTrue(System.currentTimeMillis() - started < 1_000)
            assertFalse(SolveBridge.listPending().any { it.targetUrl.startsWith("https://backoff.example/") })

            // Another site is unaffected.
            val other = async { SolveBridge.solveForWorker("https://elsewhere.example/") }
            SolveBridge.fail(parked("https://elsewhere.example/").taskId)
            other.await()

            // After the back-off the site is tried again.
            kotlinx.coroutines.delay(450)
            val again = async { SolveBridge.solveForWorker("https://backoff.example/c") }
            SolveBridge.fail(parked("https://backoff.example/c").taskId)
            again.await()
        } finally {
            SolveBridge.failedForMs = saved
        }
    }

    @Test fun `a site whose check was passed is asked again at once`() {
        val url = "https://passed.example/a"
        fun failOnce() = assertTrue(SolveBridge.fail(SolveBridge.newTask(url).taskId))
        failOnce()
        assertTrue(SolveBridge.recentlyFailed(url))
        assertTrue(SolveBridge.passedByPerson("https://passed.example/other"))
        assertFalse(SolveBridge.recentlyFailed(url), "the person answered it")

        // Two tasks for one site: the one that fails must not hold back what the other just earned.
        val cleared = SolveBridge.newTask(url)
        failOnce()
        assertTrue(SolveBridge.recentlyFailed(url))
        assertTrue(SolveBridge.complete(cleared.taskId, url, "cf_clearance=fixture"))
        assertFalse(SolveBridge.recentlyFailed(url))

        assertFalse(SolveBridge.passedByPerson("http://plain.example/"), "only an HTTPS site can have a check")
        assertFalse(SolveBridge.passedByPerson("not a url"))
    }

    @Test fun `a failed check counts for the extension that asked, a passed one for all`() {
        val url = "https://shared-site.example/a"
        val (one, other) = listOf("a".repeat(64), "b".repeat(64))
        assertTrue(SolveBridge.fail(SolveBridge.newTask(url, shared = false, installation = one).taskId))
        assertTrue(SolveBridge.recentlyFailed(url, one))
        assertFalse(SolveBridge.recentlyFailed(url, other))
        assertFalse(SolveBridge.recentlyFailed(url), "nor the engine's own requests")
        assertTrue(SolveBridge.complete(SolveBridge.newTask(url, shared = false, installation = other).taskId, url, "cf_clearance=fixture"))
        assertFalse(SolveBridge.recentlyFailed(url, one))
    }

    @Test fun `cancelled waits immediately release pending tasks`() = runBlocking {
        val task = SolveBridge.newTask("https://cancel.example/")
        kotlinx.coroutines.withTimeoutOrNull(10) { SolveBridge.awaitSolution(task) }
        assertFalse(SolveBridge.listPending().any { it.taskId == task.taskId })
        assertFalse(SolveBridge.complete(task.taskId, null, "a=1"))
    }

    @Test fun `interceptor reuses cookies using the full URL`() {
        val target = "https://interceptor.example/page"
        SolveBridge.applySolvedCookies(target, "cf_clearance=fixture")
        val client = okhttp3.OkHttpClient.Builder().addInterceptor(SolveInterceptor())
            .addInterceptor { chain ->
                assertEquals("cf_clearance=fixture", chain.request().header("Cookie"))
                okhttp3.Response.Builder().request(chain.request()).protocol(okhttp3.Protocol.HTTP_1_1)
                    .code(200).message("fixture").body("ok".toResponseBody()).build()
            }.build()
        client.newCall(okhttp3.Request.Builder().url(target).build()).execute().use {
            assertEquals(200, it.code)
        }
    }

}
