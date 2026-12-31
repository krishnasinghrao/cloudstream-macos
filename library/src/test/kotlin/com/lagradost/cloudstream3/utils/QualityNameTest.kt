package com.lagradost.cloudstream3.utils

import kotlin.test.Test
import kotlin.test.assertEquals

class QualityNameTest {
    @Test
    fun aFrameRateIsNotPartOfTheHeight() {
        assertEquals(1080, getQualityFromName("1080p60"))
        assertEquals(720, getQualityFromName("720p"))
        assertEquals(480, getQualityFromName("480"))
        assertEquals(2160, getQualityFromName("4K"))
        assertEquals(Qualities.Unknown.value, getQualityFromName("p"))
        assertEquals(Qualities.Unknown.value, getQualityFromName(null))
    }
}
