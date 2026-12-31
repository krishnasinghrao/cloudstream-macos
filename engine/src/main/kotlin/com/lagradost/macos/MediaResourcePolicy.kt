package com.lagradost.macos

import com.lagradost.macos.models.StreamLinkDto
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import java.net.URI
import java.util.Locale

/** A terminal provider-output rejection; never carry URL/header secret values. */
internal class RejectedMediaResourceException(val field: String) : IllegalArgumentException("Unsupported provider media resource: $field")

/** Validation is separate from tracking cleanup. Worker output has no authority
 * to name local files or native pseudo-protocols, even inside a valid link. The
 * native consumer applies the same boundary again before acquiring privileges. */
internal object MediaResourcePolicy {
    fun remoteURL(raw: String, field: String = "url"): String {
        if (raw.isEmpty() || raw.any { it.isWhitespace() || it.isISOControl() }) reject(field)
        val uri = try { URI(raw) } catch (_: Exception) { reject(field) }
        if (uri.scheme?.lowercase(Locale.ROOT) !in setOf("http", "https") || host(uri).isNullOrEmpty() || uri.rawUserInfo != null) reject(field)
        return raw
    }

    /** The host [uri] names, also one with an underscore, which [URI] keeps as an unnamed authority; null when it names none. */
    fun host(uri: URI): String? = uri.host ?: unnamed(uri)?.host

    /** Scheme, host and port of [uri] as one text, or null without a host. */
    fun origin(uri: URI): String? {
        val scheme = uri.scheme?.lowercase(Locale.ROOT) ?: return null
        val host = uri.host ?: return unnamed(uri)?.let { "$scheme://${it.host}:${it.port}" }
        return "$scheme://${host.lowercase(Locale.ROOT)}:${if (uri.port != -1) uri.port else if (scheme == "https") 443 else 80}"
    }

    /** The authority [URI] couldn't take apart, as OkHttp reads it; never one with a user name. */
    private fun unnamed(uri: URI) = uri.rawAuthority?.takeIf { '@' !in it }?.let { "${uri.scheme}://$it/".toHttpUrlOrNull() }

    /**
     * Percent-encodes what a URL's path, query and fragment may not
     * contain (spaces, `" < > ^ ` { | } [ ]`, non-ASCII as UTF-8, a `%` that
     * starts no escape) and reads a path's backslash as a slash, as OkHttp
     * does before it sends a request, so `…/[Group] Show - 01.mkv` plays as it
     * does on Android instead of being rejected. Valid escapes, reserved
     * delimiters and the order of the query's bytes are kept, so signatures
     * still match. Surrounding whitespace is dropped, again as OkHttp does.
     * The scheme and the authority are never touched, and anything else is
     * left for [remoteURL] to refuse as before: control characters, other
     * schemes, user-info, an empty host. Idempotent.
     */
    fun normalizedURL(raw: String): String {
        val url = raw.trim { it == ' ' || it == '\t' || it == '\n' || it == '\r' || it == '\u000C' }
        val schemeEnd = url.indexOf("://")
        if (schemeEnd <= 0 || url.substring(0, schemeEnd).lowercase(Locale.ROOT) !in remoteSchemes) return raw
        val authorityEnd = url.indexOfAny(charArrayOf('/', '?', '#'), schemeEnd + 3).let { if (it < 0) url.length else it }
        val tail = normalizedTail(url.substring(authorityEnd)) ?: return raw
        return url.substring(0, authorityEnd) + tail
    }

    /**
     * [normalizedURL]'s rules for a reference inside a manifest, which may also
     * be relative (`Episode 01-0001.ts`) or start at the authority (`//host/…`).
     */
    internal fun normalizedReference(raw: String): String {
        val reference = raw.trim()
        val start = tailStart(reference)
        val tail = normalizedTail(reference.substring(start)) ?: return reference
        return reference.substring(0, start) + tail
    }

    private val authorityStart = Regex("""^(?:[A-Za-z][A-Za-z0-9+.-]*:)?//""")

    /** Where the path begins: after the authority of an absolute or scheme-relative reference, else at 0. */
    internal fun tailStart(reference: String): Int {
        val authority = authorityStart.find(reference)?.range?.last?.plus(1) ?: return 0
        return reference.indexOfAny(charArrayOf('/', '?', '#'), authority).let { if (it < 0) reference.length else it }
    }

    /** A path with its query and fragment, escaped; null for a control character or a lone surrogate, which have no valid spelling. */
    internal fun normalizedTail(text: String): String? {
        if (text.any { it.isISOControl() }) return null
        val out = StringBuilder(text.length + 16)
        var part = PATH
        var index = 0
        while (index < text.length) {
            val char = text[index]
            when {
                char == '?' && part == PATH -> { part = QUERY; out.append(char) }
                char == '#' && part != FRAGMENT -> { part = FRAGMENT; out.append(char) }
                char == '\\' && part == PATH -> out.append('/')
                char == '%' -> if (index + 2 < text.length && text[index + 1].isHexDigit() && text[index + 2].isHexDigit()) {
                    out.append(char)
                } else {
                    out.append("%25")
                }
                char.code < 0x80 -> if (char in illegalInURL || char == '#') out.appendEscaped(char.code) else out.append(char)
                else -> {
                    val codePoint = text.codePointAt(index)
                    if (Character.isSurrogate(char) && Character.charCount(codePoint) == 1) return null
                    String(Character.toChars(codePoint)).toByteArray(Charsets.UTF_8).forEach { out.appendEscaped(it.toInt() and 0xFF) }
                    index += Character.charCount(codePoint) - 1
                }
            }
            index++
        }
        return out.toString()
    }

    private const val PATH = 0
    private const val QUERY = 1
    private const val FRAGMENT = 2
    private val remoteSchemes = setOf("http", "https")
    /** ASCII a path, query or fragment may not contain as is (strict `java.net.URI`, OkHttp's path set). */
    private const val illegalInURL = " \"<>\\^`{|}[]"
    private const val hexDigits = "0123456789ABCDEF"

    private fun Char.isHexDigit() = this in '0'..'9' || this in 'a'..'f' || this in 'A'..'F'

    private fun StringBuilder.appendEscaped(byte: Int) {
        append('%').append(hexDigits[byte shr 4]).append(hexDigits[byte and 0xF])
    }

    private val forbiddenHeaders = setOf("host", "content-length", "transfer-encoding", "connection",
        "proxy-connection", "upgrade", "trailer", "te", "proxy-authorization")
    private val tokenPunctuation = "!#$%&'*+-.^_`|~"

    fun headers(headers: Map<String, String>) {
        val seen = mutableSetOf<String>()
        headers.forEach { (name, value) ->
            val folded = name.lowercase(Locale.ROOT)
            if (name.isEmpty() || name.any { it !in 'a'..'z' && it !in 'A'..'Z' && it !in '0'..'9' && it !in tokenPunctuation } ||
                folded in forbiddenHeaders || !seen.add(folded) || value.any { it.isISOControl() || it == '\u2028' || it == '\u2029' }) reject("headers")
        }
    }

    /**
     * Extensions often reuse their request headers (`Host`, `Connection`…) for
     * a stream. Those describe one HTTP connection, not the media, and the
     * player sets them itself, so they are dropped rather than failing the
     * whole link. Names that differ only in case collapse to the last
     * one, as a map lookup on Android would. Everything else is left for
     * [headers] to validate.
     */
    fun normalizedHeaders(headers: Map<String, String>): Map<String, String> {
        val byName = LinkedHashMap<String, Pair<String, String>>()
        headers.forEach { (name, value) ->
            val folded = name.trim().lowercase(Locale.ROOT)
            if (folded in forbiddenHeaders || folded.startsWith("proxy-")) return@forEach
            byName.remove(folded)
            byName[folded] = name.trim() to value
        }
        return byName.values.associate { it }
    }

    fun link(link: StreamLinkDto) {
        remoteURL(link.url)
        headers(link.headers)
        link.drm?.let { drm ->
            if (!drm.key.isHexKey() || drm.kid?.isHexKey() == false) reject("drm")
        }
        if (link.isPlaylist && link.playlist.isEmpty() || link.playlist.size > 500 || link.audioTracks.size > 32) reject("playlist")
        link.playlist.forEach { remoteURL(it, "playlist.url") }
        link.audioTracks.forEach { remoteURL(it.url, "audio.url"); headers(it.headers) }
    }

    /** A 128-bit content key or key ID in lowercase hex, as FFmpeg's `decryption_keys` takes it. */
    private fun String.isHexKey() = length == 32 && all { it in '0'..'9' || it in 'a'..'f' }

    private fun reject(field: String): Nothing = throw RejectedMediaResourceException(field)
}
