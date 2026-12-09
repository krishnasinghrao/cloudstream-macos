package com.lagradost.macos

import com.lagradost.macos.worker.Op
import com.lagradost.macos.worker.WorkerClient
import com.lagradost.macos.worker.WorkerFailure
import com.lagradost.macos.worker.WorkerHandle
import com.lagradost.macos.worker.WorkerLauncher
import com.lagradost.macos.worker.WorkerPool
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import java.io.File
import java.nio.file.Files
import kotlin.system.measureTimeMillis
import kotlin.test.*

/**
 * ENG-01: a call its caller cancels (the player closed, the episode changed,
 * a search was left) is asked to stop and left to finish. The worker is not
 * killed for it, its other calls carry on, and nothing counts towards
 * quarantine. A call that overruns its own deadline is still killed.
 *
 * The worker is a real child process speaking the frame protocol; like an
 * extension that never checks for cancellation, it ignores `cancel`.
 */
class WorkerCancellationTest {
    private lateinit var home: File
    private lateinit var script: File

    @BeforeTest fun before() {
        home = Files.createTempDirectory("worker-cancel-").toFile()
        script = File(home, "worker.py").apply { writeText(WORKER) }
    }

    @AfterTest fun after() {
        home.deleteRecursively()
    }

    private fun client(exit: CompletableDeferred<Pair<Boolean, String>>, recycleDue: () -> Unit = {}) =
        WorkerClient("cancel-fixture", listOf("/usr/bin/python3", script.path, home.path), home,
            solve = { null }, onExit = { _, expected, reason -> exit.complete(expected to reason) }, onRecycleDue = recycleDue)

    private fun request(sleepMs: Long, value: String) = buildJsonObject { put("sleepMs", sleepMs); put("value", value) }

    private suspend fun until(predicate: () -> Boolean) = withTimeout(10_000) { while (!predicate()) delay(10) }

    @Test fun `a call its caller cancels is left to finish while the worker's other calls carry on`() = runBlocking<Unit> {
        val exit = CompletableDeferred<Pair<Boolean, String>>()
        val worker = client(exit)
        try {
            val slow = async(Dispatchers.IO) { worker.call(Op.SEARCH, request(5_500, "slow"), 20_000) }
            until { worker.activeCalls == 1 }
            delay(200)
            val released = measureTimeMillis { slow.cancelAndJoin() }
            assertTrue(released < 1_000, "the caller is released at once ($released ms)")
            // Runs past the old 3 s grace, after which the whole worker was killed.
            val other = worker.call(Op.SEARCH, request(3_800, "other"), 20_000)
            assertEquals(JsonPrimitive("other"), other)
            assertTrue(worker.alive, "not killed for a caller's cancellation")
            assertEquals("1", File(home, "cancels").readText(), "the worker was asked to stop the call")
            assertEquals(1, worker.activeCalls, "the abandoned call is busy until it ends")
            until { worker.activeCalls == 0 }
            assertFalse(exit.isCompleted, "the worker is still running")
        } finally {
            worker.kill("test cleanup")
            withTimeout(5_000) { exit.await() }
        }
    }

    @Test fun `a call that overruns its deadline is still killed and counts, with or without its caller`() = runBlocking<Unit> {
        val waited = CompletableDeferred<Pair<Boolean, String>>()
        val failure = assertFailsWith<WorkerFailure> { client(waited).call(Op.SEARCH, request(60_000, "stuck"), 500) }
        assertEquals(WorkerFailure.Kind.TIMEOUT, failure.kind)
        val (waitedExpected, waitedReason) = withTimeout(10_000) { waited.await() }
        assertFalse(waitedExpected, "a kill counts towards quarantine")
        assertTrue("did not respond" in waitedReason, waitedReason)

        val left = CompletableDeferred<Pair<Boolean, String>>()
        val worker = client(left)
        val call = async(Dispatchers.IO) { worker.call(Op.SEARCH, request(60_000, "stuck"), 1_000) }
        until { worker.activeCalls == 1 }
        call.cancelAndJoin()
        assertTrue(worker.alive, "not killed when its caller left")
        val (leftExpected, leftReason) = withTimeout(10_000) { left.await() }
        assertFalse(leftExpected, "but killed, and counted, once it overran its own deadline")
        assertTrue("did not respond" in leftReason, leftReason)
    }

    @Test fun `past four abandoned calls the worker is due for recycling once its calls end`() = runBlocking<Unit> {
        val exit = CompletableDeferred<Pair<Boolean, String>>()
        val due = CompletableDeferred<Unit>()
        val worker = client(exit) { due.complete(Unit) }
        try {
            val calls = (1..WorkerClient.MAX_ABANDONED_CALLS + 1).map {
                async(Dispatchers.IO) { worker.call(Op.SEARCH, request(800, "call-$it"), 20_000) }
            }
            until { worker.activeCalls == calls.size }
            calls.dropLast(1).forEach { it.cancelAndJoin() }
            assertFalse(worker.recycleRequested, "${WorkerClient.MAX_ABANDONED_CALLS} abandoned calls are tolerated")
            calls.last().cancelAndJoin()
            assertTrue(worker.recycleRequested)
            assertTrue(worker.acceptingCalls, "it keeps serving until it is idle")
            withTimeout(5_000) { due.await() }
            assertEquals(0, worker.activeCalls)
            assertTrue(worker.alive, "recycling is the pool's planned stop, never a kill")
        } finally {
            worker.kill("test cleanup")
            withTimeout(5_000) { exit.await() }
        }
    }

    @Test fun `the pool recycles a worker with too many abandoned calls without counting a crash`() = runBlocking<Unit> {
        WorkerPool.resetForTest()
        ExtensionTestSupport.resetHome()
        ExtensionTestSupport.allowUnsandboxedWorkers()
        val logs = Files.createTempDirectory("worker-cancel-log-").toFile()
        DaemonLog.init(logs)
        val record = DaemonState.InstalledExtension("c".repeat(64), "https://fixture.invalid/repo", "cancel-fixture",
            "a".repeat(64), "generation-c", "b".repeat(64), 1, RepositoryService.SitePlugin(name = "cancel-fixture"))
        val handle = WorkerHandle(record, script, WorkerLauncher(sandboxed = false), false, WorkerHandle.INIT_TIMEOUT_MS,
            { home }, { _, _ -> listOf("/usr/bin/python3", script.path, home.path) })
        try {
            val calls = (1..WorkerClient.MAX_ABANDONED_CALLS + 1).map {
                async(Dispatchers.IO) { handle.call(Op.SEARCH, request(800, "call-$it"), JsonElement.serializer(), 20_000) }
            }
            until { handle.activeCalls == calls.size }
            calls.forEach { it.cancelAndJoin() }
            assertTrue(handle.running, "nothing is stopped while the abandoned calls run")
            until { !handle.running }
            val log = withTimeout(5_000) {
                var text = ""
                while ("worker.recycled" !in text) { delay(20); text = File(logs, "daemon.log").readText() }
                text
            }
            assertTrue("abandoned_calls" in log)
            assertFalse("worker.killed" in log, "no kill")
            assertFalse("worker.crashed" in log, "nothing counted towards quarantine")
        } finally {
            handle.retire()
            WorkerPool.resetForTest()
            DaemonLog.init()
            logs.deleteRecursively()
            ExtensionTestSupport.resetHome()
        }
    }

    private companion object {
        /** Answers each request on its own thread after `sleepMs`; records and ignores `cancel`. */
        val WORKER = """
            import json, os, struct, sys, threading, time
            home = sys.argv[1]
            lock = threading.Lock()
            def send(frame):
                data = json.dumps(frame).encode()
                with lock:
                    sys.stdout.buffer.write(b'\xfe\xc53F' + struct.pack('>I', len(data)) + data)
                    sys.stdout.buffer.flush()
            def answer(frame):
                request = frame.get('payload') or {}
                time.sleep(request.get('sleepMs', 0) / 1000.0)
                send({'id': frame['id'], 'type': 'result', 'payload': request.get('value', True), 'protocolVersion': 2})
            cancels = 0
            while True:
                magic = sys.stdin.buffer.read(4)
                prefix = sys.stdin.buffer.read(4)
                if len(magic) != 4 or len(prefix) != 4: break
                frame = json.loads(sys.stdin.buffer.read(struct.unpack('>I', prefix)[0]))
                op = frame['type']
                if op == 'shutdown': break
                if op == 'cancel':
                    cancels += 1
                    with open(os.path.join(home, 'cancels'), 'w') as file: file.write(str(cancels))
                    continue
                if op == 'init':
                    send({'id': frame['id'], 'type': 'result', 'protocolVersion': 2,
                          'payload': {'providers': [], 'extractorCount': 0, 'jarHashes': []}})
                    continue
                threading.Thread(target=answer, args=(frame,), daemon=True).start()
            os._exit(0)
        """.trimIndent()
    }
}
