package com.lagradost.macos

import com.lagradost.cloudstream3.SubtitleFile
import com.lagradost.cloudstream3.USER_AGENT
import com.lagradost.cloudstream3.app
import com.lagradost.cloudstream3.utils.CLEARKEY_DRM_UUID
import com.lagradost.cloudstream3.utils.DrmExtractorLink
import com.lagradost.cloudstream3.utils.ExtractorLink
import com.lagradost.cloudstream3.utils.ExtractorLinkPlayList
import com.lagradost.cloudstream3.utils.ExtractorLinkType
import com.lagradost.macos.models.AudioTrackDto
import com.lagradost.macos.models.ClearKeyDto
import com.lagradost.macos.models.LinksResponseDto
import com.lagradost.macos.models.SkippedLinkDto
import com.lagradost.macos.models.StreamLinkDto
import com.lagradost.macos.models.SubtitleDto
import com.lagradost.macos.worker.RemoteProvider
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import java.util.Base64

/**
 * Turns what an extension hands its `loadLinks` callbacks into IPC values.
 *
 * On Android the callbacks never throw back into the extension: a link the
 * player cannot use simply fails when chosen. Here every link is checked
 * before it leaves the engine, so a rejection must stay on this side of the
 * callback; otherwise one magnet link or one malformed header aborts the
 * extension's whole `loadLinks` and every later link is lost.
 *
 * Not thread-safe by itself: extensions call back from several coroutines,
 * so callers synchronize (as [ProviderExecutor] does).
 */
internal class LinkIntake {
    val skipped = mutableListOf<SkippedLinkDto>()
    /** Characters of text in what was taken so far. */
    private var text = 0

    /** Counts [length] more characters, or refuses them: see [AnswerText]. */
    private fun fits(length: Int): Boolean {
        if (length > AnswerText.MAX_LINK_CHARS || text + length > AnswerText.MAX_ANSWER_CHARS) return false
        text += length
        return true
    }

    /** The link as an IPC value, or null when it is skipped (recorded in [skipped]). */
    fun link(link: ExtractorLink): StreamLinkDto? {
        val reason = when {
            link.type == ExtractorLinkType.TORRENT || link.type == ExtractorLinkType.MAGNET ||
                link.url.startsWith("magnet:", ignoreCase = true) -> "torrent"
            else -> null
        }
        if (reason != null) return skip(link, reason)
        val drm = if (link is DrmExtractorLink) clearKey(link) ?: return skip(link, "drm") else null
        return try {
            convert(link, drm).takeIf { fits(it.textLength()) } ?: skip(link, "invalid")
        } catch (_: RejectedMediaResourceException) {
            skip(link, "invalid")
        } catch (_: IllegalArgumentException) {
            skip(link, "invalid")
        }
    }

    /** The subtitle as an IPC value, or null when its address is not a remote http(s) URL or it is too long. */
    fun subtitle(sub: SubtitleFile): SubtitleDto? = try {
        SubtitleDto(url = sub.url, language = sub.lang, mimeType = guessSubtitleMime(sub.url), headers = sub.headers.orEmpty()).let(RemoteProvider::cleanSubtitle)
            .takeIf { fits(it.textLength()) }
    } catch (_: RejectedMediaResourceException) {
        null
    } catch (_: IllegalArgumentException) {
        null
    }

    private fun skip(link: ExtractorLink, reason: String): StreamLinkDto? {
        if (skipped.size < LinksResponseDto.MAX_SKIPPED) {
            skipped += SkippedLinkDto(source = link.source.take(200), name = link.name.take(200), reason = reason)
        }
        return null
    }

    companion object {
        private const val MAX_NAME = 500

        /**
         * Stream URLs go through [URLSanitizer.sanitizeStream], not the general
         * sanitizer: CDN signatures frequently cover the whole query string, and
         * stripping ambiguous keys (`ref`, `crc`, `track`…) turns a valid link
         * into a 403.
         */
        private fun convert(link: ExtractorLink, drm: ClearKeyDto?): StreamLinkDto = StreamLinkDto(
            url = link.url,
            name = link.name.take(MAX_NAME),
            source = link.source.take(MAX_NAME),
            quality = link.quality,
            type = link.type.name,
            headers = withSessionHeaders(link.url, link.getAllHeaders()),
            extractorData = link.extractorData,
            isPlaylist = link is ExtractorLinkPlayList,
            playlist = (link as? ExtractorLinkPlayList)?.playlist?.map { it.url } ?: emptyList(),
            audioTracks = link.audioTracks.map { audio ->
                AudioTrackDto(
                    url = audio.url,
                    label = audio.label,
                    language = audio.language,
                    headers = withSessionHeaders(audio.url, audio.headers ?: link.getAllHeaders()),
                )
            },
            drm = drm,
        ).let(RemoteProvider::cleanLink)

        /**
         * On Android the player fetches a stream with the extension's own HTTP
         * stack, so the session that scraped a link also plays it. mpv is a
         * separate HTTP client: without this, a link that relies on the
         * session's cookies or its User-Agent fails with a 403 when played.
         *
         * Adds what the extension did not set itself (its own headers win):
         * the cookies the engine holds for [url] — from the provider client's
         * cookie jar and from solved challenges — and the User-Agent the
         * provider client sends. Cookies are looked up for the stream's own
         * URL only, so a cookie never reaches a host it was not set for; the
         * relay keeps it on that origin across redirects.
         *
         * A solved clearance holds only for the browser that earned it, so a
         * link that gets one also gets that browser, as every request to that
         * site already did ([SolveInterceptor]). A link whose extension set
         * its own User-Agent keeps it and gets no clearance: the extension
         * chose the agent the stream's host expects, and a clearance sent
         * with another agent is refused anyway.
         */
        internal fun withSessionHeaders(url: String, headers: Map<String, String>): Map<String, String> {
            val result = LinkedHashMap(headers)
            fun has(name: String) = headers.keys.any { it.equals(name, ignoreCase = true) }
            val ownAgent = has("User-Agent")
            val addsClearance = !has("Cookie") && !ownAgent &&
                SolveBridge.cookieHeaderFor(url)?.takeIf(SolveBridge::validCookieHeader) != null
            if (!has("Cookie")) sessionCookies(url, withClearance = !ownAgent)?.let { result["Cookie"] = it }
            if (addsClearance) {
                result["User-Agent"] = SolveBridge.SOLVER_USER_AGENT
            } else if (!ownAgent) {
                val agent = runCatching { app.defaultHeaders.entries.firstOrNull { it.key.equals("User-Agent", ignoreCase = true) }?.value }
                    .getOrNull()?.takeIf { it.isNotBlank() && it.none(Char::isISOControl) } ?: USER_AGENT
                result["User-Agent"] = agent
            }
            return result
        }

        /**
         * The engine's cookies for [url] as one RFC 6265 `Cookie` value, or null
         * when it holds none; solved clearances only [withClearance].
         */
        internal fun sessionCookies(url: String, withClearance: Boolean = true): String? {
            val httpUrl = url.toHttpUrlOrNull() ?: return null
            // An extension may install its own jar; one that throws must not lose the link.
            val jar = runCatching { app.baseClient.cookieJar.loadForRequest(httpUrl) }.getOrDefault(emptyList())
                .filter { it.name.isNotEmpty() }
                .joinToString("; ") { "${it.name}=${it.value}" }
                .takeIf { it.isNotEmpty() }
            val solved = if (withClearance) SolveBridge.cookieHeaderFor(url)?.takeIf(SolveBridge::validCookieHeader) else null
            val merged = when {
                jar == null -> solved
                solved == null -> jar
                // The jar's own values win; solved clearance cookies fill in the rest.
                else -> SolveInterceptor.mergeCookies(jar, solved, overlayWins = false)
            }
            return merged?.takeIf { it.isNotEmpty() && it.none { c -> c.isISOControl() } }
        }

        /**
         * ClearKey with the key in the link is the only DRM the player can
         * decrypt (FFmpeg's CENC support). Widevine, PlayReady or any key
         * fetched from a licence server needs a platform CDM: null.
         */
        // The host reads what any build of an extension may set; the opt-in guards extension authors.
        internal fun clearKey(link: DrmExtractorLink): ClearKeyDto? {
            if (link.uuid != CLEARKEY_DRM_UUID || !link.licenseUrl.isNullOrBlank()) return null
            val key = link.key?.let(::keyHex) ?: return null
            val kid = link.kid?.takeIf { it.isNotBlank() }?.let { keyHex(it) ?: return null }
            return ClearKeyDto(kid = kid, key = key)
        }

        /**
         * A 128-bit key as lowercase hex. Android passes ClearKey values to
         * ExoPlayer as base64url (the W3C ClearKey JSON format); some
         * extensions give hex instead, which is unambiguous (32 characters,
         * while 16 bytes in base64 are 22–24).
         */
        internal fun keyHex(raw: String): String? {
            val value = raw.trim()
            if (value.length == 32 && value.all { it.isDigit() || it.lowercaseChar() in 'a'..'f' }) return value.lowercase()
            val bytes = runCatching { Base64.getUrlDecoder().decode(value.replace('+', '-').replace('/', '_').trimEnd('=')) }.getOrNull()
            return bytes?.takeIf { it.size == 16 }?.joinToString("") { "%02x".format(it) }
        }

        internal fun guessSubtitleMime(url: String): String? = when {
            url.substringBefore('?').endsWith(".vtt") -> "text/vtt"
            url.substringBefore('?').endsWith(".srt") -> "application/x-subrip"
            else -> null
        }
    }
}
