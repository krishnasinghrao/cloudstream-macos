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
 * rewrites text inside a value (LIB-02).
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
}
