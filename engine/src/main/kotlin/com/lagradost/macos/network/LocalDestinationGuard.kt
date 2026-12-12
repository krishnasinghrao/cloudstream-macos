package com.lagradost.macos.network

import com.lagradost.macos.RepositoryTransport
import okhttp3.Interceptor
import okhttp3.Response
import java.io.IOException
import java.net.InetAddress
import java.net.Proxy

/** A provider request that would have connected to this Mac or the local network. Never retried. */
class LocalDestinationRefused(host: String) : IOException("Refused a connection to a local address for $host")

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
        return if (loopbackForTests) { address -> address.isLoopbackAddress || RepositoryTransport.isPublicAddress(address) }
        else RepositoryTransport::isPublicAddress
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
