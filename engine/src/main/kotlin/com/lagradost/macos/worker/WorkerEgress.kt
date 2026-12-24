package com.lagradost.macos.worker

import java.io.IOException
import java.net.Authenticator
import java.net.InetSocketAddress
import java.net.PasswordAuthentication
import java.net.Proxy
import java.net.ProxySelector
import java.net.SocketAddress
import java.net.URI

/**
 * Worker side of [WorkerEgressProxy]: every connection the extension makes
 * through the JDK (OkHttp, URLConnection, plain sockets) is sent to the
 * engine's egress proxy, with the credential issued to this process. The sandbox
 * allows no other destination, so anything that bypasses this (NIO channels,
 * an extension's own Authenticator) fails closed instead of reaching the
 * network directly.
 */
internal object WorkerEgress {
    @Volatile var installed: EgressSettings? = null
        private set

    fun install(settings: EgressSettings) {
        val proxy = Proxy(Proxy.Type.SOCKS, InetSocketAddress(settings.host, settings.port))
        ProxySelector.setDefault(Selector(proxy))
        Authenticator.setDefault(object : Authenticator() {
            override fun getPasswordAuthentication(): PasswordAuthentication? =
                if (requestingProtocol == "SOCKS5" && requestingPort == settings.port && requestingHost == settings.host)
                    PasswordAuthentication(settings.username, settings.password.toCharArray()) else null
        })
        installed = settings
    }

    /** Connections the proxy refused because their name didn't resolve, since this worker started (ENG-05). */
    val unresolved = java.util.concurrent.atomic.AtomicLong()

    /** Sends every connection to [proxy]. OkHttp and URLConnection report each failed connect here. */
    internal class Selector(private val proxy: Proxy) : ProxySelector() {
        override fun select(uri: URI?): List<Proxy> = listOf(proxy)
        override fun connectFailed(uri: URI?, address: SocketAddress?, failure: IOException?) {
            if (isUnresolved(failure)) unresolved.incrementAndGet()
        }
    }

    /**
     * The JDK's SOCKS client reports the proxy's "host unreachable" reply,
     * which [WorkerEgressProxy] sends only for a name that didn't resolve,
     * with this message.
     */
    internal fun isUnresolved(failure: Throwable?): Boolean =
        failure is java.net.SocketException && failure.message == "SOCKS: Host unreachable"
}

/** Whether a name failed to resolve since this watch began: one per worker call (ENG-05). */
internal class EgressWatch {
    private val start = WorkerEgress.unresolved.get()
    val unresolved: Boolean get() = WorkerEgress.unresolved.get() != start
}
