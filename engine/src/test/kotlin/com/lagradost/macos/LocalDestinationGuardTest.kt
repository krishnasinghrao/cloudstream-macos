package com.lagradost.macos

import com.lagradost.cloudstream3.app
import com.lagradost.macos.DaemonState.NetworkSettings
import com.lagradost.macos.network.LocalDestinationGuard
import com.lagradost.macos.network.LocalDestinationRefused
import com.lagradost.macos.network.LocalNetwork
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
    private val savedInterfaces = LocalNetwork.interfaces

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
        LocalNetwork.interfaces = savedInterfaces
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

    private fun onNetwork(vararg assigned: Pair<String, Int>) {
        val list = assigned.map { (address, prefix) -> LocalNetwork.Assigned(InetAddress.getByName(address), prefix) }
        LocalNetwork.interfaces = { list }
    }

    private fun allows(address: String) = LocalNetwork.allows(InetAddress.getByName(address))

    @Test
    fun `public addresses of this Mac and its own network are refused`() {
        onNetwork("2405:201:abcd:1::10" to 64, "51.15.20.30" to 24, "fe80::1" to 64)
        assertFalse(allows("2405:201:abcd:1::10"), "this Mac's own IPv6 address")
        assertFalse(allows("2405:201:abcd:1:ffff::1"), "a neighbour in its /64")
        assertTrue(allows("2405:201:abcd:2::1"), "the next network")
        assertFalse(allows("51.15.20.30"), "this Mac's own IPv4 address")
        assertFalse(allows("51.15.20.1"), "a neighbour in its /24")
        assertTrue(allows("51.15.21.30"))
        assertTrue(allows("2606:4700:4700::1111"))
        assertTrue(allows("1.1.1.1"))
        for (local in listOf("10.0.0.1", "192.168.1.1", "127.0.0.1", "169.254.169.254", "fd00::1", "fe80::2")) {
            assertFalse(allows(local), local)
        }
        assertFalse(LocalDestinationGuard.defaultPolicy()(InetAddress.getByName("51.15.20.1")), "the clients' rule includes it")
    }

    @Test
    fun `an IPv4 site reached through NAT64 is judged by its IPv4 address`() {
        onNetwork("51.15.20.30" to 24, "2405:201:abcd:1::10" to 64)
        assertTrue(allows("64:ff9b::101:101"), "1.1.1.1")
        assertFalse(allows("64:ff9b::330f:141e"), "this Mac's own IPv4 address")
        assertFalse(allows("64:ff9b::330f:1401"), "a neighbour in its /24")
        assertTrue(allows("64:ff9b::330f:151e"), "51.15.21.30, the next network")
        assertFalse(allows("64:ff9b::c0a8:101"), "192.168.1.1")
        assertFalse(LocalDestinationGuard.defaultPolicy()(InetAddress.getByName("64:ff9b::330f:1401")), "the clients' rule includes it")
    }

    @Test
    fun `a wide public prefix or a VPN refuses only this Mac's own address`() {
        onNetwork("51.15.20.30" to 16, "2405:201:abcd:1::10" to 48, "2a01:4f8::5" to 128)
        assertFalse(allows("51.15.20.30"))
        assertTrue(allows("51.15.21.30"), "an ordinary server in the provider's range")
        assertFalse(allows("2405:201:abcd:1::10"))
        assertTrue(allows("2405:201:abcd:1::11"))
        assertFalse(allows("2a01:4f8::5"))
        assertTrue(allows("2a01:4f8::6"))
    }

    @Test
    fun `a failed read of the interfaces refuses nothing public and keeps private ranges refused`() {
        LocalNetwork.interfaces = { throw java.net.SocketException("fixture") }
        assertTrue(allows("1.1.1.1"))
        assertFalse(allows("192.168.1.1"))
    }
}
