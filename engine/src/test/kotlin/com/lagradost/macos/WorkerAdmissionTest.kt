package com.lagradost.macos

import com.lagradost.macos.worker.*
import kotlinx.coroutines.*
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.builtins.serializer
import java.io.File
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.*

/** Real child processes hold initialization/shutdown behind filesystem gates. */
class WorkerAdmissionTest {
    private lateinit var root: File
    private lateinit var script: File
    private val owned = mutableListOf<WorkerHandle>()

    @BeforeTest fun before() {
        WorkerPool.resetForTest()
        ExtensionTestSupport.resetHome()
        ExtensionTestSupport.allowUnsandboxedWorkers()
        root = Files.createTempDirectory("worker-admission-").toFile()
        script = File(root, "worker.py").apply { writeText(PYTHON_WORKER) }
    }

    @AfterTest fun after() {
        owned.forEach { it.retire() }
        WorkerPool.resetForTest() // Waits for confirmed exit before deleting homes.
        root.deleteRecursively()
        ExtensionTestSupport.resetHome()
    }

    private fun home(index: Int) = File(root, "home-$index").apply { mkdirs() }

    private fun handle(index: Int, mode: String = "normal", timeout: Long = WorkerHandle.INIT_TIMEOUT_MS,
                       prepare: (() -> File)? = null,
                       command: ((File, File) -> List<String>)? = null,
                       initTimeout: Long = WorkerHandle.INIT_TIMEOUT_MS,
                       providers: List<String> = emptyList()): WorkerHandle {
        val directory = home(index)
        val record = DaemonState.InstalledExtension(index.toString().padStart(64, '0'), "https://fixture.invalid/repo",
            "fixture-$index", "a".repeat(64), "generation-$index", "b".repeat(64), 1,
            RepositoryService.SitePlugin(name = "fixture-$index"),
            providerDescriptors = providers.map { ProviderDescriptor(it, "https://example.com") })
        return WorkerHandle(record, script, WorkerLauncher(sandboxed = false), false, timeout,
            prepare ?: { directory }, command ?: { _, _ -> listOf("/usr/bin/python3", script.path, directory.path, mode) }, initTimeout)
            .also { owned += it }
    }

    private suspend fun until(predicate: () -> Boolean) = withTimeout(5_000) {
        while (!predicate()) delay(10)
    }

    private fun allow(index: Int) = File(home(index), "allow-init").writeText("ready")
    private fun pid(index: Int): Long? = File(home(index), "pid").takeIf { it.isFile }?.readText()?.toLongOrNull()
    private fun alive(index: Int) = pid(index)?.let { ProcessHandle.of(it).map { process -> process.isAlive }.orElse(false) } == true

    @Test fun `concurrent cold starts reserve base and overflow, and excess starts wait for a free worker`() = runBlocking<Unit> {
        WorkerPool.maxRunning = 1
        val handles = (1..10).map { handle(it) }
        val starts = handles.map { async { runCatching { it.ensure() } } }
        until { (1..10).count { alive(it) } == 5 }
        delay(200)
        assertEquals(5, WorkerPool.reservedCount(), "One base slot plus four overflow slots, including startup")
        assertEquals(5, WorkerPool.runningCount(), "Processes in init already consume capacity")
        assertEquals(0, starts.count { it.isCompleted }, "Excess starts wait instead of being refused")
        (1..10).forEach(::allow)
        val results = withTimeout(20_000) { starts.awaitAll() }
        assertTrue(results.all { it.isSuccess }, "Each waiting start takes an idle worker's place")
        assertTrue((1..10).count { alive(it) } <= 5)
    }

    @Test fun `a start is refused only after waiting while every worker stays busy`() = runBlocking<Unit> {
        WorkerPool.maxRunning = 1
        WorkerPool.capacityWaitMs = 300
        val starts = (1..6).map { handle(it) }.map { async { runCatching { it.ensure() } } }
        until { starts.count { it.isCompleted } == 1 }
        val refused = starts.single { it.isCompleted }.await().exceptionOrNull()
        assertIs<WorkerCapacityException>(refused)
        assertEquals(5, WorkerPool.reservedCount())
        (1..6).forEach(::allow)
        starts.awaitAll()
    }

    @Test fun `nested extraction at full capacity is refused at once instead of waiting`() = runBlocking<Unit> {
        WorkerPool.maxRunning = 1
        WorkerPool.capacityWaitMs = 20_000
        val busy = (1..5).map { handle(it) }.map { async { runCatching { it.ensure() } } }
        until { WorkerPool.reservedCount() == 5 }
        val nested = handle(6)
        val started = System.nanoTime()
        val refused = runCatching { nested.call("gated-call", JsonNull, Boolean.serializer(), 5_000, waitForCapacity = false) }
        val elapsedMs = (System.nanoTime() - started) / 1_000_000
        assertIs<WorkerCapacityException>(refused.exceptionOrNull())
        assertTrue(elapsedMs < 2_000, "A nested caller must not wait on its own busy capacity (took ${elapsedMs}ms)")
        assertEquals(0, nested.awaitingOrActiveCalls)
        (1..5).forEach(::allow)
        busy.awaitAll()
    }

    @Test fun `a top-level start waits for capacity and is admitted when a slot is released`() = runBlocking<Unit> {
        WorkerPool.maxRunning = 1
        WorkerPool.capacityWaitMs = 20_000
        val handles = (1..5).map { handle(it) }
        val busy = handles.map { async { runCatching { it.ensure() } } }
        until { WorkerPool.reservedCount() == 5 }
        allow(6)
        val waiting = async { runCatching { handle(6).ensure() } }
        delay(300)
        assertFalse(waiting.isCompleted, "A top-level start waits rather than being refused")
        handles.first().retire()
        val admitted = withTimeout(10_000) { waiting.await() }
        assertTrue(admitted.isSuccess, "The waiting start takes the released slot: ${admitted.exceptionOrNull()}")
        (2..5).forEach(::allow)
        busy.awaitAll()
    }

    @Test fun `an extension that runs out of memory while loading is started again with more, also after a restart`() = runBlocking<Unit> {
        val heaps = CopyOnWriteArrayList<Int?>()
        lateinit var hungry: WorkerHandle
        hungry = handle(1, command = { _, _ ->
            val heap = WorkerPool.heapFor(hungry.record.id, hungry.record.artifactHash).also { heaps += it }
            // The JVM exits with status 3 when it runs out (-XX:+ExitOnOutOfMemoryError), with INIT unanswered.
            if (heap == null || heaps.size > 2) listOf("/bin/sh", "-c", "sleep 0.2; exit 3")
            else listOf("/usr/bin/python3", script.path, home(1).path, "normal")
        })
        allow(1)
        withTimeout(10_000) { hungry.ensure() }
        assertEquals(listOf(null, WorkerLauncher.RAISED_HEAP_MB), heaps.toList(), "one try with the default, one with more")
        hungry.stop()
        until { WorkerPool.reservedCount() == 0 }

        // With the raised cap a further shortage is the extension's own failure: no third try.
        val failure = assertFailsWith<WorkerFailure> { withTimeout(10_000) { hungry.ensure() } }
        assertEquals(WorkerFailure.OUT_OF_MEMORY, failure.code)
        assertEquals(3, heaps.size)

        // Remembered for this version only, and until the extension is removed.
        WorkerPool.forgetRaisedHeapsInMemory()
        assertEquals(WorkerLauncher.RAISED_HEAP_MB, WorkerPool.heapFor(hungry.record.id, hungry.record.artifactHash))
        assertNull(WorkerPool.heapFor(hungry.record.id, "c".repeat(64)), "an update starts with the default")
        WorkerPool.forgetRaisedHeapsInMemory()
        WorkerPool.forgetRaisedHeaps(emptySet())
        assertNull(WorkerPool.heapFor(hungry.record.id, hungry.record.artifactHash))
    }

    @Test fun `the running cap and overflow follow the Mac's memory`() {
        val gib = 1024L * 1024 * 1024
        assertEquals(4 to 2, WorkerPool.limitsFor(8 * gib), "an 8 GB Mac")
        assertEquals(6 to 3, WorkerPool.limitsFor(16 * gib), "a 16 GB Mac")
        assertEquals(6 to 3, WorkerPool.limitsFor(18 * gib), "an 18 GB Mac")
        assertEquals(8 to 4, WorkerPool.limitsFor(24 * gib), "a 24 GB Mac")
        assertEquals(8 to 4, WorkerPool.limitsFor(64 * gib))
        assertEquals(8 to 4, WorkerPool.limitsFor(null), "unknown memory keeps the old limits")
    }

    @Test fun `a smaller overflow refuses sooner when every worker is busy`() = runBlocking<Unit> {
        WorkerPool.maxRunning = 1
        WorkerPool.overflow = 1
        WorkerPool.capacityWaitMs = 0
        val handles = (1..2).map { handle(it) }
        val busy = handles.map { async { runCatching { it.ensure() } } }
        until { WorkerPool.reservedCount() == 2 }
        val refused = runCatching { handle(3).ensure() }
        assertIs<WorkerCapacityException>(refused.exceptionOrNull(), "1 running plus 1 overflow are full")
        (1..2).forEach(::allow)
        busy.awaitAll()
    }

    @Test fun `an idle worker grown past its memory budget is recycled, a busy one never`() = runBlocking<Unit> {
        allow(1); allow(2)
        val idle = handle(1)
        val busy = handle(2)
        idle.ensure()
        val call = async { busy.call("gated-call", JsonNull, Boolean.serializer(), 10_000) }
        until { File(home(2), "call-active").isFile }
        WorkerPool.maxIdleResidentBytes = 1024
        WorkerPool.processUsage = { pids -> pids.associateWith { WorkerPool.ProcessUsage(10L * 1024 * 1024 * 1024) } } // Every worker "uses" 10 GB.
        WorkerPool.reapIdle(inThreeMinutes()) // past the grace after its last call
        until { !alive(1) }
        assertTrue(alive(2), "a worker with a call in progress is never recycled")
        File(home(2), "allow-call").writeText("ready")
        assertTrue(call.await())
        // The recycled worker starts again on its next use.
        WorkerPool.processUsage = { pids -> pids.associateWith { WorkerPool.ProcessUsage(1L) } }
        idle.ensure()
        until { alive(1) }
    }

    private fun mb(n: Long) = n * 1024 * 1024
    private fun inThreeMinutes() = System.currentTimeMillis() + 3 * 60_000

    @Test fun `an idle worker under 512 MB is kept, and none is recycled within two minutes of its last call`() = runBlocking<Unit> {
        allow(1)
        val worker = handle(1)
        worker.ensure()
        WorkerPool.processUsage = { pids -> pids.associateWith { WorkerPool.ProcessUsage(mb(400)) } } // what a JVM worker holds once it has done some work
        assertEquals(emptyList(), WorkerPool.reapIdle(inThreeMinutes()), "400 MB is under the threshold")
        WorkerPool.processUsage = { pids -> pids.associateWith { WorkerPool.ProcessUsage(mb(600)) } }
        assertEquals(emptyList(), WorkerPool.reapIdle(System.currentTimeMillis() + 60_000), "over it, but used a minute ago")
        assertEquals(listOf(worker.installationId), WorkerPool.reapIdle(inThreeMinutes()), "over it and unused for two minutes")
        until { !alive(1) }
    }

    @Test fun `a pinned worker is never idle-stopped, recycled or evicted, and unpinning restores reaping`() = runBlocking<Unit> {
        WorkerPool.maxRunning = 1
        allow(1); allow(2)
        val playback = handle(1)
        playback.ensure()
        val pin = assertNotNull(WorkerPool.pin(playback))
        WorkerPool.processUsage = { pids -> pids.associateWith { WorkerPool.ProcessUsage(mb(10_000)) } }
        val pastIdleStop = System.currentTimeMillis() + WorkerPool.idleStopMs + 60_000
        assertEquals(emptyList(), WorkerPool.reapIdle(pastIdleStop), "pinned: neither idle-stopped nor recycled")
        handle(2).ensure() // the pool is full: another worker runs beside it instead of evicting it
        assertTrue(alive(1), "a pinned worker is not evicted")
        WorkerPool.unpin(pin)
        assertTrue(playback.installationId in WorkerPool.reapIdle(pastIdleStop), "unpinned: reaped as usual")
        until { !alive(1) }
    }

    @Test fun `the most recently used worker stays warm longer, the others stop as before`() = runBlocking<Unit> {
        WorkerPool.keepWarm = 1
        allow(1); allow(2)
        val older = handle(1)
        older.ensure()
        delay(20)
        val recent = handle(2)
        recent.ensure()
        WorkerPool.processUsage = { pids -> pids.associateWith { WorkerPool.ProcessUsage(1L) } }
        val pastIdleStop = System.currentTimeMillis() + WorkerPool.idleStopMs + 60_000
        assertEquals(listOf(older.installationId), WorkerPool.reapIdle(pastIdleStop), "only the older one stops")
        assertTrue(alive(2), "the one just used stays")
        val pastWarm = System.currentTimeMillis() + WorkerPool.warmIdleStopMs + 60_000
        assertEquals(listOf(recent.installationId), WorkerPool.reapIdle(pastWarm), "and stops after the longer wait")
        until { !alive(1) && !alive(2) }
    }

    @Test fun `nothing is kept warm while nobody uses the app, and the first call brings it back`() = runBlocking<Unit> {
        WorkerPool.keepWarm = 2
        allow(1); allow(2)
        val (asked, other) = handle(1) to handle(2)
        listOf(asked, other).forEach { it.ensure() }
        WorkerPool.processUsage = { pids -> pids.associateWith { WorkerPool.ProcessUsage(1L) } }
        val used = System.currentTimeMillis() + WorkerPool.restAfterMs - 60_000
        assertEquals(emptyList(), WorkerPool.reapIdle(used), "both are kept warm while the app is used")
        val unused = System.currentTimeMillis() + WorkerPool.restAfterMs + 60_000
        assertEquals(setOf(asked.installationId, other.installationId), WorkerPool.reapIdle(unused).toSet(), "both stop once it isn't")
        until { !alive(1) && !alive(2) }
    }

    @Test fun `an idle extension that keeps a processor busy is stopped and not started ahead until it is asked again`() = runBlocking<Unit> {
        WorkerPool.keepWarm = 2
        allow(1); allow(2)
        val (busy, quiet) = handle(1) to handle(2)
        listOf(busy, quiet).forEach { it.ensure() }
        WorkerPool.processUsage = { pids -> pids.associateWith { WorkerPool.ProcessUsage(1L) } }
        val started = inThreeMinutes()
        var minutes = 0L
        // 12 s of work in a minute, and 1 s.
        WorkerPool.processUsage = { pids -> pids.associateWith { WorkerPool.ProcessUsage(1L, minutes * if (it == busy.pid) 12_000 else 1_000) } }
        assertEquals(emptyList(), WorkerPool.reapIdle(started), "the first look has nothing to compare with")
        minutes = 1
        assertEquals(listOf(busy.installationId), WorkerPool.reapIdle(started + 60_000), "a fifth of a core for nothing")
        assertTrue(alive(2), "a second a minute is no reason")
        assertTrue(busy.restless)
        until { !alive(1) }
        assertFalse(busy in WorkerWarmth.toWarm(listOf(busy, quiet), keep = 2, running = 1, maxRunning = 8), "not started ahead")
    }

    @Test fun `processor time is read as ps prints it on a Mac and on Linux`() {
        assertEquals(12_340, WorkerPool.cpuMsOf("0:12.34"))
        assertEquals(75 * 60_000L + 5_000, WorkerPool.cpuMsOf("75:05.00"))
        assertEquals(3_723_000, WorkerPool.cpuMsOf("01:02:03"))
        assertEquals(2 * 86_400_000L + 1_000, WorkerPool.cpuMsOf("2-00:00:01"))
        assertNull(WorkerPool.cpuMsOf("-"))
    }

    @Test fun `an extension counts as in use while recently used or pinned, which holds its automatic update`() = runBlocking<Unit> {
        allow(1)
        val used = handle(1)
        used.ensure()
        val id = used.installationId
        assertTrue(WorkerPool.isInUse(id, recentMs = 15 * 60_000L), "just started and used")
        val later = System.currentTimeMillis() + 16 * 60_000L
        assertFalse(WorkerPool.isInUse(id, recentMs = 15 * 60_000L, now = later), "idle past the window")
        val pin = assertNotNull(WorkerPool.pin(used, now = later - 60_000L))
        assertTrue(WorkerPool.isInUse(id, recentMs = 15 * 60_000L, now = later), "kept for the player")
        WorkerPool.unpin(pin)
        assertFalse(WorkerPool.isInUse("not-installed", recentMs = 15 * 60_000L))
    }

    @Test fun `warming starts a worker in the background once, and never a retired one`() = runBlocking<Unit> {
        val home = handle(1)
        assertTrue(WorkerPool.warm(home), "a stopped worker is started")
        until { alive(1) }
        assertFalse(home.running, "the start runs in the background: the caller does not wait for initialization")
        allow(1)
        until { home.running }
        assertFalse(WorkerPool.warm(home), "a running worker is left as it is")
        val retired = handle(2)
        retired.retire()
        assertFalse(WorkerPool.warm(retired), "a replaced or removed extension is not started")
        delay(200)
        assertNull(pid(2))
    }

    @Test fun `pins are bounded in number and lifetime, and locking the app drops them`() = runBlocking<Unit> {
        allow(1)
        val playback = handle(1)
        playback.ensure()
        val pastIdleStop = System.currentTimeMillis() + WorkerPool.idleStopMs + 60_000
        repeat(WorkerPool.MAX_PINS) { assertNotNull(WorkerPool.pin(playback)) }
        assertNull(WorkerPool.pin(playback), "no more than ${WorkerPool.MAX_PINS}")
        val expired = System.currentTimeMillis() + WorkerPool.PIN_LIFETIME_MS + 60_000
        assertEquals(emptyList(), WorkerPool.reapIdle(pastIdleStop), "pinned")
        assertNotNull(WorkerPool.pin(playback, now = expired), "expired pins make room")
        WorkerPool.unpinAll()
        assertNotNull(WorkerPool.pin(playback))
        DaemonLock.setLocked(true)
        try {
            assertTrue(playback.installationId in WorkerPool.reapIdle(pastIdleStop), "the lock dropped the pin")
        } finally {
            DaemonLock.setLocked(false)
        }
        until { !alive(1) }
    }

    @Test fun `the real resident-size probe reads live processes in one call`() {
        WorkerPool.resetForTest()
        val child = ProcessBuilder("/bin/sleep", "30").start()
        try {
            val self = ProcessHandle.current().pid()
            val gone = ProcessBuilder("/usr/bin/true").start().also { it.waitFor() }.pid()
            val usage = WorkerPool.processUsage(listOf(self, child.pid(), gone))
            assertTrue(assertNotNull(usage[self]).cpuMs > 0, "a JVM has used a processor: $usage")
            val sizes = usage.mapValues { it.value.residentBytes }
            assertTrue(assertNotNull(sizes[self]) > 1024 * 1024, "a JVM uses more than a megabyte: $sizes")
            assertNotNull(sizes[child.pid()], "both live processes are measured by the one call")
            assertNull(sizes[gone], "an exited process is absent")
            assertEquals(emptyMap(), WorkerPool.processUsage(listOf(gone)))
            assertEquals(emptyMap(), WorkerPool.processUsage(listOf(Long.MAX_VALUE / 2)), "a PID ps can't take")
        } finally {
            child.destroyForcibly()
        }
    }

    /** One probe per reap for every idle worker, not a process per worker. */
    @Test fun `the idle reaper measures every idle worker with one probe`() = runBlocking<Unit> {
        allow(1); allow(2)
        val workers = listOf(handle(1), handle(2)).onEach { it.ensure() }
        val probes = java.util.Collections.synchronizedList(mutableListOf<List<Long>>())
        WorkerPool.processUsage = { pids -> probes += pids; pids.associateWith { WorkerPool.ProcessUsage(mb(100)) } }
        assertEquals(emptyList(), WorkerPool.reapIdle(inThreeMinutes()))
        assertEquals(1, probes.size, "one probe: $probes")
        assertEquals(workers.mapNotNull { it.pid }.toSet(), probes.single().toSet())
    }

    @Test fun `caller cancellation preserves shared startup but retirement kills it`() = runBlocking<Unit> {
        val handle = handle(1)
        val first = async { handle.ensure() }
        val second = async { handle.ensure() }
        until { alive(1) }
        val originalPid = pid(1)
        first.cancelAndJoin()
        assertEquals(1, WorkerPool.reservedCount())
        allow(1)
        val worker = second.await()
        assertEquals(originalPid, worker.pid)
        handle.retire()
        until { WorkerPool.reservedCount() == 0 }
        assertFalse(alive(1))
        assertFailsWith<IllegalStateException> { handle.ensure() }
    }

    @Test fun `failed preparation command and initialization release their reservations`() = runBlocking<Unit> {
        val preparation = handle(1, prepare = { throw java.io.IOException("prepare fixture") })
        assertFailsWith<java.io.IOException> { preparation.ensure() }
        assertEquals(0, WorkerPool.reservedCount())
        val launch = handle(2, command = { _, _ -> listOf(File(root, "absent-program").path) })
        assertFailsWith<java.io.IOException> { launch.ensure() }
        assertEquals(0, WorkerPool.reservedCount())
        allow(3)
        val invalid = handle(3, mode = "invalid-init")
        assertFailsWith<IllegalArgumentException> { invalid.ensure() }
        until { WorkerPool.reservedCount() == 0 }
        assertFalse(alive(3), "Initialized child is reaped before its slot can be reused")
    }

    @Test fun `idle eviction waits for confirmed exit rather than freeing a stopping process`() = runBlocking<Unit> {
        WorkerPool.maxRunning = 1
        allow(1)
        val old = handle(1, mode = "ignore-shutdown")
        old.ensure()
        allow(2)
        val replacement = handle(2)
        val start = async { replacement.ensure() }
        delay(200)
        assertTrue(alive(1))
        assertFalse(alive(2), "No replacement process launches while the idle victim is stopping")
        assertFalse(start.isCompleted)
        assertEquals(1, WorkerPool.reservedCount())
        withTimeout(5_000) { start.await() }
        assertFalse(alive(1))
        assertTrue(alive(2))
        assertEquals(1, WorkerPool.reservedCount())
    }

    @Test fun `active call lease prevents eviction and permits bounded routed overflow`() = runBlocking<Unit> {
        WorkerPool.maxRunning = 1
        val provider = handle(1)
        val call = async { provider.call("gated-call", JsonNull, Boolean.serializer(), 5_000) }
        until { alive(1) }
        assertEquals(1, provider.awaitingOrActiveCalls, "The caller is protected before startup publishes a client")
        allow(2)
        handle(2).ensure()
        allow(1)
        until { File(home(1), "call-active").isFile }
        assertTrue(alive(1), "A provider awaiting a nested operation must retain its process")
        assertTrue(alive(2))
        assertEquals(2, WorkerPool.reservedCount())
        File(home(1), "allow-call").writeText("ready")
        assertTrue(call.await())
        assertEquals(0, provider.awaitingOrActiveCalls)
    }

    /** A search across 13 extensions starts at most four workers at once and stays within maxRunning. */
    @Test fun `a search fan-out starts at most four workers at once and never reserves more than maxRunning`() = runBlocking<Unit> {
        WorkerPool.maxRunning = 8
        // A worker busy outside the search, as the player's provider is.
        val busy = handle(0)
        allow(0)
        val busyCall = async { busy.call("gated-call", JsonNull, Boolean.serializer(), 30_000) }
        until { File(home(0), "call-active").isFile }
        val providers = (1..13).map { index ->
            allow(index)
            RemoteProvider(handle(index), ProviderDescriptor("Fixture $index", "https://example.com"))
        }
        val maxReserved = AtomicInteger()
        val watcher = launch(Dispatchers.Default) {
            while (isActive) { maxReserved.accumulateAndGet(WorkerPool.reservedCount(), ::maxOf); delay(5) }
        }
        val searching = { (1..13).count { File(home(it), "call-active").isFile } }
        val search = async(Dispatchers.Default) { ProviderExecutor.searchAll("query", providers) }
        until { searching() >= 4 }
        delay(500)
        assertEquals(4, searching(), "four searches start their workers; the rest wait for them")
        (1..13).forEach { File(home(it), "allow-call").writeText("ready") }
        withTimeout(60_000) { search.await() }
        assertEquals(13, searching(), "every provider was searched")
        watcher.cancelAndJoin()
        assertTrue(maxReserved.get() <= 8, "reserved at most maxRunning, was ${maxReserved.get()}")
        File(home(0), "allow-call").writeText("ready")
        assertTrue(busyCall.await())
    }

    @Test fun `a fan-out asks providers with a running worker first, then the most recently used`() {
        val providers = (0..4).map { index -> object : com.lagradost.cloudstream3.MainAPI() { override var name = "p$index" } }
        val running = setOf("p3", "p1")
        val lastUsed = mapOf("p1" to 10L, "p3" to 20L, "p2" to 30L, "p4" to 5L)
        val order = ProviderExecutor.fanOutOrder(providers, running = { it.name in running }, lastUsed = { lastUsed[it.name] ?: 0L })
        assertEquals(listOf("p3", "p1", "p2", "p4", "p0"), order.map { providers[it].name })
    }

    @Test fun `startup deadline is independent and releases only after child exit`() = runBlocking<Unit> {
        val blocked = handle(1, mode = "ignore-shutdown", timeout = 400)
        assertEquals(WorkerFailure.Kind.TIMEOUT, assertFailsWith<WorkerFailure> { blocked.ensure() }.kind)
        assertEquals(1, WorkerPool.reservedCount(), "A deadline does not instantly reap the child")
        until { WorkerPool.reservedCount() == 0 }
        assertFalse(alive(1))
    }

    @Test fun `a caller is told when the start it waited on was stopped, and is not cancelled itself`() = runBlocking<Unit> {
        val handle = handle(1)
        val waiting = async { runCatching { handle.ensure() } to isActive }
        until { alive(1) }
        handle.stop()
        val (result, active) = withTimeout(5_000) { waiting.await() }
        assertEquals(WorkerFailure.Kind.CRASHED, assertIs<WorkerFailure>(result.exceptionOrNull()).kind)
        assertTrue(active, "a search across other extensions goes on")
    }

    @Test fun `an extension that hangs on every load uses up its crash budget`() = runBlocking<Unit> {
        val quarantined = CopyOnWriteArrayList<String>()
        val previous = WorkerPool.onQuarantine
        WorkerPool.onQuarantine = { id, _, _ -> quarantined += id }
        try {
            val hanging = handle(1, initTimeout = 300) // init is never allowed to finish
            repeat(WorkerPool.CRASH_BUDGET) {
                assertEquals(WorkerFailure.Kind.TIMEOUT, assertFailsWith<WorkerFailure> { hanging.ensure() }.kind)
            }
            until { quarantined.isNotEmpty() }
            assertEquals(listOf(hanging.installationId), quarantined.toList())
        } finally { WorkerPool.onQuarantine = previous }
    }

    @Test fun `crashes of the replaced version do not count against the new one`() {
        val quarantined = CopyOnWriteArrayList<Pair<String, String>>()
        val previous = WorkerPool.onQuarantine
        WorkerPool.onQuarantine = { id, generation, _ -> quarantined += id to generation }
        try {
            repeat(WorkerPool.CRASH_BUDGET - 1) { WorkerPool.recordCrash("extension", "old", "fixture") }
            WorkerPool.recordCrash("other", "old", "fixture")
            repeat(WorkerPool.CRASH_BUDGET - 1) { WorkerPool.recordCrash("extension", "new", "fixture") }
            assertEquals(emptyList(), quarantined.toList())
            WorkerPool.recordCrash("extension", "new", "fixture")
            assertEquals(listOf("extension" to "new"), quarantined.toList())
            repeat(WorkerPool.CRASH_BUDGET - 1) { WorkerPool.recordCrash("other", "old", "fixture") }
            assertEquals(listOf("extension" to "new", "other" to "old"), quarantined.toList(), "another extension's crashes are its own")
            // An update that crashes while it is tried out leaves the record of the version in use.
            repeat(WorkerPool.CRASH_BUDGET - 1) { WorkerPool.recordCrash("tried", "old", "fixture") }
            WorkerPool.recordCrash("tried", "new", "fixture")
            WorkerPool.recordCrash("tried", "old", "fixture")
            assertEquals("tried" to "old", quarantined.last())
        } finally { WorkerPool.onQuarantine = previous }
    }

    @Test fun `safe mode starts no worker`() = runBlocking<Unit> {
        DaemonRuntime.resetForTest(LaunchOptions(ExtensionPolicy(requireSandbox = false), safeMode = true))
        val launches = AtomicInteger()
        val handle = handle(1, command = { _, _ -> launches.incrementAndGet(); listOf("/usr/bin/true") })
        assertFailsWith<IllegalStateException> { handle.ensure() }
        assertEquals(0, launches.get())
        assertEquals(0, WorkerPool.reservedCount())
    }

    @Test fun `an extension starting for a call is in use, one starting ahead is not`() = runBlocking<Unit> {
        val called = handle(1)
        val call = async { called.call("gated-call", JsonNull, Boolean.serializer(), 10_000) }
        val ahead = handle(2)
        val start = async { ahead.ensure() }
        until { alive(1) && alive(2) }
        assertTrue(WorkerPool.isInUse(called.installationId, recentMs = 0))
        assertFalse(WorkerPool.isInUse(ahead.installationId, recentMs = 0))
        allow(1); allow(2)
        File(home(1), "allow-call").writeText("ready")
        assertTrue(call.await())
        start.await()
        assertFalse(WorkerPool.isInUse(called.installationId, recentMs = 0))
    }

    private fun register(index: Int, vararg names: String) = File(home(index), "providers").writeText(names.joinToString(" "))

    @Test fun `a start with other providers than known serves them and asks for them to be learned again`() = runBlocking<Unit> {
        val changed = CopyOnWriteArrayList<Triple<String, String, Set<String>>>()
        val previous = WorkerPool.onProvidersChanged
        WorkerPool.onProvidersChanged = { id, generation, registered -> changed += Triple(id, generation, registered) }
        try {
            allow(1)
            register(1, "First", "Second")
            val handle = handle(1, providers = listOf("Second", "First"))
            handle.ensure()
            assertEquals(emptyList(), changed.toList(), "the order alone is no change")

            handle.stop()
            register(1, "First", "Third")
            assertTrue(handle.ensure().alive, "it serves the providers it has")
            assertEquals(listOf("First", "Third"), handle.initResult?.providers?.map { it.name })
            assertEquals(listOf(Triple(handle.installationId, "generation-1", setOf("First", "Third"))), changed.toList())

            handle.ensure()
            assertEquals(1, changed.size, "reported once for a start")
            handle.stop()
            handle.ensure()
            assertEquals(2, changed.size, "the app still calls the old ones: the first report came to nothing")
            handle.stop()
            register(1, "First", "Second")
            handle.ensure()
            assertEquals(setOf("First", "Second"), changed[2].third, "the missing one is back")
            handle.stop()
            handle.ensure()
            assertEquals(3, changed.size, "these are the ones it was given: said once")

            // Learning them again: nothing is expected of the generation made for it.
            allow(2)
            register(2, "First")
            val relearned = handle(2)
            relearned.ensure()
            assertEquals(3, changed.size)

            // The app was given one more than it registered: a later start says that it is still missing.
            relearned.expectProviders(setOf("First", "Second"))
            relearned.stop()
            relearned.ensure()
            assertEquals(Triple(relearned.installationId, "generation-2", setOf("First")), changed.last())
        } finally { WorkerPool.onProvidersChanged = previous }
    }

    @Test fun `providers that return after a start with none are noticed`() = runBlocking<Unit> {
        val changed = AtomicInteger()
        val previous = WorkerPool.onProvidersChanged
        WorkerPool.onProvidersChanged = { _, _, _ -> changed.incrementAndGet() }
        try {
            allow(1)
            register(1)
            val handle = handle(1, providers = listOf("First"))
            handle.ensure()
            assertEquals(emptyList(), handle.initResult?.providers)
            val before = changed.get()
            handle.stop()
            register(1, "First", "Second")
            handle.ensure()
            assertEquals(before + 1, changed.get())
        } finally { WorkerPool.onProvidersChanged = previous }
    }

    @Test fun `each homepage section is reported once however often a worker sends it`() = runBlocking<Unit> {
        allow(1)
        File(home(1), "allow-call").writeText("ready")
        val shelves = CopyOnWriteArrayList<Int>()
        val home = RemoteProvider(handle(1), ProviderDescriptor("Fixture", "https://example.com")).remoteHome(1, 10_000) { shelves += it.index }
        assertEquals(1, home.page)
        assertEquals(listOf(0, 1), shelves.toList())
    }

    @Test fun `retirement during preparation never launches a process`() = runBlocking<Unit> {
        val entered = CountDownLatch(1)
        val resume = CountDownLatch(1)
        val launches = AtomicInteger()
        val delayed = handle(1, prepare = {
            entered.countDown()
            check(resume.await(5, TimeUnit.SECONDS))
            home(1)
        }, command = { _, _ -> launches.incrementAndGet(); listOf("/usr/bin/true") })
        val startup = async { runCatching { delayed.ensure() } }
        assertTrue(withContext(Dispatchers.IO) { entered.await(2, TimeUnit.SECONDS) })
        delayed.retire()
        resume.countDown()
        assertTrue(startup.await().isFailure)
        until { WorkerPool.reservedCount() == 0 }
        assertEquals(0, launches.get())
    }

    companion object {
        private val PYTHON_WORKER = """
            import json, os, struct, sys, time
            home, mode = sys.argv[1:3]
            with open(os.path.join(home, 'pid'), 'w') as file: file.write(str(os.getpid()))
            def wait(name):
                while not os.path.exists(os.path.join(home, name)): time.sleep(0.01)
            while True:
                magic = sys.stdin.buffer.read(4)
                prefix = sys.stdin.buffer.read(4)
                if len(magic) != 4 or len(prefix) != 4: break
                frame = json.loads(sys.stdin.buffer.read(struct.unpack('>I', prefix)[0]))
                op = frame['type']
                def send(kind, payload):
                    data = json.dumps({'id': frame['id'], 'type': kind, 'payload': payload, 'protocolVersion': 2}).encode()
                    sys.stdout.buffer.write(b'\xfe\xc53F' + struct.pack('>I', len(data)) + data)
                    sys.stdout.buffer.flush()
                if op == 'shutdown':
                    if mode == 'ignore-shutdown': time.sleep(60)
                    break
                if op == 'init':
                    wait('allow-init')
                    payload = {'providers': [], 'extractorCount': 0, 'jarHashes': []}
                    if mode == 'invalid-init': payload['providers'] = [{'name': '', 'mainUrl': ''}]
                    names = os.path.join(home, 'providers')
                    if os.path.exists(names):
                        with open(names) as file: payload['providers'] = [{'name': name, 'mainUrl': 'https://example.com'} for name in file.read().split()]
                else:
                    with open(os.path.join(home, 'call-active'), 'w') as file: file.write('ready')
                    wait('allow-call')
                    payload = {'results': []} if op == 'search' else True
                    if op == 'home':
                        for index in (0, 1, 0, 0, 1): send('event', {'index': index})
                        payload = {'provider': 'Fixture', 'page': 1}
                send('result', payload)
        """.trimIndent()
    }
}
