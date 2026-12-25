package com.lagradost.macos

import com.lagradost.cloudstream3.extractors.GMPlayer
import com.lagradost.cloudstream3.extractors.JWPlayer
import com.lagradost.cloudstream3.utils.extractorApis
import java.io.File
import kotlin.test.*

/**
 * The engine keeps empty placeholders for extractors the library no longer
 * has. One with the name of a class the library does have would replace it in
 * daemon.jar, and its host would never give a link.
 */
class ExtractorShadowTest {
    @Test fun `no placeholder hides an extractor of the library`() {
        val directory = "com/lagradost/cloudstream3/extractors"
        val classes = File(GMPlayer::class.java.protectionDomain.codeSource.location.toURI())
        val names = File(classes, directory).list().orEmpty().filter { it.endsWith(".class") }
        assertTrue("GMPlayer.class" in names, "placeholders are read from $classes")
        val hidden = names.filter { javaClass.classLoader.getResources("$directory/$it").toList().size != 1 }
        assertEquals(emptyList(), hidden)
    }

    @Test fun `a host that once had a placeholder is resolved`() {
        assertIs<JWPlayer>(extractorApis.first { it.mainUrl == "https://vidnest.io" })
    }
}
