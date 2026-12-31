import AppKit
import SwiftUI
import XCTest
@testable import CloudStream

@MainActor
final class WindowSessionTests: XCTestCase {
    override func setUp() async throws {
        RecentSearchResults.shared.removeAll()
    }

    private func result(_ name: String) -> SearchResultDto {
        .init(name: name, url: "https://fixture.test/\(name)", provider: "Fixture",
            type: "Movie", posterUrl: nil, quality: nil, score: nil,
            language: nil, episodes: nil, year: nil, isMovie: true)
    }

    private func event(_ name: String) -> SearchStreamEventDto {
        .init(type: "provider_result", provider: "Fixture", results: [result(name)], error: nil)
    }

    func testNavigationSearchAndSheetsBelongToTheirOwnWindow() {
        let first = WindowSession(), second = WindowSession()
        first.openDetails(result("first"))
        second.openDetails(result("second"))
        second.libraryFilter = "retained"
        second.pendingRepoAdd = "https://fixture.test/second"
        first.showShortcuts = true
        first.searchQuery = "first query"
        first.navigateTo(.extensions)
        XCTAssertTrue(first.detailPath.isEmpty)
        XCTAssertEqual(second.detailPath, [.result(result("second"))])
        XCTAssertEqual(second.libraryFilter, "retained")
        XCTAssertEqual(second.pendingRepoAdd, "https://fixture.test/second")
        XCTAssertFalse(second.showShortcuts)
        XCTAssertTrue(second.searchQuery.isEmpty)
        XCTAssertEqual(second.selection, .home)
    }

    func testRoutingTargetsOwningWindowAndClosingDoesNotMutateAnother() {
        let registry = WindowSessionRegistry()
        let first = WindowSession(), second = WindowSession()
        let firstWindow = NSWindow(), secondWindow = NSWindow()
        registry.register(first, window: firstWindow)
        registry.register(second, window: secondWindow)
        defer { registry.unregister(first.id); registry.unregister(second.id) }
        registry.activate(first.id)
        registry.routedSession.navigateTo(.downloaded)
        registry.activate(second.id)
        registry.routedSession.navigateTo(.history)
        XCTAssertEqual(first.selection, .downloaded)
        XCTAssertEqual(second.selection, .history)
        registry.unregister(second.id)
        XCTAssertTrue(registry.routedSession === first)
        XCTAssertEqual(first.selection, .downloaded)
    }

    /// Screens with artwork behind the toolbar make room for the tab bar and
    /// name their tab, so each window has to know when it shows one.
    func testEachWindowKnowsWhetherItShowsATabBar() async throws {
        func window(for session: WindowSession) -> NSWindow {
            let window = NSWindow(contentViewController: NSHostingController(
                rootView: Color.clear.frame(width: 500, height: 300).background(WindowSessionAnchor(session: session))))
            window.isReleasedWhenClosed = false
            window.toolbar = NSToolbar()
            window.tabbingIdentifier = "tab-bar-test"
            window.orderFront(nil)
            return window
        }
        let first = WindowSession(), second = WindowSession()
        let firstWindow = window(for: first), secondWindow = window(for: second)
        defer { firstWindow.close(); secondWindow.close() }
        XCTAssertFalse(first.showsTabBar)
        XCTAssertTrue(ArtworkHero.runsUnderToolbar(in: first, colorScheme: .dark))

        firstWindow.addTabbedWindow(secondWindow, ordered: .above)
        try await until { first.showsTabBar && second.showsTabBar }
        XCTAssertFalse(ArtworkHero.runsUnderToolbar(in: first, colorScheme: .dark))

        secondWindow.close()
        try await until { !first.showsTabBar }

        // View ▸ Show Tab Bar, with a single tab.
        firstWindow.toggleTabBar(nil)
        try await until { first.showsTabBar }
        firstWindow.toggleTabBar(nil)
        try await until { !first.showsTabBar }
    }

    func testProfileInvalidationClearsEveryWindowWithoutChangingDestinations() {
        let registry = WindowSessionRegistry()
        let first = WindowSession(), second = WindowSession()
        registry.register(first); registry.register(second)
        defer { registry.unregister(first.id); registry.unregister(second.id) }
        first.selection = .history; second.selection = .favorites
        for session in [first, second] {
            session.openDetails(result("private"))
            session.searchQuery = "private"
            session.libraryFilter = "private"
        }
        registry.invalidateProfileNavigation()
        for session in [first, second] {
            XCTAssertTrue(session.detailPath.isEmpty)
            XCTAssertTrue(session.searchQuery.isEmpty)
            XCTAssertTrue(session.libraryFilter.isEmpty)
        }
        XCTAssertEqual(first.selection, .history)
        XCTAssertEqual(second.selection, .favorites)
    }

    // MARK: Lock and profile changes

    private func film(_ name: String, url: String? = nil) -> DetailsDto {
        DetailsDto(provider: "P", providerId: "P-id", url: url ?? "https://p.invalid/\(name)", name: name, type: "Movie",
                   posterUrl: "https://p.invalid/default.jpg", backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: 2016,
                   durationMinutes: 116, score: nil, tags: [], actors: [], contentRating: nil, comingSoon: false, episodes: [], movieData: nil)
    }

    /// Opens every sheet and question a window can hold.
    private func openEverything(in session: WindowSession) {
        let still = GalleryStill(capture: GalleryCapture(details: film("Heat"), episode: nil, positionSeconds: 60),
                                 pixelWidth: 160, pixelHeight: 90)
        session.showShortcuts = true
        session.pageEditor = PageEditorRequest(mode: .create(adding: nil))
        session.pageToDelete = LibraryPageSummary(id: "p", name: "Private", titleCount: 1, episodeCount: 0)
        session.posterEditor = PosterEditorRequest(details: film("Heat"))
        session.boardEditor = BoardEditorRequest(mode: .create(parentID: nil, adding: nil))
        session.boardToDelete = GalleryBoardSummary(id: "b", name: "Private", parentID: nil, stillCount: 0, boardCount: 0, collageStillIDs: [])
        session.stillToDelete = GalleryStillSummary(still)
    }

    private func assertNothingIsOpen(in session: WindowSession, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(session.showShortcuts, file: file, line: line)
        XCTAssertNil(session.pageEditor, file: file, line: line)
        XCTAssertNil(session.pageToDelete, file: file, line: line)
        XCTAssertNil(session.posterEditor, file: file, line: line)
        XCTAssertNil(session.boardEditor, file: file, line: line)
        XCTAssertNil(session.boardToDelete, file: file, line: line)
        XCTAssertNil(session.stillToDelete, file: file, line: line)
    }

    @MainActor
    private final class Commits {
        var states: [String] = []
    }

    func testLockingSavesEditsThenClosesEverySheetQuestionAndNotice() {
        let required = UserPreferences.shared.requireUnlock
        UserPreferences.shared.requireUnlock = true
        let first = WindowSession(), second = WindowSession()
        WindowSessionRegistry.shared.register(first)
        WindowSessionRegistry.shared.register(second)
        defer {
            UserPreferences.shared.requireUnlock = required
            WindowSessionRegistry.shared.unregister(first.id)
            WindowSessionRegistry.shared.unregister(second.id)
        }
        openEverything(in: first)
        openEverything(in: second)
        AppState.shared.presentNotice("New poster for Heat", undo: {})
        let lock = AppLock(), commits = Commits()
        first.holdEdits(of: UUID()) { commits.states.append(lock.isLocked ? "locked" : "open") }

        lock.lockIfEnabled(reason: "test")
        XCTAssertTrue(lock.isLocked)
        XCTAssertEqual(commits.states, ["open"], "a note being typed is saved while the library may still be changed")
        assertNothingIsOpen(in: first)
        assertNothingIsOpen(in: second)
        XCTAssertNil(AppState.shared.transientNotice)
        XCTAssertNil(AppState.shared.noticeUndo)
    }

    func testSwitchingProfilesSavesEditsThenClosesEverySheetQuestionAndNotice() async {
        let session = WindowSession(), lock = AppLock(), commits = Commits()
        lock.authenticator = { _ in .success(()) }
        WindowSessionRegistry.shared.register(session)
        defer { WindowSessionRegistry.shared.unregister(session.id) }
        openEverything(in: session)
        session.openDetails(result("private"))
        AppState.shared.presentNotice("Heat won't be suggested again.", undo: {})
        session.holdEdits(of: UUID()) { commits.states.append(session.detailPath.isEmpty ? "left" : "open") }

        // Opening the open profile again takes the same path without moving the shared stores.
        let switched = await lock.switchProfile(to: ProfileStore.shared.active)
        XCTAssertTrue(switched)
        XCTAssertEqual(commits.states, ["open"], "saved before the page goes and the library changes")
        assertNothingIsOpen(in: session)
        XCTAssertNil(AppState.shared.transientNotice)
        XCTAssertNil(AppState.shared.noticeUndo)
    }

    func testALockDuringTheSwitchPromptKeepsTheProfile() async {
        let required = UserPreferences.shared.requireUnlock
        UserPreferences.shared.requireUnlock = true
        defer { UserPreferences.shared.requireUnlock = required }
        let lock = AppLock(), before = ProfileStore.shared.activeID
        lock.authenticator = { _ in
            lock.lockIfEnabled(reason: "test")
            return .success(())
        }
        let other = ViewerProfile(id: UUID(), name: "Other", symbol: "person", requiresUnlock: true)
        let switched = await lock.switchProfile(to: other)
        XCTAssertFalse(switched)
        XCTAssertEqual(ProfileStore.shared.activeID, before)
    }

    /// A page pushed over another appears before the covered one disappears.
    func testAPageThatClosesLeavesTheNextPagesEditsInPlace() {
        let registry = WindowSessionRegistry()
        let session = WindowSession(), other = WindowSession(), commits = Commits()
        registry.register(session); registry.register(other)
        defer { registry.unregister(session.id); registry.unregister(other.id) }
        let covered = UUID(), pushed = UUID()
        session.holdEdits(of: covered) { commits.states.append("covered") }
        session.holdEdits(of: pushed) { commits.states.append("pushed") }
        session.releaseEdits(of: covered)
        other.holdEdits(of: UUID()) { commits.states.append("other window") }
        registry.commitEdits()
        XCTAssertEqual(Set(commits.states), ["pushed", "other window"])
        XCTAssertEqual(commits.states.count, 2)
        session.releaseEdits(of: pushed)
        XCTAssertNil(session.commitEdits)
    }

    func testTheToolbarIsHiddenWhileLockedOrUnderAStill() {
        XCTAssertFalse(RootView.hidesToolbar(showsStill: false, isLocked: false))
        XCTAssertTrue(RootView.hidesToolbar(showsStill: true, isLocked: false))
        XCTAssertTrue(RootView.hidesToolbar(showsStill: false, isLocked: true))
    }

    // MARK: Commands without a window

    func testANewPageAskedForWithoutAWindowOpensInTheFirstOne() {
        let registry = WindowSessionRegistry()
        XCTAssertFalse(registry.hasWindow)
        let request = PageEditorRequest(mode: .create(adding: nil))
        registry.routedSession.pageEditor = request

        let first = WindowSession(), second = WindowSession()
        let firstWindow = NSWindow(), secondWindow = NSWindow()
        registry.register(first, window: firstWindow)
        registry.register(second, window: secondWindow)
        withExtendedLifetime([firstWindow, secondWindow]) { XCTAssertTrue(registry.hasWindow) }
        XCTAssertEqual(first.pageEditor?.id, request.id)
        XCTAssertNil(second.pageEditor)

        registry.unregister(first.id)
        registry.unregister(second.id)
        XCTAssertFalse(registry.hasWindow)
        XCTAssertNil(registry.routedSession.pageEditor, "handed over once")
    }

    // MARK: Rules of single screens

    private func item(_ id: String) -> StoredMediaItem {
        StoredMediaItem(id: id, title: id, providerName: "P", providerURL: "https://p.invalid/\(id)", mediaType: "Movie")
    }

    func testOnlyPickedTitlesTheCollectionStillHoldsAreChanged() {
        XCTAssertEqual(LibraryView.actionable(["a", "dropped"], in: ["a", "b"]), ["a"])
        XCTAssertEqual(LibraryView.actionable(["a"], in: []), [])
    }

    func testADragOrderPutsTitlesItDoesNotNameLast() {
        let items = ["a", "b", "c", "d"].map { item($0) }
        XCTAssertEqual(LibraryView.applying(["c", "gone", "a"], to: items).map(\.id), ["c", "a", "b", "d"])
        XCTAssertEqual(LibraryView.applying(nil, to: items).map(\.id), ["a", "b", "c", "d"])
    }

    /// Only an arrangement of these very titles is worth an Undo.
    func testANewOrderReplacesTheArrangementOfItsOwnTitlesOnly() {
        XCTAssertEqual(LibraryView.replacedPlaces(in: ["a": 0, "b": 1, "elsewhere": 0], by: ["b", "a", "new"]), ["a": 0, "b": 1])
        XCTAssertTrue(LibraryView.replacedPlaces(in: ["elsewhere": 0], by: ["a"]).isEmpty)
    }

    func testAPickedStillThatIsGoneNoLongerCounts() {
        XCTAssertEqual(GalleryView.selected(["deleted"], in: ["a", "b"]), [], "the next click opens a still again")
        XCTAssertEqual(GalleryView.selected(["b", "deleted", "a"], in: ["a", "b", "c"]), ["a", "b"])
    }

    func testASearchTypeNoResultHasFiltersNothing() {
        let films = [result("one"), result("two")]
        XCTAssertEqual(SearchView.activeCategory(.movies, in: films), .movies)
        XCTAssertNil(SearchView.activeCategory(.anime, in: films))
        XCTAssertNil(SearchView.activeCategory(nil, in: films))
    }

    func testSearchShelvesStandInTheOrderTheyCame() {
        func found(_ name: String, _ provider: String) -> SearchResultDto {
            .init(name: name, url: "https://fixture.test/\(provider)/\(name)", provider: provider, type: "Movie", posterUrl: nil,
                  quality: nil, score: nil, language: nil, episodes: nil, year: nil, isMovie: true)
        }
        let groups = SearchView.groups([found("one", "B"), found("two", "A"), found("three", "B")])
        XCTAssertEqual(groups.map(\.provider), ["B", "A"])
        XCTAssertEqual(groups.first?.results.map(\.name), ["one", "three"])
    }

    func testHistoryShowsTheChosenPosterForEverySource() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = LibraryStore(storeDirectory: directory)
        let first = film("Arrival", url: "https://p.invalid/a"), second = film("Arrival", url: "https://p.invalid/b")
        try store.upsertLibraryEntry(details: first, watchType: .watching)
        try store.upsertLibraryEntry(details: second, watchType: .watching)
        try store.recordProgress(details: first, episode: nil, progressSeconds: 300, totalDurationSeconds: 6960)
        try await store.setCustomPoster(GalleryFixture.png(width: 200, height: 300), crop: nil, sourceURL: nil, for: first,
                                        owner: store.captureProfileOperation())
        let chosen = try XCTUnwrap(store.customPoster(for: first))
        // The other source fronts the title now, and holds the poster.
        try store.recordProgress(details: second, episode: nil, progressSeconds: 600, totalDurationSeconds: 6960)
        let rows = try HistoryView.rows(in: store)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.map(\.posterURL), [chosen, chosen])
        // The row's menu works on the title itself, whichever source it is.
        XCTAssertEqual(Set(rows.compactMap(\.details).map(\.url)), [first.url, second.url])
        let details = try XCTUnwrap(rows.first?.details)
        XCTAssertEqual(store.customPoster(for: details), chosen, "Use Default Poster is offered")
        try store.resetCustomPoster(for: details)
        XCTAssertEqual(try HistoryView.rows(in: store).compactMap(\.posterURL).filter { $0 == chosen }, [])
    }

    func testConcurrentSearchesRemainIndependentAndOldQueryCannotPublish() async throws {
        var streams: [String: AsyncThrowingStream<SearchStreamEventDto, Error>.Continuation] = [:]
        let factory: (String) -> AsyncThrowingStream<SearchStreamEventDto, Error> = { query in
            AsyncThrowingStream { streams[query] = $0 }
        }
        let first = WindowSession(searchStream: factory), second = WindowSession(searchStream: factory)
        defer { first.cancelSearch(); second.cancelSearch(); streams.values.forEach { $0.finish() } }
        first.searchQuery = "old"; first.commitSearch()
        second.searchQuery = "second"; second.commitSearch()
        try await until { streams["old"] != nil && streams["second"] != nil }
        first.searchQuery = "new"; first.commitSearch()
        try await until { streams["new"] != nil }
        streams["old"]?.yield(event("stale"))
        streams["second"]?.yield(event("second"))
        streams["new"]?.yield(event("new"))
        streams["second"]?.finish(); streams["new"]?.finish()
        try await until { !first.isSearching && !second.isSearching }
        XCTAssertEqual(first.searchResults.map(\.name), ["new"])
        XCTAssertEqual(second.searchResults.map(\.name), ["second"])
        first.clearSearch()
        XCTAssertEqual(second.searchResults.map(\.name), ["second"])
    }

    func testReturnKeepsTheSameSearchInProgressAndRetryStartsOver() async throws {
        var started: [String] = []
        var streams: [AsyncThrowingStream<SearchStreamEventDto, Error>.Continuation] = []
        let session = WindowSession(searchStream: { query in
            started.append(query)
            return AsyncThrowingStream { streams.append($0) }
        })
        defer { session.cancelSearch(); streams.forEach { $0.finish() } }
        session.searchQuery = "dune"
        session.commitSearch()
        try await until { started.count == 1 }
        // Return again, or the debounced search a picked suggestion sets off.
        session.commitSearch()
        session.performSearch(immediate: false)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(started, ["dune"], "the search in progress was kept")
        XCTAssertTrue(session.isSearching)
        session.retrySearch()
        try await until { started.count == 2 }
        session.searchQuery = "dune part two"
        session.commitSearch()
        try await until { started.count == 3 }
        XCTAssertEqual(started.last, "dune part two")
    }

    func testTheLastResultsOfABurstAppearWithoutWaitingForAnotherProvider() async throws {
        var stream: AsyncThrowingStream<SearchStreamEventDto, Error>.Continuation?
        let session = WindowSession(searchStream: { _ in AsyncThrowingStream { stream = $0 } })
        defer { session.cancelSearch(); stream?.finish() }
        session.searchQuery = "alien"
        session.commitSearch()
        try await until { stream != nil }
        stream?.yield(event("first"))
        try await until { session.searchResults.count == 1 }
        stream?.yield(event("second"))
        // No further event and no "done": the trailing flush shows it.
        try await until { session.searchResults.count == 2 }
        XCTAssertEqual(session.searchResults.map(\.name), ["first", "second"])
        XCTAssertTrue(session.isSearching)
    }

    func testARecentSearchShowsItsResultsAtOnceWhenSearchedAgain() async throws {
        var streams: [AsyncThrowingStream<SearchStreamEventDto, Error>.Continuation] = []
        let session = WindowSession(searchStream: { _ in AsyncThrowingStream { streams.append($0) } })
        defer { session.cancelSearch(); streams.forEach { $0.finish() } }
        session.searchQuery = "Severance"
        session.commitSearch()
        try await until { streams.count == 1 }
        streams[0].yield(event("severance"))
        streams[0].finish()
        try await until { !session.isSearching }

        session.searchQuery = "other"
        session.commitSearch()
        try await until { streams.count == 2 }
        session.searchQuery = "  severance "
        session.commitSearch()
        try await until { streams.count == 3 }
        XCTAssertEqual(session.searchResults.map(\.name), ["severance"], "shown before any extension answers")
        streams[2].yield(event("severance"))
        streams[2].yield(event("severance s2"))
        try await until { session.searchResults.count == 2 }
        XCTAssertEqual(session.searchResults.map(\.name), ["severance", "severance s2"], "new results join without duplicates")

        WindowSessionRegistry().invalidateProfileNavigation()
        XCTAssertNil(RecentSearchResults.shared.results(for: "severance"), "another profile never sees them")
    }

    func testARememberedResultTheNewSearchDoesNotReturnLeavesWhenItEnds() async throws {
        var streams: [AsyncThrowingStream<SearchStreamEventDto, Error>.Continuation] = []
        let session = WindowSession(searchStream: { _ in AsyncThrowingStream { streams.append($0) } })
        defer { session.cancelSearch(); streams.forEach { $0.finish() } }
        session.searchQuery = "dune"
        session.commitSearch()
        try await until { streams.count == 1 }
        streams[0].yield(event("dune"))
        streams[0].yield(event("dune (gone extension)"))
        streams[0].yield(.init(type: "done", provider: nil, results: [], error: nil))
        try await until { !session.isSearching }

        session.retrySearch()
        try await until { streams.count == 2 }
        XCTAssertEqual(session.searchResults.map(\.name), ["dune", "dune (gone extension)"], "shown at once while the search runs")
        streams[1].yield(event("dune"))
        streams[1].yield(.init(type: "done", provider: nil, results: [], error: nil))
        try await until { !session.isSearching }
        XCTAssertEqual(session.searchResults.map(\.name), ["dune"], "a result this search didn't return isn't kept")
        XCTAssertEqual(RecentSearchResults.shared.results(for: "dune")?.map(\.name), ["dune"])
    }

    func testASearchTheEngineCutOffSaysSoInsteadOfNoResults() async throws {
        var stream: AsyncThrowingStream<SearchStreamEventDto, Error>.Continuation?
        let registry = WindowSessionRegistry()
        let session = WindowSession(searchStream: { _ in AsyncThrowingStream { stream = $0 } }), idle = WindowSession()
        registry.register(session); registry.register(idle)
        defer { registry.unregister(session.id); registry.unregister(idle.id); stream?.finish() }
        session.searchQuery = "arrival"
        session.commitSearch()
        try await until { stream != nil }
        registry.cancelAllSearches()
        XCTAssertFalse(session.isSearching)
        XCTAssertNotNil(session.searchError)
        XCTAssertTrue(session.searchResults.isEmpty)
        XCTAssertNil(idle.searchError, "a window that wasn't searching shows nothing")

        // What had already arrived stays, also results held back for a moment.
        stream = nil
        session.retrySearch()
        try await until { stream != nil }
        XCTAssertNil(session.searchError)
        stream?.yield(event("first"))
        try await until { session.searchResults.count == 1 }
        session.cancelSearch(interrupted: true)
        XCTAssertEqual(session.searchResults.map(\.name), ["first"])
        XCTAssertNotNil(session.searchError)

        stream = nil
        session.retrySearch()
        try await until { stream != nil }
        session.cancelSearch()
        XCTAssertNil(session.searchError, "closing a window is no failure")

        // Cut off while the typing pause still ran: the older words' results go.
        session.searchQuery = "arrival 2"
        session.performSearch()
        session.cancelSearch(interrupted: true)
        XCTAssertTrue(session.searchResults.isEmpty)
        XCTAssertNotNil(session.searchError)
    }

    func testASearchBegunBeforeTheEngineRunsOnceItIsThere() async throws {
        var engine: AsyncStream<EngineConnection>.Continuation?
        var searched: [String] = []
        let registry = WindowSessionRegistry()
        let session = WindowSession(searchStream: { query in
            searched.append(query)
            return AsyncThrowingStream { $0.yield(.init(type: "done", provider: nil, results: [], error: nil)); $0.finish() }
        }, waitForEngine: { try await EngineConnection.awaitUsable(in: AsyncStream { engine = $0 }) })
        registry.register(session)
        defer { registry.unregister(session.id); engine?.finish() }
        session.searchQuery = "arrival"
        session.commitSearch()
        try await until { engine != nil }
        // What each step of an arriving engine does.
        registry.cancelAllSearches()
        XCTAssertTrue(session.isSearching)
        XCTAssertNil(session.searchError)
        XCTAssertTrue(searched.isEmpty)
        var usable = EngineConnection()
        usable.beginVerification(.init(port: 8787, token: "fixture"))
        var health = HealthDto(status: "ok", version: "fixture", ipcVersion: HealthDto.expectedIpcVersion, uptimeMs: 1, providersLoaded: 0)
        health.extensions = .init(phase: "ready", restored: 0, failed: 0, quarantined: 0)
        usable.acceptHealth(health, generation: usable.generation)
        XCTAssertTrue(usable.markUsable(generation: usable.generation))
        engine?.yield(usable)
        try await until { !session.isSearching }
        XCTAssertEqual(searched, ["arrival"])
        XCTAssertNil(session.searchError)

        engine = nil
        session.retrySearch()
        try await until { engine != nil }
        var failed = EngineConnection()
        failed.invalidate(.error("The engine didn't start."))
        engine?.yield(failed)
        try await until { !session.isSearching }
        XCTAssertEqual(session.searchError, "The engine didn't start.")
        XCTAssertEqual(searched.count, 1)
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition() {
            guard ContinuousClock.now < deadline else { XCTFail("Session fixture timed out"); throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
