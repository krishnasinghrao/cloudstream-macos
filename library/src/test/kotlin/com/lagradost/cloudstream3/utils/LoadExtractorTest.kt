package com.lagradost.cloudstream3.utils

import com.lagradost.cloudstream3.SubtitleFile
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

/** One extractor that fails must not take the title's other links with it. */
class LoadExtractorTest {
    private class FailingExtractor(private val failure: Throwable) : ExtractorApi() {
        override val name = "Failing"
        override val mainUrl = "https://overflowingplayer.com"
        override val requiresReferer = false
        var calls = 0

        override suspend fun getUrl(
            url: String,
            referer: String?,
            subtitleCallback: (SubtitleFile) -> Unit,
            callback: (ExtractorLink) -> Unit,
        ) {
            calls++
            throw failure
        }
    }

    private fun withExtractor(extractor: ExtractorApi, block: suspend () -> Unit) {
        extractorApis.add(extractor)
        try {
            runBlocking { block() }
        } finally {
            extractorApis.remove(extractor)
        }
    }

    @Test
    fun anExtractorThatRunsOutOfStackCountsAsFailed() {
        val extractor = FailingExtractor(StackOverflowError())
        withExtractor(extractor) {
            assertTrue(loadExtractor("https://overflowingplayer.com/e/1", null, {}, {}))
            // A mirror domain is matched by likeness, in a second pass.
            assertTrue(loadExtractor("https://overflowingplayer.net/e/1", null, {}, {}))
        }
        assertEquals(2, extractor.calls)
    }

    @Test
    fun cancellationStillStopsTheSearchForLinks() {
        withExtractor(FailingExtractor(CancellationException("stopped"))) {
            assertFailsWith<CancellationException> {
                loadExtractor("https://overflowingplayer.com/e/1", null, {}, {})
            }
        }
    }
}
