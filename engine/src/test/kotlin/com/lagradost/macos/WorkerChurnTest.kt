package com.lagradost.macos

import com.lagradost.macos.worker.*
import kotlinx.coroutines.*
import java.io.File
import java.nio.file.Files
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.*

/**
 * What an extension that is still needed costs in restarts, with the limits of
 * an 8 GB Mac: scripted searches over as many extensions as fit and over more,
 * and searches replaced while typing. The workers are child processes that
 * take a moment to load and to answer.
 */
class WorkerChurnTest {
    private lateinit var root: File
    private lateinit var script: File
    private val owned = mutableListOf<WorkerHandle>()

    @BeforeTest fun before() {
        WorkerPool.resetForTest()
        ExtensionTestSupport.resetHome()
        ExtensionTestSupport.allowUnsandboxedWorkers()
        ProviderExecutor.invalidateCaches()
        root = Files.createTempDirectory("worker-churn-").toFile()
        script = File(root, "worker.py").apply { writeText(PYTHON_WORKER) }
        val (running, overflow) = WorkerPool.limitsFor(8L * 1024 * 1024 * 1024)
        WorkerPool.maxRunning = running
        WorkerPool.overflow = overflow
        WorkerPool.burst = WorkerPool.burstFor(running)
    }

    @AfterTest fun after() {
        owned.forEach { it.retire() }
        WorkerPool.resetForTest()
        root.deleteRecursively()
        ExtensionTestSupport.resetHome()
    }

    private fun home(index: Int) = File(root, "home-$index").apply { mkdirs() }
    private fun starts(count: Int) = (1..count).map { File(home(it), "starts").takeIf(File::isFile)?.readLines()?.size ?: 0 }

    private fun providers(count: Int, loadMs: Int = 150, answerMs: Int = 60): List<RemoteProvider> = (1..count).map { index ->
        val record = DaemonState.InstalledExtension(index.toString().padStart(64, '0'), "https://fixture.invalid/repo",
            "fixture-$index", "a".repeat(64), "generation-$index", "b".repeat(64), 1, RepositoryService.SitePlugin(name = "fixture-$index"))
        // Extensions differ in how long they take, or every order would be the same.
        val command = listOf("/usr/bin/python3", script.path, home(index).path, "${loadMs + index * 10}", "${answerMs + index * 15}")
        val handle = WorkerHandle(record, script, WorkerLauncher(sandboxed = false), false, homePreparation = { home(index) },
            workerCommand = { _, _ -> command }).also { owned += it }
        RemoteProvider(handle, ProviderDescriptor("Fixture $index", "https://example.com"))
    }

    private class Peak(val job: Job, private val seen: AtomicInteger) { val value: Int get() = seen.get() }
    private fun CoroutineScope.watchReserved(): Peak {
        val seen = AtomicInteger()
        return Peak(launch(Dispatchers.Default) { while (isActive) { seen.accumulateAndGet(WorkerPool.reservedCount(), ::maxOf); delay(2) } }, seen)
    }

    /** Searches [rounds] times, one after the other, and returns the most workers seen at once. */
    private suspend fun CoroutineScope.search(asked: List<RemoteProvider>, rounds: Int): Int {
        val peak = watchReserved()
        for (round in 1..rounds) {
            val failures = java.util.concurrent.CopyOnWriteArrayList<String>()
            ProviderExecutor.searchAll("query $round", asked) { result -> result.failure?.let { failures += "${result.provider}: ${it.code}" } }
            assertEquals(emptyList(), failures.toList(), "every extension answers round $round")
        }
        peak.job.cancelAndJoin()
        return peak.value
    }

    @Test fun `extensions that fit start once for all the searches`() = runBlocking<Unit> {
        val peak = search(providers(6), rounds = 3)
        assertEquals(List(6) { 1 }, starts(6), "none is stopped while the next search is about to ask it")
        assertTrue(peak <= 6, "never more than 4 plus 2, was $peak")
    }

    @Test fun `with more extensions than fit only the ones without a place start again`() = runBlocking<Unit> {
        val peak = search(providers(8), rounds = 3)
        // Eight at first; then in each search the two that had no place. 22 before.
        assertTrue(starts(8).sum() <= 12, "started ${starts(8)}")
        assertTrue(peak <= 6, "never more than 4 plus 2, was $peak")
    }

    @Test fun `searches replaced while typing start each extension once and the last one is answered`() = runBlocking<Unit> {
        val asked = providers(6, loadMs = 300)
        repeat(4) { typed ->
            val replaced = launch(Dispatchers.Default) { ProviderExecutor.searchAll("typed $typed", asked) }
            delay(120)
            replaced.cancelAndJoin()
        }
        assertTrue(search(asked, rounds = 1) <= 6)
        assertEquals(List(6) { 1 }, starts(6))
        assertTrue(asked.none { it.handle.expectsCall }, "a replaced search expects nothing any more")
    }

    @Test fun `a start nobody waits for any more stops no other extension`() = runBlocking<Unit> {
        WorkerPool.maxRunning = 1
        WorkerPool.overflow = 0
        val (first, second) = providers(2, answerMs = 600)
        first.handle.ensure()
        val busy = async { first.remoteSearch("query", 10_000) }
        until { first.handle.activeCalls > 0 }
        val left = launch { second.handle.ensure() }
        val alsoLeft = launch { second.handle.ensure() }
        delay(100)
        left.cancelAndJoin()
        alsoLeft.cancelAndJoin()
        busy.await()
        delay(700) // past the pool's own re-check
        assertTrue(first.handle.running, "still running, though it is idle and another start had been waiting")
        assertEquals(listOf(1, 0), starts(2))
        withTimeout(10_000) { second.handle.ensure() }
        assertEquals(listOf(1, 1), starts(2), "the next caller starts it as usual")
    }

    @Test fun `a start goes on while one of its callers still waits`() = runBlocking<Unit> {
        WorkerPool.maxRunning = 1
        WorkerPool.overflow = 0
        val (first, second) = providers(2, answerMs = 400)
        first.handle.ensure()
        val busy = async { first.remoteSearch("query", 10_000) }
        until { first.handle.activeCalls > 0 }
        val left = launch { second.handle.ensure() }
        val stays = async { second.handle.ensure() }
        delay(100)
        left.cancelAndJoin()
        busy.await()
        assertTrue(withTimeout(10_000) { stays.await() }.alive)
    }

    @Test fun `an extension with a queued call is left running for a while, but not when a nested call needs the place`() = runBlocking<Unit> {
        WorkerPool.maxRunning = 1
        WorkerPool.overflow = 0
        val (queued, other, nested) = providers(3)
        queued.handle.ensure()
        val expected = queued.handle.expectCall()
        val waiting = async { other.handle.ensure() }
        delay(500)
        assertTrue(queued.handle.running, "its call comes first")
        withTimeout(10_000) { waiting.await() }
        assertFalse(queued.handle.running, "the start does not wait for good")
        expected.close()
        expected.close()
        assertFalse(queued.handle.expectsCall, "closed once, however often")

        val alsoExpected = other.handle.expectCall()
        val begun = System.nanoTime()
        nested.handle.ensure(waitForCapacity = false)
        assertTrue((System.nanoTime() - begun) / 1_000_000 < 1_500, "a nested call is not refused while an idle worker could go")
        alsoExpected.close()
    }

    @Test fun `the extension whose title is open is stopped after the ones only searched`() = runBlocking<Unit> {
        WorkerPool.maxRunning = 2
        WorkerPool.burst = 0
        val (title, searched, third) = providers(3)
        title.handle.ensure()
        runCatching { title.remoteDetails("https://example.com/title", 10_000) }
        searched.remoteSearch("query", 10_000)
        third.handle.ensure()
        assertTrue(title.handle.running, "used longest ago, but its links are likely asked for next")
        assertFalse(searched.handle.running)
    }

    @Test fun `what a burst left running stops once unused, down to the usual number`() = runBlocking<Unit> {
        val asked = providers(6)
        search(asked, rounds = 1)
        assertEquals(6, WorkerPool.reservedCount())
        assertEquals(emptyList(), WorkerPool.trimSurplus(), "just used")
        val later = System.currentTimeMillis() + WorkerPool.RECENT_USE_MS + 1_000
        assertEquals(2, WorkerPool.trimSurplus(later).size)
        until { WorkerPool.reservedCount() == 4 }
        assertEquals(emptyList(), WorkerPool.trimSurplus(later), "the other four stay as before")
    }

    @Test fun `only smaller Macs keep more than their usual number for a moment`() {
        val gib = 1024L * 1024 * 1024
        for ((memory, most) in listOf(8 * gib to 6, 16 * gib to 8, 24 * gib to 8)) {
            val (running, overflow) = WorkerPool.limitsFor(memory)
            val burst = WorkerPool.burstFor(running)
            assertEquals(most, running + burst)
            assertTrue(burst <= overflow, "within what the Mac already allowed")
        }
    }

    private suspend fun until(predicate: () -> Boolean) = withTimeout(5_000) { while (!predicate()) delay(10) }

    companion object {
        private val PYTHON_WORKER = """
            import json, os, struct, sys, time
            home, load, answer = sys.argv[1:4]
            with open(os.path.join(home, 'starts'), 'a') as file: file.write(str(os.getpid()) + '\n')
            while True:
                magic = sys.stdin.buffer.read(4)
                prefix = sys.stdin.buffer.read(4)
                if len(magic) != 4 or len(prefix) != 4: break
                frame = json.loads(sys.stdin.buffer.read(struct.unpack('>I', prefix)[0]))
                op = frame['type']
                if op == 'shutdown': break
                if op == 'init':
                    time.sleep(int(load) / 1000)
                    payload = {'providers': [], 'extractorCount': 0, 'jarHashes': []}
                else:
                    time.sleep(int(answer) / 1000)
                    payload = {'results': []}
                data = json.dumps({'id': frame['id'], 'type': 'result', 'payload': payload, 'protocolVersion': 2}).encode()
                sys.stdout.buffer.write(b'\xfe\xc53F' + struct.pack('>I', len(data)) + data)
                sys.stdout.buffer.flush()
        """.trimIndent()
    }
}
