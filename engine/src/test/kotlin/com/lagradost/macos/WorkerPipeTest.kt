package com.lagradost.macos

import com.lagradost.macos.models.EpisodeDto
import com.lagradost.macos.models.HomePageDto
import com.lagradost.macos.models.HomePageListDto
import com.lagradost.macos.models.SearchResultDto
import com.lagradost.macos.worker.Frame
import com.lagradost.macos.worker.FrameCodec
import com.lagradost.macos.worker.FrameWriter
import com.lagradost.macos.worker.Op
import com.lagradost.macos.worker.RemoteProvider
import com.lagradost.macos.worker.WorkerClient
import com.lagradost.macos.worker.WorkerFailure
import com.lagradost.macos.worker.WorkerLauncher
import com.lagradost.macos.worker.WorkerPool
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive
import java.io.OutputStream
import java.io.ByteArrayOutputStream
import java.io.ByteArrayInputStream
import java.io.DataInputStream
import java.io.IOException
import java.io.File
import java.nio.file.Files
import java.util.Base64
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.test.*

/** Real blocked pipes, not a fake send method that skips the blocking write. */
class WorkerPipeTest {
    @Test fun `never reading worker cannot hold a call past its deadline`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-pipe-").toFile()
        val exited = CompletableDeferred<Unit>()
        val client = WorkerClient("blocked-pipe", listOf("/bin/sh", "-c", "exec sleep 60"), home,
            solve = { null }, onExit = { _, _, _ -> exited.complete(Unit) })
        try {
            val started = System.nanoTime()
            val failure = assertFailsWith<WorkerFailure> {
                client.call(Op.SEARCH, JsonPrimitive("x".repeat(1024 * 1024)), 300)
            }
            assertEquals(WorkerFailure.Kind.TIMEOUT, failure.kind)
            assertTrue((System.nanoTime() - started) / 1_000_000 < 1_500, "caller must not wait for a pipe write")
            withTimeout(5_000) { exited.await() }
            assertFalse(client.alive)
            assertEquals(0, client.activeCalls)
        } finally {
            client.kill("test cleanup")
            withTimeout(5_000) { exited.await() }
            home.deleteRecursively()
        }
    }

    @Test fun `calls racing a worker that exits right after start all fail as crashes and none hang (M4)`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-exit-race-").toFile()
        try {
            repeat(20) { round ->
                val exited = CompletableDeferred<Unit>()
                val client = WorkerClient("exit-race-$round", listOf("/bin/sh", "-c", "exit 0"), home,
                    solve = { null }, onExit = { _, _, _ -> exited.complete(Unit) })
                val calls = (1..50).map {
                    async(kotlinx.coroutines.Dispatchers.IO) { runCatching { client.call(Op.SEARCH, JsonNull, 20_000) } }
                }
                val results = withTimeout(10_000) { calls.map { it.await() } }
                results.forEach { result ->
                    val failure = assertIs<WorkerFailure>(result.exceptionOrNull(), "every racing call fails: $result")
                    assertEquals(WorkerFailure.Kind.CRASHED, failure.kind)
                }
                withTimeout(5_000) { exited.await() }
                assertEquals(0, client.activeCalls, "no entry is left behind after the drain")
            }
        } finally { home.deleteRecursively() }
    }

    @Test fun `worker stderr is counted, not kept, unless verbose logs are enabled (L1)`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-stderr-").toFile()
        val logs = Files.createTempDirectory("worker-stderr-log-").toFile()
        DaemonLog.init(logs)
        try {
            for (verbose in listOf(false, true)) {
                WorkerClient.verboseStderr = verbose
                val exited = CompletableDeferred<Unit>()
                // The worker writes its line and exits at once while a child
                // still holds stderr open, as a crashing extension with a
                // helper process would: the line must reach the log (the
                // JDK keeps what is in the pipe at exit, and the pump drains
                // it), and the open pipe must not hold exit handling past its
                // bounded drain. The line is written before the exit, and
                // each worker keeps the stderr mode it started with. The one
                // timing assumption: exit handling ends within the 5 s wait,
                // which also passes if it waits for the 3 s child.
                WorkerClient("stderr-$verbose", listOf("/bin/sh", "-c", "(sleep 3) & echo 'printing mark-$verbose' >&2; exit 0"), home,
                    solve = { null }, onExit = { _, _, _ -> exited.complete(Unit) })
                withTimeout(5_000) { exited.await() }
            }
            val text = withTimeout(5_000) {
                var current = ""
                while ("mark-true" !in current || "stderr_suppressed" !in current) { delay(20); current = File(logs, "daemon.log").readText() }
                current
            }
            assertFalse("mark-false" in text, "stderr is not persisted by default")
            assertTrue("mark-true" in text, "verbose mode keeps the (redacted) line")
        } finally {
            WorkerClient.verboseStderr = false
            DaemonLog.init()
            logs.deleteRecursively()
            home.deleteRecursively()
        }
    }

    @Test fun `external SIGTERM is not reported as a crash, other exits are`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-sigterm-").toFile()
        try {
            for ((script, expectedExit) in listOf("kill -TERM $$; sleep 5" to true, "exit 3" to false)) {
                val result = CompletableDeferred<Pair<Boolean, String>>()
                val client = WorkerClient("sigterm", listOf("/bin/sh", "-c", script), home,
                    solve = { null }, onExit = { _, expected, reason -> result.complete(expected to reason) })
                val (expected, reason) = withTimeout(5_000) { result.await() }
                assertEquals(expectedExit, expected, reason)
                client.kill("test cleanup")
            }
        } finally { home.deleteRecursively() }
    }

    @Test fun `an out of memory exit is named and raises that extension's heap`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-oom-").toFile()
        val id = "e".repeat(64)
        try {
            val exited = CompletableDeferred<WorkerClient>()
            // -XX:+ExitOnOutOfMemoryError exits with status 3; the call is in flight when it happens.
            val client = WorkerClient(id, listOf("/bin/sh", "-c", "sleep 0.3; exit 3"), home,
                solve = { null }, onExit = { exitedClient, _, _ -> exitedClient.takeIf { it.outOfMemory }?.let { WorkerPool.raiseHeap(id) }; exited.complete(exitedClient) })
            val failure = assertFailsWith<WorkerFailure> { client.call(Op.SEARCH, JsonPrimitive("q"), 5_000) }
            assertEquals(WorkerFailure.Kind.CRASHED, failure.kind)
            assertEquals(WorkerFailure.OUT_OF_MEMORY, failure.code)
            assertTrue(withTimeout(5_000) { exited.await() }.outOfMemory)
            assertEquals("worker_out_of_memory", OperationFailures.capture(null, "search", failure).failure.code)
            assertEquals(WorkerLauncher.RAISED_HEAP_MB, WorkerPool.heapFor(id))
            assertTrue(WorkerLauncher(sandboxed = true).command(home, File(home, "x.cs3"), WorkerPool.heapFor(id)!!).contains("-Xmx512m"))
        } finally { WorkerPool.resetForTest(); home.deleteRecursively() }
    }

    @Test fun `stop and caller cancellation do not wait for a blocked writer`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-stop-").toFile()
        val exited = CompletableDeferred<Unit>()
        val client = WorkerClient("blocked-stop", listOf("/bin/sh", "-c", "exec sleep 60"), home,
            solve = { null }, onExit = { _, _, _ -> exited.complete(Unit) })
        try {
            val call = async { client.call(Op.SEARCH, JsonPrimitive("x".repeat(1024 * 1024)), 30_000) }
            delay(200)
            call.cancel()
            val started = System.nanoTime()
            client.stop()
            assertTrue((System.nanoTime() - started) / 1_000_000 < 500)
            withTimeout(4_000) { exited.await(); call.join() }
            assertFalse(client.alive)
            assertEquals(0, client.activeCalls)
        } finally {
            client.kill("test cleanup")
            withTimeout(5_000) { exited.await() }
            home.deleteRecursively()
        }
    }

    @Test fun `process exit cancels owned bridge jobs`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-bridge-").toFile()
        val exited = CompletableDeferred<Unit>()
        val bridgeStarted = CompletableDeferred<Unit>()
        val bridgeCancelled = CompletableDeferred<Unit>()
        val frame = Base64.getEncoder().encodeToString(FrameCodec.encode(Frame(-1, Op.SOLVE,
            FrameCodec.json.parseToJsonElement("""{"targetUrl":"https://fixture.invalid"}"""))))
        val script = """
            import base64,struct,sys,time
            sys.stdin.buffer.read(4)
            size=struct.unpack('>i',sys.stdin.buffer.read(4))[0]
            sys.stdin.buffer.read(size)
            frame=base64.b64decode(sys.argv[1])
            sys.stdout.buffer.write(b'\xfe\xc53F'+struct.pack('>i',len(frame))+frame)
            sys.stdout.buffer.flush()
            time.sleep(60)
        """.trimIndent()
        val client = WorkerClient("bridge-exit", listOf("python3", "-c", script, frame), home,
            solve = {
                bridgeStarted.complete(Unit)
                try { awaitCancellation() } finally { bridgeCancelled.complete(Unit) }
            }, onExit = { _, _, _ -> exited.complete(Unit) })
        try {
            val call = async { runCatching { client.call(Op.SEARCH, JsonNull, 10_000) } }
            withTimeout(3_000) { bridgeStarted.await() }
            client.kill("fixture exit")
            withTimeout(3_000) { exited.await(); bridgeCancelled.await(); call.await() }
            assertEquals(0, client.activeCalls)
        } finally {
            client.kill("test cleanup")
            withTimeout(5_000) { exited.await() }
            home.deleteRecursively()
        }
    }

    @Test fun `writer deadline runs independently of its blocked stream monitor`() {
        val entered = CountDownLatch(1)
        val unblock = CountDownLatch(1)
        val failed = CountDownLatch(1)
        val blocked = object : OutputStream() {
            override fun write(value: Int) {
                entered.countDown()
                unblock.await(3, TimeUnit.SECONDS)
            }
        }
        val writer = FrameWriter(blocked, "fixture-writer", onFailure = {
            failed.countDown()
            unblock.countDown() // Simulates the owner killing the child.
        })
        try {
            writer.send(Frame(1, Op.SEARCH), 100)
            assertTrue(entered.await(1, TimeUnit.SECONDS))
            assertTrue(failed.await(1, TimeUnit.SECONDS))
        } finally { unblock.countDown(); writer.close() }
    }

    @Test fun `valid streamed event bursts preserve every frame in FIFO order`() {
        val count = 500
        val delivered = CountDownLatch(count)
        val bytes = object : ByteArrayOutputStream() {
            override fun flush() { delivered.countDown() }
        }
        val writer = FrameWriter(bytes, "fixture-burst", onFailure = { throw AssertionError(it) })
        try {
            for (id in 1..count) writer.send(Frame(id.toLong(), Op.EVENT, JsonPrimitive("event-$id")))
            assertTrue(delivered.await(3, TimeUnit.SECONDS))
            val input = DataInputStream(ByteArrayInputStream(bytes.toByteArray()))
            for (id in 1..count) {
                val frame = assertNotNull(FrameCodec.read(input))
                assertEquals(id.toLong(), frame.id)
                assertEquals(JsonPrimitive("event-$id"), frame.payload)
            }
            assertNull(FrameCodec.read(input))
        } finally { writer.close() }
    }

    @Test fun `stray output between frames is skipped, not read as a frame length`() {
        val first = FrameCodec.encode(Frame(1, Op.RESULT, JsonPrimitive("one")))
        val second = FrameCodec.encode(Frame(2, Op.RESULT, JsonPrimitive("two")))
        val bytes = ByteArrayOutputStream()
        val out = java.io.DataOutputStream(bytes)
        // "Warn" read as a length is 1.4 GB; a lone 0xFE and a partial marker must not confuse the scan.
        bytes.write("Warning: extension printed to stdout\n".toByteArray())
        FrameCodec.write(out, first)
        bytes.write(byteArrayOf(0xFE.toByte(), 0x00, 0xFE.toByte(), 0xC5.toByte(), 0x41))
        bytes.write("Terminating due to java.lang.OutOfMemoryError\n".toByteArray())
        FrameCodec.write(out, second)
        bytes.write("trailing noise".toByteArray())
        val skipped = mutableListOf<Long>()
        val input = DataInputStream(ByteArrayInputStream(bytes.toByteArray()))
        assertEquals(JsonPrimitive("one"), assertNotNull(FrameCodec.read(input) { skipped += it }).payload)
        assertEquals(JsonPrimitive("two"), assertNotNull(FrameCodec.read(input) { skipped += it }).payload)
        assertNull(FrameCodec.read(input) { skipped += it })
        assertEquals(listOf(37L, 5L + 46L, 14L), skipped)
    }

    @Test fun `a worker printing to stdout keeps serving calls`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-stray-").toFile()
        val exited = CompletableDeferred<Unit>()
        val script = """
            import json,struct,sys
            sys.stdin.buffer.read(4)
            size=struct.unpack('>i',sys.stdin.buffer.read(4))[0]
            frame=json.loads(sys.stdin.buffer.read(size))
            data=json.dumps({'id':frame['id'],'type':'result','payload':'ok','protocolVersion':2}).encode()
            sys.stdout.buffer.write(b'Warn: noisy extension\n'+b'\xfe\xc53F'+struct.pack('>i',len(data))+data)
            sys.stdout.buffer.flush()
            sys.stdin.buffer.read()
        """.trimIndent()
        val client = WorkerClient("stray-output", listOf("python3", "-c", script), home,
            solve = { null }, onExit = { _, _, _ -> exited.complete(Unit) })
        try {
            assertEquals(JsonPrimitive("ok"), client.call(Op.SEARCH, JsonNull, 5_000))
            assertTrue(client.alive)
        } finally {
            client.kill("test cleanup")
            withTimeout(5_000) { exited.await() }
            home.deleteRecursively()
        }
    }

    @Test fun `an answer of millions of tiny values ends its worker before it is decoded`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-flood-").toFile()
        val exited = CompletableDeferred<Pair<Boolean, String>>()
        val script = """
            import struct,sys,time
            sys.stdin.buffer.read(4)
            sys.stdin.buffer.read(struct.unpack('>i',sys.stdin.buffer.read(4))[0])
            data=b'{"id":1,"type":"result","payload":['+b'0,'*(2*1024*1024)+b'0],"protocolVersion":2}'
            sys.stdout.buffer.write(b'\xfe\xc53F'+struct.pack('>i',len(data))+data)
            sys.stdout.buffer.flush()
            time.sleep(60)
        """.trimIndent()
        val client = WorkerClient("flood", listOf("python3", "-c", script), home,
            solve = { null }, onExit = { _, expected, reason -> exited.complete(expected to reason) })
        try {
            val failure = assertFailsWith<WorkerFailure> { client.call(Op.SEARCH, JsonNull, 20_000) }
            assertEquals(WorkerFailure.Kind.CRASHED, failure.kind)
            val (expected, reason) = withTimeout(5_000) { exited.await() }
            assertFalse(expected, "it counts against the extension")
            assertTrue(reason.startsWith("Protocol error"), reason)
        } finally {
            client.kill("test cleanup")
            withTimeout(5_000) { exited.await() }
            home.deleteRecursively()
        }
    }

    @Test fun `a frame's values are counted outside strings`() {
        fun count(json: String) = FrameCodec.valueCount(json.toByteArray())
        assertEquals(4, count("""{"a":"x,[{\",","b":[1,2]}"""), "an object, a second member, an array and its second value")
        assertEquals(1, count("""["ends with a backslash \\"]"""))
        assertEquals(2, count("""["\\",1]"""), "an escaped backslash does not escape the quote after it")
        assertEquals(0, count("\"é, ü\""))
    }

    @Test fun `the largest answer the engine accepts still fits a frame`() {
        val episode = EpisodeDto(data = "https://site.example/watch/show-name/season-1/episode-1?server=2", name = "Episode, \"one\"", season = 1,
            episode = 1, posterUrl = "https://img.example/posters/show-name/1.jpg", score = 80, date = 1_700_000_000_000, runTimeMinutes = 45, audio = "sub")
        val payload = JsonArray(List(20_000) { FrameCodec.json.encodeToJsonElement(EpisodeDto.serializer(), episode.copy(episode = it)) })
        val bytes = ByteArrayOutputStream()
        FrameCodec.write(java.io.DataOutputStream(bytes), Frame(1, Op.RESULT, payload))
        assertTrue(bytes.size() > 1024 * 1024, "large enough to be counted")
        assertEquals(payload, assertNotNull(FrameCodec.read(DataInputStream(ByteArrayInputStream(bytes.toByteArray())))).payload)
    }

    @Test fun `a worker's own requests past the limit are refused at once and it keeps running`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-requests-").toFile()
        val exited = CompletableDeferred<Unit>()
        val excess = 3
        // Sends that many page requests, then answers the call with the first refusals it hears.
        val script = """
            import json,struct,sys
            def read():
                sys.stdin.buffer.read(4)
                return json.loads(sys.stdin.buffer.read(struct.unpack('>i',sys.stdin.buffer.read(4))[0]))
            def send(frame):
                data=json.dumps(dict(frame,protocolVersion=2)).encode()
                sys.stdout.buffer.write(b'\xfe\xc53F'+struct.pack('>i',len(data))+data)
                sys.stdout.buffer.flush()
            call=read()
            for index in range(int(sys.argv[1])):
                send({'id':-1-index,'type':'resolve_media','payload':{'url':'https://page.example/','intercept':{'pattern':'x'}}})
            refusals=[read() for _ in range(int(sys.argv[2]))]
            send({'id':call['id'],'type':'result','payload':[refusal.get('error') for refusal in refusals]})
            sys.stdin.buffer.read()
        """.trimIndent()
        val client = WorkerClient("many-requests",
            listOf("python3", "-c", script, (WorkerClient.MAX_WORKER_REQUESTS + excess).toString(), excess.toString()), home,
            solve = { null }, resolveMedia = { awaitCancellation() }, onExit = { _, _, _ -> exited.complete(Unit) })
        try {
            assertEquals(JsonArray(List(excess) { JsonPrimitive("Too many requests") }), client.call(Op.LINKS, JsonNull, 20_000))
            assertTrue(client.alive)
        } finally {
            client.kill("test cleanup")
            withTimeout(5_000) { exited.await() }
            home.deleteRecursively()
        }
    }

    @Test fun `a request far larger than any page needs ends its worker instead of being held`() = runBlocking<Unit> {
        val oversized = Frame(-1, Op.EXTRACT, JsonPrimitive("x".repeat(FrameCodec.MAX_REQUEST_BYTES)))
        assertFailsWith<IllegalArgumentException>("an honest worker does not send it") { FrameCodec.encode(oversized) }
        FrameCodec.encode(oversized.copy(type = Op.RESULT)) // An answer may be that large.

        val home = Files.createTempDirectory("worker-large-request-").toFile()
        val exited = CompletableDeferred<Pair<Boolean, String>>()
        val held = java.util.concurrent.atomic.AtomicBoolean()
        val script = """
            import json,struct,sys,time
            sys.stdin.buffer.read(4)
            sys.stdin.buffer.read(struct.unpack('>i',sys.stdin.buffer.read(4))[0])
            url='https://page.example/'+'x'*(1024*1024)
            data=json.dumps({'id':-1,'type':'resolve_media','payload':{'url':url,'intercept':{'pattern':'x'}},'protocolVersion':2}).encode()
            sys.stdout.buffer.write(b'\xfe\xc53F'+struct.pack('>i',len(data))+data)
            sys.stdout.buffer.flush()
            time.sleep(60)
        """.trimIndent()
        val client = WorkerClient("large-request", listOf("python3", "-c", script), home, solve = { null },
            resolveMedia = { held.set(true); awaitCancellation() }, onExit = { _, expected, reason -> exited.complete(expected to reason) })
        try {
            val failure = assertFailsWith<WorkerFailure> { client.call(Op.LINKS, JsonNull, 20_000) }
            assertEquals(WorkerFailure.Kind.CRASHED, failure.kind)
            val (expected, reason) = withTimeout(5_000) { exited.await() }
            assertFalse(expected, "it counts against the extension")
            assertTrue(reason.startsWith("Protocol error"), reason)
            assertFalse(held.get(), "the page was never asked for")
        } finally {
            client.kill("test cleanup")
            withTimeout(5_000) { exited.await() }
            home.deleteRecursively()
        }
    }

    @Test fun `a homepage with a whole channel list is cut to what the engine keeps and fits a frame`() {
        val channel = SearchResultDto(name = "Channel", url = "https://tv.example/live/" + "c".repeat(500),
            provider = "Live TV", providerId = "a".repeat(64) + ":Live TV", type = "Live")
        val home = HomePageDto(provider = "Live TV", page = 1,
            lists = listOf(HomePageListDto("All", false, List(20_000) { channel }), HomePageListDto("News", false, List(3) { channel })))
        fun frame(page: HomePageDto) = Frame(1, Op.RESULT, FrameCodec.json.encodeToJsonElement(HomePageDto.serializer(), page))
        assertFailsWith<IllegalArgumentException>("whole, it fails the call") { FrameCodec.encode(frame(home)) }
        val kept = home.copy(lists = RemoteProvider.keptShelves(home.lists))
        FrameCodec.encode(frame(kept))
        assertEquals(listOf("All" to RemoteProvider.MAX_SHELF_ITEMS, "News" to 3), kept.lists.map { it.name to it.items.size })
        assertEquals(RemoteProvider.MAX_SHELVES, RemoteProvider.keptShelves(List(RemoteProvider.MAX_SHELVES + 1) { home.lists.last() }).size)
    }

    @Test fun `outbound byte budget includes the in flight write`() {
        val entered = CountDownLatch(1)
        val unblock = CountDownLatch(1)
        val failed = CountDownLatch(1)
        val blocked = object : OutputStream() {
            override fun write(value: Int) { entered.countDown(); unblock.await(3, TimeUnit.SECONDS) }
        }
        val writer = FrameWriter(blocked, "fixture-budget", maximumBytes = 128, onFailure = {
            failed.countDown(); unblock.countDown()
        })
        try {
            writer.send(Frame(1, Op.SEARCH))
            assertTrue(entered.await(1, TimeUnit.SECONDS))
            assertFailsWith<IOException> { writer.send(Frame(2, Op.SEARCH, JsonPrimitive("x".repeat(100)))) }
            assertTrue(failed.await(1, TimeUnit.SECONDS))
        } finally { unblock.countDown(); writer.close() }
    }
}
