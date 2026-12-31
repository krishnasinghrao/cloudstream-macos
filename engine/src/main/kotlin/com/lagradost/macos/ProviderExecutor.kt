package com.lagradost.macos

import com.lagradost.cloudstream3.AnimeLoadResponse
import com.lagradost.cloudstream3.AnimeSearchResponse
import com.lagradost.cloudstream3.HomePageList
import com.lagradost.cloudstream3.LiveStreamLoadResponse
import com.lagradost.cloudstream3.MainAPI
import com.lagradost.cloudstream3.MainPageRequest
import com.lagradost.cloudstream3.MovieLoadResponse
import com.lagradost.cloudstream3.MovieSearchResponse
import com.lagradost.cloudstream3.Score
import com.lagradost.cloudstream3.SearchResponse
import com.lagradost.cloudstream3.TvSeriesLoadResponse
import com.lagradost.cloudstream3.TvSeriesSearchResponse
import com.lagradost.cloudstream3.fixUrl
import com.lagradost.cloudstream3.isMovieType
import com.lagradost.macos.models.ActorDto
import com.lagradost.macos.models.DetailsDto
import com.lagradost.macos.models.EpisodeDto
import com.lagradost.macos.models.HomePageDto
import com.lagradost.macos.models.HomeShelfDto
import com.lagradost.macos.models.HomePageListDto
import com.lagradost.macos.models.LinksResponseDto
import com.lagradost.macos.models.NextAiringDto
import com.lagradost.macos.models.SeasonNameDto
import com.lagradost.macos.models.TrailerDto
import com.lagradost.cloudstream3.EpisodeResponse
import com.lagradost.macos.models.SearchResultDto
import com.lagradost.macos.models.StreamLinkDto
import com.lagradost.macos.models.SubtitleDto
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.ensureActive
import com.lagradost.macos.models.OperationFailureDto
import com.lagradost.macos.worker.RemoteProvider

/**
 * Executes provider calls across all loaded plugins with structured concurrency.
 *
 * Coroutine deadlines cancel cooperative provider work. Blocking callbacks still
 * require the isolated-worker boundary before hard deadlines can be guaranteed.
 * Every call is recorded into [Metrics] for /diagnostics, and disabled
 * providers (DaemonState) are skipped.
 */
object ProviderExecutor {
    private const val REMOTE_MARGIN_MS = OperationBudget.WORKER_MARGIN_MS
    private const val EXTRACT_TIMEOUT_MS = OperationBudget.DEFAULT_MS

    /** Providers the user disabled in Settings are invisible to all queries. */
    private fun usable(providers: List<MainAPI>): List<MainAPI> =
        providers.filter { DaemonState.isProviderEnabled(PluginBridge.providerId(it)) }

    /** Visible providers (enabled + optional provider ID, name or installation filter). */
    fun providers(filter: List<String>? = null): List<MainAPI> =
        usable(PluginBridge.allProviders()).filter { provider ->
            filter == null || filter.isEmpty() ||
                PluginBridge.providerId(provider) in filter || provider.name in filter || provider.sourcePlugin in filter
        }

    /** Exact provider ID, or a provider name when it is unambiguous. */
    fun findProvider(idOrName: String): MainAPI? =
        PluginBridge.findProvider(idOrName)?.takeIf { DaemonState.isProviderEnabled(PluginBridge.providerId(it)) }

    /** Why [findProvider] returned nothing, as a sentence the client can show. */
    fun unavailableReason(idOrName: String): String = unavailable(idOrName).message

    /** [unavailableReason] for a request that is refused with it, which the log then shows, with a code for the reason. */
    fun refuseUnavailable(idOrName: String): String {
        val why = unavailable(idOrName)
        // An ID or a name from an old record, so bounded; never a title.
        DaemonLog.info("provider.unavailable", mapOf("provider" to idOrName.trim().take(200), "reason" to why.code))
        return why.message
    }

    private class Unavailable(val code: String, val message: String)

    private fun unavailable(idOrName: String): Unavailable {
        val needle = idOrName.trim()
        if (needle.isEmpty()) return Unavailable("not_given", "No provider was given for this title.")
        val loaded = PluginBridge.allProviders()
        if (loaded.count { it.name == needle } > 1) {
            return Unavailable("ambiguous", "More than one installed provider is named “$needle”. Choose which one owns this title (Library ▸ Choose Provider…).")
        }
        // An ID is `<installationId>:<name>`; a bare name comes from older or imported records.
        val installationId = needle.substringBefore(':', "").takeIf { it.length == 64 }
        val name = if (installationId != null) needle.substringAfter(':') else needle
        loaded.firstOrNull { PluginBridge.providerId(it) == needle || it.name == name }?.let {
            return Unavailable("provider_off", "The provider “${it.name}” is turned off. Turn it on in Settings ▸ Extensions.")
        }
        val installations = DaemonState.snapshot().installations.values
        val owner = installations.firstOrNull { it.id == installationId }
            ?: installations.firstOrNull { name in it.providerNames }
            ?: return Unavailable("not_installed", "No installed extension provides “$name”. Install it from Settings ▸ Extensions.")
        val extension = owner.metadata.name.ifBlank { owner.internalName }
        val manager = RepositoryService.installations
        return when {
            owner.revokedReason != null -> Unavailable("revoked", "The extension “$extension” is disabled: ${owner.revokedReason}")
            owner.quarantinedReason != null -> Unavailable("quarantined", "The extension “$extension” was stopped: ${owner.quarantinedReason}")
            !owner.enabled -> Unavailable("extension_off", "The extension “$extension” is turned off. Turn it on in Settings ▸ Extensions.")
            name !in owner.providerNames && owner.providerNames.isNotEmpty() -> Unavailable("no_longer_provided",
                "The extension “$extension” no longer provides “$name” (it now provides ${owner.providerNames.joinToString { "“$it”" }}). Choose another provider for this title.")
            manager.lastError(owner.id) != null -> Unavailable("could_not_start", "The extension “$extension” could not start: ${manager.lastError(owner.id)}")
            manager.restoreState.phase == "restoring" -> Unavailable("starting", "The extension “$extension” is still starting. Try again in a moment.")
            else -> Unavailable("not_loaded", "The extension “$extension” is installed but did not load “$name”. Retry it in Settings ▸ Extensions.")
        }
    }

    /** Bounded fan-out so one query cannot occupy every IO worker. */
    private val searchPermits = kotlinx.coroutines.sync.Semaphore(8)

    /**
     * Of one fan-out's searches, at most this many run on a
     * worker that had to be started, so a search across many extensions
     * doesn't start a dozen worker JVMs (about 300 MB each) and push out the
     * ones in use.
     */
    const val FAN_OUT_WORKER_STARTS = 4

    /** One per fan-out (a search across providers); see [FAN_OUT_WORKER_STARTS]. */
    fun fanOutStarts() = kotlinx.coroutines.sync.Semaphore(FAN_OUT_WORKER_STARTS)

    /** One fan-out's start slots, and how many of its searches took one. */
    class FanOutStarts(val slots: kotlinx.coroutines.sync.Semaphore) {
        val taken = java.util.concurrent.atomic.AtomicInteger()

        /**
         * Waits for a start slot for [handle]'s search, or for its worker to
         * run or start on its own (an earlier search began it), which needs
         * none. Returns whether a slot was taken.
         */
        internal suspend fun acquire(handle: com.lagradost.macos.worker.WorkerHandle): Boolean {
            val pool = com.lagradost.macos.worker.WorkerPool
            if (pool.isActive(handle)) return false
            if (slots.tryAcquire()) { taken.incrementAndGet(); return true }
            var acquired = false
            try {
                coroutineScope {
                    val turn = launch { slots.acquire(); acquired = true }
                    val active = launch { pool.awaitActive(handle); turn.cancel() }
                    turn.join()
                    active.cancel()
                }
            } catch (cancelled: Throwable) {
                if (acquired) slots.release()
                throw cancelled
            }
            if (acquired) taken.incrementAndGet()
            return acquired
        }
    }

    /**
     * The order a fan-out asks providers in, as indices into
     * [providers]: those whose worker is running first, then the most
     * recently used. Ties keep their listed order.
     */
    internal fun fanOutOrder(
        providers: List<MainAPI>,
        running: (MainAPI) -> Boolean = { (it as? RemoteProvider)?.handle?.running == true },
        lastUsed: (MainAPI) -> Long = { (it as? RemoteProvider)?.handle?.lastUsed ?: 0L },
    ): List<Int> = providers.indices.sortedWith(
        compareByDescending<Int> { running(providers[it]) }.thenByDescending { lastUsed(providers[it]) },
    )

    // ------------------------------------------------------------------ search

    /**
     * Parallel search across [providers]. Each provider runs on Dispatchers.IO
     * with an individual [SEARCH_TIMEOUT_MS] barrier. Failures are contained:
     * one broken provider never affects the others. [onResult] gets each
     * provider's outcome as it finishes, on any thread.
     */
    suspend fun searchAll(query: String, providers: List<MainAPI>, onResult: (ProviderSearchResult) -> Unit = {}): List<SearchResultDto> =
        coroutineScope {
            val listed = usable(providers)
            val starts = FanOutStarts(fanOutStarts())
            // Said before any of them runs, so that starting one never stops
            // another whose turn in this search is still to come.
            val expected = listed.map { (it as? RemoteProvider)?.handle?.expectCall() }
            val begun = System.nanoTime()
            var complete = false
            try {
                // Asked in fan-out order; results keep the listed order.
                val searches = arrayOfNulls<Deferred<ProviderSearchResult>>(listed.size)
                for (index in fanOutOrder(listed)) {
                    searches[index] = async(Dispatchers.IO) {
                        try { searchOne(listed[index], query, starts, expected = expected[index]).also(onResult) } finally { expected[index]?.close() }
                    }
                }
                searches.map { it!!.await() }.flatMap { it.results }.also { complete = true }
            } finally {
                expected.forEach { it?.close() } // those a cancelled search never got to
                // How many extensions a search had to start; a replaced one (typing) says so.
                DaemonLog.info("search.finished", mapOf("extensions" to expected.count { it != null }, "started" to starts.taken.get(),
                    "outcome" to if (complete) "complete" else "replaced", "ms" to (System.nanoTime() - begun) / 1_000_000))
            }
        }

    /** Outcome of one provider's search for the streaming endpoint. */
    data class ProviderSearchResult(
        val provider: String,
        val results: List<SearchResultDto>,
        val error: String?,
        val providerId: String = provider,
        val failure: OperationFailureDto? = null,
    )

    /**
     * Searches a single provider with the full barrier treatment — used by the
     * NDJSON streaming endpoint so faster providers surface first.
     *
     * @param fresh asks the extension even when a recent answer is remembered
     *   or the same search is running (the extension test must measure the
     *   site, not this memory). Its answer is remembered as usual.
     */
    internal suspend fun searchOne(provider: MainAPI, query: String, starts: FanOutStarts? = null,
        fresh: Boolean = false, expected: AutoCloseable? = null): ProviderSearchResult {
        val key = searchCacheKey(provider, query)
        if (fresh) return runSearch(provider, query, starts, key, expected)
        cachedSearch(key)?.let { return it }
        return joinSearchFlight(key) { runSearch(provider, query, starts, key, expected) }
    }

    private suspend fun runSearch(provider: MainAPI, query: String, starts: FanOutStarts?,
        key: String, expected: AutoCloseable?): ProviderSearchResult {
        val generation = cacheGeneration.get()
        // A search whose worker must start first takes one of its
        // fan-out's start slots, for the whole search, before a search permit.
        val start = starts?.takeIf { provider is RemoteProvider && it.acquire(provider.handle) }
        try {
            searchPermits.acquire()
            try {
                return executeSearch(provider, query).also { storeSearch(key, it, generation) }
            } finally {
                // Answered: before the slots go on, so that the next start may take this worker's place.
                expected?.close()
                searchPermits.release()
            }
        } finally {
            start?.slots?.release()
        }
    }

    // ------------------------------------------------------------ search memory

    /**
     * Recent searches are remembered: going back to an earlier query, typing
     * it again or searching it from another window shows each extension's
     * results at once instead of asking every site again. Only results that
     * came back are kept, never a failure or an empty answer, and an entry
     * lasts [SEARCH_CACHE_TTL_MS]. Keyed by provider and the query with case
     * and spacing evened out. [AnswerCache] bounds the memory they take.
     */
    const val SEARCH_CACHE_TTL_MS = 10 * 60_000L
    private const val SEARCH_CACHE_MAX_ENTRIES = 400

    private data class CachedSearch(val result: ProviderSearchResult, val storedAt: Long)

    private val searchCache = AnswerCache<CachedSearch>(SEARCH_CACHE_MAX_ENTRIES) { cached ->
        cached.result.results.sumOf { it.textLength() }
    }

    /** Test seam: characters of text the search memory holds. */
    internal val rememberedSearchText: Long get() = synchronized(searchCache) { searchCache.text }

    internal fun normalizedQuery(query: String): String =
        query.trim().split(Regex("\\s+")).filter { it.isNotEmpty() }.joinToString(" ").lowercase(java.util.Locale.ROOT)

    /** False in a worker: the engine keeps the answers, and asks again only when it wants new ones. */
    @Volatile internal var remembersAnswers = true

    private fun searchCacheKey(provider: MainAPI, query: String) = "${PluginBridge.providerId(provider)}\u0000${normalizedQuery(query)}"

    private fun cachedSearch(key: String): ProviderSearchResult? = synchronized(searchCache) {
        val entry = searchCache[key] ?: return null
        if (now() - entry.storedAt > SEARCH_CACHE_TTL_MS) {
            searchCache.remove(key)
            return null
        }
        entry.result
    }

    /** Kept unless an invalidation came after the search began ([generation]): that answer may be the replaced extension's. */
    private fun storeSearch(key: String, result: ProviderSearchResult, generation: Long) {
        if (!remembersAnswers || result.error != null || result.failure != null || result.results.isEmpty()) return
        synchronized(searchCache) { if (cacheGeneration.get() == generation) searchCache[key] = CachedSearch(result, now()) }
    }

    /** One search shared by identical requests in flight (the last caller to leave stops it). */
    private class SearchFlight {
        val result = CompletableDeferred<ProviderSearchResult>()
        var job: Job? = null
        var waiting = 0
    }

    private val searchFlights = HashMap<String, SearchFlight>()

    private suspend fun joinSearchFlight(key: String, search: suspend () -> ProviderSearchResult): ProviderSearchResult {
        val flight = synchronized(searchFlights) {
            val flight = searchFlights[key]?.takeIf { !it.result.isCompleted } ?: SearchFlight().also { flight ->
                searchFlights[key] = flight
                flight.job = flightScope.launch {
                    val outcome = runCatching { search() }
                    synchronized(searchFlights) { if (searchFlights[key] === flight) searchFlights.remove(key) }
                    outcome.fold({ flight.result.complete(it) }, { flight.result.completeExceptionally(it) })
                }
            }
            flight.waiting += 1
            flight
        }
        try {
            return flight.result.await()
        } finally {
            val abandoned = synchronized(searchFlights) {
                flight.waiting -= 1
                if (flight.waiting == 0 && !flight.result.isCompleted) {
                    if (searchFlights[key] === flight) searchFlights.remove(key)
                    flight.job
                } else null
            }
            // The last caller leaves once the search has stopped, as when it ran the search itself.
            abandoned?.let { withContext(kotlinx.coroutines.NonCancellable) { it.cancelAndJoin() } }
        }
    }

    private suspend fun executeSearch(provider: MainAPI, query: String): ProviderSearchResult {
        val start = System.nanoTime()
        val budget = OperationBudget.forSearch(provider.searchTimeoutMs)
        return try {
            val results = safeProvider(provider, "search") {
                if (provider is RemoteProvider) provider.remoteSearch(query, budget + REMOTE_MARGIN_MS)
                else withTimeout(budget) { searchWithApiFallback(provider, query)?.map { toDto(it, provider) } }
            } ?: throw OperationFailures.capture(provider, "search", ProviderNoDataException())
            Metrics.recordProviderSuccess(provider.name, (System.nanoTime() - start) / 1_000_000)
            OperationHealth.success(provider, OperationHealth.Stage.SEARCH)
            ProviderSearchResult(provider.name, results, null, PluginBridge.providerId(provider))
        } catch (failure: OperationException) {
            Metrics.recordProviderFailure(provider.name, failure.failure.code)
            OperationHealth.failure(provider, OperationHealth.Stage.SEARCH, failure.failure)
            ProviderSearchResult(provider.name, emptyList(), failure.failure.publicMessage, PluginBridge.providerId(provider), failure.failure)
        }
    }

    // MainAPI's paginated default already delegates to legacy search. Calling
    // legacy again on null both repeats the request and masks a real failure.
    private suspend fun searchWithApiFallback(provider: MainAPI, query: String): List<SearchResponse>? =
        provider.search(query, 1)?.items

    // ------------------------------------------------------------------ home

    /**
     * Provider homepage shelves via MainAPI.getMainPage(page, request).
     * Providers without a homepage throw NotImplementedError from the base
     * method; that surfaces as an empty home response, not a crash.
     */
    /**
     * @param onShelf called with each homepage request's sections as soon as
     *   they load, so a first Home can show its first shelves without waiting
     *   for the slowest one (`/home/stream`). The returned page is the same
     *   either way.
     */
    suspend fun loadHome(provider: MainAPI, page: Int, onShelf: ((HomeShelfDto) -> Unit)? = null): HomePageDto {
        require(page > 0) { "Homepage page must be positive" }
        if (!provider.hasMainPage && provider.mainPage.isEmpty()) return HomePageDto(provider = provider.name, providerId = PluginBridge.providerId(provider), page = page)
        val start = System.currentTimeMillis()
        val budget = OperationBudget.forHint(provider.getMainPageTimeoutMs)
        if (provider is RemoteProvider) {
            val home = try { safeProvider(provider, "getMainPage") { provider.remoteHome(page, budget + REMOTE_MARGIN_MS, onShelf) } }
                catch (failure: OperationException) { OperationHealth.failure(provider, OperationHealth.Stage.HOME, failure.failure); throw failure }
            if (home.failures.isEmpty()) Metrics.recordProviderSuccess(provider.name, System.currentTimeMillis() - start)
            else Metrics.recordProviderFailure(provider.name, home.failures.first().code)
            recordHealth(provider, OperationHealth.Stage.HOME, home.failures, produced = home.lists.isNotEmpty())
            return home
        }
        val completed = java.util.concurrent.ConcurrentHashMap<Int, com.lagradost.cloudstream3.HomePageResponse>()
        val failures = java.util.concurrent.CopyOnWriteArrayList<OperationFailureDto>()
        val shelves = provider.mainPage
        try {
            safeProvider(provider, "getMainPage") {
                withTimeout(budget) {
                    kotlinx.coroutines.withContext(Dispatchers.IO) {
                        require(shelves.size <= 64) { "Provider declares too many homepage requests" }
                        if (page > 1) {
                            val elapsed = (System.currentTimeMillis() - provider.lastHomepageRequest).coerceAtLeast(0)
                            val wait = provider.sequentialMainPageScrollDelay.coerceAtLeast(0) - elapsed
                            if (wait > 0) kotlinx.coroutines.delay(wait)
                        }
                        provider.lastHomepageRequest = System.currentTimeMillis()
                        suspend fun request(index: Int) {
                            kotlinx.coroutines.currentCoroutineContext().ensureActive()
                            val data = shelves[index]
                            try {
                                safeProvider(provider, "getMainPage[$index]") {
                                    provider.getMainPage(page, MainPageRequest(data.name, data.data, data.horizontalImages))
                                }?.let { response ->
                                    completed[index] = response
                                    onShelf?.let { report -> runCatching { report(HomeShelfDto(index, response.items.map { toListDto(it, provider) })) } }
                                } ?: throw OperationFailures.capture(provider, "getMainPage", ProviderNoDataException())
                            } catch (failure: OperationException) { failures.add(failure.failure) }
                        }
                        if (provider.sequentialMainPage) {
                            shelves.indices.forEach { index ->
                                if (index > 0) kotlinx.coroutines.delay(provider.sequentialMainPageDelay.coerceAtLeast(0))
                                request(index)
                            }
                        } else {
                            val permits = kotlinx.coroutines.sync.Semaphore(4)
                            coroutineScope { shelves.indices.map { index -> async {
                                permits.acquire()
                                try { request(index) } finally { permits.release() }
                            } }.awaitAll() }
                        }
                    }
                }
            }
        } catch (failure: OperationException) { failures.add(failure.failure) }
        val responses = completed.toSortedMap().values
        if (failures.isEmpty()) Metrics.recordProviderSuccess(provider.name, System.currentTimeMillis() - start)
        else Metrics.recordProviderFailure(provider.name, failures.first().code)
        recordHealth(provider, OperationHealth.Stage.HOME, failures, produced = responses.isNotEmpty())
        // A section that returned nothing, failed or was cut off by the budget did not load.
        val failedSections = if (failures.isEmpty()) emptyList()
            else shelves.indices.filter { !completed.containsKey(it) }.map { shelves[it].name }.take(64)
        return HomePageDto(provider = provider.name, providerId = PluginBridge.providerId(provider), page = page,
            hasNext = responses.any { it.hasNext },
            lists = responses.flatMap { response -> response.items.map { toListDto(it, provider) } },
            failures = failures.toList(), outcome = if (failures.isEmpty()) "success" else if (responses.isEmpty()) "failure" else "partial",
            failedSections = failedSections)
    }

    private fun toListDto(list: HomePageList, provider: MainAPI): HomePageListDto = HomePageListDto(
        name = list.name,
        isHorizontal = list.isHorizontalImages,
        items = list.list.map { toDto(it, provider) },
    )

    // ------------------------------------------------------------------ details

    /**
     * Details cache (Android `APIRepository.load` parity): re-opening a title,
     * resuming from Continue Watching and background episode checks within
     * [DETAILS_CACHE_TTL_MS] reuse the last load instead of re-scraping.
     * Keyed by provider + URL; failures are never cached, nor pages too long
     * for [AnswerCache].
     */
    private const val DETAILS_CACHE_TTL_MS = 10 * 60_000L
    private const val DETAILS_CACHE_MAX_ENTRIES = 50

    private data class CachedDetails(val details: DetailsDto, val storedAt: Long)

    private val detailsCache = AnswerCache<CachedDetails>(DETAILS_CACHE_MAX_ENTRIES) { it.details.textLength() }

    /** Test/diagnostic clock seam. */
    internal var now: () -> Long = System::currentTimeMillis

    /** Keys start with the provider ID (installation-scoped), so one extension's
     * update invalidates only its own entries. */
    private fun detailsCacheKey(provider: MainAPI, url: String) = "${PluginBridge.providerId(provider)}\u0000$url"

    internal fun cachedDetails(provider: MainAPI, url: String): DetailsDto? = synchronized(detailsCache) {
        val key = detailsCacheKey(provider, url)
        val entry = detailsCache[key] ?: return null
        if (now() - entry.storedAt > DETAILS_CACHE_TTL_MS) {
            detailsCache.remove(key)
            return null
        }
        entry.details
    }

    /** @param generation [cacheGeneration] when the load began; nil stores unconditionally. */
    internal fun storeDetails(provider: MainAPI, url: String, details: DetailsDto, generation: Long? = null) = synchronized(detailsCache) {
        if (remembersAnswers && (generation == null || cacheGeneration.get() == generation)) detailsCache[detailsCacheKey(provider, url)] = CachedDetails(details, now())
    }

    /**
     * Bumped by every invalidation. A search or details load stores its
     * answer only when no invalidation came while it ran: an extension
     * updated, disabled or removed meanwhile must not have its old version's
     * answer remembered for the new one.
     */
    private val cacheGeneration = java.util.concurrent.atomic.AtomicLong()

    /**
     * Takes running searches, details loads and link resolutions whose key
     * [matches] out of the join tables: callers already waiting keep their answer, but a new request
     * starts its own load on the extension as it is now.
     */
    private fun forgetFlights(matches: (String) -> Boolean) {
        synchronized(searchFlights) { searchFlights.keys.removeAll(matches) }
        synchronized(detailsFlights) { detailsFlights.keys.removeAll(matches) }
        synchronized(linksFlights) { linksFlights.keys.removeAll(matches) }
    }

    /**
     * Drops every cached provider response. Called whenever the provider set
     * changes (install, uninstall, enable, disable, repository sync) so a
     * replaced plugin never serves its predecessor's results.
     */
    fun invalidateCaches() {
        cacheGeneration.incrementAndGet()
        forgetFlights { true }
        synchronized(detailsCache) { detailsCache.clear() }
        synchronized(searchCache) { searchCache.clear() }
        synchronized(linksCache) { linksCache.clear(); linksRevisions.clear() }
        DaemonLog.info("provider.caches_invalidated")
    }

    /** Drops cached responses produced by one provider (extension or built-in). */
    fun invalidateProvider(providerId: String) {
        val prefix = "$providerId\u0000"
        cacheGeneration.incrementAndGet()
        forgetFlights { it.startsWith(prefix) }
        synchronized(detailsCache) { detailsCache.removeAll { it.startsWith(prefix) } }
        synchronized(searchCache) { searchCache.removeAll { it.startsWith(prefix) } }
        synchronized(linksCache) {
            linksCache.removeAll { it.startsWith(prefix) }
            linksRevisions.keys.removeAll { it.startsWith(prefix) }
        }
    }

    /** Drops cached responses produced by one installation's providers. */
    fun invalidateCaches(installationId: String) {
        val prefix = "$installationId:"
        cacheGeneration.incrementAndGet()
        forgetFlights { it.startsWith(prefix) }
        synchronized(detailsCache) { detailsCache.removeAll { it.startsWith(prefix) } }
        synchronized(searchCache) { searchCache.removeAll { it.startsWith(prefix) } }
        synchronized(linksCache) {
            linksCache.removeAll { it.startsWith(prefix) }
            linksRevisions.keys.removeAll { it.startsWith(prefix) }
        }
    }

    /**
     * Loads full media details for one provider result URL.
     * @param refresh bypasses (and replaces) the cached entry — the client's ⌘R.
     */
    suspend fun loadDetails(provider: MainAPI, url: String, refresh: Boolean = false): DetailsDto {
        if (refresh) return fetchDetails(provider, url)
        cachedDetails(provider, url)?.let { return it }
        return joinDetailsFlight(provider, url)
    }

    /**
     * One load shared by identical requests in flight: opening a title while
     * the episode check or the background metadata fill is loading it waits
     * for that load instead of running the extension a second time. As with
     * links, the load runs outside any one caller and the last
     * caller to leave stops it. A refresh never joins: it must be a new load.
     */
    private class DetailsFlight {
        val result = CompletableDeferred<DetailsDto>()
        var job: Job? = null
        var waiting = 0
    }

    private val detailsFlights = HashMap<String, DetailsFlight>()

    private suspend fun joinDetailsFlight(provider: MainAPI, url: String): DetailsDto {
        val key = detailsCacheKey(provider, url)
        val flight = synchronized(detailsFlights) {
            val flight = detailsFlights[key]?.takeIf { !it.result.isCompleted } ?: DetailsFlight().also { flight ->
                detailsFlights[key] = flight
                flight.job = flightScope.launch {
                    val outcome = runCatching { fetchDetails(provider, url) }
                    // Leave the table before answering: a caller that has its
                    // answer and asks again must start a new load, never join
                    // this finished one (a failure would be served again).
                    synchronized(detailsFlights) { if (detailsFlights[key] === flight) detailsFlights.remove(key) }
                    outcome.fold({ flight.result.complete(it) }, { flight.result.completeExceptionally(it) })
                }
            }
            flight.waiting += 1
            flight
        }
        try {
            return flight.result.await()
        } finally {
            val abandoned = synchronized(detailsFlights) {
                flight.waiting -= 1
                if (flight.waiting == 0 && !flight.result.isCompleted) {
                    if (detailsFlights[key] === flight) detailsFlights.remove(key)
                    flight.job
                } else null
            }
            // The last caller leaves once the load has stopped, as when it ran the load itself.
            abandoned?.let { withContext(kotlinx.coroutines.NonCancellable) { it.cancelAndJoin() } }
        }
    }

    private suspend fun fetchDetails(provider: MainAPI, url: String): DetailsDto {
        val generation = cacheGeneration.get()
        val start = System.currentTimeMillis()
        val budget = OperationBudget.forHint(provider.loadTimeoutMs)
        val details = try {
            safeProvider(provider, "load") {
                if (provider is RemoteProvider) provider.remoteDetails(url, budget + REMOTE_MARGIN_MS)
                else withTimeout(budget) { provider.load(provider.fixUrl(url))?.let { toDetailsDto(provider, it) } }
            } ?: throw OperationFailures.capture(provider, "load", ProviderNoDataException(), System.currentTimeMillis() - start)
        } catch (failure: OperationException) {
            OperationHealth.failure(provider, OperationHealth.Stage.DETAILS, failure.failure)
            throw failure
        }
        Metrics.recordProviderSuccess(provider.name, System.currentTimeMillis() - start)
        OperationHealth.success(provider, OperationHealth.Stage.DETAILS)
        storeDetails(provider, url, details, generation)
        return details
    }

    // ------------------------------------------------------------------ links

    /**
     * Resolves stream links and subtitles for an episode/movie data string.
     * Links are sorted by quality (failover order) and sanitized (SEC-04).
     */
    /**
     * Resolved-link cache. Re-opening an episode,
     * mirror retries, and the client's next-episode prefetch hit this instead
     * of re-running every extractor. The TTL stays short because CDN URLs are
     * frequently signed with a near expiry.
     */
    private const val LINKS_CACHE_TTL_MS = 3 * 60_000L
    /**
     * A partial result (links found while a mirror failed) is kept this long:
     * reopening the title, a retry or the next episode within a minute or so
     * starts from those links instead of scraping again. One cut short by its
     * time limit counts only for a request that allows no more time than that.
     */
    internal const val PARTIAL_LINKS_CACHE_TTL_MS = 90_000L
    private const val LINKS_CACHE_MAX_ENTRIES = 64

    /** [budgetMs] is the time the request allowed; see [linksBudget]. */
    private data class CachedLinks(val response: LinksResponseDto, val storedAt: Long, val budgetMs: Long) {
        val ttlMs = if (response.failures.isEmpty()) LINKS_CACHE_TTL_MS else PARTIAL_LINKS_CACHE_TTL_MS
        val cutShort = response.failures.any { it.code == "timeout" || it.code == "network_timeout" }
    }

    /** The time a request allows; without a limit of its own, all that the extension wants. */
    private fun linksBudget(budgetMs: Long?): Long = budgetMs?.coerceIn(1_000L, 45_000L) ?: Long.MAX_VALUE

    private val linksCache = AnswerCache<CachedLinks>(LINKS_CACHE_MAX_ENTRIES) { it.response.textLength() }

    private fun linksCacheKey(provider: MainAPI, data: String) = "${PluginBridge.providerId(provider)}\u0000$data"

    private fun cachedLinks(provider: MainAPI, data: String, budgetMs: Long?): LinksResponseDto? = synchronized(linksCache) {
        val key = linksCacheKey(provider, data)
        val entry = linksCache[key] ?: return null
        if (now() - entry.storedAt > entry.ttlMs) {
            linksCache.remove(key)
            return null
        }
        entry.response.takeUnless { entry.cutShort && linksBudget(budgetMs) > entry.budgetMs }
    }

    private var linksRevision = 0L
    private val linksRevisions = object : LinkedHashMap<String, Long>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Long>?): Boolean = size > 256
    }

    private fun storeLinks(provider: MainAPI, data: String, response: LinksResponseDto, revision: Long, budgetMs: Long?) {
        // Never cache an empty resolution: a transient scrape failure would
        // otherwise pin "no streams" for the whole TTL.
        if (response.links.isEmpty()) return
        synchronized(linksCache) {
            val key = linksCacheKey(provider, data)
            if (linksRevisions[key] == revision) linksCache[key] = CachedLinks(response, now(), linksBudget(budgetMs))
        }
    }

    /**
     * Runs the extractors registered in this process (built-in and the
     * extension's) on a single URL. The engine itself asks a worker instead
     * ([ExtractorRouter.extractFor]). Empty when no extractor claims the URL.
     */
    suspend fun extract(url: String, referer: String?, budgetMs: Long = EXTRACT_TIMEOUT_MS): LinksResponseDto {
        val links = mutableListOf<StreamLinkDto>()
        val subtitles = LinkedHashMap<String, SubtitleDto>()
        val intake = LinkIntake()
        val failures = mutableListOf<OperationFailureDto>()
        // Extractors of other extensions run in their workers: loadExtractor's
        // hooks ask the engine for them and report their failures here.
        val outer = currentCoroutineContext()[ExtractorRoute]
        val route = outer?.reportingTo(failures) ?: ExtractorRoute.within(budgetMs, failures = failures)
        try { safeProvider(null, "extract") {
            withTimeout(budgetMs) {
                withContext(route) {
                    com.lagradost.cloudstream3.utils.loadExtractor(
                        url = url,
                        referer = referer,
                        subtitleCallback = { sub -> synchronized(intake) { intake.subtitle(sub) }?.let { synchronized(subtitles) { subtitles.putIfAbsent(it.url, it) } } },
                        callback = { link -> synchronized(intake) { intake.link(link) }?.let { synchronized(links) { links.add(it) } } },
                    )
                }
            }
        }
        } catch (failure: OperationException) { synchronized(failures) { failures.add(failure.failure) } }
        val reported = synchronized(failures) { failures.toList() }
        val found = synchronized(links) { links.sortedByDescending { it.quality } }
        return LinksResponseDto(
            provider = "extractor",
            failures = reported, outcome = if (reported.isEmpty()) "success" else if (found.isEmpty()) "failure" else "partial",
            links = found,
            subtitles = synchronized(subtitles) { subtitles.values.toList() },
            skipped = synchronized(intake) { intake.skipped.toList() },
        )
    }

    /** A stage that produced results counts as working even when some of its parts failed. */
    private fun recordHealth(provider: MainAPI, stage: String, failures: List<OperationFailureDto>, produced: Boolean) {
        if (produced || failures.isEmpty()) OperationHealth.success(provider, stage)
        else OperationHealth.failure(provider, stage, failures.first())
    }

    /** Complete (batch) resolution — POST /links and download JIT resolution. */
    suspend fun loadLinks(provider: MainAPI, data: String, refresh: Boolean = false, budgetMs: Long? = null): LinksResponseDto =
        loadLinksStreaming(provider, data, refresh = refresh, budgetMs = budgetMs, onLink = {}, onSubtitle = {})

    /**
     * Progressive resolution: every link and
     * subtitle is reported the moment its extractor produces it, so the
     * client can start playback long before the slowest extractor finishes.
     * The complete, quality-sorted response is still returned (and cached).
     */
    suspend fun loadLinksStreaming(
        provider: MainAPI,
        data: String,
        onLink: (StreamLinkDto) -> Unit,
        onSubtitle: (SubtitleDto) -> Unit,
        refresh: Boolean = false,
        budgetMs: Long? = null,
    ): LinksResponseDto {
        val revision = synchronized(linksCache) {
            val key = linksCacheKey(provider, data)
            if (refresh) { linksCache.remove(key); linksRevisions[key] = ++linksRevision }
            linksRevisions.getOrPut(key) { ++linksRevision }
        }
        (if (refresh) null else cachedLinks(provider, data, budgetMs))?.let { cached ->
            cached.links.forEach(onLink)
            cached.subtitles.forEach(onSubtitle)
            return cached
        }
        if (refresh) return resolveLinks(provider, data, onLink, onSubtitle, refresh = true, budgetMs = budgetMs, revision = revision)
        return joinLinksFlight(provider, data, onLink, onSubtitle, budgetMs, revision)
    }

    /**
     * One resolution shared by identical requests in flight: the
     * same provider, data and budget, without `refresh`. A request that
     * arrives while one runs joins it: it receives every link and subtitle
     * found so far, in order, then follows live, and gets the same complete
     * response. The resolution runs outside any one caller, so a caller that
     * leaves (cancelled, disconnected) doesn't stop it while another still
     * waits; the last one to leave stops it, as a lone caller always did.
     */
    private class LinksFlight {
        /** Links and subtitles reported so far, in order. Guarded by [linksFlights]. */
        val reported = mutableListOf<Any>()
        val subscribers = mutableListOf<Channel<Any>>()
        val result = CompletableDeferred<LinksResponseDto>()
        var job: Job? = null
        var done = false
    }

    private val linksFlights = HashMap<String, LinksFlight>()
    private val flightScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private fun report(flight: LinksFlight, item: Any) = synchronized(linksFlights) {
        if (flight.done) return@synchronized
        flight.reported += item
        flight.subscribers.forEach { it.trySend(item) }
    }

    private suspend fun joinLinksFlight(
        provider: MainAPI,
        data: String,
        onLink: (StreamLinkDto) -> Unit,
        onSubtitle: (SubtitleDto) -> Unit,
        budgetMs: Long?,
        revision: Long,
    ): LinksResponseDto {
        val key = "${linksCacheKey(provider, data)}\u0000${budgetMs ?: ""}"
        // Unlimited, so reporting never waits on a slow caller.
        val channel = Channel<Any>(Channel.UNLIMITED)
        val flight = synchronized(linksFlights) {
            val running = linksFlights[key]?.takeIf { !it.done }
            val flight = running ?: LinksFlight().also { linksFlights[key] = it }
            flight.reported.forEach { channel.trySend(it) }
            flight.subscribers += channel
            if (running == null) {
                flight.job = flightScope.launch {
                    try {
                        flight.result.complete(resolveLinks(provider, data, refresh = false, budgetMs = budgetMs, revision = revision,
                            onLink = { report(flight, it) }, onSubtitle = { report(flight, it) }))
                    } catch (failure: Throwable) {
                        flight.result.completeExceptionally(failure)
                    } finally {
                        synchronized(linksFlights) {
                            flight.done = true
                            flight.subscribers.forEach { it.close() }
                            flight.subscribers.clear()
                            if (linksFlights[key] === flight) linksFlights.remove(key)
                        }
                    }
                }
            }
            flight
        }
        try {
            for (item in channel) {
                when (item) {
                    is StreamLinkDto -> onLink(item)
                    is SubtitleDto -> onSubtitle(item)
                }
            }
            return flight.result.await()
        } finally {
            val abandoned = synchronized(linksFlights) {
                flight.subscribers.remove(channel)
                if (flight.subscribers.isEmpty() && !flight.done) {
                    if (linksFlights[key] === flight) linksFlights.remove(key)
                    flight.job
                } else null
            }
            abandoned?.cancel()
        }
    }

    private suspend fun resolveLinks(
        provider: MainAPI,
        data: String,
        onLink: (StreamLinkDto) -> Unit,
        onSubtitle: (SubtitleDto) -> Unit,
        refresh: Boolean,
        budgetMs: Long?,
        revision: Long,
    ): LinksResponseDto {
        val links = mutableListOf<StreamLinkDto>()
        val subtitles = LinkedHashMap<String, SubtitleDto>()
        val intake = LinkIntake()
        val start = System.currentTimeMillis()

        val failures = mutableListOf<OperationFailureDto>()
        var remote: LinksResponseDto? = null
        var thrown = false
        try {
            safeProvider(provider, "loadLinks") {
                val budget = minOf(OperationBudget.forHint(provider.loadLinksTimeoutMs), linksBudget(budgetMs))
                if (provider is RemoteProvider) {
                    // The worker enforces [budget] itself and reports what it
                    // found; the host deadline adds the transport margin, as for
                    // search/home/details, so the two deadlines never race and
                    // the worker's partial result or typed timeout arrives.
                    val response = provider.remoteLinks(data, budget + REMOTE_MARGIN_MS, refresh = refresh, budgetMs = budget,
                        onLink = { dto -> synchronized(links) { links.add(dto) }; onLink(dto) },
                        onSubtitle = { dto -> if (synchronized(subtitles) { subtitles.putIfAbsent(dto.url, dto) == null }) onSubtitle(dto) })
                    remote = response
                    failures.addAll(response.failures)
                } else {
                    val success = withTimeout(budget) { provider.loadLinks(data, false,
                        subtitleCallback = { sub ->
                            val dto = synchronized(intake) { intake.subtitle(sub) }
                            if (dto != null && synchronized(subtitles) { subtitles.putIfAbsent(dto.url, dto) == null }) onSubtitle(dto)
                        }, callback = { link ->
                            // Never throws: a link the Mac app cannot use is skipped, not raised into the extension.
                            synchronized(intake) { intake.link(link) }?.let { dto ->
                                synchronized(links) { links.add(dto) }
                                onLink(dto)
                            }
                        }) }
                    if (!success) throw ProviderNoDataException()
                }
            }
        } catch (failure: OperationException) {
            failures.add(failure.failure)
            thrown = true
        }
        val finalLinks = remote?.links ?: synchronized(links) { links.sortedByDescending { it.quality } }
        val skipped = remote?.skipped ?: synchronized(intake) { intake.skipped.toList() }
        if (finalLinks.isEmpty() && failures.isEmpty()) {
            failures.add(if (skipped.isNotEmpty()) OperationFailures.unsupportedSources(provider, skipped)
                else OperationFailures.capture(provider, "loadLinks", ProviderNoDataException()).failure)
        }
        if (failures.isEmpty()) Metrics.recordProviderSuccess(provider.name, System.currentTimeMillis() - start)
        else Metrics.recordProviderFailure(provider.name, failures.first().code)
        recordHealth(provider, OperationHealth.Stage.LINKS, failures, produced = finalLinks.isNotEmpty())
        // A failure of the whole call has its own line already ([safeProvider]).
        if (!thrown) logLinks(provider, finalLinks.size, failures, skipped, System.currentTimeMillis() - start)
        val response = LinksResponseDto(provider = provider.name, providerId = PluginBridge.providerId(provider),
            links = finalLinks, subtitles = remote?.subtitles ?: synchronized(subtitles) { subtitles.values.toList() },
            failures = failures, outcome = if (failures.isEmpty()) "success" else if (finalLinks.isEmpty()) "failure" else "partial",
            skipped = skipped)
        storeLinks(provider, data, response, revision, budgetMs)
        return response
    }

    /**
     * A lookup that found no source, or lost some on the way, says so and why:
     * the extension usually swallows the reason, so without this line such a
     * failure left no trace. Names the provider, codes and counts, never the
     * title, its data or a site.
     */
    private fun logLinks(provider: MainAPI, found: Int, failures: List<OperationFailureDto>,
        skipped: List<com.lagradost.macos.models.SkippedLinkDto>, ms: Long) {
        if (failures.isEmpty()) return
        val fields = mapOf("provider" to PluginBridge.providerId(provider), "links" to found, "failures" to failures.size,
            "codes" to failures.map { it.code }.distinct().take(MAX_LOGGED_REASONS).joinToString(","),
            "causes" to failures.mapNotNull { it.redactedCause }.distinct().take(MAX_LOGGED_REASONS).joinToString(",").ifEmpty { null },
            "skipped" to skipped.map { it.reason }.distinct().take(MAX_LOGGED_REASONS).joinToString(",").ifEmpty { null },
            "ms" to ms).filterValues { it != null }
        if (found == 0) DaemonLog.warn("provider.links_empty", fields) else DaemonLog.info("provider.links_partial", fields)
    }

    private const val MAX_LOGGED_REASONS = 6

    // -------------------------------------------------------------------------
    // Mapping: CloudStream object graph -> stable IPC DTOs
    // -------------------------------------------------------------------------

    private fun toDto(response: SearchResponse, provider: MainAPI): SearchResultDto = SearchResultDto(
        name = response.name,
        url = response.url,
        provider = response.apiName,
        providerId = if (response.apiName == provider.name) PluginBridge.providerId(provider) else response.apiName,
        type = response.type?.name ?: "Others",
        posterUrl = response.posterUrl,
        quality = response.quality?.name,
        score = response.score.toScore100(),
        language = (response as? AnimeSearchResponse)?.let { anime ->
            anime.dubStatus?.joinToString(", ") { it.name.lowercase() }?.ifBlank { null }
        },
        episodes = (response as? TvSeriesSearchResponse)?.episodes
            ?: (response as? AnimeSearchResponse)?.episodes?.values?.maxOrNull(),
        year = (response as? MovieSearchResponse)?.year
            ?: (response as? TvSeriesSearchResponse)?.year
            ?: (response as? AnimeSearchResponse)?.year,
        isMovie = response.type?.isMovieType() == true,
        posterHeaders = response.posterHeaders?.takeIf { it.isNotEmpty() },
    )

    private fun toDetailsDto(provider: MainAPI, response: com.lagradost.cloudstream3.LoadResponse): DetailsDto {
        val episodes: List<EpisodeDto> = when (response) {
            is TvSeriesLoadResponse -> response.episodes.map { it.toDto() }
            // Sub/dub travel as the structured `audio` field; the client
            // renders its own DUB badge (no name-suffix hack).
            is AnimeLoadResponse -> response.episodes.flatMap { (status, list) ->
                val audio = if (status.name.equals("Dubbed", true)) "dub" else "sub"
                list.map { it.toDto(audio) }
            }
            else -> emptyList()
        }

        return DetailsDto(
            provider = provider.name,
            providerId = PluginBridge.providerId(provider),
            url = response.url,
            name = response.name,
            type = response.type.name,
            posterUrl = response.posterUrl,
            backgroundPosterUrl = response.backgroundPosterUrl,
            logoUrl = response.logoUrl,
            plot = response.plot,
            year = response.year,
            durationMinutes = RuntimeNormalizer.minutes(response.duration),
            score = response.score.toScore100(),
            tags = response.tags.orEmpty().map { it.trim() }.filter { it.isNotEmpty() }.distinct(),
            actors = response.actors.orEmpty().take(MAX_ACTORS).map { data ->
                ActorDto(
                    name = data.actor.name,
                    role = data.roleString ?: data.role?.name?.lowercase()?.replaceFirstChar { it.uppercase() },
                    image = data.actor.image,
                    voiceActor = data.voiceActor?.name,
                    voiceActorImage = data.voiceActor?.image,
                )
            },
            contentRating = response.contentRating,
            comingSoon = response.comingSoon,
            episodes = episodes,
            movieData = when (response) {
                is MovieLoadResponse -> response.dataUrl
                is LiveStreamLoadResponse -> response.dataUrl
                else -> null
            },
            recommendations = response.recommendations.orEmpty()
                .take(MAX_RECOMMENDATIONS)
                .mapNotNull { runCatching { toDto(it, provider) }.getOrNull() }
                .ifEmpty { null },
            trailers = response.trailers
                .filter { it.extractorUrl.startsWith("http", ignoreCase = true) }
                .take(MAX_TRAILERS)
                .map {
                    TrailerDto(url = URLSanitizer.sanitizeStream(MediaResourcePolicy.normalizedURL(it.extractorUrl)),
                        referer = it.referer, raw = it.raw, headers = it.headers)
                }
                .ifEmpty { null },
            showStatus = (response as? EpisodeResponse)?.showStatus?.name,
            nextAiring = (response as? EpisodeResponse)?.nextAiring?.let {
                NextAiringDto(episode = it.episode, unixTime = it.unixTime, season = it.season)
            },
            seasonNames = (response as? EpisodeResponse)?.seasonNames
                ?.map { SeasonNameDto(season = it.season, name = it.name, displaySeason = it.displaySeason) }
                ?.ifEmpty { null },
            syncIds = response.syncData.filterValues { it.isNotBlank() }.ifEmpty { null },
            posterHeaders = response.posterHeaders?.takeIf { it.isNotEmpty() },
            uniqueUrl = response.uniqueUrl.takeIf { it.isNotBlank() && it != response.url },
        )
    }

    private const val MAX_ACTORS = 60
    private const val MAX_RECOMMENDATIONS = 30
    private const val MAX_TRAILERS = 5

    private fun com.lagradost.cloudstream3.Episode.toDto(audio: String? = null): EpisodeDto = EpisodeDto(
        data = data,
        name = name,
        season = season,
        episode = episode,
        posterUrl = posterUrl,
        description = description,
        score = score.toScore100(),
        date = date,
        runTimeMinutes = RuntimeNormalizer.minutes(runTime),
        audio = audio,
    )

    private fun Score?.toScore100(): Int? = try {
        this?.toInt(100)
    } catch (_: Throwable) {
        null
    }

    /**
     * Exception barrier (Rules.md §4.2): a malformed or crashing provider must
     * never take down the daemon or sibling providers.
     */
    private inline fun <T> safeProvider(provider: MainAPI?, operation: String, block: () -> T): T {
        val start = System.nanoTime()
        return try {
            PluginBridge.withLease(provider) { block() }
        } catch (thrown: Throwable) {
            val failure = OperationFailures.capture(provider, operation, thrown, (System.nanoTime() - start) / 1_000_000)
            if (OperationFailures.stoppedByQuitting(failure.failure)) DaemonLog.info("provider.stopped_at_shutdown", mapOf("provider" to failure.failure.providerId,
                "stage" to failure.failure.stage))
            else DaemonLog.warn("provider.operation_failed", mapOf("provider" to failure.failure.providerId,
                "request" to failure.failure.requestId, "stage" to failure.failure.stage,
                "code" to failure.failure.code, "cause" to failure.failure.redactedCause))
            throw failure
        }
    }
}
