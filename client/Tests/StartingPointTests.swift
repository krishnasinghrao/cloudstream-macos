import XCTest
@testable import CloudStream

/// What Play starts, on a title's page and from a card (`NextEpisodeResolver`).
@MainActor
final class StartingPointTests: XCTestCase {
    /// One show as a provider lists it: 12 episodes, each episode's data
    /// carrying the address of the mirror that answered.
    private func show(_ provider: String = "P", mirror: String = "https://one.test", audio: [String?] = [nil], specials: Int = 0) -> DetailsDto {
        func episode(_ season: Int, _ number: Int, _ audio: String?) -> EpisodeDto {
            EpisodeDto(data: #"{"url":"\#(mirror)/watch/\#(season)/\#(number)","lang":"\#(audio ?? "")"}"#, name: "Episode \(number)", season: season,
                       episode: number, posterUrl: nil, description: nil, score: nil, date: nil, runTimeMinutes: 24, audio: audio)
        }
        var details = DetailsDto(provider: provider, url: "https://\(provider).test/show", name: "Show", type: "TvSeries")
        for edition in audio {
            details.episodes += (0..<specials).map { episode(0, $0 + 1, edition) } + (1...12).map { episode(1, $0, edition) }
        }
        return details
    }

    private func start(_ store: LibraryStore, _ details: DetailsDto) throws -> (episode: Int?, audio: String?, position: Double?) {
        let start = try store.startingPoint(in: details, itemID: store.persistedItemID(for: details))
        return (start.episode?.episode, start.episode?.audio, start.position)
    }

    private func play(_ store: LibraryStore, _ details: DetailsDto, _ episode: Int, audio: String? = nil, to position: Double) throws {
        let wanted = try XCTUnwrap(details.episodes.first { $0.season == 1 && $0.episode == episode && $0.audio == audio })
        try store.recordProgress(details: details, episode: wanted, progressSeconds: position, totalDurationSeconds: 1440)
    }

    func testAnEpisodeIsResumedAlsoAfterItsProviderChangedItsMirror() throws {
        let store = LibraryStore(inMemory: true)
        try play(store, show(), 4, to: 1430)
        try play(store, show(), 5, to: 600)
        let moved = try start(store, show(mirror: "https://two.test"))
        XCTAssertEqual(moved.episode, 5)
        XCTAssertEqual(moved.position, 600)
        try play(store, show(mirror: "https://two.test"), 5, to: 1430)
        XCTAssertEqual(try start(store, show(mirror: "https://three.test")).episode, 6, "watched: the next one, from its beginning")
        XCTAssertNil(try start(store, show(mirror: "https://three.test")).position)
    }

    func testWhatWasWatchedAtAnotherSourceCounts() throws {
        let store = LibraryStore(inMemory: true)
        var one = show("P"), two = show("Q", mirror: "https://q.test")
        one.year = 2020
        two.year = 2020
        try store.upsertLibraryEntry(details: one, watchType: .watching)
        try store.upsertLibraryEntry(details: two, watchType: .watching)
        try play(store, one, 3, to: 1430)
        XCTAssertEqual(try start(store, two).episode, 4)
    }

    func testTheEditionWatchedLastGoesOnAndSubIsTheDefault() throws {
        let store = LibraryStore(inMemory: true)
        let both = show(audio: ["sub", "dub"])
        XCTAssertEqual(try start(store, both).audio, "sub")
        try play(store, both, 2, audio: "dub", to: 1430)
        let next = try start(store, both)
        XCTAssertEqual(next.episode, 3)
        XCTAssertEqual(next.audio, "dub")
        // The page's own switch wins.
        let progress = try store.episodeProgress(details: both)
        XCTAssertEqual(NextEpisodeResolver.pick(in: both, progress: progress, last: nil, edition: "sub")?.episode.audio, "sub")
        let dubOnly = show("R", audio: ["dub"])
        XCTAssertEqual(try start(store, dubOnly).episode, 1, "a show without the default edition plays too")
        XCTAssertEqual(NextEpisodeResolver.pick(in: dubOnly, progress: [:], last: nil, edition: "sub")?.episode.audio, "dub")
    }

    func testSpecialsAreNotStartedUnaskedAndAFinishedShowBeginsAgain() throws {
        let store = LibraryStore(inMemory: true)
        let details = show(specials: 2)
        XCTAssertEqual(try start(store, details).episode, 1)
        XCTAssertEqual(try store.startingPoint(in: details, itemID: details.id).episode?.season, 1)
        try store.setEpisodesWatched(details: details, episodes: details.episodes.filter { $0.season == 1 }, watched: true)
        XCTAssertEqual(try store.startingPoint(in: details, itemID: details.id).episode?.season, 1)
        XCTAssertEqual(try start(store, details).episode, 1)
    }

    func testAClearedTitleStartsAtItsBeginning() throws {
        let store = LibraryStore(inMemory: true)
        let details = show()
        try play(store, details, 5, to: 600)
        try store.setUserRating(details: details, rating: 5)
        try store.clearWatchHistory(details: details)
        let item = try XCTUnwrap(store.resumeItem(for: details), "a rated title stays")
        XCTAssertNil(item.lastEpisodeData)
        XCTAssertNil(item.lastSeason)
        XCTAssertNil(item.lastEpisode)
        XCTAssertEqual(item.totalDurationSeconds, 0)
        XCTAssertEqual(try start(store, details).episode, 1)
        XCTAssertNil(try start(store, details).position)
        try play(store, details, 7, to: 600)
        try store.clearAllWatchHistory()
        XCTAssertNil(try store.resumeItem(for: details)?.lastEpisodeData)
        XCTAssertEqual(try start(store, details).episode, 1)
    }
}
