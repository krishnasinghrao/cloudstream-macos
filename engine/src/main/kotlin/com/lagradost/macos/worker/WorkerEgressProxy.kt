package com.lagradost.macos.worker

import com.lagradost.cloudstream3.app
import com.lagradost.macos.DaemonLog
import com.lagradost.macos.network.LocalNetwork
import kotlinx.serialization.Serializable
import java.io.DataInputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.HexFormat
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.Semaphore
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/** How a worker reaches the network: the engine's egress proxy (sent in INIT, never on argv). */
@Serializable
internal data class EgressSettings(val host: String, val port: Int, val username: String, val password: String)

/**
 * The only way out of a sandboxed worker.
 * The worker sandbox allows TCP to this one loopback port and nothing else;
 * inside, a ProxySelector sends every connection here. This SOCKS5 server
 * (RFC 1928, username/password RFC 1929, CONNECT only) resolves names with the
 * engine's own resolver (the user's DNS-over-HTTPS setting) and connects only
 * to public addresses off this Mac's own network: loopback, private,
 * link-local, CGNAT, multicast and documentation ranges are refused, so an
 * extension reaches neither this Mac's services nor the local network. It
 * connects directly, never through the system proxy, so the address check
 * always applies (as for the media relay).
 *
 * Each worker process signs in with a credential of its own ([issue]), which
 * bounds its connections, so that one extension can't use up the proxy for all
 * others, and ends with it ([revoke]). A connection that has not signed in
 * yet belongs to nobody, so it takes none of [maxConnections]: it has
 * [handshakeTimeoutMs] in all, and past [maxUnsigned] of them the oldest is
 * closed. A client that signs in needs a few milliseconds, so the ones closed
 * are those that hold on to theirs.
 */
internal class WorkerEgressProxy(
    private val addressAllowed: (InetAddress) -> Boolean = LocalNetwork::allows,
    private val resolve: (String) -> List<InetAddress> = { host -> app.baseClient.dns.lookup(host) },
    private val maxConnections: Int = MAX_CONNECTIONS,
    /** A tunnel with no bytes in either direction for this long is closed, freeing its slot. */
    private val idleTimeoutMs: Long = TUNNEL_IDLE_MS,
    /** The same once the worker's side of the tunnel has ended and only a reply can still come. */
    private val replyIdleTimeoutMs: Long = REPLY_IDLE_MS,
    /** Connections one worker's credential may hold at once. */
    private val perWorkerLimit: Int = MAX_PER_WORKER,
    /** Connections still signing in, whoever opened them. */
    private val maxUnsigned: Int = MAX_UNSIGNED,
    private val handshakeTimeoutMs: Long = HANDSHAKE_TIMEOUT_MS,
) : AutoCloseable {
    private val server = ServerSocket().apply { bind(InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 128) }
    /** One user of the proxy; [active] counts its connections and [open] holds their sockets, each with the time of its last byte. */
    private class Credential(val owner: String, val password: String, val limit: Int) {
        val active = AtomicInteger()
        val open = ConcurrentHashMap<Socket, AtomicLong>()
        val lastSaturationLog = AtomicLong(0)
        @Volatile var revoked = false
    }

    private val username = "worker"
    private val password = secret(32)
    /** By user name. The built-in one serves the app's web content and the engine's own checks. */
    private val credentials = ConcurrentHashMap(mapOf(username to Credential("engine", password, maxConnections)))
    /** Compared with when the user name is unknown, so that both refusals take the same time. */
    private val unknown = Credential("unknown", secret(32), 0)
    /** Held by signed-in connections only. */
    private val slots = Semaphore(maxConnections)
    /** Connections still signing in, oldest first; guards itself. */
    private val unsigned = LinkedHashSet<Socket>()
    private val pool = Executors.newCachedThreadPool { task -> Thread(task, "worker-egress").apply { isDaemon = true } }
    /** Closes connections whose handshake takes too long; drops what is scheduled after [close]. */
    private val deadlines = ScheduledThreadPoolExecutor(1, { task -> Thread(task, "worker-egress-deadlines").apply { isDaemon = true } },
        ThreadPoolExecutor.DiscardPolicy()).apply { removeOnCancelPolicy = true }
    /** Refusals since start (diagnostics and tests). */
    val refused = AtomicLong()
    private val lastSaturationLog = AtomicLong(0)
    val port: Int get() = server.localPort
    val settings: EgressSettings get() = settings(username, password)

    private fun settings(username: String, password: String) =
        EgressSettings(InetAddress.getLoopbackAddress().hostAddress, port, username, password)

    private fun secret(bytes: Int) = HexFormat.of().formatHex(ByteArray(bytes).also(SecureRandom()::nextBytes))

    /** A credential for one worker process of [owner] (its installation), valid until [revoke]. */
    fun issue(owner: String): EgressSettings {
        val credential = Credential(owner, secret(32), perWorkerLimit)
        val name = secret(16)
        credentials[name] = credential
        return settings(name, credential.password)
    }

    /** Refuses [settings] from now on and closes the connections it still holds. */
    fun revoke(settings: EgressSettings) {
        val credential = credentials.remove(settings.username) ?: return
        credential.revoked = true
        credential.open.keys.forEach { runCatching { it.close() } }
    }

    /**
     * After a change of network: closes every connection over which nothing has
     * come or gone for [quietMs]. Its other end is on the network that is gone,
     * and whoever waits for it would wait out its own time limit.
     */
    fun dropQuiet(quietMs: Long = 1_000) {
        val since = System.currentTimeMillis() - quietMs
        credentials.values.forEach { credential ->
            credential.open.entries.filter { it.value.get() <= since }.forEach { runCatching { it.key.close() } }
        }
    }

    init {
        Thread({ acceptLoop() }, "worker-egress-accept").apply { isDaemon = true }.start()
    }

    private fun acceptLoop() {
        while (!server.isClosed) {
            val client = try { server.accept() } catch (_: IOException) { break }
            val oldest = synchronized(unsigned) {
                unsigned += client
                if (unsigned.size > maxUnsigned) unsigned.first().also(unsigned::remove) else null
            }
            oldest?.let { runCatching { it.close() } }
            pool.execute {
                // A worker that hangs up mid-handshake or mid-tunnel is routine:
                // the socket is closed by serve(); nothing to report.
                try { serve(client) } catch (_: IOException) { }
            }
        }
    }

    private fun serve(client: Socket) {
        client.use { socket ->
            val input = DataInputStream(socket.getInputStream())
            val output = socket.getOutputStream()
            val credential = signIn(socket, input, output) ?: return
            if (credential.active.incrementAndGet() > credential.limit) {
                credential.active.decrementAndGet()
                logSaturation(credential)
                return
            }
            try {
                if (!slots.tryAcquire()) return logSaturation()
                try { tunnel(credential, socket, input, output) } finally { slots.release() }
            } finally { credential.active.decrementAndGet() }
        }
    }

    /** [authenticate] within [handshakeTimeoutMs]: a limit on each read alone lets a client that sends byte by byte stay for hours. */
    private fun signIn(socket: Socket, input: DataInputStream, output: OutputStream): Credential? {
        val deadline = deadlines.schedule({ runCatching { socket.close() } }, handshakeTimeoutMs, TimeUnit.MILLISECONDS)
        try {
            return authenticate(input, output)
        } finally {
            deadline.cancel(false)
            synchronized(unsigned) { unsigned -= socket }
        }
    }

    /** The caller only sees a connection closed; say why, at most once a minute. */
    private fun logSaturation() {
        val now = System.currentTimeMillis()
        val last = lastSaturationLog.get()
        if (now - last >= 60_000 && lastSaturationLog.compareAndSet(last, now)) {
            DaemonLog.warn("worker.egress_saturated", mapOf("slots" to maxConnections))
        }
    }

    /** The caller only sees a connection closed; say why, at most once a minute for each worker. */
    private fun logSaturation(credential: Credential) {
        val now = System.currentTimeMillis()
        val last = credential.lastSaturationLog.get()
        if (now - last >= 60_000 && credential.lastSaturationLog.compareAndSet(last, now)) {
            DaemonLog.warn("worker.egress_worker_saturated", mapOf("installation" to credential.owner, "limit" to credential.limit))
        }
    }

    /** Runs [block] while [socket] is one that [revoke] and [dropQuiet] close. */
    private inline fun held(credential: Credential, socket: Socket, activity: AtomicLong, block: () -> Unit) {
        credential.open[socket] = activity
        try {
            // Revoked just before the socket was listed: nobody else closes it.
            if (!credential.revoked) block()
        } finally { credential.open -= socket }
    }

    private fun tunnel(credential: Credential, socket: Socket, input: DataInputStream, output: OutputStream) {
        val activity = AtomicLong(System.currentTimeMillis())
        held(credential, socket, activity) {
            socket.soTimeout = REQUEST_TIMEOUT_MS
            val target = readConnect(input, output) ?: return
            val (upstream, refusal) = connect(target, credential.owner)
            if (upstream == null) {
                refused.incrementAndGet()
                reply(output, refusal)
                return
            }
            upstream.use { remote -> held(credential, remote, activity) {
                reply(output, REPLY_SUCCEEDED)
                // A tunnel used to hold its slot until both peers closed it, so
                // an upstream that vanished (a NAT or Wi-Fi drop, no FIN) kept
                // it forever and enough of them refused every new connection.
                // Reads now wake up periodically; the tunnel closes once neither
                // direction has moved for idleTimeoutMs. Keepalive detects dead
                // peers below that.
                val replyIdleMs = minOf(replyIdleTimeoutMs, idleTimeoutMs)
                val poll = replyIdleMs.coerceIn(1, IDLE_POLL_MS).toInt()
                socket.soTimeout = poll
                remote.soTimeout = poll
                runCatching { socket.keepAlive = true }
                runCatching { remote.keepAlive = true }
                // Each chunk is written as soon as it is read: holding small
                // writes back for an ACK (Nagle) only delays TLS handshakes
                // and request headers passing through the tunnel.
                runCatching { socket.tcpNoDelay = true }
                runCatching { remote.tcpNoDelay = true }
                activity.set(System.currentTimeMillis())
                val sent = AtomicBoolean()
                // The reply direction closes both on an error or an idle timeout.
                val back = pool.submit {
                    if (!pipe(remote.getInputStream(), output, socket, activity) { if (sent.get()) replyIdleMs else idleTimeoutMs }) {
                        runCatching { socket.close() }
                        runCatching { remote.close() }
                    }
                }
                try {
                    // Once the worker has sent everything (a half-close),
                    // the origin may still be answering: wait for the reply,
                    // which ends at its EOF, an error or the idle timeout. A
                    // worker that gave up and closed its socket looks the same
                    // from here, so that timeout is short: dozens of tunnels to
                    // hosts that never answer would use up its connections.
                    if (pipe(input, remote.getOutputStream(), remote, activity) { idleTimeoutMs }) {
                        activity.set(System.currentTimeMillis())
                        sent.set(true)
                        runCatching { back.get() }
                    }
                } finally {
                    runCatching { socket.close() }
                    runCatching { remote.close() }
                    back.cancel(true)
                    runCatching { back.get() }
                }
            } }
        }
    }

    /** Greeting, then RFC 1929 username/password: the credential signed in with, or null. */
    private fun authenticate(input: DataInputStream, output: OutputStream): Credential? {
        if (input.readUnsignedByte() != 5) return null
        val methods = ByteArray(input.readUnsignedByte()).also(input::readFully)
        if (USER_PASSWORD !in methods) {
            output.write(byteArrayOf(5, NO_ACCEPTABLE.toByte())); output.flush()
            return null
        }
        output.write(byteArrayOf(5, USER_PASSWORD)); output.flush()
        if (input.readUnsignedByte() != 1) return null
        val user = ByteArray(input.readUnsignedByte()).also(input::readFully)
        val pass = ByteArray(input.readUnsignedByte()).also(input::readFully)
        val named = credentials[String(user, Charsets.ISO_8859_1)]
        val matches = MessageDigest.isEqual(pass, (named ?: unknown).password.toByteArray())
        val credential = named?.takeIf { matches }
        output.write(byteArrayOf(1, if (credential != null) 0 else 1)); output.flush()
        return credential
    }

    /** A CONNECT target: a name to resolve, or an address the worker already resolved. */
    private class Target(val host: String?, val address: InetAddress?, val port: Int)

    /** CONNECT request; any other command or address type is refused. */
    private fun readConnect(input: DataInputStream, output: OutputStream): Target? {
        if (input.readUnsignedByte() != 5) return null
        val command = input.readUnsignedByte()
        input.readUnsignedByte() // reserved
        var host: String? = null
        var address: InetAddress? = null
        when (input.readUnsignedByte()) {
            1 -> address = InetAddress.getByAddress(ByteArray(4).also(input::readFully))
            3 -> host = String(ByteArray(input.readUnsignedByte()).also(input::readFully), Charsets.US_ASCII)
            4 -> address = InetAddress.getByAddress(ByteArray(16).also(input::readFully))
            else -> { reply(output, REPLY_ADDRESS_UNSUPPORTED); return null }
        }
        val port = input.readUnsignedShort()
        if (command != CONNECT) { reply(output, REPLY_COMMAND_UNSUPPORTED); return null }
        if (port == 0 || (host != null && (host.isEmpty() || host.length > 253 || host.any { it <= ' ' }))) {
            reply(output, REPLY_NOT_ALLOWED); return null
        }
        return Target(host, address, port)
    }

    /**
     * Resolves names with the engine's resolver; no socket unless every
     * address is public and one answers. The refusal's reply code: "host
     * unreachable" only for a name that didn't resolve, so the worker can tell
     * a dead or blocked site from a refused address; "not allowed"
     * otherwise.
     */
    private fun connect(target: Target, owner: String): Pair<Socket?, Int> {
        val port = target.port
        val lookup = target.address?.let { Result.success(listOf(it)) } ?: runCatching { resolve(requireNotNull(target.host)) }
        val addresses = lookup.getOrNull().orEmpty()
        if (addresses.isEmpty() || addresses.any { !addressAllowed(it) }) {
            // For a name that didn't resolve, why (never the name): the
            // resolver's answer, or that it couldn't be reached.
            val fields = if (addresses.isEmpty()) mapOf("reason" to "unresolved",
                "dns" to com.lagradost.macos.network.unresolvedKind(lookup.exceptionOrNull()))
            else mapOf("reason" to "restricted address")
            DaemonLog.info("worker.egress_refused", fields + ("installation" to owner))
            return null to if (addresses.isEmpty()) REPLY_HOST_UNREACHABLE else REPLY_NOT_ALLOWED
        }
        val timeouts = connectTimeouts(addresses.size)
        for ((index, address) in addresses.withIndex()) {
            val socket = Socket()
            try {
                socket.connect(InetSocketAddress(address, port), timeouts[index])
                return socket to REPLY_SUCCEEDED
            } catch (_: IOException) {
                runCatching { socket.close() }
            }
        }
        return null to REPLY_NOT_ALLOWED
    }

    private fun reply(output: OutputStream, code: Int) {
        runCatching {
            output.write(byteArrayOf(5, code.toByte(), 0, 1, 0, 0, 0, 0, 0, 0))
            output.flush()
        }
    }

    /**
     * One direction of a tunnel. [activity] is shared by both: a busy download keeps an idle upload alive.
     * [idleLimitMs] is asked at each check, as it changes while the tunnel is open.
     * True when [from] reached its end (passed on as a half-close); false on an error or an idle timeout.
     */
    private fun pipe(from: InputStream, to: OutputStream, toSocket: Socket, activity: AtomicLong, idleLimitMs: () -> Long): Boolean {
        val buffer = ByteArray(BUFFER_BYTES)
        try {
            while (true) {
                val read = try {
                    from.read(buffer)
                } catch (_: SocketTimeoutException) {
                    // The limit first: it drops only after [activity] was renewed.
                    val limit = idleLimitMs()
                    if (System.currentTimeMillis() - activity.get() >= limit) return false
                    continue
                }
                if (read < 0) return true
                activity.set(System.currentTimeMillis())
                to.write(buffer, 0, read)
                to.flush()
            }
        } catch (_: IOException) {
            return false
        } finally {
            runCatching { toSocket.shutdownOutput() }
        }
    }

    override fun close() {
        runCatching { server.close() }
        pool.shutdownNow()
        deadlines.shutdownNow()
        synchronized(unsigned) { unsigned.toList() }.forEach { runCatching { it.close() } }
    }

    companion object {
        const val MAX_CONNECTIONS = 256
        const val MAX_PER_WORKER = 128
        /** Wide enough for every extension of a search connecting in the same moment. */
        const val MAX_UNSIGNED = 128
        private const val HANDSHAKE_TIMEOUT_MS = 5_000L
        /** Each read of a signed-in client's CONNECT request. */
        private const val REQUEST_TIMEOUT_MS = 10_000
        private const val CONNECT_TIMEOUT_MS = 15_000
        /** For an address with another one after it: a host whose first address is dead answers on the next within seconds, not after 15 s. */
        private const val FALLBACK_CONNECT_TIMEOUT_MS = 3_000

        /** Connect timeout for each of [count] addresses, tried in order: short while another remains, the full wait for the last. */
        internal fun connectTimeouts(count: Int): List<Int> =
            List(count) { index -> if (index < count - 1) FALLBACK_CONNECT_TIMEOUT_MS else CONNECT_TIMEOUT_MS }
        /** Longer than any keep-alive OkHttp or WebKit holds an idle connection for (5 min). */
        const val TUNNEL_IDLE_MS = 10 * 60_000L
        const val REPLY_IDLE_MS = 30_000L
        private const val IDLE_POLL_MS = 5_000L
        private const val BUFFER_BYTES = 32 * 1024
        private const val CONNECT = 1
        private const val USER_PASSWORD: Byte = 2
        private const val NO_ACCEPTABLE = 0xff
        private const val REPLY_SUCCEEDED = 0
        private const val REPLY_NOT_ALLOWED = 2
        private const val REPLY_HOST_UNREACHABLE = 4
        private const val REPLY_COMMAND_UNSUPPORTED = 7
        private const val REPLY_ADDRESS_UNSUPPORTED = 8

        /** One per engine, started with the first worker. */
        private val shared: WorkerEgressProxy by lazy { WorkerEgressProxy() }

        /** Tests only: a proxy with its own address rule. */
        @Volatile internal var testOverride: WorkerEgressProxy? = null

        /** The proxy new workers are pointed at. */
        val active: WorkerEgressProxy get() = testOverride ?: shared

        /**
         * The proxy the app routes extension-driven WebKit content through:
         * page loads an extension asks for run in
         * the app, outside the worker sandbox, so they get the same public-only
         * address rule. Its own instance, so a busy page cannot use up the
         * workers' connection budget, with its own password (sent only to the
         * authenticated app).
         */
        private val webContentShared: WorkerEgressProxy by lazy { WorkerEgressProxy() }

        /** Tests only. */
        @Volatile internal var webContentTestOverride: WorkerEgressProxy? = null

        val webContent: WorkerEgressProxy get() = webContentTestOverride ?: webContentShared
    }
}
