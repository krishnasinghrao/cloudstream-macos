import AppKit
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

    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition() {
            guard ContinuousClock.now < deadline else { XCTFail("Session fixture timed out"); throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
