package com.lagradost.macos

import com.lagradost.cloudstream3.MainAPI
import com.lagradost.cloudstream3.SubtitleFile
import com.lagradost.cloudstream3.newAudioFile
import com.lagradost.cloudstream3.newSubtitleFile
import com.lagradost.cloudstream3.utils.CLEARKEY_DRM_UUID
import com.lagradost.cloudstream3.utils.ExtractorLink
import com.lagradost.cloudstream3.utils.ExtractorLinkType
import com.lagradost.cloudstream3.utils.Levenshtein
import com.lagradost.cloudstream3.utils.newDrmExtractorLink
import com.lagradost.cloudstream3.utils.newExtractorLink
import com.lagradost.cloudstream3.utils.schemaStripRegex
import com.lagradost.macos.models.LinksResponseDto
import com.lagradost.macos.models.OperationFailureDto
import com.lagradost.macos.models.StreamLinkDto
import com.lagradost.macos.models.SubtitleDto
import com.lagradost.macos.worker.ExtractRequest
import com.lagradost.macos.worker.ExtractorDescriptor
import com.lagradost.macos.worker.FrameCodec
import com.lagradost.macos.worker.Op
import com.lagradost.macos.worker.RemoteProvider
import com.lagradost.macos.worker.WorkerHandle
import com.lagradost.macos.worker.WorkerPlugin
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Semaphore
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext

/**
 * State of one routed extraction, carried in the coroutine context:
 * installations already on the route, its depth and its deadline. Absent when
 * a route starts. The deadline is monotonic and local to this process; across
 * processes only the remaining duration is sent.
 */
internal class ExtractorRoute private constructor(
    val visited: Set<String>,
    val hops: Int,
    private val deadlineAt: Long,
    /** Collects failures of routed calls for callers that report them. */
    val failures: MutableList<OperationFailureDto>?,
) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<ExtractorRoute> {
        private fun monotonicMs(): Long = System.nanoTime() / 1_000_000

        /** A route that must finish within [budgetMs] from now. */
        fun within(budgetMs: Long, visited: Set<String> = emptySet(), hops: Int = 0,
            failures: MutableList<OperationFailureDto>? = null) = ExtractorRoute(visited, hops, monotonicMs() + budgetMs, failures)
    }

    fun remainingMs(): Long = deadlineAt - monotonicMs()

    /** The same route and deadline, reporting failures to [sink]. */
    fun reportingTo(sink: MutableList<OperationFailureDto>) = ExtractorRoute(visited, hops, deadlineAt, sink)
}

/**
 * Routes a URL that no in-process extractor claims to the worker whose
 * extension registered a matching extractor. On Android every
 * extension's extractors share one process; here each extension has its own,
 * so without routing a provider could only use built-ins and its own
 * extractors.
 *
 * Matching mirrors the library's `loadExtractor`: newest installation first,
 * URL prefix before mirror-domain similarity, which compares scheme and host
 * alone. Stopped workers are started on
 * demand from the descriptors persisted with the install receipt. Routes are
 * bounded by visited installations (no cycles), [MAX_HOPS], the caller's
 * deadline and [MAX_CONCURRENT_ROUTES]; workers can lie about route state, so
 * the concurrency bound is what finally caps a misbehaving one.
 */
internal object ExtractorRouter {
    const val MAX_HOPS = 3
    const val MAX_CANDIDATES = 3
    const val MAX_CONCURRENT_ROUTES = 16
    const val MIN_BUDGET_MS = 2_000L
    private const val MAX_VISITED = 16
    const val MAX_URL_LENGTH = 8_192
    private const val MAX_FAILURES = 8
    /** As long as a host's name can be. */
    private const val MAX_HOST_LENGTH = 253
    private val HOST_NAME = Regex("[\\p{L}\\p{N}._-]+(:[0-9]{1,5})?")

    private val routes = Semaphore(MAX_CONCURRENT_ROUTES)

    /** Loaded (enabled, current) worker generations with their extractors, newest first. Tests replace it. */
    @Volatile internal var registrations: () -> List<Pair<WorkerHandle, List<ExtractorDescriptor>>> = ::loadedRegistrations

    private fun loadedRegistrations(): List<Pair<WorkerHandle, List<ExtractorDescriptor>>> =
        PluginBridge.getAllLoadedDescriptors()
            .mapNotNull { (it.plugin as? WorkerPlugin)?.handle }
            .filter { !it.retired }
            .sortedByDescending { it.record.installedAt }
            .map { it to (it.initResult?.extractors ?: it.record.extractorDescriptors) }
            .filter { it.second.isNotEmpty() }

    /** Installations to try for [url], at most one per installation. */
    fun candidates(url: String, exclude: Set<String>): List<WorkerHandle> {
        val urlHost = hostOf(url)
        // The hosts are compared by themselves too: for a short one, the shared "https://" alone makes the addresses look alike.
        val byMirror = if (urlHost.length > MAX_HOST_LENGTH) emptyList() else matching(exclude) { extractor, host ->
            Levenshtein.partialRatio(schemeOf(extractor.mainUrl) + host, schemeOf(url) + urlHost) > 80 &&
                Levenshtein.partialRatio(host, urlHost) > 60
        }
        return (byPrefix(url, exclude) + byMirror).distinctBy { it.installationId }.take(MAX_CANDIDATES)
    }

    /** Installations with an extractor that [url] begins with. */
    private fun byPrefix(url: String, exclude: Set<String>): List<WorkerHandle> {
        val compareUrl = url.lowercase().replace(schemaStripRegex, "")
        return matching(exclude) { extractor, _ -> compareUrl.startsWith(extractor.mainUrl.lowercase().replace(schemaStripRegex, "")) }
    }

    private fun matching(exclude: Set<String>, test: (ExtractorDescriptor, host: String) -> Boolean): List<WorkerHandle> =
        registrations().filter { (handle, extractors) ->
            handle.installationId !in exclude && extractors.any { extractor ->
                claimedHost(extractor.mainUrl)?.let { test(extractor, it) } == true
            }
        }.map { it.first }

    /** The host an address names, without scheme and `www.`. */
    private fun hostOf(url: String): String =
        url.lowercase().replace(schemaStripRegex, "").substringBefore('/').substringBefore('?').substringBefore('#')

    private fun schemeOf(url: String): String = url.substringBefore("//", "").lowercase() + "//"

    /**
     * The host an extractor may claim, or null when its address names none
     * (`https://`, `https://a`): it would match every address, and so receive
     * the links other extensions ask to have extracted.
     */
    private fun claimedHost(mainUrl: String): String? =
        hostOf(mainUrl).takeIf { it.length in 4..MAX_HOST_LENGTH && it.indexOf('.') > 0 && HOST_NAME.matches(it) }

    /**
     * Tries candidates in order until one yields links or subtitles. Null when
     * the route may not continue or nothing matches; otherwise the (sanitized)
     * result, possibly empty with failures. With [exactOnly] only extensions
     * that name the URL's host are asked, none for a like name.
     */
    suspend fun route(url: String, referer: String?, route: ExtractorRoute, waitForCapacity: Boolean = true, exactOnly: Boolean = false): LinksResponseDto? {
        if (route.hops >= MAX_HOPS || url.length > MAX_URL_LENGTH || !url.startsWith("http", ignoreCase = true)) return null
        val candidates = if (exactOnly) byPrefix(url, route.visited).take(MAX_CANDIDATES) else candidates(url, route.visited)
        if (candidates.isEmpty()) return null
        val failures = mutableListOf<OperationFailureDto>()
        if (!routes.tryAcquire()) {
            failures += OperationFailures.capture(null, "extract", WorkerCapacityException()).failure
            return empty(failures)
        }
        try {
            for (handle in candidates) {
                val remaining = route.remainingMs()
                if (remaining < MIN_BUDGET_MS) break
                val request = ExtractRequest(url, referer, (route.visited + handle.installationId).toList(), route.hops + 1,
                    remaining - OperationBudget.WORKER_MARGIN_MS)
                val response = try {
                    handle.call(Op.EXTRACT, FrameCodec.json.encodeToJsonElement(ExtractRequest.serializer(), request),
                        LinksResponseDto.serializer(), remaining, waitForCapacity = waitForCapacity)
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (failure: Throwable) {
                    if (failure is VirtualMachineError && failure !is StackOverflowError) throw failure
                    failures += OperationFailures.capture(null, "extract", failure).failure.copy(installationId = handle.installationId)
                    continue
                }
                val clean = sanitize(response, handle.installationId)
                if (clean.links.isNotEmpty() || clean.subtitles.isNotEmpty()) return clean.copy(failures = failures + clean.failures)
                failures += clean.failures
            }
        } finally { routes.release() }
        return empty(failures)
    }

    /** Whether an extension other than [origin] ships an extractor that names [url]'s very host. */
    fun claimsExactly(url: String, origin: String): Boolean = byPrefix(url, setOf(origin)).isNotEmpty()

    /**
     * Extracts [url] (a trailer) as [provider]'s own extension would: in that extension's
     * process, whose `loadExtractor` tries its extractors and the built-in ones
     * and asks the engine for those of others.
     */
    suspend fun extractFor(provider: MainAPI, url: String, referer: String?): LinksResponseDto {
        if (provider !is RemoteProvider) return ProviderExecutor.extract(url, referer)
        val request = ExtractRequest(url, referer, visited = listOf(provider.handle.installationId), hops = 0, budgetMs = OperationBudget.DEFAULT_MS)
        return try {
            sanitize(provider.handle.call(Op.EXTRACT, FrameCodec.json.encodeToJsonElement(ExtractRequest.serializer(), request),
                LinksResponseDto.serializer(), OperationBudget.DEFAULT_MS + OperationBudget.WORKER_MARGIN_MS),
                provider.handle.installationId, PluginBridge.providerId(provider))
        } catch (failure: Throwable) {
            empty(listOf(OperationFailures.capture(provider, "extract", failure).failure))
        }
    }

    /**
     * Answers a worker's nested extraction request. The worker's route state is
     * untrusted: the origin is always added to the visited set and the budget
     * is clamped to the engine's own default. The calling worker is itself the
     * busy capacity, so a full pool is refused at once rather than waited on.
     */
    suspend fun answer(originInstallation: String, request: ExtractRequest): LinksResponseDto {
        val visited = request.visited.asSequence().take(MAX_VISITED)
            .filter { RepositoryService.normalizedHash(it) == it }.toSet() + originInstallation
        val budget = (request.budgetMs ?: OperationBudget.DEFAULT_MS).coerceIn(0, OperationBudget.DEFAULT_MS)
        val route = ExtractorRoute.within(budget, visited, request.hops.coerceIn(0, MAX_HOPS))
        return route(request.url, request.referer?.take(MAX_URL_LENGTH), route, waitForCapacity = false, exactOnly = request.exactOnly) ?: empty(emptyList())
    }

    private fun empty(failures: List<OperationFailureDto>) = LinksResponseDto(provider = "extractor",
        failures = failures.take(MAX_FAILURES), outcome = if (failures.isEmpty()) "success" else "failure")

    /** Worker output is untrusted: bound it and sanitize every URL. */
    fun sanitize(response: LinksResponseDto, installationId: String, providerId: String? = null): LinksResponseDto = response.copy(
        provider = "extractor",
        providerId = null,
        links = response.links.take(RemoteProvider.MAX_LINKS).map(RemoteProvider::cleanLink),
        subtitles = response.subtitles.take(RemoteProvider.MAX_SUBTITLES).map(RemoteProvider::cleanSubtitle),
        failures = response.failures.take(MAX_FAILURES).map { OperationFailures.fromWorker(it, installationId, providerId) },
    )

    /** Hands a routed result to the library callbacks; true when anything was produced. */
    suspend fun deliver(result: LinksResponseDto, onSubtitle: (SubtitleFile) -> Unit, onLink: (ExtractorLink) -> Unit): Boolean {
        result.subtitles.forEach { onSubtitle(toSubtitleFile(it)) }
        val links = result.links.mapNotNull { toExtractorLink(it) }
        links.forEach(onLink)
        return links.isNotEmpty() || result.subtitles.isNotEmpty()
    }

    internal suspend fun toSubtitleFile(dto: SubtitleDto): SubtitleFile = newSubtitleFile(dto.language, dto.url) {
        headers = dto.headers.ifEmpty { null }
    }

    /**
     * Rebuilds a library link. Playlist links (segment lists with durations)
     * don't survive the DTO and are skipped.
     */
    @OptIn(kotlin.uuid.ExperimentalUuidApi::class)
    internal suspend fun toExtractorLink(dto: StreamLinkDto): ExtractorLink? {
        if (dto.isPlaylist) return null
        val type = runCatching { ExtractorLinkType.valueOf(dto.type) }.getOrNull() ?: return null
        val referer = dto.headers.entries.firstOrNull { it.key.equals("referer", ignoreCase = true) }?.value.orEmpty()
        val audio = dto.audioTracks.map { track ->
            newAudioFile(track.url) { headers = track.headers; label = track.label; language = track.language }
        }
        val rest: suspend ExtractorLink.() -> Unit = {
            this.quality = dto.quality
            this.headers = dto.headers.filterKeys { !it.equals("referer", ignoreCase = true) }
            this.referer = referer
            this.extractorData = dto.extractorData
            this.audioTracks = audio
        }
        // The key in the link is the only protection that crosses ([LinkIntake.clearKey]).
        val drm = dto.drm ?: return newExtractorLink(dto.source, dto.name, dto.url, type, rest)
        return newDrmExtractorLink(dto.source, dto.name, dto.url, type, CLEARKEY_DRM_UUID) {
            rest()
            this.kid = drm.kid
            this.key = drm.key
        }
    }
}
