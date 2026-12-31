package com.lagradost.macos

import com.lagradost.cloudstream3.MainAPI
import com.lagradost.cloudstream3.SubtitleFile
import com.lagradost.cloudstream3.utils.ExtractorLink
import com.lagradost.cloudstream3.utils.newExtractorLink
import com.lagradost.macos.models.AudioTrackDto
import com.lagradost.macos.models.StreamLinkDto
import com.lagradost.macos.models.SubtitleDto
import com.lagradost.macos.worker.RemoteProvider
import okhttp3.HttpUrl.Companion.toHttpUrl
import kotlinx.coroutines.runBlocking
import kotlin.test.*

class MediaResourcePolicyTest {
    /** Resolved links (also partial ones) are kept briefly; each test starts without them. */
    @kotlin.test.AfterTest fun forgetLinks() = ProviderExecutor.invalidateCaches()

    private fun link(url: String = "https://cdn.invalid/v.mp4", playlist: List<String> = emptyList(),
                     audio: List<AudioTrackDto> = emptyList(), headers: Map<String, String> = emptyMap()) =
        StreamLinkDto(url, "Fixture", "fixture", 720, "VIDEO", headers, isPlaylist = playlist.isNotEmpty(), playlist = playlist, audioTracks = audio)

    @Test fun `remote validation preserves signed bytes and rejects privileged URI forms`() {
        val signed = "https://cdn.invalid/v.mp4?sparams=a,b;c&sig=A%2fb+Z%3D&x=%26%3b"
        assertEquals(signed, MediaResourcePolicy.remoteURL(signed))
        for (bad in listOf("/tmp/movie", "file:///tmp/movie", "edl://file:///tmp/movie", "concat:https://a|https://b",
            "data:abc", "pipe:0", "magnet:?xt=urn:x", "https://user:secret@cdn.invalid/video",
            "https:///video", "https://cdn.invalid/%zz", " https://cdn.invalid/video", "https://cdn.invalid/v\r\n")) {
            assertFailsWith<RejectedMediaResourceException>(bad) { MediaResourcePolicy.remoteURL(bad) }
        }
    }

    /** Raw provider URL to what the engine hands on. */
    private val normalizations = listOf(
        "https://files.invalid/[Group] Show - 01 (1080p).mkv" to "https://files.invalid/%5BGroup%5D%20Show%20-%2001%20(1080p).mkv",
        "https://files.invalid/Movie Name 2024.mp4" to "https://files.invalid/Movie%20Name%202024.mp4",
        "https://files.invalid/a|b{c}^d`e\"f<g>h.mp4" to "https://files.invalid/a%7Cb%7Bc%7D%5Ed%60e%22f%3Cg%3Eh.mp4",
        // A path's backslash is a slash to OkHttp and browsers; in a query it is a character.
        "https://files.invalid/dir\\file.mp4?q=a\\b" to "https://files.invalid/dir/file.mp4?q=a%5Cb",
        "https://files.invalid/Ünï 日本.mp4" to "https://files.invalid/%C3%9Cn%C3%AF%20%E6%97%A5%E6%9C%AC.mp4",
        "https://files.invalid/100%.mp4?p=50%" to "https://files.invalid/100%25.mp4?p=50%25",
        "https://files.invalid/v.mp4?name=a b&tag=[x]#t=1 2" to "https://files.invalid/v.mp4?name=a%20b&tag=%5Bx%5D#t=1%202",
        "https://[2001:db8::1]:8443/a b.mp4" to "https://[2001:db8::1]:8443/a%20b.mp4",
        "https://files.invalid/v.mp4\r\n" to "https://files.invalid/v.mp4",
    )

    @Test fun `illegal characters are percent-encoded rather than rejected, as OkHttp sends them`() {
        for ((raw, expected) in normalizations) {
            assertEquals(expected, MediaResourcePolicy.normalizedURL(raw), raw)
            assertEquals(expected, MediaResourcePolicy.normalizedURL(expected), "idempotent: $raw")
            assertEquals(expected, MediaResourcePolicy.remoteURL(expected), "valid: $raw")
            // The same resource as Android's HTTP stack reads the raw spelling.
            val android = raw.toHttpUrl()
            val engine = expected.toHttpUrl()
            assertEquals(android.host, engine.host, raw)
            assertEquals(android.pathSegments, engine.pathSegments, raw)
            assertEquals(android.queryParameterNames.associateWith { android.queryParameterValues(it) },
                engine.queryParameterNames.associateWith { engine.queryParameterValues(it) }, raw)
            assertEquals(android.fragment, engine.fragment, raw)
        }
        // Valid escapes, delimiters and the query's bytes are kept: signatures still match.
        val signed = "https://cdn.invalid/v.mp4?sparams=a,b;c&sig=A%2fb+Z%3D&x=%26%3b"
        assertEquals(signed, MediaResourcePolicy.normalizedURL(signed))
    }

    @Test fun `normalisation grants nothing the policy refuses`() {
        for (bad in listOf("file:///tmp/a b", "/tmp/a b", "https://user:secret@cdn.invalid/a b", "https:///a b",
            "https://cdn.invalid/a\u0000b", "https://cdn.invalid/a\nb", "magnet:?xt=urn:x y", "edl://a b")) {
            assertFailsWith<RejectedMediaResourceException>(bad) { MediaResourcePolicy.remoteURL(MediaResourcePolicy.normalizedURL(bad)) }
        }
        // The host is never rewritten.
        assertEquals("https://cdn.invalid%20x/a", MediaResourcePolicy.normalizedURL("https://cdn.invalid%20x/a"))
        assertEquals("https://a b.invalid/c%20d", MediaResourcePolicy.normalizedURL("https://a b.invalid/c d"))
        assertFailsWith<RejectedMediaResourceException> { MediaResourcePolicy.remoteURL("https://a b.invalid/c%20d") }
    }

    @Test fun `links, segments, audio tracks and subtitles are normalised before validation`() {
        val cleaned = RemoteProvider.cleanLink(link("https://files.invalid/[G] Ep 1.mkv",
            playlist = listOf("https://files.invalid/seg 1.ts"),
            audio = listOf(AudioTrackDto("https://files.invalid/audio [en].m4a"))))
        assertEquals("https://files.invalid/%5BG%5D%20Ep%201.mkv", cleaned.url)
        assertEquals(listOf("https://files.invalid/seg%201.ts"), cleaned.playlist)
        assertEquals("https://files.invalid/audio%20%5Ben%5D.m4a", cleaned.audioTracks.single().url)
        assertEquals("https://subs.invalid/Show%20-%2001.srt",
            RemoteProvider.cleanSubtitle(SubtitleDto("https://subs.invalid/Show - 01.srt", "en")).url)
    }

    @Test fun `worker rejects unsafe root nested subtitle and header resources before cleanup`() {
        for (bad in listOf(link("file:///tmp/sentinel"), link(playlist = listOf("https://cdn.invalid/a", "/tmp/sentinel")),
            link(audio = listOf(AudioTrackDto("data:abc"))), link(headers = mapOf("Cookie" to "secret\r\nInjected: yes")),
            link(headers = mapOf("Bad Name" to "x")), link(audio = listOf(AudioTrackDto("https://a.invalid/a", headers = mapOf("X" to "a\nb")))))) {
            assertFailsWith<RejectedMediaResourceException> { RemoteProvider.cleanLink(bad) }
        }
        assertFailsWith<RejectedMediaResourceException> { RemoteProvider.cleanSubtitle(SubtitleDto("file:///tmp/sentinel", "en")) }
        val valid = link(audio = listOf(AudioTrackDto("https://audio.invalid/a?sig=A%2fb", headers = mapOf("Cookie" to "audio=1"))),
            headers = mapOf("Authorization" to "Bearer fixture", "Referer" to "https://provider.invalid/", "X-Comma" to "a, b"))
        assertEquals(valid, RemoteProvider.cleanLink(valid))
    }

    @Test fun `transport headers are dropped and case duplicates collapse instead of failing the link`() {
        val cleaned = RemoteProvider.cleanLink(link(
            headers = mapOf("Host" to "video.invalid", "Connection" to "keep-alive", "Content-Length" to "7",
                "Proxy-Authorization" to "x", "Cookie" to "one", "cookie" to "two", "Referer" to "https://p.invalid/"),
            audio = listOf(AudioTrackDto("https://a.invalid/a", headers = mapOf("host" to "a.invalid", "Origin" to "https://p.invalid")))))
        assertEquals(mapOf("cookie" to "two", "Referer" to "https://p.invalid/"), cleaned.headers)
        assertEquals(mapOf("Origin" to "https://p.invalid"), cleaned.audioTracks.single().headers)
        // Still validated after normalization: the policy itself keeps rejecting what it always did.
        assertFailsWith<RejectedMediaResourceException> { MediaResourcePolicy.headers(mapOf("Host" to "x")) }
    }

    @Test fun `resource failures are typed terminal and redact secret values`() {
        val error = assertFailsWith<RejectedMediaResourceException> { MediaResourcePolicy.remoteURL("https://user:secret@cdn.invalid/v?sig=secret") }
        val failure = OperationFailures.capture(null, "loadLinks", error).failure
        assertEquals("rejected_media_resource", failure.code)
        assertFalse(failure.retryable)
        assertEquals(422, OperationFailures.status(failure))
        assertFalse(failure.toString().contains("secret"))
        assertFalse(failure.toString().contains("cdn.invalid"))
    }

    @Test fun `legacy provider callback cannot export local resources in batch or streaming`() = runBlocking<Unit> {
        val provider = object : MainAPI() {
            override suspend fun loadLinks(data: String, isCasting: Boolean, subtitleCallback: (SubtitleFile) -> Unit,
                callback: (ExtractorLink) -> Unit): Boolean {
                callback(newExtractorLink("fixture", "Unsafe", "file:///tmp/sentinel?secret=fixture"))
                return true
            }
        }
        val emitted = mutableListOf<StreamLinkDto>()
        val response = ProviderExecutor.loadLinksStreaming(provider, "fixture", emitted::add, {})
        assertTrue(emitted.isEmpty())
        assertTrue(response.links.isEmpty())
        assertEquals("failure", response.outcome)
        assertEquals("rejected_media_resource", response.failures.single().code)
        assertFalse(response.failures.single().retryable)
    }

    @Test fun `a host with an underscore is a host`() {
        val url = "https://cdn_3.Example.com:8443/x.m3u8"
        assertEquals(url, MediaResourcePolicy.remoteURL(url))
        assertEquals("https://cdn_3.example.com:8443", MediaResourcePolicy.origin(java.net.URI(url)))
        assertEquals("http://a_b.example:80", MediaResourcePolicy.origin(java.net.URI("http://a_b.example/x")))
        for (bad in listOf("https://user@cdn_3.example.com/x", "https://cdn_3.example.com:port/x", "https:cdn_3.example.com/x")) {
            assertFailsWith<RejectedMediaResourceException>(bad) { MediaResourcePolicy.remoteURL(bad) }
        }
        assertNotNull(SolveBridge.newTask("https://a_b.example/check").also(SolveBridge::cancel))
        assertEquals("relay(https://cdn_3.example.com/v/a.ts", ManifestRewriter.rewrite(ManifestRewriter.Kind.HLS,
            "#EXTM3U\na.ts", "https://cdn_3.example.com/v/a.m3u8") { "relay($it" }.lines().last())
    }
}
