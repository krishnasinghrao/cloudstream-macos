package com.lagradost.macos

import com.lagradost.cloudstream3.SubtitleFile
import com.lagradost.cloudstream3.utils.ExtractorApi
import com.lagradost.cloudstream3.utils.ExtractorLink
import com.lagradost.cloudstream3.utils.extractorApis
import com.lagradost.macos.models.AudioTrackDto
import com.lagradost.macos.models.ClearKeyDto
import com.lagradost.macos.models.StreamLinkDto
import com.lagradost.macos.worker.ExtractRequest
import com.lagradost.macos.worker.ExtractorDescriptor
import com.lagradost.macos.worker.RemoteProvider
import com.lagradost.macos.worker.WorkerExtensionRuntime
import com.lagradost.macos.worker.WorkerHandle
import com.lagradost.macos.worker.WorkerLauncher
import com.lagradost.macos.worker.WorkerPlugin
import com.lagradost.macos.worker.WorkerPool
import kotlinx.coroutines.runBlocking
import java.io.File
import kotlin.test.*

/**
 * Plan RT-12 against real worker JVMs: a provider in one extension resolves a
 * video host through an extractor another extension ships, the host's worker
 * starts on demand, routes never cycle, and disabled extensions are not used.
 */
class ExtractorRoutingTest {
    private val repo = SignedCatalogFixture("https://routing.invalid/repo.json")
    private lateinit var manager: InstallationManager
    private lateinit var host: DaemonState.InstalledExtension
    private lateinit var consumer: DaemonState.InstalledExtension

    @BeforeTest fun before() {
        ExtensionTestSupport.resetHome()
        WorkerPool.resetForTest()
        ExtensionTestSupport.allowUnsandboxedWorkers()
    }

    @AfterTest fun after() {
        WorkerPool.resetForTest()
        ExtensionTestSupport.resetHome()
    }

    private suspend fun install() {
        val fetcher = repo.publish(mapOf(
            "Host" to ExtensionTestSupport.extension("extractor-host"),
            "Consumer" to ExtensionTestSupport.extension("consumer"),
        ), revision = 1)
        manager = ExtensionTestSupport.use(InstallationManager(WorkerExtensionRuntime(WorkerLauncher(sandboxed = false)), fetcher))
        host = manager.install(repo.url, "Host")
        consumer = manager.install(repo.url, "Consumer")
    }

    private fun handle(record: DaemonState.InstalledExtension) =
        assertIs<WorkerPlugin>(PluginBridge.loadedInstallation(record.id)!!.plugin).handle

    private fun consumerProvider() = assertIs<RemoteProvider>(PluginBridge.loadedInstallation(consumer.id)!!.providers.single())

    @Test fun `extractor descriptors are recorded with the install receipt`() = runBlocking<Unit> {
        install()
        val stored = DaemonState.snapshot().installations.getValue(host.id)
        assertEquals(listOf(ExtractorDescriptor("FixtureHost", "https://host.invalid")), stored.extractorDescriptors)
        assertEquals(emptyList(), stored.providerDescriptors, "an extractor-only extension registers no provider")
        assertEquals(listOf("FixtureLoop"), DaemonState.snapshot().installations.getValue(consumer.id).extractorDescriptors.map { it.name })
    }

    @Test fun `a provider uses an extractor another extension ships, starting its stopped worker`() = runBlocking<Unit> {
        install()
        // Restore path: the receipt's descriptors register the host without starting it.
        manager.setEnabled(host.id, false)
        manager.setEnabled(host.id, true)
        assertFalse(handle(host).running, "extractor-only extensions register lazily too")
        // Every running worker is busy while the provider waits: routing may exceed the soft cap.
        WorkerPool.maxRunning = 1

        val response = ProviderExecutor.loadLinks(consumerProvider(), "https://host.invalid/v/42")
        val link = response.links.single()
        assertEquals("https://cdn.invalid/42.m3u8", link.url)
        assertEquals("M3U8", link.type)
        assertEquals(720, link.quality)
        assertEquals("42", link.headers["X-Fixture"])
        assertEquals("https://consumer.invalid/", link.headers["referer"], "the caller's referer reaches the extractor")
        assertEquals("host-data", link.extractorData)
        assertEquals("success", response.outcome)
        assertTrue(handle(host).running)
    }

    @Test fun `extract routes to extractor-only extensions`() = runBlocking<Unit> {
        install()
        val response = ExtractorRouter.extractFor(consumerProvider(), "https://host.invalid/v/7", null)
        assertEquals(listOf("https://cdn.invalid/7.m3u8"), response.links.map { it.url })
    }

    @Test fun `a trailer never runs an extractor in the engine's own process`() = runBlocking<Unit> {
        install()
        var ranHere = false
        val here = object : ExtractorApi() {
            override val name = "Here"
            override val mainUrl = "https://host.invalid"
            override val requiresReferer = false
            override suspend fun getUrl(url: String, referer: String?, subtitleCallback: (SubtitleFile) -> Unit, callback: (ExtractorLink) -> Unit) {
                ranHere = true
            }
        }
        extractorApis.add(here)
        try {
            val id = PluginBridge.providerId(consumerProvider())
            val answer = RouteHarness().use { it.post("/extract", """{"plugin":"$id","url":"https://host.invalid/v/7"}""") }
            assertEquals(200, answer.status)
            assertTrue("https://cdn.invalid/7.m3u8" in answer.body, answer.body)
            assertFalse(ranHere)
        } finally { extractorApis.remove(here) }
    }

    @Test fun `a trailer without a provider that can be used is refused`() = RouteHarness().use { routes ->
        for (body in listOf("""{"url":"https://host.invalid/v/7"}""", """{"plugin":"gone","url":"https://host.invalid/v/7"}""")) {
            val answer = routes.post("/extract", body)
            assertEquals(422, answer.status)
            assertTrue("provider unavailable" in answer.body)
        }
    }

    @Test fun `route cycles end instead of bouncing between extensions`() = runBlocking<Unit> {
        install()
        // cyclefixture.test -> consumer's extractor -> host.invalid/loop -> host's extractor -> cyclefixture.test (already visited).
        val started = System.currentTimeMillis()
        val response = ExtractorRouter.extractFor(consumerProvider(), "http://cyclefixture.test/start", null)
        assertEquals(emptyList(), response.links)
        assertTrue(System.currentTimeMillis() - started < 30_000, "the cycle is cut, not timed out")
        assertTrue(handle(host).running && handle(consumer).running)
    }

    @Test fun `disabled extensions are never routed to`() = runBlocking<Unit> {
        install()
        manager.setEnabled(host.id, false)
        val response = ProviderExecutor.loadLinks(consumerProvider(), "https://host.invalid/v/1")
        assertEquals(emptyList(), response.links)
        assertEquals("provider_no_data", response.failures.single().code)
    }

    @Test fun `a link keeps every field on its way through another extension`() = runBlocking<Unit> {
        val link = StreamLinkDto(url = "https://cdn.invalid/a.mpd", name = "Name", source = "Source", quality = 1080, type = "DASH",
            headers = mapOf("User-Agent" to "UA", "Cookie" to "a=1", "referer" to "https://site.invalid/"), extractorData = "data",
            audioTracks = listOf(AudioTrackDto("https://cdn.invalid/a.m4a", "English", "en", mapOf("User-Agent" to "UA", "Cookie" to "b=2"))))
        for (drm in listOf(null, ClearKeyDto(kid = "0".repeat(32), key = "a1".repeat(16)), ClearKeyDto(key = "a1".repeat(16)))) {
            val expected = link.copy(drm = drm)
            assertEquals(expected, LinkIntake().link(assertNotNull(ExtractorRouter.toExtractorLink(expected))))
        }
    }

    @Test fun `an extractor claims addresses only by a host it names`() {
        val record = DaemonState.InstalledExtension("a".repeat(64), "https://fixture.invalid/repo", "claims", "b".repeat(64),
            "generation", "c".repeat(64), 1, RepositoryService.SitePlugin(name = "claims"))
        val claimant = WorkerHandle(record, File("claims.cs3"), WorkerLauncher(sandboxed = false), false)
        val original = ExtractorRouter.registrations
        fun claims(mainUrl: String, url: String): Boolean {
            ExtractorRouter.registrations = { listOf(claimant to listOf(ExtractorDescriptor("Claims", mainUrl))) }
            return ExtractorRouter.candidates(url, emptySet()).isNotEmpty()
        }
        try {
            for (mainUrl in listOf("", "https://", "http://", "https://www.", "https://a", "https://a.b", "https://.test")) {
                assertFalse(claims(mainUrl, "https://videohost.test/e/x"), "'$mainUrl' names no host that could match")
            }
            assertFalse(claims("https://a.bc", "https://abxy.test/e"), "the shared scheme alone is no likeness")
            assertTrue(claims("https://videohost.test", "https://videohost.test/e/x"))
            assertTrue(claims("https://www.videohost.test/", "https://videohost.test/e/x"))
            assertTrue(claims("http://videohost.test", "http://videohost.test/e/x"))
            assertTrue(claims("https://videohost.test", "https://videohost.example/e/x"), "a mirror under another ending")
            assertTrue(claims("https://VideoHost.test", "http://videohost.test/e/x"), "neither capitals nor http make it another host")
            assertFalse(claims("https://videohost.test", "https://elsewhere.example/?from=https://videohost.test/"), "a path names no host")
            assertFalse(claims("https://user@videohost.test", "https://videohost.example/"))
            val long = "https://" + "a".repeat(100_000) + ".test"
            assertFalse(claims(long, "https://" + "a".repeat(50) + ".example/"), "no host's name is that long")
            assertFalse(claims("https://" + "a".repeat(50) + ".test", long + "/"))

            ExtractorRouter.registrations = { listOf(claimant to listOf(ExtractorDescriptor("Claims", "https://videohost.test"))) }
            assertTrue(ExtractorRouter.claimsExactly("http://www.videohost.test/e/x", "d".repeat(64)))
            assertFalse(ExtractorRouter.claimsExactly("https://videohost.example/e/x", "d".repeat(64)), "a like name is no claim")
            assertFalse(ExtractorRouter.claimsExactly("https://videohost.test/e/x", record.id), "nor is the asker's own extractor")
        } finally { ExtractorRouter.registrations = original }
    }

    @Test fun `route state from a worker is bounded by the engine`() = runBlocking<Unit> {
        install()
        assertNull(ExtractorRouter.route("https://host.invalid/v/1", null, ExtractorRoute.within(60_000, hops = ExtractorRouter.MAX_HOPS)))
        assertNull(ExtractorRouter.route("file:///etc/passwd", null, ExtractorRoute.within(60_000)), "only web URLs are routed")
        // An exhausted budget is not stretched by routing: nothing is called.
        assertEquals(emptyList(), ExtractorRouter.route("https://host.invalid/v/1", null, ExtractorRoute.within(0))?.links.orEmpty())
        // A worker cannot route back to itself, whatever visited set it claims.
        val self = ExtractorRouter.answer(host.id, ExtractRequest("https://host.invalid/v/1", visited = listOf("forged"), hops = -5))
        assertEquals(emptyList(), self.links)
        // Asked for the exact host only, a like name isn't enough.
        val alike = ExtractorRouter.answer(consumer.id, ExtractRequest("https://hosts.invalid/v/9", exactOnly = true))
        assertEquals(emptyList(), alike.links)
        // Another worker's request is answered.
        val routed = ExtractorRouter.answer(consumer.id, ExtractRequest("https://host.invalid/v/9", budgetMs = Long.MAX_VALUE))
        assertEquals(listOf("https://cdn.invalid/9.m3u8"), routed.links.map { it.url })
    }
}
