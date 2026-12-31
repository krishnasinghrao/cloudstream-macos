package com.lagradost.macos

import com.lagradost.macos.worker.ProviderDescriptor
import com.lagradost.macos.worker.RemoteProvider
import com.lagradost.macos.worker.WorkerHandle
import com.lagradost.macos.worker.WorkerLauncher
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.*
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import kotlin.test.*

/** IPC v4 contract through the real HTTP stack. */
class ExtensionRoutesTest {
    private val repo = SignedCatalogFixture("https://routes.invalid/repo.json")
    private val bytes = "route fixture artifact".toByteArray()
    private lateinit var runtime: FakeRuntime

    @BeforeTest fun before() {
        ExtensionTestSupport.resetHome()
        runtime = FakeRuntime()
        runBlocking { ExtensionTestSupport.use(InstallationManager(runtime, repo.publish(mapOf("Ext" to bytes), 1))) }
    }
    @AfterTest fun after() = ExtensionTestSupport.resetHome()

    private val id = InstallationProofStore.installationId(repo.url, "Ext")
    private fun JsonElement.obj() = jsonObject
    private fun JsonObject.str(key: String) = getValue(key).jsonPrimitive.content

    @Test fun `unauthenticated requests are rejected`() = RouteHarness().use { http ->
        assertEquals(401, http.get("/plugins", auth = false).status)
        assertEquals(200, http.get("/health", auth = false).status)
    }

    @Test fun `health answers at once, or when asked to, after the extensions are restored`() = RouteHarness().use { http ->
        fun phase(response: RouteHarness.Response) = response.json.obj().getValue("extensions").obj().str("phase")
        assertEquals("idle", phase(http.get("/health")))
        assertEquals(401, http.get("/health?untilRestored=1", auth = false).status)
        val waiting = java.util.concurrent.CompletableFuture.supplyAsync { http.get("/health?untilRestored=1") }
        Thread.sleep(300)
        assertFalse(waiting.isDone)
        runBlocking { RepositoryService.installations.restoreAll() }
        val answer = waiting.get(10, java.util.concurrent.TimeUnit.SECONDS)
        assertEquals(200, answer.status)
        assertEquals("ready", phase(answer))
    }

    @Test fun `install then installed list reports receipt metadata without paths`() = RouteHarness().use { http ->
        val installed = http.post("/plugins/install", """{"repoUrl":"${repo.url}","internalName":"Ext"}""")
        assertEquals(200, installed.status, installed.body)
        val list = http.get("/plugins").json.jsonArray
        val dto = list.single().obj()
        assertEquals(id, dto.str("id"))
        assertEquals("Ext", dto.str("internalName"))
        assertEquals("1", dto.str("version"))
        // Signed by the fixture's own key, which no policy pins.
        assertEquals("false", dto.str("verified"))
        assertEquals("signed", dto.str("tier"))
        assertEquals("running", dto.str("state"))
        assertFalse(dto.toString().contains(CloudDirs.home.path), "no local filesystem paths over IPC")
    }

    @Test fun `enable toggle uses installation ids and unknown ids are typed errors`() = RouteHarness().use { http ->
        http.post("/plugins/install", """{"repoUrl":"${repo.url}","internalName":"Ext"}""")
        val disabled = http.post("/plugins/setEnabled", """{"installationId":"$id","enabled":false}""")
        assertEquals(200, disabled.status, disabled.body)
        assertEquals("disabled", disabled.json.obj().str("state"))
        assertFalse(DaemonState.snapshot().installations.getValue(id).enabled)
        assertNull(runtime.generation(id))
        assertTrue(DaemonState.snapshot().disabledProviders.isEmpty(), "no arbitrary strings are written into provider state")
        val unknown = http.post("/plugins/setEnabled", """{"installationId":"${"f".repeat(64)}","enabled":false}""")
        assertEquals(404, unknown.status)
        assertEquals("unknown_extension", unknown.json.obj().str("code"))
    }

    @Test fun `unloaded receipts stay listed with an error and can be retried or uninstalled`() = RouteHarness().use { http ->
        http.post("/plugins/install", """{"repoUrl":"${repo.url}","internalName":"Ext"}""")
        runtime.remove(id)
        runtime.onPrepare = { error("boom") }
        assertEquals(200, http.post("/plugins/retry", """{"installationId":"$id"}""").status)
        val dto = http.get("/plugins").json.jsonArray.single().obj()
        assertEquals("failed", dto.str("state"))
        assertTrue(dto.str("lastError").contains("boom"))
        runtime.onPrepare = {}
        assertEquals("running", http.post("/plugins/retry", """{"installationId":"$id"}""").json.obj().str("state"))
        assertEquals(200, http.post("/plugins/uninstall", """{"installationId":"$id"}""").status)
        assertTrue(http.get("/plugins").json.jsonArray.isEmpty())
        assertEquals(404, http.post("/plugins/uninstall", """{"installationId":"$id"}""").status)
    }

    @Test fun `catalog projection and consent route for community repositories`() = RouteHarness().use { http ->
        val community = SignedCatalogFixture("https://routes-community.invalid/repo.json")
        val body = community.listFor(mapOf("Ext" to bytes))
        runBlocking { RepositoryService.sync(community.url, community.fetcher("""{"pluginLists":["list.json"]}""", body)) }
        val entry = http.get("/repos/plugins?repoUrl=${community.url}").json.jsonArray.single().obj()
        assertEquals("community", entry.str("tier"))
        assertEquals("true", entry.str("requiresConsent"))
        val blocked = http.post("/plugins/install", """{"repoUrl":"${community.url}","internalName":"Ext"}""")
        assertEquals(403, blocked.status)
        assertEquals("consent_required", blocked.json.obj().str("code"))
        val consent = http.post("/repos/consent", """{"repoUrl":"${community.url}","allow":true}""")
        assertEquals("true", consent.json.obj().str("consented"))
        assertEquals("false", http.get("/repos/plugins?repoUrl=${community.url}").json.jsonArray.single().obj().str("requiresConsent"))
    }

    @Test fun `update and settings routes honor policy`() = RouteHarness().use { http ->
        http.post("/plugins/install", """{"repoUrl":"${repo.url}","internalName":"Ext"}""")
        val settings = http.post("/extensions/settings", """{"autoUpdate":true}""")
        assertEquals("true", settings.json.obj().str("autoUpdate"))
        DaemonRuntime.resetForTest(LaunchOptions(ExtensionPolicy(autoUpdate = false, managed = true)))
        val managed = http.post("/extensions/settings", """{"autoUpdate":true}""")
        assertEquals(403, managed.status)
        assertEquals("policy_denied", managed.json.obj().str("code"))
        assertEquals("true", http.get("/extensions/settings").json.obj().str("autoUpdateManaged"))
        assertEquals("[]", http.post("/plugins/updateAll", "{}").json.jsonArray.toString())
    }

    @Test fun `health reports background restore and safe mode`() = RouteHarness().use { http ->
        val health = http.get("/health", auth = false).json.obj()
        assertEquals(com.lagradost.macos.models.HealthDto.IPC_VERSION.toString(), health.str("ipcVersion"))
        assertTrue(health.containsKey("extensions"))
        assertEquals("false", health.str("safeMode"))
    }

    @Test fun `provider configuration keeps credentials out of state`() = RouteHarness().use { http ->
        val api = object : com.lagradost.cloudstream3.MainAPI() { override var name = "Configurable"; override var mainUrl = "https://a.invalid" }
        api.sourcePlugin = id
        com.lagradost.cloudstream3.APIHolder.allProviders.add(api)
        try {
            val response = http.post("/plugins/config", """{"providerId":"$id:Configurable","url":"https://b.invalid","credentials":"s3cret"}""")
            assertEquals(200, response.status, response.body)
            assertEquals("https://b.invalid", api.mainUrl)
            assertEquals("s3cret", api.storedCredentials)
            assertEquals("https://b.invalid", DaemonState.overrideFor("$id:Configurable")?.url)
            assertFalse(DaemonState.stateFile.readText().contains("s3cret"))
            val invalid = http.post("/plugins/config", """{"providerId":"$id:Configurable","url":"file:///etc/passwd"}""")
            assertEquals(400, invalid.status)
            assertEquals("invalid_request", invalid.json.obj().str("code"))
        } finally { com.lagradost.cloudstream3.APIHolder.allProviders.remove(api) }
    }

    @Test fun `credentials for an extension that isn't loaded wait until it is`() = RouteHarness().use { http ->
        http.post("/plugins/install", """{"repoUrl":"${repo.url}","internalName":"Ext"}""")
        assertEquals(200, http.post("/plugins/setEnabled", """{"installationId":"$id","enabled":false}""").status)
        val response = http.post("/plugins/config", """{"providerId":"$id:FakeProvider","credentials":"s3cret"}""")
        assertEquals(200, response.status, response.body)
        assertEquals("true", response.json.obj().str("pending"))
        assertEquals("$id:FakeProvider", response.json.obj().str("providerId"))
        assertEquals("s3cret", ProviderOverrides.workerConfig(id).getValue("FakeProvider").credentials)
    }

    @Test fun `provider settings distinguish unchanged set clear and reset`() = RouteHarness().use { http ->
        val api = object : com.lagradost.cloudstream3.MainAPI() { override var name = "Configurable"; override var mainUrl = "https://a.invalid" }
        api.sourcePlugin = id
        com.lagradost.cloudstream3.APIHolder.allProviders.add(api)
        val provider = "$id:Configurable"
        fun config(fields: String) = http.post("/plugins/config", """{"providerId":"$provider"$fields}""")
        try {
            assertEquals(200, config(""","url":"https://b.invalid","credentials":"s3cret"""").status)
            // Unchanged: null fields keep both the address and the live secret.
            val unchanged = config("").json.obj()
            assertEquals("true", unchanged.str("applied"))
            assertEquals("s3cret", api.storedCredentials)
            assertEquals("https://b.invalid", api.mainUrl)

            // An explicit clear removes the live secret; it never falls back to the old one.
            val cleared = config(""","clearCredentials":true""").json.obj()
            assertEquals("true", cleared.str("applied"))
            assertNull(api.storedCredentials)
            assertEquals("https://b.invalid", DaemonState.overrideFor(provider)?.url, "the address is unchanged")
            assertFalse(DaemonState.overrideFor(provider)!!.hasCredentials)

            // Current clients send an empty value; it is the same clear.
            config(""","credentials":"again"""")
            assertEquals("again", api.storedCredentials)
            config(""","credentials":""""")
            assertNull(api.storedCredentials)

            // An empty address is a clear, not a validation error; the default returns at reload.
            val urlCleared = config(""","url":""""")
            assertEquals(200, urlCleared.status, urlCleared.body)
            assertEquals("false", urlCleared.json.obj().str("applied"))
            assertEquals("true", urlCleared.json.obj().str("pending"))
            assertNull(DaemonState.overrideFor(provider))

            config(""","url":"https://c.invalid","credentials":"third"""")
            val reset = config(""","reset":true""").json.obj()
            assertEquals("true", reset.str("pending"))
            assertNull(api.storedCredentials, "reset revokes the live secret at once")
            assertNull(DaemonState.overrideFor(provider))
            assertEquals(400, config(""","url":"file:///etc/passwd"""").status)
        } finally { com.lagradost.cloudstream3.APIHolder.allProviders.remove(api) }
    }

    /** The engine's repository client, answered from [bodies]; every other address is offline. */
    private fun answering(bodies: Map<String, String>) = OkHttpClient.Builder().addInterceptor { chain ->
        val body = bodies[chain.request().url.toString()] ?: throw java.io.IOException("offline")
        Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(200).message("OK").body(body.toResponseBody()).build()
    }.build()

    @Test fun `syncing a page of repositories reports the ones that could not be loaded`() {
        val page = "https://aggregate.invalid/list.html"
        val works = "https://works.invalid/repo.json"
        val broken = "https://broken.invalid/repo.json"
        val field = NetworkSetup::class.java.getDeclaredField("repositorySnapshot").apply { isAccessible = true }
        val previous = field.get(NetworkSetup)
        field.set(NetworkSetup, answering(mapOf(
            page to """<html><body><a href="$works">A</a><a href="$broken">B</a></body></html>""",
            works to """{"name":"child","manifestVersion":1,"pluginLists":["list.json"]}""",
            "https://works.invalid/list.json" to
                """[{"name":"E","internalName":"E","url":"E.cs3","status":1,"version":1,"fileHash":"${"a".repeat(64)}"}]""")))
        try {
            RouteHarness().use { http ->
                val response = http.post("/repos/sync", """{"repoUrl":"$page"}""")
                assertEquals(200, response.status, response.body)
                val skipped = response.json.obj().getValue("skippedRepositories").jsonArray.single().obj()
                assertEquals(broken, skipped.str("url"))
                assertTrue(skipped.str("reason").isNotBlank())
                assertEquals(page, response.json.obj().str("url"))
            }
        } finally { field.set(NetworkSetup, previous) }
    }

    @Test fun `details accepts a result address as long as a JSON document`() = RouteHarness().use { http ->
        val address = java.net.URLEncoder.encode("""{"id":1,"links":"${"a".repeat(10_000)}"}""", Charsets.UTF_8)
        val response = http.get("/details?plugin=missing&url=$address")
        assertEquals(422, response.status, response.body)
        assertEquals("provider unavailable", response.json.obj().str("error"))
    }

    @Test fun `a homepage whose provider can't be used says why`() = RouteHarness().use { http ->
        for (path in listOf("/home?plugin=gone", "/home/stream?plugin=gone")) {
            val response = http.get(path)
            assertEquals(422, response.status, path)
            assertTrue(response.json.obj().str("detail").isNotBlank(), path)
        }
    }

    @Test fun `a home page that fails in the extension's worker answers why`() = RouteHarness().use { http ->
        val record = DaemonState.InstalledExtension(id, repo.url, "Ext", "a".repeat(64), "generation", "b".repeat(64), 1,
            RepositoryService.SitePlugin(name = "Ext"))
        val handle = WorkerHandle(record, java.io.File(CloudDirs.home, "unused.cs3"), WorkerLauncher(sandboxed = false), false)
        handle.retire()
        val api = RemoteProvider(handle, ProviderDescriptor("Replaced", "https://a.invalid", hasMainPage = true))
        com.lagradost.cloudstream3.APIHolder.allProviders.add(api)
        try {
            val response = http.get("/home?plugin=$id:Replaced&page=2")
            assertEquals(502, response.status, response.body)
            val failure = response.json.obj().getValue("failure").obj()
            assertEquals("provider_failure", failure.str("code"))
            assertEquals("home", failure.str("stage"))
            assertEquals(failure.str("publicMessage"), response.json.obj().str("error"))

            val first = http.get("/home?plugin=$id:Replaced&page=0")
            assertEquals(502, first.status, "page 0 counts as the first")
        } finally {
            com.lagradost.cloudstream3.APIHolder.allProviders.remove(api)
        }
    }

    @Test fun `a worker clears its live credential instead of keeping the previous one`() {
        val api = object : com.lagradost.cloudstream3.MainAPI() { override var name = "Live"; override var mainUrl = "https://a.invalid" }
        val worker = com.lagradost.macos.worker.WorkerMain
        worker.configure(api, com.lagradost.macos.worker.ProviderConfig("https://b.invalid", "s3cret"))
        worker.configure(api, com.lagradost.macos.worker.ProviderConfig(null, null))
        assertEquals("s3cret", api.storedCredentials, "null means unchanged")
        worker.configure(api, com.lagradost.macos.worker.ProviderConfig("https://b.invalid", null), clearCredentials = true)
        assertNull(api.storedCredentials)
        assertEquals("https://b.invalid", api.mainUrl)
    }
}
