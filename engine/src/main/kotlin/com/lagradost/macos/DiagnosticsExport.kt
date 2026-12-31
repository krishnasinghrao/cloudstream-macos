package com.lagradost.macos

/**
 * Takes credentials, cookies, tokens, URL secrets and website names out of
 * log text. The app exports the engine's log for support, and people attach
 * it to public issues.
 */
internal object DiagnosticsExport {
    internal val sensitiveKey = Regex("(?i)token|password|passwd|secret|cookie|authorization|credential|api[_-]?key|session")
    private val url = Regex("""(?i)\b([a-z][a-z0-9+.-]*://)([^\s"'<>]+)""")
    private val bearer = Regex("""(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}""")
    /**
     * key=value / key: value / "key": "value" secrets. Prefixed and camel-cased
     * names count (`access_token`, `hashedToken`, `X-Auth-Token`), so there is
     * no leading word boundary; JSON keys may be quoted. The name is read from
     * its start only: from every letter of a long hex line it takes half a second.
     */
    private val keyValue = Regex("""(?i)(["']?)(?<![A-Za-z0-9_.-])([A-Za-z0-9_.-]*(?:token|password|passwd|secret|cookie|authorization|credentials?|api[_-]?key|session(?:id)?|cf_clearance|signature|sig))\1(\s*[=:]\s*)("(?:[^"\\]++|\\.)*+(?:"|\\?$)|'(?:[^'\\]++|\\.)*+(?:'|\\?$)|[^\s,;&"'}\]]+)""")
    /** A path segment that looks like a credential: long, and mixing letters with digits. */
    private val opaqueSegment = Regex("""^[A-Za-z0-9_~.=-]{24,}$""")

    /** Removes URL userinfo/query/fragment, auth headers and key=value secrets from free text. */
    fun redactText(text: String): String {
        var out = url.replace(text) { match ->
            val rest = match.groupValues[2]
            val authorityEnd = rest.indexOfAny(charArrayOf('/', '?', '#')).let { if (it < 0) rest.length else it }
            val at = rest.lastIndexOf('@', authorityEnd - 1)
            val withoutUser = if (at >= 0) rest.substring(at + 1) else rest
            val hostAndPath = withoutUser.substringBefore('?').substringBefore('#')
            val stripped = rest.length != hostAndPath.length
            match.groupValues[1] + redactPathSegments(hostAndPath) + if (stripped) "?[REDACTED]" else ""
        }
        out = bearer.replace(out) { "${it.groupValues[1]} [REDACTED]" }
        out = keyValue.replace(out) { "${it.groupValues[1]}${it.groupValues[2]}${it.groupValues[1]}${it.groupValues[3]}[REDACTED]" }
        return out
    }

    /** Fields that name a website: logs leave them out (1.2.0). */
    internal val hostKey = Regex("(?i)^(host|hostname|domain)$")
    /** A `"host":"…"` pair inside an already written log line. */
    private val hostField = Regex("""(?i)("(?:host|hostname|domain)"\s*:\s*)"[^"]*"""")

    /**
     * Log text: [redactText], then the website out of every URL and any host
     * field. The sites a person streams from are their browsing history, and
     * logs get attached to public issues.
     */
    fun redactLogText(text: String): String {
        val out = url.replace(redactText(text)) { match ->
            val rest = match.groupValues[2]
            val authorityEnd = rest.indexOfAny(charArrayOf('/', '?', '#')).let { if (it < 0) rest.length else it }
            match.groupValues[1] + "[host]" + rest.substring(authorityEnd)
        }
        return hostField.replace(out) { "${it.groupValues[1]}\"[REDACTED]\"" }
    }

    /** Keeps the host and ordinary path names; replaces token-like segments (`/file/<token>/video.mp4`). */
    private fun redactPathSegments(hostAndPath: String): String {
        val slash = hostAndPath.indexOf('/')
        if (slash < 0) return hostAndPath
        val segments = hostAndPath.substring(slash + 1).split('/').map { segment ->
            if (opaqueSegment.matches(segment) && segment.any(Char::isDigit) && segment.any(Char::isLetter)) "[REDACTED]" else segment
        }
        return hostAndPath.substring(0, slash + 1) + segments.joinToString("/")
    }
}
