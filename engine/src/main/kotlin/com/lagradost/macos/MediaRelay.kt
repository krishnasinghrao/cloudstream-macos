package com.lagradost.macos

import com.lagradost.cloudstream3.USER_AGENT
import com.lagradost.cloudstream3.app
import io.ktor.http.ContentType
import io.ktor.http.Headers
import io.ktor.http.HttpStatusCode
import io.ktor.http.content.OutgoingContent
import io.ktor.server.application.ApplicationCall
import io.ktor.server.response.respond
import io.ktor.server.request.uri
import io.ktor.utils.io.ByteWriteChannel
import io.ktor.utils.io.writeFully
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import com.lagradost.macos.models.MediaManifestDto
import com.lagradost.macos.network.LocalNetwork
import okhttp3.Call
import okhttp3.CookieJar
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.net.URI
import java.security.SecureRandom
import java.util.HexFormat
import java.util.Locale
import java.util.concurrent.TimeUnit

/**
 * Session-scoped transport for split streams whose video and audio need
 * different request headers (audit A35). The native player sends one header
 * set to every resource of a merged stream; here each registered resource is
 * fetched with its own headers and the player reads it from this listener.
 *
 * Deliberately narrow:
 *  * only resources registered by the authenticated client, each a validated
 *    HTTP(S) URL with validated headers — never a URL taken from the request;
 *  * an unguessable id per resource is the only way to read one, and it stops
 *    working when the session is revoked, expires or the engine exits;
 *  * the player contributes nothing but `Range`; its own headers are ignored;
 *  * an HLS playlist or DASH manifest is rewritten (ManifestRewriter) so every
 *    URL it names is read through the relay as well: each becomes a path under
 *    a session-scoped directory resource, which reads only below that
 *    directory, with the registered headers (credentials only on the same
 *    origin). A manifest that cannot be expressed that way is refused;
 *  * media bytes are streamed with a fixed buffer, never collected, and each
 *    chunk is flushed so the player gets its first bytes at once.
 */
internal object MediaRelay {
    /** One player session plus parallel credentialed downloads (each relayed, audit A2). */
    const val MAX_SESSIONS = 12
    /** One video plus the player's limit of 32 audio tracks. */
    const val MAX_RESOURCES = 33
    /** Since the last open stream ended; a session with an open stream never expires or is evicted. */
    const val IDLE_LIFETIME_MS = 15 * 60 * 1000L
    private const val MIN_EVICTION_IDLE_MS = 60 * 1000L
    /** A session registered but never read (its client went away first, audit M6) may be evicted sooner. */
    internal const val NEVER_READ_EVICTION_MS = 10 * 1000L
    private const val MAX_REDIRECTS = 5
    private const val BUFFER_BYTES = 64 * 1024
    const val PATH_PREFIX = "/media/relay/"
    /** Directory resources one session's manifests may create. */
    const val MAX_DIRECTORIES = 64
    private const val MAX_MANIFEST_BYTES = 8L * 1024 * 1024
    /** Manifests longer than this are rewritten one at a time: each may take several times its size in memory. */
    private const val LARGE_MANIFEST = 1024 * 1024
    private val largeRewrite = Semaphore(1)

    /** [directory]: a URL prefix ending in `/`, read as `<path>/<rest under it>`. */
    class Resource(val url: String, val headers: Map<String, String>, val directory: Boolean = false)
    private data class ManifestWindow(val current: Set<String>, val previous: Set<String>)
    private class Session(val resources: MutableList<String>, @Volatile var lastUsed: Long, var openStreams: Int = 0,
                          val directories: MutableMap<String, String> = HashMap(),
                          val directoryExpiry: MutableMap<String, Long> = HashMap(),
                          val manifestWindows: MutableMap<String, ManifestWindow> = HashMap(),
                          val reads: MutableSet<RelayRead> = HashSet(),
                          /** Set by the first read of any of its resources. */
                          @Volatile var everRead: Boolean = false)

    /** Own calls through the entire response body, not just response headers. */
    private class RelayRead(val resourceID: String) {
        private val calls = HashSet<Call>()
        private var cancelled = false
        @Synchronized fun own(call: Call): Call {
            if (cancelled) call.cancel() else calls.add(call)
            return call
        }
        @Synchronized fun cancel() { cancelled = true; calls.forEach { it.cancel() }; calls.clear() }
    }

    private val random = SecureRandom()
    private val sessions = LinkedHashMap<String, Session>()
    private val resources = HashMap<String, Pair<String, Resource>>()   // resource id -> (session id, resource)
    internal var now: () -> Long = System::currentTimeMillis
    /** Tests supply a client that trusts their fixture; production derives one from the base client. */
    internal var clientOverride: OkHttpClient? = null

    class Registration(val sessionId: String, val paths: List<String>)

    /** Separate diagnostic sample; it is not claimed to be the manifest
     * actually consumed by the demuxer. The same SSRF/header rules apply. */
    suspend fun inspect(requested: Resource): MediaManifestDto = try {
        MediaResourcePolicy.remoteURL(requested.url)
        MediaResourcePolicy.headers(requested.headers)
        checkHostAllowed(requested.url)
        withTimeout(3_000) {
            coroutineScope {
                val read = RelayRead("inspection")
                val cancellation = launch(start = CoroutineStart.UNDISPATCHED) {
                    try { awaitCancellation() } finally { read.cancel() }
                }
                try {
                    var resource = requested
                    repeat(2) {
                        val pair = withContext(Dispatchers.IO) {
                            open(resource, false, null, read).use { response ->
                                if (!response.isSuccessful) return@withContext null
                                val source = response.body.source()
                                if (source.request(512L * 1024 + 1)) return@withContext null
                                response.request.url.toString() to source.readUtf8()
                            }
                        } ?: return@coroutineScope MediaManifestDto()
                        val (url, text) = pair
                        if (text.trimStart().startsWith("#EXTM3U")) {
                            val lines = text.lineSequence().map(String::trim).toList()
                            if (lines.any { it.startsWith("#EXT-X-STREAM-INF:") } && lines.none { it.startsWith("#EXTINF:") }) {
                                val reference = text.lineSequence().map(String::trim).firstOrNull { line -> line.isNotEmpty() && !line.startsWith('#') }
                                    ?: return@coroutineScope MediaManifestDto()
                                val target = URI(url).resolve(reference).toString()
                                MediaResourcePolicy.remoteURL(target)
                                checkHostAllowed(target)
                                val headers = if (origin(URI(target)) == origin(URI(requested.url))) requested.headers
                                    else requested.headers.filterKeys { key -> key.lowercase(Locale.ROOT) in shareable }
                                resource = Resource(target, headers)
                            } else {
                                val ended = "#EXT-X-ENDLIST" in lines
                                val sequence = lines.firstOrNull { it.startsWith("#EXT-X-MEDIA-SEQUENCE:") }
                                    ?.substringAfter(':')?.trim()?.toLongOrNull() ?: 0L
                                val window = lines.filter { it.startsWith("#EXTINF:") }.sumOf { line ->
                                    line.substringAfter(':').substringBefore(',').toDoubleOrNull()
                                        ?.takeIf { it.isFinite() && it > 0 } ?: 0.0
                                }.takeIf { it.isFinite() }
                                return@coroutineScope MediaManifestDto(kind = "hls",
                                    sequence = sequence, ended = ended, event = "#EXT-X-PLAYLIST-TYPE:EVENT" in lines,
                                    dynamic = !ended, windowSeconds = window)
                            }
                        } else if (text.contains("<MPD")) {
                            return@coroutineScope MediaManifestDto(kind = "dash", dynamic = Regex("type\\s*=\\s*[\"']dynamic[\"']").containsMatchIn(text))
                        } else return@coroutineScope MediaManifestDto()
                    }
                    MediaManifestDto()
                } finally { read.cancel(); cancellation.cancel() }
            }
        }
    } catch (failure: Exception) {
        currentCoroutineContext().ensureActive()
        MediaManifestDto()
    }

    /** Null when every session slot is in use by an active session. */
    fun register(requested: List<Resource>): Registration? {
        require(requested.isNotEmpty() && requested.size <= MAX_RESOURCES) { "resources" }
        requested.forEach {
            MediaResourcePolicy.remoteURL(it.url)
            MediaResourcePolicy.headers(it.headers)
            checkHostAllowed(it.url)
        }
        synchronized(sessions) {
            expire()
            if (sessions.size >= MAX_SESSIONS) {
                val evictable = sessions.filterValues {
                    it.openStreams == 0 && it.reads.isEmpty() && now() - it.lastUsed >= (if (it.everRead) MIN_EVICTION_IDLE_MS else NEVER_READ_EVICTION_MS)
                }
                val oldest = evictable.minByOrNull { it.value.lastUsed }
                if (oldest != null) {
                    revoke(oldest.key)
                } else {
                    return null
                }
            }
            val sessionId = token()
            val ids = requested.map { resource -> token().also { resources[it] = sessionId to resource } }
            sessions[sessionId] = Session(ids.toMutableList(), now())
            return Registration(sessionId, ids.map { PATH_PREFIX + it })
        }
    }

    fun revoke(sessionId: String) {
        val reads = synchronized(sessions) {
            sessions.remove(sessionId)?.also { it.resources.forEach(resources::remove) }?.reads?.toList()
        }
        reads?.forEach { it.cancel() }
    }

    val activeSessions: Int get() = synchronized(sessions) { expire(); sessions.size }
    internal val activeReads: Int get() = synchronized(sessions) { sessions.values.sumOf { it.reads.size } }

    internal fun reset() {
        val reads = synchronized(sessions) {
            sessions.values.flatMap { it.reads }.also { sessions.clear(); resources.clear() }
        }
        reads.forEach { it.cancel() }
    }

    private fun expire() {
        val cutoff = now() - IDLE_LIFETIME_MS
        sessions.entries.filter { it.value.openStreams == 0 && it.value.reads.isEmpty() && it.value.lastUsed < cutoff }.forEach { (id, session) ->
            sessions.remove(id); session.resources.forEach(resources::remove)
        }
    }

    private fun lookup(id: String): Pair<String, Resource>? = synchronized(sessions) {
        expire()
        val entry = resources[id] ?: return null
        sessions[entry.first]?.let { it.lastUsed = now(); it.everRead = true }
        entry
    }

    /**
     * The relay path that reads [url] for session [sessionId]: a directory
     * resource for the URL's directory (created once per directory and header
     * set) plus the rest of the URL. Headers follow the redirect rule:
     * credentials only on [owner]'s origin.
     */
    private fun pathFor(sessionId: String, url: String, headers: Map<String, String>, owner: String, retentionMs: Long? = null): String {
        MediaResourcePolicy.remoteURL(url)
        checkHostAllowed(url)
        val uri = URI(url)
        val path = uri.rawPath.orEmpty().ifEmpty { "/" }
        val directory = path.substring(0, path.lastIndexOf('/') + 1)
        val base = "${uri.scheme.lowercase(Locale.ROOT)}://${uri.rawAuthority}$directory"
        val rest = path.substring(directory.length) + (uri.rawQuery?.let { "?$it" } ?: "")
        val inherited = if (origin(uri) == origin(URI(owner))) headers else headers.filterKeys { it.lowercase(Locale.ROOT) in shareable }
        synchronized(sessions) {
            val session = sessions[sessionId] ?: throw RejectedMediaResourceException("session")
            val key = directoryKey(url, headers, owner)
            // Only measured rolling HLS or explicitly bounded dynamic DASH
            // mappings may retire. Finite/unknown windows stay protected.
            if (retentionMs != null) {
                val retired = session.directoryExpiry.filter { (key, expiry) ->
                    expiry < now() && session.reads.none { it.resourceID == session.directories[key] } &&
                        session.manifestWindows.values.none { key in it.current || key in it.previous }
                }.keys.toList()
                retired.forEach { old ->
                    session.directories.remove(old)?.let { resources.remove(it); session.resources.remove(it) }
                    session.directoryExpiry.remove(old)
                }
            }
            val id = session.directories[key] ?: run {
                if (session.directories.size >= MAX_DIRECTORIES) throw RejectedMediaResourceException("directories")
                token().also {
                    resources[it] = sessionId to Resource(base, inherited, directory = true)
                    session.resources += it
                    session.directories[key] = it
                }
            }
            if (retentionMs != null) session.directoryExpiry[key] = now() + retentionMs
            else session.directoryExpiry.remove(key)
            return "$PATH_PREFIX$id/$rest"
        }
    }

    private fun directoryKey(url: String, headers: Map<String, String>, owner: String): String {
        val uri = URI(url)
        val path = uri.rawPath.orEmpty().ifEmpty { "/" }
        val base = "${uri.scheme.lowercase(Locale.ROOT)}://${uri.rawAuthority}${path.substring(0, path.lastIndexOf('/') + 1)}"
        val scoped = if (origin(uri) == origin(URI(owner))) headers else headers.filterKeys { it.lowercase(Locale.ROOT) in shareable }
        return base + "\n" + scoped.entries.sortedBy { it.key }.joinToString("\n")
    }

    /** Keep two complete advertised generations, rather than accumulating
     * several windows after each directory's last reference. Active readers
     * and mappings also used by finite/unknown manifests remain protected. */
    private fun advanceManifestWindow(sessionId: String, owner: String, current: Set<String>) = synchronized(sessions) {
        val session = sessions[sessionId] ?: throw RejectedMediaResourceException("session")
        if (owner !in session.manifestWindows && session.manifestWindows.size >= MAX_DIRECTORIES) throw RejectedMediaResourceException("manifests")
        val old = session.manifestWindows[owner]
        val canonical = session.directories.keys.associateWith { it }
        session.manifestWindows[owner] = ManifestWindow(current.mapTo(HashSet()) { canonical[it] ?: it }, old?.current.orEmpty())
        val protected = session.manifestWindows.values.flatMap { it.current + it.previous }.toSet()
        val retired = (old?.previous.orEmpty() - protected).filter { key ->
            key in session.directoryExpiry && session.reads.none { it.resourceID == session.directories[key] }
        }
        retired.forEach { key ->
            session.directories.remove(key)?.let { resources.remove(it); session.resources.remove(it) }
            session.directoryExpiry.remove(key)
        }
    }

    /** [rest] (raw path and query) under directory resource [base]; null when it would leave it. */
    private fun under(base: String, rest: String): String? {
        if (rest.isEmpty() || '#' in rest) return null
        // Servers decode before resolving, so an encoded dot segment or
        // separator would leave the directory there even though it does not
        // here: refuse any segment that decodes to one.
        val segments = rest.substringBefore('?').split('/')
        if (segments.any { segment ->
                val decoded = runCatching { java.net.URLDecoder.decode(segment.replace("+", "%2B"), Charsets.UTF_8) }.getOrNull()
                decoded == null || decoded == "." || decoded == ".." || '/' in decoded || '\\' in decoded
            }) return null
        val encodedRest = rest.replace("[", "%5B").replace("]", "%5D")
        val encodedBase = ManifestRewriter.escapeBrackets(base)
        val target = runCatching { URI(encodedBase + encodedRest).normalize() }.getOrNull() ?: return null
        val resolved = target.toString()
        return resolved.takeIf { it.startsWith(encodedBase) && target.rawPath?.contains("/../") != true }
    }

    /** Marks a response streaming from resource [id]; while one is open its session stays alive. */
    private fun streaming(id: String, open: Boolean) = synchronized(sessions) {
        val session = resources[id]?.first?.let(sessions::get) ?: return@synchronized
        session.openStreams += if (open) 1 else -1
        session.lastUsed = now()
    }

    private fun token(): String = HexFormat.of().formatHex(ByteArray(32).also(random::nextBytes))

    // ---- Serving

    /** Not credentials: may follow a redirect to another origin. */
    private val shareable = setOf("user-agent", "referer", "origin", "accept", "accept-language")
    private val passedThrough = listOf("Content-Range", "Accept-Ranges", "ETag", "Last-Modified")
    private val rangePattern = Regex("""bytes=\d*-\d*""")

    internal var addressAllowed: (java.net.InetAddress) -> Boolean =
        // End-to-end tests run their origin on loopback; only whoever starts
        // the engine can set this, and they already control what it does.
        if (System.getProperty("cs.test.relayAllowsLoopback") == "true") { address -> address.isLoopbackAddress || LocalNetwork.allows(address) }
        else LocalNetwork::allows

    /**
     * The address check as one resolver object. OkHttp reuses a pooled
     * connection only for an equal `Dns` (Address.equalsNonHost), so a
     * resolver made per request meant every relayed range, HLS segment and
     * seek opened a new TCP and TLS connection to the CDN.
     */
    private val relayDns = okhttp3.Dns { hostname ->
        // SEC-02: DNS validation against private, loopback, link-local and this network's own addresses (SSRF defense)
        val addresses = app.baseClient.dns.lookup(hostname)
        if (addresses.isEmpty() || addresses.any { !addressAllowed(it) }) {
            throw RejectedMediaResourceException("restricted destination address")
        }
        addresses
    }

    /** The relay client and the base client it was built from; rebuilt only when network settings replace the base. */
    @Volatile private var relayClient: Pair<OkHttpClient, OkHttpClient>? = null

    internal fun client(): OkHttpClient {
        clientOverride?.let { return it }
        val base = app.baseClient
        relayClient?.takeIf { it.first === base }?.let { return it.second }
        return buildClient(base).also { relayClient = base to it }
    }

    private fun buildClient(base: OkHttpClient): OkHttpClient = base.newBuilder().apply {
        // The connection pool and resolver are shared; provider interceptors,
        // the response cache and cookies are not part of a media byte fetch.
        interceptors().clear()
        networkInterceptors().clear()
        cache(null)
        cookieJar(CookieJar.NO_COOKIES)
        // The engine runs with useSystemProxies (N1). Through an HTTP proxy or
        // PAC file OkHttp never resolves the target, which would skip the
        // address check below (L2): media fetches always connect directly.
        proxy(java.net.Proxy.NO_PROXY)
        followRedirects(false)
        followSslRedirects(false)
        connectTimeout(15, TimeUnit.SECONDS)
        readTimeout(15, TimeUnit.SECONDS)
        callTimeout(0, TimeUnit.SECONDS)
        dns(relayDns)
    }.build()

    private fun origin(uri: URI): String {
        val scheme = uri.scheme.lowercase(Locale.ROOT)
        return "$scheme://${uri.host.lowercase(Locale.ROOT)}:${if (uri.port != -1) uri.port else if (scheme == "https") 443 else 80}"
    }


    /** Fetches `resource`, following only valid HTTP(S) redirects. The caller closes the response. */
    private fun open(resource: Resource, head: Boolean, range: String?, read: RelayRead): Response {
        val http = client()
        var url = resource.url
        var headers = resource.headers
        val firstOrigin = origin(URI(url))
        repeat(MAX_REDIRECTS + 1) {
            val request = Request.Builder().url(url).apply {
                if (head) head()
                if (headers.keys.none { it.equals("User-Agent", ignoreCase = true) }) header("User-Agent", USER_AGENT)
                headers.forEach { (name, value) -> header(name, value) }
                // Exact bytes: ranges and lengths must describe what is relayed.
                header("Accept-Encoding", "identity")
                range?.let { header("Range", it) }
            }.build()
            val response = read.own(http.newCall(request)).execute()
            if (response.code !in setOf(301, 302, 303, 307, 308)) return response
            val location = response.header("Location")
            response.close()
            val next = location?.let { runCatching { URI(url).resolve(it).toString() }.getOrNull() }
                ?: throw RejectedMediaResourceException("redirect")
            MediaResourcePolicy.remoteURL(next, "redirect")
            checkHostAllowed(next)
            if (origin(URI(next)) != firstOrigin) headers = headers.filterKeys { it.lowercase(Locale.ROOT) in shareable }
            url = next
        }
        throw RejectedMediaResourceException("redirect")
    }

    private fun checkHostAllowed(rawUrl: String) {
        if (clientOverride != null) return
        val uri = runCatching { URI(rawUrl) }.getOrNull() ?: throw RejectedMediaResourceException("url")
        val host = uri.host ?: throw RejectedMediaResourceException("host")
        if (host.contains(':') || host.all { it in '0'..'9' || it == '.' }) {
            val addr = runCatching { java.net.InetAddress.getByName(host) }.getOrNull()
                ?: throw RejectedMediaResourceException("invalid address")
            if (!addressAllowed(addr)) {
                throw RejectedMediaResourceException("restricted destination address")
            }
        }
    }

    /** [rest]: the raw path and query below a directory resource, or null for a registered resource itself. */
    suspend fun serve(call: ApplicationCall, id: String, head: Boolean, rest: String? = null) = coroutineScope {
        val read = RelayRead(id)
        val owner = synchronized(sessions) {
            expire()
            resources[id]?.first?.let(sessions::get)?.also { it.reads.add(read) }
        }
        val cancellation = launch(start = CoroutineStart.UNDISPATCHED) {
            try { awaitCancellation() } finally { read.cancel() }
        }
        try { serveOwned(call, id, head, rest, read) }
        finally {
            read.cancel()
            cancellation.cancel()
            synchronized(sessions) { owner?.reads?.remove(read) }
        }
    }

    private suspend fun serveOwned(call: ApplicationCall, id: String, head: Boolean, rest: String?, read: RelayRead) {
        val (sessionId, registered) = lookup(id) ?: run { call.respond(HttpStatusCode.NotFound, ""); return }
        val resource = when {
            rest == null && !registered.directory -> {
                val query = call.request.uri.substringAfter('?', "")
                if (query.isEmpty()) registered else reloadURL(registered.url, query)?.let { Resource(it, registered.headers) }
            }
            rest != null && registered.directory -> under(registered.url, rest)?.let { Resource(it, registered.headers) }
            else -> null
        } ?: run { call.respond(HttpStatusCode.NotFound, ""); return }
        // A manifest is rewritten whole: the player's range (ffmpeg asks for
        // bytes=0-) is not forwarded for one.
        val range = call.request.headers["Range"]?.takeIf { rangePattern.matches(it) }
            ?.takeIf { ManifestRewriter.kind(resource.url, null) == null }
        var response = try {
            withContext(Dispatchers.IO) { open(resource, head, range, read) }
        } catch (failure: Exception) {
            if (failure is kotlinx.coroutines.CancellationException) throw failure
            DaemonLog.warn("relay.upstream_failed", mapOf("error" to failure.javaClass.simpleName))
            call.respond(HttpStatusCode.BadGateway, ""); return
        }
        val encoding = response.header("Content-Encoding")?.lowercase(Locale.ROOT)
        val manifest = ManifestRewriter.kind(response.request.url.toString(), response.header("Content-Type"))
            ?: ManifestRewriter.kind(resource.url, response.header("Content-Type"))
        val refused = when {
            encoding != null && encoding != "identity" -> HttpStatusCode.BadGateway
            else -> null
        }
        if (refused != null) {
            response.close()
            DaemonLog.warn("relay.refused", mapOf("status" to refused.value))
            call.respond(refused, ""); return
        }
        if (manifest != null && response.code == 206) {
            // Recognised only by its content type: fetch it whole.
            response.close()
            response = try {
                withContext(Dispatchers.IO) { open(resource, head, null, read) }
            } catch (failure: Exception) {
                if (failure is kotlinx.coroutines.CancellationException) throw failure
                call.respond(HttpStatusCode.BadGateway, ""); return
            }
        }
        if (manifest != null && head && response.code == 200) {
            // A HEAD carries no body to rewrite: answer with the manifest type
            // and no length (the rewritten size is unknown until it is read).
            response.close()
            call.respond(object : OutgoingContent.NoContent() {
                override val status = HttpStatusCode.OK
                override val contentType = manifestType(manifest)
            })
            return
        }
        if (manifest != null && response.code == 200) {
            serveManifest(call, response, manifest, sessionId, id, resource, head)
            return
        }
        if (manifest != null) {
            response.close()
            call.respond(if (response.code in setOf(200, 206)) HttpStatusCode.UnsupportedMediaType else HttpStatusCode.fromValue(response.code), "")
            return
        }
        val status = HttpStatusCode.fromValue(response.code)
        val length = response.header("Content-Length")?.toLongOrNull()?.takeIf { it >= 0 }
        val type = response.header("Content-Type")?.let { runCatching { ContentType.parse(it) }.getOrNull() }
        val extra = Headers.build { passedThrough.forEach { name -> response.header(name)?.let { append(name, it) } } }
        // Error statuses carry no upstream body: nothing a provider page says
        // is forwarded to the player.
        if (head || response.code !in setOf(200, 206)) {
            response.close()
            call.respond(object : OutgoingContent.NoContent() {
                override val status = status
                override val headers = extra
                override val contentType = type
                override val contentLength = if (head) length else 0L
            })
            return
        }
        try {
            call.respond(object : OutgoingContent.WriteChannelContent() {
                override val status = status
                override val headers = extra
                override val contentType = type
                override val contentLength = length
                override suspend fun writeTo(channel: ByteWriteChannel) = withContext(Dispatchers.IO) {
                    // Closing the response cancels the upstream transfer when the
                    // player disconnects or seeks elsewhere.
                    streaming(id, open = true)
                    try {
                        response.use {
                            val input = it.body.byteStream()
                            val buffer = ByteArray(BUFFER_BYTES)
                            var remaining = length ?: Long.MAX_VALUE
                            while (remaining > 0) {
                                val read = input.read(buffer, 0, minOf(buffer.size.toLong(), remaining).toInt())
                                if (read < 0) break
                                channel.writeFully(buffer, 0, read)
                                // Without this the server holds about 1 MB
                                // before the player sees its first byte.
                                channel.flush()
                                remaining -= read
                            }
                        }
                    } finally {
                        streaming(id, open = false)
                    }
                }
            })
        } catch (t: Throwable) {
            response.close()
            throw t
        }
    }

    /** Only LL-HLS control fields may augment a registered root URL. Signed
     * provider query bytes stay intact; an existing field is never replaced. */
    internal fun reloadURL(url: String, query: String): String? {
        if (query.length > 256) return null
        val fields = query.split('&')
        val allowed = Regex("(?:_HLS_msn|_HLS_part)=[0-9]{1,20}|_HLS_skip=(?:YES|v2)")
        if (fields.any { !allowed.matches(it) }) return null
        val names = fields.map { it.substringBefore('=') }
        if (names.distinct().size != names.size) return null
        val uri = URI(url)
        val existing = uri.rawQuery.orEmpty().split('&').map { it.substringBefore('=') }
        if (names.any { it in existing }) return null
        val prefix = url.substringBefore('#')
        val hasQuery = !uri.rawQuery.isNullOrEmpty()
        val separator = if (hasQuery) "&" else if (prefix.endsWith('?')) "" else "?"
        return prefix + separator + query
    }

    private fun manifestType(kind: ManifestRewriter.Kind): ContentType =
        ContentType.parse(if (kind == ManifestRewriter.Kind.HLS) "application/vnd.apple.mpegurl" else "application/dash+xml")

    /** A manifest is read whole (bounded), rewritten and served as text. */
    private suspend fun serveManifest(call: ApplicationCall, response: Response, kind: ManifestRewriter.Kind, sessionId: String, resourceId: String,
                                      resource: Resource, head: Boolean) {
        val manifestUrl = response.request.url.toString()
        val text = withContext(Dispatchers.IO) {
            response.use {
                val source = it.body.source()
                if (source.request(MAX_MANIFEST_BYTES + 1)) null else source.readUtf8()
            }
        }
        val bytes = text?.let {
            if (it.length > LARGE_MANIFEST) largeRewrite.withPermit { rewriteManifest(it, kind, manifestUrl, sessionId, resourceId, resource) }
            else rewriteManifest(it, kind, manifestUrl, sessionId, resourceId, resource)
        }
        if (bytes == null) { call.respond(HttpStatusCode.UnsupportedMediaType, ""); return }
        call.respond(object : OutgoingContent.ByteArrayContent() {
            override val status = HttpStatusCode.OK
            // Always the manifest type: the relay path has no extension, and
            // players recognise a playlist only by one or the other.
            override val contentType = manifestType(kind)
            override val contentLength = bytes.size.toLong()
            override fun bytes(): ByteArray = if (head) ByteArray(0) else bytes
        })
    }

    /** The manifest as the player reads it, or null when it can't be relayed. */
    private fun rewriteManifest(text: String, kind: ManifestRewriter.Kind, manifestUrl: String, sessionId: String, resourceId: String,
                                resource: Resource): ByteArray? {
        return try {
            val rolling = kind == ManifestRewriter.Kind.HLS && !text.contains("#EXT-X-ENDLIST")
            val window = Regex("#EXTINF:([0-9.]+)").findAll(text).sumOf { match -> match.groupValues[1].toDoubleOrNull() ?: 0.0 }
            // Fallback expiry for mappings that could not retire while
            // read. Current/previous generations and active reads stay
            // protected; master/unknown playlists never opt into expiry.
            val retention = when {
                rolling && window > 0 -> maxOf(60_000L, (window * 3_000).toLong())
                kind == ManifestRewriter.Kind.DASH -> ManifestRewriter.dynamicWindowMs(text)?.let { milliseconds -> maxOf(60_000L, milliseconds * 3) }
                else -> null
            }
            if (retention != null) {
                val keys = HashSet<String>()
                // Discover the whole next generation before retiring any
                // path: a later reference in this manifest may still need it.
                ManifestRewriter.rewrite(kind, text, manifestUrl) { url ->
                    keys += directoryKey(url, resource.headers, resource.url)
                    if (keys.size > MAX_DIRECTORIES) throw RejectedMediaResourceException("directories")
                    // Nobody is sent this text: full addresses would only
                    // count against the size a rewritten manifest may have.
                    url.substringAfterLast('/')
                }
                // A stable requested playlist may redirect to a new directory
                // on every refresh. Its owner is the requested resource;
                // relative references still resolve against the final URL.
                advanceManifestWindow(sessionId, resourceId + "\n" + URI(resource.url).rawPath, keys)
            }
            ManifestRewriter.rewrite(kind, text, manifestUrl) { url -> pathFor(sessionId, url, resource.headers, resource.url, retention) }.toByteArray()
        } catch (failure: Exception) {
            if (failure !is ManifestRewriter.Unsupported && failure !is RejectedMediaResourceException && failure !is IllegalArgumentException) throw failure
            DaemonLog.warn("relay.manifest_refused", mapOf("kind" to kind.name, "reason" to (failure.message ?: failure.javaClass.simpleName)))
            null
        }
    }
}
