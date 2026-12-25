import Foundation
import Synchronization

struct MCPToolExecutionContext: Sendable {
    let autoApproveTier2: Bool
    let confirm: @MainActor @Sendable (MCPConfirmationRequest) async -> Bool
    /// Checked after a wait: false when the app locked, the token changed, MCP was turned off or the caller left meanwhile.
    let stillAuthorized: @MainActor @Sendable () -> Bool

    init(
        autoApproveTier2: Bool,
        confirm: @escaping @MainActor @Sendable (MCPConfirmationRequest) async -> Bool,
        stillAuthorized: @escaping @MainActor @Sendable () -> Bool = { true }
    ) {
        self.autoApproveTier2 = autoApproveTier2
        self.confirm = confirm
        self.stillAuthorized = stillAuthorized
    }
}

/// Dependency container allowing `MCPServerTests` to run real `LibraryStore`
/// transactions with injected daemon, player, and confirmation hooks.
struct MCPDependencies: Sendable {
    let libraryStore: @MainActor @Sendable () -> LibraryStore
    var allProviders: @Sendable () async throws -> [ProviderInfoDto]
    let repos: @Sendable () async throws -> [RepositoryDto]
    var repoPlugins: @Sendable (_ repoUrl: String) async throws -> [RepoPluginDto]
    var plugins: @Sendable () async throws -> [PluginDto]
    let health: @Sendable () async throws -> HealthDto
    let workerLimits: @Sendable () async throws -> WorkerLimitsDto
    let preflightExtension: @Sendable (_ path: String) async throws -> ExtensionPreflightDto
    var search: @Sendable (_ query: String, _ providers: [String]?, _ limit: Int) async throws -> MCPSearchOutcome
    var details: @Sendable (_ provider: String, _ url: String, _ refresh: Bool) async throws -> DetailsDto
    let setPluginEnabled: @Sendable (_ installationId: String, _ enabled: Bool) async throws -> PluginDto
    let syncRepo: @Sendable (_ repoUrl: String, _ installAll: Bool) async throws -> RepositoryDto
    let setRepoConsent: @Sendable (_ repoUrl: String, _ allow: Bool) async throws -> RepositoryDto
    let removeRepo: @Sendable (_ repoUrl: String, _ deleteDownloadedPlugins: Bool) async throws -> Void
    let installPlugin: @Sendable (_ repoUrl: String, _ internalName: String, _ pluginUrl: String, _ fileHash: String?) async throws -> PluginDto
    let uninstallPlugin: @Sendable (_ installationId: String) async throws -> Void
    let updatePlugin: @Sendable (_ installationId: String) async throws -> PluginDto
    let refreshExtensions: @MainActor @Sendable () async -> Void
    var playerStatus: @MainActor @Sendable () -> MCPJSONValue
    let playerControl: @MainActor @Sendable (_ action: String, _ seconds: Double?) throws -> String
    /// A verified copy of the library before an MCP change; nil uses the
    /// store's own (`LibraryStore.createMCPRecoverySnapshot`). True when a copy was written.
    var recoverySnapshot: (@MainActor @Sendable (_ reason: String) throws -> Bool)? = nil
    /// Opens the player and starts playback; returns once it began opening.
    var openPlayer: @MainActor @Sendable (_ details: DetailsDto, _ episode: EpisodeDto?, _ positionSeconds: Double?) throws -> Void = { _, _, _ in
        throw MCPToolError.unavailable("The player can't be opened here.")
    }
    /// Saves the frame the open player shows to the gallery.
    var captureFrame: @MainActor @Sendable () async throws -> GalleryStillSummary = {
        throw MCPToolError.unavailable("No player is open.")
    }

    static func live() -> MCPDependencies {
        MCPDependencies(
            libraryStore: { LibraryStore.shared },
            allProviders: {
                // Until every extension is back the list is short, and titles would look as if their provider was gone.
                guard await MainActor.run(body: { AppState.shared.isEngineBootstrapped }) else { throw DaemonClient.DaemonError.notReady }
                return try await DaemonClient.shared.allProviders()
            },
            repos: { try await DaemonClient.shared.repos() },
            repoPlugins: { try await DaemonClient.shared.repoPlugins($0) },
            plugins: { try await DaemonClient.shared.plugins() },
            health: { try await DaemonClient.shared.connectAndVerify() },
            workerLimits: { try await DaemonClient.shared.workerLimits() },
            preflightExtension: { try await DaemonClient.shared.preflightExtension(path: $0) },
            search: { query, providers, limit in
                try await MCPDependencies.collectSearch(DaemonClient.shared.searchStream(query, plugins: providers), limit: limit)
            },
            details: { provider, url, refresh in
                try await DaemonClient.shared.details(provider: provider, url: url, refresh: refresh)
            },
            setPluginEnabled: { id, enabled in
                try await DaemonClient.shared.setPluginEnabled(id, enabled: enabled)
            },
            syncRepo: { url, installAll in
                try await DaemonClient.shared.syncRepo(url, installAll: installAll)
            },
            setRepoConsent: { url, allow in
                try await DaemonClient.shared.setRepositoryConsent(url, allow: allow)
            },
            removeRepo: { url, deletePlugins in
                try await DaemonClient.shared.removeRepo(url, deleteDownloadedPlugins: deletePlugins)
            },
            installPlugin: { repoUrl, internalName, pluginUrl, fileHash in
                try await DaemonClient.shared.installPlugin(
                    repoUrl: repoUrl,
                    internalName: internalName,
                    pluginUrl: pluginUrl,
                    fileHash: fileHash
                )
            },
            uninstallPlugin: { id in
                try await DaemonClient.shared.uninstallPlugin(id)
            },
            updatePlugin: { id in
                try await DaemonClient.shared.updatePlugin(id)
            },
            refreshExtensions: {
                await AppState.shared.extensions.refresh()
            },
            playerStatus: {
                let player = AppState.shared.player
                let phaseLabel: String
                switch player.phase {
                case .idle: phaseLabel = "idle"
                case .resolving: phaseLabel = "resolving"
                case .loading: phaseLabel = "loading"
                case .ready: phaseLabel = "ready"
                case .recovering: phaseLabel = "recovering"
                case .failed: phaseLabel = "failed"
                }
                return .object([
                    "phase": .string(phaseLabel),
                    "isPlaying": .bool(player.isPlaying),
                    "isBuffering": .bool(player.isBuffering),
                    "isLive": .bool(player.isLive),
                    "elapsedSeconds": .double(player.elapsed),
                    "durationSeconds": .double(player.duration),
                    "title": .optionalString(player.session?.details.name),
                    "episode": .optionalString(player.session?.episodeLabel),
                    "provider": .optionalString(player.session?.details.provider),
                    "hasNextEpisode": .bool(player.hasNextEpisode),
                    "hasPreviousEpisode": .bool(player.hasPreviousEpisode),
                ])
            },
            playerControl: { action, seconds in
                let player = AppState.shared.player
                // A player that is still opening has no session yet, but it can be closed.
                guard player.session != nil || (action == "close" && player.phase != .idle) else {
                    throw MCPToolError.unavailable("No player is open.")
                }
                switch action {
                case "toggle_play_pause":
                    player.togglePlayPause()
                    return "Toggled play/pause."
                case "seek_by":
                    guard let seconds else { throw MCPToolError.invalidArguments("seconds is required for seek_by.") }
                    player.seek(by: seconds)
                    return "Seeked by \(seconds) seconds."
                case "seek_to":
                    guard let seconds, seconds >= 0 else {
                        throw MCPToolError.invalidArguments("non-negative seconds is required for seek_to.")
                    }
                    player.seek(to: seconds)
                    return "Seeked to \(seconds) seconds."
                case "next_episode":
                    guard player.hasNextEpisode else { throw MCPToolError.unavailable("There is no next episode.") }
                    player.playNextEpisode()
                    return "Switched to next episode."
                case "previous_episode":
                    guard player.hasPreviousEpisode else { throw MCPToolError.unavailable("There is no previous episode.") }
                    player.playPreviousEpisode()
                    return "Switched to previous episode."
                case "close":
                    player.close()
                    return "Closed player."
                default:
                    throw MCPToolError.invalidArguments("Unsupported player action: \(action)")
                }
            },
            openPlayer: { details, episode, position in
                let appState = AppState.shared
                guard !AppLock.shared.isLocked else { throw MCPToolError.unavailable("CloudStream is locked.") }
                guard appState.isEngineBootstrapped else {
                    throw MCPToolError.unavailable("The engine is still preparing providers. Try again when it is ready.")
                }
                // The player window opens now; links load behind its spinner.
                let pending = appState.player.beginPending(title: details.name)
                Task { @MainActor in
                    defer { if let pending { appState.player.endPending(pending) } }
                    if let pending, !appState.player.isPending(pending) { return }
                    await appState.player.play(details: details, episode: episode, resumeAt: position,
                                               preferences: UserPreferences.shared)
                }
            },
            captureFrame: {
                let box = MCPStillBox()
                guard AppState.shared.player.saveStill(completion: { box.result = $0 }) else {
                    throw MCPToolError.unavailable("No frame to save: the player isn't showing a video.")
                }
                let deadline = ContinuousClock.now + .seconds(20)
                while box.result == nil {
                    guard ContinuousClock.now < deadline else {
                        throw MCPToolError.unavailable("The frame wasn't written in time; it may still appear in the Gallery.")
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                return try box.result!.get()
            }
        )
    }

    /// Reads a search until it is done, has `limit` results or `timeout` has
    /// passed, and returns what arrived. Slow providers cost their own
    /// results, not everyone else's: the client gives up soon after `timeout`.
    static func collectSearch(
        _ stream: AsyncThrowingStream<SearchStreamEventDto, Error>,
        limit: Int,
        timeout: Duration = .seconds(40)
    ) async throws -> MCPSearchOutcome {
        let collected = Collected()
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    for try await event in stream {
                        let isComplete = collected.outcome.withLock { outcome -> Bool in
                            switch event.type {
                            case "provider_result":
                                outcome.results.append(contentsOf: event.results)
                            case "provider_error":
                                outcome.failedProviders.append((provider: event.provider ?? event.providerId ?? "unknown",
                                                                error: event.error ?? "The search failed."))
                            case "done":
                                outcome.complete = true
                            default:
                                break
                            }
                            if outcome.results.count >= limit { outcome.complete = true }
                            return outcome.complete
                        }
                        if isComplete { return }
                    }
                }
                group.addTask { try await Task.sleep(for: timeout) }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        } catch {
            try Task.checkCancellation()
            // A search that broke off still has what arrived before.
            if collected.outcome.withLock({ $0.results.isEmpty }) { throw error }
        }
        var outcome = collected.outcome.withLock { $0 }
        outcome.results = Array(outcome.results.prefix(limit))
        return outcome
    }

    private final class Collected: Sendable {
        let outcome = Mutex(MCPSearchOutcome(results: [], failedProviders: [], complete: false))
    }
}

/// What a provider search brought back, and what it is missing.
struct MCPSearchOutcome: Sendable {
    var results: [SearchResultDto]
    var failedProviders: [(provider: String, error: String)]
    /// False when providers were still searching, or the search broke off.
    var complete: Bool
}

/// Title addresses CloudStream gave out itself, or the user allowed, since
/// the app started. Any other address was made up by the assistant and could
/// carry text from the library to a website.
@MainActor
final class MCPKnownAddresses {
    private static let limit = 5_000
    private var known: Set<String> = []
    private var oldestFirst: [String] = []

    nonisolated init() {}

    func record(_ url: String) {
        guard known.insert(url).inserted else { return }
        oldestFirst.append(url)
        if oldestFirst.count > Self.limit { known.remove(oldestFirst.removeFirst()) }
    }

    func contains(_ url: String) -> Bool { known.contains(url) }
}

/// Holds a still's filing result for a waiting MCP call.
@MainActor
private final class MCPStillBox {
    var result: Result<GalleryStillSummary, any Error>?
}

enum MCPToolError: LocalizedError, Sendable {
    case invalidArguments(String)
    case notFound(String)
    /// The app can't do it right now (locked, no player open, engine starting).
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .invalidArguments(let message): return message
        case .notFound(let message): return message
        case .unavailable(let message): return message
        }
    }
}

struct MCPToolDispatcher: Sendable {
    let definitions: [MCPToolDefinition]
    private let definitionsByName: [String: MCPToolDefinition]
    private let handler: @MainActor @Sendable (MCPToolCallRequest, MCPToolExecutionContext) async -> MCPToolCallResponse

    init(
        definitions: [MCPToolDefinition],
        handler: @escaping @MainActor @Sendable (MCPToolCallRequest, MCPToolExecutionContext) async -> MCPToolCallResponse
    ) {
        self.definitions = definitions
        self.definitionsByName = Dictionary(uniqueKeysWithValues: definitions.map { ($0.name, $0) })
        self.handler = handler
    }

    func definition(named name: String) -> MCPToolDefinition? {
        definitionsByName[name]
    }

    @MainActor
    func dispatch(call: MCPToolCallRequest, context: MCPToolExecutionContext) async -> MCPToolCallResponse {
        await handler(call, context)
    }

    static func live() -> MCPToolDispatcher {
        make(dependencies: .live())
    }

    static func make(dependencies: MCPDependencies) -> MCPToolDispatcher {
        let defs = MCPToolCatalog.all
        let defsByName = Dictionary(uniqueKeysWithValues: defs.map { ($0.name, $0) })
        let addresses = MCPKnownAddresses()
        return MCPToolDispatcher(definitions: defs) { call, context in
            guard let def = defsByName[call.name] else {
                return MCPToolCallResponse(
                    ok: false,
                    tool: call.name,
                    tier: .readOnly,
                    outcome: "unknown_tool",
                    payload: .object([:]),
                    error: "Unknown tool."
                )
            }
            let args = call.arguments ?? [:]
            do {
                return try await execute(def: def, args: args, deps: dependencies, addresses: addresses, context: context)
            } catch {
                var outcome = "error"
                if let toolError = error as? MCPToolError {
                    switch toolError {
                    case .invalidArguments: outcome = "invalid_arguments"
                    case .notFound: outcome = "not_found"
                    case .unavailable: outcome = "unavailable"
                    }
                }
                return MCPToolCallResponse(
                    ok: false,
                    tool: def.name,
                    tier: def.tier,
                    outcome: outcome,
                    payload: .object([:]),
                    error: error.localizedDescription
                )
            }
        }
    }

    // MARK: - Execution

    @MainActor
    private static func execute(
        def: MCPToolDefinition,
        args: [String: MCPJSONValue],
        deps: MCPDependencies,
        addresses: MCPKnownAddresses,
        context: MCPToolExecutionContext
    ) async throws -> MCPToolCallResponse {
        switch def.name {
        // --- Tier 1: Read-only ---
        case "library_summary":
            let store = deps.libraryStore()
            let counts = try store.counts()
            let stats = try store.watchStats()
            let pagesCount = try store.pages().count
            let gallery = try store.galleryCounts()
            // Unknown, not zero, while the engine can't say which providers are installed.
            let providers = try? await identityProviders(deps)
            let unresolvedCount = providers.flatMap { try? store.unresolvedGroups(providers: $0).count }
            let data: MCPJSONValue = .object([
                "watching": .int(counts.watching),
                "planToWatch": .int(counts.planToWatch),
                "completed": .int(counts.completed),
                "onHold": .int(counts.onHold),
                "dropped": .int(counts.dropped),
                "favorites": .int(counts.favorites),
                "pages": .int(pagesCount),
                "unresolvedGroups": .optionalInt(unresolvedCount),
                "galleryStills": .int(gallery.all),
                "galleryUnsorted": .int(gallery.unsorted),
                "historyTitles": .int(stats.titles),
                "episodesWatched": .int(stats.episodesWatched),
                "moviesWatched": .int(stats.moviesWatched),
                "secondsWatched": .double(stats.secondsWatched),
            ])
            return ok(def, MCPToolCallResponse.envelope(origin: .system, data: data))

        case "library_search":
            let store = deps.libraryStore()
            let query = try optionalString("query", in: args, maxLength: 200) ?? ""
            let rawType = try optionalString("watchType", in: args, maxLength: 32)
            let filterType = try rawType.flatMap { raw -> WatchType? in
                guard let type = parseWatchType(raw) else {
                    throw MCPToolError.invalidArguments("watchType must be one of: \(MCPToolCatalog.watchTypes.joined(separator: ", ")).")
                }
                return type
            }
            let favoriteOnly = try optionalBool("favoriteOnly", in: args) ?? false
            let includeNotes = try optionalBool("includeNotes", in: args) ?? true
            let yearFrom = try optionalInt("yearFrom", in: args, range: 1_870...2_200)
            let yearTo = try optionalInt("yearTo", in: args, range: 1_870...2_200)
            if let yearFrom, let yearTo, yearFrom > yearTo {
                throw MCPToolError.invalidArguments("yearFrom must not be after yearTo.")
            }
            let limit = try boundedLimit(args, defaultValue: 50, maximum: 200)
            let filtered = try visibleLibraryItems(in: store).filter { item in
                if favoriteOnly && !item.isFavorite { return false }
                if let filterType, item.watchType != filterType { return false }
                if yearFrom != nil || yearTo != nil {
                    guard let year = item.releaseYear else { return false }
                    if let yearFrom, year < yearFrom { return false }
                    if let yearTo, year > yearTo { return false }
                }
                if !query.isEmpty {
                    var haystack = [item.title, item.providerName]
                    if includeNotes {
                        haystack.append(item.userNote ?? "")
                        haystack += SceneNotes.decode(item.sceneNotesData).map(\.text)
                    }
                    if !haystack.contains(where: { $0.localizedCaseInsensitiveContains(query) }) {
                        return false
                    }
                }
                return true
            }
            let data: MCPJSONValue = .object([
                "total": .int(filtered.count),
                "items": .array(filtered.prefix(limit).map(serializeItemSummary)),
            ])
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: data))

        case "library_analytics":
            let store = deps.libraryStore()
            let items = try visibleLibraryItems(in: store)
            var decades: [String: Int] = [:]
            var byType: [String: Int] = [:]
            var byStatus: [String: Int] = [:]
            var ratings = [Int](repeating: 0, count: 6)
            for item in items {
                decades[item.releaseYear.map { "\($0 / 10 * 10)s" } ?? "unknown", default: 0] += 1
                byType[item.mediaType, default: 0] += 1
                byStatus[watchTypeWire(item.watchType), default: 0] += 1
                ratings[min(5, max(0, item.userRating))] += 1
            }
            var secondsByType: [String: Double] = [:]
            var mediaTypes: [String: String] = [:]
            for row in try store.watchHistory(limit: 20_000) {
                let type: String
                if let known = mediaTypes[row.itemID] {
                    type = known
                } else {
                    type = try store.item(id: row.itemID)?.mediaType ?? "unknown"
                    mediaTypes[row.itemID] = type
                }
                let seconds = row.watched ? max(row.durationSeconds, row.positionSeconds) : row.positionSeconds
                if seconds.isFinite, seconds > 0 { secondsByType[type, default: 0] += seconds }
            }
            let visibleIDs = Set(items.map(\.id))
            var unlinked: [MCPJSONValue] = []
            var unlinkedCount = 0
            var pageOnlyCount = 0
            for page in try store.pages() {
                for entry in try store.pageEntries(pageID: page.id) where !visibleIDs.contains(entry.itemID) {
                    if let item = try store.item(id: entry.itemID) {
                        // Saved, only not in a collection: kept on pages alone.
                        if !visibleIDs.contains(item.mergedIntoID ?? item.id) { pageOnlyCount += 1 }
                        continue
                    }
                    unlinkedCount += 1
                    if unlinked.count < 50 {
                        unlinked.append(.object([
                            "pageId": .string(page.id),
                            "pageName": .string(page.name),
                            "entryId": .string(entry.id),
                            "itemId": .string(entry.itemID),
                            "title": .string(entry.title),
                            "episodeLabel": .optionalString(entry.episodeLabel),
                        ]))
                    }
                }
            }
            func counts(_ values: [String: Int]) -> MCPJSONValue {
                .object(values.mapValues(MCPJSONValue.int))
            }
            let data: MCPJSONValue = .object([
                "titleCount": .int(items.count),
                "byDecade": counts(decades),
                "byMediaType": counts(byType),
                "byWatchType": counts(byStatus),
                "ratingDistribution": .object(Dictionary(uniqueKeysWithValues: ratings.enumerated().map { (String($0.offset), MCPJSONValue.int($0.element)) })),
                "watchSecondsByMediaType": .object(secondsByType.mapValues(MCPJSONValue.double)),
                "pageOnlyEntryCount": .int(pageOnlyCount),
                "unlinkedPageEntryCount": .int(unlinkedCount),
                "unlinkedPageEntries": .array(unlinked),
            ])
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: data))

        case "library_get_title":
            let itemId = try requiredString("itemId", in: args)
            let store = deps.libraryStore()
            guard let item = try findItem(id: itemId, in: store) else {
                throw MCPToolError.notFound("No library title has this itemId.")
            }
            let sources = try store.titleSources(itemID: item.id)
            let noteSeason = try optionalInt("season", in: args, range: 0...10_000)
            let noteEpisode = try optionalInt("episode", in: args, range: 0...100_000)
            addresses.record(item.providerURL)
            var obj = itemDetailObject(item)
            obj["sceneNotes"] = .array(SceneNotes.decode((sources.first ?? item).sceneNotesData).filter { note in
                (noteSeason == nil || note.season == noteSeason) && (noteEpisode == nil || note.episode == noteEpisode)
            }.map(serializeSceneNote))
            obj["sources"] = .array(sources.map { source in
                .object([
                    "id": .string(source.id),
                    "providerName": .string(source.providerName),
                    "providerId": .optionalString(source.providerID),
                    "isPrimary": .bool(source.mergedIntoID == nil),
                ])
            })
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object(obj)))

        case "library_history":
            let store = deps.libraryStore()
            let limit = try boundedLimit(args, defaultValue: 50, maximum: 200)
            let rows = try store.watchHistory(limit: limit)
            var titles: [String: StoredMediaItem?] = [:]
            let formatter = ISO8601DateFormatter()
            let entries: [MCPJSONValue] = try rows.map { row in
                let item: StoredMediaItem?
                if let cached = titles[row.itemID] {
                    item = cached
                } else {
                    let found = try store.item(id: row.itemID)
                    titles[row.itemID] = .some(found)
                    item = found
                }
                return .object([
                    "itemId": .string(row.itemID),
                    "title": .optionalString(item?.title),
                    "providerName": .optionalString(item?.providerName),
                    "mediaType": .optionalString(item?.mediaType),
                    "isMovie": .bool(row.isMovie),
                    "season": .optionalInt(row.season),
                    "episode": .optionalInt(row.episode),
                    "watched": .bool(row.watched),
                    "positionSeconds": .double(row.positionSeconds),
                    "durationSeconds": .double(row.durationSeconds),
                    "updatedAt": .string(formatter.string(from: row.updatedAt)),
                ])
            }
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "count": .int(entries.count),
                "entries": .array(entries),
            ])))

        case "library_list_pages":
            let store = deps.libraryStore()
            if let pageId = args["pageId"]?.stringValue, !pageId.isEmpty {
                guard let page = try store.page(id: pageId) else {
                    throw MCPToolError.notFound("Library page not found.")
                }
                let entries = try store.pageEntries(pageID: pageId)
                let data: MCPJSONValue = .object([
                    "page": serializePage(page),
                    "entries": .array(entries.enumerated().map { index, entry in
                        .object([
                            "id": .string(entry.id),
                            "position": .int(index + 1),
                            "itemId": .string(entry.itemID),
                            "title": .string(entry.title),
                            "providerName": .string(entry.providerName),
                            "mediaType": .string(entry.mediaType),
                            "isEpisode": .bool(entry.isEpisode),
                            "season": .optionalInt(entry.season),
                            "episode": .optionalInt(entry.episode),
                            "episodeName": .optionalString(entry.episodeName),
                            "episodeLabel": .optionalString(entry.episodeLabel),
                        ])
                    }),
                ])
                return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: data))
            }
            let pages = try store.pages()
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "pages": .array(pages.map(serializePage)),
            ])))

        case "library_list_unresolved":
            let store = deps.libraryStore()
            let providers: [LibraryIdentityMigration.Provider]
            do {
                providers = try await identityProviders(deps)
            } catch {
                throw MCPToolError.unavailable("The engine is still starting, so CloudStream can't tell which titles have lost their provider. Try again shortly.")
            }
            let groups = try store.unresolvedGroups(providers: providers)
            let data: MCPJSONValue = .object([
                "groupCount": .int(groups.count),
                "groups": .array(groups.map { group in
                    .object([
                        "id": .string(group.id),
                        "providerName": .string(group.providerName),
                        "host": .optionalString(group.host),
                        "titles": .array(group.titles.map { title in
                            .object(["id": .string(title.id), "name": .string(title.name)])
                        }),
                    ])
                }),
            ])
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: data))

        case "library_find_duplicates":
            let store = deps.libraryStore()
            let groups: [MCPJSONValue] = try store.duplicateGroups().map { group in
                .object([
                    "matchConfidence": .string(group.match.rawValue),
                    "items": .array(group.items.map(serializeItemSummary)),
                ])
            }
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "groupCount": .int(groups.count),
                "groups": .array(groups),
            ])))

        case "gallery_list":
            let store = deps.libraryStore()
            let counts = try store.galleryCounts()
            let boards = try store.galleryBoardTree()
            let limit = try boundedLimit(args, defaultValue: 50, maximum: 200)
            let scope: GalleryScope
            if let boardId = try optionalString("boardId", in: args, maxLength: 200), !boardId.isEmpty {
                guard try store.galleryBoard(id: boardId) != nil else { throw MCPToolError.notFound("Gallery board not found.") }
                scope = .board(boardId)
            } else {
                scope = .all
            }
            let stills = try store.galleryStills(in: scope)
            let data: MCPJSONValue = .object([
                "allCount": .int(counts.all),
                "unsortedCount": .int(counts.unsorted),
                "boards": .array(boards.map { board in
                    .object([
                        "id": .string(board.id),
                        "name": .string(board.name),
                        "parentId": .optionalString(board.parentID),
                        "stillCount": .int(board.stillCount),
                        "boardCount": .int(board.boardCount),
                        "depth": .int(board.depth),
                    ])
                }),
                "stills": .array(try stills.prefix(limit).map { still in
                    serializeStill(still, boardIds: try store.galleryBoardIDs(containingStill: still.id), in: store)
                }),
            ])
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: data))

        case "extensions_list":
            let plugins = try await deps.plugins()
            let data: MCPJSONValue = .object([
                "count": .int(plugins.count),
                "extensions": .array(plugins.map(serializePlugin)),
            ])
            return ok(def, MCPToolCallResponse.envelope(origin: .catalog, data: data))

        case "extensions_health":
            let health = try await deps.health()
            let plugins = try await deps.plugins()
            let stages = plugins.flatMap { plugin in
                (plugin.health ?? []).map { item in
                    MCPJSONValue.object([
                        "extension": .string(plugin.name),
                        "provider": .string(item.provider),
                        "providerId": .string(item.providerId),
                        "stage": .string(item.stage),
                        "ok": .bool(item.ok),
                        "code": .optionalString(item.code),
                        "message": .optionalString(item.message),
                        "errorDetail": item.ok ? .null : errorDetail(item),
                    ])
                }
            }
            let data: MCPJSONValue = .object([
                "status": .string(health.status),
                "version": .string(health.version),
                "ipcVersion": .int(health.ipcVersion),
                "providersLoaded": .int(health.providersLoaded),
                "safeMode": .optionalBool(health.safeMode),
                "isolation": health.isolation.map { iso in
                    .object([
                        "mode": .string(iso.mode),
                        "sandboxed": .bool(iso.sandboxed),
                        "runningWorkers": .int(iso.runningWorkers),
                    ])
                } ?? .null,
                "restorePhase": .optionalString(health.extensions?.phase),
                "stageOutcomes": .array(stages),
            ])
            // Provider names, failure details and stderr come from the extensions.
            return ok(def, MCPToolCallResponse.envelope(origin: .extensionOutput, data: data))

        case "extensions_worker_limits":
            let limits = try await deps.workerLimits()
            let data: MCPJSONValue = .object([
                "maxRunning": .int(limits.maxRunning),
                "overflow": .int(limits.overflow),
                "runningWorkers": .int(limits.runningWorkers),
                "keepWarm": .int(limits.keepWarm),
                "physicalMemoryBytes": limits.physicalMemoryBytes.map { .int(Int($0)) } ?? .null,
                "maxIdleResidentBytes": .int(Int(limits.maxIdleResidentBytes)),
                "idleStopMs": .int(Int(limits.idleStopMs)),
                "warmIdleStopMs": .int(Int(limits.warmIdleStopMs)),
            ])
            return ok(def, MCPToolCallResponse.envelope(origin: .system, data: data))

        case "repos_list":
            let repos = try await deps.repos()
            let data: MCPJSONValue = .object([
                "count": .int(repos.count),
                "repositories": .array(repos.map { repo in
                    .object([
                        "name": .string(repo.name),
                        "url": .string(repo.url),
                        "tier": .string(repo.tier),
                        "consented": .bool(repo.consented),
                        "status": .string(repo.status),
                        "pluginCount": .int(repo.pluginCount),
                        "installedCount": .int(repo.installedCount),
                        "keyFingerprint": .optionalString(repo.keyFingerprint),
                        "allowedByPolicy": .bool(repo.allowedByPolicy),
                    ])
                }),
            ])
            return ok(def, MCPToolCallResponse.envelope(origin: .catalog, data: data))

        case "repo_catalog":
            let repo = try await findRepository(try requiredString("repoUrl", in: args), deps: deps)
            let plugins = try await deps.repoPlugins(repo.url)
            let data: MCPJSONValue = .object([
                "repository": .string(repo.url),
                "count": .int(plugins.count),
                "extensions": .array(plugins.prefix(500).map { plugin in
                    .object([
                        "name": .string(plugin.name),
                        "internalName": .string(plugin.internalName),
                        "version": .int(plugin.version),
                        "fileHash": .optionalString(plugin.fileHash),
                        "language": .optionalString(plugin.language),
                        "tvTypes": .array(plugin.tvTypes.map(MCPJSONValue.string)),
                        "description": .optionalString(plugin.description.map { String($0.prefix(500)) }),
                        "tier": .optionalString(plugin.tier),
                        "isInstalled": .bool(plugin.isInstalled),
                        "updateAvailable": .bool(plugin.isUpdateAvailable),
                        "installationAllowed": .optionalBool(plugin.installationAllowed),
                        "installationBlockedReason": .optionalString(plugin.installationBlockedReason),
                        "installationId": .optionalString(plugin.installationId),
                    ])
                }),
            ])
            return ok(def, MCPToolCallResponse.envelope(origin: .catalog, data: data))

        case "extension_preflight":
            let path = try requiredString("path", in: args, maxLength: 4_096)
            guard path.hasPrefix("/"), path.lowercased().hasSuffix(".cs3") else {
                throw MCPToolError.invalidArguments("path must be an absolute path to a .cs3 file.")
            }
            let report = try await deps.preflightExtension(path)
            let data: MCPJSONValue = .object([
                "runtimeProfile": .string(report.runtimeProfile),
                "sha256": .string(report.sha256),
                "fileSizeBytes": .int(Int(report.fileSizeBytes)),
                "name": .optionalString(report.name),
                "internalName": .optionalString(report.internalName),
                "pluginClassName": .optionalString(report.pluginClassName),
                "version": .optionalInt(report.version),
                "apiVersion": .optionalInt(report.apiVersion),
                "dexCount": .int(report.dexCount),
                "assetCount": .int(report.assetCount),
                "requiresResources": .bool(report.requiresResources),
                "hasResourceTable": .bool(report.hasResourceTable),
                "hasAndroidUi": .bool(report.hasAndroidUi),
                "usesWebView": .bool(report.usesWebView),
                "androidGraphicsRefs": .array(report.androidGraphicsRefs.map(MCPJSONValue.string)),
                "missingHostClassCount": .int(report.missingHostClassCount),
                "missingHostMemberCount": .int(report.missingHostMemberCount),
                "missingStartupCount": .int(report.missingStartupCount),
                "missingProviderCount": .int(report.missingProviderCount),
                "missingOtherCount": .int(report.missingOtherCount),
                "missing": .array(report.missing.prefix(64).map { item in
                    .object([
                        "type": .string(String(item.type.prefix(512))),
                        "role": .string(item.role),
                        "isMember": .bool(item.isMember),
                    ])
                }),
                "oversizedMethodCount": .int(report.oversizedMethodCount),
                "oversizedMethods": .array(report.oversizedMethods.map(MCPJSONValue.string)),
                "impossibleReason": .optionalString(report.impossibleReason),
                "verdict": .string(report.verdict),
                "warnings": .array(report.warnings.map(MCPJSONValue.string)),
            ])
            return ok(def, MCPToolCallResponse.envelope(origin: .extensionArtifact, data: data, warnings: report.warnings))

        case "search_providers":
            let query = try requiredString("query", in: args, maxLength: 200)
            let providers = try optionalStringArray("providers", in: args, maxCount: 20)
            let limit = try boundedLimit(args, defaultValue: 25, maximum: 100)
            guard !query.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0) }) else {
                throw MCPToolError.invalidArguments("query must be one line of plain text.")
            }
            let outcome = try await deps.search(query, providers, limit)
            outcome.results.forEach { addresses.record($0.url) }
            var data: [String: MCPJSONValue] = [
                "count": .int(outcome.results.count),
                "partial": .bool(!outcome.complete),
                "failedProviders": .array(outcome.failedProviders.map { failure in
                    .object([
                        "provider": .string(failure.provider),
                        "error": .string(MCPConfirmationRequest.clean(failure.error, keepNewlines: false, limit: 200)),
                    ])
                }),
                "results": .array(outcome.results.map { item in
                    .object([
                        "name": .string(item.name),
                        "provider": .string(item.provider),
                        "providerId": .optionalString(item.providerId),
                        "url": .string(item.url),
                        "type": .string(item.type),
                        "year": .optionalInt(item.year),
                        "isMovie": .bool(item.isMovie),
                    ])
                }),
            ]
            // The engine skips an ID it doesn't know without a word, which would read as "nothing found".
            if let providers, let installed = try? await deps.allProviders() {
                let known = Set(installed.map(\.name) + installed.compactMap(\.providerId))
                data["unknownProviders"] = .array(providers.filter { !known.contains($0) }.map(MCPJSONValue.string))
            }
            return ok(def, MCPToolCallResponse.envelope(origin: .provider, data: .object(data)))

        case "title_details":
            let provider = try requiredString("provider", in: args, maxLength: 200)
            let url = try requiredString("url", in: args, maxLength: 4_096)
            let refresh = try optionalBool("refresh", in: args) ?? false
            if try !isKnownAddress(url, addresses: addresses, in: deps.libraryStore()),
               let denied = await confirmUnknownAddress(def: def, provider: provider, url: url, addresses: addresses, context: context) {
                return denied
            }
            let details = try await deps.details(provider, url, refresh)
            addresses.record(details.url)
            let data: MCPJSONValue = .object([
                "id": .string(details.id),
                "name": .string(details.name),
                "provider": .string(details.provider),
                "providerId": .optionalString(details.providerId),
                "url": .string(details.url),
                "type": .string(details.type),
                "year": .optionalInt(details.year),
                "durationMinutes": .optionalInt(details.durationMinutes),
                "plot": .optionalString(details.plot),
                "tags": .array(details.tags.map(MCPJSONValue.string)),
                "episodeCount": .int(details.episodes.count),
                "showStatus": .optionalString(details.showStatus),
            ])
            return ok(def, MCPToolCallResponse.envelope(origin: .provider, data: data))

        // --- Tier 2: Reversible writes ---
        case "library_set_status":
            let itemId = try requiredString("itemId", in: args)
            let rawStatus = try requiredString("watchType", in: args)
            let parsedStatus = rawStatus == "none" ? nil : parseWatchType(rawStatus)
            if rawStatus != "none" && parsedStatus == nil {
                throw MCPToolError.invalidArguments("Invalid watchType: \(rawStatus)")
            }
            let store = deps.libraryStore()
            guard let item = try findItem(id: itemId, in: store) else {
                throw MCPToolError.notFound("Library title not found.")
            }
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: "Update watch status?",
                detail: "Set \(quoted(item)) to \(parsedStatus?.label ?? "removed from list")."
            ) { return preview }
            let current = try refetch(item, in: store)
            // A merged source has no status of its own: the title it belongs to does.
            let primaryID = current.mergedIntoID ?? current.id
            try store.setWatchType(itemIDs: [current.id], watchType: parsedStatus)
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "itemId": .string(item.id),
                "watchType": .string(try store.item(id: primaryID).map { watchTypeWire($0.watchType) } ?? rawStatus),
            ])))

        case "library_set_rating":
            let itemId = try requiredString("itemId", in: args)
            guard let rating = args["rating"]?.intValue, (0...5).contains(rating) else {
                throw MCPToolError.invalidArguments("rating must be an integer between 0 and 5.")
            }
            let store = deps.libraryStore()
            guard let item = try findItem(id: itemId, in: store) else {
                throw MCPToolError.notFound("Library title not found.")
            }
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: "Update rating?",
                detail: "Set the rating for \(quoted(item)) to \(rating)/5."
            ) { return preview }
            try store.setUserRating(details: detailsDto(for: try refetch(item, in: store)), rating: rating)
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "itemId": .string(item.id),
                "rating": .int(rating),
            ])))

        case "library_set_favorite":
            let itemId = try requiredString("itemId", in: args)
            guard let favorite = args["favorite"]?.boolValue else {
                throw MCPToolError.invalidArguments("favorite boolean is required.")
            }
            let store = deps.libraryStore()
            guard let item = try findItem(id: itemId, in: store) else {
                throw MCPToolError.notFound("Library title not found.")
            }
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: favorite ? "Add to Favorites?" : "Remove from Favorites?",
                detail: favorite ? "Add \(quoted(item)) to Favorites." : "Remove \(quoted(item)) from Favorites."
            ) { return preview }
            // Read again after the prompt: the title may have changed while it was open.
            let current = try refetch(item, in: store)
            try store.setFavorite(details: detailsDto(for: current), isFavorite: favorite)
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "itemId": .string(item.id),
                "favorite": .bool(favorite),
            ])))

        case "library_update_note":
            let itemId = try requiredString("itemId", in: args)
            let note = try optionalString("note", in: args, maxLength: 4_000, trim: false)
            let season = try optionalInt("season", in: args, range: 0...10_000)
            let episode = try optionalInt("episode", in: args, range: 0...100_000)
            let timestamp = try optionalSeconds("timestampSeconds", in: args)
            let store = deps.libraryStore()
            guard let item = try findItem(id: itemId, in: store) else {
                throw MCPToolError.notFound("Library title not found.")
            }
            if season != nil || episode != nil || timestamp != nil {
                if season != nil && episode == nil {
                    throw MCPToolError.invalidArguments("season needs an episode.")
                }
                let place = scenePlace(season: season, episode: episode, timestamp: timestamp)
                let clearing = note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
                if let preview = await gateTier2(
                    def: def, args: args, context: context,
                    title: "Update a scene note?",
                    detail: clearing
                        ? "Clear the note on \(place) of \(quoted(item))."
                        : "Set the note on \(place) of \(quoted(item)) (\(note?.count ?? 0) characters)."
                ) { return preview }
                let current = try refetch(item, in: store)
                let snapshot = try recoverySnapshot(def, deps: deps)
                try store.setSceneNote(details: detailsDto(for: current), season: season, episode: episode,
                                       timestampSeconds: timestamp, note: note)
                return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                    "itemId": .string(item.id),
                    "season": .optionalInt(season),
                    "episode": .optionalInt(episode),
                    "timestampSeconds": .optionalDouble(SceneNotes.roundedTimestamp(timestamp)),
                    "hasNote": .bool(!clearing),
                    "recoverySnapshot": .bool(snapshot),
                ])))
            }
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: "Update personal note?",
                detail: note == nil || note?.isEmpty == true
                    ? "Clear the personal note for \(quoted(item))."
                    : "Replace the personal note for \(quoted(item)) (\(note?.count ?? 0) characters)."
            ) { return preview }
            let current = try refetch(item, in: store)
            // The note it replaces exists nowhere else, so it is kept in a recovery copy first.
            let snapshot = try recoverySnapshot(def, deps: deps)
            try store.setUserNote(details: detailsDto(for: current), note: note)
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "itemId": .string(item.id),
                "hasNote": .bool(!(note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)),
                "recoverySnapshot": .bool(snapshot),
            ])))

        case "library_page_add":
            let pageId = try requiredString("pageId", in: args)
            let itemId = try requiredString("itemId", in: args)
            let season = try optionalInt("season", in: args, range: 0...10_000)
            let episodeNumber = try optionalInt("episode", in: args, range: 0...100_000)
            if season != nil && episodeNumber == nil { throw MCPToolError.invalidArguments("season needs an episode.") }
            let store = deps.libraryStore()
            guard let page = try store.page(id: pageId) else { throw MCPToolError.notFound("Library page not found.") }
            guard let item = try findItem(id: itemId, in: store) else { throw MCPToolError.notFound("Library title not found.") }
            var episode: EpisodeDto?
            if let episodeNumber {
                guard item.mediaType != "Download" else {
                    throw MCPToolError.invalidArguments("Downloaded files can't be added to pages. Add the title from its provider instead.")
                }
                let remote = try await deps.details(item.providerKey, item.providerURL, false)
                if let withdrawn = authorityLostWhileLooking(def, context: context) { return withdrawn }
                episode = try matchEpisode(in: remote, season: season, episode: episodeNumber, audio: item.lastAudio)
            }
            let what = episode.map { "\(episodeLabel($0)) of \(quoted(item))" } ?? quoted(item)
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: episode == nil ? "Add title to page?" : "Add episode to page?",
                detail: "Add \(what) to the page \(MCPConfirmationRequest.quoted(page.name))."
            ) { return preview }
            guard try store.page(id: pageId) != nil else { throw MCPToolError.notFound("Library page not found.") }
            let current = try refetch(item, in: store)
            let snapshot = try recoverySnapshot(def, deps: deps)
            try store.setPageMembership(pageID: pageId, details: detailsDto(for: current), episode: episode, isMember: true)
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "pageId": .string(pageId),
                "itemId": .string(item.id),
                "season": .optionalInt(episode?.season),
                "episode": .optionalInt(episode?.episode),
                "isMember": .bool(true),
                "recoverySnapshot": .bool(snapshot),
            ])))

        case "library_page_remove":
            let pageId = try requiredString("pageId", in: args)
            let entryId = try optionalString("entryId", in: args, maxLength: 1_024)
            let season = try optionalInt("season", in: args, range: 0...10_000)
            let episodeNumber = try optionalInt("episode", in: args, range: 0...100_000)
            if season != nil && episodeNumber == nil { throw MCPToolError.invalidArguments("season needs an episode.") }
            let store = deps.libraryStore()
            guard let page = try store.page(id: pageId) else { throw MCPToolError.notFound("Library page not found.") }
            if let entryId {
                guard episodeNumber == nil else { throw MCPToolError.invalidArguments("entryId already names one entry; leave out season and episode.") }
                guard let entry = try store.pageEntries(pageID: pageId).first(where: { $0.id == entryId }) else {
                    throw MCPToolError.notFound("This page has no entry with this entryId. library_list_pages lists them.")
                }
                if let itemId = try optionalString("itemId", in: args, maxLength: 1_024), !itemId.isEmpty, itemId != entry.itemID,
                   try !store.titleSources(itemID: entry.itemID).contains(where: { $0.id == itemId }) {
                    throw MCPToolError.invalidArguments("This entry belongs to another itemId.")
                }
                let (itemID, entrySeason, entryEpisode) = (entry.itemID, entry.season, entry.episode)
                let what = (entry.isEpisode ? "\(entry.episodeLabel ?? "an episode") of " : "") + MCPConfirmationRequest.quoted(entry.title)
                if let preview = await gateTier2(
                    def: def, args: args, context: context,
                    title: entry.isEpisode ? "Remove episode from page?" : "Remove title from page?",
                    detail: "Remove \(what) from the page \(MCPConfirmationRequest.quoted(page.name))."
                ) { return preview }
                guard try store.pageEntries(pageID: pageId).contains(where: { $0.id == entryId }) else {
                    throw MCPToolError.notFound("The entry changed or was removed while the confirmation was open; nothing changed.")
                }
                let snapshot = try recoverySnapshot(def, deps: deps)
                try store.removePageEntry(id: entryId)
                return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                    "pageId": .string(pageId),
                    "entryId": .string(entryId),
                    "itemId": .string(itemID),
                    "season": .optionalInt(entrySeason),
                    "episode": .optionalInt(entryEpisode),
                    "isMember": .bool(false),
                    "recoverySnapshot": .bool(snapshot),
                ])))
            }
            let itemId = try requiredString("itemId", in: args)
            guard let item = try findItem(id: itemId, in: store) else { throw MCPToolError.notFound("Library title not found.") }
            var entry: LibraryPageEntry?
            if let episodeNumber {
                let ids = Set(try store.titleSources(itemID: item.id).map(\.id) + [item.id])
                let matches = try store.pageEntries(pageID: pageId).filter {
                    ids.contains($0.itemID) && $0.isEpisode && $0.episode == episodeNumber && (season == nil || $0.season == season)
                }
                guard !matches.isEmpty else { throw MCPToolError.notFound("This episode is not on the page.") }
                guard matches.count == 1 else {
                    throw MCPToolError.invalidArguments(Set(matches.map(\.season)).count > 1
                        ? "More than one matching episode is on the page; give its season."
                        : "This episode is on the page more than once; give the entryId of one from library_list_pages.")
                }
                entry = matches[0]
            }
            let what = entry.map { "\($0.episodeLabel ?? "an episode") of \(quoted(item))" } ?? quoted(item)
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: entry == nil ? "Remove title from page?" : "Remove episode from page?",
                detail: "Remove \(what) from the page \(MCPConfirmationRequest.quoted(page.name))."
            ) { return preview }
            guard try store.page(id: pageId) != nil else { throw MCPToolError.notFound("Library page not found.") }
            let current = try refetch(item, in: store)
            let snapshot = try recoverySnapshot(def, deps: deps)
            if let entry {
                try store.removePageEntry(id: entry.id)
            } else {
                try store.setPageMembership(pageID: pageId, details: detailsDto(for: current), episode: nil, isMember: false)
            }
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "pageId": .string(pageId),
                "itemId": .string(item.id),
                "season": .optionalInt(entry?.season),
                "episode": .optionalInt(entry?.episode),
                "isMember": .bool(false),
                "recoverySnapshot": .bool(snapshot),
            ])))

        case "library_add":
            let providerId = try requiredString("providerId", in: args, maxLength: 200)
            let url = try requiredString("url", in: args, maxLength: 4_096)
            let rawStatus = try optionalString("watchType", in: args, maxLength: 32) ?? "plan_to_watch"
            let watchType = rawStatus == "none" ? nil : parseWatchType(rawStatus)
            if rawStatus != "none" && watchType == nil {
                throw MCPToolError.invalidArguments("watchType must be one of: \((MCPToolCatalog.watchTypes + ["none"]).joined(separator: ", ")).")
            }
            let pageIds = try optionalStringArray("pageIds", in: args, maxCount: 20) ?? []
            let note = try optionalString("note", in: args, maxLength: 4_000, trim: false)
            let store = deps.libraryStore()
            var pages: [LibraryPageSummary] = []
            for pageId in pageIds where !pages.contains(where: { $0.id == pageId }) {
                guard let page = try store.page(id: pageId) else { throw MCPToolError.notFound("Library page not found: \(String(pageId.prefix(80))).") }
                pages.append(page)
            }
            if try !isKnownAddress(url, addresses: addresses, in: store) {
                if try optionalBool("dryRun", in: args) ?? true {
                    // A preview never asks, so it can't open the address either.
                    return dryRunAnswer(
                        def, context: context,
                        detail: "Look up \(MCPConfirmationRequest.clean(url, keepNewlines: false, limit: 1_000)) with \(MCPConfirmationRequest.quoted(providerId)) and add the title. CloudStream asks the user first, because this address didn't come from it.",
                        origin: .provider
                    )
                }
                if let denied = await confirmUnknownAddress(def: def, provider: providerId, url: url, addresses: addresses, context: context) {
                    return denied
                }
            }
            let details = try await deps.details(providerId, url, false)
            if let withdrawn = authorityLostWhileLooking(def, context: context) { return withdrawn }
            addresses.record(details.url)
            guard details.type != "Download", details.localDownloadID == nil else {
                throw MCPToolError.invalidArguments("Only provider titles can be added.")
            }
            let existingID = try store.persistedItemID(for: details)
            if let existing = try store.item(id: existingID) {
                // Already saved from this provider address: never a second copy.
                let primary = try store.item(id: existing.mergedIntoID ?? existing.id) ?? existing
                return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                    "itemId": .string(primary.id),
                    "created": .bool(false),
                    "matchedBy": .string("provider_url"),
                    "title": .string(primary.title),
                    "watchType": .string(watchTypeWire(primary.watchType)),
                    "note": .string("This title is already in the library; nothing changed. Use library_set_status, library_page_add or library_update_note to change it."),
                ])))
            }
            let lookalikes = try sameTitleAndYear(as: details, in: store)
            let warning = lookalikes.first.map {
                "\(quoted($0)) looks like the same title; the library may join them as two sources of one title."
            }
            var lines = ["Add \(MCPConfirmationRequest.quoted(details.name))\(details.year.map { " (\($0))" } ?? "") from \(MCPConfirmationRequest.clean(details.provider, keepNewlines: false, limit: 40))"]
            lines.append(watchType.map { "to \($0.label)" } ?? "without a collection")
            if !pages.isEmpty { lines.append("on the page(s) \(pages.map { MCPConfirmationRequest.quoted($0.name) }.joined(separator: ", "))") }
            if let note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lines.append("with a note (\(note.count) characters)") }
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: "Add a title to the library?",
                detail: lines.joined(separator: " ") + ".",
                warning: warning,
                origin: .provider
            ) { return preview }
            let snapshot = try recoverySnapshot(def, deps: deps)
            let itemId = try store.addTitle(details: details, watchType: watchType)
            for page in pages {
                guard try store.page(id: page.id) != nil else { continue }
                try store.setPageMembership(pageID: page.id, details: details, episode: nil, isMember: true)
            }
            if let note {
                // The library may have joined it to a title with a note of its own, which stays.
                try store.appendUserNote(details: details, note: note)
            }
            let warnings = warning.map { [$0] } ?? []
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "itemId": .string(itemId),
                "created": .bool(true),
                "title": .string(details.name),
                "watchType": .string(rawStatus),
                "pageIds": .array(pages.map { .string($0.id) }),
                "possibleDuplicates": .array(lookalikes.map(serializeItemSummary)),
                "recoverySnapshot": .bool(snapshot),
            ]), warnings: warnings), warnings: warnings)

        case "library_page_create":
            let rawName = try requiredString("name", in: args, maxLength: 200)
            let description = try optionalString("description", in: args, maxLength: LibraryPagePolicy.maxDescriptionLength) ?? ""
            let store = deps.libraryStore()
            let name = try availablePageName(rawName, excluding: nil, in: store)
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: "Make a library page?",
                detail: "Make the page \(MCPConfirmationRequest.quoted(name))."
            ) { return preview }
            let snapshot = try recoverySnapshot(def, deps: deps)
            let pageId = try store.createPage(named: name, description: description)
            let page = try store.page(id: pageId)
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "pageId": .string(pageId),
                "page": page.map(serializePage) ?? .null,
                "recoverySnapshot": .bool(snapshot),
            ])))

        case "library_page_rename":
            let pageId = try requiredString("pageId", in: args)
            let rawName = try requiredString("name", in: args, maxLength: 200)
            let store = deps.libraryStore()
            guard let page = try store.page(id: pageId) else { throw MCPToolError.notFound("Library page not found.") }
            let name = try availablePageName(rawName, excluding: pageId, in: store)
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: "Rename a library page?",
                detail: "Rename the page \(MCPConfirmationRequest.quoted(page.name)) to \(MCPConfirmationRequest.quoted(name))."
            ) { return preview }
            guard try store.page(id: pageId) != nil else { throw MCPToolError.notFound("Library page not found.") }
            let snapshot = try recoverySnapshot(def, deps: deps)
            try store.renamePage(id: pageId, to: name)
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "pageId": .string(pageId),
                "name": .string(name),
                "recoverySnapshot": .bool(snapshot),
            ])))

        case "library_page_reorder":
            let pageId = try requiredString("pageId", in: args)
            guard let requested = try optionalStringArray("orderedEntryIds", in: args, maxCount: MCPLimits.maxItemIDsPerCall),
                  !requested.isEmpty else {
                throw MCPToolError.invalidArguments("orderedEntryIds must be a non-empty array of at most \(MCPLimits.maxItemIDsPerCall) IDs.")
            }
            let store = deps.libraryStore()
            guard let page = try store.page(id: pageId) else { throw MCPToolError.notFound("Library page not found.") }
            let entries = try store.pageEntries(pageID: pageId)
            var entryIDs: [String] = []
            for raw in requested {
                let id: String
                if entries.contains(where: { $0.id == raw }) {
                    id = raw
                } else if let title = entries.first(where: { $0.itemID == raw && !$0.isEpisode }) {
                    id = title.id
                } else {
                    throw MCPToolError.notFound("\(String(raw.prefix(80))) is not an entry of this page. Use library_list_pages with its pageId.")
                }
                guard !entryIDs.contains(id) else {
                    throw MCPToolError.invalidArguments("An entry is listed more than once in orderedEntryIds.")
                }
                entryIDs.append(id)
            }
            let leading = entryIDs.prefix(5).compactMap { id in entries.first { $0.id == id } }.map { entry in
                "• " + MCPConfirmationRequest.quoted(entry.title) + (entry.episodeLabel.map { " \($0)" } ?? "")
            }.joined(separator: "\n")
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: "Rearrange a library page?",
                detail: "Put \(entryIDs.count) entr\(entryIDs.count == 1 ? "y" : "ies") first on the page \(MCPConfirmationRequest.quoted(page.name)), starting with:\n\(leading)"
            ) { return preview }
            let snapshot = try recoverySnapshot(def, deps: deps)
            do {
                try store.reorderPageEntries(pageID: pageId, orderedEntryIDs: entryIDs)
            } catch LibraryStore.PageError.entryNotFound {
                throw MCPToolError.notFound("The page changed while the confirmation was open; nothing changed.")
            }
            let ordered = try store.pageEntries(pageID: pageId)
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "pageId": .string(pageId),
                "entries": .array(ordered.enumerated().map { index, entry in
                    .object([
                        "id": .string(entry.id),
                        "position": .int(index + 1),
                        "itemId": .string(entry.itemID),
                        "title": .string(entry.title),
                        "episodeLabel": .optionalString(entry.episodeLabel),
                    ])
                }),
                "recoverySnapshot": .bool(snapshot),
            ])))

        case "library_reassign_or_merge":
            let action = try requiredString("action", in: args)
            let itemIds = try requiredItemIDs(in: args)
            let store = deps.libraryStore()
            switch action {
            case "merge":
                guard itemIds.count >= 2 else {
                    throw MCPToolError.invalidArguments("merge requires at least 2 itemIds.")
                }
                let names = try titleNames(itemIds, in: store)
                guard let kept = try store.mergePrimary(itemIDs: itemIds) else {
                    throw MCPToolError.invalidArguments("There is nothing to merge: these are sources of one title already, or downloaded files.")
                }
                if let preview = await gateTier2(
                    def: def, args: args, context: context,
                    title: "Merge library titles?",
                    detail: "Merge \(itemIds.count) titles into one:\n\(names)\nIn front stays \(quoted(kept)), itemId \(MCPConfirmationRequest.clean(kept.id, keepNewlines: false, limit: 200)): the one played last, or changed last when none was, among those whose extension is installed."
                ) { return preview }
                let snapshot = try recoverySnapshot(def, deps: deps)
                guard let primaryID = try store.mergeTitles(itemIDs: itemIds) else {
                    throw MCPToolError.notFound("The titles changed while the confirmation was open; nothing changed.")
                }
                return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                    "action": .string("merge"),
                    "mergedCount": .int(itemIds.count),
                    "itemId": .string(primaryID),
                    "recoverySnapshot": .bool(snapshot),
                ])))
            case "reassign":
                let providerId = try requiredString("providerId", in: args)
                let installed = try await deps.allProviders()
                let providers = installed.map {
                    LibraryIdentityMigration.Provider(id: $0.providerId ?? $0.name, name: $0.name)
                }
                guard let target = installed.first(where: { ($0.providerId ?? $0.name) == providerId }) else {
                    throw MCPToolError.notFound("No installed provider has this providerId.")
                }
                let names = try titleNames(itemIds, in: store)
                if let preview = await gateTier2(
                    def: def, args: args, context: context,
                    title: "Move titles to another provider?",
                    detail: "Point \(itemIds.count) unresolved title(s) at \(MCPConfirmationRequest.quoted(target.name)):\n\(names)\nThe library keeps a recovery snapshot."
                ) { return preview }
                let report = try store.reassignProvider(itemIDs: itemIds, providerID: providerId, providers: providers)
                return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                    "action": .string("reassign"),
                    "providerId": .string(providerId),
                    "rekeyedTitles": .int(report.changes.count),
                ])))
            default:
                throw MCPToolError.invalidArguments("action must be 'merge' or 'reassign'.")
            }

        case "extension_set_enabled":
            let installationId = try requiredString("installationId", in: args)
            guard let enabled = args["enabled"]?.boolValue else {
                throw MCPToolError.invalidArguments("enabled boolean is required.")
            }
            let plugins = try await deps.plugins()
            guard let target = plugins.first(where: { $0.id == installationId }) else {
                throw MCPToolError.notFound("Installed extension not found.")
            }
            let limits = try? await deps.workerLimits()
            var warnings: [String] = []
            if enabled, let limits {
                let enabledAfter = plugins.filter { $0.enabled }.count + (target.enabled ? 0 : 1)
                if enabledAfter > limits.maxRunning {
                    warnings.append("Enabling this extension brings enabled extensions to \(enabledAfter), exceeding this Mac's RAM-based worker cap (\(limits.maxRunning) base + \(limits.overflow) overflow).")
                }
            }
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: enabled ? "Enable an extension?" : "Disable an extension?",
                detail: "\(enabled ? "Enable" : "Disable") \(MCPConfirmationRequest.quoted(target.name)).",
                warning: warnings.first,
                origin: .catalog
            ) { return preview }
            let updated = try await deps.setPluginEnabled(installationId, enabled)
            await deps.refreshExtensions()
            return ok(def, MCPToolCallResponse.envelope(origin: .catalog, data: serializePlugin(updated), warnings: warnings), warnings: warnings)

        case "player_status":
            // The title and episode names come from the provider.
            return ok(def, MCPToolCallResponse.envelope(origin: .provider, data: deps.playerStatus()))

        case "player_open":
            let itemId = try requiredString("itemId", in: args)
            let season = try optionalInt("season", in: args, range: 0...10_000)
            let episodeNumber = try optionalInt("episode", in: args, range: 0...100_000)
            if season != nil && episodeNumber == nil { throw MCPToolError.invalidArguments("season needs an episode.") }
            let position = try optionalSeconds("positionSeconds", in: args)
            let sourceId = try optionalString("providerId", in: args, maxLength: 200)
            let store = deps.libraryStore()
            guard let item = try findItem(id: itemId, in: store) else { throw MCPToolError.notFound("Library title not found.") }
            let sources = try store.titleSources(itemID: item.id)
            let source: StoredMediaItem
            if let sourceId {
                guard let match = sources.first(where: { $0.providerID == sourceId || $0.providerName == sourceId }) else {
                    throw MCPToolError.notFound("This title has no source from that provider. library_get_title lists its sources.")
                }
                source = match
            } else {
                source = item
            }
            guard source.mediaType != "Download" else {
                throw MCPToolError.invalidArguments("Downloaded files play from Downloads in CloudStream.")
            }
            let details = try await deps.details(source.providerKey, source.providerURL, false)
            if let withdrawn = authorityLostWhileLooking(def, context: context) { return withdrawn }
            guard details.type != "Download", details.localDownloadID == nil else {
                throw MCPToolError.invalidArguments("The provider returned an unsupported title type.")
            }
            let progress = try store.episodeProgress(itemID: source.id, episodes: details.episodes)
            let episode: EpisodeDto?
            let savedPosition: Double?
            if let episodeNumber {
                let match = try matchEpisode(in: details, season: season, episode: episodeNumber, audio: source.lastAudio)
                episode = match
                savedPosition = resumePoint(progress[match.data])
            } else if details.episodes.isEmpty {
                episode = nil
                let film = progress[EpisodeProgress.moviePlaybackData]
                savedPosition = film == nil ? titleResumePoint(source) : resumePoint(film)
            } else {
                let sequence = PlaybackSequence(episodes: details.episodes, edition: details.isAnime ? source.lastAudio : nil)
                let pick = NextEpisodeResolver.pick(episodes: sequence.episodes, progress: progress,
                    lastEpisodeData: EpisodeHistory.Index(details.episodes).data(of: source.lastEpisodeData, season: source.lastSeason,
                                                                                episode: source.lastEpisode, audio: source.lastAudio))
                if pick?.resumeAt == nil,
                   let last = try? LibraryStore.resumeEpisode(in: details, data: source.lastEpisodeData, season: source.lastSeason,
                                                              episode: source.lastEpisode, audio: source.lastAudio),
                   progress[last.data] == nil {
                    // Older libraries know only where the title was left, not each episode.
                    episode = last
                    savedPosition = titleResumePoint(source)
                } else {
                    episode = pick?.episode
                    savedPosition = pick?.resumeAt
                }
            }
            let resumeAt = position ?? savedPosition
            let what = (episode.map { "\(episodeLabel($0)) of " } ?? "") + quoted(source)
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: "Open the player?",
                detail: "Play \(what)\(resumeAt.map { " from \(WatchProgressPolicy.timestamp($0))" } ?? " from the start"). Whatever is playing now stops."
            ) { return preview }
            try deps.openPlayer(details, episode, resumeAt)
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "itemId": .string(item.id),
                "title": .string(details.name),
                "season": .optionalInt(episode?.season),
                "episode": .optionalInt(episode?.episode),
                "positionSeconds": .optionalDouble(resumeAt),
                "message": .string("The player is opening; check player_status for playback."),
            ])))

        case "gallery_update_still":
            let stillId = try requiredString("stillId", in: args)
            let boardId = try optionalString("boardId", in: args, maxLength: 200)
            let tags = try optionalTags(in: args)
            let note = try optionalString("note", in: args, maxLength: GalleryPolicy.maxNoteLength, trim: false)
            guard boardId != nil || tags != nil || note != nil else {
                throw MCPToolError.invalidArguments("Give boardId, tags or note.")
            }
            let store = deps.libraryStore()
            guard let still = try store.galleryStill(id: stillId) else { throw MCPToolError.notFound("Gallery still not found.") }
            let board = try boardId.map { id -> GalleryBoardSummary in
                guard let board = try store.galleryBoard(id: id) else { throw MCPToolError.notFound("Gallery board not found.") }
                return board
            }
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: "Update a gallery still?",
                detail: stillChanges(title: still.title, board: board, tags: tags, note: note)
            ) { return preview }
            let snapshot = try recoverySnapshot(def, deps: deps)
            let updated = try applyStillChanges(stillId: stillId, board: board, tags: tags, note: note, in: store)
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "still": serializeStill(updated, boardIds: try store.galleryBoardIDs(containingStill: stillId), in: store),
                "recoverySnapshot": .bool(snapshot),
            ])))

        case "gallery_capture_frame":
            let boardId = try optionalString("boardId", in: args, maxLength: 200)
            let tags = try optionalTags(in: args)
            let note = try optionalString("note", in: args, maxLength: GalleryPolicy.maxNoteLength, trim: false)
            let store = deps.libraryStore()
            let board = try boardId.map { id -> GalleryBoardSummary in
                guard let board = try store.galleryBoard(id: id) else { throw MCPToolError.notFound("Gallery board not found.") }
                return board
            }
            let status = deps.playerStatus().objectValue ?? [:]
            guard let title = status["title"]?.stringValue else {
                throw MCPToolError.unavailable("No player is open. Open one with player_open first.")
            }
            let at = status["elapsedSeconds"]?.doubleValue.map { " at \(WatchProgressPolicy.timestamp($0))" } ?? ""
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: "Save the current frame?",
                detail: "Save the frame of \(MCPConfirmationRequest.quoted(title))\(at) to the Gallery"
                    + (board.map { " on the board \(MCPConfirmationRequest.quoted($0.name))" } ?? "") + "."
            ) { return preview }
            let snapshot = try recoverySnapshot(def, deps: deps)
            let captured = try await deps.captureFrame()
            guard context.stillAuthorized() else {
                return denial(def, tier: .reversibleWrite, reason: "authorization_changed",
                              message: "The frame was saved, but its board, tags and note were not: CloudStream locked, or its MCP access changed, meanwhile.")
            }
            let still = try applyStillChanges(stillId: captured.id, board: board, tags: tags, note: note, in: store)
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "stillId": .string(still.id),
                "still": serializeStill(still, boardIds: try store.galleryBoardIDs(containingStill: still.id), in: store),
                "recoverySnapshot": .bool(snapshot),
            ])))

        case "player_control":
            let action = try requiredString("action", in: args)
            guard MCPToolCatalog.playerActions.contains(action) else {
                throw MCPToolError.invalidArguments("action must be one of: \(MCPToolCatalog.playerActions.joined(separator: ", ")).")
            }
            let seconds = args["seconds"]?.doubleValue
            if let seconds, !seconds.isFinite || abs(seconds) > 86_400 {
                throw MCPToolError.invalidArguments("seconds must be a finite number within a day.")
            }
            if action == "seek_by" && seconds == nil {
                throw MCPToolError.invalidArguments("seconds is required for seek_by.")
            }
            if action == "seek_to" && (seconds ?? -1) < 0 {
                throw MCPToolError.invalidArguments("non-negative seconds is required for seek_to.")
            }
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: "Control playback?",
                detail: "Run the player action \(action)\(seconds.map { " (\($0) seconds)" } ?? "").",
                origin: .system
            ) { return preview }
            let message = try deps.playerControl(action, seconds)
            return ok(def, MCPToolCallResponse.envelope(origin: .system, data: .object([
                "action": .string(action),
                "message": .string(message),
            ])))

        // --- Tier 3: high-trust actions, always confirmed in the app ---
        case "repo_add":
            let repoUrl = try requiredRepositoryURL(in: args)
            if let existing = try? await deps.repos().first(where: { $0.url == repoUrl }) {
                throw MCPToolError.invalidArguments("This repository is already added as \(existing.name); use repo_sync to refresh it.")
            }
            if let denied = await requireTier3(
                def: def, context: context,
                title: "Add a repository?",
                detail: "Add and download the catalog of:\n\(repoUrl)",
                warning: "Repositories supply third-party extension code. Add only ones you trust."
            ) { return denied }
            let repo = try await deps.syncRepo(repoUrl, false)
            await deps.refreshExtensions()
            return ok(def, MCPToolCallResponse.envelope(origin: .catalog, data: .object([
                "name": .string(repo.name),
                "url": .string(repo.url),
                "tier": .string(repo.tier),
                "status": .string(repo.status),
                "consentRequired": .bool(repo.consentRequired),
                "pluginCount": .int(repo.pluginCount),
            ])))

        case "repo_consent":
            let repo = try await findRepository(try requiredString("repoUrl", in: args), deps: deps)
            guard let allow = args["allow"]?.boolValue else {
                throw MCPToolError.invalidArguments("allow boolean is required.")
            }
            if let denied = await requireTier3(
                def: def, context: context,
                title: allow ? "Allow installs from \(MCPConfirmationRequest.quoted(repo.name, limit: 60))?" : "Stop installs from \(MCPConfirmationRequest.quoted(repo.name, limit: 60))?",
                detail: "Repository: \(repo.url)\nTrust: \(repo.tier)\(repo.keyFingerprint.map { "\nSigning key: \($0)" } ?? "")",
                warning: allow ? "Extensions from this repository run third-party code. Allow only repositories you trust." : nil
            ) { return denied }
            let updated = try await deps.setRepoConsent(repo.url, allow)
            await deps.refreshExtensions()
            return ok(def, MCPToolCallResponse.envelope(origin: .catalog, data: .object([
                "url": .string(updated.url),
                "consented": .bool(updated.consented),
            ])))

        case "repo_remove":
            let repo = try await findRepository(try requiredString("repoUrl", in: args), deps: deps)
            let deletePlugins = try optionalBool("deleteDownloadedPlugins", in: args) ?? true
            if let denied = await requireTier3(
                def: def, context: context,
                title: "Remove the repository \(MCPConfirmationRequest.quoted(repo.name, limit: 60))?",
                detail: "Repository: \(repo.url)\nInstalled extensions from it: \(repo.installedCount)",
                warning: deletePlugins && repo.installedCount > 0
                    ? "Its \(repo.installedCount) installed extension(s) and their data will be removed too." : nil
            ) { return denied }
            try await deps.removeRepo(repo.url, deletePlugins)
            await deps.refreshExtensions()
            return ok(def, MCPToolCallResponse.envelope(origin: .catalog, data: .object([
                "url": .string(repo.url),
                "removed": .bool(true),
            ])))

        case "repo_sync":
            let repo = try await findRepository(try requiredString("repoUrl", in: args), deps: deps)
            if let denied = await requireTier3(
                def: def, context: context,
                title: "Sync the repository \(MCPConfirmationRequest.quoted(repo.name, limit: 60))?",
                detail: "Download the catalog again from:\n\(repo.url)",
                warning: "If automatic updates are on, its installed extensions may update too."
            ) { return denied }
            let synced = try await deps.syncRepo(repo.url, false)
            await deps.refreshExtensions()
            return ok(def, MCPToolCallResponse.envelope(origin: .catalog, data: .object([
                "url": .string(synced.url),
                "status": .string(synced.status),
                "pluginCount": .int(synced.pluginCount),
                "error": .optionalString(synced.error),
            ])))

        case "extension_install":
            let repo = try await findRepository(try requiredString("repoUrl", in: args), deps: deps)
            let internalName = try requiredString("internalName", in: args, maxLength: 200)
            let requestedHash = try optionalString("fileHash", in: args, maxLength: 128)
            // The catalog, never the caller, says what is downloaded; the engine checks it again.
            guard let entry = try await deps.repoPlugins(repo.url).first(where: { $0.internalName == internalName }) else {
                throw MCPToolError.notFound("\(repo.name) offers no extension named \(internalName). Use repo_catalog to list them.")
            }
            if entry.installationAllowed == false {
                throw MCPToolError.invalidArguments(entry.installationBlockedReason ?? "Installing from this repository is not allowed yet.")
            }
            if let requestedHash {
                guard let catalogHash = entry.fileHash else {
                    throw MCPToolError.invalidArguments("The catalog gives no hash for this extension, so fileHash can't be checked; leave it out.")
                }
                guard requestedHash.lowercased() == catalogHash.lowercased() else {
                    throw MCPToolError.invalidArguments("The catalog entry changed since fileHash was read; list it again with repo_catalog.")
                }
            }
            let action = entry.isInstalled ? "Update" : "Install"
            if let denied = await requireTier3(
                def: def, context: context,
                title: "\(action) the extension \(MCPConfirmationRequest.quoted(entry.name, limit: 60))?",
                detail: "\(MCPConfirmationRequest.quoted(entry.name)) version \(entry.version) from \(MCPConfirmationRequest.quoted(repo.name))\nRepository: \(repo.url)\nTrust: \(entry.tier ?? repo.tier)",
                warning: "Extensions run third-party code in a sandboxed worker."
            ) { return denied }
            let plugin = try await deps.installPlugin(repo.url, entry.internalName, entry.url, entry.fileHash)
            await deps.refreshExtensions()
            return ok(def, MCPToolCallResponse.envelope(origin: .catalog, data: serializePlugin(plugin)))

        case "extension_uninstall":
            let target = try await findPlugin(try requiredString("installationId", in: args), deps: deps)
            if let denied = await requireTier3(
                def: def, context: context,
                title: "Uninstall the extension \(MCPConfirmationRequest.quoted(target.name, limit: 60))?",
                detail: "Installation: \(target.id)\nProviders: \(target.providers.prefix(10).map { MCPConfirmationRequest.quoted($0, limit: 40) }.joined(separator: ", "))",
                warning: "Its settings and private data will be removed."
            ) { return denied }
            try await deps.uninstallPlugin(target.id)
            await deps.refreshExtensions()
            return ok(def, MCPToolCallResponse.envelope(origin: .catalog, data: .object([
                "installationId": .string(target.id),
                "uninstalled": .bool(true),
            ])))

        case "extension_update":
            let target = try await findPlugin(try requiredString("installationId", in: args), deps: deps)
            if let denied = await requireTier3(
                def: def, context: context,
                title: "Update the extension \(MCPConfirmationRequest.quoted(target.name, limit: 60))?",
                detail: "Installed version: \(target.version)\(target.availableVersion.map { "\nCatalog version: \($0)" } ?? "")\nRepository: \(target.repositoryUrl ?? "none")"
            ) { return denied }
            let plugin = try await deps.updatePlugin(target.id)
            await deps.refreshExtensions()
            return ok(def, MCPToolCallResponse.envelope(origin: .catalog, data: serializePlugin(plugin)))

        case "library_delete":
            let mode = try requiredString("mode", in: args)
            let store = deps.libraryStore()
            switch mode {
            case "remove_items":
                let itemIds = try requiredItemIDs(in: args)
                let names = try titleNames(itemIds, in: store)
                if let denied = await requireTier3(
                    def: def, context: context,
                    title: "Remove \(itemIds.count) title(s) from your library?",
                    detail: "\(names)\n\nThey leave every collection and Favorites. History and notes stay."
                ) { return denied }
                try store.removeFromLibrary(itemIDs: itemIds)
                return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                    "mode": .string(mode),
                    "removedCount": .int(itemIds.count),
                ])))
            case "clear_history":
                if let denied = await requireTier3(
                    def: def, context: context,
                    title: "Erase all watch history?",
                    detail: "Every resume position and watched mark of the active profile will be deleted.",
                    warning: "This can't be undone in CloudStream."
                ) { return denied }
                // A verified copy of the library first, so the history can still be recovered by hand.
                let snapshot = try recoverySnapshot(def, deps: deps)
                try store.clearAllWatchHistory()
                return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                    "mode": .string(mode),
                    "cleared": .bool(true),
                    "recoverySnapshot": .bool(snapshot),
                ])))
            default:
                throw MCPToolError.invalidArguments("mode must be 'remove_items' or 'clear_history'.")
            }

        default:
            return MCPToolCallResponse(
                ok: false,
                tool: def.name,
                tier: def.tier,
                outcome: "unknown_tool",
                payload: .object([:]),
                error: "Unhandled tool: \(def.name)"
            )
        }
    }

    // MARK: - Permission Gates

    /// Tier 2 gate: returns a dry-run preview or a denial when the change must not run, nil to proceed.
    @MainActor
    private static func gateTier2(
        def: MCPToolDefinition,
        args: [String: MCPJSONValue],
        context: MCPToolExecutionContext,
        title: String,
        detail: String,
        warning: String? = nil,
        origin: MCPDataOrigin = .userLibrary
    ) async -> MCPToolCallResponse? {
        // A preview unless the caller asks for the change itself, as every
        // tool description says; auto-approve only skips the prompt after that.
        let dryRun: Bool?
        do {
            dryRun = try optionalBool("dryRun", in: args)
        } catch {
            return MCPToolCallResponse(
                ok: false, tool: def.name, tier: .reversibleWrite, outcome: "invalid_arguments",
                payload: .object([:]), error: "dryRun must be true or false."
            )
        }
        if dryRun ?? true {
            return dryRunAnswer(def, context: context, detail: detail, warning: warning, origin: origin)
        }
        if context.autoApproveTier2 {
            // The call may have waited for the engine since it was let in.
            guard context.stillAuthorized() else {
                return denial(def, tier: .reversibleWrite, reason: "authorization_changed",
                              message: "CloudStream locked, or its MCP access changed, before the change; nothing changed.")
            }
            return nil
        }
        let approved = await context.confirm(
            MCPConfirmationRequest(tool: def.name, tier: .reversibleWrite, title: title, detail: detail, warning: warning)
        )
        guard approved else {
            return denial(def, tier: .reversibleWrite, reason: "user_cancelled", message: "The user declined this change in CloudStream.")
        }
        guard context.stillAuthorized() else {
            return denial(def, tier: .reversibleWrite, reason: "authorization_changed",
                          message: "CloudStream locked, or its MCP access changed, while the confirmation was open; nothing changed.")
        }
        return nil
    }

    /// The answer to a change that was only previewed.
    private static func dryRunAnswer(
        _ def: MCPToolDefinition,
        context: MCPToolExecutionContext,
        detail: String,
        warning: String? = nil,
        origin: MCPDataOrigin
    ) -> MCPToolCallResponse {
        MCPToolCallResponse(
            ok: true,
            tool: def.name,
            tier: .reversibleWrite,
            outcome: "dry_run",
            payload: .object([
                "dryRun": .bool(true),
                // The summary quotes titles and names from providers and the library.
                "untrusted": .bool(origin.isUntrusted),
                "dataOrigin": .string(origin.rawValue),
                "plannedAction": .string(detail),
                "warning": .optionalString(warning),
                "note": .string(context.autoApproveTier2
                    ? "Nothing changed. Call again with dryRun: false to apply."
                    : "Nothing changed. Call again with dryRun: false to ask the user to approve it in CloudStream."),
            ]),
            warnings: warning.map { [$0] } ?? []
        )
    }

    /// Whether CloudStream gave this address out itself, or it is a library title's own.
    @MainActor
    private static func isKnownAddress(_ url: String, addresses: MCPKnownAddresses, in store: LibraryStore) throws -> Bool {
        if addresses.contains(url) { return true }
        return try visibleLibraryItems(in: store).contains { $0.providerURL == url }
    }

    /// Asks before a site sees an address the assistant wrote itself. No
    /// setting skips it: auto-approve is about changes to the library, not
    /// about what leaves it. Nil to go on.
    @MainActor
    private static func confirmUnknownAddress(
        def: MCPToolDefinition,
        provider: String,
        url: String,
        addresses: MCPKnownAddresses,
        context: MCPToolExecutionContext
    ) async -> MCPToolCallResponse? {
        let approved = await context.confirm(MCPConfirmationRequest(
            tool: def.name,
            tier: def.tier,
            title: "Open an address from the assistant?",
            detail: "\(def.name) wants \(MCPConfirmationRequest.quoted(provider)) to open an address that CloudStream didn't give it:\n\(MCPConfirmationRequest.clean(url, keepNewlines: false, limit: 1_000))",
            warning: "The site sees this address. It could carry text from your library or notes."
        ))
        guard approved else {
            return denial(def, tier: def.tier, reason: "user_cancelled", message: "The user declined opening this address in CloudStream.")
        }
        guard context.stillAuthorized() else {
            return denial(def, tier: def.tier, reason: "authorization_changed",
                          message: "CloudStream locked, or its MCP access changed, while the confirmation was open; nothing was opened.")
        }
        addresses.record(url)
        return nil
    }

    /// Tier 3 gate: ALWAYS asks in the app. No argument or setting can skip it.
    @MainActor
    private static func requireTier3(
        def: MCPToolDefinition,
        context: MCPToolExecutionContext,
        title: String,
        detail: String,
        warning: String? = nil
    ) async -> MCPToolCallResponse? {
        let approved = await context.confirm(
            MCPConfirmationRequest(tool: def.name, tier: .highTrust, title: title, detail: detail, warning: warning)
        )
        guard approved else {
            return denial(def, tier: .highTrust, reason: "confirmation_required",
                          message: "The user did not confirm this action in CloudStream; nothing changed.")
        }
        guard context.stillAuthorized() else {
            return denial(def, tier: .highTrust, reason: "authorization_changed",
                          message: "CloudStream locked, or its MCP access changed, while the confirmation was open; nothing changed.")
        }
        return nil
    }

    /// Asked as soon as a provider answered: `store` may be another profile's
    /// library by then, and nothing of it goes to this client.
    @MainActor
    private static func authorityLostWhileLooking(_ def: MCPToolDefinition, context: MCPToolExecutionContext) -> MCPToolCallResponse? {
        guard !context.stillAuthorized() else { return nil }
        return denial(def, tier: def.tier, reason: "authorization_changed",
                      message: "CloudStream locked, or its MCP access changed, before the provider answered; nothing changed.")
    }

    private static func denial(_ def: MCPToolDefinition, tier: MCPToolTier, reason: String, message: String) -> MCPToolCallResponse {
        MCPToolCallResponse(
            ok: false,
            tool: def.name,
            tier: tier,
            outcome: "denied",
            payload: .object(["reason": .string(reason)]),
            error: message
        )
    }

    // MARK: - Helpers

    /// A verified copy of the library before a change; true when one was
    /// written (false for an in-memory library). A failed copy stops the change.
    @MainActor
    private static func recoverySnapshot(_ def: MCPToolDefinition, deps: MCPDependencies) throws -> Bool {
        if let hook = deps.recoverySnapshot { return try hook(def.name) }
        return try deps.libraryStore().createMCPRecoverySnapshot(reason: def.name) != nil
    }

    /// An integer argument within `range`; nil when absent or JSON null.
    private static func optionalInt(_ key: String, in args: [String: MCPJSONValue], range: ClosedRange<Int>) throws -> Int? {
        guard let raw = args[key], raw != .null else { return nil }
        guard let value = raw.intValue, range.contains(value) else {
            throw MCPToolError.invalidArguments("\(key) must be an integer from \(range.lowerBound) to \(range.upperBound).")
        }
        return value
    }

    /// Seconds into a film or episode: finite, 0 or more, within two days.
    private static func optionalSeconds(_ key: String, in args: [String: MCPJSONValue]) throws -> Double? {
        guard let raw = args[key], raw != .null else { return nil }
        guard let value = raw.doubleValue, value.isFinite, (0...172_800).contains(value) else {
            throw MCPToolError.invalidArguments("\(key) must be a number of seconds from 0 to 172800.")
        }
        return value
    }

    /// Gallery tags: nil when absent, an empty array clears them.
    private static func optionalTags(in args: [String: MCPJSONValue]) throws -> [String]? {
        guard let raw = args["tags"], raw != .null else { return nil }
        guard let array = raw.arrayValue, array.count <= MCPLimits.maxTagsPerStill else {
            throw MCPToolError.invalidArguments("tags must be an array of at most \(MCPLimits.maxTagsPerStill) strings.")
        }
        let tags = array.compactMap(\.stringValue)
        guard tags.count == array.count, tags.allSatisfy({ $0.count <= GalleryPolicy.maxTagLength }) else {
            throw MCPToolError.invalidArguments("Each tag must be a string of at most \(GalleryPolicy.maxTagLength) characters.")
        }
        return tags
    }

    /// The installed providers, to tell which titles have lost theirs.
    @MainActor
    private static func identityProviders(_ deps: MCPDependencies) async throws -> [LibraryIdentityMigration.Provider] {
        try await deps.allProviders().map { LibraryIdentityMigration.Provider(id: $0.providerId ?? $0.name, name: $0.name) }
    }

    /// Where a partly watched episode or film goes on; nil starts it over.
    private static func resumePoint(_ progress: EpisodeProgressSnapshot?) -> Double? {
        progress.flatMap { $0.isResumable ? $0.positionSeconds : nil }
    }

    /// The title's own saved position, for titles without per-episode history; nil once it was finished.
    private static func titleResumePoint(_ item: StoredMediaItem) -> Double? {
        guard item.progressSeconds > 5,
              !WatchProgressPolicy.isWatched(position: item.progressSeconds, duration: item.totalDurationSeconds) else { return nil }
        return item.progressSeconds
    }

    /// The provider's episode with this number (and season, when given),
    /// preferring the edition last played.
    private static func matchEpisode(in details: DetailsDto, season: Int?, episode: Int, audio: String?) throws -> EpisodeDto {
        let candidates = details.episodes.filter { $0.episode == episode && (season == nil || $0.season == season) }
        guard !candidates.isEmpty else {
            throw MCPToolError.notFound("The provider lists no \(season.map { "season \($0) " } ?? "")episode \(episode) for this title.")
        }
        if season == nil, Set(candidates.map(\.season)).count > 1 {
            throw MCPToolError.invalidArguments("Episode \(episode) is in more than one season; give its season.")
        }
        if let audio, let edition = candidates.first(where: { $0.audio == audio }) { return edition }
        return candidates[0]
    }

    private static func episodeLabel(_ episode: EpisodeDto) -> String {
        let number = episode.episode.map { "E\($0)" } ?? "an episode"
        return episode.season.map { "S\($0) · \(number)" } ?? number
    }

    private static func scenePlace(season: Int?, episode: Int?, timestamp: Double?) -> String {
        var parts: [String] = []
        if let episode { parts.append(season.map { "S\($0) · E\(episode)" } ?? "E\(episode)") }
        if let timestamp { parts.append(WatchProgressPolicy.timestamp(timestamp)) }
        return parts.joined(separator: " at ")
    }

    /// Library titles with the same normalised title, kind and year as `details`.
    @MainActor
    private static func sameTitleAndYear(as details: DetailsDto, in store: LibraryStore) throws -> [StoredMediaItem] {
        guard let year = details.year else { return [] }
        let title = LibraryStore.normalizedTitle(details.name)
        let family = LibraryStore.typeFamily(details.type)
        guard !title.isEmpty else { return [] }
        return try visibleLibraryItems(in: store).filter {
            $0.releaseYear == year && LibraryStore.normalizedTitle($0.title) == title
                && LibraryStore.typeFamily($0.mediaType) == family
        }
    }

    /// The name a page would get, or why it can't have it.
    @MainActor
    private static func availablePageName(_ raw: String, excluding pageID: String?, in store: LibraryStore) throws -> String {
        guard let name = LibraryPagePolicy.normalizedName(raw) else {
            throw MCPToolError.invalidArguments("name must not be empty.")
        }
        if try store.pages().contains(where: { $0.id != pageID && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
            throw MCPToolError.invalidArguments("A page named \(MCPConfirmationRequest.quoted(name)) already exists.")
        }
        return name
    }

    private static func stillChanges(title: String, board: GalleryBoardSummary?, tags: [String]?, note: String?) -> String {
        var lines = ["Still of \(MCPConfirmationRequest.quoted(title)):"]
        if let board { lines.append("• add it to the board \(MCPConfirmationRequest.quoted(board.name))") }
        if let tags {
            lines.append(tags.isEmpty ? "• clear its tags"
                : "• set its tags to \(tags.prefix(8).map { MCPConfirmationRequest.quoted($0, limit: 30) }.joined(separator: ", "))\(tags.count > 8 ? " and \(tags.count - 8) more" : "")")
        }
        if let note {
            lines.append(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "• clear its note" : "• set its note (\(note.count) characters)")
        }
        return lines.joined(separator: "\n")
    }

    @MainActor
    private static func applyStillChanges(stillId: String, board: GalleryBoardSummary?, tags: [String]?, note: String?,
                                          in store: LibraryStore) throws -> GalleryStillSummary {
        if let board { try store.setGalleryMembership(stillID: stillId, boardID: board.id, isMember: true) }
        if let tags { try store.setGalleryTags(tags, stillID: stillId) }
        if let note { try store.setGalleryNote(note, stillID: stillId) }
        guard let still = try store.galleryStill(id: stillId) else {
            throw MCPToolError.notFound("The still was removed while the change was made.")
        }
        return still
    }

    @MainActor
    private static func serializeStill(_ still: GalleryStillSummary, boardIds: Set<String>, in store: LibraryStore) -> MCPJSONValue {
        let image = store.stillImageURL(id: still.id)
        let thumbnail = store.stillThumbnailURL(id: still.id)
        let manager = FileManager.default
        return .object([
            "id": .string(still.id),
            "title": .string(still.title),
            "year": .optionalInt(still.year),
            "mediaType": .string(still.mediaType),
            "season": .optionalInt(still.season),
            "episode": .optionalInt(still.episode),
            "pixelWidth": .int(still.pixelWidth),
            "pixelHeight": .int(still.pixelHeight),
            "positionSeconds": .double(still.positionSeconds),
            "capturedAt": .string(ISO8601DateFormatter().string(from: still.capturedAt)),
            "tags": .array(still.tags.map(MCPJSONValue.string)),
            "note": still.note.isEmpty ? .null : .string(still.note),
            "palette": .array(still.palette.map(MCPJSONValue.string)),
            "director": still.director.isEmpty ? .null : .string(still.director),
            "cinematographer": still.cinematographer.isEmpty ? .null : .string(still.cinematographer),
            "boardIds": .array(boardIds.sorted().map(MCPJSONValue.string)),
            "filePath": manager.fileExists(atPath: image.path) ? .string(image.path) : .null,
            "thumbnailPath": manager.fileExists(atPath: thumbnail.path) ? .string(thumbnail.path) : .null,
        ])
    }

    private static func serializeSceneNote(_ note: SceneNote) -> MCPJSONValue {
        .object([
            "season": .optionalInt(note.season),
            "episode": .optionalInt(note.episode),
            "timestampSeconds": .optionalDouble(note.timestampSeconds),
            "text": .string(note.text),
            "updatedAt": .string(ISO8601DateFormatter().string(from: note.updatedAt)),
        ])
    }

    /// A failed stage's diagnostics, already redacted by the engine and bounded again here.
    private static func errorDetail(_ item: OperationHealthDto) -> MCPJSONValue {
        func bounded(_ text: String?, _ limit: Int) -> MCPJSONValue {
            guard let text else { return .null }
            let printable = String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) || $0 == "\t" })
            return printable.isEmpty ? .null : .string(String(printable.prefix(limit)))
        }
        let lines = (item.stderrTail ?? []).suffix(MCPLimits.maxErrorDetailLines).map { bounded($0, 300) }.filter { $0 != .null }
        return .object([
            "cause": bounded(item.cause, 240),
            "message": bounded(item.detail, 300),
            "retryable": .optionalBool(item.retryable),
            "remoteStatus": .optionalInt(item.remoteStatus),
            "stderrTail": .array(lines),
        ])
    }

    private static func ok(
        _ def: MCPToolDefinition,
        _ payload: MCPJSONValue,
        warnings: [String] = []
    ) -> MCPToolCallResponse {
        MCPToolCallResponse(ok: true, tool: def.name, tier: def.tier, outcome: "ok", payload: payload, warnings: warnings)
    }

    /// A title for a prompt: its name in quotes and its provider.
    private static func quoted(_ item: StoredMediaItem) -> String {
        "\(MCPConfirmationRequest.quoted(item.title)) (\(MCPConfirmationRequest.clean(item.providerName, keepNewlines: false, limit: 40)))"
    }

    /// The title again after a prompt: it may have been merged, moved or removed while the prompt was open.
    @MainActor
    private static func refetch(_ item: StoredMediaItem, in store: LibraryStore) throws -> StoredMediaItem {
        guard let current = try store.item(id: item.id) else {
            throw MCPToolError.notFound("The title changed or was removed while the confirmation was open; nothing changed.")
        }
        return current
    }

    /// Nil when absent or JSON null; an error for any other type.
    private static func optionalBool(_ key: String, in args: [String: MCPJSONValue]) throws -> Bool? {
        guard let raw = args[key], raw != .null else { return nil }
        guard let value = raw.boolValue else { throw MCPToolError.invalidArguments("\(key) must be true or false.") }
        return value
    }

    private static func requiredString(
        _ key: String,
        in args: [String: MCPJSONValue],
        maxLength: Int = 1_024
    ) throws -> String {
        guard let value = try optionalString(key, in: args, maxLength: maxLength), !value.isEmpty else {
            throw MCPToolError.invalidArguments("Missing required string argument: \(key)")
        }
        return value
    }

    /// Nil when absent or JSON null; an error when present with another type or too long.
    private static func optionalString(
        _ key: String,
        in args: [String: MCPJSONValue],
        maxLength: Int,
        trim: Bool = true
    ) throws -> String? {
        guard let raw = args[key], raw != .null else { return nil }
        guard let string = raw.stringValue else {
            throw MCPToolError.invalidArguments("\(key) must be a string.")
        }
        let value = trim ? string.trimmingCharacters(in: .whitespacesAndNewlines) : string
        guard value.count <= maxLength, value.utf8.count <= MCPLimits.maxStringArgumentBytes else {
            throw MCPToolError.invalidArguments("\(key) is longer than \(maxLength) characters.")
        }
        return value
    }

    private static func optionalStringArray(_ key: String, in args: [String: MCPJSONValue], maxCount: Int) throws -> [String]? {
        guard let raw = args[key], raw != .null else { return nil }
        guard let array = raw.arrayValue else {
            throw MCPToolError.invalidArguments("\(key) must be an array of strings.")
        }
        let strings = array.compactMap(\.stringValue).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard strings.count == array.count else {
            throw MCPToolError.invalidArguments("\(key) must contain only non-empty strings.")
        }
        guard strings.count <= maxCount, strings.allSatisfy({ $0.utf8.count <= 1_024 }) else {
            throw MCPToolError.invalidArguments("\(key) may hold at most \(maxCount) entries.")
        }
        return strings.isEmpty ? nil : strings
    }

    private static func boundedLimit(_ args: [String: MCPJSONValue], defaultValue: Int, maximum: Int) throws -> Int {
        guard let raw = args["limit"], raw != .null else { return defaultValue }
        guard let value = raw.intValue else { throw MCPToolError.invalidArguments("limit must be a whole number.") }
        return min(maximum, max(1, value))
    }

    /// `itemIds` without duplicates, at most `MCPLimits.maxItemIDsPerCall`.
    private static func requiredItemIDs(in args: [String: MCPJSONValue]) throws -> [String] {
        guard let ids = try optionalStringArray("itemIds", in: args, maxCount: MCPLimits.maxItemIDsPerCall), !ids.isEmpty else {
            throw MCPToolError.invalidArguments("itemIds must be a non-empty array of at most \(MCPLimits.maxItemIDsPerCall) IDs.")
        }
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    /// The URL the engine will store: normalised like the Add Repository field, https only, no credentials.
    private static func requiredRepositoryURL(in args: [String: MCPJSONValue]) throws -> String {
        let raw = try requiredString("repoUrl", in: args, maxLength: 2_048)
        let normalized = DaemonClient.normalizeRepoUrl(raw)
        // The prompt shows this address and `syncRepo` normalises it once more,
        // so it has to stay the same and hold nothing that reads as a link.
        let markup = CharacterSet(charactersIn: "[]()<>\"'").union(.whitespacesAndNewlines)
        guard DaemonClient.normalizeRepoUrl(normalized) == normalized,
              normalized.rangeOfCharacter(from: markup) == nil,
              normalized.components(separatedBy: "://").count == 2,
              let components = URLComponents(string: normalized),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else {
            throw MCPToolError.invalidArguments("repoUrl must be an https repository URL.")
        }
        return normalized
    }

    /// Names for a confirmation prompt; every ID must exist so the prompt never shows a guess.
    @MainActor
    private static func titleNames(_ ids: [String], in store: LibraryStore) throws -> String {
        var names: [String] = []
        for id in ids {
            guard let item = try store.item(id: id) else {
                throw MCPToolError.notFound("No library title has the itemId \(String(id.prefix(80))).")
            }
            names.append("• \(quoted(item))")
        }
        let shown = names.prefix(12).joined(separator: "\n")
        return names.count > 12 ? shown + "\n… and \(names.count - 12) more" : shown
    }

    private static func findRepository(_ rawURL: String, deps: MCPDependencies) async throws -> RepositoryDto {
        let repos = try await deps.repos()
        let normalized = DaemonClient.normalizeRepoUrl(rawURL)
        guard let repo = repos.first(where: { $0.url == rawURL }) ?? repos.first(where: { $0.url == normalized }) else {
            throw MCPToolError.notFound("No added repository has this URL. Use repos_list to see them.")
        }
        return repo
    }

    private static func findPlugin(_ installationId: String, deps: MCPDependencies) async throws -> PluginDto {
        guard let plugin = try await deps.plugins().first(where: { $0.id == installationId }) else {
            throw MCPToolError.notFound("No installed extension has this installationId. Use extensions_list to see them.")
        }
        return plugin
    }

    private static func parseWatchType(_ raw: String) -> WatchType? {
        switch raw.lowercased() {
        case "watching": return .watching
        case "plan_to_watch", "plantowatch": return .planToWatch
        case "completed": return .completed
        case "on_hold", "onhold": return .onHold
        case "dropped": return .dropped
        default: return nil
        }
    }

    private static func watchTypeWire(_ type: WatchType?) -> String {
        switch type {
        case .watching: return "watching"
        case .planToWatch: return "plan_to_watch"
        case .completed: return "completed"
        case .onHold: return "on_hold"
        case .dropped: return "dropped"
        case nil: return "none"
        }
    }

    @MainActor
    private static func visibleLibraryItems(in store: LibraryStore) throws -> [StoredMediaItem] {
        var seen = Set<String>()
        var items: [StoredMediaItem] = []
        for item in try store.allEntries() + store.favorites where seen.insert(item.id).inserted {
            items.append(item)
        }
        return items
    }

    /// Any title the profile knows, history-only ones and legacy IDs included.
    @MainActor
    private static func findItem(id: String, in store: LibraryStore) throws -> StoredMediaItem? {
        try store.item(id: id)
    }

    private static func detailsDto(for item: StoredMediaItem) -> DetailsDto {
        DetailsDto(
            provider: item.providerName,
            providerId: item.providerID,
            url: item.providerURL,
            name: item.title,
            type: item.mediaType,
            posterUrl: item.posterURL,
            backgroundPosterUrl: item.bannerURL,
            logoUrl: nil,
            plot: nil,
            year: item.releaseYear,
            durationMinutes: item.runtimeMinutes,
            score: nil,
            tags: [],
            actors: [],
            contentRating: nil,
            comingSoon: false,
            episodes: [],
            movieData: nil,
            localDownloadID: item.downloadRecordID
        )
    }

    private static func serializeItemSummary(_ item: StoredMediaItem) -> MCPJSONValue {
        .object([
            "id": .string(item.id),
            "title": .string(item.title),
            "providerName": .string(item.providerName),
            "providerId": .optionalString(item.providerID),
            "mediaType": .string(item.mediaType),
            "year": .optionalInt(item.releaseYear),
            "watchType": .string(watchTypeWire(item.watchType)),
            "isFavorite": .bool(item.isFavorite),
            "userRating": .int(item.userRating),
            "progressSeconds": .double(item.progressSeconds),
            "totalDurationSeconds": .double(item.totalDurationSeconds),
        ])
    }

    private static func itemDetailObject(_ item: StoredMediaItem) -> [String: MCPJSONValue] {
        [
            "id": .string(item.id),
            "title": .string(item.title),
            "providerName": .string(item.providerName),
            "providerId": .optionalString(item.providerID),
            "providerUrl": .string(item.providerURL),
            "mediaType": .string(item.mediaType),
            "year": .optionalInt(item.releaseYear),
            "runtimeMinutes": .optionalInt(item.runtimeMinutes),
            "watchType": .string(watchTypeWire(item.watchType)),
            "isFavorite": .bool(item.isFavorite),
            "userRating": .int(item.userRating),
            "userNote": .optionalString(item.userNote),
            "lastSeason": .optionalInt(item.lastSeason),
            "lastEpisode": .optionalInt(item.lastEpisode),
            "progressSeconds": .double(item.progressSeconds),
            "totalDurationSeconds": .double(item.totalDurationSeconds),
            "knownEpisodeCount": .int(item.knownEpisodeCount),
            "newEpisodeCount": .int(item.newEpisodeCount),
        ]
    }

    private static func serializePage(_ page: LibraryPageSummary) -> MCPJSONValue {
        .object([
            "id": .string(page.id),
            "name": .string(page.name),
            "description": page.pageDescription.isEmpty ? .null : .string(page.pageDescription),
            "titleCount": .int(page.titleCount),
            "episodeCount": .int(page.episodeCount),
        ])
    }

    private static func serializePlugin(_ plugin: PluginDto) -> MCPJSONValue {
        .object([
            "id": .string(plugin.id),
            "name": .string(plugin.name),
            "internalName": .string(plugin.internalName),
            "version": .int(plugin.version),
            "enabled": .bool(plugin.enabled),
            "state": .string(plugin.runState),
            "tier": .optionalString(plugin.tier),
            "repositoryUrl": .optionalString(plugin.repositoryUrl),
            "providers": .array(plugin.providers.map(MCPJSONValue.string)),
            "providerIds": .array((plugin.providerIds ?? []).map(MCPJSONValue.string)),
            "updateAvailable": .optionalBool(plugin.updateAvailable),
            "updateError": .optionalString(plugin.updateError),
            "process": .optionalString(plugin.process),
            "lastError": .optionalString(plugin.lastError),
            "compatibility": plugin.compatibility.map { compat in
                .object([
                    "profile": .string(compat.profile),
                    "current": .bool(compat.current),
                    "coreMissingCount": .int(compat.coreCode.count),
                    "otherMissingCount": .int(compat.otherCode.count),
                ])
            } ?? .null,
        ])
    }
}
