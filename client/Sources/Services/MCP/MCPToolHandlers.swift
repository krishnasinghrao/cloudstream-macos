import Foundation

struct MCPToolExecutionContext: Sendable {
    let autoApproveTier2: Bool
    let confirm: @MainActor @Sendable (MCPConfirmationRequest) async -> Bool
    /// Checked after a prompt: false when the app locked, the token changed or MCP was turned off meanwhile.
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
    let allProviders: @Sendable () async throws -> [ProviderInfoDto]
    let repos: @Sendable () async throws -> [RepositoryDto]
    let repoPlugins: @Sendable (_ repoUrl: String) async throws -> [RepoPluginDto]
    let plugins: @Sendable () async throws -> [PluginDto]
    let health: @Sendable () async throws -> HealthDto
    let workerLimits: @Sendable () async throws -> WorkerLimitsDto
    let preflightExtension: @Sendable (_ path: String) async throws -> ExtensionPreflightDto
    let search: @Sendable (_ query: String, _ providers: [String]?, _ limit: Int) async throws -> [SearchResultDto]
    let details: @Sendable (_ provider: String, _ url: String, _ refresh: Bool) async throws -> DetailsDto
    let setPluginEnabled: @Sendable (_ installationId: String, _ enabled: Bool) async throws -> PluginDto
    let syncRepo: @Sendable (_ repoUrl: String, _ installAll: Bool) async throws -> RepositoryDto
    let setRepoConsent: @Sendable (_ repoUrl: String, _ allow: Bool) async throws -> RepositoryDto
    let removeRepo: @Sendable (_ repoUrl: String, _ deleteDownloadedPlugins: Bool) async throws -> Void
    let installPlugin: @Sendable (_ repoUrl: String, _ internalName: String, _ pluginUrl: String, _ fileHash: String?) async throws -> PluginDto
    let uninstallPlugin: @Sendable (_ installationId: String) async throws -> Void
    let updatePlugin: @Sendable (_ installationId: String) async throws -> PluginDto
    let refreshExtensions: @MainActor @Sendable () async -> Void
    let playerStatus: @MainActor @Sendable () -> MCPJSONValue
    let playerControl: @MainActor @Sendable (_ action: String, _ seconds: Double?) throws -> String

    static func live() -> MCPDependencies {
        MCPDependencies(
            libraryStore: { LibraryStore.shared },
            allProviders: { try await DaemonClient.shared.allProviders() },
            repos: { try await DaemonClient.shared.repos() },
            repoPlugins: { try await DaemonClient.shared.repoPlugins($0) },
            plugins: { try await DaemonClient.shared.plugins() },
            health: { try await DaemonClient.shared.connectAndVerify() },
            workerLimits: { try await DaemonClient.shared.workerLimits() },
            preflightExtension: { try await DaemonClient.shared.preflightExtension(path: $0) },
            search: { query, providers, limit in
                var results: [SearchResultDto] = []
                for try await event in DaemonClient.shared.searchStream(query, plugins: providers) {
                    if event.type == "provider_result" {
                        results.append(contentsOf: event.results)
                        if results.count >= limit { break }
                    }
                }
                return Array(results.prefix(limit))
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
                    player.playNextEpisode()
                    return "Switched to next episode."
                case "previous_episode":
                    player.playPreviousEpisode()
                    return "Switched to previous episode."
                case "close":
                    player.close()
                    return "Closed player."
                default:
                    throw MCPToolError.invalidArguments("Unsupported player action: \(action)")
                }
            }
        )
    }
}

enum MCPToolError: LocalizedError, Sendable {
    case invalidArguments(String)
    case notFound(String)

    var errorDescription: String? {
        switch self {
        case .invalidArguments(let message): return message
        case .notFound(let message): return message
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
                return try await execute(def: def, args: args, deps: dependencies, context: context)
            } catch {
                var outcome = "error"
                if let toolError = error as? MCPToolError {
                    switch toolError {
                    case .invalidArguments: outcome = "invalid_arguments"
                    case .notFound: outcome = "not_found"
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
            let providers = (try? await deps.allProviders())?.map {
                LibraryIdentityMigration.Provider(id: $0.providerId ?? $0.name, name: $0.name)
            } ?? []
            let unresolvedCount = (try? store.unresolvedGroups(providers: providers).count) ?? 0
            let data: MCPJSONValue = .object([
                "watching": .int(counts.watching),
                "planToWatch": .int(counts.planToWatch),
                "completed": .int(counts.completed),
                "onHold": .int(counts.onHold),
                "dropped": .int(counts.dropped),
                "favorites": .int(counts.favorites),
                "pages": .int(pagesCount),
                "unresolvedGroups": .int(unresolvedCount),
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
            let favoriteOnly = args["favoriteOnly"]?.boolValue ?? false
            let limit = boundedLimit(args, defaultValue: 50, maximum: 200)
            let filtered = try visibleLibraryItems(in: store).filter { item in
                if favoriteOnly && !item.isFavorite { return false }
                if let filterType, item.watchType != filterType { return false }
                if !query.isEmpty {
                    let haystack = [item.title, item.providerName, item.userNote ?? ""]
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

        case "library_get_title":
            let itemId = try requiredString("itemId", in: args)
            let store = deps.libraryStore()
            guard let item = try findItem(id: itemId, in: store) else {
                throw MCPToolError.notFound("No library title has this itemId.")
            }
            let sources = try store.titleSources(itemID: item.id)
            var obj = itemDetailObject(item)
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
            let limit = boundedLimit(args, defaultValue: 50, maximum: 200)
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
                    "entries": .array(entries.map { entry in
                        .object([
                            "id": .string(entry.id),
                            "itemId": .string(entry.itemID),
                            "title": .string(entry.title),
                            "providerName": .string(entry.providerName),
                            "mediaType": .string(entry.mediaType),
                            "isEpisode": .bool(entry.isEpisode),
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
            let providers = (try? await deps.allProviders())?.map {
                LibraryIdentityMigration.Provider(id: $0.providerId ?? $0.name, name: $0.name)
            } ?? []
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
            let items = try visibleLibraryItems(in: store)
            var strongBuckets: [String: [StoredMediaItem]] = [:]
            var softBuckets: [String: [StoredMediaItem]] = [:]
            for item in items where item.mediaType != "Download" {
                if let strong = LibraryStore.strongMatchKey(item) {
                    strongBuckets[strong, default: []].append(item)
                }
                let normalized = item.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let softKey = "\(item.mediaType.lowercased())::\(normalized)"
                softBuckets[softKey, default: []].append(item)
            }
            var groups: [MCPJSONValue] = []
            var coveredIDs = Set<String>()
            for (_, bucket) in strongBuckets where bucket.count > 1 {
                bucket.forEach { coveredIDs.insert($0.id) }
                groups.append(.object([
                    "matchConfidence": .string("strong_with_year"),
                    "items": .array(bucket.map(serializeItemSummary)),
                ]))
            }
            for (_, bucket) in softBuckets where bucket.count > 1 {
                let uncovered = bucket.filter { !coveredIDs.contains($0.id) }
                if uncovered.count > 1 {
                    groups.append(.object([
                        "matchConfidence": .string("title_and_type"),
                        "items": .array(uncovered.map(serializeItemSummary)),
                    ]))
                }
            }
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "groupCount": .int(groups.count),
                "groups": .array(groups),
            ])))

        case "gallery_list":
            let store = deps.libraryStore()
            let counts = try store.galleryCounts()
            let boards = try store.galleryBoardTree()
            let limit = boundedLimit(args, defaultValue: 50, maximum: 200)
            let scope: GalleryScope
            if let boardId = args["boardId"]?.stringValue, !boardId.isEmpty {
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
                "stills": .array(stills.prefix(limit).map { still in
                    .object([
                        "id": .string(still.id),
                        "title": .string(still.title),
                        "year": .optionalInt(still.year),
                        "mediaType": .string(still.mediaType),
                        "pixelWidth": .int(still.pixelWidth),
                        "pixelHeight": .int(still.pixelHeight),
                        "positionSeconds": .double(still.positionSeconds),
                        "tags": .array(still.tags.map(MCPJSONValue.string)),
                    ])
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
            return ok(def, MCPToolCallResponse.envelope(origin: .system, data: data))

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
            let limit = boundedLimit(args, defaultValue: 25, maximum: 100)
            let results = try await deps.search(query, providers, limit)
            let data: MCPJSONValue = .object([
                "count": .int(results.count),
                "results": .array(results.map { item in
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
            ])
            return ok(def, MCPToolCallResponse.envelope(origin: .provider, data: data))

        case "title_details":
            let provider = try requiredString("provider", in: args, maxLength: 200)
            let url = try requiredString("url", in: args, maxLength: 4_096)
            let refresh = args["refresh"]?.boolValue ?? false
            let details = try await deps.details(provider, url, refresh)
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
            try store.setWatchType(itemIDs: [current.id], watchType: parsedStatus)
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "itemId": .string(item.id),
                "watchType": .string(rawStatus),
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
            if current.isFavorite != favorite {
                try store.toggleFavorite(details: detailsDto(for: current))
            }
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "itemId": .string(item.id),
                "favorite": .bool(favorite),
            ])))

        case "library_update_note":
            let itemId = try requiredString("itemId", in: args)
            let note = try optionalString("note", in: args, maxLength: 4_000, trim: false)
            let store = deps.libraryStore()
            guard let item = try findItem(id: itemId, in: store) else {
                throw MCPToolError.notFound("Library title not found.")
            }
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: "Update personal note?",
                detail: note == nil || note?.isEmpty == true
                    ? "Clear the personal note for \(quoted(item))."
                    : "Replace the personal note for \(quoted(item)) (\(note?.count ?? 0) characters)."
            ) { return preview }
            try store.setUserNote(details: detailsDto(for: try refetch(item, in: store)), note: note)
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "itemId": .string(item.id),
                "hasNote": .bool(!(note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)),
            ])))

        case "library_page_add":
            let pageId = try requiredString("pageId", in: args)
            let itemId = try requiredString("itemId", in: args)
            let store = deps.libraryStore()
            guard let page = try store.page(id: pageId) else { throw MCPToolError.notFound("Library page not found.") }
            guard let item = try findItem(id: itemId, in: store) else { throw MCPToolError.notFound("Library title not found.") }
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: "Add title to page?",
                detail: "Add \(quoted(item)) to the page \(MCPConfirmationRequest.quoted(page.name))."
            ) { return preview }
            guard try store.page(id: pageId) != nil else { throw MCPToolError.notFound("Library page not found.") }
            try store.setPageMembership(pageID: pageId, details: detailsDto(for: try refetch(item, in: store)), episode: nil, isMember: true)
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "pageId": .string(pageId),
                "itemId": .string(item.id),
                "isMember": .bool(true),
            ])))

        case "library_page_remove":
            let pageId = try requiredString("pageId", in: args)
            let itemId = try requiredString("itemId", in: args)
            let store = deps.libraryStore()
            guard let page = try store.page(id: pageId) else { throw MCPToolError.notFound("Library page not found.") }
            guard let item = try findItem(id: itemId, in: store) else { throw MCPToolError.notFound("Library title not found.") }
            if let preview = await gateTier2(
                def: def, args: args, context: context,
                title: "Remove title from page?",
                detail: "Remove \(quoted(item)) from the page \(MCPConfirmationRequest.quoted(page.name))."
            ) { return preview }
            guard try store.page(id: pageId) != nil else { throw MCPToolError.notFound("Library page not found.") }
            try store.setPageMembership(pageID: pageId, details: detailsDto(for: try refetch(item, in: store)), episode: nil, isMember: false)
            return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                "pageId": .string(pageId),
                "itemId": .string(item.id),
                "isMember": .bool(false),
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
                if let preview = await gateTier2(
                    def: def, args: args, context: context,
                    title: "Merge library titles?",
                    detail: "Merge \(itemIds.count) titles into one:\n\(names)"
                ) { return preview }
                try store.mergeTitles(itemIDs: itemIds)
                return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                    "action": .string("merge"),
                    "mergedCount": .int(itemIds.count),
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
                warning: warnings.first
            ) { return preview }
            let updated = try await deps.setPluginEnabled(installationId, enabled)
            await deps.refreshExtensions()
            return ok(def, MCPToolCallResponse.envelope(origin: .catalog, data: serializePlugin(updated), warnings: warnings), warnings: warnings)

        case "player_status":
            return ok(def, MCPToolCallResponse.envelope(origin: .system, data: deps.playerStatus()))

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
                detail: "Run the player action \(action)\(seconds.map { " (\($0) seconds)" } ?? "")."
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
            let deletePlugins = args["deleteDownloadedPlugins"]?.boolValue ?? true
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
            if let requestedHash, let catalogHash = entry.fileHash,
               requestedHash.lowercased() != catalogHash.lowercased() {
                throw MCPToolError.invalidArguments("The catalog entry changed since fileHash was read; list it again with repo_catalog.")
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
                    warning: "This can't be undone."
                ) { return denied }
                try store.clearAllWatchHistory()
                return ok(def, MCPToolCallResponse.envelope(origin: .userLibrary, data: .object([
                    "mode": .string(mode),
                    "cleared": .bool(true),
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
        warning: String? = nil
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
            return MCPToolCallResponse(
                ok: true,
                tool: def.name,
                tier: .reversibleWrite,
                outcome: "dry_run",
                payload: .object([
                    "dryRun": .bool(true),
                    "plannedAction": .string(detail),
                    "warning": .optionalString(warning),
                    "note": .string(context.autoApproveTier2
                        ? "Nothing changed. Call again with dryRun: false to apply."
                        : "Nothing changed. Call again with dryRun: false to ask the user to approve it in CloudStream."),
                ]),
                warnings: warning.map { [$0] } ?? []
            )
        }
        if context.autoApproveTier2 {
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

    private static func boundedLimit(_ args: [String: MCPJSONValue], defaultValue: Int, maximum: Int) -> Int {
        min(maximum, max(1, args["limit"]?.intValue ?? defaultValue))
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
        guard normalized.components(separatedBy: "://").count == 2,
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
