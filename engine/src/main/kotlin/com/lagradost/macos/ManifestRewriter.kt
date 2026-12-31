package com.lagradost.macos

import java.io.IOException
import java.io.StringReader
import java.io.Writer
import java.net.URI
import java.util.Locale
import javax.xml.XMLConstants
import javax.xml.parsers.DocumentBuilderFactory
import javax.xml.transform.OutputKeys
import javax.xml.transform.TransformerException
import javax.xml.transform.TransformerFactory
import javax.xml.transform.dom.DOMSource
import javax.xml.transform.stream.StreamResult
import org.w3c.dom.Element
import org.xml.sax.InputSource

/**
 * Rewrites an HLS playlist or a DASH manifest fetched by [MediaRelay] so that
 * every URL it names is read through the relay too: a manifest passed
 * through unchanged would send the player straight to the provider without
 * the headers it needs. [map] turns an absolute http(s) URL into a relay
 * path; anything that cannot be expressed that way refuses the manifest
 * (an unknown scheme, or a template identifier inside a host name).
 *
 * A relay path is some 80 characters, so a playlist of one-letter lines grows
 * forty times: the number of references and the result are bounded too, and
 * checked while the result is built.
 */
internal object ManifestRewriter {
    /** A day of two-second segments is about 43,000. */
    private const val MAX_REFERENCES = 100_000
    private const val MAX_OUTPUT = 12 * 1024 * 1024

    /** Retire old relay mappings only when a dynamic MPD explicitly bounds
     * the advertised DVR window. Missing/indefinite windows stay protected. */
    fun dynamicWindowMs(text: String): Long? = runCatching {
        val root = parseDash(text).documentElement
        if (root.localName != "MPD" || root.getAttribute("type") != "dynamic") null
        else java.time.Duration.parse(root.getAttribute("timeShiftBufferDepth")).toMillis().takeIf { it > 0 && it <= 7 * 24 * 60 * 60 * 1_000L }
    }.getOrNull()
    class Unsupported(reason: String) : Exception(reason)

    enum class Kind { HLS, DASH }

    fun kind(url: String, contentType: String?): Kind? {
        val type = contentType.orEmpty().lowercase(Locale.ROOT)
        val path = runCatching { URI(url).path.orEmpty().lowercase(Locale.ROOT) }.getOrDefault("")
        return when {
            "mpegurl" in type || path.endsWith(".m3u8") || path.endsWith(".m3u") -> Kind.HLS
            "dash+xml" in type || path.endsWith(".mpd") -> Kind.DASH
            else -> null
        }
    }

    fun rewrite(kind: Kind, text: String, manifestUrl: String, map: (String) -> String): String {
        var references = 0
        val counted = { url: String ->
            if (++references > MAX_REFERENCES) throw Unsupported("size")
            map(url)
        }
        return when (kind) {
            Kind.HLS -> hls(text, URI(manifestUrl), counted)
            Kind.DASH -> dash(text, URI(manifestUrl), counted)
        }
    }

    private val uriAttribute = Regex("""URI="([^"]*)"""")

    /**
     * [reference] with `[` and `]` percent-encoded, since segment names may
     * hold them, except in the authority of an absolute or scheme-relative
     * reference, where they enclose an IPv6 literal.
     */
    internal fun escapeBrackets(reference: String): String {
        fun escape(part: String) = part.replace("[", "%5B").replace("]", "%5D")
        val start = MediaResourcePolicy.tailStart(reference)
        return reference.substring(0, start) + escape(reference.substring(start))
    }

    private fun absolute(base: URI, reference: String): String {
        val clean = MediaResourcePolicy.normalizedReference(reference)
        val resolved = runCatching { base.resolve(clean) }.getOrNull() ?: throw Unsupported("reference")
        if (resolved.scheme?.lowercase(Locale.ROOT) !in setOf("http", "https") || MediaResourcePolicy.host(resolved) == null) throw Unsupported("scheme")
        return resolved.toString()
    }

    private fun hls(text: String, base: URI, map: (String) -> String): String {
        if (!text.trimStart().startsWith("#EXTM3U")) throw Unsupported("not a playlist")
        val out = StringBuilder(text.length)
        for ((index, line) in text.lineSequence().withIndex()) {
            if (index > 0) out.append('\n')
            val trimmed = line.trim()
            out.append(when {
                trimmed.isEmpty() -> line
                trimmed.startsWith("#") -> uriAttribute.replace(line) { "URI=\"" + map(absolute(base, it.groupValues[1])) + "\"" }
                else -> map(absolute(base, trimmed))
            })
            if (out.length > MAX_OUTPUT) throw Unsupported("size")
        }
        return out.toString()
    }

    /** Attributes that may hold a segment URL (or a SegmentTemplate pattern). */
    private val segmentAttributes = listOf("media", "initialization", "sourceURL", "href", "index")

    /** Whether [value] would leave the relay's own directory: a whole URL, or one that starts at its host (`//cdn…`) or path (`/video…`). */
    private fun leavesDirectory(value: String): Boolean =
        value.startsWith("http://", true) || value.startsWith("https://", true) || value.startsWith("/")

    /**
     * An absolute segment URL or template as a relay path. A template's
     * identifiers (`$Number$`, `$RepresentationID$`, `$Number%05d$`…) are not
     * part of a URL: the directory before the first one becomes a relay
     * directory resource and everything after it is kept verbatim, so the
     * player still expands the template, and the relay serves only paths
     * below that directory (credentials only on the manifest's own origin).
     */
    private fun absoluteSegment(reference: String, base: URI, map: (String) -> String): String {
        val value = when {
            reference.startsWith("//") -> "${base.scheme}:$reference"
            reference.startsWith("/") -> "${base.scheme}://${base.rawAuthority}$reference"
            else -> reference
        }
        val firstIdentifier = value.indexOf('$')
        if (firstIdentifier < 0) return map(absolute(base, value))
        val schemeEnd = value.indexOf("://") + 3
        val directoryEnd = value.lastIndexOf('/', firstIdentifier)
        if (directoryEnd < schemeEnd || value.indexOf('/', schemeEnd) > directoryEnd || value.indexOf('/', schemeEnd) < 0) {
            throw Unsupported("templated host") // An identifier inside the authority cannot be relayed.
        }
        val mapped = map(absolute(base, value.substring(0, directoryEnd + 1) + TEMPLATE_PLACEHOLDER))
        check(mapped.endsWith(TEMPLATE_PLACEHOLDER)) { "relay path" }
        return mapped.removeSuffix(TEMPLATE_PLACEHOLDER) + value.substring(directoryEnd + 1)
    }

    private const val TEMPLATE_PLACEHOLDER = "cs-template-segment"

    /** Text up to [MAX_OUTPUT]; what would pass it is refused. */
    private class BoundedWriter : Writer() {
        private val text = StringBuilder()
        var full = false
            private set

        override fun write(buffer: CharArray, offset: Int, length: Int) {
            full = full || text.length + length > MAX_OUTPUT
            if (full) throw IOException("size")
            text.append(buffer, offset, length)
        }
        override fun flush() {}
        override fun close() {}
        override fun toString() = text.toString()
    }

    private fun parseDash(text: String): org.w3c.dom.Document {
        // Each element becomes an object of some 200 bytes.
        if (text.count { it == '<' } > MAX_REFERENCES) throw Unsupported("size")
        val factory = DocumentBuilderFactory.newInstance().apply {
            isNamespaceAware = true
            isExpandEntityReferences = false
            isXIncludeAware = false
            setFeature(XMLConstants.FEATURE_SECURE_PROCESSING, true)
            setFeature("http://apache.org/xml/features/disallow-doctype-decl", true)
        }
        return runCatching { factory.newDocumentBuilder().parse(InputSource(StringReader(text))) }.getOrNull()
            ?: throw Unsupported("xml")
    }

    private fun dash(text: String, base: URI, map: (String) -> String): String {
        val document = parseDash(text)
        val mpd = document.documentElement
        if (mpd.localName != "MPD") throw Unsupported("not an MPD")
        val all = mpd.getElementsByTagNameNS("*", "*")
        val elements = (0 until all.length).map { all.item(it) as Element } + mpd
        // Absolute segment URLs and templates (common on CDNs) become relay
        // paths too; relative ones resolve against the rewritten BaseURL below.
        for (element in elements) {
            for (attribute in segmentAttributes) {
                val value = element.getAttribute(attribute)
                if (leavesDirectory(value)) {
                    element.setAttribute(attribute, absoluteSegment(value, base, map))
                }
            }
        }
        // Base URLs: absolute ones and the top level's (relative to the
        // manifest) become relay paths; nested relative ones then resolve
        // against those. Without one at the top, the manifest's own
        // directory is added, since relative references would otherwise
        // resolve against the relay path of the manifest itself.
        var topLevel = false
        for (element in elements.filter { it.localName == "BaseURL" || it.localName == "Location" }) {
            val value = element.textContent.trim()
            val atTop = element.parentNode === mpd
            if (atTop && element.localName == "BaseURL") topLevel = true
            if (atTop || leavesDirectory(value)) element.textContent = map(absolute(base, value))
        }
        if (!topLevel) {
            val baseUrl = document.createElementNS(mpd.namespaceURI, mpd.prefix?.let { "$it:BaseURL" } ?: "BaseURL")
            baseUrl.textContent = map(absolute(base, "./"))
            mpd.insertBefore(baseUrl, mpd.firstChild)
        }
        val transformer = TransformerFactory.newInstance().apply {
            setFeature(XMLConstants.FEATURE_SECURE_PROCESSING, true)
        }.newTransformer()
        transformer.setOutputProperty(OutputKeys.ENCODING, "UTF-8")
        val out = BoundedWriter()
        try {
            transformer.transform(DOMSource(document), StreamResult(out))
        } catch (failure: TransformerException) {
            throw if (out.full) Unsupported("size") else failure
        }
        return out.toString()
    }
}
