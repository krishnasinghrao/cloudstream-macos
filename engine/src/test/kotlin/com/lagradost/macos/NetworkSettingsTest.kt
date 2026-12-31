package com.lagradost.macos

import com.lagradost.cloudstream3.app
import com.lagradost.macos.DaemonState.NetworkSettings
import com.lagradost.macos.network.DnsResolverFactory
import com.lagradost.macos.network.DohProvider
import com.lagradost.macos.network.CachingDns
import com.lagradost.macos.network.FallbackDns
import com.lagradost.macos.network.unresolvedKind
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import okhttp3.Dns
import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import java.io.IOException
import java.net.InetAddress
import java.net.UnknownHostException
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Resolver picker, HTTP cache, failed requests. */
class NetworkSettingsTest {

    @AfterTest
    fun restoreDefaults() {
        NetworkSetup.apply(NetworkSettings())
    }

    // ---- DohProvider

    @Test
    fun `every android resolver is available`() {
        val ids = DohProvider.entries.map { it.id }
        for (id in listOf("system", "google", "cloudflare", "adguard", "dnswatch", "quad9", "dnssb", "canadianshield", "custom")) {
            assertTrue(id in ids, "missing $id")
        }
        DohProvider.entries.filter { it.url != null }.forEach {
            assertTrue(it.url!!.startsWith("https://"))
            assertTrue(it.bootstrap.isNotEmpty(), "${it.id} needs bootstrap IPs")
        }
    }

    @Test
    fun `custom resolver url must be https`() {
        assertEquals("https://dns.example/dns-query", DohProvider.validateCustomUrl(" https://dns.example/dns-query "))
        assertNull(DohProvider.validateCustomUrl("http://dns.example/dns-query"))
        assertNull(DohProvider.validateCustomUrl("dns.example"))
        assertNull(DohProvider.validateCustomUrl(null))
    }

    @Test
    fun `system resolver builds no custom dns`() {
        assertNull(DnsResolverFactory.build(DohProvider.SYSTEM, null, OkHttpClient()))
        assertNull(DnsResolverFactory.build(DohProvider.CUSTOM, "not a url", OkHttpClient()))
        assertIs<CachingDns>(DnsResolverFactory.build(DohProvider.CLOUDFLARE, null, OkHttpClient()))
    }

    @Test
    fun `fallback dns uses system only when primary cannot answer`() {
        val loopback = listOf(InetAddress.getLoopbackAddress())
        val fallback = Dns { loopback }
        val failing = FallbackDns(Dns { throw UnknownHostException("doh down") }, fallback)
        assertEquals(loopback, failing.lookup("example.com"))

        val primaryAnswer = listOf(InetAddress.getByAddress(byteArrayOf(10, 0, 0, 1)))
        val healthy = FallbackDns(Dns { primaryAnswer }, fallback)
        assertEquals(primaryAnswer, healthy.lookup("example.com"))
    }

    @Test
    fun `a DoH answer is kept briefly, a resolver's no for less, a transport failure not at all`() {
        var now = 0L
        var asked = 0
        val answer = listOf(InetAddress.getByAddress(byteArrayOf(10, 0, 0, 1)))
        var upstream: (String) -> List<InetAddress> = { answer }
        val dns = CachingDns(Dns { asked++; upstream(it) }, ttlMs = 1_000, negativeTtlMs = 100, clock = { now })
        assertEquals(answer, dns.lookup("Example.com"))
        assertEquals(answer, dns.lookup("example.com"))
        assertEquals(1, asked, "the same name within the TTL is answered from the cache")
        now = 1_001
        dns.lookup("example.com")
        assertEquals(2, asked, "asked again once the answer is old")

        upstream = { throw UnknownHostException("$it: NXDOMAIN") }
        assertFailsWith<UnknownHostException> { dns.lookup("gone.example") }
        val again = assertFailsWith<UnknownHostException> { dns.lookup("gone.example") }
        assertEquals("nxdomain", unresolvedKind(again))
        assertEquals(3, asked, "the resolver's no is kept briefly")
        now += 101
        assertFailsWith<UnknownHostException> { dns.lookup("gone.example") }
        assertEquals(4, asked)

        upstream = { throw UnknownHostException(it).apply { initCause(IOException("timeout")) } }
        repeat(2) { assertFailsWith<UnknownHostException> { dns.lookup("flaky.example") } }
        assertEquals(6, asked, "a resolver that couldn't be reached is asked again")
    }

    @Test
    fun `an unresolved name is logged by why, never by name`() {
        assertEquals("nxdomain", unresolvedKind(UnknownHostException("a.example: NXDOMAIN")))
        assertEquals("servfail", unresolvedKind(UnknownHostException("a.example: SERVFAIL")))
        assertEquals("blocked", unresolvedKind(UnknownHostException("a.example: blocked by the DNS resolver")))
        assertEquals("no_address", unresolvedKind(UnknownHostException("a.example")))
        assertEquals("no_address", unresolvedKind(null))
        assertEquals("transport", unresolvedKind(UnknownHostException("a.example").apply { initCause(IOException("reset")) }))
    }

    // ---- normalize / apply

    @Test
    fun `normalize clamps cache and maps unknown resolver to system`() {
        val normalized = NetworkSetup.normalize(NetworkSettings(dns = "bogus", httpCacheMb = 99_999))
        assertEquals("system", normalized.dns)
        assertEquals(NetworkSetup.MAX_CACHE_MB, normalized.httpCacheMb)
        assertEquals(0, NetworkSetup.normalize(NetworkSettings(httpCacheMb = -5)).httpCacheMb)
    }

    @Test
    fun `custom resolver without url is rejected`() {
        assertFailsWith<IllegalArgumentException> {
            NetworkSetup.normalize(NetworkSettings(dns = "custom", customDohUrl = "http://insecure"))
        }
    }

    @Test
    fun `re-applying settings never stacks interceptors`() {
        repeat(3) { NetworkSetup.apply(NetworkSettings(dns = "cloudflare")) }
        val interceptors = app.baseClient.interceptors
        assertEquals(1, interceptors.count { it is SolveInterceptor })

        NetworkSetup.apply(NetworkSettings(httpCacheMb = 0))
        assertNull(app.baseClient.cache)
        assertEquals(Dns.SYSTEM, app.baseClient.dns)
    }

    @Test
    fun `resolver choice reaches the provider client`() {
        NetworkSetup.apply(NetworkSettings(dns = "quad9"))
        assertIs<CachingDns>(app.baseClient.dns)
        assertEquals("quad9", NetworkSetup.current.dns)
    }

    @Test
    fun `legacy state without network block decodes with defaults`() {
        val json = Json { ignoreUnknownKeys = true }
        val state = json.decodeFromString(DaemonState.PersistedState.serializer(), """{"version":1,"repos":[]}""")
        assertEquals(NetworkSettings(), state.network)
    }

    // ---- Failed requests

    private fun ok(request: Request) = Response.Builder()
        .request(request)
        .protocol(Protocol.HTTP_1_1)
        .code(200)
        .message("OK")
        .body("ok".toResponseBody())
        .build()

    /** A dead or slow host fails after one wait, not two. */
    @Test
    fun `a host that accepts and never answers is asked once`() {
        val asked = AtomicInteger()
        java.net.ServerSocket(0, 50, InetAddress.getLoopbackAddress()).use { server ->
            Thread {
                runCatching { while (true) { server.accept(); asked.incrementAndGet() } }
            }.apply { isDaemon = true }.start()
            // The provider client as it is built, but for the guard that refuses this Mac.
            val http = app.baseClient.newBuilder().readTimeout(200, java.util.concurrent.TimeUnit.MILLISECONDS).apply {
                networkInterceptors().clear()
            }.build()
            assertFailsWith<IOException> { http.newCall(Request.Builder().url("http://127.0.0.1:${server.localPort}/").build()).execute() }
        }
        assertEquals(1, asked.get())
    }

    // ---- Connectivity

    @Test
    fun `a site that asks for a check is reachable, and no check is started`() = runBlocking<Unit> {
        val client = OkHttpClient.Builder().addInterceptor(SolveInterceptor()).addInterceptor(Interceptor { chain ->
            ok(chain.request()).newBuilder().code(403).header("Server", "cloudflare")
                .body("<title>Just a moment...</title><script>cf_chl_opt</script>".toResponseBody()).build()
        }).build()
        val result = ConnectivityTester.test(listOf("Checked" to "https://checked.example/"), client).single()
        assertTrue(result.reachable)
        assertEquals(403, result.status)
        assertTrue(SolveBridge.listPending().none { it.targetUrl.startsWith("https://checked.example") })
        assertFalse(SolveBridge.recentlyFailed("https://checked.example/"))
    }

    @Test
    fun `connectivity test reports unreachable hosts without throwing`() = runBlocking {
        val offline = OkHttpClient.Builder()
            .addInterceptor(Interceptor { throw UnknownHostException("blocked.example") })
            .build()
        val results = ConnectivityTester.test(listOf("A" to "https://blocked.example", "B" to "ftp://nope"), offline)
        assertEquals(2, results.size)
        assertFalse(results.any { it.reachable })
        assertTrue(results.first { it.provider == "B" }.error!!.contains("no site URL"))
    }

    @Test
    fun `any http answer counts as reachable`() = runBlocking {
        val blockedButUp = OkHttpClient.Builder()
            .addInterceptor(Interceptor { chain -> ok(chain.request()).newBuilder().code(403).build() })
            .build()
        val result = ConnectivityTester.test(listOf("A" to "https://site.example"), blockedButUp).single()
        assertTrue(result.reachable)
        assertEquals(403, result.status)
    }
}
