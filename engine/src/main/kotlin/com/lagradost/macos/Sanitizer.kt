package com.lagradost.macos

import java.net.URI
import java.net.URLDecoder

/**
 * SEC-04: URL Sanitization Gate.
 *
 * Every scraped link must pass through [URLSanitizer.sanitizeStream] before it
 * is handed to libmpv, ffmpeg, or persisted by the client. Marketing parameters
 * are stripped; everything else stays as it is, since a CDN may sign over it.
 */
object URLSanitizer {
    /**
     * Unambiguous marketing click-IDs. Only these are removed from *stream*
     * URLs without an explicit signature. A signed query may include any
     * parameter, including marketing keys; preserve its complete spelling.
     * Generic keys like `ref`, `crc`, `track` or `aff` remain untouched too.
     */
    private val STREAM_SAFE_TRACKING = setOf(
        "gclid", "gclsrc", "dclid", "wbraid", "gbraid", "fbclid", "igshid",
        "msclkid", "ttclid", "twclid", "yclid", "mc_eid", "mc_cid", "_hsenc", "_hsmi",
    )

    fun isStreamTrackingParameter(name: String): Boolean {
        val lower = name.trim().lowercase()
        return lower.startsWith("utm_") || lower in STREAM_SAFE_TRACKING
    }

    /**
     * SEC-04 for playable media (stream, audio, subtitle URLs): strips only
     * unambiguous marketing parameters and otherwise preserves the query
     * byte-for-byte.
     */
    private val SIGNATURE_PARAMETERS = setOf(
        "sig", "signature", "hmac", "hash", "s", "policy", "hdnts", "hdnea",
        "x-amz-signature", "x-goog-signature", "__gda__", "__hdnea__",
    )

    fun sanitizeStream(url: String): String {
        val query = try { URI(url).rawQuery } catch (_: Exception) { null }
        if (query != null && query.split('&').any {
                decodeParam(it.substringBefore('=')).lowercase() in SIGNATURE_PARAMETERS
            }) return url
        return withoutTracking(url)
    }

    private fun withoutTracking(url: String): String {
        val trimmed = url.trim()
        if (trimmed.isBlank()) return trimmed
        if (!trimmed.startsWith("http://") && !trimmed.startsWith("https://")) return trimmed

        return try {
            val uri = URI(trimmed)
            val query = uri.rawQuery ?: return trimmed
            val pairs = query.split('&').filter { it.isNotBlank() }
            val kept = pairs.filterNot { pair -> isStreamTrackingParameter(pair.substringBefore('=')) }
            // Nothing to strip → hand back the original bytes untouched.
            if (kept.size == pairs.size) return trimmed

            val newQuery = kept.joinToString("&")
            val rebuilt = StringBuilder().apply {
                append(uri.scheme).append("://")
                if (uri.rawAuthority != null) append(uri.rawAuthority)
                append(uri.rawPath ?: "")
                if (newQuery.isNotEmpty()) append('?').append(newQuery)
                if (uri.rawFragment != null) append('#').append(uri.rawFragment)
            }
            rebuilt.toString()
        } catch (_: Exception) {
            trimmed
        }
    }

    private fun decodeParam(value: String): String = try {
        URLDecoder.decode(value, Charsets.UTF_8)
    } catch (_: Exception) {
        value
    }
}
