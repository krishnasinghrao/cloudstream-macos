package com.lagradost.macos

import com.lagradost.cloudstream3.APIHolder
import com.lagradost.cloudstream3.MainAPI
import com.lagradost.cloudstream3.TvType
import com.lagradost.cloudstream3.plugins.BasePlugin
import java.lang.management.ManagementFactory
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread
import kotlin.test.*

/**
 * ENG-06: publish/detach take the provider list's lock and then the API-map
 * lock; a lookup for a name that is not mapped must never take them in the
 * opposite order, or an install, update or worker start deadlocks against it.
 */
class ProviderRegistryLockTest {
    private val id = "6".repeat(64)

    private class Fixture(owner: String) : MainAPI() {
        override var name = "LockFixture"
        override var mainUrl = "https://$owner.invalid"
        override val supportedTypes = setOf(TvType.Movie)
        init { sourcePlugin = owner }
    }

    private fun generation(n: Int) = PluginBridge.LoadedPlugin(id, "gen-$n", "0".repeat(64), null,
        object : BasePlugin() {}, listOf(Fixture(id)), emptyList(), emptyList(), emptyList())

    @Test fun `lookups of unmapped names never deadlock against publish and detach`() {
        val stop = AtomicBoolean(false)
        val failure = AtomicReference<Throwable?>()
        // Daemon threads: a deadlock fails the test instead of hanging the JVM.
        val lookups = (1..4).map { worker ->
            thread(name = "lookup-$worker", isDaemon = true) {
                var n = 0
                try {
                    while (!stop.get()) APIHolder.getApiFromNameNull("unmapped-$worker-${n++ % 100}")
                } catch (error: Throwable) { failure.compareAndSet(null, error) }
            }
        }
        val publisher = thread(name = "publisher", isDaemon = true) {
            try {
                repeat(2_000) { n ->
                    PluginBridge.publish(generation(n))
                    PluginBridge.detach(id)
                }
            } catch (error: Throwable) { failure.compareAndSet(null, error) }
        }
        publisher.join(30_000)
        stop.set(true)
        lookups.forEach { it.join(5_000) }
        // No cleanup after a deadlock: the registry's locks stay held, so it would hang too.
        val deadlocked = ManagementFactory.getThreadMXBean().findDeadlockedThreads()
            ?.let { ids -> ManagementFactory.getThreadMXBean().getThreadInfo(ids).map { it.threadName } }
        assertNull(deadlocked, "deadlocked threads")
        assertFalse(publisher.isAlive, "publish/detach did not finish")
        assertTrue(lookups.none { it.isAlive }, "a lookup did not finish")
        failure.get()?.let { throw it }
        try {
            // Still correct after the race: a published provider is found by name.
            PluginBridge.publish(generation(-1))
            assertEquals("LockFixture", APIHolder.getApiFromNameNull("LockFixture")?.name)
        } finally {
            PluginBridge.detach(id)
        }
    }
}
