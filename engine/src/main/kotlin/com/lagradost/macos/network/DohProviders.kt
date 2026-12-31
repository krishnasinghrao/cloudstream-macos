package com.lagradost.macos.network

import okhttp3.Dns
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.dnsoverhttps.DnsOverHttps
import java.io.IOException
import java.net.InetAddress
import java.net.UnknownHostException

/**
 * DNS-over-HTTPS resolvers (Android `network/DohProviders.kt` parity, plus a
 * user-supplied endpoint). Bootstrap IPs let the resolver itself be reached
 * without the system resolver — the point of DoH on ISP-filtered networks.
 * [filtering] marks resolvers that block some names (ads, trackers, sites on
 * threat lists), which can include streaming sites.
 */
enum class DohProvider(
    val id: String,
    val label: String,
    val url: String?,
    val bootstrap: List<String>,
    val filtering: Boolean = false,
) {
    SYSTEM("system", "System", null, emptyList()),
    GOOGLE("google", "Google", "https://dns.google/dns-query", listOf("8.8.4.4", "8.8.8.8")),
    CLOUDFLARE(
        "cloudflare", "Cloudflare", "https://cloudflare-dns.com/dns-query",
        listOf("1.1.1.1", "1.0.0.1", "2606:4700:4700::1111", "2606:4700:4700::1001"),
    ),
    ADGUARD(
        "adguard", "AdGuard", "https://dns.adguard.com/dns-query", listOf("94.140.14.140", "94.140.14.141"),
        filtering = true,
    ),
    DNS_WATCH("dnswatch", "DNS.Watch", "https://resolver2.dns.watch/dns-query", listOf("84.200.69.80", "84.200.70.40")),
    QUAD9("quad9", "Quad9", "https://dns.quad9.net/dns-query", listOf("9.9.9.9", "149.112.112.112"), filtering = true),
    DNS_SB("dnssb", "DNS.SB", "https://doh.dns.sb/dns-query", listOf("185.222.222.222", "45.11.45.11")),
    CANADIAN_SHIELD(
        "canadianshield", "Canadian Shield", "https://private.canadianshield.cira.ca/dns-query",
        listOf("149.112.121.10", "149.112.122.10"),
    ),
    CUSTOM("custom", "Custom", null, emptyList());

    companion object {
        fun fromId(id: String?): DohProvider? = entries.firstOrNull { it.id.equals(id, ignoreCase = true) }

        /** A custom endpoint must be an absolute https URL (DoH is TLS by definition). */
        fun validateCustomUrl(url: String?): String? {
            val trimmed = url?.trim().orEmpty()
            val parsed = trimmed.toHttpUrlOrNull() ?: return null
            if (!parsed.isHttps || parsed.host.isBlank()) return null
            return parsed.toString()
        }
    }
}

object DnsResolverFactory {
    /**
     * Builds the resolver for [provider]. Returns null for SYSTEM (OkHttp's
     * default). DoH resolvers fall back to the system resolver only when the
     * DoH endpoint itself is unreachable, so a resolver outage degrades to
     * "works like before" instead of "nothing loads".
     */
    fun build(provider: DohProvider, customUrl: String?, transport: OkHttpClient): Dns? {
        val url = when (provider) {
            DohProvider.SYSTEM -> return null
            DohProvider.CUSTOM -> DohProvider.validateCustomUrl(customUrl) ?: return null
            else -> provider.url ?: return null
        }
        val builder = DnsOverHttps.Builder()
            .client(transport)
            .url(url.toHttpUrlOrNull() ?: return null)
            .includeIPv6(true)
        if (provider.bootstrap.isNotEmpty()) {
            builder.bootstrapDnsHosts(provider.bootstrap.map { InetAddress.getByName(it) })
        }
        return CachingDns(FallbackDns(builder.build(), Dns.SYSTEM))
    }
}

/**
 * A short-lived cache in front of a DNS-over-HTTPS resolver. Without it,
 * every new connection an extension opens costs a DoH round trip, and a
 * search that opens dozens of connections to the same few sites asks the
 * resolver the same names again and again (which some resolvers answer with
 * SERVFAIL or slow replies under load). The system resolver has its own
 * cache; DoH has none.
 *
 * Answers are kept for [ttlMs]; a resolver's verdict that a name doesn't
 * resolve for [negativeTtlMs]. A transport failure is never kept: the next
 * lookup asks again.
 */
class CachingDns(
    private val upstream: Dns,
    private val ttlMs: Long = 60_000,
    private val negativeTtlMs: Long = 15_000,
    private val maxEntries: Int = 512,
    private val clock: () -> Long = { System.nanoTime() / 1_000_000 },
) : Dns {
    private class Entry(val addresses: List<InetAddress>?, val failure: UnknownHostException?, val expiresAt: Long)
    private val entries = object : LinkedHashMap<String, Entry>(64, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Entry>?) = size > maxEntries
    }

    /** After a change of network: every name is asked again, and so is a resolver that couldn't be reached. */
    fun forget() {
        synchronized(entries) { entries.clear() }
        (upstream as? FallbackDns)?.forget()
    }

    override fun lookup(hostname: String): List<InetAddress> {
        val key = hostname.lowercase()
        val now = clock()
        synchronized(entries) { entries[key]?.takeIf { it.expiresAt > now } }?.let { entry ->
            entry.failure?.let { throw UnknownHostException(it.message).apply { initCause(it.cause) } }
            return entry.addresses.orEmpty()
        }
        val addresses = try {
            upstream.lookup(hostname)
        } catch (e: UnknownHostException) {
            // Only the resolver's own answer is kept; a failure to reach it is not.
            if (e.cause == null) synchronized(entries) { entries[key] = Entry(null, e, clock() + negativeTtlMs) }
            throw e
        }
        if (addresses.isNotEmpty()) synchronized(entries) { entries[key] = Entry(addresses, null, clock() + ttlMs) }
        return addresses
    }
}

/**
 * Why a name didn't resolve, as a short code for the log (never the name):
 * the resolver said it doesn't exist (`nxdomain`) or failed it (`servfail`),
 * blocked it (`blocked`), answered without addresses (`no_address`), or
 * couldn't be reached (`transport`).
 */
fun unresolvedKind(failure: Throwable?): String {
    val message = failure?.message.orEmpty()
    return when {
        failure == null -> "no_address"
        message.endsWith("NXDOMAIN") -> "nxdomain"
        message.endsWith("SERVFAIL") -> "servfail"
        message.endsWith("blocked by the DNS resolver") -> "blocked"
        failure is UnknownHostException && failure.cause == null -> "no_address"
        else -> "transport"
    }
}

/**
 * Primary resolver with a system fallback when the primary cannot be asked.
 * DNS-over-HTTPS is there to keep lookups away from the network's
 * resolver, so its answers stand: a name it says doesn't exist (NXDOMAIN), a
 * lookup it failed (SERVFAIL), an answer without addresses and a blocked
 * answer (only 0.0.0.0 or ::) all fail as unresolved. Only a transport failure
 * (connect, timeout, TLS, an HTTP error or an unreadable reply), or a name the
 * DoH resolver declines to look up (a private name), falls back.
 *
 * A resolver's answer is always thrown in one shape, whatever OkHttp version
 * produced it: "<name>: NXDOMAIN", "<name>: SERVFAIL" or "<name>" (no
 * addresses), with no cause, so [CachingDns] and [unresolvedKind] read it the
 * same way. Only an [UnknownHostException] ever leaves [lookup]: OkHttp's own
 * caller of [Dns.lookup] catches nothing else.
 *
 * A resolver that gave no answer twice in a row isn't asked for
 * [SKIP_MS]: every name would wait for it first.
 */
class FallbackDns(
    private val primary: Dns,
    private val fallback: Dns,
    private val clock: () -> Long = { System.nanoTime() / 1_000_000 },
) : Dns {
    /** Lookups in a row that didn't reach the resolver. */
    private val unreached = java.util.concurrent.atomic.AtomicInteger()
    @Volatile private var skippedUntil: Long? = null

    fun forget() {
        unreached.set(0)
        skippedUntil = null
    }

    override fun lookup(hostname: String): List<InetAddress> {
        if (skippedUntil?.let { clock() < it } == true) return fallback.lookup(hostname)
        val addresses = try {
            primary.lookup(hostname).also { forget() }
        } catch (e: IOException) {
            resolverAnswer(hostname, e)?.let { forget(); throw it }
            val reason = fallbackReason(e)
            if (reason != DECLINED && unreached.incrementAndGet() >= 2) skippedUntil = clock() + SKIP_MS
            com.lagradost.macos.DaemonLog.warn("network.doh_fallback", mapOf("error" to reason))
            return fallback.lookup(hostname)
        }
        if (addresses.isNotEmpty() && addresses.all { it.isAnyLocalAddress }) {
            com.lagradost.macos.DaemonLog.info("network.doh_blocked")
            throw UnknownHostException("$hostname: blocked by the DNS resolver")
        }
        return addresses
    }

    private companion object {
        const val SKIP_MS = 30_000L

        /** A private name, which the resolver is never asked for. */
        const val DECLINED = "declined"

        /**
         * How OkHttp's DnsOverHttps reports the resolver's own verdicts, as an
         * UnknownHostException without a cause.
         *
         * OkHttp 5.5 and later: NXDOMAIN has no message, SERVFAIL is "DNS server
         * failure", and no addresses is "DNS returned no addresses for <name>".
         * A transport failure is the bare IOException (ConnectException, "response:
         * 503 …"), and a name it declines is "private hosts not resolved".
         *
         * OkHttp 5.3 and earlier: "<name>: NXDOMAIN", "<name>: SERVFAIL", or just
         * "<name>" when no addresses came back; a transport failure is an
         * UnknownHostException with the IOException as its cause.
         *
         * When the A and AAAA queries fail differently, the others are suppressed
         * on the first, so a verdict on either query counts as an answer.
         */
        fun verdict(hostname: String, failure: Throwable): String? {
            if (failure !is UnknownHostException || failure.cause != null) return null
            return when (failure.message) {
                null, "$hostname: NXDOMAIN" -> "NXDOMAIN"
                "DNS server failure", "$hostname: SERVFAIL" -> "SERVFAIL"
                else -> null
            }
        }

        fun isNoAddresses(hostname: String, failure: Throwable) =
            failure is UnknownHostException && failure.cause == null &&
                (failure.message == hostname || failure.message == "DNS returned no addresses for $hostname")

        /** The resolver's answer to throw, or null when the resolver couldn't be asked. */
        fun resolverAnswer(hostname: String, e: IOException): UnknownHostException? {
            verdict(hostname, e)?.let { kind ->
                return if (e.message == "$hostname: $kind") e as UnknownHostException
                else UnknownHostException("$hostname: $kind").apply { addSuppressed(e) }
            }
            if (isNoAddresses(hostname, e)) {
                return if (e.message == hostname) e as UnknownHostException
                else UnknownHostException(hostname).apply { addSuppressed(e) }
            }
            // One query failed in transit, the other got the resolver's verdict: the
            // resolver did answer. Thrown with the failure as its cause, so it isn't cached.
            if (e.suppressed.any { verdict(hostname, it) != null }) {
                return e as? UnknownHostException ?: UnknownHostException(hostname).apply { initCause(e) }
            }
            return null
        }

        /** A short reason for the log, never a name. */
        fun fallbackReason(e: IOException): String = when {
            e is UnknownHostException && e.message.orEmpty().endsWith("hosts not resolved") -> DECLINED
            else -> (e.cause ?: e).javaClass.simpleName
        }
    }
}
