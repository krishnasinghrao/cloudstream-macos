package com.lagradost.macos

import com.lagradost.macos.worker.FrameCodec
import com.lagradost.macos.worker.RemoteProvider
import com.lagradost.macos.worker.WorkerExtensionRuntime
import com.lagradost.macos.worker.WorkerHandle
import com.lagradost.macos.worker.WorkerLauncher
import com.lagradost.macos.worker.WorkerPool
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.nio.file.Files
import kotlin.test.*

/**
 * In a real isolated worker process: the compiled fixture provider
 * reports the address and credential its live instance holds, so each
 * assertion is about what the running extension was actually left with.
 */
class WorkerCredentialTest {
    private val repo = SignedCatalogFixture("https://credentials.invalid/repo.json")

    @BeforeTest fun before() { ExtensionTestSupport.resetHome(); WorkerPool.resetForTest(); OperationHealth.clearForTest(); ExtensionTestSupport.allowUnsandboxedWorkers() }
    @AfterTest fun after() { WorkerPool.resetForTest(); ExtensionTestSupport.resetHome() }

    private suspend fun install(): RemoteProvider {
        val fetcher = repo.publish(mapOf("Credential" to ExtensionTestSupport.extension("credential")), revision = 1)
        val record = ExtensionTestSupport.use(InstallationManager(WorkerExtensionRuntime(WorkerLauncher(sandboxed = false)), fetcher))
            .install(repo.url, "Credential")
        return assertIs<RemoteProvider>(PluginBridge.loadedInstallation(record.id)!!.providers.single())
    }

    /** "<address>|<credential or none>" as the worker's provider reports it now. */
    private suspend fun live(provider: RemoteProvider): String {
        val home = ProviderExecutor.loadHome(provider, 1)
        assertEquals("success", home.outcome, home.failures.toString())
        // One shelf per declared homepage request; each names the same live state.
        return home.lists.map { it.name }.toSet().single()
    }

    @Test fun `set, replace and clear reach the running worker and a clear never falls back`() = runBlocking<Unit> {
        val provider = install()
        assertEquals("https://account.invalid|none", live(provider))
        val pid = assertNotNull(provider.handle.pid)

        val set = ProviderOverrides.configure(provider, url = null, credential = "first-secret", reset = false)
        assertTrue(set.applied)
        assertEquals("https://account.invalid|first-secret", live(provider))
        ProviderOverrides.configure(provider, url = "https://mirror.invalid", credential = null, reset = false)
        assertEquals("https://mirror.invalid|first-secret", live(provider), "an unchanged credential stays")
        ProviderOverrides.configure(provider, url = null, credential = "second-secret", reset = false)
        assertEquals("https://mirror.invalid|second-secret", live(provider))

        val cleared = ProviderOverrides.configure(provider, url = null, credential = null, reset = false, clearCredentials = true)
        assertTrue(cleared.applied)
        assertEquals("https://mirror.invalid|none", live(provider), "the live provider dropped the secret; no earlier one returned")
        assertEquals(pid, provider.handle.pid, "all of this happened in the same running worker")
        assertFalse(DaemonState.overrideFor(PluginBridge.providerId(provider))!!.hasCredentials)

        // A restart applies the committed settings only: still no credential.
        provider.handle.stop()
        assertEquals("https://mirror.invalid|none", live(provider))
        assertNotEquals(pid, provider.handle.pid)
        val audit = AuditLog.recent().joinToString("\n")
        assertFalse("first-secret" in audit || "second-secret" in audit)
    }

    @Test fun `a credential set while the worker is stopped is applied at its next start`() = runBlocking<Unit> {
        val provider = install()
        live(provider)
        provider.handle.stop()
        assertFalse(provider.handle.running)
        ProviderOverrides.configure(provider, url = null, credential = "later-secret", reset = false)
        assertEquals("https://account.invalid|later-secret", live(provider))
        provider.handle.stop()
        ProviderOverrides.configure(provider, url = null, credential = "", reset = false)
        assertEquals("https://account.invalid|none", live(provider), "an empty value from an older caller is a clear")
    }

    @Test fun `a credential sent while the extension is off is there once it is switched on`() = runBlocking<Unit> {
        val provider = install()
        val id = PluginBridge.providerId(provider)
        val installation = provider.handle.installationId
        RepositoryService.installations.setEnabled(installation, false)
        assertNull(PluginBridge.findProvider(id))
        assertNotNull(ProviderOverrides.configurePending(id, "waiting-secret", reset = false))
        assertTrue(RepositoryService.installations.setEnabled(installation, true))
        assertEquals("https://account.invalid|waiting-secret", live(assertIs<RemoteProvider>(PluginBridge.findProvider(id))))
    }

    @Test fun `a worker that does not accept a clear is stopped and restarts without the secret`() = runBlocking<Unit> {
        val provider = install()
        ProviderOverrides.configure(provider, url = null, credential = "held-secret", reset = false)
        assertEquals("https://account.invalid|held-secret", live(provider))
        val pid = assertNotNull(provider.handle.pid)
        // The worker stops answering: it still holds the secret in memory.
        assertEquals(0, ProcessBuilder("kill", "-STOP", pid.toString()).start().waitFor())
        try {
            val response = ProviderOverrides.configure(provider, url = null, credential = null, reset = false, clearCredentials = true)
            assertFalse(response.applied, "the change was not acknowledged, so it is not reported as applied")
            assertTrue(response.pending)
            assertFalse(provider.handle.running, "the process that may still hold the secret is gone")
            // A frozen process cannot shut down by itself; it is killed after the stop grace period.
            val deadline = System.currentTimeMillis() + 10_000
            while (ProcessHandle.of(pid).map { it.isAlive }.orElse(false) && System.currentTimeMillis() < deadline) Thread.sleep(50)
            assertFalse(ProcessHandle.of(pid).map { it.isAlive }.orElse(false))
        } finally {
            ProcessBuilder("kill", "-CONT", pid.toString()).start().waitFor()
        }
        assertEquals("https://account.invalid|none", live(provider))
    }
    /** The worker is a real child process that holds INIT back and writes down every setting it is sent. */
    @Test fun `settings changed while a worker starts reach it before it serves`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-settings-").toFile()
        val script = File(home, "worker.py").apply { writeText(RECORDING_WORKER) }
        val id = "f".repeat(64)
        val record = DaemonState.InstalledExtension(id, "https://fixture.invalid/repo", "settings-fixture",
            "a".repeat(64), "generation-f", "b".repeat(64), 1, RepositoryService.SitePlugin(name = "settings-fixture"))
        DaemonState.update { it.copy(installations = it.installations + (id to record)) }
        val handle = WorkerHandle(record, script, WorkerLauncher(sandboxed = false), false, homePreparation = { home },
            workerCommand = { _, _ -> listOf("/usr/bin/python3", script.path, home.path) })
        val network = NetworkSetup.current
        val changed = network.copy(githubMirror = !network.githubMirror)
        try {
            val start = async { handle.ensure() }
            withTimeout(10_000) { while (!File(home, "init-seen").exists()) delay(10) }
            assertNotNull(ProviderOverrides.configurePending("$id:Fixture", "secret", reset = false))
            assertNotNull(ProviderOverrides.configurePending("$id:Gone", "unused", reset = false))
            NetworkSetup.apply(changed)
            assertFalse(File(home, "settings").exists(), "it takes no settings while it starts")
            File(home, "allow-init").writeText("ready")
            withTimeout(10_000) { start.await() }

            val sent = File(home, "settings").readLines().map { FrameCodec.json.parseToJsonElement(it).jsonObject }
            fun payloads(type: String): List<JsonObject> =
                sent.filter { it.getValue("type").jsonPrimitive.content == type }.map { it.getValue("payload").jsonObject }
            val configured = payloads("configure").single()
            assertEquals("Fixture", configured.getValue("provider").jsonPrimitive.content, "none for a provider it did not register")
            assertEquals("secret", configured.getValue("credentials").jsonPrimitive.content)
            assertEquals(changed.githubMirror.toString(), payloads("network").single().getValue("githubMirror").jsonPrimitive.content)
        } finally {
            handle.retire()
            WorkerPool.resetForTest() // Waits for its exit before its home goes.
            NetworkSetup.apply(network)
            home.deleteRecursively()
        }
    }

    @Test fun `a request that joins a start late still waits for the settings changed since`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-settings-").toFile()
        val script = File(home, "worker.py").apply { writeText(RECORDING_WORKER) }
        val record = DaemonState.InstalledExtension("f".repeat(64), "https://fixture.invalid/repo", "settings-fixture",
            "a".repeat(64), "generation-f", "b".repeat(64), 1, RepositoryService.SitePlugin(name = "settings-fixture"))
        val handle = WorkerHandle(record, script, WorkerLauncher(sandboxed = false), false, homePreparation = { home },
            workerCommand = { _, _ -> listOf("/usr/bin/python3", script.path, home.path) })
        val network = NetworkSetup.current
        val hold = File(home, "hold-settings").apply { writeText("held") }
        try {
            val start = async { handle.ensure() }
            withTimeout(10_000) { while (!File(home, "init-seen").exists()) delay(10) }
            NetworkSetup.apply(network.copy(githubMirror = !network.githubMirror))
            File(home, "allow-init").writeText("ready")
            withTimeout(10_000) { while (!File(home, "settings").exists()) delay(10) }
            assertTrue(handle.running, "it is published, and has not taken the change yet")
            assertNull(withTimeoutOrNull(300) { handle.ensure() }, "a request now would run with the old settings")
            assertTrue(hold.delete())
            assertSame(withTimeout(10_000) { start.await() }, handle.ensure())
        } finally {
            handle.retire()
            WorkerPool.resetForTest() // Waits for its exit before its home goes.
            NetworkSetup.apply(network)
            home.deleteRecursively()
        }
    }

    /** Closing the open cache would break every client the extension built on it. */
    @Test fun `a running worker keeps its cache size and restarts with the new one once idle`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-settings-").toFile()
        val script = File(home, "worker.py").apply { writeText(RECORDING_WORKER) }
        val record = DaemonState.InstalledExtension("f".repeat(64), "https://fixture.invalid/repo", "settings-fixture",
            "a".repeat(64), "generation-f", "b".repeat(64), 1, RepositoryService.SitePlugin(name = "settings-fixture"))
        val handle = WorkerHandle(record, script, WorkerLauncher(sandboxed = false), false, homePreparation = { home },
            workerCommand = { _, _ -> listOf("/usr/bin/python3", script.path, home.path) })
        val network = NetworkSetup.current
        val changed = network.copy(httpCacheMb = if (network.httpCacheMb == 60) 61 else 60, githubMirror = !network.githubMirror)
        fun network(json: String) = FrameCodec.json.parseToJsonElement(json).jsonObject.getValue("network").jsonObject
        try {
            File(home, "allow-init").writeText("ready")
            handle.ensure()
            val pin = assertNotNull(WorkerPool.pin(handle))
            NetworkSetup.apply(changed)
            WorkerPool.broadcastNetwork(changed)
            withTimeout(10_000) { while (!File(home, "settings").exists() || handle.activeCalls > 0) delay(10) }
            val sent = FrameCodec.json.parseToJsonElement(File(home, "settings").readLines().single()).jsonObject.getValue("payload").jsonObject
            assertEquals(changed.githubMirror.toString(), sent.getValue("githubMirror").jsonPrimitive.content, "the rest applies at once")
            assertEquals(network.httpCacheMb.toString(), sent.getValue("httpCacheMb").jsonPrimitive.content)
            assertTrue(handle.running, "not while the player holds it")

            WorkerPool.unpin(pin)
            WorkerPool.reapIdle()
            withTimeout(10_000) { while (record.id in WorkerPool.activeInstallationIds()) delay(10) }
            handle.ensure()
            assertEquals(changed.httpCacheMb.toString(), network(File(home, "init-seen").readText()).getValue("httpCacheMb").jsonPrimitive.content)
        } finally {
            handle.retire()
            WorkerPool.resetForTest() // Waits for its exit before its home goes.
            NetworkSetup.apply(network)
            home.deleteRecursively()
        }
    }

    private companion object {
        val RECORDING_WORKER = """
            import json, os, struct, sys, time
            home = sys.argv[1]
            while True:
                magic = sys.stdin.buffer.read(4)
                prefix = sys.stdin.buffer.read(4)
                if len(magic) != 4 or len(prefix) != 4: break
                frame = json.loads(sys.stdin.buffer.read(struct.unpack('>I', prefix)[0]))
                if frame['type'] == 'shutdown': break
                payload = True
                if frame['type'] == 'init':
                    with open(os.path.join(home, 'init-seen'), 'w') as file: file.write(json.dumps(frame['payload']))
                    while not os.path.exists(os.path.join(home, 'allow-init')): time.sleep(0.01)
                    payload = {'providers': [{'name': 'Fixture', 'mainUrl': 'https://example.com'}], 'extractorCount': 0, 'jarHashes': []}
                else:
                    with open(os.path.join(home, 'settings'), 'a') as file: file.write(json.dumps(frame) + chr(10))
                    while os.path.exists(os.path.join(home, 'hold-settings')): time.sleep(0.01)
                data = json.dumps({'id': frame['id'], 'type': 'result', 'payload': payload, 'protocolVersion': 2}).encode()
                sys.stdout.buffer.write(b'\xfe\xc53F' + struct.pack('>I', len(data)) + data)
                sys.stdout.buffer.flush()
        """.trimIndent()
    }
}
