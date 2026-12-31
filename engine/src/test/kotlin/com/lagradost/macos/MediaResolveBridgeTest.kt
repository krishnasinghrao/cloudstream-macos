package com.lagradost.macos

import com.lagradost.cloudstream3.network.WebViewHost
import com.lagradost.cloudstream3.network.WebViewResolver
import com.lagradost.macos.worker.RemoteProvider
import com.lagradost.macos.worker.WorkerExtensionRuntime
import com.lagradost.macos.worker.WorkerLauncher
import com.lagradost.macos.worker.WorkerPool
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlin.test.*

/**
 * An extension's WebViewResolver runs as a page the app loads in
 * WebKit. These tests play the app's part (poll, report requests, complete).
 */
class MediaResolveBridgeTest {
    @BeforeTest fun before() { ExtensionTestSupport.resetHome(); WorkerPool.resetForTest(); MediaResolveBridge.clearForTest(); ExtensionTestSupport.allowUnsandboxedWorkers() }
    @AfterTest fun after() { WorkerPool.resetForTest(); MediaResolveBridge.clearForTest(); ExtensionTestSupport.resetHome() }

    private fun spec(timeoutMs: Long = 10_000) = MediaResolveSpec(
        url = "https://embed.invalid/e/1", intercept = PatternSpec("""\.m3u8"""),
        additional = listOf(PatternSpec("""/subs/[^/]+\.vtt$""")), userAgent = "Fixture-UA", timeoutMs = timeoutMs,
    )

    /** Plays the app: waits for the task, reports requests, completes. */
    private suspend fun actAsApp(reports: List<String>, cookies: Map<String, String> = emptyMap(), script: String? = null): MediaObserveResponseDto {
        val task = withTimeout(10_000) { while (MediaResolveBridge.pending().isEmpty()) delay(20); MediaResolveBridge.pending().single() }
        val response = MediaResolveBridge.observe(MediaObserveRequestDto(task.taskId, reports.map { MediaObservedRequestDto(it) }))
        assertTrue(MediaResolveBridge.complete(MediaCompleteRequestDto(task.taskId, script, cookies, "WebKit-UA", "https://embed.invalid/e/1")))
        return response
    }

    @Test fun `intercept stops the page and matches carry replay headers`() = runBlocking<Unit> {
        val result = async { MediaResolveBridge.resolve(spec()) }
        val response = actAsApp(listOf(
            "https://embed.invalid/e/1", "javascript:alert(1)", "https://cdn.invalid/subs/en.vtt",
            "https://cdn.invalid/hls/master.m3u8?token=signed", "https://cdn.invalid/late.m3u8",
        ), cookies = mapOf("cdn.invalid" to "session=abc"), script = "\"Fixture\"")
        assertTrue(response.stop, "the intercept match tells the app to stop")
        val outcome = assertNotNull(result.await())
        val stream = assertNotNull(outcome.intercepted)
        assertEquals("https://cdn.invalid/hls/master.m3u8?token=signed", stream.url, "signed query preserved; later requests ignored")
        assertEquals("https://embed.invalid/e/1", stream.headers["Referer"])
        assertEquals("WebKit-UA", stream.headers["User-Agent"])
        assertEquals("session=abc", stream.headers["Cookie"], "cookies only for the match's own host")
        assertEquals(listOf("https://cdn.invalid/subs/en.vtt"), outcome.additional.map { it.url })
        assertEquals("\"Fixture\"", outcome.scriptResult)
    }

    @Test fun `a page that never reaches the intercept returns what it collected`() = runBlocking<Unit> {
        val result = async { MediaResolveBridge.resolve(spec(timeoutMs = 1_500)) }
        withTimeout(5_000) { while (MediaResolveBridge.pending().isEmpty()) delay(20) }
        val id = MediaResolveBridge.pending().single().taskId
        assertFalse(MediaResolveBridge.observe(MediaObserveRequestDto(id, listOf(MediaObservedRequestDto("https://cdn.invalid/subs/a.vtt")))).stop)
        val outcome = assertNotNull(result.await(), "timeout keeps partial results, as Android does")
        assertNull(outcome.intercepted)
        assertEquals(1, outcome.additional.size)
        assertEquals(emptyList(), MediaResolveBridge.pending(), "the task is gone after its deadline")
        assertFalse(MediaResolveBridge.observe(MediaObserveRequestDto(id, emptyList())).known)
    }

    private fun resolver() = WebViewResolver(Regex("""\.m3u8"""), listOf(Regex("""/subs/[^/]+\.vtt$""")), timeout = 20_000)

    /** The resolver as an extension calls it, in this process instead of a worker. */
    private suspend fun <T> resolving(block: suspend () -> T): T {
        WebViewHost.resolver = { request -> MediaResolveBridge.resolve(MediaResolveBridge.spec(request))?.let(MediaResolveBridge::hostResult) }
        return try { block() } finally { WebViewHost.resolver = null }
    }

    @Test fun `a page ends when the extension says it found what it wants, with its cookies`() = runBlocking<Unit> {
        resolving {
            val heard = java.util.concurrent.CopyOnWriteArrayList<String>()
            val started = System.nanoTime()
            val found = async(kotlinx.coroutines.Dispatchers.IO) {
                resolver().resolveUsingWebView(okhttp3.Request.Builder().url("https://embed.invalid/e/1").build()) { heard += it.url.toString(); it.url.encodedPath.endsWith("b.vtt") }
            }
            withTimeout(5_000) { while (MediaResolveBridge.pending().isEmpty()) delay(20) }
            val id = MediaResolveBridge.pending().single().taskId
            fun observe(vararg urls: String) = MediaResolveBridge.observe(MediaObserveRequestDto(id, urls.map { MediaObservedRequestDto(it) }))
            assertFalse(observe("https://cdn.invalid/subs/a.vtt").stop)
            withTimeout(5_000) { while (heard.isEmpty()) delay(20) }
            assertFalse(observe().stop, "the first wasn't the one")
            observe("https://cdn.invalid/subs/b.vtt", "https://cdn.invalid/subs/c.vtt")
            withTimeout(5_000) { while (!observe().stop) delay(20) }
            assertTrue(MediaResolveBridge.complete(MediaCompleteRequestDto(id, cookies = mapOf("cdn.invalid" to "token=t"))))
            val (intercepted, additional) = found.await()
            assertNull(intercepted)
            assertEquals(listOf("https://cdn.invalid/subs/a.vtt", "https://cdn.invalid/subs/b.vtt"), additional.map { it.url.toString() })
            assertEquals("token=t", additional.last().header("Cookie"))
            assertEquals(2, heard.size, "each is reported once")
            assertTrue((System.nanoTime() - started) / 1_000_000 < 10_000, "long before the page's own limit")
        }
    }

    @Test fun `a page left to run on goes when nobody asks for it again`() = runBlocking<Unit> {
        MediaResolveBridge.leftPageMs = 200
        try {
            val first = async { MediaResolveBridge.resolve(spec().copy(early = true)) }
            withTimeout(5_000) { while (MediaResolveBridge.pending().isEmpty()) delay(20) }
            val id = MediaResolveBridge.pending().single().taskId
            assertTrue(MediaResolveBridge.observe(MediaObserveRequestDto(id, listOf(MediaObservedRequestDto("https://cdn.invalid/subs/a.vtt")))).known)
            assertEquals(id, first.await()?.page)
            delay(400)
            assertFalse(MediaResolveBridge.observe(MediaObserveRequestDto(id, emptyList())).known)
            assertNull(MediaResolveBridge.resolve(spec().copy(page = id)))
        } finally { MediaResolveBridge.leftPageMs = 10_000 }
    }

    @Test fun `requests and patterns are bounded`() = runBlocking<Unit> {
        assertFailsWith<IllegalArgumentException> { MediaResolveBridge.resolve(spec().copy(url = "file:///etc/passwd")) }
        assertFailsWith<IllegalArgumentException> { MediaResolveBridge.resolve(spec().copy(method = "DELETE")) }
        assertFailsWith<IllegalArgumentException> { MediaResolveBridge.resolve(spec().copy(intercept = PatternSpec("a".repeat(2_001)))) }
        // A catastrophic pattern against a crafted URL is cut off by the matching budget instead of hanging.
        val evil = spec(timeoutMs = 3_000).copy(intercept = PatternSpec("""^(a+)+$"""))
        val result = async { MediaResolveBridge.resolve(evil) }
        withTimeout(5_000) { while (MediaResolveBridge.pending().isEmpty()) delay(20) }
        val started = System.nanoTime()
        val response = MediaResolveBridge.observe(MediaObserveRequestDto(MediaResolveBridge.pending().single().taskId,
            listOf(MediaObservedRequestDto("https://x.invalid/" + "a".repeat(5_000) + "!"))))
        assertFalse(response.stop)
        assertTrue((System.nanoTime() - started) / 1_000_000 < 1_000, "matching is time-bounded")
        result.await()
        // Headers with control characters, a Host override or an invalid name never reach the app.
        val headers = async { MediaResolveBridge.resolve(spec(timeoutMs = 1_500).copy(userAgent = "UA\r\nX-Injected: 1",
            headers = mapOf("X-Ok" to "fine", "X-Split" to "a\r\nSet-Cookie: x=1", "Host" to "evil.invalid", "Bad Name" to "v"))) }
        withTimeout(5_000) { while (MediaResolveBridge.pending().isEmpty()) delay(20) }
        val pending = MediaResolveBridge.pending().single()
        assertEquals(mapOf("X-Ok" to "fine"), pending.headers)
        assertNull(pending.userAgent)
        headers.await()
        // At most MAX_PENDING pages wait at once.
        val waiting = (1..MediaResolveBridge.MAX_PENDING).map { async { MediaResolveBridge.resolve(spec(timeoutMs = 2_000)) } }
        withTimeout(5_000) { while (MediaResolveBridge.pending().size < MediaResolveBridge.MAX_PENDING) delay(20) }
        assertFailsWith<WorkerCapacityException> { MediaResolveBridge.resolve(spec()) }
        waiting.forEach { it.await() }
    }

    /** The matching budget is checked when a character is read, so these would never be stopped. */
    @Test fun `patterns that loop or branch over nothing are refused`() = runBlocking<Unit> {
        for (pattern in listOf(
            "(?:(?=)){2000000000}", "(?:(?:){2000000000}){2000000000}", "(?i){2000000000}", "a+{2000000000}",
            "(q*)\\1{2000000000}", "(?:|)".repeat(60) + "(?!)", "(?:(?=))?".repeat(60) + "(?!)",
            "(?:|\\b{g})".repeat(60) + "(?!)", "(?x)(?:(?=)){2 000 000 000}",
        )) {
            val failure = assertFailsWith<IllegalArgumentException>(pattern) {
                MediaResolveBridge.resolve(spec(timeoutMs = 1_000).copy(intercept = PatternSpec(pattern)))
            }
            assertEquals("WebViewResolver pattern is too expensive", failure.message, pattern)
        }
        assertFailsWith<IllegalArgumentException>("written with comments") {
            MediaResolveBridge.resolve(spec(timeoutMs = 1_000).copy(
                additional = listOf(PatternSpec("(?:(?=)){2 # billions\n000000000}", java.util.regex.Pattern.COMMENTS))))
        }
    }

    /** With canonical equivalence, compiling would try every order of the accents: twelve of them never end. */
    @Test fun `a pattern of many accents is compiled at once`() = runBlocking<Unit> {
        val accents = PatternSpec("a" + (0 until 12).map { '\u0300' + it }.joinToString(""), java.util.regex.Pattern.CANON_EQ)
        val result = async(kotlinx.coroutines.Dispatchers.IO) { MediaResolveBridge.resolve(spec(timeoutMs = 5_000).copy(intercept = accents)) }
        withTimeout(2_000) { while (MediaResolveBridge.pending().isEmpty()) delay(20) }
        assertTrue(MediaResolveBridge.complete(MediaCompleteRequestDto(MediaResolveBridge.pending().single().taskId)))
        result.await()
    }

    @Test fun `patterns extensions use are accepted`() = runBlocking<Unit> {
        val patterns = listOf(
            "[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}", "[a-z0-9]{64}/[0-9]{32}/[a-z]{64}",
            """(?i)^(?!.*(?:google|doubleclick)\b).*\.(?:m3u8|mp4|mpd)(?:[?#].*)?$""",
            """^https?://(?:[\w-]+\.)+[\w-]+(?::\d+)?(?:/[^\s?#]*)?(?:\?[^#\s]*)?(?:#\S*)?$""",
        ).map { PatternSpec(it) } + PatternSpec("(?:(?=)){2000000000}", java.util.regex.Pattern.LITERAL)
        val commented = PatternSpec("/hls/ [0-9]{4} # the year", java.util.regex.Pattern.COMMENTS)
        val result = async { MediaResolveBridge.resolve(spec().copy(intercept = commented, additional = patterns)) }
        assertTrue(actAsApp(listOf("https://cdn.invalid/hls/20", "https://cdn.invalid/hls/2024")).stop)
        assertEquals("https://cdn.invalid/hls/2024", assertNotNull(result.await()).intercepted?.url)
    }

    @Test fun `a page's wait ends on time while a slow pattern is still matched`() = runBlocking<Unit> {
        // Each address costs the whole matching budget, so this report takes longer than the wait.
        val slow = spec(timeoutMs = 1_000).copy(intercept = PatternSpec("""(a+)+$"""), additional = emptyList())
        val started = System.nanoTime()
        val result = async(kotlinx.coroutines.Dispatchers.Default) {
            MediaResolveBridge.resolve(slow).also { assertNull(it) }
            (System.nanoTime() - started) / 1_000_000
        }
        withTimeout(5_000) { while (MediaResolveBridge.pending().isEmpty()) delay(20) }
        val id = MediaResolveBridge.pending().single().taskId
        val report = MediaObserveRequestDto(id, (1..100).map { MediaObservedRequestDto("https://x.invalid/$it/" + "a".repeat(5_000) + "!") })
        val matching = async(kotlinx.coroutines.Dispatchers.Default) { MediaResolveBridge.observe(report); (System.nanoTime() - started) / 1_000_000 }
        assertTrue(result.await() < 2_500, "the wait is not held up by the matching")
        assertTrue(matching.await() < 3_500, "matching stops once nobody waits for the page")
    }

    /** End to end: a Kotlin-compiled extension's WebViewResolver, in its worker, resolved by the "app". */
    @Test fun `an extension's WebViewResolver resolves through the engine and the app`() = runBlocking<Unit> {
        val repo = SignedCatalogFixture("https://webview.invalid/repo.json")
        val fetcher = repo.publish(mapOf("WebView" to ExtensionTestSupport.extension("webview")), revision = 1)
        val manager = ExtensionTestSupport.use(InstallationManager(WorkerExtensionRuntime(WorkerLauncher(sandboxed = false)), fetcher))
        val record = manager.install(repo.url, "WebView")
        val provider = assertIs<RemoteProvider>(PluginBridge.loadedInstallation(record.id)!!.providers.single())
        val links = async { ProviderExecutor.loadLinks(provider, "https://embed.invalid/e/42") }
        actAsApp(listOf("https://cdn.invalid/subs/en.vtt", "https://cdn.invalid/hls/42.m3u8"),
            cookies = mapOf("cdn.invalid" to "token=t"), script = "\"Episode 42\"")
        val response = links.await()
        val link = response.links.single()
        assertEquals("https://cdn.invalid/hls/42.m3u8", link.url)
        assertEquals("WebView \"Episode 42\"", link.name, "scriptCallback receives the JSON-encoded result, as on Android")
        assertEquals("https://embed.invalid/e/1", link.headers["referer"] ?: link.headers["Referer"])
        assertEquals("token=t", link.headers["Cookie"])
        assertEquals(listOf("https://cdn.invalid/subs/en.vtt"), response.subtitles.map { it.url })
    }
}
