package com.lagradost.macos

import com.lagradost.cloudstream3.MainAPI
import com.lagradost.cloudstream3.SearchResponse
import com.lagradost.cloudstream3.SearchResponseList
import com.lagradost.cloudstream3.newMovieSearchResponse
import com.lagradost.cloudstream3.newSearchResponseList
import com.lagradost.cloudstream3.plugins.BasePlugin
import com.lagradost.macos.models.SearchStreamEventDto
import kotlinx.coroutines.*
import kotlinx.serialization.json.Json
import kotlin.test.*

class SearchStreamRouteTest {
    private val installation = "d".repeat(64)

    @BeforeTest fun before() = ExtensionTestSupport.resetHome()
    @AfterTest fun after() = ExtensionTestSupport.resetHome()

    @Test fun `stream emits a fast result and disconnect cancels unfinished provider work`() = runBlocking<Unit> {
        val entered = CompletableDeferred<Unit>()
        val cancelled = CompletableDeferred<Unit>()
        val gate = CompletableDeferred<Unit>()
        val slow = object : MainAPI() {
            override var name = "RouteSlow"
            override suspend fun search(query: String): List<SearchResponse> {
                entered.complete(Unit)
                try { gate.await(); return emptyList() } finally { cancelled.complete(Unit) }
            }
        }
        val fast = object : MainAPI() {
            override var name = "RouteFast"
            override suspend fun search(query: String): List<SearchResponse> {
                entered.await()
                return emptyList()
            }
        }
        PluginBridge.publish(PluginBridge.LoadedPlugin(installation, "search-route", "e".repeat(64), null,
            object : BasePlugin() {}, listOf(slow, fast), emptyList(), emptyList(), emptyList()))
        RouteHarness().use { routes ->
            val socket = withContext(Dispatchers.IO) { routes.streamSocket("/search/stream?q=fixture&plugins=RouteFast,RouteSlow") }
            try {
                val line = withContext(Dispatchers.IO) {
                    val reader = socket.getInputStream().bufferedReader()
                    var line: String
                    do { line = reader.readLine() ?: error("Stream closed before the first provider result") }
                    while (!line.contains("provider_result"))
                    line
                }
                assertTrue(line.contains("RouteFast"))
                assertFalse(cancelled.isCompleted, "Progressive output does not wait for the slow provider")
                socket.setSoLinger(true, 0)
                socket.close()
                withTimeout(3_000) { cancelled.await() }
            } finally {
                socket.close()
                gate.complete(Unit)
            }
        }
    }

    /** The app reads events line by line, and these characters end a line for many readers. */
    @Test fun `an event stays one line when a title holds a Unicode line end`() {
        val title = "Wait\u0085 a\u2028b\u2029c"
        val provider = object : MainAPI() {
            override var name = "RouteLines"
            override suspend fun search(query: String, page: Int): SearchResponseList =
                newSearchResponseList(listOf(newMovieSearchResponse(title, "https://lines.example/1")), false)
        }
        PluginBridge.publish(PluginBridge.LoadedPlugin(installation, "search-lines", "e".repeat(64), null,
            object : BasePlugin() {}, listOf(provider), emptyList(), emptyList(), emptyList()))
        val body = RouteHarness().use { it.get("/search/stream?q=lines&plugins=RouteLines").body }
        assertTrue(body.none { it in "\u0085\u2028\u2029" })
        val events = body.trim().split('\n').map { Json.decodeFromString(SearchStreamEventDto.serializer(), it) }
        assertEquals(listOf("provider_result", "done"), events.map { it.type })
        assertEquals(title, events.first().results.single().name)
    }
}
