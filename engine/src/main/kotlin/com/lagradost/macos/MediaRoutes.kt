package com.lagradost.macos

import com.lagradost.macos.models.ConnectivityTestRequestDto
import com.lagradost.macos.models.ErrorResponseDto
import com.lagradost.macos.models.NetworkSettingsDto
import com.lagradost.macos.models.ProviderInfoDto
import com.lagradost.macos.models.ProviderTestEventDto
import com.lagradost.macos.models.ProviderTestRequestDto
import com.lagradost.macos.models.ResolverOptionDto
import com.lagradost.macos.models.ExtractRequestDto
import com.lagradost.macos.models.HealthDto
import com.lagradost.macos.models.HomePageDto
import com.lagradost.macos.models.LinksRequestDto
import com.lagradost.macos.models.LinksResponseDto
import com.lagradost.macos.models.LinksStreamEventDto
import com.lagradost.macos.models.MediaRelayRequestDto
import com.lagradost.macos.models.MediaRelayResponseDto
import com.lagradost.macos.models.MediaRelayRevokeRequestDto
import com.lagradost.macos.models.VerifierStartRequestDto
import com.lagradost.macos.models.VerifierStartResponseDto
import com.lagradost.macos.models.VerifierStopRequestDto
import com.lagradost.macos.models.HomeStreamEventDto
import com.lagradost.macos.models.WorkerLibraryRequestDto
import com.lagradost.macos.models.WorkerPinRequestDto
import com.lagradost.macos.models.WorkerPinResponseDto
import com.lagradost.macos.models.WorkerUnpinRequestDto
import com.lagradost.macos.models.SearchResultDto
import com.lagradost.macos.models.SearchStreamEventDto
import com.lagradost.macos.models.SolveCallbackRequestDto
import com.lagradost.macos.models.SolveFailedRequestDto
import com.lagradost.macos.models.SolvePendingDto
import io.ktor.http.ContentType
import io.ktor.http.HttpStatusCode
import io.ktor.serialization.kotlinx.json.json
import io.ktor.server.application.Application
import io.ktor.server.application.call
import io.ktor.server.request.receive
import io.ktor.server.request.uri
import io.ktor.server.response.respond
import io.ktor.server.response.respondText
import io.ktor.server.response.respondTextWriter
import io.ktor.server.routing.get
import io.ktor.server.routing.head
import io.ktor.server.routing.post
import com.lagradost.macos.worker.Op
import com.lagradost.macos.worker.WorkerWarmth
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerializationStrategy
import kotlinx.serialization.json.Json
import io.ktor.server.routing.Route

/** Ends of a line in Unicode, which JSON leaves as they are inside text: NEL, line separator, paragraph separator. */
private val unicodeLineEnds = charArrayOf('\u0085', '\u2028', '\u2029')

/**
 * [value] as one line of an NDJSON answer. A title copied from a document may
 * hold a Unicode line end; readers that split text into lines would cut the
 * event there, so these are written as escapes, which decode to the same text.
 */
internal fun <T> ndjsonLine(json: Json, serializer: SerializationStrategy<T>, value: T): String {
    val text = json.encodeToString(serializer, value)
    if (text.indexOfAny(unicodeLineEnds) < 0) return text + "\n"
    return buildString(text.length + 64) {
        for (c in text) if (c in unicodeLineEnds) append("\\u%04x".format(c.code)) else append(c)
        append('\n')
    }
}

/**
 * Provider, media, solver, network and diagnostics routes. Handlers validate
 * input and delegate to [ProviderExecutor], [SolveBridge], [NetworkSetup] and
 * [Metrics]; extension lifecycle routes live in ExtensionRoutes.kt.
 */
internal fun Route.mediaRoutes() {

    get("/providers") {
        Metrics.recordRequest("providers")
        call.respond(
            ProviderExecutor.providers().map { provider ->
                ProviderInfoDto(
                    name = provider.name,
                    providerId = PluginBridge.providerId(provider),
                    plugin = provider.sourcePlugin,
                    mainUrl = provider.mainUrl,
                    language = provider.lang,
                    tvTypes = provider.supportedTypes.map { it.name }.sorted(),
                    hasMainPage = provider.hasMainPage,
                    hasQuickSearch = provider.hasQuickSearch,
                    vpnStatus = provider.vpnStatus.name,
                )
            }.sortedBy { it.name.lowercase() },
        )
    }

    get("/search") {
        Metrics.recordRequest("search")
        if (!RateLimiter.check("search")) {
            call.respond(HttpStatusCode.TooManyRequests, ErrorResponseDto(error = "rate limited"))
            return@get
        }
        val query = call.request.queryParameters["q"].orEmpty().trim()
        if (query.isEmpty()) {
            call.respond(
                HttpStatusCode.BadRequest,
                ErrorResponseDto(error = "missing query", detail = "usage: /search?q=<query>"),
            )
            return@get
        }
        val filter = call.request.queryParameters["plugins"]
            ?.split(',')?.map { it.trim() }?.filter { it.isNotEmpty() }

        val searched = ProviderExecutor.providers(filter)
        searched.forEach { WorkerWarmth.recordUse(it, Op.SEARCH) }
        val results: List<SearchResultDto> = ProviderExecutor.searchAll(query, searched)
        call.respond(results)
    }

    get("/search/stream") {
        Metrics.recordRequest("search/stream")
        if (!RateLimiter.check("search")) {
            call.respond(HttpStatusCode.TooManyRequests, ErrorResponseDto(error = "rate limited"))
            return@get
        }
        val query = call.request.queryParameters["q"].orEmpty().trim()
        if (query.isEmpty()) {
            call.respond(
                HttpStatusCode.BadRequest,
                ErrorResponseDto(error = "missing query", detail = "usage: /search/stream?q=<query>"),
            )
            return@get
        }
        val filter = call.request.queryParameters["plugins"]
            ?.split(',')?.map { it.trim() }?.filter { it.isNotEmpty() }

        val providers = ProviderExecutor.providers(filter)
        providers.forEach { WorkerWarmth.recordUse(it, Op.SEARCH) }
        val json = Json { encodeDefaults = true }

        // NDJSON: one SearchStreamEventDto per line; results stream in per
        // provider as each finishes its 5 s barrier.
        call.respondTextWriter(contentType = ContentType("application", "x-ndjson")) {
            val writer = this
            call.withConnectionCancellation {
                // ENG-03: running workers and recently used providers first, and
                // at most FAN_OUT_WORKER_STARTS searches on workers that had to start.
                val starts = ProviderExecutor.fanOutStarts()
                val jobs = ProviderExecutor.fanOutOrder(providers).map { providers[it] }.map { provider ->
                    async(Dispatchers.IO) {
                        val result = ProviderExecutor.searchOne(provider, query, starts)
                        val event = if (result.error == null) {
                            SearchStreamEventDto(type = "provider_result", provider = result.provider, providerId = result.providerId, results = result.results)
                        } else {
                            SearchStreamEventDto(type = "provider_error", provider = result.provider, providerId = result.providerId, error = result.error, failure = result.failure)
                        }
                        val text = ndjsonLine(json, SearchStreamEventDto.serializer(), event)
                        synchronized(writer) {
                            writer.write(text)
                            writer.flush()
                        }
                    }
                }
                jobs.awaitAll()
                Unit
            }
            val doneText = ndjsonLine(json, SearchStreamEventDto.serializer(), SearchStreamEventDto(type = "done"))
            synchronized(writer) {
                writer.write(doneText)
                writer.flush()
            }
        }
    }

    get("/home") {
        Metrics.recordRequest("home")
        if (!RateLimiter.check("home")) {
            call.respond(HttpStatusCode.TooManyRequests, ErrorResponseDto(error = "rate limited"))
            return@get
        }
        val pluginId = call.request.queryParameters["plugin"].orEmpty()
        val page = call.request.queryParameters["page"]?.toIntOrNull() ?: 1
        val provider = ProviderExecutor.findProvider(pluginId)
        if (provider == null || page < 1) {
            call.respond(
                HttpStatusCode.BadRequest,
                ErrorResponseDto(
                    error = "invalid request",
                    detail = "usage: /home?plugin=<provider>&page=<n>",
                ),
            )
            return@get
        }

        WorkerWarmth.recordUse(provider, Op.HOME)
        val home: HomePageDto = try { ProviderExecutor.loadHome(provider, page) }
        catch (failure: OperationException) {
            call.respond(HttpStatusCode.fromValue(OperationFailures.status(failure.failure)),
                ErrorResponseDto(failure.failure.publicMessage, failure = failure.failure))
            return@get
        }
        val failure = home.failures.firstOrNull()
        if (home.outcome == "failure" && failure != null) call.respond(HttpStatusCode.fromValue(OperationFailures.status(failure)),
            ErrorResponseDto(failure.publicMessage, failure = failure))
        else call.respond(home)
    }

    // GET /home/stream — the same page as /home, with each section sent as
    // soon as it loads, so a first Home shows its first shelves without
    // waiting for the slowest one.
    get("/home/stream") {
        Metrics.recordRequest("home/stream")
        if (!RateLimiter.check("home")) {
            call.respond(HttpStatusCode.TooManyRequests, ErrorResponseDto(error = "rate limited"))
            return@get
        }
        val pluginId = call.request.queryParameters["plugin"].orEmpty()
        val page = call.request.queryParameters["page"]?.toIntOrNull() ?: 1
        val provider = ProviderExecutor.findProvider(pluginId)
        if (provider == null || page < 1) {
            call.respond(HttpStatusCode.BadRequest,
                ErrorResponseDto(error = "invalid request", detail = "usage: /home/stream?plugin=<provider>&page=<n>"))
            return@get
        }
        WorkerWarmth.recordUse(provider, Op.HOME)
        val json = Json { encodeDefaults = true }
        call.respondTextWriter(contentType = ContentType("application", "x-ndjson")) {
            val writer = this
            fun send(event: HomeStreamEventDto) {
                val text = ndjsonLine(json, HomeStreamEventDto.serializer(), event)
                synchronized(writer) {
                    writer.write(text)
                    writer.flush()
                }
            }
            val last = call.withConnectionCancellation {
                // Shelves are queued here and written by this request's own
                // coroutine. A shelf from an extension arrives on the thread
                // that reads its worker: writing the socket there would stall
                // every call on that worker behind a slow reader, and a closed
                // connection would make the worker look broken and be stopped.
                val shelves = Channel<HomeStreamEventDto>(Channel.UNLIMITED)
                val writing = launch(Dispatchers.IO) { for (shelf in shelves) send(shelf) }
                val outcome = try {
                    val home = ProviderExecutor.loadHome(provider, page) { shelf ->
                        shelves.trySend(HomeStreamEventDto(type = "shelf", index = shelf.index, lists = shelf.lists))
                    }
                    val failure = home.failures.firstOrNull()
                    if (home.outcome == "failure" && failure != null) HomeStreamEventDto(type = "error", error = failure.publicMessage, failure = failure)
                    else HomeStreamEventDto(type = "done", home = home)
                } catch (failure: OperationException) {
                    HomeStreamEventDto(type = "error", error = failure.failure.publicMessage, failure = failure.failure)
                } finally {
                    shelves.close()
                }
                // Every shelf is written before the page's last line.
                writing.join()
                outcome
            }
            send(last)
        }
    }

    get("/details") {
        Metrics.recordRequest("details")
        if (!RateLimiter.check("details")) {
            call.respond(HttpStatusCode.TooManyRequests, ErrorResponseDto(error = "rate limited"))
            return@get
        }
        val pluginId = call.request.queryParameters["plugin"].orEmpty()
        val url = call.request.queryParameters["url"].orEmpty()
        if (pluginId.isBlank() || url.isEmpty()) {
            call.respond(
                HttpStatusCode.BadRequest,
                ErrorResponseDto(
                    error = "invalid request",
                    detail = "usage: /details?plugin=<provider>&url=<result url>[&refresh=1][&background=1]",
                ),
            )
            return@get
        }
        // 422, distinct from a malformed request: the provider is missing,
        // disabled, or named by a title that two installations share.
        val provider = ProviderExecutor.findProvider(pluginId)
        if (provider == null) {
            call.respond(
                HttpStatusCode.UnprocessableEntity,
                ErrorResponseDto(error = "provider unavailable", detail = ProviderExecutor.unavailableReason(pluginId)),
            )
            return@get
        }

        val refresh = call.request.queryParameters["refresh"] == "1"
        // background=1: the app's own library fill, episode checks and pages
        // loaded for a resting pointer, which aren't the user using the extension.
        if (call.request.queryParameters["background"] != "1") WorkerWarmth.recordUse(provider, Op.DETAILS)
        val details = try { ProviderExecutor.loadDetails(provider, url, refresh) }
        catch (failure: OperationException) {
            call.respond(HttpStatusCode.fromValue(OperationFailures.status(failure.failure)),
                ErrorResponseDto(failure.failure.publicMessage, failure = failure.failure))
            return@get
        }
        call.respond(details)
    }

    // POST /links — episode data strings can be multi-KB; a GET URI cannot
    // carry them reliably (contract v2, ipc-api.md).
    post("/links") {
        Metrics.recordRequest("links")
        if (!RateLimiter.check("links")) {
            call.respond(HttpStatusCode.TooManyRequests, ErrorResponseDto(error = "rate limited"))
            return@post
        }
        val request = call.receive<LinksRequestDto>()
        if (request.data.isEmpty()) {
            call.respond(
                HttpStatusCode.BadRequest,
                ErrorResponseDto(
                    error = "invalid request",
                    detail = "usage: POST /links {\"plugin\": \"<provider>\", \"data\": \"<episode data>\"}",
                ),
            )
            return@post
        }
        // 422, distinct from a malformed request: the provider isn't
        // installed or is disabled. Download clients treat it as terminal.
        val provider = ProviderExecutor.findProvider(request.plugin)
        if (provider == null) {
            call.respond(
                HttpStatusCode.UnprocessableEntity,
                ErrorResponseDto(error = "provider unavailable", detail = ProviderExecutor.unavailableReason(request.plugin)),
            )
            return@post
        }

        WorkerWarmth.recordUse(provider, Op.LINKS)
        call.withConnectionCancellation {
            val links: LinksResponseDto = ProviderExecutor.loadLinks(provider, request.data, refresh = request.refresh, budgetMs = request.budgetMs)
            val failure = links.failures.firstOrNull()
            if (links.outcome == "failure" && failure != null) call.respond(HttpStatusCode.fromValue(OperationFailures.status(failure)),
                ErrorResponseDto(failure.publicMessage, failure = failure))
            else call.respond(links)
        }
    }

    // POST /extract — extractor-only resolution for one URL (trailers).
    post("/extract") {
        Metrics.recordRequest("extract")
        if (!RateLimiter.check("links")) {
            call.respond(HttpStatusCode.TooManyRequests, ErrorResponseDto(error = "rate limited"))
            return@post
        }
        val request = call.receive<ExtractRequestDto>()
        val target = request.url.trim()
        if (!(target.startsWith("https://", ignoreCase = true) || target.startsWith("http://", ignoreCase = true)) || target.length > 4096) {
            call.respond(
                HttpStatusCode.BadRequest,
                ErrorResponseDto(error = "invalid request", detail = "usage: POST /extract {\"url\": \"https://…\", \"referer\": null}"),
            )
            return@post
        }
        call.respond(ProviderExecutor.extract(target, request.referer))
    }

    // POST /links/stream — progressive NDJSON resolution (Player-Remediation-Plan
    // A2). Each extractor result is written the moment it is produced so the
    // client can start playback without waiting for the slowest extractor.
    post("/links/stream") {
        Metrics.recordRequest("links/stream")
        if (!RateLimiter.check("links")) {
            call.respond(HttpStatusCode.TooManyRequests, ErrorResponseDto(error = "rate limited"))
            return@post
        }
        val request = call.receive<LinksRequestDto>()
        if (request.data.isEmpty()) {
            call.respond(
                HttpStatusCode.BadRequest,
                ErrorResponseDto(
                    error = "invalid request",
                    detail = "usage: POST /links/stream {\"plugin\": \"<provider>\", \"data\": \"<episode data>\"}",
                ),
            )
            return@post
        }
        val provider = ProviderExecutor.findProvider(request.plugin)
        if (provider == null) {
            call.respond(
                HttpStatusCode.UnprocessableEntity,
                ErrorResponseDto(error = "provider unavailable", detail = ProviderExecutor.unavailableReason(request.plugin)),
            )
            return@post
        }
        WorkerWarmth.recordUse(provider, Op.LINKS)

        val json = Json { encodeDefaults = true }
        call.respondTextWriter(contentType = ContentType("application", "x-ndjson")) {
            val writer = this
            fun emit(event: LinksStreamEventDto) {
                val text = ndjsonLine(json, LinksStreamEventDto.serializer(), event)
                // Extractor callbacks fire from arbitrary threads.
                synchronized(writer) {
                    try {
                        writer.write(text)
                        writer.flush()
                    } catch (_: java.io.IOException) {
                        // Client closed the connection (broken pipe); ignore so it is not logged as provider failure.
                    }
                }
            }
            call.withConnectionCancellation {
                val response = withContext(Dispatchers.IO) {
                    ProviderExecutor.loadLinksStreaming(
                        provider,
                        request.data, refresh = request.refresh, budgetMs = request.budgetMs,
                        onLink = { link -> emit(LinksStreamEventDto(type = "link", link = link)) },
                        onSubtitle = { sub -> emit(LinksStreamEventDto(type = "subtitle", subtitle = sub)) },
                    )
                }
                emit(LinksStreamEventDto(type = "done", failures = response.failures, outcome = response.outcome, skipped = response.skipped))
            }
        }
    }

    // POST /links/verify/start|stop — keep-alive for links that carry
    // extractorData while a download/playback uses them (VerifierJobs).
    post("/links/verify/start") {
        Metrics.recordRequest("links/verify/start")
        if (!RateLimiter.check("media")) {
            call.respond(HttpStatusCode.TooManyRequests, ErrorResponseDto(error = "rate limited"))
            return@post
        }
        val request = call.receive<VerifierStartRequestDto>()
        call.respond(VerifierStartResponseDto(jobId = VerifierJobs.start(request.source, request.extractorData)))
    }

    post("/links/verify/stop") {
        Metrics.recordRequest("links/verify/stop")
        val request = call.receive<VerifierStopRequestDto>()
        VerifierJobs.stop(request.jobId)
        call.respond(mapOf("status" to "ok"))
    }

    // POST /workers/pin|unpin — the player keeps its provider's worker
    // running while it is open (ENG-02).
    post("/workers/pin") {
        Metrics.recordRequest("workers/pin")
        val request = call.receive<WorkerPinRequestDto>()
        val handle = (ProviderExecutor.findProvider(request.provider) as? com.lagradost.macos.worker.RemoteProvider)?.handle
        call.respond(WorkerPinResponseDto(pinId = handle?.let { com.lagradost.macos.worker.WorkerPool.pin(it) }))
    }

    // POST /workers/warm — starts the Home provider's worker while the app
    // is still starting, so the first Home request finds it running (PERF-02).
    post("/workers/warm") {
        Metrics.recordRequest("workers/warm")
        val request = call.receive<WorkerPinRequestDto>()
        val handle = (ProviderExecutor.findProvider(request.provider) as? com.lagradost.macos.worker.RemoteProvider)?.handle
        val warming = handle?.let { com.lagradost.macos.worker.WorkerPool.warm(it) } ?: false
        call.respond(mapOf("status" to if (warming) "starting" else "unchanged"))
    }

    // POST /workers/library — how many library titles come from each
    // provider; one of the things that decides which extensions stay running.
    post("/workers/library") {
        Metrics.recordRequest("workers/library")
        val request = call.receive<WorkerLibraryRequestDto>()
        com.lagradost.macos.worker.WorkerWarmth.libraryTitles = request.titles.entries
            .filter { it.key.length <= 200 && it.value > 0 }.take(500).associate { it.key to it.value.coerceAtMost(100_000) }
        call.respond(mapOf("status" to "ok"))
    }

    post("/workers/unpin") {
        Metrics.recordRequest("workers/unpin")
        val request = call.receive<WorkerUnpinRequestDto>()
        com.lagradost.macos.worker.WorkerPool.unpin(request.pinId)
        call.respond(mapOf("status" to "ok"))
    }

    // ---- Split-stream transport (audit A35): per-resource headers for one playback session.

    post("/media/inspect") {
        if (!RateLimiter.check("media")) {
            call.respond(HttpStatusCode.TooManyRequests, ErrorResponseDto(error = "rate limited"))
            return@post
        }
        val resource = call.receive<com.lagradost.macos.models.MediaRelayResourceDto>()
        call.respond(MediaRelay.inspect(MediaRelay.Resource(resource.url, resource.headers)))
    }

    post("/media/relay") {
        Metrics.recordRequest("media/relay")
        if (!RateLimiter.check("media")) {
            call.respond(HttpStatusCode.TooManyRequests, ErrorResponseDto(error = "rate limited"))
            return@post
        }
        val request = call.receive<MediaRelayRequestDto>()
        val registration = try {
            MediaRelay.register(request.resources.map { MediaRelay.Resource(it.url, it.headers) })
        } catch (_: IllegalArgumentException) {
            // Covers a rejected URL/header set; neither is echoed.
            call.respond(HttpStatusCode.BadRequest, ErrorResponseDto(error = "invalid request", detail = "unsupported media resource"))
            return@post
        }
        if (registration == null) {
            call.respond(HttpStatusCode.ServiceUnavailable, ErrorResponseDto(error = "relay capacity reached"))
            return@post
        }
        call.respond(MediaRelayResponseDto(registration.sessionId, registration.paths))
    }

    post("/media/relay/revoke") {
        Metrics.recordRequest("media/relay/revoke")
        MediaRelay.revoke(call.receive<MediaRelayRevokeRequestDto>().sessionId)
        call.respond(mapOf("status" to "ok"))
    }

    // Read by the native player, which cannot send the bearer token only to
    // this listener: the unguessable id is the credential (Main.kt).
    get("/media/relay/{id}") { MediaRelay.serve(call, call.parameters["id"].orEmpty(), head = false) }
    head("/media/relay/{id}") { MediaRelay.serve(call, call.parameters["id"].orEmpty(), head = true) }
    // Paths below a directory resource (segments named by a rewritten manifest), kept raw.
    get("/media/relay/{id}/{rest...}") { MediaRelay.serve(call, call.parameters["id"].orEmpty(), head = false, rest = relayRest(call)) }
    head("/media/relay/{id}/{rest...}") { MediaRelay.serve(call, call.parameters["id"].orEmpty(), head = true, rest = relayRest(call)) }

    // Legacy GET /links retained for one release; logged as deprecated.
    get("/links") {
        Metrics.recordRequest("links(deprecated)")
        DaemonLog.warn("links.deprecated_get_used")
        val pluginId = call.request.queryParameters["plugin"].orEmpty()
        val data = call.request.queryParameters["data"].orEmpty()
        val provider = ProviderExecutor.findProvider(pluginId)
        if (provider == null || data.isEmpty()) {
            call.respond(
                HttpStatusCode.BadRequest,
                ErrorResponseDto(error = "invalid request", detail = "use POST /links with a JSON body"),
            )
            return@get
        }
        val links: LinksResponseDto = ProviderExecutor.loadLinks(provider, data)
        call.respond(links)
    }

    get("/solve/pending") {
        Metrics.recordRequest("solve/pending")
        val waitMs = call.request.queryParameters["waitMs"]?.toLongOrNull() ?: 0
        call.respond(
            PendingSignal.awaitSolve(waitMs) { SolveBridge.listPending() }.map { task ->
                SolvePendingDto(taskId = task.taskId, targetUrl = task.targetUrl, ageMs = task.ageMs, userAgent = task.userAgent)
            },
        )
    }

    post("/solve-callback") {
        Metrics.recordRequest("solve-callback")
        val request = call.receive<SolveCallbackRequestDto>()
        val completed = SolveBridge.complete(request.taskId, request.targetUrl, request.cookies)
        if (completed) {
            call.respond(mapOf("status" to "ok"))
        } else {
            call.respond(
                HttpStatusCode.NotFound,
                ErrorResponseDto(error = "unknown task", detail = "no pending solve task '${request.taskId}'"),
            )
        }
    }

    post("/solve-failed") {
        Metrics.recordRequest("solve-failed")
        val request = call.receive<SolveFailedRequestDto>()
        if (SolveBridge.fail(request.taskId)) {
            call.respond(mapOf("status" to "ok"))
        } else {
            call.respond(
                HttpStatusCode.NotFound,
                ErrorResponseDto(error = "unknown task", detail = "no pending solve task '${request.taskId}'"),
            )
        }
    }

    // ---- Native JavaScript media resolution (plan RT-11): the app runs pages in WebKit for WebViewResolver.

    get("/media/pending") {
        Metrics.recordRequest("media/pending")
        val waitMs = call.request.queryParameters["waitMs"]?.toLongOrNull() ?: 0
        call.respond(PendingSignal.awaitMedia(waitMs) { MediaResolveBridge.pending() })
    }

    post("/media/observe") {
        Metrics.recordRequest("media/observe")
        call.respond(MediaResolveBridge.observe(call.receive<MediaObserveRequestDto>()))
    }

    post("/media/complete") {
        Metrics.recordRequest("media/complete")
        if (MediaResolveBridge.complete(call.receive<MediaCompleteRequestDto>())) call.respond(mapOf("status" to "ok"))
        else call.respond(HttpStatusCode.NotFound, ErrorResponseDto(error = "unknown task"))
    }

    // ---- Extension-created WebViews (RT-14): the app runs them in WebKit.

    /**
     * Where the app sends the network traffic of WebKit content an extension
     * asked for (security audit 2026-11, H1): a SOCKS5 proxy that connects only
     * to public addresses. Bearer-authenticated like every route; the app
     * refuses to load such content without it.
     */
    get("/webview/egress") {
        Metrics.recordRequest("webview/egress")
        call.respond(com.lagradost.macos.worker.WorkerEgressProxy.webContent.settings)
    }

    get("/webview/pending") {
        Metrics.recordRequest("webview/pending")
        val waitMs = call.request.queryParameters["waitMs"]?.toLongOrNull() ?: 0
        call.respond(PendingSignal.awaitWebView(waitMs) { WebViewSessionBridge.pending() })
    }

    post("/webview/complete") {
        Metrics.recordRequest("webview/complete")
        if (WebViewSessionBridge.complete(call.receive<WebViewResultDto>())) call.respond(mapOf("status" to "ok"))
        else call.respond(HttpStatusCode.NotFound, ErrorResponseDto(error = "unknown command"))
    }

    post("/webview/event") {
        Metrics.recordRequest("webview/event")
        if (WebViewSessionBridge.event(call.receive<WebViewEventDto>())) call.respond(mapOf("status" to "ok"))
        else call.respond(HttpStatusCode.NotFound, ErrorResponseDto(error = "unknown session"))
    }

    // ---- Network settings (Offline-Features-Plan Phase 3)

    get("/settings/network") {
        Metrics.recordRequest("settings/network")
        call.respond(networkSettingsDto())
    }

    post("/settings/network") {
        Metrics.recordRequest("settings/network")
        if (!RateLimiter.check("write")) {
            call.respond(HttpStatusCode.TooManyRequests, ErrorResponseDto(error = "rate limited"))
            return@post
        }
        val request = call.receive<NetworkSettingsDto>()
        val requested = DaemonState.NetworkSettings(
            dns = request.dns,
            customDohUrl = request.customDohUrl,
            httpCacheMb = request.httpCacheMb,
            retryOnNetworkError = request.retryOnNetworkError,
            // Older clients do not send it: keep what the user chose.
            githubMirror = request.githubMirror ?: NetworkSetup.current.githubMirror,
        )
        val applied = try {
            NetworkSetup.apply(requested)
        } catch (e: IllegalArgumentException) {
            call.respond(HttpStatusCode.BadRequest, ErrorResponseDto(error = "invalid settings", detail = e.message))
            return@post
        }
        com.lagradost.macos.worker.WorkerPool.broadcastNetwork(applied)
        DaemonState.setNetworkSettings(applied)
        // Responses fetched through the old resolver may be the blocked
        // or poisoned ones the user is switching away from.
        ProviderExecutor.invalidateCaches()
        DaemonLog.info("network.settings_changed", mapOf("dns" to applied.dns, "cacheMb" to applied.httpCacheMb))
        call.respond(networkSettingsDto())
    }

    post("/settings/network/clearCache") {
        Metrics.recordRequest("settings/network/clearCache")
        NetworkSetup.clearCache()
        // Every worker keeps its own cache (PERF-04).
        com.lagradost.macos.worker.WorkerPool.clearHttpCaches()
        ProviderExecutor.invalidateCaches()
        call.respond(networkSettingsDto())
    }

    post("/network/test") {
        Metrics.recordRequest("network/test")
        if (!RateLimiter.check("diagnose")) {
            call.respond(HttpStatusCode.TooManyRequests, ErrorResponseDto(error = "rate limited", detail = "wait a few seconds between tests"))
            return@post
        }
        val request = call.receive<ConnectivityTestRequestDto>()
        val targets = ProviderExecutor.providers(request.providers.ifEmpty { null })
            .map { it.name to it.mainUrl }
            .distinctBy { it.second.lowercase() }
        call.respond(ConnectivityTester.test(targets))
    }

    // NDJSON: one result per provider as it finishes, then "done".
    post("/test/run") {
        Metrics.recordRequest("test/run")
        if (!RateLimiter.check("diagnose")) {
            call.respond(HttpStatusCode.TooManyRequests, ErrorResponseDto(error = "rate limited", detail = "a test run just finished — wait a few seconds"))
            return@post
        }
        val request = call.receive<ProviderTestRequestDto>()
        val providers = ProviderExecutor.providers(request.providers.ifEmpty { null })
        val query = request.query?.trim()?.take(100)?.ifEmpty { null } ?: ProviderTester.DEFAULT_QUERY
        val json = Json { encodeDefaults = true }
        call.respondTextWriter(contentType = ContentType("application", "x-ndjson")) {
            val writer = this
            fun emit(event: ProviderTestEventDto) {
                val text = ndjsonLine(json, ProviderTestEventDto.serializer(), event)
                synchronized(writer) {
                    writer.write(text)
                    writer.flush()
                }
            }
            ProviderTester.runAll(providers, query) { emit(ProviderTestEventDto(type = "result", result = it)) }
            emit(ProviderTestEventDto(type = "done", total = providers.size))
        }
    }

    /** Redacted support bundle (plan T8.5); the client saves it where the user chooses. */
    get("/diagnostics/export") {
        Metrics.recordRequest("diagnostics/export")
        val health = com.lagradost.macos.models.HealthDto(
            uptimeMs = System.currentTimeMillis() - Metrics.startedAtMs,
            providersLoaded = PluginBridge.allProviders().size,
        )
        call.respondText(DiagnosticsExport.build(health).toString(), ContentType.Application.Json)
    }

    get("/diagnostics") {
        Metrics.recordRequest("diagnostics")
        call.respond(Metrics.snapshot())
    }
}

private fun networkSettingsDto(): NetworkSettingsDto {
    val current = NetworkSetup.current
    return NetworkSettingsDto(
        dns = current.dns,
        customDohUrl = current.customDohUrl,
        httpCacheMb = current.httpCacheMb,
        retryOnNetworkError = current.retryOnNetworkError,
        githubMirror = current.githubMirror,
        resolvers = com.lagradost.macos.network.DohProvider.entries.map { ResolverOptionDto(it.id, it.label, it.filtering) },
        cacheSizeBytes = NetworkSetup.cacheSizeBytes() + com.lagradost.macos.worker.WorkerPool.httpCacheBytes(),
    )
}

/** The raw (still percent-encoded) path and query after `/media/relay/<id>/`. */
private fun relayRest(call: io.ktor.server.application.ApplicationCall): String {
    val uri = call.request.uri
    val afterPrefix = uri.removePrefix(MediaRelay.PATH_PREFIX)
    return afterPrefix.substringAfter('/', "")
}
