package com.lagradost.cloudstream3.utils

import com.sun.net.httpserver.HttpServer
import kotlinx.coroutines.runBlocking
import java.net.InetSocketAddress
import java.util.Collections
import javax.crypto.Cipher
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertTrue

class M3u8HelperTest {
    private lateinit var server: HttpServer
    private lateinit var host: String
    private val requestedPaths: MutableList<String> = Collections.synchronizedList(mutableListOf())
    private val segment = ByteArray(256) { (it or 0x80).toByte() }
    private val routes: MutableMap<String, ByteArray> = Collections.synchronizedMap(mutableMapOf())

    @BeforeTest
    fun setUp() {
        server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        host = "127.0.0.1:${server.address.port}"
        server.createContext("/") { exchange ->
            val path = exchange.requestURI.path
            requestedPaths += path
            val body = when (path) {
                "/a/b/index.m3u8" -> playlist(key = null).encodeToByteArray()
                "/a/b/encrypted.m3u8" -> playlist(key = "/keys/k.bin").encodeToByteArray()
                "/a/b/seg0.ts", "/root/seg1.ts", "/proto/seg2.ts" -> segment
                "/keys/k.bin" -> ByteArray(16)
                else -> routes[path]
            }
            val bytes = body ?: "404 not found".encodeToByteArray()
            exchange.sendResponseHeaders(if (body == null) 404 else 200, bytes.size.toLong())
            exchange.responseBody.use { it.write(bytes) }
        }
        server.start()
    }

    @AfterTest
    fun tearDown() {
        server.stop(0)
    }

    private fun playlist(key: String?): String = buildString {
        appendLine("#EXTM3U")
        appendLine("#EXT-X-TARGETDURATION:10")
        if (key != null) appendLine("#EXT-X-KEY:METHOD=AES-128,URI=\"$key\"")
        appendLine("#EXTINF:10.0,")
        appendLine("seg0.ts")
        appendLine("#EXTINF:10.0,")
        appendLine("/root/seg1.ts")
        appendLine("#EXTINF:10.0,")
        appendLine("//$host/proto/seg2.ts")
        appendLine("#EXT-X-ENDLIST")
    }

    private fun resource(name: String) = requireNotNull(javaClass.getResourceAsStream("/$name")).use { it.readBytes() }

    /** The app's tests read the same file: what comes out here is what its player gets. */
    @Test
    fun aStreamWithSeveralQualitiesStaysWhole() = runBlocking {
        routes["/show/master.m3u8"] = resource("several-qualities.m3u8")
        val address = "http://$host/show/master.m3u8"
        val links = M3u8Helper.generateM3u8("site", address, "http://$host/", headers = mapOf("X-Own" to "1"))
        assertEquals(listOf(address to 1080), links.map { it.url to it.quality })
        assertEquals("1", links.single().headers["X-Own"])

        // One by one only those that have their sound, and here that is apart.
        val stream = M3u8Helper.M3u8Stream(address)
        assertEquals(listOf(address), M3u8Helper2.m3u8Generation(stream, returnThis = false).map { it.streamUrl })
        routes["/show/muxed.m3u8"] = String(resource("several-qualities.m3u8")).replace(Regex("#EXT-X-MEDIA:.*\n|,AUDIO=\"sound\""), "").encodeToByteArray()
        val muxed = M3u8Helper2.m3u8Generation(M3u8Helper.M3u8Stream("http://$host/show/muxed.m3u8"), returnThis = false)
        assertEquals(setOf(360, 720, 1080), muxed.map { it.quality }.toSet())
        assertTrue(muxed.all { it.streamUrl.endsWith("/index.m3u8") })
    }

    @Test
    fun aPlaylistOfPiecesKeepsItsQualityAndAnythingElseIsLeftOut() = runBlocking {
        val pieces = M3u8Helper.M3u8Stream("http://$host/a/b/index.m3u8", quality = 720)
        assertEquals(listOf(pieces), M3u8Helper2.m3u8Generation(pieces))
        routes["/page.html"] = "<html></html>".encodeToByteArray()
        assertEquals(emptyList(), M3u8Helper2.m3u8Generation(M3u8Helper.M3u8Stream("http://$host/page.html")))
    }

    @Test
    fun hslLazyResolvesSegmentUrlsAgainstPlaylistUrl() = runBlocking {
        val data = M3u8Helper2.hslLazy(
            M3u8Helper.M3u8Stream("http://$host/a/b/index.m3u8?token=abc"),
            requireAudio = false,
        )

        assertEquals(
            listOf(
                "http://$host/a/b/seg0.ts",
                "http://$host/root/seg1.ts",
                "http://$host/proto/seg2.ts",
            ),
            data.allTsLinks.map { it.url },
        )
        for (index in 0 until data.size) {
            assertContentEquals(segment, data.resolveLink(index))
        }
    }

    @Test
    fun hslLazyResolvesKeyUrlAgainstPlaylistUrl() = runBlocking {
        M3u8Helper2.hslLazy(
            M3u8Helper.M3u8Stream("http://$host/a/b/encrypted.m3u8"),
            requireAudio = false,
        )

        assertTrue("/keys/k.bin" in requestedPaths, "requested: $requestedPaths")
    }

    // The IV is the hex after IV= (left-padded to 16 bytes) whatever
    // follows it; without one, segment i of a playlist whose
    // EXT-X-MEDIA-SEQUENCE is S uses S + i (RFC 8216 §5.2).

    private val aesKey = ByteArray(16) { 0x2A }

    private fun encrypted(iv: ByteArray): ByteArray =
        Cipher.getInstance("AES/CBC/PKCS5Padding").run {
            init(Cipher.ENCRYPT_MODE, SecretKeySpec(aesKey, "AES"), IvParameterSpec(iv))
            doFinal(segment)
        }

    private fun sequenceIv(n: Long) = ByteArray(16) { i -> if (i < 8) 0 else (n ushr (8 * (15 - i))).toByte() }

    /** Serves `/enc/<name>.m3u8` with two segments, the first encrypted with [ivs] (0) and the second with (1). */
    private fun encryptedPlaylist(name: String, keyAttributes: String, ivs: List<ByteArray>, mediaSequence: Long? = null): String {
        routes["/enc/key.bin"] = aesKey
        routes["/enc/$name.m3u8"] = buildString {
            appendLine("#EXTM3U")
            appendLine("#EXT-X-TARGETDURATION:10")
            if (mediaSequence != null) appendLine("#EXT-X-MEDIA-SEQUENCE:$mediaSequence")
            appendLine("#EXT-X-KEY:METHOD=AES-128,URI=\"/enc/key.bin\"$keyAttributes")
            ivs.forEachIndexed { i, iv ->
                routes["/enc/$name-$i.ts"] = encrypted(iv)
                appendLine("#EXTINF:10.0,")
                appendLine("$name-$i.ts")
            }
            appendLine("#EXT-X-ENDLIST")
        }.encodeToByteArray()
        return "http://$host/enc/$name.m3u8"
    }

    private fun assertDecrypts(url: String) = runBlocking {
        val data = M3u8Helper2.hslLazy(M3u8Helper.M3u8Stream(url), requireAudio = false)
        assertEquals(2, data.size)
        for (index in 0 until data.size) {
            assertContentEquals(segment, data.resolveLink(index), "segment $index")
        }
    }

    @Test
    fun anIvFollowedByOtherAttributesIsRead() {
        val iv = ByteArray(16) { it.toByte() }
        assertDecrypts(encryptedPlaylist("keyformat", ",IV=0x000102030405060708090A0B0C0D0E0F,KEYFORMAT=\"identity\"", listOf(iv, iv)))
    }

    @Test
    fun aShortIvIsLeftPadded() {
        val iv = ByteArray(16).also { it[15] = 0x1F }
        assertDecrypts(encryptedPlaylist("short", ",IV=0x1f", listOf(iv, iv)))
    }

    @Test
    fun withoutAnIvEachSegmentUsesItsMediaSequenceNumber() {
        assertDecrypts(encryptedPlaylist("sequence", "", listOf(sequenceIv(5), sequenceIv(6)), mediaSequence = 5))
        assertDecrypts(encryptedPlaylist("first", "", listOf(sequenceIv(0), sequenceIv(1))))
    }
}
