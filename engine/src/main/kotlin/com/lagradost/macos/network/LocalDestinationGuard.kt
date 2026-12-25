package com.lagradost.macos.network

import com.lagradost.macos.RepositoryTransport
import okhttp3.Interceptor
import okhttp3.Response
import java.io.IOException
import java.net.InetAddress
import java.net.NetworkInterface
import java.net.Proxy

/** A provider request that would have connected to this Mac or the local network. Never retried. */
class LocalDestinationRefused(host: String) : IOException("Refused a connection to a local address for $host")

/**
 * This Mac's own addresses and the network it is on. With IPv6 (and on some
 * campus and provider networks with IPv4) they are ordinary public addresses,
 * so the address alone doesn't show that a connection would stay local, past
 * the router's firewall.
 */
internal object LocalNetwork {
    /** An address of one of this Mac's interfaces and the length of its network prefix. */
    internal data class Assigned(val address: InetAddress, val prefix: Int)

    private class Snapshot(val source: () -> List<Assigned>, val takenAt: Long, val assigned: List<Assigned>)

    private const val CACHE_NS = 5_000_000_000L
    private const val MIN_IPV6_PREFIX = 64
    private const val MIN_IPV4_PREFIX = 24

    /** Tests replace it. */
    @Volatile
    internal var interfaces: () -> List<Assigned> = ::systemInterfaces

    @Volatile
    private var snapshot: Snapshot? = null

    /** What extensions, relayed media and the engine's provider clients may connect to. */
    fun allows(address: InetAddress): Boolean =
        RepositoryTransport.isPublicAddress(address) && !isOnThisNetwork(address)

    /**
     * True for an address of this Mac or of a neighbour on its network. A
     * public IPv4 prefix wider than /24 is a provider's or campus range that
     * also holds ordinary servers: only the Mac's own address counts there.
     * A NAT64 address reaches the IPv4 address in it, so that one counts too.
     */
    fun isOnThisNetwork(address: InetAddress): Boolean =
        isAssignedNearby(address) || RepositoryTransport.translatedIPv4(address)?.let(::isAssignedNearby) == true

    private fun isAssignedNearby(address: InetAddress): Boolean {
        val target = address.address
        return assigned().any { own ->
            val bytes = own.address.address
            val shortest = if (bytes.size == 4) MIN_IPV4_PREFIX else MIN_IPV6_PREFIX
            bytes.size == target.size &&
                (bytes.contentEquals(target) || own.prefix >= shortest && samePrefix(bytes, target, own.prefix))
        }
    }

    private fun samePrefix(first: ByteArray, second: ByteArray, prefix: Int): Boolean =
        (0 until prefix.coerceAtMost(first.size * 8)).all { bit ->
            val mask = 0x80 shr (bit % 8)
            (first[bit / 8].toInt() xor second[bit / 8].toInt()) and mask == 0
        }

    /** Every connection asks, so the list is kept for a few seconds; a failed read keeps the last one. */
    private fun assigned(): List<Assigned> {
        val source = interfaces
        val known = snapshot?.takeIf { it.source === source }
        val now = System.nanoTime()
        if (known != null && now - known.takenAt < CACHE_NS) return known.assigned
        val assigned = try { source() } catch (_: Exception) { known?.assigned.orEmpty() }
        snapshot = Snapshot(source, now, assigned)
        return assigned
    }

    private fun systemInterfaces(): List<Assigned> =
        NetworkInterface.getNetworkInterfaces().toList().filter { it.isUp && !it.isLoopback }.flatMap { network ->
            // The far end of a VPN is a whole network of its own, not the one this Mac is on.
            val pointToPoint = network.isPointToPoint
            network.interfaceAddresses.map { own ->
                Assigned(own.address, if (pointToPoint) own.address.address.size * 8 else own.networkPrefixLength.toInt())
            }
        }
}

/**
 * Network interceptor on the provider clients: a direct connection to this
 * Mac or the local network is refused once the address is known, on every
 * hop of a redirect. Extensions run in sandboxed workers whose egress proxy
 * already checks addresses; this covers what the engine runs itself, such
 * as an extractor started by `/extract` (F-006).
 *
 * Through a proxy (the worker's egress proxy, or a system proxy the user
 * set) the target is resolved by the proxy, which applies its own rules.
 */
object LocalDestinationGuard : Interceptor {
    /** End-to-end tests run their origins on loopback; only whoever starts the engine can set these. */
    @Volatile
    internal var allowed: (InetAddress) -> Boolean = defaultPolicy()

    internal fun defaultPolicy(): (InetAddress) -> Boolean {
        val loopbackForTests = listOf("cs.test.relayAllowsLoopback", "cs.test.providerAllowsLoopback")
            .any { System.getProperty(it) == "true" }
        return if (loopbackForTests) { address -> address.isLoopbackAddress || LocalNetwork.allows(address) }
        else LocalNetwork::allows
    }

    override fun intercept(chain: Interceptor.Chain): Response {
        val route = chain.connection()?.route()
        if (route != null && route.proxy.type() == Proxy.Type.DIRECT) {
            val address = route.socketAddress.address
            if (address != null && !allowed(address)) throw LocalDestinationRefused(chain.request().url.host)
        }
        return chain.proceed(chain.request())
    }
}
