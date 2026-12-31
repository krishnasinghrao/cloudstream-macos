package com.lagradost.macos

import com.lagradost.macos.worker.EgressSettings
import com.lagradost.macos.worker.WorkerEgressProxy
import java.io.DataInputStream
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import kotlin.test.*

/** The worker's only route to the network. */
class WorkerEgressProxyTest {
    private val echo = ServerSocket(0, 16, InetAddress.getLoopbackAddress())
    private val listener = Thread {
        while (!echo.isClosed) {
            val client = runCatching { echo.accept() }.getOrNull() ?: break
            Thread { client.use { it.getOutputStream().write("hello-from-origin".toByteArray()) } }.start()
        }
    }.apply { isDaemon = true; start() }

    @AfterTest fun after() = echo.close()

    /** A raw SOCKS5 client, so every byte of the exchange is checked. */
    private fun socks(settings: EgressSettings, host: String?, address: ByteArray?, port: Int,
                      password: String = settings.password): Pair<Int, String> {
        Socket(settings.host, settings.port).use { socket ->
            socket.soTimeout = 5_000
            val output = socket.getOutputStream()
            val input = DataInputStream(socket.getInputStream())
            output.write(byteArrayOf(5, 1, 2)); output.flush()
            assertEquals(5, input.readUnsignedByte())
            assertEquals(2, input.readUnsignedByte(), "username/password is required")
            output.write(byteArrayOf(1, settings.username.length.toByte()) + settings.username.toByteArray() +
                byteArrayOf(password.length.toByte()) + password.toByteArray()); output.flush()
            assertEquals(1, input.readUnsignedByte())
            val auth = input.readUnsignedByte()
            if (auth != 0) return -1 to ""
            val literal = address ?: ByteArray(0)
            val target = if (host != null) byteArrayOf(3, host.length.toByte()) + host.toByteArray() else byteArrayOf(if (literal.size == 4) 1 else 4) + literal
            output.write(byteArrayOf(5, 1, 0) + target + byteArrayOf((port shr 8).toByte(), port.toByte())); output.flush()
            assertEquals(5, input.readUnsignedByte())
            val reply = input.readUnsignedByte()
            input.readFully(ByteArray(8))
            val body = if (reply == 0) String(input.readAllBytes()) else ""
            return reply to body
        }
    }

    @Test fun `public destinations are tunnelled and private ones refused`() {
        val permissive = WorkerEgressProxy(addressAllowed = { true }, resolve = { listOf(InetAddress.getLoopbackAddress()) })
        val strict = WorkerEgressProxy(resolve = { listOf(InetAddress.getLoopbackAddress()) })
        try {
            assertEquals(0 to "hello-from-origin", socks(permissive.settings, "origin.example", null, echo.localPort), "a name resolved by the engine")
            assertEquals(0 to "hello-from-origin", socks(permissive.settings, null, byteArrayOf(127, 0, 0, 1), echo.localPort), "an address literal")
            assertEquals(2, socks(strict.settings, "origin.example", null, echo.localPort).first, "a name resolving to loopback is refused")
            for (literal in listOf(byteArrayOf(127, 0, 0, 1), byteArrayOf(10, 0, 0, 5), byteArrayOf(192.toByte(), 168.toByte(), 1, 1),
                                   byteArrayOf(169.toByte(), 254.toByte(), 169.toByte(), 254.toByte()), byteArrayOf(100, 64, 0, 1))) {
                assertEquals(2, socks(strict.settings, null, literal, 80).first, "private ${literal.joinToString(".") { (it.toInt() and 255).toString() }} is refused")
            }
            assertEquals(2, socks(strict.settings, null, InetAddress.getByName("::1").address, 80).first, "IPv6 loopback is refused")
            assertTrue(strict.refused.get() >= 7)
        } finally {
            permissive.close(); strict.close()
        }
    }

    @Test fun `a wrong password or no authentication is refused before any connection`() {
        val proxy = WorkerEgressProxy(addressAllowed = { true }, resolve = { listOf(InetAddress.getLoopbackAddress()) })
        try {
            assertEquals(-1, socks(proxy.settings, "origin.example", null, echo.localPort, password = "guess").first)
            Socket(proxy.settings.host, proxy.settings.port).use { socket ->
                socket.soTimeout = 5_000
                socket.getOutputStream().write(byteArrayOf(5, 1, 0)); socket.getOutputStream().flush() // offers only "no auth"
                val input = DataInputStream(socket.getInputStream())
                assertEquals(5, input.readUnsignedByte())
                assertEquals(0xff, input.readUnsignedByte(), "no acceptable method")
            }
        } finally { proxy.close() }
    }

    /** Completes a CONNECT to 127.0.0.1:[port] and returns the open tunnel. */
    private fun tunnel(settings: EgressSettings, port: Int): Socket {
        val socket = Socket(settings.host, settings.port)
        socket.soTimeout = 5_000
        val output = socket.getOutputStream()
        val input = DataInputStream(socket.getInputStream())
        output.write(byteArrayOf(5, 1, 2))
        output.write(byteArrayOf(1, settings.username.length.toByte()) + settings.username.toByteArray() +
            byteArrayOf(settings.password.length.toByte()) + settings.password.toByteArray())
        output.write(byteArrayOf(5, 1, 0, 1, 127, 0, 0, 1, (port shr 8).toByte(), port.toByte()))
        output.flush()
        input.readFully(ByteArray(2 + 2))
        assertEquals(5, input.readUnsignedByte())
        assertEquals(0, input.readUnsignedByte(), "tunnel established")
        input.readFully(ByteArray(8))
        return socket
    }

    /**
     * A tunnel once a slot is free. The proxy frees a closed tunnel's slot just
     * after its client sees the close, so the next one may be refused for a
     * moment; a slot that is never freed refuses every attempt.
     */
    private fun tunnelWhenAdmitted(settings: EgressSettings, port: Int): Socket {
        val deadline = System.nanoTime() + 5_000_000_000L
        while (true) {
            try {
                return tunnel(settings, port)
            } catch (refused: IOException) {
                if (System.nanoTime() > deadline) throw refused
                Thread.sleep(20)
            }
        }
    }

    /** An origin that accepts and then, per connection, runs [behaviour]. */
    private fun origin(behaviour: (Socket) -> Unit): ServerSocket = ServerSocket(0, 16, InetAddress.getLoopbackAddress()).also { server ->
        Thread {
            while (!server.isClosed) {
                val client = runCatching { server.accept() }.getOrNull() ?: break
                Thread { runCatching { client.use(behaviour) } }.apply { isDaemon = true }.start()
            }
        }.apply { isDaemon = true }.start()
    }

    @Test fun `a client that hangs up mid-handshake raises nothing and frees its slot`() {
        // An EOF during the greeting escaped serve() as an uncaught
        // exception on a "worker-egress" thread (daemon-stderr.log).
        val uncaught = java.util.concurrent.CopyOnWriteArrayList<Throwable>()
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            if (thread.name == "worker-egress") uncaught += error else previous?.uncaughtException(thread, error)
        }
        val proxy = WorkerEgressProxy(addressAllowed = { true }, resolve = { listOf(InetAddress.getLoopbackAddress()) }, maxConnections = 1)
        try {
            val settings = proxy.settings
            // Greeting cut short. The hang-up reaches the proxy late, as it
            // can on a slow machine, so its only slot stays taken a while.
            val first = Socket(settings.host, settings.port)
            first.getOutputStream().write(byteArrayOf(5)); first.getOutputStream().flush()
            Thread { Thread.sleep(300); first.close() }.start()
            // Credentials cut short, once the proxy has a slot again (until
            // then it closes new connections at once).
            val until = System.currentTimeMillis() + 5_000
            var answered = false
            do {
                answered = runCatching {
                    Socket(settings.host, settings.port).use { socket ->
                        socket.soTimeout = 5_000
                        socket.getOutputStream().write(byteArrayOf(5, 1, 2)); socket.getOutputStream().flush()
                        if (socket.getInputStream().readNBytes(2).size < 2) return@use false
                        socket.getOutputStream().write(byteArrayOf(1)); socket.getOutputStream().flush()
                        true
                    }
                }.getOrDefault(false)
                if (!answered) Thread.sleep(50)
            } while (!answered && System.currentTimeMillis() < until)
            assertTrue(answered, "the proxy answered the second greeting once its slot was free")
            // The only slot is free again, and a full exchange still works.
            var reply = -1 to ""
            val deadline = System.currentTimeMillis() + 5_000
            while (System.currentTimeMillis() < deadline) {
                reply = runCatching { socks(settings, "origin.example", null, echo.localPort) }.getOrDefault(-1 to "")
                if (reply.first == 0) break
                Thread.sleep(50)
            }
            assertEquals(0 to "hello-from-origin", reply)
            Thread.sleep(200)
            assertEquals(emptyList(), uncaught.map { it::class.simpleName }, "no uncaught exception on the proxy's threads")
        } finally {
            proxy.close()
            Thread.setDefaultUncaughtExceptionHandler(previous)
        }
    }

    @Test fun `64 silent clients leave a signed-in one working`() {
        val silent = origin { Thread.sleep(30_000) }
        val proxy = WorkerEgressProxy(addressAllowed = { true }, resolve = { listOf(InetAddress.getLoopbackAddress()) }, maxConnections = 64, maxUnsigned = 64)
        val open = mutableListOf<Socket>()
        try {
            val worker = proxy.issue("honest")
            val before = tunnel(worker, silent.localPort).also { open += it }
            repeat(64) { open += Socket(proxy.settings.host, proxy.settings.port) }
            assertEquals(0 to "hello-from-origin", socks(worker, "origin.example", null, echo.localPort), "they hold none of the slots")
            before.soTimeout = 200
            assertFailsWith<java.net.SocketTimeoutException>("a tunnel that was open stays open") { before.getInputStream().read() }
            // One more than may be signing in: the one that waited longest gave way.
            open[1].soTimeout = 5_000
            assertTrue(ended(open[1]))
            open[64].soTimeout = 200
            assertFalse(ended(open[64]), "the others have the rest of their time")
        } finally {
            open.forEach { it.close() }
            proxy.close(); silent.close()
        }
    }

    /** Whether the proxy closed [socket] within its read timeout. */
    private fun ended(socket: Socket) =
        try { socket.getInputStream().read() == -1 } catch (_: java.net.SocketTimeoutException) { false } catch (_: IOException) { true }

    @Test fun `a client that sends a byte a second is closed within the deadline`() {
        val proxy = WorkerEgressProxy(addressAllowed = { true }, handshakeTimeoutMs = 500)
        try {
            Socket(proxy.settings.host, proxy.settings.port).use { socket ->
                val output = socket.getOutputStream()
                output.write(byteArrayOf(5, 255.toByte())); output.flush() // Announces 255 methods.
                val started = System.nanoTime()
                // Each byte arrives long before a limit on the single read would end it.
                val closed = runCatching { repeat(100) { output.write(0); output.flush(); Thread.sleep(50) } }.isFailure
                assertTrue(closed, "still open after ${(System.nanoTime() - started) / 1_000_000} ms")
            }
            assertEquals(0 to "hello-from-origin", socks(proxy.settings, null, byteArrayOf(127, 0, 0, 1), echo.localPort))
        } finally { proxy.close() }
    }

    @Test fun `an idle tunnel to a silent upstream is closed and frees its slot`() {
        // Accepts, then neither sends nor closes: a peer that vanished without a FIN.
        val silent = origin { Thread.sleep(30_000) }
        val proxy = WorkerEgressProxy(addressAllowed = { true }, maxConnections = 1, idleTimeoutMs = 300)
        try {
            val first = tunnel(proxy.settings, silent.localPort)
            first.use { assertEquals(-1, it.getInputStream().read(), "the proxy closed the idle tunnel") }
            // The only slot is free again: a new tunnel is admitted.
            tunnelWhenAdmitted(proxy.settings, silent.localPort).close()
        } finally {
            proxy.close(); silent.close()
        }
    }

    @Test fun `a tunnel with steady traffic outlives the idle timeout`() {
        val ticking = origin { socket ->
            repeat(10) { socket.getOutputStream().apply { write(it); flush() }; Thread.sleep(100) }
        }
        val proxy = WorkerEgressProxy(addressAllowed = { true }, idleTimeoutMs = 300)
        try {
            tunnel(proxy.settings, ticking.localPort).use { socket ->
                // One direction carries data for ~1 s, three times the idle timeout.
                assertEquals((0 until 10).map { it.toByte() }, socket.getInputStream().readAllBytes().toList())
            }
        } finally {
            proxy.close(); ticking.close()
        }
    }

    /** A worker that half-closes after its request still gets the whole reply. */
    @Test fun `a client that half-closes still receives the full response`() {
        val reply = "reply-after-the-request-ended".repeat(2_000)
        // Answers only once it has read the request to its end, as a peer that waits for EOF does.
        val origin = origin { socket ->
            socket.getInputStream().readAllBytes()
            Thread.sleep(300)
            socket.getOutputStream().apply { write(reply.toByteArray()); flush() }
        }
        val proxy = WorkerEgressProxy(addressAllowed = { true }, idleTimeoutMs = 5_000)
        try {
            tunnel(proxy.settings, origin.localPort).use { socket ->
                socket.getOutputStream().apply { write("request".toByteArray()); flush() }
                socket.shutdownOutput()
                assertEquals(reply, String(socket.getInputStream().readAllBytes()))
            }
        } finally {
            proxy.close(); origin.close()
        }
    }

    /** Waiting for the reply after a half-close is still bounded by the idle timeout. */
    @Test fun `a half-closed tunnel to a silent upstream is closed when idle`() {
        val silent = origin { socket -> socket.getInputStream().readAllBytes(); Thread.sleep(30_000) }
        val proxy = WorkerEgressProxy(addressAllowed = { true }, maxConnections = 1, idleTimeoutMs = 300)
        try {
            tunnel(proxy.settings, silent.localPort).use { socket ->
                socket.getOutputStream().apply { write("request".toByteArray()); flush() }
                socket.shutdownOutput()
                assertEquals(-1, socket.getInputStream().read(), "the proxy closed the idle tunnel")
            }
            tunnelWhenAdmitted(proxy.settings, silent.localPort).close()
        } finally {
            proxy.close(); silent.close()
        }
    }

    @Test fun `a worker that gave up on an origin that never answers gets its connection back`() {
        val silent = origin { Thread.sleep(30_000) }
        // Far from the limit of a tunnel in use: only the shorter one can free it in time.
        val proxy = WorkerEgressProxy(addressAllowed = { true }, idleTimeoutMs = 60_000, replyIdleTimeoutMs = 200, perWorkerLimit = 1)
        try {
            val worker = proxy.issue("patient")
            val waiting = tunnel(worker, silent.localPort)
            Thread.sleep(500)
            assertFailsWith<IOException>("a tunnel still open keeps the longer limit") { tunnel(worker, silent.localPort).close() }
            waiting.close()
            tunnelWhenAdmitted(worker, silent.localPort).close()
        } finally {
            proxy.close(); silent.close()
        }
    }

    @Test fun `one worker at its limit leaves the proxy to the others, and its connections end with it`() {
        val silent = origin { Thread.sleep(30_000) }
        val proxy = WorkerEgressProxy(addressAllowed = { true }, resolve = { listOf(InetAddress.getLoopbackAddress()) }, perWorkerLimit = 2)
        val open = mutableListOf<Socket>()
        try {
            val greedy = proxy.issue("greedy")
            val other = proxy.issue("other")
            assertNotEquals(greedy.username, other.username)
            repeat(2) { open += tunnel(greedy, silent.localPort) }
            assertFailsWith<IOException>("its third connection is closed") { tunnel(greedy, silent.localPort).close() }
            open += tunnel(other, silent.localPort)
            assertEquals(-1, socks(other, "origin.example", null, echo.localPort, password = greedy.password).first, "a password belongs to its user")

            proxy.revoke(greedy)
            for (socket in open.take(2)) {
                val ended = try { socket.getInputStream().read() == -1 } catch (_: java.net.SocketTimeoutException) { false } catch (_: IOException) { true }
                assertTrue(ended, "its open tunnels are closed")
            }
            assertEquals(-1, socks(greedy, "origin.example", null, echo.localPort).first, "its credential is refused")
            assertEquals(0 to "hello-from-origin", socks(other, "origin.example", null, echo.localPort), "the other worker carries on")
            assertEquals(0 to "hello-from-origin", socks(proxy.settings, "origin.example", null, echo.localPort), "so does the built-in user")
        } finally {
            open.forEach { it.close() }
            proxy.close(); silent.close()
        }
    }

    @Test fun `after a network change quiet tunnels are closed, one that moves bytes is not`() {
        val silent = origin { Thread.sleep(30_000) }
        val ticking = origin { socket -> repeat(60) { socket.getOutputStream().apply { write(1); flush() }; Thread.sleep(50) } }
        val proxy = WorkerEgressProxy(addressAllowed = { true })
        try {
            tunnel(proxy.issue("quiet"), silent.localPort).use { quiet ->
                tunnel(proxy.issue("busy"), ticking.localPort).use { busy ->
                    proxy.dropQuiet()
                    quiet.soTimeout = 200
                    assertFalse(ended(quiet), "it has been quiet for less than a second")
                    Thread.sleep(1_200)
                    proxy.dropQuiet()
                    quiet.soTimeout = 5_000
                    assertTrue(ended(quiet))
                    assertEquals(60, busy.getInputStream().readAllBytes().size)
                }
            }
        } finally {
            proxy.close(); silent.close(); ticking.close()
        }
    }

    @Test fun `the JDK client in a worker reaches origins only through the proxy`() {
        val proxy = WorkerEgressProxy(addressAllowed = { true }, resolve = { listOf(InetAddress.getLoopbackAddress()) })
        try {
            val settings = proxy.settings
            java.net.Authenticator.setDefault(object : java.net.Authenticator() {
                override fun getPasswordAuthentication() = java.net.PasswordAuthentication(settings.username, settings.password.toCharArray())
            })
            val socks = java.net.Proxy(java.net.Proxy.Type.SOCKS, InetSocketAddress(settings.host, settings.port))
            Socket(socks).use { socket ->
                socket.connect(InetSocketAddress.createUnresolved("origin.example", echo.localPort), 5_000)
                assertEquals("hello-from-origin", String(socket.getInputStream().readAllBytes()))
            }
        } finally {
            java.net.Authenticator.setDefault(null)
            proxy.close()
        }
    }
}
