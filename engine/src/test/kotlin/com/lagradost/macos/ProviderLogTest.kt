package com.lagradost.macos

import com.lagradost.cloudstream3.LoadResponse
import com.lagradost.cloudstream3.MainAPI
import com.lagradost.cloudstream3.SubtitleFile
import com.lagradost.cloudstream3.plugins.BasePlugin
import com.lagradost.cloudstream3.utils.ExtractorLink
import com.lagradost.macos.worker.WorkerEgressProxy
import com.lagradost.macos.worker.WorkerFailure
import com.lagradost.macos.worker.WorkerPool
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.*
import java.io.File
import java.net.InetAddress
import java.nio.file.Files
import kotlin.test.*

/**
 * An exported log must tell which extension failed and why, without the title,
 * its data or a site: the log of 25 Dec 2026 couldn't.
 */
class ProviderLogTest {
    private val id = "e".repeat(64)
    private lateinit var logs: File

    @BeforeTest fun before() {
        ExtensionTestSupport.resetHome()
        WorkerPool.resetForTest()
        logs = Files.createTempDirectory("provider-log-").toFile()
        DaemonLog.init(logs)
    }

    @AfterTest fun after() {
        PluginBridge.detach(id)
        ProviderExecutor.invalidateCaches()
        WorkerPool.resetForTest()
        SolveBridge.clearCachedCookies()
        DaemonLog.init()
        logs.deleteRecursively()
        ExtensionTestSupport.resetHome()
    }

    private fun lines(event: String): List<Map<String, String>> = File(logs, "daemon.log").takeIf { it.isFile }?.readLines().orEmpty()
        .map { Json.parseToJsonElement(it).jsonObject }
        .filter { it.getValue("event").jsonPrimitive.content == event }
        .map { line -> line["fields"]?.jsonObject.orEmpty().mapValues { it.value.jsonPrimitive.content } }

    private fun publish(provider: MainAPI): MainAPI {
        provider.sourcePlugin = id
        PluginBridge.publish(PluginBridge.LoadedPlugin(id, "gen", "0".repeat(64), null, object : BasePlugin() {},
            listOf(provider), emptyList(), emptyList(), emptyList()))
        return provider
    }

    @Test fun `a lookup that finds nothing names the provider and the reason, never the title`() = runBlocking<Unit> {
        val provider = publish(object : MainAPI() {
            override var name = "Silent"
            override suspend fun loadLinks(data: String, isCasting: Boolean, subtitleCallback: (SubtitleFile) -> Unit,
                callback: (ExtractorLink) -> Unit) = true
        })
        assertEquals("failure", ProviderExecutor.loadLinks(provider, "https://site.invalid/private-title").outcome)
        val line = lines("provider.links_empty").single()
        assertEquals("$id:Silent", line["provider"])
        assertEquals("provider_no_data", line["codes"])
        assertEquals("0", line["links"])
        assertFalse(File(logs, "daemon.log").readText().contains("private-title"))
        assertFalse(File(logs, "daemon.log").readText().contains("site.invalid"))
    }

    @Test fun `a lookup that throws is logged once`() = runBlocking<Unit> {
        val provider = publish(object : MainAPI() {
            override var name = "Thrower"
            override suspend fun loadLinks(data: String, isCasting: Boolean, subtitleCallback: (SubtitleFile) -> Unit,
                callback: (ExtractorLink) -> Unit): Boolean = throw UnsupportedOperationException("x")
        })
        ProviderExecutor.loadLinks(provider, "data")
        assertEquals("UnsupportedOperationException", lines("provider.operation_failed").single()["cause"])
        assertEquals(emptyList(), lines("provider.links_empty"))
    }

    @Test fun `a call cut off by quitting is not the provider's failure`() = runBlocking<Unit> {
        val provider = publish(object : MainAPI() {
            override var name = "Busy"
            override suspend fun load(url: String): LoadResponse =
                throw WorkerFailure(WorkerFailure.Kind.CRASHED, "The extension process exited.")
        })
        WorkerPool.beginShutdown()
        assertFailsWith<OperationException> { ProviderExecutor.loadDetails(provider, "https://site.invalid/a") }
        assertEquals(emptyList(), lines("provider.operation_failed"))
        assertEquals("details", lines("provider.stopped_at_shutdown").single()["stage"])

        // The same exit while the engine runs is a failure, as before.
        WorkerPool.resetForTest()
        assertFailsWith<OperationException> { ProviderExecutor.loadDetails(provider, "https://site.invalid/a") }
        assertEquals("worker_terminated", lines("provider.operation_failed").single()["code"])
    }

    @Test fun `a refused provider is named with a code for the reason`() {
        RouteHarness().use { routes ->
            assertEquals(422, routes.get("/details?plugin=Gone&url=https%3A%2F%2Fsite.invalid%2Fprivate-title").status)
        }
        val line = lines("provider.unavailable").single()
        assertEquals("Gone", line["provider"])
        assertEquals("not_installed", line["reason"])
        assertFalse(File(logs, "daemon.log").readText().contains("private-title"))
    }

    @Test fun `a site check and a refused connection name the extension`() = runBlocking<Unit> {
        val answer = async { SolveBridge.solveForWorker("https://check.invalid/page", id) }
        val task = withTimeout(5_000) {
            var found: SolveBridge.PendingTask? = null
            while (found == null) { found = SolveBridge.listPending().firstOrNull { it.targetUrl == "https://check.invalid/page" }; delay(10) }
            found
        }
        assertTrue(SolveBridge.fail(task.taskId))
        assertNull(answer.await())
        assertNull(SolveBridge.solveForWorker("https://check.invalid/other", id))
        for (event in listOf("solve.parked", "solve.failed", "solve.skipped")) assertEquals(id, lines(event).single()["installation"], event)

        val proxy = WorkerEgressProxy(resolve = { listOf(InetAddress.getLoopbackAddress()) })
        try {
            val settings = proxy.issue(id)
            java.net.Socket(settings.host, settings.port).use { socket ->
                socket.soTimeout = 5_000
                val output = socket.getOutputStream()
                val host = "local.invalid"
                output.write(byteArrayOf(5, 1, 2))
                output.write(byteArrayOf(1, settings.username.length.toByte()) + settings.username.toByteArray() +
                    byteArrayOf(settings.password.length.toByte()) + settings.password.toByteArray())
                output.write(byteArrayOf(5, 1, 0, 3, host.length.toByte()) + host.toByteArray() + byteArrayOf(0, 80))
                output.flush()
                java.io.DataInputStream(socket.getInputStream()).readFully(ByteArray(6)) // greeting, sign-in, refusal
            }
        } finally { proxy.close() }
        assertEquals(id, lines("worker.egress_refused").single()["installation"])
        assertFalse(File(logs, "daemon.log").readText().contains("local.invalid"))
    }

    @Test fun `the parts left out for their size are read from what an extension reports`() {
        val method = TranslationGuard.Oversized("Lcom/fixture/FixtureProvider;", "loadLinks", "()V", 9_000, 110, 160)
        assertEquals("FixtureProvider.loadLinks", method.label)
        assertEquals(listOf(method.label),
            PluginBridge.partsTooLarge(listOf("Android settings screens", "${method.label} (too large to translate)")))
        DaemonLog.warn("extension.parts_left_out", mapOf("parts" to method.label))
        assertEquals(method.label, lines("extension.parts_left_out").single()["parts"], "a method's name is not taken for a site")
    }
}
