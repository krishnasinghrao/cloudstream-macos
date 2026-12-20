package com.lagradost.macos

import com.lagradost.macos.worker.WorkerEgressProxy
import io.ktor.server.netty.NettyApplicationEngine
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
}
