package com.lagradost.macos

import com.lagradost.cloudstream3.MainAPI
import com.lagradost.cloudstream3.SubtitleFile
import com.lagradost.cloudstream3.TvType
import com.lagradost.cloudstream3.newMovieSearchResponse
import com.lagradost.cloudstream3.newSearchResponseList
import com.lagradost.cloudstream3.newSubtitleFile
import com.lagradost.cloudstream3.utils.ExtractorLink
import com.lagradost.cloudstream3.utils.ExtractorLinkType
import com.lagradost.cloudstream3.utils.newExtractorLink
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import java.util.Collections
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/**
 * Progressive link resolution: links are
 * reported as extractors produce them, the complete response is sorted and
 * cached, and stream URLs keep their signed query strings.
 */
class LinksStreamingTest {
    /** Resolved links (also partial ones) are kept briefly; each test starts without them. */
    @kotlin.test.AfterTest fun forgetLinks() = ProviderExecutor.invalidateCaches()

    /** Emits a fast low-quality link, then (after a delay) a slow 1080p one. */
    private class StagedApi(override var name: String) : MainAPI() {
        override var mainUrl = "https://staged.example"
        override val supportedTypes = setOf(TvType.Movie)
        var calls = 0

        override suspend fun loadLinks(
            data: String,
            isCasting: Boolean,
            subtitleCallback: (SubtitleFile) -> Unit,
            callback: (ExtractorLink) -> Unit,
        ): Boolean {
            calls++
            callback(
                newExtractorLink("fast", "Fast", "https://cdn.example/fast.m3u8?ref=site&crc=ab12", ExtractorLinkType.M3U8) {
                    quality = 480
                },
            )
            subtitleCallback(newSubtitleFile("English", "https://subs.example/en.vtt"))
            subtitleCallback(newSubtitleFile("English", "https://subs.example/en.vtt")) // duplicate
            delay(300)
            callback(
                newExtractorLink("slow", "Slow", "https://cdn.example/slow.mp4?utm_source=x&token=t", ExtractorLinkType.VIDEO) {
                    quality = 1080
                },
            )
            return true
        }
    }

    /** Reports one link and a subtitle, then holds its resolution open until released. */
    private class GatedApi(override var name: String) : MainAPI() {
        override var mainUrl = "https://gated.example"
        override val supportedTypes = setOf(TvType.Movie)
        val calls = AtomicInteger()
        val firstSent = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val cancelled = AtomicBoolean(false)

        override suspend fun loadLinks(
            data: String,
            isCasting: Boolean,
            subtitleCallback: (SubtitleFile) -> Unit,
            callback: (ExtractorLink) -> Unit,
        ): Boolean {
            calls.incrementAndGet()
            callback(newExtractorLink("first", "First", "https://cdn.example/first.mp4", ExtractorLinkType.VIDEO) { quality = 720 })
            subtitleCallback(newSubtitleFile("English", "https://subs.example/en.vtt"))
            firstSent.complete(Unit)
            try {
                release.await()
            } catch (cancel: CancellationException) {
                cancelled.set(true)
                throw cancel
            }
            callback(newExtractorLink("second", "Second", "https://cdn.example/second.mp4", ExtractorLinkType.VIDEO) { quality = 1080 })
            return true
        }
    }

    @Test
    fun `identical requests in flight share one resolution and each receives every link`() = runBlocking {
        val api = GatedApi("Shared-${System.nanoTime()}")
        val firstLinks = Collections.synchronizedList(mutableListOf<String>())
        val secondLinks = Collections.synchronizedList(mutableListOf<String>())
        val secondSubtitles = Collections.synchronizedList(mutableListOf<String>())
        val first = async(Dispatchers.IO) {
            ProviderExecutor.loadLinksStreaming(api, "episode-shared", onLink = { firstLinks += it.source }, onSubtitle = {})
        }
        api.firstSent.await()
        val second = async(Dispatchers.IO) {
            ProviderExecutor.loadLinksStreaming(api, "episode-shared", onLink = { secondLinks += it.source },
                onSubtitle = { secondSubtitles += it.url })
        }
        withTimeout(5_000) { while (secondLinks.isEmpty()) delay(10) }
        assertEquals(listOf("first"), secondLinks.toList(), "what was found so far is replayed")
        api.release.complete(Unit)
        val shared = first.await()
        val joined = second.await()
        assertEquals(1, api.calls.get(), "the extension ran once")
        assertEquals(listOf("first", "second"), firstLinks.toList())
        assertEquals(listOf("first", "second"), secondLinks.toList(), "then it follows live")
        assertEquals(listOf("https://subs.example/en.vtt"), secondSubtitles.toList())
        assertEquals(shared.links.map { it.source }, joined.links.map { it.source })
        assertEquals(listOf("second", "first"), joined.links.map { it.source }, "the complete response is quality-sorted")
    }

    @Test
    fun `cancelling one request leaves the shared resolution running, cancelling the last stops it`() = runBlocking {
        val api = GatedApi("Cancel-${System.nanoTime()}")
        val kept = async(Dispatchers.IO) { ProviderExecutor.loadLinksStreaming(api, "episode-cancel", onLink = {}, onSubtitle = {}) }
        api.firstSent.await()
        val joined = CompletableDeferred<Unit>()
        val leaving = async(Dispatchers.IO) {
            ProviderExecutor.loadLinksStreaming(api, "episode-cancel", onLink = { joined.complete(Unit) }, onSubtitle = {})
        }
        withTimeout(5_000) { joined.await() }
        leaving.cancelAndJoin()
        delay(100)
        assertFalse(api.cancelled.get(), "the other request still needs the resolution")
        api.release.complete(Unit)
        assertEquals(listOf("second", "first"), kept.await().links.map { it.source })
        assertEquals(1, api.calls.get())

        val alone = GatedApi("Alone-${System.nanoTime()}")
        val only = async(Dispatchers.IO) { ProviderExecutor.loadLinksStreaming(alone, "episode-alone", onLink = {}, onSubtitle = {}) }
        alone.firstSent.await()
        only.cancelAndJoin()
        withTimeout(5_000) { while (!alone.cancelled.get()) delay(10) }
    }

    @Test
    fun `a request after the extension changed starts its own resolution, and both callers are answered`() = runBlocking {
        val api = GatedApi("Changed-${System.nanoTime()}")
        val before = async(Dispatchers.IO) { ProviderExecutor.loadLinksStreaming(api, "episode-changed", onLink = {}, onSubtitle = {}) }
        api.firstSent.await()
        ProviderExecutor.invalidateProvider(PluginBridge.providerId(api))
        val after = async(Dispatchers.IO) { ProviderExecutor.loadLinksStreaming(api, "episode-changed", onLink = {}, onSubtitle = {}) }
        withTimeout(5_000) { while (api.calls.get() < 2) delay(10) }
        api.release.complete(Unit)
        assertEquals(listOf("second", "first"), before.await().links.map { it.source }, "a caller already waiting keeps its answer")
        assertEquals(listOf("second", "first"), after.await().links.map { it.source })
        assertEquals(2, api.calls.get(), "the new request did not join the old version's resolution")
        assertFalse(api.cancelled.get())
    }

    @Test
    fun `a refresh runs anew, is joined by later requests and never waits for a slow reader`() = runBlocking {
        val api = GatedApi("Refresh-${System.nanoTime()}")
        val before = async(Dispatchers.IO) { ProviderExecutor.loadLinksStreaming(api, "episode-refresh", onLink = {}, onSubtitle = {}) }
        api.firstSent.await()
        val reading = java.util.concurrent.CountDownLatch(1)
        val refresh = async(Dispatchers.IO) {
            ProviderExecutor.loadLinksStreaming(api, "episode-refresh", onLink = { reading.await() }, onSubtitle = {}, refresh = true)
        }
        withTimeout(5_000) { while (api.calls.get() < 2) delay(10) }
        val later = async(Dispatchers.IO) { ProviderExecutor.loadLinksStreaming(api, "episode-refresh", onLink = {}, onSubtitle = {}) }
        api.release.complete(Unit)
        try {
            withTimeout(5_000) {
                assertEquals(listOf("second", "first"), before.await().links.map { it.source })
                assertEquals(listOf("second", "first"), later.await().links.map { it.source }, "the refresh's reader is still at its first link")
            }
        } finally { reading.countDown() }
        assertEquals(listOf("second", "first"), refresh.await().links.map { it.source })
        assertEquals(2, api.calls.get())
    }

    @Test
    fun `links are reported progressively before resolution completes`() = runBlocking {
        val api = StagedApi("Staged-${System.nanoTime()}")
        val arrivals = mutableListOf<Pair<String, Long>>()
        val start = System.currentTimeMillis()

        val response = ProviderExecutor.loadLinksStreaming(
            api,
            "episode-1",
            onLink = { link -> arrivals += link.source to (System.currentTimeMillis() - start) },
            onSubtitle = {},
        )

        assertEquals(listOf("fast", "slow"), arrivals.map { it.first })
        // Measured between the two links, not from the start: one-time class
        // loading in a fresh JVM lands before the first link (PROC-03).
        val gap = arrivals[1].second - arrivals[0].second
        assertTrue(gap >= 250, "first link must be emitted before the slow extractor's 300 ms, not with it (gap $gap ms)")
        assertTrue(arrivals[1].second >= 250, "second link arrives after its extractor delay")
        assertEquals(listOf(1080, 480), response.links.map { it.quality }, "complete response is quality-sorted")
    }

    @Test
    fun `subtitles are deduplicated by url`() = runBlocking {
        val api = StagedApi("Subs-${System.nanoTime()}")
        val subtitles = mutableListOf<String>()
        val response = ProviderExecutor.loadLinksStreaming(api, "episode-1", onLink = {}, onSubtitle = { subtitles += it.url })
        assertEquals(listOf("https://subs.example/en.vtt"), subtitles)
        assertEquals(1, response.subtitles.size)
    }

    @Test
    fun `stream urls keep signed query parameters`() = runBlocking {
        val api = StagedApi("Signed-${System.nanoTime()}")
        val response = ProviderExecutor.loadLinks(api, "episode-1")
        val fast = response.links.first { it.source == "fast" }
        val slow = response.links.first { it.source == "slow" }
        assertEquals("https://cdn.example/fast.m3u8?ref=site&crc=ab12", fast.url, "ambiguous keys must survive (A4)")
        assertEquals("https://cdn.example/slow.mp4?token=t", slow.url, "unambiguous marketing ids are still stripped")
    }

    @Test
    fun `resolved links are cached and replayed through the streaming callbacks`() = runBlocking {
        val api = StagedApi("Cache-${System.nanoTime()}")
        ProviderExecutor.loadLinks(api, "episode-cache")
        assertEquals(1, api.calls)

        val replayed = mutableListOf<String>()
        val start = System.currentTimeMillis()
        val second = ProviderExecutor.loadLinksStreaming(api, "episode-cache", onLink = { replayed += it.source }, onSubtitle = {})
        assertEquals(1, api.calls, "a cached resolution must not re-run the extractors (A3)")
        assertTrue(System.currentTimeMillis() - start < 100, "cache hit is immediate")
        assertEquals(2, second.links.size)
        assertEquals(setOf("fast", "slow"), replayed.toSet())

        ProviderExecutor.loadLinks(api, "episode-other")
        assertEquals(2, api.calls, "different episode data is a different cache key")
    }

    @Test
    fun `what a lookup found before its time ran out is shown again at once, unless there is more time now`() = runBlocking {
        val api = GatedApi("CutShort-${System.nanoTime()}")
        suspend fun load(budgetMs: Long?) = ProviderExecutor.loadLinks(api, "episode-late", budgetMs = budgetMs)
        val cut = load(1_000)
        assertEquals(listOf("first"), cut.links.map { it.source })
        assertEquals(listOf("timeout"), cut.failures.map { it.code })
        assertEquals(listOf("first"), load(1_000).links.map { it.source })
        assertEquals(1, api.calls.get(), "no more time than before: the extension isn't asked again")

        api.release.complete(Unit)
        assertEquals(2, load(2_000).links.size)
        assertEquals(2, api.calls.get())
        assertEquals(2, load(null).links.size)
        assertEquals(2, api.calls.get(), "a complete answer serves any request")
    }

    @Test
    fun `a partial resolution is kept for a shorter time than a complete one`() = runBlocking {
        var clock = 0L
        ProviderExecutor.now = { clock }
        try {
            val api = GatedApi("Partial-${System.nanoTime()}")
            ProviderExecutor.loadLinks(api, "episode-partial", budgetMs = 1_000)
            clock += ProviderExecutor.PARTIAL_LINKS_CACHE_TTL_MS + 1
            api.release.complete(Unit)
            assertEquals(2, ProviderExecutor.loadLinks(api, "episode-partial", budgetMs = 1_000).links.size)
            clock += ProviderExecutor.PARTIAL_LINKS_CACHE_TTL_MS + 1
            ProviderExecutor.loadLinks(api, "episode-partial", budgetMs = 1_000)
            assertEquals(2, api.calls.get())
        } finally {
            ProviderExecutor.now = System::currentTimeMillis
        }
    }

    @Test
    fun `a process that remembers nothing asks the extension each time`() = runBlocking {
        val calls = AtomicInteger()
        val api = object : MainAPI() {
            override var name = "Forgetful-${System.nanoTime()}"
            override suspend fun search(query: String, page: Int) = newSearchResponseList(
                listOf(newMovieSearchResponse("Found", "https://staged.example/1")).also { calls.incrementAndGet() }, false)
        }
        ProviderExecutor.remembersAnswers = false
        try {
            repeat(2) { assertEquals(1, ProviderExecutor.searchOne(api, "x").results.size) }
        } finally {
            ProviderExecutor.remembersAnswers = true
        }
        assertEquals(2, calls.get())
    }
}
