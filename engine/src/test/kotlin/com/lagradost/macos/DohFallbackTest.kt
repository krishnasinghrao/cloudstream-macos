package com.lagradost.macos

import com.lagradost.macos.network.DohProvider
import com.lagradost.macos.network.FallbackDns
import com.lagradost.macos.network.unresolvedKind
import com.sun.net.httpserver.HttpServer
import okhttp3.Dns
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.dnsoverhttps.DnsOverHttps
import java.io.IOException
import java.net.ConnectException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.ServerSocket
import java.net.UnknownHostException
import java.util.Base64
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs

/**
 * The system resolver answers only when the DNS-over-HTTPS resolver
 * cannot be reached. A resolver's own answer (no such name, a failed lookup,
 * no addresses, a blocked name) stands, so a filtering or encrypted resolver
 * is not quietly undone by the network's resolver.
 */
class DohFallbackTest {
    private lateinit var resolver: HttpServer

    /** How the fake resolver answers the next queries. */
    @Volatile private var mode = Mode.ANSWER

    private enum class Mode { ANSWER, NXDOMAIN, SERVFAIL, EMPTY, BLOCKED, HTTP_ERROR }

    private val fallbackCalls = AtomicInteger()
    private val fallbackAnswer = listOf(InetAddress.getByAddress(byteArrayOf(10, 9, 8, 7)))
    private val fallback = Dns { fallbackCalls.incrementAndGet(); fallbackAnswer }

    @BeforeTest
    fun startResolver() {
        resolver = HttpServer.create(InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0).apply {
            createContext("/dns-query") { exchange ->
                if (mode == Mode.HTTP_ERROR) {
                    // With a body, so that the connection isn't cut: that would count as out of reach.
                    exchange.sendResponseHeaders(503, 1)
                    exchange.responseBody.use { it.write(0) }
                    return@createContext
                }
                val encoded = exchange.requestURI.rawQuery.split('&')
                    .first { it.startsWith("dns=") }.removePrefix("dns=")
                val body = reply(Base64.getUrlDecoder().decode(encoded))
                exchange.responseHeaders.add("Content-Type", "application/dns-message")
                exchange.sendResponseHeaders(200, body.size.toLong())
                exchange.responseBody.use { it.write(body) }
            }
            start()
        }
    }

    @AfterTest
    fun stopResolver() {
        resolver.stop(0)
    }

    /** A DNS reply to [query] (RFC 1035 wire format) shaped by [mode]. */
    private fun reply(query: ByteArray): ByteArray {
        val question = query.copyOfRange(12, query.size)
        val type = ((question[question.size - 4].toInt() and 0xff) shl 8) or (question[question.size - 3].toInt() and 0xff)
        val rcode = when (mode) {
            Mode.NXDOMAIN -> 3
            Mode.SERVFAIL -> 2
            else -> 0
        }
        val rdata: ByteArray? = when (mode) {
            Mode.ANSWER -> if (type == 1) byteArrayOf(93.toByte(), 184.toByte(), 216.toByte(), 34) else null
            Mode.BLOCKED -> ByteArray(if (type == 1) 4 else 16)
            else -> null
        }
        val out = java.io.ByteArrayOutputStream()
        fun short(value: Int) { out.write(value shr 8 and 0xff); out.write(value and 0xff) }
        out.write(query, 0, 2) // id
        short(0x8180 or rcode) // response, recursion desired and available
        short(1) // questions
        short(if (rdata == null) 0 else 1) // answers
        short(0); short(0)
        out.write(question)
        if (rdata != null) {
            short(0xc00c) // the name in the question
            short(type); short(1)
            short(0); short(60) // ttl
            short(rdata.size)
            out.write(rdata)
        }
        return out.toByteArray()
    }

    private fun dns(url: String = "http://127.0.0.1:${resolver.address.port}/dns-query"): FallbackDns {
        val transport = OkHttpClient.Builder().proxy(Proxy.NO_PROXY).build()
        val doh = DnsOverHttps.Builder().client(transport).url(url.toHttpUrl()).includeIPv6(true).build()
        return FallbackDns(doh, fallback)
    }

    @Test
    fun `the resolver's addresses are used`() {
        mode = Mode.ANSWER
        assertEquals(listOf(InetAddress.getByAddress(byteArrayOf(93, 184.toByte(), 216.toByte(), 34))).map { it.hostAddress },
            dns().lookup("example.com").map { it.hostAddress })
        assertEquals(0, fallbackCalls.get())
    }

    @Test
    fun `a name the resolver says does not exist is not looked up again`() {
        mode = Mode.NXDOMAIN
        val failure = assertFailsWith<UnknownHostException> { dns().lookup("example.com") }
        assertEquals(0, fallbackCalls.get(), "NXDOMAIN must not fall back to the system resolver")
        assertEquals("nxdomain", unresolvedKind(failure))
    }

    @Test
    fun `a failed lookup at the resolver is not looked up again`() {
        mode = Mode.SERVFAIL
        val failure = assertFailsWith<UnknownHostException> { dns().lookup("example.com") }
        assertEquals(0, fallbackCalls.get(), "SERVFAIL must not fall back to the system resolver")
        assertEquals("servfail", unresolvedKind(failure))
    }

    @Test
    fun `an answer without addresses is not looked up again`() {
        mode = Mode.EMPTY
        val failure = assertFailsWith<UnknownHostException> { dns().lookup("example.com") }
        assertEquals(0, fallbackCalls.get(), "an empty answer must not fall back to the system resolver")
        assertEquals("no_address", unresolvedKind(failure))
    }

    @Test
    fun `a blocked answer is reported as unresolved and not looked up again`() {
        mode = Mode.BLOCKED
        assertFailsWith<UnknownHostException> { dns().lookup("example.com") }
        assertEquals(0, fallbackCalls.get(), "0.0.0.0 and :: must not fall back to the system resolver")
    }

    @Test
    fun `an HTTP error from the resolver falls back`() {
        mode = Mode.HTTP_ERROR
        assertEquals(fallbackAnswer, dns().lookup("example.com"))
        assertEquals(1, fallbackCalls.get())
    }

    @Test
    fun `an unreachable resolver falls back`() {
        val closedPort = ServerSocket(0, 1, InetAddress.getLoopbackAddress()).use { it.localPort }
        assertEquals(fallbackAnswer, dns("http://127.0.0.1:$closedPort/dns-query").lookup("example.com"))
        assertEquals(1, fallbackCalls.get())
    }

    @Test
    fun `a private name the resolver will not look up falls back`() {
        // DnsOverHttps declines single-label names: they are not on the public suffix list.
        mode = Mode.NXDOMAIN
        assertEquals(fallbackAnswer, dns().lookup("localhost"))
        assertEquals(1, fallbackCalls.get())
    }

    @Test
    fun `only transport failures of a fake primary fall back`() {
        val nxdomain = FallbackDns(Dns { throw UnknownHostException("$it: NXDOMAIN") }, fallback)
        assertFailsWith<UnknownHostException> { nxdomain.lookup("example.com") }
        assertEquals(0, fallbackCalls.get())

        val ioFailure = FallbackDns(Dns { throw UnknownHostException(it).apply { initCause(IOException("timeout")) } }, fallback)
        assertEquals(fallbackAnswer, ioFailure.lookup("example.com"))
        assertEquals(1, fallbackCalls.get())

        // The A query timed out first, the AAAA query said NXDOMAIN: the resolver did answer.
        val mixed = FallbackDns(Dns {
            throw UnknownHostException(it).apply {
                initCause(IOException("timeout"))
                addSuppressed(UnknownHostException("$it: NXDOMAIN"))
            }
        }, fallback)
        assertFailsWith<UnknownHostException> { mixed.lookup("example.com") }
        assertEquals(1, fallbackCalls.get())
    }

    @Test
    fun `the shapes newer OkHttp reports fall back only for transport failures`() {
        // OkHttp 5.5+: a transport failure is the bare IOException, which must not leave
        // FallbackDns (OkHttp's caller of lookup catches only UnknownHostException).
        val refused = FallbackDns(Dns { throw ConnectException("Connection refused") }, fallback)
        assertEquals(fallbackAnswer, refused.lookup("example.com"))
        val httpError = FallbackDns(Dns { throw IOException("response: 503 Service Unavailable") }, fallback)
        assertEquals(fallbackAnswer, httpError.lookup("example.com"))
        val declined = FallbackDns(Dns { throw UnknownHostException("private hosts not resolved") }, fallback)
        assertEquals(fallbackAnswer, declined.lookup("intranet"))
        assertEquals(3, fallbackCalls.get())

        // The resolver's verdicts keep the names the rest of the engine reads.
        val kinds = listOf(
            UnknownHostException() to "example.com: NXDOMAIN",
            UnknownHostException("DNS server failure") to "example.com: SERVFAIL",
            UnknownHostException("DNS returned no addresses for example.com") to "example.com",
        )
        for ((thrown, expected) in kinds) {
            val failure = assertFailsWith<UnknownHostException> { FallbackDns(Dns { throw thrown }, fallback).lookup("example.com") }
            assertEquals(expected, failure.message)
            assertEquals(null, failure.cause, "a resolver's answer has no cause, so it is cached briefly")
        }
        assertEquals(3, fallbackCalls.get())

        // The A query couldn't connect, the AAAA query said NXDOMAIN: the resolver did answer,
        // and the failure in transit keeps it out of the negative cache.
        val mixed = FallbackDns(Dns {
            throw ConnectException("Connection refused").apply { addSuppressed(UnknownHostException()) }
        }, fallback)
        val failure = assertFailsWith<UnknownHostException> { mixed.lookup("example.com") }
        assertIs<ConnectException>(failure.cause)
        assertEquals(3, fallbackCalls.get())
    }

    @Test
    fun `a resolver out of reach twice is not waited for in the next 30 seconds`() {
        var now = 0L
        var asked = 0
        var reachable = false
        val answer = listOf(InetAddress.getByAddress(byteArrayOf(93, 184.toByte(), 216.toByte(), 34)))
        val dns = FallbackDns(Dns {
            asked++
            if (reachable) answer else throw UnknownHostException(it).apply { initCause(java.net.SocketTimeoutException("timeout")) }
        }, fallback, clock = { now })
        repeat(5) { assertEquals(fallbackAnswer, dns.lookup("example.com")) }
        assertEquals(2, asked)

        now += 30_000
        assertEquals(fallbackAnswer, dns.lookup("example.com"))
        assertEquals(3, asked, "asked again once the time is over, and left alone again after that failure")
        dns.lookup("example.com")
        assertEquals(3, asked)

        reachable = true
        dns.forget() // The network changed.
        assertEquals(answer, dns.lookup("example.com"))
        assertEquals(4, asked)
    }

    @Test
    fun `an error the resolver itself sent does not count as out of reach`() {
        mode = Mode.HTTP_ERROR
        val dns = dns()
        repeat(3) { dns.lookup("example.com") }
        mode = Mode.NXDOMAIN
        assertFailsWith<UnknownHostException> { dns.lookup("example.com") }
        assertEquals(3, fallbackCalls.get())
    }

    @Test
    fun `filtering resolvers are marked`() {
        assertEquals(setOf("adguard", "quad9"), DohProvider.entries.filter { it.filtering }.map { it.id }.toSet())
    }
}
