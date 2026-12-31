package com.lagradost.macos

import com.lagradost.cloudstream3.network.WebViewHostMatch
import com.lagradost.cloudstream3.network.WebViewHostRequest
import com.lagradost.cloudstream3.network.WebViewHostResult
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.Serializable
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.regex.Pattern

/** A regex as the extension built it: JVM pattern and flags (Kotlin `Regex` options map onto them). */
@Serializable
data class PatternSpec(val pattern: String, val flags: Int = 0)

/** What an extension's `WebViewResolver` asked to load. Crosses the worker protocol. */
@Serializable
data class MediaResolveSpec(
    val url: String,
    val method: String = "GET",
    val headers: Map<String, String> = emptyMap(),
    val intercept: PatternSpec,
    val additional: List<PatternSpec> = emptyList(),
    val userAgent: String? = null,
    val script: String? = null,
    val timeoutMs: Long = 60_000,
    /** As in [WebViewHostRequest]: answer at each match, go on with a page that still runs, end it. */
    val early: Boolean = false,
    val page: String? = null,
    val stop: Boolean = false,
)

@Serializable
data class MediaMatchDto(val url: String, val method: String = "GET", val headers: Map<String, String> = emptyMap())

@Serializable
data class MediaResolveOutcome(
    val intercepted: MediaMatchDto? = null,
    val additional: List<MediaMatchDto> = emptyList(),
    val scriptResult: String? = null,
    /** Set while the page still runs: what to ask for to go on with it. */
    val page: String? = null,
)

/** A page the app should load, as returned by `GET /media/pending`. */
@Serializable
data class MediaPendingDto(
    val taskId: String,
    val url: String,
    val method: String,
    val headers: Map<String, String>,
    val userAgent: String?,
    val script: String?,
    val timeoutMs: Long,
    val ageMs: Long,
)

@Serializable
data class MediaObservedRequestDto(val url: String, val method: String = "GET")

@Serializable
data class MediaObserveRequestDto(val taskId: String, val requests: List<MediaObservedRequestDto>)

@Serializable
data class MediaObserveResponseDto(val known: Boolean, val stop: Boolean)

@Serializable
data class MediaCompleteRequestDto(
    val taskId: String,
    val scriptResult: String? = null,
    /** Host → cookie header from the page's own (ephemeral) cookie store. */
    val cookies: Map<String, String> = emptyMap(),
    val userAgent: String? = null,
    val pageUrl: String? = null,
)

/**
 * Native JavaScript media resolution. An extension's
 * `WebViewResolver` becomes a task the macOS app runs in an offscreen WebKit
 * view with ephemeral website data. The app reports every request the page
 * makes; the engine matches them against the extension's patterns (so the
 * app never needs Kotlin regex semantics) and tells the app to stop at the
 * intercept match. Everything the app reports is untrusted and bounded.
 */
internal object MediaResolveBridge {
    const val MAX_PENDING = 8
    const val MAX_TIMEOUT_MS = 120_000L
    private const val MAX_URL = 8_192
    private const val MAX_PATTERNS = 32
    private const val MAX_PATTERN_LENGTH = 2_000
    private const val MAX_OBSERVED = 5_000
    private const val MAX_ADDITIONAL = 200
    private const val MAX_SCRIPT_RESULT = 1_000_000
    private const val MATCH_BUDGET_MS = 50L
    /** How long a page runs on after an early answer without anybody asking for more. */
    internal var leftPageMs = 10_000L
    /** For the app to end a page and send its cookies: it asks at least every 2 s whether to go on. */
    private const val STOP_WAIT_MS = 3_000L
    /** Real patterns stay in the hundreds. */
    private const val MAX_IDLE_STEPS = 10_000L

    private class Task(
        val id: String,
        val spec: MediaResolveSpec,
        val intercept: Pattern,
        val additional: List<Pattern>,
        val createdAt: Long = System.currentTimeMillis(),
    ) {
        val done = CompletableDeferred<MediaCompleteRequestDto?>()
        val seen = HashSet<String>()
        var intercepted: MediaObservedRequestDto? = null
        val extra = mutableListOf<MediaObservedRequestDto>()
        /** Counted up at each match and at the end, for whoever waits. */
        val progress = MutableStateFlow(0)
        /** How many of [extra] the extension has heard of. */
        @Volatile var answered = 0
        /** The extension found what it wanted. */
        @Volatile var stopped = false
        /** When the page was left to run on; null while somebody waits for it. */
        @Volatile var leftAt: Long? = null
    }

    private val tasks = ConcurrentHashMap<String, Task>()

    /** Forgets pages that were left to run on and nobody asked for again. */
    private fun dropLeft() {
        val since = System.currentTimeMillis() - leftPageMs
        tasks.values.filter { task -> task.leftAt?.let { it < since } == true }.forEach { tasks.remove(it.id) }
    }

    /**
     * Parks [spec] for the app and waits (bounded) for it. Returns what matched
     * — possibly only additional URLs when the page never reached the intercept
     * pattern, as Android returns on timeout — or null when nothing ran.
     *
     * With [MediaResolveSpec.early] it also returns at each new additional URL
     * while the page runs on; the extension then goes on with that page or ends
     * it. Android tells it of each match at once, and many stop at the first.
     */
    suspend fun resolve(spec: MediaResolveSpec): MediaResolveOutcome? {
        dropLeft()
        val task = if (spec.page == null) park(spec) else tasks[spec.page] ?: return null
        task.leftAt = null
        if (spec.stop) task.stopped = true
        var runsOn = false
        try {
            val left = task.createdAt + task.spec.timeoutMs - System.currentTimeMillis()
            withTimeoutOrNull(minOf(left, if (spec.stop) STOP_WAIT_MS else spec.timeoutMs).coerceAtLeast(0)) {
                task.progress.first { task.done.isCompleted || spec.early && !spec.stop && task.hasNews() }
                runsOn = !task.done.isCompleted
            }
            return outcome(task, task.done.takeIf { it.isCompleted }?.await(), runsOn)
        } finally {
            if (runsOn) task.leftAt = System.currentTimeMillis() else tasks.remove(task.id)
        }
    }

    private fun Task.hasNews() = synchronized(this) { intercepted == null && extra.size > answered }

    private fun park(spec: MediaResolveSpec): Task {
        val target = runCatching { java.net.URI(spec.url) }.getOrNull()
        require(spec.url.length <= MAX_URL && target?.scheme?.lowercase() in setOf("http", "https") && target?.let(MediaResourcePolicy::host) != null) {
            "WebViewResolver needs an http(s) URL"
        }
        // Loaded in the app's WebKit, outside the worker sandbox.
        WebDestination.requireRemote(spec.url, "WebViewResolver URL")
        require(spec.method.uppercase() in setOf("GET", "POST")) { "Unsupported WebViewResolver method" }
        require(spec.additional.size <= MAX_PATTERNS && spec.headers.size <= 32) { "Too many WebViewResolver patterns or headers" }
        val task = Task(UUID.randomUUID().toString(), spec.copy(
            headers = pageHeaders(spec.headers),
            userAgent = spec.userAgent?.take(512)?.takeIf { it.none { c -> c < ' ' || c == '\u007f' } }, script = spec.script?.take(100_000),
            timeoutMs = spec.timeoutMs.coerceIn(1_000, MAX_TIMEOUT_MS),
        ), compile(spec.intercept), spec.additional.map(::compile))
        synchronized(tasks) {
            if (tasks.size >= MAX_PENDING) throw WorkerCapacityException()
            tasks[task.id] = task
        }
        PendingSignal.parkedMedia()
        return task
    }

    /** The headers an extension may give a page: they go to the app's web view, so no control characters (request splitting) and bounded length. */
    fun pageHeaders(headers: Map<String, String>): Map<String, String> = headers.filter { (name, value) ->
        name.matches(HEADER_NAME) && !name.equals("host", true) && value.length <= 4_000 && value.none { it < ' ' || it == '\u007f' }
    }

    /** Host → `Cookie` header of a page's store as the app reports it, bounded. */
    fun pageCookies(cookies: Map<String, String>): Map<String, String> = cookies.entries.take(16)
        .filter { (host, value) -> host.length <= 253 && value.length <= 8_000 && value.none { it < ' ' || it.code > 126 } }
        .associate { it.key.lowercase() to it.value }

    private fun compile(spec: PatternSpec): Pattern {
        require(spec.pattern.length <= MAX_PATTERN_LENGTH) { "WebViewResolver pattern is too long" }
        // Only the flags Kotlin Regex options produce, without CANON_EQ: compiling
        // it tries every order of combined accents, and WebKit's URLs are ASCII.
        val flags = spec.flags and ALLOWED_FLAGS
        if (flags and Pattern.LITERAL != 0) return Pattern.compile(spec.pattern, flags)
        // Comments go first, so that what is measured is what runs.
        val text = if (flags and Pattern.COMMENTS != 0) PatternCost.withoutComments(spec.pattern) else spec.pattern
        val pattern = Pattern.compile(text, flags and Pattern.COMMENTS.inv())
        require(PatternCost.idleSteps(text) <= MAX_IDLE_STEPS) { "WebViewResolver pattern is too expensive" }
        return pattern
    }

    fun pending(): List<MediaPendingDto> {
        dropLeft()
        val now = System.currentTimeMillis()
        return tasks.values.filter { !it.done.isCompleted }.sortedBy { it.createdAt }.map {
            MediaPendingDto(it.id, it.spec.url, it.spec.method.uppercase(), it.spec.headers, it.spec.userAgent, it.spec.script,
                it.spec.timeoutMs - (now - it.createdAt), now - it.createdAt)
        }
    }

    /** Records requests the page made; true in `stop` once the intercept pattern matched or the extension has what it wants. */
    fun observe(request: MediaObserveRequestDto): MediaObserveResponseDto {
        dropLeft()
        val task = tasks[request.taskId] ?: return MediaObserveResponseDto(known = false, stop = true)
        for (observed in request.requests.take(500)) {
            val url = observed.url
            if (url.length > MAX_URL || !(url.startsWith("http://", true) || url.startsWith("https://", true))) continue
            // The page's wait may end while its patterns are still matched here.
            if (tasks[task.id] !== task) break
            val isNew = synchronized(task) {
                if (task.intercepted != null || task.seen.size >= MAX_OBSERVED) null else task.seen.add(url)
            } ?: break
            if (!isNew) continue
            // Matched without the lock: a slow pattern must not hold up [outcome].
            val intercepted = matches(task.intercept, url)
            if (!intercepted && task.additional.none { matches(it, url) }) continue
            val match = MediaObservedRequestDto(url, observed.method.uppercase().takeIf { it.matches(METHOD) } ?: "GET")
            synchronized(task) {
                if (task.intercepted == null) {
                    if (intercepted) task.intercepted = match
                    else if (task.extra.size < MAX_ADDITIONAL) task.extra += match
                }
            }
        }
        if (task.hasNews()) task.progress.update { it + 1 }
        return MediaObserveResponseDto(known = true, stop = task.stopped || synchronized(task) { task.intercepted != null })
    }

    /** The app finished the page (stopped, loaded or timed out). False for an unknown task. */
    fun complete(request: MediaCompleteRequestDto): Boolean {
        val task = tasks[request.taskId] ?: return false
        return task.done.complete(request).also { task.progress.update { it + 1 } }
    }

    private fun outcome(task: Task, completion: MediaCompleteRequestDto?, runsOn: Boolean): MediaResolveOutcome? {
        val (intercepted, extra) = synchronized(task) { task.answered = task.extra.size; task.intercepted to task.extra.toList() }
        if (completion == null && intercepted == null && extra.isEmpty()) return null
        val pageUrl = completion?.pageUrl?.takeIf { it.length <= MAX_URL && (it.startsWith("https://") || it.startsWith("http://")) } ?: task.spec.url
        val userAgent = (completion?.userAgent ?: task.spec.userAgent)?.take(512)?.takeIf { it.none { c -> c < ' ' } }
        val cookies = pageCookies(completion?.cookies.orEmpty())
        fun headers(url: String): Map<String, String> = buildMap {
            put("Referer", pageUrl)
            userAgent?.let { put("User-Agent", it) }
            val host = runCatching { MediaResourcePolicy.host(java.net.URI(url))?.lowercase() }.getOrNull()
            host?.let { cookies[it] }?.let { put("Cookie", it) }
        }
        return MediaResolveOutcome(
            intercepted = intercepted?.let { MediaMatchDto(it.url, it.method, headers(it.url)) },
            additional = extra.map { MediaMatchDto(it.url, it.method, headers(it.url)) },
            scriptResult = completion?.scriptResult?.take(MAX_SCRIPT_RESULT),
            page = task.id.takeIf { runsOn },
        )
    }

    /**
     * Pattern matching with a time budget: an extension's pattern must not hang
     * the engine on a crafted URL. The budget is checked as characters are read;
     * [PatternCost] bounds what a pattern does between two of them.
     */
    private fun matches(pattern: Pattern, url: String): Boolean = try {
        pattern.matcher(DeadlineCharSequence(url, System.nanoTime() + MATCH_BUDGET_MS * 1_000_000)).find()
    } catch (_: MatchTimeout) { false }

    private class MatchTimeout : RuntimeException(null, null, false, false)

    private class DeadlineCharSequence(private val text: CharSequence, private val deadline: Long) : CharSequence {
        override val length: Int get() = text.length
        override fun get(index: Int): Char {
            if (System.nanoTime() > deadline) throw MatchTimeout()
            return text[index]
        }
        override fun subSequence(startIndex: Int, endIndex: Int): CharSequence = DeadlineCharSequence(text.subSequence(startIndex, endIndex), deadline)
        override fun toString(): String = text.toString()
    }

    // ---- extension side (worker)

    /** The extension's request as it crosses to the engine. */
    fun spec(request: WebViewHostRequest, remainingMs: Long = MAX_TIMEOUT_MS) = MediaResolveSpec(
        url = request.url, method = request.method, headers = request.headers,
        intercept = PatternSpec(request.interceptUrl.pattern, request.interceptUrl.toPattern().flags()),
        additional = request.additionalUrls.map { PatternSpec(it.pattern, it.toPattern().flags()) },
        userAgent = request.userAgent, script = request.script,
        timeoutMs = request.timeoutMs.coerceAtMost(remainingMs),
        early = request.early, page = request.page, stop = request.stop,
    )

    fun hostResult(outcome: MediaResolveOutcome): WebViewHostResult = WebViewHostResult(
        intercepted = outcome.intercepted?.let { WebViewHostMatch(it.url, it.method, it.headers) },
        additional = outcome.additional.map { WebViewHostMatch(it.url, it.method, it.headers) },
        scriptResult = outcome.scriptResult,
    ).also { it.page = outcome.page }

    /** Tests only. */
    internal fun clearForTest() = tasks.values.toList().forEach { it.done.complete(null); it.progress.update { n -> n + 1 }; tasks.remove(it.id) }

    private val HEADER_NAME = Regex("[A-Za-z0-9!#$%&'*+.^_`|~-]{1,64}")
    private val METHOD = Regex("[A-Z]{3,7}")
    private const val ALLOWED_FLAGS = Pattern.CASE_INSENSITIVE or Pattern.MULTILINE or Pattern.DOTALL or
        Pattern.COMMENTS or Pattern.UNICODE_CASE or Pattern.LITERAL
}

/**
 * How much an extension's pattern can do without reading a character, where
 * the matching budget of [MediaResolveBridge] can't stop it: an empty group
 * counted to billions, or sixty times the choice `(?:|)`.
 */
internal object PatternCost {
    /** Upper bounds for a piece of a pattern; [exits] are the ways to leave it once it has read something. */
    private class Part(val empty: Long, val exits: Long, val steps: Long)

    private val character = Part(empty = 0, exits = 1, steps = 1)
    /** Boundaries, back references, and what a count with nothing before it repeats. */
    private val possiblyEmpty = Part(empty = 1, exits = 1, steps = 1)

    /** Results stop growing here, so that a product of two fits a Long. */
    private const val CAP = 1L shl 31
    private const val COMMENT_SPACE = " \t\n\u000B\u000C\r"
    private const val LINE_ENDS = "\n\r\u0085\u2028\u2029"

    private fun capped(value: Long) = value.coerceAtMost(CAP)

    /** A group being read: its finished branches and the one in progress. */
    private class Group(val lookaround: Boolean) {
        private var last: Part? = null
        /** Ways to have come this far since the last character was read, [empty] of them from the branch's start. */
        private var routes = 1L
        private var empty = 1L
        private var steps = 1L
        private var allEmpty = 0L
        private var allExits = 0L
        private var allSteps = 0L

        /** Ends the piece before; a count applies to the last piece only, or to nothing. */
        fun add(part: Part?) {
            last?.let {
                steps = capped(steps + routes * it.steps)
                routes = capped(routes * it.empty + it.exits)
                empty = capped(empty * it.empty)
            }
            last = part
        }

        fun repeat(optional: Boolean, most: Long) {
            val part = last ?: possiblyEmpty
            // An empty round ends an open loop, but a count can be run to its end.
            val rounds = if (part.empty == 0L) 1 else most.coerceAtLeast(1)
            last = Part(
                empty = if (optional || part.empty > 0) capped(part.empty + 1) else 0,
                exits = capped(part.exits * (part.empty + 1)),
                steps = capped(capped(part.steps * rounds) * (part.exits + 1)),
            )
            add(null)
        }

        fun endBranch() {
            add(null)
            allEmpty = capped(allEmpty + empty)
            allExits = maxOf(allExits, routes - empty)
            allSteps = capped(allSteps + steps)
            routes = 1; empty = 1; steps = 1
        }

        fun close(): Part {
            endBranch()
            return if (lookaround) Part(empty = 1, exits = 0, steps = allSteps) else Part(allEmpty, allExits, allSteps)
        }
    }

    /** An upper bound for [pattern], which `Pattern.compile` has accepted without COMMENTS. */
    fun idleSteps(pattern: String): Long {
        val groups = ArrayDeque(listOf(Group(lookaround = false)))
        var at = 0
        fun after(end: Int, length: Int = 1) = if (end < 0) pattern.length else end + length
        while (at < pattern.length) {
            val group = groups.last()
            when (val char = pattern[at++]) {
                '\\' -> {
                    val escaped = pattern.getOrElse(at++) { ' ' }
                    if (escaped == 'Q') {
                        val end = pattern.indexOf("\\E", at)
                        repeat((if (end < 0) pattern.length else end) - at) { group.add(character) }
                        at = after(end, 2)
                        continue
                    }
                    when (escaped) {
                        'c' -> at++
                        'k' -> at = after(pattern.indexOf('>', at))
                        // \11 can be one reference or \1 and a digit: count it as empty.
                        in '1'..'9' -> while (at < pattern.length && pattern[at] in '0'..'9') at++
                        // \p{L}, \b{g}
                        else -> if (pattern.startsWith("{", at) && pattern.getOrElse(at + 1) { ' ' } !in '0'..'9') at = after(pattern.indexOf('}', at))
                    }
                    group.add(if (escaped in "bBAzZGk123456789") possiblyEmpty else character)
                }
                '^', '$' -> group.add(possiblyEmpty)
                '[' -> { at = classEnd(pattern, at); group.add(character) }
                '|' -> group.endBranch()
                ')' -> {
                    val part = group.close()
                    if (groups.size > 1) groups.removeLast()
                    groups.last().add(part)
                }
                '(' -> when {
                    !pattern.startsWith("?", at) -> groups.addLast(Group(lookaround = false))
                    pattern.startsWith("?=", at) || pattern.startsWith("?!", at) -> { at += 2; groups.addLast(Group(lookaround = true)) }
                    pattern.startsWith("?<=", at) || pattern.startsWith("?<!", at) -> { at += 3; groups.addLast(Group(lookaround = true)) }
                    pattern.startsWith("?>", at) -> { at += 2; groups.addLast(Group(lookaround = false)) }
                    pattern.startsWith("?<", at) -> { at = after(pattern.indexOf('>', at)); groups.addLast(Group(lookaround = false)) }
                    else -> {
                        val end = pattern.indexOfAny(charArrayOf(':', ')'), at).let { if (it < 0) pattern.length else it }
                        // Comments switched on half-way can't be taken out first.
                        if ('x' in pattern.substring(at, end)) return CAP
                        at = end + 1
                        // (?i) opens nothing, and a count after it repeats nothing.
                        if (pattern.startsWith(":", end)) groups.addLast(Group(lookaround = false)) else group.add(null)
                    }
                }
                '*', '+', '?', '{' -> {
                    var optional = char != '+'
                    var most = 2L
                    if (char == '{') {
                        val end = pattern.indexOf('}', at)
                        val counts = pattern.substring(at, if (end < 0) pattern.length else end).split(',').map { it.toLongOrNull() ?: 0 }
                        optional = counts.first() == 0L
                        most = capped(counts.max())
                        at = after(end)
                    }
                    if (pattern.startsWith("?", at) || pattern.startsWith("+", at)) at++
                    group.repeat(optional, most)
                }
                else -> group.add(character)
            }
        }
        return groups.first().close().steps
    }

    /** The index after the `]` that ends the class opened before [start]; classes nest, and a first `]` is a member. */
    private fun classEnd(pattern: String, start: Int): Int {
        var at = start
        var depth = 1
        var first = true
        while (at < pattern.length) {
            val char = pattern[at++]
            when {
                char == '\\' && pattern.startsWith("Q", at) -> at = pattern.indexOf("\\E", at).let { if (it < 0) pattern.length else it + 2 }
                char == '\\' -> at += if (pattern.startsWith("c", at)) 2 else 1
                char == '^' && first -> continue
                char == '[' -> { depth++; first = true; continue }
                char == ']' && !first -> if (--depth == 0) return at
            }
            first = false
        }
        return pattern.length
    }

    /** [pattern] as `Pattern.COMMENTS` reads it: without white space and `#` comments. */
    fun withoutComments(pattern: String): String = buildString {
        var at = 0
        while (at < pattern.length) {
            val char = pattern[at]
            val end = when {
                pattern.startsWith("\\Q", at) -> pattern.indexOf("\\E", at).let { if (it < 0) pattern.length else it + 2 }
                char == '\\' -> (at + 2).coerceAtMost(pattern.length)
                else -> at + 1
            }
            when (char) {
                in COMMENT_SPACE -> at = end
                '#' -> at = pattern.indexOfAny(LINE_ENDS.toCharArray(), at).let { if (it < 0) pattern.length else it + 1 }
                else -> { append(pattern, at, end); at = end }
            }
        }
    }
}
