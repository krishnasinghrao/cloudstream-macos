package android.net

/**
 * SEC-08: Pure-Java stub for `android.net.Uri`.
 *
 * Community plugins contain `INVOKESTATIC android/net/Uri.parse(...)` bytecode,
 * so the factory methods live as `@JvmStatic` companion forwarders on the
 * abstract class, exactly mirroring the Android SDK surface that scrapers use.
 */
abstract class Uri : Comparable<Uri> {
    abstract val impl: Impl

    data class Impl(
        val raw: String,
        val scheme: String?,
        val authority: String?,
        val host: String?,
        val port: Int,
        val path: String?,
        val query: String?,
        val fragment: String?,
        val queryParameters: List<Pair<String, String>>,
    ) {
        companion object {
            fun from(raw: String): Impl {
                var rest = raw
                // DOT_MATCHES_ALL: a trailing line break must not drop the scheme.
                val schemeMatch = Regex("^([a-zA-Z][a-zA-Z0-9+.-]*):(.*)$", RegexOption.DOT_MATCHES_ALL).matchEntire(rest)
                val scheme = schemeMatch?.groupValues?.get(1)
                if (scheme != null) rest = schemeMatch.groupValues[2]
                // Only "//" introduces a host, with a scheme or without one; other text is a path.
                val hasAuthority = rest.startsWith("//")
                if (hasAuthority) rest = rest.substring(2)

                val fragment = rest.substringAfter('#', "").ifBlank { null }
                rest = rest.substringBefore('#')

                val query = rest.substringAfter('?', "").ifBlank { null }
                rest = rest.substringBefore('?')

                val authority = if (hasAuthority) rest.substringBefore('/') else null
                val path = if (authority != null) rest.substring(authority.length) else rest

                // The digits after the last colon, so that an IPv6 host keeps its own.
                val portMatch = authority?.let { Regex(":(\\d*)$").find(it) }
                val host = authority?.substring(0, portMatch?.range?.first ?: authority.length)?.substringAfterLast('@')
                val port = portMatch?.groupValues?.get(1)?.toIntOrNull() ?: -1

                val params = query
                    ?.split('&')
                    ?.filter { it.isNotBlank() }
                    ?.map { Pair(it.substringBefore('='), it.substringAfter('=', "")) }
                    ?: emptyList()

                return Impl(raw, scheme, authority, host, port, path, query, fragment, params)
            }
        }
    }

    /** Null when absent, like the host and authority: extensions test for that. */
    fun getScheme(): String? = impl.scheme
    fun getHost(): String? = impl.host
    fun getPort(): Int = impl.port
    /** Decoded, as on Android; [getEncodedPath] is the text as written. */
    fun getPath(): String = decodeComponent(impl.path ?: "", false)
    fun getEncodedPath(): String? = impl.path
    /**
     * Android decodes this one too. Extensions here have only ever been given
     * the text as written, and [getQueryParameter] decodes each value.
     */
    fun getQuery(): String? = impl.query
    fun getEncodedQuery(): String? = impl.query
    fun getFragment(): String? = decode(impl.fragment)
    fun getEncodedFragment(): String? = impl.fragment
    fun getAuthority(): String? = impl.authority
    fun isHierarchical(): Boolean = impl.path != null || impl.query != null
    fun isOpaque(): Boolean = !isHierarchical()
    fun isAbsolute(): Boolean = impl.scheme != null
    fun isRelative(): Boolean = impl.scheme == null

    /** Decoded value; like Android (API 16+), '+' decodes to a space. */
    fun getQueryParameter(key: String): String? =
        impl.queryParameters.firstOrNull { decodeComponent(it.first, true) == key }?.second?.let { decodeComponent(it, true) }

    fun getQueryParameters(key: String): List<String> =
        impl.queryParameters.filter { decodeComponent(it.first, true) == key }.map { decodeComponent(it.second, true) }

    fun getQueryParameterNames(): Set<String> = impl.queryParameters.map { decodeComponent(it.first, true) }.toCollection(LinkedHashSet())

    fun getLastPathSegment(): String? =
        impl.path?.trimEnd('/')?.takeIf { it.isNotEmpty() }?.substringAfterLast('/')
            ?.let { decodeComponent(it, false) }

    /** Decoded after splitting: an encoded `/` stays inside its segment. */
    fun getPathSegments(): List<String> =
        impl.path?.trim('/')?.split('/')?.filter { it.isNotEmpty() }?.map { decodeComponent(it, false) } ?: emptyList()

    fun normalizeScheme(): Uri {
        val scheme = getScheme() ?: return this
        return Uri.parse(toString().replaceFirst(scheme, scheme.lowercase()))
    }

    /** Everything between the scheme's colon and the fragment. */
    fun getSchemeSpecificPart(): String? = decode(impl.raw.substring(impl.scheme?.let { it.length + 1 } ?: 0).substringBefore('#'))

    /** The parts as written: encoding them again would change the address. */
    fun buildUpon(): Builder = Builder()
        .scheme(impl.scheme)
        .encodedAuthority(impl.authority)
        .encodedPath(impl.path)
        .encodedQuery(impl.query)
        .encodedFragment(impl.fragment)

    override fun toString(): String = impl.raw

    override fun compareTo(other: Uri): Int = toString().compareTo(other.toString())

    override fun equals(other: Any?): Boolean = other is Uri && other.toString() == toString()

    override fun hashCode(): Int = toString().hashCode()

    companion object {
        const val NULL: String = ""

        @JvmStatic
        fun parse(uriString: String): Uri {
            return object : Uri() {
                override val impl: Impl = Impl.from(uriString)
            }
        }

        @JvmStatic
        fun fromFile(file: java.io.File): Uri = parse("file://${file.absolutePath}")

        private const val UNRESERVED = "_-!.~'()*"

        /** Android Uri.encode: percent-encodes everything except letters, digits and `_-!.~'()*`. */
        @JvmStatic
        fun encode(s: String?): String? = encode(s, null)

        @JvmStatic
        fun encode(s: String?, allow: String?): String? = s?.let { value ->
            buildString {
                for (byte in value.toByteArray(Charsets.UTF_8)) {
                    val c = (byte.toInt() and 0xff).toChar()
                    if (c in 'a'..'z' || c in 'A'..'Z' || c in '0'..'9' || c in UNRESERVED || (allow != null && c in allow)) append(c)
                    else append('%').append("0123456789ABCDEF"[(byte.toInt() shr 4) and 0xf]).append("0123456789ABCDEF"[byte.toInt() and 0xf])
                }
            }
        }

        /** Android Uri.decode: percent-decoding only ('+' is kept). */
        @JvmStatic
        fun decode(s: String?): String? = s?.let { decodeComponent(it, false) }

        internal fun decodeComponent(value: String, plusAsSpace: Boolean): String {
            val out = java.io.ByteArrayOutputStream(value.length)
            var i = 0
            while (i < value.length) {
                val c = value[i]
                if (c == '%' && i + 2 < value.length &&
                    value[i + 1].digitToIntOrNull(16) != null && value[i + 2].digitToIntOrNull(16) != null) {
                    out.write(value.substring(i + 1, i + 3).toInt(16)); i += 3; continue
                }
                if (c == '+' && plusAsSpace) {
                    out.write(' '.code)
                    i++
                    continue
                }
                if (Character.isHighSurrogate(c) && i + 1 < value.length && Character.isLowSurrogate(value[i + 1])) {
                    val codePoint = Character.toCodePoint(c, value[i + 1])
                    out.write(String(Character.toChars(codePoint)).toByteArray(Charsets.UTF_8))
                    i += 2
                    continue
                }
                out.write(c.toString().toByteArray(Charsets.UTF_8))
                i++
            }
            return out.toString(Charsets.UTF_8)
        }
    }

    class Builder {
        private var scheme: String? = null
        private var authority: String? = null
        private var path: String? = null
        private var query: String? = null
        private var fragment: String? = null
        private val appendedParams = mutableListOf<Pair<String, String>>()

        fun scheme(scheme: String?): Builder = apply { this.scheme = scheme }
        fun authority(authority: String?): Builder = apply { this.authority = authority }
        fun encodedAuthority(authority: String?): Builder = apply { this.authority = authority }
        fun path(path: String?): Builder = apply { this.path = encode(path, "/") }
        fun encodedPath(path: String?): Builder = apply { this.path = path }

        fun appendPath(segment: String): Builder = apply {
            this.path = ((this.path?.trimEnd('/') ?: "") + "/" + encode(segment))
        }

        fun query(query: String?): Builder = apply { this.query = query }
        fun encodedQuery(query: String?): Builder = apply { this.query = query }
        /** Key and value are encoded, so a value can never alter query structure. */
        fun appendQueryParameter(key: String?, value: String?): Builder = apply {
            appendedParams.add(Pair(encode(key).orEmpty(), encode(value).orEmpty()))
        }

        fun fragment(fragment: String?): Builder = apply { this.fragment = encode(fragment) }
        fun encodedFragment(fragment: String?): Builder = apply { this.fragment = fragment }

        fun clearQuery(): Builder = apply { query = null; appendedParams.clear() }

        fun build(): Uri {
            val out = buildString {
                if (scheme != null) append(scheme).append(':')
                if (authority != null) append("//").append(authority)
                path?.let {
                    // Otherwise the path would become part of the host name.
                    if (authority != null && it.isNotEmpty() && !it.startsWith('/')) append('/')
                    append(it)
                }
                val params = listOfNotNull(query?.ifBlank { null }) + appendedParams.map { (k, v) -> "$k=$v" }
                if (params.isNotEmpty()) append('?').append(params.joinToString("&"))
                if (fragment != null) append('#').append(fragment)
            }
            return Uri.parse(out)
        }
    }
}
