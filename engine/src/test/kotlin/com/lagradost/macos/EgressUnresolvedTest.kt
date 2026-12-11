package com.lagradost.macos

import com.lagradost.macos.models.OperationFailureDto
import com.lagradost.macos.worker.EgressWatch
import com.lagradost.macos.worker.WorkerEgress
import com.lagradost.macos.worker.WorkerEgressProxy
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.DataInputStream
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.Socket
import java.net.UnknownHostException
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/**
 * ENG-05: a site whose name doesn't resolve is reported as a DNS failure, not
 * as "no data", even when the extension swallows the error. The egress proxy
 * answers "host unreachable" only for a name that didn't resolve; the worker
 * counts those refusals, and a call that saw one reports `dns_failure`.
 */
class EgressUnresolvedTest {
    private val proxy = WorkerEgressProxy(
        addressAllowed = { !it.isLoopbackAddress },
        resolve = { host ->
            when (host) {
                "dead.example" -> throw UnknownHostException("$host: NXDOMAIN")
                else -> listOf(InetAddress.getLoopbackAddress()) // restricted by addressAllowed
            }
        },
    )

    @AfterTest fun after() {
        java.net.Authenticator.setDefault(null)
        proxy.close()
    }

    /** The SOCKS reply code the proxy sends for a CONNECT to [host]. */
    private fun reply(host: String): Int {
        val settings = proxy.settings
        Socket(settings.host, settings.port).use { socket ->
            socket.soTimeout = 5_000
            val output = socket.getOutputStream()
            val input = DataInputStream(socket.getInputStream())
            output.write(byteArrayOf(5, 1, 2))
            output.write(byteArrayOf(1, settings.username.length.toByte()) + settings.username.toByteArray() +
                byteArrayOf(settings.password.length.toByte()) + settings.password.toByteArray())
            output.write(byteArrayOf(5, 1, 0, 3, host.length.toByte()) + host.toByteArray() + byteArrayOf(0, 80))
            output.flush()
            input.readFully(ByteArray(4))
            assertEquals(5, input.readUnsignedByte())
            return input.readUnsignedByte()
        }
    }

    @Test fun `a name that does not resolve is answered host unreachable, a refused address not allowed`() {
        assertEquals(4, reply("dead.example"), "host unreachable")
        assertEquals(2, reply("local.example"), "not allowed by ruleset")
    }

    @Test fun `a worker's HTTP client counts names the proxy could not resolve`() {
        val settings = proxy.settings
        java.net.Authenticator.setDefault(object : java.net.Authenticator() {
            override fun getPasswordAuthentication() = java.net.PasswordAuthentication(settings.username, settings.password.toCharArray())
        })
        val client = OkHttpClient.Builder()
            .proxySelector(WorkerEgress.Selector(Proxy(Proxy.Type.SOCKS, InetSocketAddress(settings.host, settings.port))))
            .retryOnConnectionFailure(false)
            .build()
        fun get(host: String) = assertFailsWith<IOException> {
            client.newCall(Request.Builder().url("http://$host/").build()).execute().close()
        }

        val watch = EgressWatch()
        get("local.example")
        assertFalse(watch.unresolved, "a refused address is not a DNS failure")
        get("dead.example")
        assertTrue(watch.unresolved, "the name did not resolve during this call")
        assertFalse(EgressWatch().unresolved, "a call that starts later has seen none")
    }

    @Test fun `a call that saw an unresolved name reports a DNS failure whatever the extension returned`() {
        fun failure(code: String, status: Int? = null) = OperationFailureDto(code, "details", "r-1", "message", false,
            installationId = "i", providerId = "i:P", redactedCause = "ProviderNoDataException", remoteStatus = status, elapsedMs = 5)

        for (code in listOf("provider_no_data", "provider_failure", "network_failure")) {
            val mapped = OperationFailures.unresolved(failure(code))
            assertEquals("dns_failure", mapped.code, code)
            assertEquals(OperationFailures.capture(null, "load", UnknownHostException("x")).failure.publicMessage, mapped.publicMessage)
            assertTrue(mapped.retryable)
            assertEquals("i:P", mapped.providerId)
            assertEquals("ProviderNoDataException", mapped.redactedCause, "the cause is kept for diagnostics")
            assertEquals(502, OperationFailures.status(mapped))
        }
        // An answer, a timeout or an incompatible extension is not a DNS failure.
        for (code in listOf("remote_http_failure", "timeout", "unsupported_capability", "missing_host_class", "tls_failure")) {
            assertEquals(code, OperationFailures.unresolved(failure(code, status = 500)).code)
        }
    }
}
