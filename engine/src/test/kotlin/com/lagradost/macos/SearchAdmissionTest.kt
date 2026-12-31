package com.lagradost.macos

import com.lagradost.cloudstream3.MainAPI
import com.lagradost.cloudstream3.SearchResponse
import com.lagradost.cloudstream3.SearchResponseList
import com.lagradost.cloudstream3.newMovieSearchResponse
import com.lagradost.cloudstream3.newSearchResponseList
import com.lagradost.macos.models.DetailsDto
import kotlinx.coroutines.*
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.*

/** Streaming uses searchOne; batch must share that exact operation permit. */
class SearchAdmissionTest {
    /** Search results are remembered (ProviderExecutor search memory); each test starts without them. */
    @kotlin.test.AfterTest fun forgetSearches() = ProviderExecutor.invalidateCaches()

    private class GatedProvider(private val gate: CompletableDeferred<Unit>,
                                private val active: AtomicInteger, private val maximum: AtomicInteger,
                                private val entered: AtomicInteger) : MainAPI() {
        // Distinct names: identical searches of one provider in flight are shared.
        override var name = "Admission-${counter.incrementAndGet()}"
        companion object { private val counter = AtomicInteger() }
        override suspend fun search(query: String): List<SearchResponse> {
            val concurrent = active.incrementAndGet()
            maximum.accumulateAndGet(concurrent, ::maxOf)
            entered.incrementAndGet()
            try { gate.await(); return emptyList() } finally { active.decrementAndGet() }
        }
    }

    private suspend fun until(predicate: () -> Boolean) = withTimeout(2_000) {
        while (!predicate()) delay(5)
    }

    @Test fun `batch and streaming search share eight actual operation permits`() = runBlocking<Unit> {
        val gate = CompletableDeferred<Unit>()
        val active = AtomicInteger()
        val maximum = AtomicInteger()
        val entered = AtomicInteger()
        fun provider() = GatedProvider(gate, active, maximum, entered)
        val streams = (1..8).map { async(Dispatchers.IO) { ProviderExecutor.searchOne(provider(), "stream") } }
        until { active.get() == 8 }
        val batch = async(Dispatchers.IO) { ProviderExecutor.searchAll("batch", (1..12).map { provider() }) }
        val furtherStreams = (1..6).map { async(Dispatchers.IO) { ProviderExecutor.searchOne(provider(), "stream") } }
        delay(100)
        assertEquals(8, entered.get(), "Neither endpoint may bypass an occupied shared bound")
        gate.complete(Unit)
        withTimeout(3_000) { streams.awaitAll(); furtherStreams.awaitAll(); batch.await() }
        assertEquals(26, entered.get())
        assertEquals(8, maximum.get())
        assertEquals(0, active.get())
    }

    @Test fun `cancellation releases held permits and never starts cancelled queued providers`() = runBlocking<Unit> {
        val blocked = CompletableDeferred<Unit>()
        val active = AtomicInteger()
        val maximum = AtomicInteger()
        val entered = AtomicInteger()
        val held = (1..8).map {
            async(Dispatchers.IO) { ProviderExecutor.searchOne(GatedProvider(blocked, active, maximum, entered), "held") }
        }
        until { active.get() == 8 }
        val queued = async(Dispatchers.IO) {
            ProviderExecutor.searchAll("queued", (1..8).map { GatedProvider(blocked, active, maximum, entered) })
        }
        delay(100)
        queued.cancelAndJoin()
        held.forEach { it.cancel() }
        held.joinAll()
        assertEquals(8, entered.get())
        assertEquals(0, active.get())
        val ready = CompletableDeferred<Unit>().apply { complete(Unit) }
        withTimeout(2_000) {
            ProviderExecutor.searchAll("after cancellation", (1..8).map { GatedProvider(ready, active, maximum, entered) })
        }
        assertEquals(16, entered.get(), "All permits remain reusable")
    }

    @Test fun `fast provider result is available before a slow sibling finishes`() = runBlocking<Unit> {
        val slowGate = CompletableDeferred<Unit>()
        val active = AtomicInteger()
        val maximum = AtomicInteger()
        val entered = AtomicInteger()
        val slow = async(Dispatchers.IO) {
            ProviderExecutor.searchOne(GatedProvider(slowGate, active, maximum, entered), "slow")
        }
        until { entered.get() == 1 }
        val fast = withTimeout(1_000) {
            ProviderExecutor.searchOne(GatedProvider(CompletableDeferred<Unit>().apply { complete(Unit) }, active, maximum, entered), "fast")
        }
        assertNull(fast.error)
        assertFalse(slow.isCompleted)
        slowGate.complete(Unit)
        assertNull(slow.await().error)
    }

    private class TitledProvider(override var name: String, private val title: String) : MainAPI() {
        val searches = AtomicInteger()
        override suspend fun search(query: String, page: Int): SearchResponseList {
            searches.incrementAndGet()
            return newSearchResponseList(listOf(newMovieSearchResponse(title, "https://titled.example/1")), false)
        }
    }

    @Test fun `remembered searches are bounded by their text, not only by their number`() = runBlocking<Unit> {
        val long = "t".repeat((AnswerCache.MAX_TEXT / 4).toInt() - 1_000)
        repeat(30) { assertNull(ProviderExecutor.searchOne(TitledProvider("Long-$it", long), "titles").error) }
        assertTrue(ProviderExecutor.rememberedSearchText in long.length..AnswerCache.MAX_TEXT)

        val small = TitledProvider("Small", "A title")
        val tooLong = TitledProvider("TooLong", long + long)
        repeat(2) { ProviderExecutor.searchOne(small, "titles"); ProviderExecutor.searchOne(tooLong, "titles") }
        assertEquals(1, small.searches.get())
        assertEquals(2, tooLong.searches.get(), "one answer never takes the place of all the others")
    }

    @Test fun `a page too long to remember is loaded again`() {
        val provider = TitledProvider("Pages", "A title")
        fun page(plot: String) = DetailsDto(provider = "Pages", url = "https://titled.example/1", name = "A title", type = "Movie", plot = plot)
        ProviderExecutor.storeDetails(provider, "https://titled.example/1", page("short"))
        assertEquals("short", ProviderExecutor.cachedDetails(provider, "https://titled.example/1")?.plot)
        ProviderExecutor.storeDetails(provider, "https://titled.example/1", page("p".repeat((AnswerCache.MAX_TEXT / 4).toInt())))
        assertNull(ProviderExecutor.cachedDetails(provider, "https://titled.example/1"))
    }

    @Test fun `an answer cache counts its text and drops the least recently used first`() {
        val cache = AnswerCache<String>(maxEntries = 3, maxText = 40) { it.length.toLong() }
        cache["a"] = "1".repeat(9)
        cache["b"] = "2".repeat(9)
        cache["c"] = "3".repeat(9)
        assertEquals(30L, cache.text)
        assertNotNull(cache["a"])
        cache["d"] = "4"
        assertNull(cache["b"], "over the number of entries")
        assertEquals(22L, cache.text)
        cache["a"] = "5".repeat(20)
        assertNull(cache["a"], "over a quarter of the text")
        cache.removeAll { it == "c" }
        assertEquals(2L, cache.text)
        cache.removeAll { true }
        assertEquals(0L, cache.text)
    }
}
