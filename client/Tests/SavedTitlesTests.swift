import XCTest
@testable import CloudStream

/// The titles `LibraryStore` keeps loaded always say what the store on disk
/// says, whatever changed them.
@MainActor
final class SavedTitlesTests: XCTestCase {
    private enum Fault: Error { case injected }
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("titles-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func details(_ name: String, provider: String = "P", episodes: Int = 0) -> DetailsDto {
        DetailsDto(provider: provider, url: "https://\(provider.lowercased()).example/\(name.lowercased())", name: name,
            type: episodes > 0 ? "TvSeries" : "Movie", posterUrl: nil, backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: nil,
            durationMinutes: nil, score: nil, tags: [], actors: [], contentRating: nil, comingSoon: false,
            episodes: (0..<episodes).map {
                EpisodeDto(data: "e\($0)", name: nil, season: 1, episode: $0 + 1, posterUrl: nil, description: nil, score: nil,
                           date: nil, runTimeMinutes: nil, audio: nil)
            },
            movieData: episodes > 0 ? nil : "movie")
    }

    /// Every value kept of a title, as text.
    private func summary(_ titles: [SavedTitle]) -> [String] {
        titles.map { title in
            Mirror(reflecting: title).children.filter { $0.label != "item" }
                .map { "\($0.label ?? "")=\($0.value)" }.joined(separator: " ")
        }.sorted()
    }

    /// Compares what the store kept with the same library opened anew.
    private func assertCurrent(_ store: LibraryStore, profile: String? = nil, count: Int,
                               _ message: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let kept = try store.titles()
        let fresh = LibraryStore(storeDirectory: directory)
        if let profile { try fresh.activateProfileStore(named: profile) }
        XCTAssertEqual(summary(kept), summary(try fresh.titles()), message, file: file, line: line)
        XCTAssertEqual(kept.count, count, message, file: file, line: line)
    }

    func testKeptTitlesFollowEveryChange() throws {
        let store = LibraryStore(storeDirectory: directory)
        XCTAssertEqual(try store.titles().count, 0)
        for name in ["One", "Two", "Three"] { try store.upsertLibraryEntry(details: details(name), watchType: .watching) }
        try assertCurrent(store, count: 3, "added")

        let item = try XCTUnwrap(try store.titles().first { $0.title == "One" }).item
        try store.toggleFavorite(details: details("One"))
        XCTAssertEqual(try store.favorites.map(\.title), ["One"])
        try store.setWatchType(itemIDs: [item.id], watchType: .completed)
        XCTAssertEqual(try store.items(withWatchType: .completed).map(\.title), ["One"])
        XCTAssertEqual(Set(try store.items(withWatchType: .watching).map(\.title)), ["Two", "Three"])
        try store.setUserRating(details: details("One"), rating: 4)
        try store.setUserNote(details: details("One"), note: "seen twice")
        try store.setCustomOrder(itemIDs: try store.titles().map(\.id), favorites: false)
        try assertCurrent(store, count: 3, "changed")

        // A position saved without telling the views is still kept.
        let series = details("Four", episodes: 3)
        try store.recordProgress(details: series, episode: series.episodes[0], progressSeconds: 300,
                                 totalDurationSeconds: 1440, notifyObservers: false)
        XCTAssertEqual(try store.continueWatching.map(\.title), ["Four"])
        try store.recordProgress(details: series, episode: series.episodes[0], progressSeconds: 600,
                                 totalDurationSeconds: 1440, notifyObservers: false)
        try assertCurrent(store, count: 4, "played")

        // Clearing the history deletes the title that was only watched.
        try store.clearAllWatchHistory()
        XCTAssertTrue(try store.continueWatching.isEmpty)
        try assertCurrent(store, count: 3, "history cleared")

        try store.removeFromLibrary(itemIDs: [item.id])
        XCTAssertTrue(try store.favorites.isEmpty)
        XCTAssertEqual(try store.libraryTitlesByProvider(), ["P": 2])
        try assertCurrent(store, count: 3, "removed from the lists")
    }

    func testMergedSourcesLeaveTheListsAndComeBack() throws {
        let store = LibraryStore(storeDirectory: directory)
        try store.upsertLibraryEntry(details: details("One"), watchType: .watching)
        try store.upsertLibraryEntry(details: details("One", provider: "Q"), watchType: .planToWatch)
        let ids = try store.titles().map(\.id)
        XCTAssertEqual(ids.count, 2)
        try store.mergeTitles(itemIDs: ids)
        XCTAssertEqual(try store.allEntries().count, 1)
        try assertCurrent(store, count: 2, "merged")
        let source = try XCTUnwrap(try store.titles().first { $0.mergedIntoID != nil })
        try store.separateSource(itemID: source.id)
        XCTAssertEqual(try store.allEntries().count, 2)
        try assertCurrent(store, count: 2, "taken apart")
    }

    func testAFailedChangeLeavesTheKeptTitlesAsTheyWere() throws {
        let store = LibraryStore(storeDirectory: directory)
        try store.upsertLibraryEntry(details: details("One"), watchType: .watching)
        XCTAssertEqual(try store.titles().count, 1)
        store.persistenceFault = { if $0 == .mutationCommit { throw Fault.injected } }
        XCTAssertThrowsError(try store.upsertLibraryEntry(details: details("Two"), watchType: .watching))
        XCTAssertThrowsError(try store.toggleFavorite(details: details("One")))
        store.persistenceFault = nil
        XCTAssertTrue(try store.favorites.isEmpty)
        try assertCurrent(store, count: 1, "nothing was saved")
        try store.toggleFavorite(details: details("One"))
        XCTAssertEqual(try store.favorites.map(\.title), ["One"])
    }

    func testAnotherLibraryBringsItsOwnTitles() throws {
        let store = LibraryStore(storeDirectory: directory)
        try store.upsertLibraryEntry(details: details("One"), watchType: .watching)
        XCTAssertEqual(try store.allEntries().map(\.title), ["One"])
        try store.activateProfileStore(named: "profile-a")
        XCTAssertTrue(try store.allEntries().isEmpty)
        try store.upsertLibraryEntry(details: details("Two"), watchType: .completed)
        try assertCurrent(store, profile: "profile-a", count: 1, "the other profile's library")
        try store.activateProfileStore(named: nil)
        XCTAssertEqual(try store.allEntries().map(\.title), ["One"])

        // A restore writes through a context of its own.
        let backup = try store.exportSnapshot()
        try store.upsertLibraryEntry(details: details("Three"), watchType: .watching)
        XCTAssertEqual(try store.allEntries().count, 2)
        try store.importSnapshot(backup, mode: .replace)
        XCTAssertEqual(try store.allEntries().map(\.title), ["One"])
        try assertCurrent(store, count: 1, "restored")
    }

    func testANewIdentityAndAFinishedDownloadShowUp() throws {
        let store = LibraryStore(storeDirectory: directory)
        try store.upsertLibraryEntry(details: details("One"), watchType: .watching)
        let old = try XCTUnwrap(try store.titles().first).id
        try store.migrateProviderIdentities(providers: [.init(id: "inst:P", name: "P")])
        let title = try XCTUnwrap(try store.titles().first)
        XCTAssertNotEqual(title.id, old)
        XCTAssertEqual(title.providerID, "inst:P")
        try assertCurrent(store, count: 1, "rekeyed")

        let id = UUID()
        let file = directory.appendingPathComponent("video.mp4").path
        try store.upsertDownloadRecord(id: id, title: "File", episodeLabel: "Movie", provider: "P", episodeData: "movie",
                                       destinationPath: file, statusRaw: 4)
        try store.markDownloaded(downloadID: id, provider: "P", url: file, title: "File")
        try assertCurrent(store, count: 2, "downloaded")
        try store.removeDownloadedEntry(downloadID: id, provider: "P", url: file)
        try assertCurrent(store, count: 1, "download deleted")
    }
}
