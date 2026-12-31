package com.lagradost.macos

import com.lagradost.macos.worker.Op
import com.lagradost.macos.worker.ProviderDescriptor
import com.lagradost.macos.worker.RemoteProvider
import com.lagradost.macos.worker.StaleTranslations
import com.lagradost.macos.worker.WorkerHandle
import com.lagradost.macos.worker.WorkerLauncher
import com.lagradost.macos.worker.WorkerPool
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.JsonNull
import java.io.File
import java.nio.file.Files
import kotlin.test.*

/** After an app update: which extensions are started to translate them, when, and one at a time. */
class StaleTranslationsTest {
    private lateinit var root: File
    private lateinit var script: File
    private val log get() = File(root, "log")

    @BeforeTest fun before() {
        WorkerPool.resetForTest()
        ExtensionTestSupport.resetHome()
        ExtensionTestSupport.allowUnsandboxedWorkers()
        OperationHealth.clearForTest()
        root = Files.createTempDirectory("stale-translations-").toFile()
        script = File(root, "worker.py").apply { writeText(WORKER) }
    }

    @AfterTest fun after() {
        WorkerPool.resetForTest()
        OperationHealth.clearForTest()
        root.deleteRecursively()
        ExtensionTestSupport.resetHome()
    }

    private fun handle(index: Int): WorkerHandle {
        val id = index.toString().padStart(64, '0')
        val record = DaemonState.InstalledExtension(id, "https://fixture.invalid/repo", "fixture-$index", id, "generation-$index",
            "b".repeat(64), 1, RepositoryService.SitePlugin(name = "fixture-$index"), jarHashes = listOf("c".repeat(64)))
        return WorkerHandle(record, script, WorkerLauncher(sandboxed = false), false, homePreparation = { root },
            workerCommand = { _, _ -> listOf("/usr/bin/python3", script.path, root.path, "$index") })
    }

    private fun translated(handle: WorkerHandle) =
        File(CloudDirs.home, "workers/${handle.installationId}/cache/plugins/${ArtifactStore.translationKey(handle.record.artifactHash)}.jar")
            .apply { parentFile.mkdirs(); writeText("jar") }

    private fun worked(handle: WorkerHandle) =
        OperationHealth.success(RemoteProvider(handle, ProviderDescriptor("Site", "https://site.example")), OperationHealth.Stage.SEARCH)

    private fun lines() = if (log.isFile) log.readLines() else emptyList()
    private suspend fun until(predicate: () -> Boolean) = withTimeout(10_000) { while (!predicate()) delay(10) }

    @Test fun `those without a current translation are started one after the other, the last used first`() = runBlocking<Unit> {
        val (older, current, newer) = listOf(handle(1), handle(2), handle(3))
        translated(current)
        listOf(older, current, newer).forEach(::worked)
        withTimeout(20_000) { StaleTranslations.renew(listOf(older, current, newer), recheckMs = 10) }
        assertEquals(listOf("start 3", "stop 3", "start 1", "stop 1"), lines())
        assertEquals(0, WorkerPool.reservedCount())
    }

    @Test fun `it waits while something plays or an extension works`() = runBlocking<Unit> {
        val playing = handle(4)
        val pin = assertNotNull(WorkerPool.pin(playing))
        val stale = handle(1)
        val renewing = launch { StaleTranslations.renew(listOf(stale), recheckMs = 10) }
        delay(300)
        assertEquals(emptyList(), lines(), "held for the player")
        val call = async { playing.call(Op.SEARCH, JsonNull, Boolean.serializer(), 20_000) }
        until { "start 4" in lines() }
        WorkerPool.unpin(pin)
        delay(300)
        assertEquals(listOf("start 4"), lines(), "held for the running call")
        File(root, "answer").writeText("ready")
        assertTrue(call.await())
        renewing.join()
        assertEquals(listOf("start 4", "start 1", "stop 1"), lines())
    }

    private companion object {
        val WORKER = """
            import json, os, struct, sys, time
            root, index = sys.argv[1], sys.argv[2]
            def note(text):
                with open(os.path.join(root, 'log'), 'a') as file: file.write(text + ' ' + index + '\n')
            def answer(frame, payload):
                data = json.dumps({'id': frame['id'], 'type': 'result', 'payload': payload, 'protocolVersion': 2}).encode()
                sys.stdout.buffer.write(b'\xfe\xc53F' + struct.pack('>I', len(data)) + data)
                sys.stdout.buffer.flush()
            while True:
                magic = sys.stdin.buffer.read(4)
                prefix = sys.stdin.buffer.read(4)
                if len(magic) != 4 or len(prefix) != 4: break
                frame = json.loads(sys.stdin.buffer.read(struct.unpack('>I', prefix)[0]))
                if frame['type'] == 'shutdown':
                    note('stop')
                    break
                if frame['type'] == 'init':
                    note('start')
                    answer(frame, {'providers': [], 'extractorCount': 0, 'jarHashes': ['c' * 64]})
                elif frame['type'] == 'search':
                    while not os.path.exists(os.path.join(root, 'answer')): time.sleep(0.01)
                    answer(frame, True)
        """.trimIndent()
    }
}
