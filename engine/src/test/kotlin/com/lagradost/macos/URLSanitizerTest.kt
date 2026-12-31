package com.lagradost.macos

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/**
 * SEC-04 gate tests: marketing parameters must be stripped while CDN auth
 * parameters survive: stripping the wrong param breaks streaming entirely.
 */
class URLSanitizerTest {

    @Test
    fun `path and fragment stay, and an address that is no web address or malformed passes through`() {
        assertEquals("https://example.com/a/b/c.m3u8#frag", URLSanitizer.sanitizeStream("https://example.com/a/b/c.m3u8?fbclid=x#frag"))
        for (url in listOf("magnet:?xt=urn:btih:abc", "data:text/plain,hi", "", "file:///x", "https://example.com/%zz?utm_source=x&&")) {
            assertEquals(url, URLSanitizer.sanitizeStream(url))
        }
    }

    @Test
    fun `stream sanitizer keeps ambiguous keys that CDNs sign over`() {
        val url = "https://cdn.example.com/hls/master.m3u8?ref=site&crc=9f2a&track=1&aff=3&spm=a.b&subid=7&e=1735689600&s=abc"
        assertEquals(url, URLSanitizer.sanitizeStream(url))
    }

    @Test
    fun `stream sanitizer strips unambiguous marketing ids`() {
        val out = URLSanitizer.sanitizeStream("https://cdn.example.com/v.mp4?utm_source=x&fbclid=y&gclid=z&token=keep")
        assertEquals("https://cdn.example.com/v.mp4?token=keep", out)
    }

    @Test
    fun `signed streams preserve the complete query including tracking and empty pairs`() {
        for (signature in listOf("sig", "%73ig", "X-Amz-Signature", "X-Goog-Signature", "hdnts", "s")) {
            val url = "https://cdn.example.com/v.mp4?utm_source=signed&&$signature=A%2fb+Z%3D&fbclid=signed&x=%26%3b"
            assertEquals(url, URLSanitizer.sanitizeStream(url))
        }
    }

    @Test
    fun `stream sanitizer returns original bytes when nothing is stripped`() {
        // Encoded characters and empty pairs must survive verbatim.
        val url = "https://cdn.example.com/v.mp4?a=%2F%3D&&b=c"
        assertEquals(url, URLSanitizer.sanitizeStream(url))
    }

    @Test
    fun `stream tracking classification`() {
        assertTrue(URLSanitizer.isStreamTrackingParameter("utm_campaign"))
        assertTrue(URLSanitizer.isStreamTrackingParameter("FBCLID"))
        assertFalse(URLSanitizer.isStreamTrackingParameter("ref"))
        assertFalse(URLSanitizer.isStreamTrackingParameter("crc"))
        assertFalse(URLSanitizer.isStreamTrackingParameter("track"))
    }
}
