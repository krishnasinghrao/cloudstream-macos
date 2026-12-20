package com.lagradost.macos

import com.lagradost.macos.worker.Op
import com.lagradost.macos.worker.WorkerEgressProxy
import com.lagradost.macos.worker.WorkerWarmth
import io.ktor.server.netty.NettyApplicationEngine
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/** Settings that decide how long the user waits on the engine's network paths. */
class EngineResponsivenessTest {
    @Test fun `the engine server keeps a paused reader's response open for minutes`() {
        val config = NettyApplicationEngine.Configuration()
        assertEquals(10, config.responseWriteTimeoutSeconds, "Netty's default, which cut relayed streams 10 s into a pause")
        EngineServerConfig.apply(config)
        assertTrue(config.responseWriteTimeoutSeconds >= 300)
        assertEquals(250, config.shutdownGracePeriod)
        assertEquals(1_500, config.shutdownTimeout)
    }

    @Test fun `the egress proxy waits briefly on an address with another one after it`() {
        assertEquals(listOf(15_000), WorkerEgressProxy.connectTimeouts(1))
        assertEquals(listOf(3_000, 3_000, 15_000), WorkerEgressProxy.connectTimeouts(3))
        assertEquals(emptyList(), WorkerEgressProxy.connectTimeouts(0))
    }

    @AfterTest fun after() = WorkerWarmth.resetForTest()

    @Test fun `extensions rank by plays first, library titles and recency, and fade over a week`() {
        var clock = 1_000_000_000_000L
        WorkerWarmth.now = { clock }
        repeat(2) { WorkerWarmth.recordUse("player", Op.LINKS) }
        repeat(8) { WorkerWarmth.recordUse("searched", Op.SEARCH) }
        WorkerWarmth.recordUse("searched", Op.VERIFY)
        clock += 2 * 60 * 60_000L // past the recent bonus
        val played = WorkerWarmth.score("player", listOf("PlayerProvider"))
        val searched = WorkerWarmth.score("searched", listOf("SearchProvider"))
        assertTrue(played > searched, "two plays outweigh eight searches ($played vs $searched)")
        assertTrue(played >= WorkerWarmth.MIN_WARM_SCORE && searched < WorkerWarmth.MIN_WARM_SCORE)

        WorkerWarmth.libraryTitles = mapOf("LibraryProvider" to 40)
        assertTrue(WorkerWarmth.score("unused", listOf("LibraryProvider")) > played, "40 library titles rank an unused extension first")
        assertEquals(0.0, WorkerWarmth.score("unused", listOf("OtherProvider")))

        val before = WorkerWarmth.score("player", emptyList())
        clock += WorkerWarmth.HALF_LIFE_MS
        assertEquals(before / 2, WorkerWarmth.score("player", emptyList()), 1e-9)
        WorkerWarmth.recordUse("player", Op.LINKS)
        assertTrue(WorkerWarmth.score("player", emptyList()) > before, "a fresh play adds its points and the recent bonus")
    }

    @Test fun `how many extensions stay running follows the Mac's memory and leaves room in the pool`() {
        val gib = 1024L * 1024 * 1024
        assertEquals(2, WorkerWarmth.keepWarmCount(8 * gib, maxRunning = 4))
        assertEquals(3, WorkerWarmth.keepWarmCount(16 * gib, maxRunning = 6))
        assertEquals(5, WorkerWarmth.keepWarmCount(32 * gib, maxRunning = 8))
        assertEquals(1, WorkerWarmth.keepWarmCount(32 * gib, maxRunning = 2))
    }

    @Test fun `saved use adds to use recorded before it was read, and a removed extension is forgotten`() {
        val file = java.io.File(CloudDirs.stateDir, "worker-usage.json")
        try {
            CloudDirs.stateDir.mkdirs()
            val clock = 1_000_000_000_000L
            WorkerWarmth.now = { clock }
            WorkerWarmth.recordUse("kept", Op.LINKS)
            WorkerWarmth.recordUse("gone", Op.LINKS)
            WorkerWarmth.save()
            // A new engine: the app asks for a page before the saved use is read.
            WorkerWarmth.resetForTest()
            WorkerWarmth.now = { clock }
            WorkerWarmth.recordUse("kept", Op.DETAILS)
            WorkerWarmth.load()
            val later = clock + 2 * WorkerWarmth.RECENT_MS
            assertEquals(4.0 * Math.pow(0.5, (later - clock).toDouble() / WorkerWarmth.HALF_LIFE_MS),
                WorkerWarmth.score("kept", emptyList(), later), 1e-9, "the play before and the page since both count")
            WorkerWarmth.forget("gone")
            assertEquals(0.0, WorkerWarmth.score("gone", emptyList(), later), "an uninstalled extension keeps no score")
        } finally {
            file.delete()
        }
    }
}
