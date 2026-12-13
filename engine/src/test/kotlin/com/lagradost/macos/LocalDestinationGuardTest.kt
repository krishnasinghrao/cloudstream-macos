package com.lagradost.macos

import com.lagradost.cloudstream3.app
import com.lagradost.macos.DaemonState.NetworkSettings
import com.lagradost.macos.network.LocalDestinationGuard
import com.lagradost.macos.network.LocalDestinationRefused
import com.sun.net.httpserver.HttpServer
import okhttp3.Request
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/** F-006: what the engine fetches for an extension never reaches this Mac or the local network. */
class LocalDestinationGuardTest {
    private lateinit var server: HttpServer
    private val served = AtomicInteger()
    private val saved = LocalDestinationGuard.allowed

    @BeforeTest
    fun start() {
        NetworkSetup.apply(NetworkSettings())
        server = HttpServer.create(InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0)
        server.createContext("/hop") { exchange ->
            served.incrementAndGet()
            exchange.responseHeaders.add("Location", "/secret")
            exchange.sendResponseHeaders(302, -1)
            exchange.close()
        }
        server.createContext("/secret") { exchange ->
            served.incrementAndGet()
            exchange.sendResponseHeaders(200, 2)
            exchange.responseBody.use { it.write("ok".toByteArray()) }
        }
        server.start()
    }

    @AfterTest
    fun stop() {
        LocalDestinationGuard.allowed = saved
        server.stop(0)
    }

    private fun url(path: String) = "http://127.0.0.1:${server.address.port}$path"

    @Test
    fun `the provider client refuses a loopback address before sending anything`() {
        LocalDestinationGuard.allowed = RepositoryTransport::isPublicAddress
        assertFailsWith<LocalDestinationRefused> {
            app.baseClient.newCall(Request.Builder().url(url("/secret")).build()).execute().close()
        }
        assertEquals(0, served.get(), "no request reached the local server, and none was retried")
    }

    @Test
    fun `every hop of a redirect is checked`() {
        val checks = AtomicInteger()
        // The first hop counts as public; the redirect it answers with does not.
        LocalDestinationGuard.allowed = { checks.incrementAndGet() == 1 }
        assertFailsWith<LocalDestinationRefused> {
            app.baseClient.newCall(Request.Builder().url(url("/hop")).build()).execute().close()
        }
        assertEquals(1, served.get(), "only the first hop was sent")
    }

    @Test
    fun `the test switch allows loopback and nothing else local`() {
        LocalDestinationGuard.allowed = LocalDestinationGuard.defaultPolicy() // the test task sets the switch
        app.baseClient.newCall(Request.Builder().url(url("/secret")).build()).execute().use { assertTrue(it.isSuccessful) }
        val policy = LocalDestinationGuard.defaultPolicy()
        assertTrue(policy(InetAddress.getByName("127.0.0.1")))
        assertTrue(policy(InetAddress.getByName("::1")))
        for (local in listOf("10.0.0.1", "192.168.1.1", "169.254.169.254", "fd00::1")) {
            assertFalse(policy(InetAddress.getByName(local)), local)
        }
        assertTrue(policy(InetAddress.getByName("93.184.216.34")))
    }
}
