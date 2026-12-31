package com.lagradost.macos

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.Serializable
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/** What an extension's `android.webkit.WebView` asks for. Crosses the worker protocol. */
@Serializable
data class WebViewRequest(
    val session: String,
    /** `load`, `eval`, `poll` or `destroy`. */
    val op: String,
    val url: String? = null,
    /** For the first request of [url], as Android sends them. */
    val headers: Map<String, String> = emptyMap(),
    val html: String? = null,
    val baseUrl: String? = null,
    val script: String? = null,
    val userAgent: String? = null,
    /** Names registered with addJavascriptInterface; the page gets a proxy object per name. */
    val interfaces: List<String> = emptyList(),
)

/** Something the page did that the extension must hear about. */
@Serializable
data class WebViewEvent(
    /**
     * `finished` (page loaded, or failed to), `request` (the page asked for
     * [url] with [method]) or `call` (page script called a JavaScript interface
     * method).
     */
    val kind: String,
    val url: String? = null,
    val name: String? = null,
    val method: String? = null,
    val args: List<String> = emptyList(),
    /** With `finished`: host → `Cookie` header of the page's own store. */
    val cookies: Map<String, String> = emptyMap(),
)

@Serializable
data class WebViewResponse(
    /** JSON-encoded script result for `eval`, as Android's evaluateJavascript reports it. */
    val result: String? = null,
    val events: List<WebViewEvent> = emptyList(),
    /** False when the session no longer exists (expired, destroyed or refused). */
    val alive: Boolean = true,
)

/** A command for the app, from `GET /webview/pending`. */
@Serializable
data class WebViewCommandDto(
    val commandId: String,
    val session: String,
    val op: String,
    val url: String? = null,
    val headers: Map<String, String> = emptyMap(),
    val html: String? = null,
    val baseUrl: String? = null,
    val script: String? = null,
    val userAgent: String? = null,
    val interfaces: List<String> = emptyList(),
)

@Serializable
data class WebViewResultDto(val commandId: String, val result: String? = null, val error: String? = null)

@Serializable
data class WebViewEventDto(val session: String, val event: WebViewEvent)

/**
 * Backs extension-created `android.webkit.WebView` objects with real WebKit
 * views in the macOS app (a follow-up to the hidden resolver). Extensions use a hidden
 * WebView as a JavaScript engine: load a page, evaluate scripts, receive calls
 * on a JavaScript interface. The worker's WebView is a handle; each session is
 * an isolated, non-persistent WebKit view owned by one worker process of one
 * installation. The owner is the installation's id, for a worker followed by
 * `:` and the process's own id: an old process ending late then never takes
 * its successor's views with it, while both count towards the limit.
 *
 * Everything is bounded: sessions per installation and in total, idle
 * lifetime, sizes of pages, scripts, results and event arguments, and queued
 * commands and events. The app's reports are untrusted and are only ever
 * delivered to the session's own installation.
 */
internal object WebViewSessionBridge {
    const val MAX_SESSIONS = 16
    const val MAX_SESSIONS_PER_INSTALLATION = 4
    const val IDLE_MS = 5 * 60_000L
    const val COMMAND_TIMEOUT_MS = 60_000L
    const val POLL_MS = 20_000L
    private const val MAX_HTML = 4 * 1024 * 1024
    private const val MAX_SCRIPT = 1024 * 1024
    private const val MAX_RESULT = 1024 * 1024
    private const val MAX_URL = 8_192
    private const val MAX_EVENTS = 256
    /** Of them for the page's requests, so that a busy page never pushes out what an extension waits for. */
    private const val MAX_REQUEST_EVENTS = MAX_EVENTS - 32
    private const val MAX_ARGS = 16
    private const val MAX_ARG = 256 * 1024
    private const val MAX_COMMANDS = 64
    private val NAME = Regex("[A-Za-z_$][A-Za-z0-9_$]{0,63}")
    private val SESSION = Regex("[0-9a-f-]{36}")
    private val METHOD = Regex("[A-Z]{3,7}")

    private class Session(val id: String, val owner: String) {
        @Volatile var lastUsed = System.currentTimeMillis()
        /** The last command or page event. */
        @Volatile var lastActive = lastUsed
        val events = Channel<WebViewEvent>(MAX_EVENTS)
        val queued = AtomicInteger()
        @Volatile var interfaces: Set<String> = emptySet()
    }

    private class Command(val dto: WebViewCommandDto) {
        val done = CompletableDeferred<WebViewResultDto>()
        val claimed = AtomicBoolean()
    }

    private val sessions = ConcurrentHashMap<String, Session>()
    private val commands = ConcurrentHashMap<String, Command>()
    /** Installations the log has named for opening more pages than they may keep. */
    private val crowded: MutableSet<String> = ConcurrentHashMap.newKeySet()

    /** Handles one request from [owner]'s worker. Unknown or foreign sessions answer `alive = false`. */
    suspend fun handle(owner: String, request: WebViewRequest): WebViewResponse {
        expire()
        if (!request.session.matches(SESSION)) return WebViewResponse(alive = false)
        // A load that would be refused must not create (and so occupy) a session.
        if (request.op == "load") {
            require((request.url != null && web(request.url)) || (request.html != null && request.html.length <= MAX_HTML)) {
                "WebView load needs a web URL or a page"
            }
            require(request.baseUrl == null || web(request.baseUrl)) { "WebView base URL must be a web URL" }
            // The page runs in the app's WebKit, outside the worker sandbox: never
            // this Mac or the local network, as a page or as a page's origin.
            request.url?.let { WebDestination.requireRemote(it, "WebView URL") }
            request.baseUrl?.let { WebDestination.requireRemote(it, "WebView base URL") }
        }
        val session = when (request.op) {
            "load" -> sessions[request.session]?.takeIf { it.owner == owner } ?: create(owner, request.session) ?: return WebViewResponse(alive = false)
            else -> sessions[request.session]?.takeIf { it.owner == owner } ?: return WebViewResponse(alive = false)
        }
        // Polling alone does not keep a session alive: an idle view is dropped after IDLE_MS.
        if (request.op != "poll") System.currentTimeMillis().let { session.lastUsed = it; session.lastActive = it }
        return when (request.op) {
            "load" -> {
                val url = request.url?.takeIf { web(it) }
                val base = request.baseUrl?.takeIf { web(it) }
                val html = request.html?.takeIf { it.length <= MAX_HTML }
                require(url != null || html != null) { "WebView load needs a web URL or a page" }
                session.interfaces = request.interfaces.filter { it.matches(NAME) }.take(8).toSet()
                run(WebViewCommandDto(newId(), session.id, "load", url, MediaResolveBridge.pageHeaders(request.headers).entries.take(32).associate { it.toPair() },
                    html, base, userAgent = request.userAgent?.take(512)?.takeIf { it.none { c -> c < ' ' } },
                    interfaces = session.interfaces.toList()))
                WebViewResponse()
            }
            "eval" -> {
                val script = requireNotNull(request.script) { "Missing script" }
                require(script.length <= MAX_SCRIPT) { "Script is too long" }
                val result = run(WebViewCommandDto(newId(), session.id, "eval", script = script))
                WebViewResponse(result = (result.result ?: "null").take(MAX_RESULT))
            }
            "poll" -> {
                val first = withTimeoutOrNull(POLL_MS) { session.events.receiveCatching().getOrNull() }
                val batch = buildList {
                    first?.let(::add)
                    while (size < 32) add(session.events.tryReceive().getOrNull() ?: break)
                }
                session.queued.addAndGet(-batch.size)
                WebViewResponse(events = batch, alive = sessions.containsKey(session.id))
            }
            "destroy" -> { destroy(session); WebViewResponse(alive = false) }
            else -> throw IllegalArgumentException("Unknown WebView operation")
        }
    }

    private fun web(url: String) = url.length <= MAX_URL && (url.startsWith("https://", true) || url.startsWith("http://", true)) &&
        url.none { it < ' ' }

    private fun newId() = UUID.randomUUID().toString()

    private fun create(owner: String, id: String): Session? = synchronized(sessions) {
        if (sessions.containsKey(id)) return null // another installation's id
        val own = sessions.values.filter { installation(it.owner) == installation(owner) }
        // An extension that forgets to destroy its pages gives up the one it hasn't touched for longest.
        if (own.size >= MAX_SESSIONS_PER_INSTALLATION) {
            destroy(own.minBy { it.lastActive })
            if (crowded.add(installation(owner))) DaemonLog.info("webview.oldest_dropped", mapOf("installation" to installation(owner)))
        }
        if (sessions.size >= MAX_SESSIONS) {
            DaemonLog.warn("webview.none_free", mapOf("installation" to installation(owner)))
            return null
        }
        Session(id, owner).also { sessions[id] = it }
    }

    private fun installation(owner: String) = owner.substringBefore(':')

    /** Queues [dto] for the app and waits for its result (bounded). */
    private suspend fun run(dto: WebViewCommandDto): WebViewResultDto {
        if (commands.size >= MAX_COMMANDS) throw WorkerCapacityException()
        val command = Command(dto)
        commands[dto.commandId] = command
        PendingSignal.parkedWebView()
        try {
            val result = withTimeoutOrNull(COMMAND_TIMEOUT_MS) { command.done.await() }
                ?: throw IllegalStateException("The app did not run the WebView command in time")
            result.error?.let { throw IllegalStateException("WebView: ${it.take(300)}") }
            return result
        } finally { commands.remove(dto.commandId) }
    }

    private fun destroy(session: Session) {
        if (sessions.remove(session.id) == null) return
        session.events.close()
        // Tell the app to drop the view; nobody waits for the answer.
        val dto = WebViewCommandDto(newId(), session.id, "destroy")
        if (commands.size < MAX_COMMANDS * 2) commands[dto.commandId] = Command(dto)
        PendingSignal.parkedWebView()
    }

    private fun expire() {
        val now = System.currentTimeMillis()
        sessions.values.filter { now - it.lastUsed > IDLE_MS }.forEach(::destroy)
    }

    /** The worker process that owned them ended: drop its views. */
    fun release(owner: String) = sessions.values.filter { it.owner == owner }.forEach(::destroy)

    // ---- app side

    /** Commands not yet handed to the app. Each is handed out once, and a `destroy`, which nobody waits for, is then forgotten. */
    fun pending(): List<WebViewCommandDto> {
        expire()
        return commands.values.filter { it.claimed.compareAndSet(false, true) }.sortedBy { it.dto.op != "load" }.map { it.dto }
            .onEach { if (it.op == "destroy") commands.remove(it.commandId) }
    }

    /** Also true for a command that is gone: the app may confirm a `destroy`, or answer one too late. */
    fun complete(result: WebViewResultDto): Boolean {
        val command = commands[result.commandId] ?: return result.commandId.matches(SESSION)
        return command.done.complete(result.copy(result = result.result?.take(MAX_RESULT), error = result.error?.take(300)))
    }

    /** A page event from the app. Only interface names the session registered are accepted. */
    fun event(dto: WebViewEventDto): Boolean {
        val session = sessions[dto.session] ?: return false
        session.lastActive = System.currentTimeMillis()
        val event = when (dto.event.kind) {
            "finished" -> WebViewEvent("finished", url = dto.event.url?.take(MAX_URL), cookies = MediaResolveBridge.pageCookies(dto.event.cookies))
            "request" -> {
                val url = dto.event.url?.takeIf(::web) ?: return false
                if (session.queued.get() >= MAX_REQUEST_EVENTS) return true
                WebViewEvent("request", url = url, method = dto.event.method?.takeIf { it.matches(METHOD) } ?: "GET")
            }
            "call" -> {
                val name = dto.event.name?.takeIf { it in session.interfaces } ?: return false
                val method = dto.event.method?.takeIf { it.matches(NAME) } ?: return false
                if (dto.event.args.size > MAX_ARGS || dto.event.args.any { it.length > MAX_ARG }) return false
                WebViewEvent("call", name = name, method = method, args = dto.event.args)
            }
            else -> return false
        }
        return session.events.trySend(event).isSuccess.also { if (it) session.queued.incrementAndGet() }
    }

    /** Tests only. */
    internal fun clearForTest() {
        sessions.values.toList().forEach(::destroy)
        commands.clear()
        crowded.clear()
    }

    internal fun sessionCount(): Int = sessions.size
}

/** How an extension process reaches [WebViewSessionBridge]: set in workers (over the pipe) and in-process. */
object WebViewSessions {
    @Volatile var transport: (suspend (WebViewRequest) -> WebViewResponse)? = null
}
