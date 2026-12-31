package com.lagradost.cloudstream3.extractors.helper

import com.lagradost.cloudstream3.SubtitleFile
import com.lagradost.cloudstream3.utils.ExtractorLink
import kotlinx.coroutines.runBlocking
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/**
 * `JwPlayerHelper.extractStreamLinks` reads `sources` and `tracks` whether the
 * page writes their keys bare (`file:`) or quoted (`"file":`), and never
 * rewrites text inside a value.
 *
 * The sources are progressive files, so no playlist is fetched.
 */
class JwPlayerHelperTest {
    private val mainUrl = "https://example.com"

    private class Extracted(
        val found: Boolean,
        val links: List<ExtractorLink>,
        val subtitles: List<SubtitleFile>,
    )

    private fun extract(script: String): Extracted = runBlocking {
        val links = mutableListOf<ExtractorLink>()
        val subtitles = mutableListOf<SubtitleFile>()
        val found = JwPlayerHelper.extractStreamLinks(
            script = script,
            sourceName = "Test",
            mainUrl = mainUrl,
            callback = { links += it },
            subtitleCallback = { subtitles += it },
        )
        Extracted(found, links, subtitles)
    }

    private fun Extracted.assertFound(url: String, subtitle: Pair<String, String>? = null) {
        assertTrue(found)
        assertEquals(listOf(url), links.map { it.url })
        assertEquals(listOfNotNull(subtitle), subtitles.map { it.lang to it.url })
    }

    @Test
    fun bareKeys() {
        extract(
            """jwplayer("vplayer").setup({sources: [{file:"https://example.com/v/720.mp4",label:"720p",type:"mp4"}], """ +
                """tracks: [{file:"https://example.com/subs/en.vtt",kind:"captions",label:"English"}]});"""
        ).assertFound(
            "https://example.com/v/720.mp4",
            "English" to "https://example.com/subs/en.vtt",
        )
    }

    @Test
    fun quotedKeys() {
        extract(
            """jwplayer("vplayer").setup({"sources": [{"file":"https://example.com/v/720.mp4","label":"720p","type":"mp4"}], """ +
                """"tracks": [{"file":"https://example.com/subs/en.vtt","kind":"captions","label":"English"}]});"""
        ).assertFound(
            "https://example.com/v/720.mp4",
            "English" to "https://example.com/subs/en.vtt",
        )
    }

    @Test
    fun aValueContainingAKeyNameIsLeftAlone() {
        extract(
            """jwplayer("vplayer").setup({sources: [{file:"https://example.com/file/label/type.mp4",label:"720p"}], """ +
                """tracks: [{file:"https://example.com/file/en.vtt",kind:"captions",label:"English"}]});"""
        ).assertFound(
            "https://example.com/file/label/type.mp4",
            "English" to "https://example.com/file/en.vtt",
        )
    }

    @Test
    fun aValueContainingAKeyAndColonIsLeftAlone() {
        extract(
            """jwplayer("vplayer").setup({sources: [{file:"https://example.com/v/720.mp4",label:"a file: 720p"}], """ +
                """tracks: [{file:"https://example.com/subs/en.vtt",kind:"captions",label:"English, file: label:"}]});"""
        ).assertFound(
            "https://example.com/v/720.mp4",
            "English, file: label:" to "https://example.com/subs/en.vtt",
        )
    }

    @Test
    fun mixedQuotedAndBareKeys() {
        // sourceRegex does not cross line breaks (as upstream), so the arrays stay on one line.
        extract(
            """jwplayer("vplayer").setup({sources: [{ "file": "https:\/\/example.com\/file\/720.mp4", label : "720p", "type":"video/mp4" }], """ +
                """tracks: [{	file: "/subs/en.vtt", "kind": "captions", label: "English" }]});"""
        ).assertFound(
            "https://example.com/file/720.mp4",
            "English" to "https://example.com/subs/en.vtt",
        )
    }

    /** The form in the function's own description: the sources are names of variables. */
    @Test
    fun linksOutsideTheSourcesCountAsFound() {
        val page = extract(
            """
            var links = {
                "hls3": "//cdn.example.com/hls3/01/master.txt",
                "hls4": "/stream/123456/master.m3u8",
            };
            jwplayer("vplayer").setup({
                sources: [{ file: links.hls4 || links.hls3, type: "hls" }],
            });
            """
        )
        assertTrue(page.found)
        assertEquals(
            listOf("https://cdn.example.com/hls3/01/master.txt", "https://example.com/stream/123456/master.m3u8"),
            page.links.map { it.url },
        )
    }

    @Test
    fun aPageWithoutLinksHasNone() {
        assertTrue(!extract("""jwplayer("vplayer").setup({sources: [{ file: links.hls4 }]});""").found)
    }

    /** A signed address or `data:` URI runs to thousands of characters, on a thread with little stack. */
    @Test
    fun aLongValueIsReadOnASmallStack() {
        val file = "https://example.com/v/720.mp4?token=" + "a1b2c3d4\\/".repeat(500)
        val track = "https://example.com/subs/en.vtt?token=" + "a1b2c3d4".repeat(625)
        // The JSON reader starts up on a thread of the usual size.
        bareKeys()
        var failure: Throwable? = null
        Thread(null, {
            failure = runCatching {
                extract(
                    """jwplayer("vplayer").setup({sources: [{file:"$file",label:"720p"}], """ +
                        """tracks: [{file:"$track",kind:"captions",label:"English"}]});"""
                ).assertFound(file.replace("\\/", "/"), "English" to track)
            }.exceptionOrNull()
        }, "small", 512L * 1024).apply { start() }.join()
        failure?.let { throw it }
    }
}
