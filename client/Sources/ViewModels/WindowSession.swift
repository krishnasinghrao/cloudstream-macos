import SwiftUI

/// Navigation, search and presentation belong to a main window. Engine,
/// playback, downloads and durable data remain application-scoped.
@MainActor
@Observable
final class WindowSession {
    let id = UUID()
    // Navigation
    var selection: AppDestination = .home
    var detailPath: [DetailCoordinate] = []
    /// Kept current by WindowSessionAnchor. In full screen the toolbar stays
    /// visible on a solid background, so artwork starts below it.
    var isFullScreen = false
    /// Kept current by WindowSessionAnchor. The window's tab bar sits under
    /// the toolbar and needs a solid background and named screens.
    var showsTabBar = false

    /// Sidebar/menu navigation: switches destination and unwinds any pushed
    /// details so the new screen starts clean.
    func navigateTo(_ destination: AppDestination) {
        detailPath.removeAll()
        // Going elsewhere (⌘1, the Go menu) closes a still left open.
        openStill = nil
        selectedStills.removeAll()
        stillSelectionAnchor = nil
        if destination != selection {
            libraryFilter = ""
        }
        selection = destination
    }

    /// Searches every installed provider for `query` from the Search screen.
    func search(for query: String) {
        navigateTo(.search)
        searchQuery = query
        commitSearch()
    }

    /// Title filter for the Library collection on screen; driven by the
    /// window's global search field and cleared when leaving the collection.
    var libraryFilter = ""

    var searchQuery = ""
    var searchResults: [SearchResultDto] = []
    var searchProviderErrors: [String: String] = [:]
    var isSearching = false
    var searchError: String?
    /// Confirmed repository-add presentation remains private to its receiving window.
    var pendingRepoAdd: String?
    var showShortcuts = false
    /// Bumped by Go ▸ Search (⌘F): the toolbar search field takes focus,
    /// as ⌘F does in every Mac app, instead of only switching screens.
    var searchFocusRequest = 0
    /// The New Page / Rename Page sheet over this window (ADR-0021).
    var pageEditor: PageEditorRequest?
    /// The page waiting for delete confirmation.
    var pageToDelete: LibraryPageSummary?
    /// The Change Poster sheet over this window (ADR-0025).
    var posterEditor: PosterEditorRequest?
    /// The New Board / Rename Board sheet over this window (ADR-0024).
    var boardEditor: BoardEditorRequest?
    /// The board waiting for delete confirmation.
    var boardToDelete: GalleryBoardSummary?
    /// The still waiting for delete confirmation.
    var stillToDelete: GalleryStillSummary?
    /// Closes every sheet and question over the window. They stay above the
    /// lock screen otherwise, and a later profile would answer them.
    func closePresentations() {
        showShortcuts = false
        pageEditor = nil
        pageToDelete = nil
        posterEditor = nil
        boardEditor = nil
        boardToDelete = nil
        stillToDelete = nil
    }

    /// Saves what the title page on screen holds unsaved (a note being typed).
    @ObservationIgnored private(set) var commitEdits: (@MainActor () -> Void)?
    @ObservationIgnored private var editsOwner: UUID?

    /// - Parameter owner: the page. A page that opens over another takes its
    ///   place before the covered one disappears.
    func holdEdits(of owner: UUID, commit: @escaping @MainActor () -> Void) {
        editsOwner = owner
        commitEdits = commit
    }

    func releaseEdits(of owner: UUID) {
        guard editsOwner == owner else { return }
        editsOwner = nil
        commitEdits = nil
    }

    /// The still shown large over this window.
    var openStill: GalleryStillSummary?
    /// The stills the open one steps through with the arrow keys, in the
    /// order the screen showed them.
    var stillSequence: [String] = []
    /// The board the still was opened from, for Use as Cover.
    var stillBoardID: String?
    /// The open still fills the screen in its own window
    /// (`StillPresentationController`), so the window shows the gallery.
    var stillPresented = false

    /// Stills chosen in the gallery with ⌘-click or ⇧-click, for Export and
    /// Add to Board. Cleared when the window goes to another screen.
    var selectedStills: Set<String> = []
    /// Where a ⇧-click range starts.
    var stillSelectionAnchor: String?

    /// ⌘-click: adds or removes one still.
    func toggleStillSelection(_ id: String) {
        if selectedStills.remove(id) == nil { selectedStills.insert(id) }
        stillSelectionAnchor = id
    }

    /// ⇧-click: selects every still between the last one clicked and `id`,
    /// in the order the screen shows them.
    func extendStillSelection(to id: String, in sequence: [String]) {
        guard let anchor = stillSelectionAnchor, let from = sequence.firstIndex(of: anchor),
              let to = sequence.firstIndex(of: id) else {
            toggleStillSelection(id)
            return
        }
        selectedStills.formUnion(sequence[min(from, to)...max(from, to)])
    }

    func clearStillSelection() {
        selectedStills.removeAll()
        stillSelectionAnchor = nil
    }

    /// Opens a still large over the window.
    func open(_ still: GalleryStillSummary, in sequence: [String], boardID: String?) {
        stillSequence = sequence
        stillBoardID = boardID
        openStill = still
    }
    @ObservationIgnored private let searchStream: (String) -> AsyncThrowingStream<SearchStreamEventDto, Error>

    /// Returns once the engine can search; throws when it failed.
    @ObservationIgnored private let waitForEngine: @MainActor () async throws -> Void
    /// The search hasn't reached the engine yet, so one that comes or goes doesn't cut it off.
    @ObservationIgnored private var isWaitingForEngine = false

    init(searchStream: @escaping (String) -> AsyncThrowingStream<SearchStreamEventDto, Error> = {
        DaemonClient.shared.searchStream($0, plugins: nil)
    }, waitForEngine: @escaping @MainActor () async throws -> Void = {}) {
        self.searchStream = searchStream
        self.waitForEngine = waitForEngine
    }

    // MARK: - Search

    /// - Parameters:
    ///   - immediate: skip the typing debounce (Return, a picked suggestion).
    ///   - restart: run again even when this query is already being searched
    ///     (Retry). Otherwise Return, or a suggestion whose text was just set,
    ///     no longer throws away a search of the same words in progress and
    ///     starts every provider over.
    func performSearch(immediate: Bool = false, restart: Bool = false) {
        let query = searchQuery.trimmingCharacters(in: .whitespaces)
        if !restart, !query.isEmpty, isSearching, query == runningSearchQuery { return }
        searchTask?.cancel()
        searchFlush?.cancel()
        searchFlush = nil
        searchGeneration &+= 1
        runningSearchQuery = nil
        isWaitingForEngine = false
        guard !query.isEmpty else {
            searchResults = []
            isSearching = false
            searchError = nil
            return
        }

        isSearching = true
        searchError = nil
        let generation = searchGeneration
        if immediate { runningSearchQuery = query }
        searchTask = Task { [weak self] in
            if !immediate {
                try? await Task.sleep(for: .milliseconds(250)) // debounce typing
                guard !Task.isCancelled else { return }
            }
            guard let self, generation == searchGeneration else { return }
            runningSearchQuery = query

            // Progressive NDJSON stream: results appear per provider as each
            // finishes its barrier (Rules.md §4.3). Parallel search across all active providers.
            // A query searched in the last few minutes shows its results at
            // once; the search still runs (the engine answers it from its own
            // memory) and adds anything new.
            let remembered = RecentSearchResults.shared.results(for: query) ?? []
            searchResults = remembered
            searchProviderErrors = [:]
            searchBuffer = remembered
            var seenIDs = Set(remembered.map(\.id))
            // What this search itself returned. Remembered results it didn't
            // return again (an extension that failed this time, or whose
            // answer changed) leave once it ends.
            var answered = Set<String>()
            lastSearchFlush = ContinuousClock.now
            defer {
                if generation == searchGeneration {
                    runningSearchQuery = nil
                    searchFlush?.cancel()
                    searchFlush = nil
                }
            }

            do {
                isWaitingForEngine = true
                try await waitForEngine()
                guard !Task.isCancelled, generation == searchGeneration else { return }
                isWaitingForEngine = false
                for try await event in searchStream(query) {
                    guard !Task.isCancelled, generation == searchGeneration else { return }
                    switch event.type {
                    case "provider_result":
                        var hasNew = false
                        for result in event.results {
                            answered.insert(result.id)
                            if !seenIDs.contains(result.id) {
                                seenIDs.insert(result.id)
                                searchBuffer.append(result)
                                hasNew = true
                            }
                        }
                        if hasNew { flushSearchResults(generation: generation) }
                    case "provider_error":
                        if let provider = event.provider {
                            searchProviderErrors[provider] = event.error ?? "failed"
                        }
                    case "done":
                        if !remembered.isEmpty { searchBuffer = Self.answeredOnly(searchBuffer, answered: answered) }
                        searchResults = searchBuffer
                        isSearching = false
                        RecentSearchResults.shared.remember(searchBuffer, for: query)
                        return
                    default:
                        break
                    }
                }
                guard !Task.isCancelled, generation == searchGeneration else { return }
                if !remembered.isEmpty { searchBuffer = Self.answeredOnly(searchBuffer, answered: answered) }
                searchResults = searchBuffer
                isSearching = false
                RecentSearchResults.shared.remember(searchBuffer, for: query)
            } catch {
                guard !Task.isCancelled, generation == searchGeneration else { return }
                isWaitingForEngine = false
                // Results that arrived before the failure stay visible next to it.
                searchResults = searchBuffer
                searchError = error.localizedDescription
                isSearching = false
            }
        }
    }

    /// The results a finished search returned itself, in the order shown.
    nonisolated static func answeredOnly(_ results: [SearchResultDto], answered: Set<String>) -> [SearchResultDto] {
        results.filter { answered.contains($0.id) }
    }

    /// Results arriving in a burst are shown together, at most every 50 ms.
    /// The last ones of a burst are shown once that time is up, not held back
    /// until the next provider answers, which could be a slow one much later.
    static let searchFlushInterval: Duration = .milliseconds(50)

    private func flushSearchResults(generation: UInt64) {
        let elapsed = ContinuousClock.now - lastSearchFlush
        if searchResults.isEmpty || elapsed >= Self.searchFlushInterval {
            searchFlush?.cancel()
            searchFlush = nil
            searchResults = searchBuffer
            lastSearchFlush = ContinuousClock.now
            return
        }
        guard searchFlush == nil else { return }
        let wait = Self.searchFlushInterval - elapsed
        searchFlush = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard let self, !Task.isCancelled, generation == searchGeneration else { return }
            searchFlush = nil
            searchResults = searchBuffer
            lastSearchFlush = ContinuousClock.now
        }
    }

    func commitSearch() {
        performSearch(immediate: true)
    }

    /// Searches again from the start, even while the same words are being searched.
    func retrySearch() {
        performSearch(immediate: true, restart: true)
    }

    func clearSearch() {
        searchTask?.cancel()
        searchFlush?.cancel()
        searchFlush = nil
        runningSearchQuery = nil
        isWaitingForEngine = false
        searchGeneration &+= 1
        if !searchQuery.isEmpty {
            searchQuery = ""
        }
        searchResults = []
        isSearching = false
        searchError = nil
        searchProviderErrors = [:]
    }

    /// The words of the search started or about to start at once; nil while
    /// only a debounced search waits.
    @ObservationIgnored private var runningSearchQuery: String?
    /// Every result of the running search so far, in arrival order.
    @ObservationIgnored private var searchBuffer: [SearchResultDto] = []
    @ObservationIgnored private var lastSearchFlush = ContinuousClock.now
    @ObservationIgnored private var searchFlush: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    private var searchGeneration: UInt64 = 0

    // MARK: - Details navigation

    /// Pushes a details coordinate; the destination view loads the DTO.
    func openDetails(_ result: SearchResultDto) {
        detailPath.append(.result(result))
    }

    func openLibraryItem(id: String, provider: String, providerID: String? = nil, url: String) {
        detailPath.append(.libraryItem(id: id, provider: provider, providerID: providerID, url: url))
    }

    /// - Parameter interrupted: the engine went away. A search it cut off
    ///   keeps what it found and says so, or the page would claim that
    ///   nothing matched.
    func cancelSearch(interrupted: Bool = false) {
        if interrupted, isWaitingForEngine { return }
        if interrupted, isSearching {
            // Still waiting for the typing to end: the results shown belong to the previous words.
            if runningSearchQuery == nil { searchResults = [] }
            else if searchFlush != nil { searchResults = searchBuffer }
            searchError = "CloudStream's engine restarted."
        }
        searchTask?.cancel()
        searchTask = nil
        searchFlush?.cancel()
        searchFlush = nil
        runningSearchQuery = nil
        isWaitingForEngine = false
        searchGeneration &+= 1
        isSearching = false
    }

}

// MARK: - Deep links

extension WindowSession {
    /// `cloudstreamrepo://` / `cloudstream://` / `cs.repo://` / `cs3://` open
    /// the confirmed repo-add flow in Extensions (normalized by the one
    /// canonical implementation in `DaemonClient.normalizeRepoUrl`).
    /// `cloudstreamapp://` / `cloudstreamplayer://<query>` route to search.
    func handleDeepLink(_ url: URL) {
        perform(DeepLinkRouter.route(url), fromLink: true)
    }

    /// Executes a route from a URL, Spotlight, Handoff, App Intents or the
    /// Dock/menu bar menus.
    /// - Parameter fromLink: the route came from a link another app opened
    ///   (a web page, a message). Such a link never starts playback by
    ///   itself: Continue Watching opens the title's page instead, where one
    ///   click plays it.
    func perform(_ route: DeepLinkRoute, fromLink: Bool = false) {
        // Links, Spotlight, Shortcuts and the menus must not reach the
        // library while it is locked; the lock screen is showing instead.
        if AppLock.shared.isLocked, route != .ignored {
            DaemonLog.client("deeplink.blocked_locked")
            return
        }
        switch route {
        case .addRepository(let target):
            pendingRepoAdd = target
            navigateTo(.extensions)
        case .search(let query):
            search(for: query)
        case .openTitle(let provider, let providerID, let url):
            navigateTo(.home)
            openLibraryItem(id: LibraryIdentity.key(providerID: providerID, providerName: provider, url: url),
                            provider: provider, providerID: providerID, url: url)
        case .continueWatching:
            let rows: [StoredMediaItem]
            do { rows = try LibraryStore.shared.continueWatching }
            catch { AppState.shared.presentError("Couldn’t read Continue Watching: \(error.localizedDescription)"); return }
            guard let item = rows.first else {
                navigateTo(.home)
                return
            }
            if fromLink {
                navigateTo(.home)
                openLibraryItem(id: item.id, provider: item.providerName, providerID: item.providerID, url: item.providerURL)
                return
            }
            LibraryStore.shared.startResume(item: item, appState: AppState.shared)
        case .navigate(let destination):
            navigateTo(destination)
        case .ignored:
            break
        }
    }
}

// MARK: - Recent search results

/// The results of recent searches, shared by every window, so a query
/// searched in the last [lifetime] shows its results the moment it is
/// searched again. Kept in memory only, for at most [capacity] queries;
/// cleared with the profile's navigation.
@MainActor
final class RecentSearchResults {
    static let shared = RecentSearchResults()
    static let lifetime: Duration = .seconds(10 * 60)
    static let capacity = 20

    private var entries: [(query: String, results: [SearchResultDto], at: ContinuousClock.Instant)] = []
    var now: () -> ContinuousClock.Instant = { ContinuousClock.now }

    nonisolated static func normalized(_ query: String) -> String {
        query.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    func results(for query: String) -> [SearchResultDto]? {
        let key = Self.normalized(query)
        entries.removeAll { now() - $0.at > Self.lifetime }
        return entries.first { $0.query == key }?.results
    }

    func remember(_ results: [SearchResultDto], for query: String) {
        let key = Self.normalized(query)
        entries.removeAll { $0.query == key }
        guard !results.isEmpty else { return }
        entries.insert((key, results, now()), at: 0)
        if entries.count > Self.capacity { entries.removeLast(entries.count - Self.capacity) }
    }

    func removeAll() {
        entries.removeAll()
    }
}
