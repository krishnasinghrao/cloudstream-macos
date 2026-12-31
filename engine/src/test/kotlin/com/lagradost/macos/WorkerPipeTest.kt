package com.lagradost.macos

import com.lagradost.macos.models.DetailsDto
import com.lagradost.macos.models.EpisodeDto
import com.lagradost.macos.models.HomePageDto
import com.lagradost.macos.models.HomePageListDto
import com.lagradost.macos.models.LinksResponseDto
import com.lagradost.macos.models.SearchResultDto
import com.lagradost.macos.models.StreamLinkDto
import com.lagradost.macos.models.SubtitleDto
import com.lagradost.macos.worker.BoundedLines
import com.lagradost.macos.worker.DetailsResponsePayload
import com.lagradost.macos.worker.ExtractorDescriptor
import com.lagradost.macos.worker.Frame
import com.lagradost.macos.worker.FrameCodec
import com.lagradost.macos.worker.FrameWriter
import com.lagradost.macos.worker.InitResult
import com.lagradost.macos.worker.Op
import com.lagradost.macos.worker.ProviderDescriptor
import com.lagradost.macos.worker.RemoteProvider
import com.lagradost.macos.worker.WorkerClient
import com.lagradost.macos.worker.WorkerFailure
import com.lagradost.macos.worker.WorkerHandle
import com.lagradost.macos.worker.WorkerLauncher
import com.lagradost.macos.worker.WorkerPool
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import java.io.OutputStream
import java.io.ByteArrayOutputStream
import java.io.ByteArrayInputStream
import java.io.DataInputStream
import java.io.IOException
import java.io.File
import java.nio.file.Files
import java.util.Base64
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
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

    @Test fun `a few known log lines of a worker reach the engine's log under its installation`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-log-").toFile()
        val logs = Files.createTempDirectory("worker-log-out-").toFile()
        DaemonLog.init(logs)
        val exited = CompletableDeferred<Unit>()
        val script = """
            def say(event, **fields): send({'id':0,'type':'event','payload':{'event':event,'fields':fields}})
            say('extension.missing_part', part='android.example.Part.member', installation='another', extra='mark-extra')
            say('state.write_failed', part='mark-unknown')
            for index in range(100): say('solve.retry')
            send({'id':0,'type':'event','payload':'mark-text'})
            send({'id':call['id'],'type':'result','payload':1})
            sys.stdin.buffer.read()
        """
        val client = WorkerClient("log", listOf("python3", "-c", FRAMES + script.trimIndent()), home, solve = { null },
            onExit = { _, _, _ -> exited.complete(Unit) })
        try {
            client.call(Op.LINKS, JsonNull, 20_000)
            val lines = File(logs, "daemon.log").readLines()
            val missing = lines.single { "extension.missing_part" in it }
            assertTrue("android.example.Part.member" in missing && "\"installation\":\"log\"" in missing, missing)
            assertEquals(WorkerClient.LOG_LINES_PER_MINUTE - 1, lines.count { "solve.retry" in it })
            assertFalse(lines.any { "mark-" in it || "another" in it }, "nothing else is taken over")
            assertTrue(client.alive)
        } finally {
            client.kill("test cleanup")
            withTimeout(5_000) { exited.await() }
            DaemonLog.init()
            listOf(logs, home).forEach { it.deleteRecursively() }
        }
    }

    @Test fun `worker stderr stays out of the log unless verbose logs are enabled (L1)`() = runBlocking<Unit> {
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
                while ("mark-true" !in current) { delay(20); current = File(logs, "daemon.log").readText() }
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

    @Test fun `the cards of a homepage hold no more text than an answer may`() {
        val heavy = SearchResultDto("Card", "https://site.example/1", "Site", type = "Movie", posterUrl = "https://img.example/" + "p".repeat(30_000))
        val light = heavy.copy(posterUrl = null)
        val kept = RemoteProvider.keptShelves(listOf(HomePageListDto("n".repeat(5_000), false, List(200) { heavy }), HomePageListDto("Next", false, listOf(light))))
        assertTrue(kept.first().items.size in 100..139, "${kept.first().items.size} cards")
        assertEquals(listOf(light), kept.last().items, "one that still fits is not left out for those that don't")
        assertEquals(500, kept.first().name.length)
    }

    @Test fun `a link of endless text is left out and the next one kept, up to a limit for the whole answer`() {
        val link = StreamLinkDto(url = "https://cdn.example/a.mp4", name = "Server", source = "Site", quality = 720, type = "VIDEO")
        val room = RemoteProvider.TextRoom()
        assertFalse(room.takes(link.copy(headers = mapOf("X-Pad" to "p".repeat(600 * 1024)))))
        assertTrue(room.takes(link))
        assertTrue(room.takes(SubtitleDto("https://cdn.example/a.vtt", "en")))
        val taken = List(20) { room.takes(link.copy(headers = mapOf("X-Pad" to "p".repeat(400 * 1024)))) }
        assertEquals(10, taken.count { it })
        assertTrue(room.takes(link), "a short one still fits")
        assertEquals(1 + 10, room.dropped)
        assertEquals(500, RemoteProvider.cleanLink(link.copy(name = "n".repeat(9_000))).name.length)
    }

    @Test fun `what a worker says of itself is limited before it is saved`() {
        val provider = ProviderDescriptor("Site", "https://site.example", supportedTypes = listOf("Movie", "Movie", "NoSuchType"), lang = "l".repeat(99), vpnStatus = "v".repeat(99))
        val said = InitResult(listOf(provider), extractorCount = 0, jarHashes = listOf("a".repeat(64)))
        val kept = WorkerHandle.accepted(said.copy(unsupportedFeatures = List(99) { "u".repeat(999) }, phasesMs = mapOf("load" to 5L, "made-up" to 1L),
            compatibility = CapabilityReport(missing = List(99) { MissingHostType("t".repeat(999), "other", List(99) { "r".repeat(999) }) })))
        assertEquals(listOf("Movie"), kept.providers.single().supportedTypes)
        assertEquals(35, kept.providers.single().lang.length)
        assertEquals("None", kept.providers.single().vpnStatus)
        assertEquals(32 to 300, kept.unsupportedFeatures.size to kept.unsupportedFeatures.first().length)
        assertEquals(mapOf("load" to 5L), kept.phasesMs)
        val report = assertNotNull(kept.compatibility)
        assertEquals(64 to 300, report.missing.size to report.missing.first().type.length)
        assertTrue(report.truncated)
        assertEquals(kept, WorkerHandle.accepted(kept), "an honest answer is taken as it is")

        for (refused in listOf(said.copy(providers = listOf(provider.copy(mainUrl = "https://" + "h".repeat(2_000)))),
            said.copy(providers = listOf(provider.copy(name = "b".repeat(64) + ":Site"))), said.copy(providers = listOf(provider.copy(name = "b".repeat(64)))),
            said.copy(jarHashes = List(65) { "a".repeat(64) }), said.copy(extractors = listOf(ExtractorDescriptor("E", "e".repeat(2_001)))))) {
            assertFailsWith<IllegalArgumentException> { WorkerHandle.accepted(refused) }
        }
    }

    @Test fun `a very long, richly described episode list fits a frame`() {
        val episode = EpisodeDto(data = "https://site.example/watch?token=" + "d".repeat(117), name = "Episode, \"one\" of many", season = 1, episode = 1,
            posterUrl = "https://img.example/" + "p".repeat(110), description = "e".repeat(400), score = 80, date = 1_700_000_000_000, runTimeMinutes = 45, audio = "sub")
        val details = DetailsDto(provider = "Site", url = "https://site.example/show", name = "Show", type = "TvSeries", plot = "p".repeat(50_000),
            episodes = List(20_000) { episode.copy(episode = it) }, recommendations = List(600) { SearchResultDto("Other", "https://site.example/$it", "Site", type = "Movie") })
        fun frame(details: DetailsDto) = Frame(1, Op.RESULT, FrameCodec.json.encodeToJsonElement(DetailsResponsePayload.serializer(), DetailsResponsePayload(details)))
        assertFailsWith<IllegalArgumentException>("whole, it fails the call") { FrameCodec.encode(frame(details)) }
        val kept = RemoteProvider.fitDetails(details)
        FrameCodec.encode(frame(kept))
        assertEquals(details.episodes.map { it.data to it.name }, kept.episodes.map { it.data to it.name }, "every episode still plays")
        assertEquals(20_000, kept.plot?.length)
        assertEquals(RemoteProvider.MAX_RESULTS, kept.recommendations?.size)
        assertEquals(kept, RemoteProvider.fitDetails(kept), "the engine keeps all the worker sent")

        val ordinary = details.copy(plot = "p", episodes = details.episodes.take(100), recommendations = null)
        assertEquals(ordinary, RemoteProvider.fitDetails(ordinary), "a title of an ordinary size loses nothing")
        // Three bytes a character: what counts is the size of the frame.
        val hindi = details.copy(episodes = List(2_000) { episode.copy(description = "\u0915".repeat(3_000)) })
        FrameCodec.encode(frame(RemoteProvider.fitDetails(hindi)))
    }

    @Test fun `a search answer keeps what a frame and a request can carry`() {
        val result = SearchResultDto("Title", "https://site.example/1", "Site", type = "Movie")
        val unopenable = result.copy(url = "https://site.example/" + "u".repeat(64 * 1024))
        val named = RemoteProvider.fitResults(listOf(unopenable, result.copy(name = "n".repeat(5_000)), result))
        assertEquals(listOf("n".repeat(500), "Title"), named.map { it.name })
        assertEquals(listOf(result.url, result.url), named.map { it.url }, "an address is kept whole or not at all")
        assertEquals(RemoteProvider.MAX_RESULTS, RemoteProvider.fitResults(List(600) { result }).size)

        val heavy = result.copy(posterUrl = "https://img.example/" + "p".repeat(100_000))
        val kept = RemoteProvider.fitResults(List(200) { heavy } + result)
        assertTrue(kept.sumOf { it.posterUrl.orEmpty().length } <= 4 * 1024 * 1024)
        assertTrue(kept.size in 30..60)
        assertEquals(result, kept.last(), "one that still fits is not left out for those that don't")
    }

    @Test fun `padding in a parked request is not kept`() = runBlocking<Unit> {
        assertFailsWith<IllegalArgumentException>("an honest worker does not send it") {
            FrameCodec.encode(Frame(-1, Op.EXTRACT, JsonArray(List(FrameCodec.MAX_REQUEST_VALUES + 1) { JsonPrimitive(0) })))
        }
        // Each request is small enough on its own; decoded, 128 of them would fill the engine's heap.
        val reason = protocolViolation("""
            for index in range(128):
                send({'id':-1-index,'type':'resolve_media','payload':{'url':'https://page.example/','intercept':{'pattern':'x'},'padding':[0]*100000}})
        """)
        assertTrue(reason.startsWith("Protocol error"), reason)
    }

    @Test fun `a padded poll ends its worker`() = runBlocking<Unit> {
        fun webView(op: String, text: Int) = Frame(-1, Op.WEBVIEW, buildJsonObject { put("op", op); put("html", "x".repeat(text)) })
        FrameCodec.encode(webView("load", FrameCodec.MAX_REQUEST_BYTES)) // A page may be that large.
        assertFailsWith<IllegalArgumentException> { FrameCodec.encode(webView("poll", FrameCodec.MAX_REQUEST_BYTES)) }
        val reason = protocolViolation("""
            session='00000000-0000-0000-0000-000000000000'
            send({'id':-1,'type':'webview','payload':{'op':'poll','session':session,'padding':[0]*5000}})
        """)
        assertTrue(reason.startsWith("Protocol error"), reason)
    }

    /** Runs a worker that sends what [requests] sends during a call; why it was ended. Nothing it asked for may have been started. */
    private suspend fun protocolViolation(requests: String): String {
        val home = Files.createTempDirectory("worker-padding-").toFile()
        val exited = CompletableDeferred<String>()
        val served = AtomicInteger()
        val client = WorkerClient("padding", listOf("python3", "-c", FRAMES + requests.trimIndent() + "\ntime.sleep(60)"), home, solve = { null },
            resolveMedia = { served.incrementAndGet(); awaitCancellation() },
            webView = { served.incrementAndGet(); awaitCancellation() },
            onExit = { _, _, reason -> exited.complete(reason) })
        try {
            assertEquals(WorkerFailure.Kind.CRASHED, assertFailsWith<WorkerFailure> { client.call(Op.LINKS, JsonNull, 20_000) }.kind)
            assertEquals(0, served.get())
            return withTimeout(5_000) { exited.await() }
        } finally {
            client.kill("test cleanup")
            withTimeout(5_000) { exited.await() }
            home.deleteRecursively()
        }
    }

    @Test fun `a frame nested deeper than the decoder can follow ends its worker`() = runBlocking<Unit> {
        val reason = protocolViolation("""
            data=b'{"id":-1,"type":"nested","payload":'+b'['*200000+b']'*200000+b',"protocolVersion":2}'
            sys.stdout.buffer.write(b'\xfe\xc53F'+struct.pack('>i',len(data))+data)
            sys.stdout.buffer.flush()
        """)
        assertTrue(reason.startsWith("Protocol error") || reason.startsWith("Unexpected frame"), reason)
    }

    @Test fun `a request that can't be read or names an endless address is refused at once`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-address-").toFile()
        val exited = CompletableDeferred<Unit>()
        val script = """
            send({'id':-1,'type':'extract','payload':{'url':'https://host.example/'+'x'*(64*1024)}})
            send({'id':-2,'type':'solve','payload':{'targetUrl':'https://host.example/'+'x'*(64*1024)}})
            send({'id':-3,'type':'extract','payload':'not a request'})
            codes=[read().get('code') for _ in range(3)]
            send({'id':call['id'],'type':'result','payload':codes})
            sys.stdin.buffer.read()
        """
        val client = WorkerClient("address", listOf("python3", "-c", FRAMES + script.trimIndent()), home,
            solve = { fail("not to be solved") }, extract = { fail("not to be extracted") }, onExit = { _, _, _ -> exited.complete(Unit) })
        try {
            assertEquals(JsonArray(List(3) { JsonPrimitive("invalid") }), client.call(Op.LINKS, JsonNull, 20_000))
            assertTrue(client.alive)
        } finally {
            client.kill("test cleanup")
            withTimeout(5_000) { exited.await() }
            home.deleteRecursively()
        }
    }

    @Test fun `six extractions from one title are all answered, four at a time`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-extract-").toFile()
        val exited = CompletableDeferred<Unit>()
        val running = AtomicInteger()
        val peak = AtomicInteger()
        val budgets = CopyOnWriteArrayList<Long?>()
        val full = CompletableDeferred<Unit>()
        val script = """
            for index in range(6): send({'id':-1-index,'type':'extract','payload':{'url':'https://host.example/%d'%index,'budgetMs':15000}})
            kinds=[read()['type'] for _ in range(6)]
            send({'id':call['id'],'type':'result','payload':kinds})
            sys.stdin.buffer.read()
        """
        val client = WorkerClient("extract", listOf("python3", "-c", FRAMES + script.trimIndent()), home, solve = { null },
            extract = { request ->
                budgets += request.budgetMs
                val now = running.incrementAndGet()
                peak.accumulateAndGet(now, ::maxOf)
                if (now == WorkerClient.MAX_NESTED_EXTRACTS) full.complete(Unit)
                full.await()
                delay(50)
                running.decrementAndGet()
                LinksResponseDto(provider = "extractor")
            }, onExit = { _, _, _ -> exited.complete(Unit) })
        try {
            assertEquals(JsonArray(List(6) { JsonPrimitive("result") }), client.call(Op.LINKS, JsonNull, 20_000))
            assertEquals(WorkerClient.MAX_NESTED_EXTRACTS, peak.get())
            assertEquals(6, budgets.size)
            assertTrue(budgets.all { it != null && it in 1..15_000 }, "each is told the time it has left: $budgets")
        } finally {
            client.kill("test cleanup")
            withTimeout(5_000) { exited.await() }
            home.deleteRecursively()
        }
    }

    @Test fun `whether another extension names a host is answered at once while every extraction slot is taken`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-unclaimed-").toFile()
        val exited = CompletableDeferred<Unit>()
        val finish = CompletableDeferred<Unit>()
        val script = """
            for index in range(${WorkerClient.MAX_NESTED_EXTRACTS}): send({'id':-1-index,'type':'extract','payload':{'url':'https://host.example/%d'%index,'budgetMs':15000}})
            send({'id':-100,'type':'extract','payload':{'url':'https://nobody.example/','budgetMs':15000,'exactOnly':True}})
            first=read()
            send({'id':call['id'],'type':'result','payload':[first['id'],first.get('code')]})
            sys.stdin.buffer.read()
        """
        val client = WorkerClient("unclaimed", listOf("python3", "-c", FRAMES + script.trimIndent()), home, solve = { null },
            extract = { finish.await(); LinksResponseDto(provider = "extractor") }, claimsExactly = { "nobody" !in it },
            onExit = { _, _, _ -> exited.complete(Unit) })
        try {
            assertEquals(JsonArray(listOf(JsonPrimitive(-100), JsonPrimitive("unclaimed"))), client.call(Op.LINKS, JsonNull, 20_000))
        } finally {
            finish.complete(Unit)
            client.kill("test cleanup")
            withTimeout(5_000) { exited.await() }
            home.deleteRecursively()
        }
    }

    /** For each `links` call asks for three pages and five extractions of a site named by the payload; lists the answers it got. */
    private val asking = """
        answers=[]
        while True:
            if call['type']=='links':
                site='https://%s.example/'%call['payload']
                base=call['id']*100
                for index in range(3): send({'id':-base-index,'type':'resolve_media','payload':{'url':site,'intercept':{'pattern':'x'}}})
                for index in range(3,8): send({'id':-base-index,'type':'extract','payload':{'url':site}})
                send({'id':call['id'],'type':'event','payload':'asked'})
            elif call['id']<0: answers.append(call.get('code') or call['type'])
            elif call['type']=='details': send({'id':call['id'],'type':'result','payload':answers})
            call=read()
    """

    @Test fun `leaving the only call cancels its pages and extractions, and the next call's start at once`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-withdraw-").toFile()
        val exited = CompletableDeferred<Unit>()
        val pages = CopyOnWriteArrayList<String>()
        val extractions = CopyOnWriteArrayList<String>()
        val cancelled = AtomicInteger()
        val asked = CompletableDeferred<Unit>()
        suspend fun <T> hold(url: String, answer: T): T {
            if ("first" in url) try { awaitCancellation() } finally { cancelled.incrementAndGet() }
            return answer
        }
        val client = WorkerClient("withdraw", listOf("python3", "-c", FRAMES + asking.trimIndent()), home, solve = { null },
            resolveMedia = { pages += it.url; hold(it.url, null) },
            extract = { extractions += it.url; hold(it.url, LinksResponseDto(provider = "extractor")) },
            onExit = { _, _, _ -> exited.complete(Unit) })
        try {
            val first = async(kotlinx.coroutines.Dispatchers.IO) { client.call(Op.LINKS, JsonPrimitive("first"), 60_000) { asked.complete(Unit) } }
            withTimeout(10_000) { asked.await(); while (pages.size < WorkerClient.MAX_MEDIA || extractions.size < WorkerClient.MAX_NESTED_EXTRACTS) delay(10) }
            first.cancelAndJoin()
            withTimeout(5_000) { while (cancelled.get() < WorkerClient.MAX_MEDIA + WorkerClient.MAX_NESTED_EXTRACTS) delay(10) }
            withTimeout(5_000) {
                while (client.call(Op.DETAILS, JsonNull, 5_000) != JsonArray(List(8) { JsonPrimitive("no_live_call") })) delay(20)
            }
            assertEquals(WorkerClient.MAX_MEDIA to WorkerClient.MAX_NESTED_EXTRACTS, pages.size to extractions.size,
                "the ones still waiting for a slot never start")

            val second = async(kotlinx.coroutines.Dispatchers.IO) { client.call(Op.LINKS, JsonPrimitive("second"), 60_000) }
            withTimeout(5_000) { while (pages.count { "second" in it } < 3 || extractions.count { "second" in it } < 5) delay(10) }
            second.cancelAndJoin()
        } finally {
            client.kill("test cleanup")
            withTimeout(5_000) { exited.await() }
            home.deleteRecursively()
        }
    }

    @Test fun `a call that runs out of time takes what it asked for with it`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-deadline-").toFile()
        val exited = CompletableDeferred<Unit>()
        val withdrawnWhileAlive = CompletableDeferred<Boolean>()
        lateinit var client: WorkerClient
        client = WorkerClient("deadline", listOf("python3", "-c", FRAMES + asking.trimIndent()), home, solve = { null },
            resolveMedia = { try { awaitCancellation() } finally { withdrawnWhileAlive.complete(client.alive) } },
            onExit = { _, _, _ -> exited.complete(Unit) })
        try {
            assertEquals(WorkerFailure.Kind.TIMEOUT, assertFailsWith<WorkerFailure> { client.call(Op.LINKS, JsonPrimitive("slow"), 2_600) }.kind)
            assertTrue(withTimeout(5_000) { withdrawnWhileAlive.await() }, "before the worker is ended for ignoring its cancellation")
        } finally {
            client.kill("test cleanup")
            withTimeout(5_000) { exited.await() }
            home.deleteRecursively()
        }
    }

    @Test fun `an endless line on stderr is skipped, not held`() = runBlocking<Unit> {
        val home = Files.createTempDirectory("worker-endless-").toFile()
        val exited = CompletableDeferred<WorkerClient>()
        val client = WorkerClient("endless", listOf("/bin/sh", "-c", "head -c 300000000 /dev/zero | tr '\\0' a >&2; echo >&2; echo tail >&2"), home,
            solve = { null }, onExit = { client, _, _ -> exited.complete(client) })
        try {
            val lines = withTimeout(60_000) { exited.await() }.recentStderr()
            assertEquals("tail", lines.last())
            assertEquals(2, lines.size)
            assertTrue(lines.first().length in 1..300)
        } finally {
            client.kill("test cleanup")
            home.deleteRecursively()
        }
    }

    @Test fun `lines are cut to the limit wherever the reader's own buffer ends`() {
        fun lines(text: String, chunk: Int): List<String> {
            // Hands out at most [chunk] characters at a time, as a pipe does.
            val source = object : java.io.StringReader(text) {
                override fun read(buffer: CharArray): Int = super.read(buffer, 0, minOf(chunk, buffer.size))
            }
            val bounded = BoundedLines(source, 10)
            return generateSequence { bounded.next() }.toList()
        }
        val text = "short\r\n\n" + "a".repeat(10) + "\n" + "b".repeat(25) + "\nlast"
        for (chunk in listOf(1, 3, 7, 10, 1_000)) {
            assertEquals(listOf("short", "", "a".repeat(10), "b".repeat(10), "last"), lines(text, chunk), "$chunk at a time")
        }
        val long = "c".repeat(20_000)
        assertEquals(listOf("c".repeat(10), "d"), lines("$long\nd\n", 50_000), "past the buffer's size, and no line after the last break")
        assertEquals(emptyList(), lines("", 5))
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

    private companion object {
        /** A worker's side of the protocol, with the engine's first frame read into `call`. */
        val FRAMES = """
            import json,struct,sys,time
            def read():
                if len(sys.stdin.buffer.read(4))<4: sys.exit(0)
                return json.loads(sys.stdin.buffer.read(struct.unpack('>i',sys.stdin.buffer.read(4))[0]))
            def send(frame):
                data=json.dumps(dict(frame,protocolVersion=2)).encode()
                sys.stdout.buffer.write(b'\xfe\xc53F'+struct.pack('>i',len(data))+data)
                sys.stdout.buffer.flush()
            call=read()

        """.trimIndent()
    }
}
