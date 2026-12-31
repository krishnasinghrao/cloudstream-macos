package com.lagradost.macos

import com.lagradost.cloudstream3.HomePageResponse
import com.lagradost.cloudstream3.LoadResponse
import com.lagradost.cloudstream3.MainAPI
import com.lagradost.cloudstream3.MainPageRequest
import com.lagradost.cloudstream3.SearchResponseList
import com.lagradost.cloudstream3.TvType
import com.lagradost.cloudstream3.mainPageOf
import com.lagradost.cloudstream3.newMovieLoadResponse
import com.lagradost.cloudstream3.plugins.BasePlugin
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse

/** What the engine does for the app ends when the app hangs up. */
class RouteDisconnectTest {
    private val installation = "d".repeat(64)

    @BeforeTest fun before() = ExtensionTestSupport.resetHome()
    @AfterTest fun after() = ExtensionTestSupport.resetHome()

    /** Every call waits for [gate]; [cancelled] completes when one is stopped before it opens. */
    private class Slow : MainAPI() {
        override var name = "RouteSlow"
        override var mainUrl = "https://slow.example"
        override val hasMainPage = true
        override val mainPage = mainPageOf("a" to "Shelf")
        val entered = CompletableDeferred<Unit>()
        val cancelled = CompletableDeferred<Unit>()
        val gate = CompletableDeferred<Unit>()

        private suspend fun hold() {
            entered.complete(Unit)
            try { gate.await() } finally { if (!gate.isCompleted) cancelled.complete(Unit) }
        }
        override suspend fun getMainPage(page: Int, request: MainPageRequest): HomePageResponse? { hold(); return null }
        override suspend fun search(query: String, page: Int): SearchResponseList? { hold(); return null }
        override suspend fun load(url: String): LoadResponse { hold(); return newMovieLoadResponse("Movie", url, TvType.Movie, "data") }
    }

    private fun publish(provider: MainAPI) = PluginBridge.publish(PluginBridge.LoadedPlugin(installation, "disconnect-route", "e".repeat(64), null,
        object : BasePlugin() {}, listOf(provider), emptyList(), emptyList(), emptyList()))

    private fun hangUp(path: String, post: String? = null) = runBlocking<Unit> {
        val slow = Slow().also(::publish)
        RouteHarness().use { routes ->
            val socket = withContext(Dispatchers.IO) { routes.streamSocket(path, post) }
            try {
                withTimeout(5_000) { slow.entered.await() }
                socket.setSoLinger(true, 0)
                socket.close()
                withTimeout(3_000) { slow.cancelled.await() }
            } finally {
                socket.close()
                slow.gate.complete(Unit)
            }
        }
    }

    @Test fun `hanging up ends a title page`() = hangUp("/details?plugin=RouteSlow&url=https://slow.example/1")

    @Test fun `hanging up ends a homepage`() = hangUp("/home?plugin=RouteSlow")

    @Test fun `hanging up ends the extension test`() = hangUp("/test/run", """{"providers":["RouteSlow"]}""")

    @Test fun `a title page that someone else waits for goes on`() = runBlocking<Unit> {
        val slow = Slow().also(::publish)
        val path = "/details?plugin=RouteSlow&url=https://slow.example/1"
        RouteHarness().use { routes ->
            val socket = withContext(Dispatchers.IO) { routes.streamSocket(path) }
            try {
                withTimeout(5_000) { slow.entered.await() }
                val second = async(Dispatchers.IO) { routes.get(path) }
                delay(500) // It joins the load that runs.
                socket.setSoLinger(true, 0)
                socket.close()
                delay(300)
                assertFalse(slow.cancelled.isCompleted)
                slow.gate.complete(Unit)
                assertEquals(200, withTimeout(5_000) { second.await() }.status)
            } finally {
                socket.close()
                slow.gate.complete(Unit)
            }
        }
    }
}
