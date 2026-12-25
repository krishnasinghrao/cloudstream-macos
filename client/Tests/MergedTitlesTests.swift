import XCTest
@testable import CloudStream

/// ADR-0020 / plan U3: one library title, several sources.
@MainActor
final class MergedTitlesTests: XCTestCase {
    private func details(provider: String, name: String = "Community", year: Int? = 2009, type: String = "TvSeries") -> DetailsDto {
        DetailsDto(provider: provider, url: "https://\(provider).invalid/\(name)", name: name, type: type,
            posterUrl: nil, backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: year, durationMinutes: nil,
            score: nil, tags: [], actors: [], contentRating: nil, comingSoon: false, episodes: [], movieData: nil)
    }

    private func id(_ dto: DetailsDto) -> String { LibraryStore.itemID(for: dto) }

    func testStrongMatchesMergeIntoOneTitleAndShowOnce() throws {
        let store = LibraryStore(inMemory: true)
        let a = details(provider: "SourceA"), b = details(provider: "SourceB", name: "community (2009)")
        try store.upsertLibraryEntry(details: a, watchType: .planToWatch)
        try store.upsertLibraryEntry(details: b, watchType: .watching)

        XCTAssertEqual(try store.items(withWatchType: nil).count, 1, "the same show from two providers is one title")
        XCTAssertEqual(try store.counts().watching, 1)
        XCTAssertEqual(try store.counts().planToWatch, 0)
        let sources = try store.titleSources(details: a)
        XCTAssertEqual(Set(sources.map(\.id)), [id(a), id(b)])
        XCTAssertEqual(sources.first?.watchType, .watching, "the most active status wins")
        // Either source's details page reports the title's state.
        XCTAssertEqual(try store.watchType(details: a), .watching)
        XCTAssertEqual(try store.watchType(details: b), .watching)
    }

    func testAMergedSourceThatKeepsItsOwnStatusIsNeverShownOrCountedTwice() throws {
        // Remediation 4.1: e.g. a restored backup whose source row still carries a status and a favorite.
        let store = LibraryStore(inMemory: true)
        func row(_ id: String, merged: String?) -> BackupDocument.Item {
            var item = BackupDocument.Item(id: id, title: "Community", posterURL: nil, bannerURL: nil, providerName: "P",
                providerURL: "https://p.invalid/\(id)", mediaType: "TvSeries", watchTypeRaw: WatchType.watching.rawValue, isFavorite: true,
                lastEpisodeData: nil, lastSeason: nil, lastEpisode: nil, progressSeconds: 0, totalDurationSeconds: 0,
                lastUpdated: Date(timeIntervalSince1970: 100), createdAt: Date(timeIntervalSince1970: 50), knownEpisodeCount: 0,
                userNote: nil, userRating: 0, providerID: "p-\(id)")
            item.mergedIntoID = merged
            return item
        }
        try store.importSnapshot(.init(items: [row("primary", merged: nil), row("source", merged: "primary")], episodes: [], playback: []), mode: .replace)
        XCTAssertEqual(try store.items(withWatchType: .watching).map(\.id), ["primary"])
        XCTAssertEqual(try store.items(withWatchType: nil).map(\.id), ["primary"])
        XCTAssertEqual(try store.favorites.map(\.id), ["primary"])
        let counts = try store.counts()
        XCTAssertEqual(counts.watching, 1)
        XCTAssertEqual(counts.favorites, 1, "badges count distinct titles")
    }

    func testWeakMatchesAreNeverMergedAutomatically() throws {
        let store = LibraryStore(inMemory: true)
        try store.upsertLibraryEntry(details: details(provider: "A", year: nil), watchType: .watching)
        try store.upsertLibraryEntry(details: details(provider: "B", year: nil), watchType: .watching)
        try store.upsertLibraryEntry(details: details(provider: "C", year: 2010), watchType: .watching)
        try store.upsertLibraryEntry(details: details(provider: "D", type: "Movie"), watchType: .watching)
        XCTAssertEqual(try store.items(withWatchType: nil).count, 4, "no year, another year or another kind of title")
    }

    func testEditsFromAnySourceGoToTheTitleAndConflictsResolve() throws {
        let store = LibraryStore(inMemory: true)
        let a = details(provider: "A", year: nil), b = details(provider: "B", year: nil)
        try store.upsertLibraryEntry(details: a, watchType: .completed)
        try store.setUserNote(details: a, note: "first note")
        try store.toggleFavorite(details: b)
        try store.setUserNote(details: b, note: "second note")
        try store.upsertLibraryEntry(details: b, watchType: .onHold)
        try store.mergeTitles(itemIDs: [id(a), id(b)])

        let title = try XCTUnwrap(store.titleSources(details: a).first)
        XCTAssertEqual(title.watchType, .onHold, "On Hold is more active than Completed")
        XCTAssertTrue(title.isFavorite)
        XCTAssertTrue(title.userNote?.contains("first note") == true && title.userNote?.contains("second note") == true)
        XCTAssertEqual(try store.favorites.count, 1)

        try store.setUserRating(details: a, rating: 4)
        try store.setWatchType(details: a, watchType: .watching)
        XCTAssertEqual(try store.titleSources(details: b).first?.userRating, 4)
        XCTAssertEqual(try store.items(withWatchType: .watching).map(\.id), [title.id])
    }

    func testPlayingASourceMakesItTheTitleWithItsOwnProgress() throws {
        let store = LibraryStore(inMemory: true)
        let a = details(provider: "A"), b = details(provider: "B")
        try store.upsertLibraryEntry(details: a, watchType: .watching)
        try store.toggleFavorite(details: a)
        try store.upsertLibraryEntry(details: b, watchType: .planToWatch)
        let primaryBefore = try XCTUnwrap(store.titleSources(details: a).first?.id)
        let other = primaryBefore == id(a) ? b : a

        try store.recordProgress(details: other, episode: nil, progressSeconds: 600, totalDurationSeconds: 1200)
        let sources = try store.titleSources(details: a)
        XCTAssertEqual(sources.first?.id, id(other), "the source last played fronts the title")
        XCTAssertEqual(sources.first?.watchType, .watching)
        XCTAssertTrue(sources.first?.isFavorite == true)
        XCTAssertEqual(try store.continueWatching.map(\.id), [id(other)])
        XCTAssertEqual(try store.items(withWatchType: nil).count, 1)
    }

    func testSeparatingASourceBringsItBackWithTheTitlesStatus() throws {
        let store = LibraryStore(inMemory: true)
        let a = details(provider: "A"), b = details(provider: "B")
        try store.upsertLibraryEntry(details: a, watchType: .watching)
        try store.upsertLibraryEntry(details: b, watchType: .watching)
        let merged = try XCTUnwrap(store.titleSources(details: a).last)
        try store.separateSource(itemID: merged.id)
        XCTAssertEqual(try store.items(withWatchType: .watching).count, 2)
        XCTAssertEqual(try store.titleSources(details: a).count, 1)
    }

    func testBackupsKeepMergedSources() throws {
        let store = LibraryStore(inMemory: true)
        let a = details(provider: "A"), b = details(provider: "B")
        try store.upsertLibraryEntry(details: a, watchType: .watching)
        try store.upsertLibraryEntry(details: b, watchType: .watching)
        let snapshot = try store.exportSnapshot()
        XCTAssertEqual(snapshot.items.filter { $0.mergedIntoID != nil }.count, 1)

        let restored = LibraryStore(inMemory: true)
        _ = try restored.importSnapshot(snapshot, mode: .replace)
        XCTAssertEqual(try restored.items(withWatchType: nil).count, 1)
        XCTAssertEqual(try restored.titleSources(details: a).count, 2)
    }

    func testABulkStatusSetThroughASecondarySourceReachesTheTitle() throws {
        let store = LibraryStore(inMemory: true)
        let a = details(provider: "A"), b = details(provider: "B")
        try store.upsertLibraryEntry(details: a, watchType: .watching)
        try store.upsertLibraryEntry(details: b, watchType: .watching)
        let sources = try store.titleSources(details: a)
        let title = try XCTUnwrap(sources.first), secondary = try XCTUnwrap(sources.last)
        XCTAssertNotEqual(title.id, secondary.id)

        try store.setWatchType(itemIDs: [secondary.id], watchType: .completed)
        XCTAssertEqual(title.watchType, .completed)
        XCTAssertNil(secondary.watchType, "a source holds no status of its own")
        try store.setWatchType(itemIDs: [title.id, secondary.id], watchType: .onHold)
        XCTAssertEqual(try store.watchType(details: a), .onHold)
        XCTAssertEqual(try store.watchType(details: b), .onHold)
        XCTAssertEqual(try store.items(withWatchType: nil).count, 1)
    }

    func testASeparatedSourceStaysSeparateUntilTheUserMergesItAgain() throws {
        let store = LibraryStore(inMemory: true)
        let a = details(provider: "A"), b = details(provider: "B")
        try store.upsertLibraryEntry(details: a, watchType: .watching)
        try store.upsertLibraryEntry(details: b, watchType: .watching)
        let source = try XCTUnwrap(store.titleSources(details: a).last)
        try store.separateSource(itemID: source.id)

        XCTAssertEqual(try store.mergeStrongMatches(), 0, "each launch looks for strong matches")
        try store.toggleFavorite(details: a)
        try store.toggleFavorite(details: b)
        try store.upsertLibraryEntry(details: a, watchType: .completed)
        XCTAssertEqual(try store.items(withWatchType: nil).count, 2, "nor does changing either title join them")

        // The choice travels in backups.
        let snapshot = try store.exportSnapshot()
        XCTAssertEqual(snapshot.items.filter { $0.keptSeparate == true }.map(\.id), [source.id])
        let restored = LibraryStore(inMemory: true)
        try restored.importSnapshot(snapshot, mode: .replace)
        XCTAssertEqual(try restored.items(withWatchType: nil).count, 2)

        try store.mergeTitles(itemIDs: [id(a), id(b)])
        XCTAssertEqual(try store.items(withWatchType: nil).count, 1)
        XCTAssertFalse(try XCTUnwrap(store.item(id: source.id)).keptSeparate)
    }

    func testTheSourceBeingWatchedStaysInFrontWhenAnotherIsAdded() throws {
        for add in [{ store, title in try store.upsertLibraryEntry(details: title, watchType: .planToWatch) },
                    { store, title in try store.toggleFavorite(details: title) }] as [@MainActor (LibraryStore, DetailsDto) throws -> Void] {
            let store = LibraryStore(inMemory: true)
            var clock = Date(timeIntervalSince1970: 1_700_000_000)
            store.mutationClock = { clock }
            let a = details(provider: "A"), b = details(provider: "B")
            try store.recordProgress(details: a, episode: nil, progressSeconds: 600, totalDurationSeconds: 1200)
            try store.upsertLibraryEntry(details: a, watchType: .watching)
            clock += 60
            try add(store, b)
            XCTAssertEqual(try store.titleSources(details: b).map(\.id), [id(a), id(b)])
            XCTAssertEqual(try store.continueWatching.map(\.id), [id(a)])
        }
    }

    func testASourceWhoseExtensionIsGoneDoesNotLead() throws {
        let store = LibraryStore(inMemory: true)
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        store.mutationClock = { clock }
        let a = details(provider: "A"), b = details(provider: "B")
        try store.recordProgress(details: a, episode: nil, progressSeconds: 600, totalDurationSeconds: 1200)
        try store.upsertLibraryEntry(details: a, watchType: .watching)
        store.installedProviders = [.init(id: "b", name: "B")]
        clock += 60
        try store.upsertLibraryEntry(details: b, watchType: .planToWatch)
        XCTAssertEqual(try store.titleSources(details: b).map(\.id), [id(b), id(a)], "its card opens a source that works")
    }

    func testAClearedPositionIsNoPlay() throws {
        let store = LibraryStore(inMemory: true)
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        store.mutationClock = { clock }
        // Without a year they stay apart until merged by hand.
        let a = details(provider: "A", year: nil), b = details(provider: "B", year: nil)
        for (title, position) in [(a, 600.0), (b, 300.0)] {
            clock += 60
            try store.upsertLibraryEntry(details: title, watchType: .watching)
            try store.recordProgress(details: title, episode: nil, progressSeconds: position, totalDurationSeconds: 1200)
        }
        clock += 60
        try store.clearWatchHistory(itemID: id(b))
        try store.mergeTitles(itemIDs: [id(a), id(b)])
        XCTAssertEqual(try store.titleSources(details: a).first?.id, id(a))
        XCTAssertEqual(try store.continueWatching.map(\.id), [id(a)])
    }

    func testMarkingTheLastEpisodesOfAnotherSourceCompletesTheTitle() throws {
        let store = LibraryStore(inMemory: true)
        store.autoUpdateLibraryStatusOverride = true
        func show(_ provider: String) -> DetailsDto {
            let episodes = (1...2).map {
                EpisodeDto(data: "\(provider)-\($0)", name: nil, season: 1, episode: $0, posterUrl: nil, description: nil, score: nil,
                           date: nil, runTimeMinutes: nil, audio: nil)
            }
            return DetailsDto(provider: provider, url: "https://\(provider).invalid/show", name: "Show", type: "TvSeries", posterUrl: nil,
                backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: 2009, durationMinutes: nil, score: nil, tags: [], actors: [],
                contentRating: nil, comingSoon: false, episodes: episodes, movieData: nil)
        }
        let a = show("A"), b = show("B")
        try store.upsertLibraryEntry(details: a, watchType: .watching)
        try store.upsertLibraryEntry(details: b, watchType: .watching)
        let other = try store.titleSources(details: a).last?.id == id(a) ? a : b
        try store.setEpisodesWatched(details: other, episodes: other.episodes, watched: true)
        XCTAssertEqual(try store.watchType(details: a), .completed)
        XCTAssertEqual(try store.items(withWatchType: .completed).count, 1)
        XCTAssertNil(try store.item(id: id(other))?.watchType, "the status stays with the title")
    }

    // MARK: Merging a backup into titles that are here

    /// A row whose title-level fields were changed at `time`.
    private func edited(_ id: String, mergedInto primary: String? = nil, status: WatchType?, at time: TimeInterval) -> BackupDocument.Item {
        var item = row(id, mergedInto: primary)
        let date = Date(timeIntervalSince1970: time)
        item.watchTypeRaw = status?.rawValue ?? -1
        item.lastUpdated = date
        item.watchTypeUpdatedAt = date
        item.favoriteUpdatedAt = date
        item.ratingUpdatedAt = date
        item.noteUpdatedAt = date
        return item
    }

    private func restoredStore(with items: [BackupDocument.Item]) throws -> LibraryStore {
        let store = LibraryStore(inMemory: true)
        try store.importSnapshot(.init(items: items, episodes: [], playback: []), mode: .replace)
        return store
    }

    func testAMergedBackupAlsoMergesATitleThatIsHereAlready() throws {
        var mine = edited("b", status: .watching, at: 100)
        mine.userNote = "mine"
        let store = try restoredStore(with: [mine])
        try store.importSnapshot(.init(items: [edited("a", status: .planToWatch, at: 200), edited("b", mergedInto: "a", status: nil, at: 200)],
                                       episodes: [], playback: []), mode: .merge)
        XCTAssertEqual(try store.items(withWatchType: nil).map(\.id), ["a"], "one title, as in the backup")
        XCTAssertEqual(try store.titleSources(itemID: "b").map(\.id), ["a", "b"])
        let title = try XCTUnwrap(store.item(id: "a"))
        XCTAssertEqual(title.watchType, .watching, "its status here isn't lost")
        XCTAssertEqual(title.userNote, "mine")
        XCTAssertNil(try store.item(id: "b")?.watchType)
    }

    func testABackupsNewerStatusReachesTheTitleItsSourceBelongsToHere() throws {
        let store = try restoredStore(with: [edited("a", status: .watching, at: 100), edited("b", mergedInto: "a", status: nil, at: 100)])
        var newer = edited("b", status: .completed, at: 200)
        newer.userRating = 5
        newer.userNote = "from the other Mac"
        try store.importSnapshot(.init(items: [newer], episodes: [], playback: []), mode: .merge)
        let title = try XCTUnwrap(store.item(id: "a"))
        XCTAssertEqual(title.watchType, .completed)
        XCTAssertEqual(title.userRating, 5)
        XCTAssertEqual(title.userNote, "from the other Mac")
        XCTAssertNil(try store.item(id: "b")?.watchType, "a source holds nothing of its own")
        XCTAssertEqual(try store.item(id: "b")?.mergedIntoID, "a")
    }

    func testALinkOfTheBackupNeverHidesOrSplitsATitle() throws {
        // Its title isn't in the backup.
        let alone = try restoredStore(with: [edited("b", status: .watching, at: 100)])
        try alone.importSnapshot(.init(items: [edited("b", mergedInto: "gone", status: nil, at: 200)], episodes: [], playback: []), mode: .merge)
        XCTAssertEqual(try alone.items(withWatchType: .watching).map(\.id), ["b"])

        // The same two sources, the other one in front.
        let turned = try restoredStore(with: [edited("b", status: .watching, at: 100), edited("a", mergedInto: "b", status: nil, at: 100)])
        try turned.importSnapshot(.init(items: [edited("a", status: .onHold, at: 200), edited("b", mergedInto: "a", status: nil, at: 200)],
                                        episodes: [], playback: []), mode: .merge)
        XCTAssertEqual(try turned.titleSources(itemID: "a").map(\.id), ["b", "a"])
        XCTAssertEqual(try turned.items(withWatchType: nil).map(\.id), ["b"])
        XCTAssertEqual(try turned.item(id: "b")?.watchType, .onHold, "the newer status counts for the title")

        // The user took it apart here.
        var apart = edited("b", status: .watching, at: 100)
        apart.keptSeparate = true
        let separated = try restoredStore(with: [apart, edited("a", status: .watching, at: 100)])
        try separated.importSnapshot(.init(items: [edited("a", status: .watching, at: 100), edited("b", mergedInto: "a", status: nil, at: 200)],
                                           episodes: [], playback: []), mode: .merge)
        XCTAssertEqual(Set(try separated.items(withWatchType: .watching).map(\.id)), ["a", "b"])
    }

    private func row(_ id: String, mergedInto primary: String?) -> BackupDocument.Item {
        var item = BackupDocument.Item(id: id, title: "Title \(id)", posterURL: nil, bannerURL: nil, providerName: "P",
            providerURL: "https://p.invalid/\(id)", mediaType: "TvSeries", watchTypeRaw: WatchType.watching.rawValue, isFavorite: false,
            lastEpisodeData: nil, lastSeason: nil, lastEpisode: nil, progressSeconds: 0, totalDurationSeconds: 0,
            lastUpdated: Date(timeIntervalSince1970: 100), createdAt: Date(timeIntervalSince1970: 50), knownEpisodeCount: 0,
            userNote: nil, userRating: 0, providerID: "p-\(id)")
        item.mergedIntoID = primary
        return item
    }

    func testARestoredSourceFollowsItsTitleToTheOneThatIsShown() throws {
        let store = LibraryStore(inMemory: true)
        try store.importSnapshot(.init(items: [row("b", mergedInto: "c"), row("c", mergedInto: nil)], episodes: [], playback: []),
                                 mode: .replace)
        // In the backup the title was "b"; here "b" is itself a source of "c".
        try store.importSnapshot(.init(items: [row("a", mergedInto: "b"), row("b", mergedInto: nil)], episodes: [], playback: []),
                                 mode: .merge)
        XCTAssertEqual(try store.items(withWatchType: nil).map(\.id), ["c"])
        XCTAssertEqual(Set(try store.titleSources(itemID: "a").map(\.id)), ["a", "b", "c"])
        XCTAssertEqual(try store.item(id: "a")?.mergedIntoID, "c")
    }

    func testRestoredLinksThatLeadNowhereHideNoTitle() throws {
        let store = LibraryStore(inMemory: true)
        try store.importSnapshot(.init(items: [row("x", mergedInto: "y"), row("y", mergedInto: "x"), row("self", mergedInto: "self"),
                                               row("lost", mergedInto: "gone"), row("source", mergedInto: "lost")],
                                       episodes: [], playback: []), mode: .replace)
        XCTAssertEqual(Set(try store.items(withWatchType: nil).map(\.id)), ["x", "y", "self", "lost"])
        XCTAssertEqual(try store.item(id: "source")?.mergedIntoID, "lost")
    }

    func testTitleNormalisation() {
        XCTAssertEqual(LibraryStore.normalizedTitle("Amélie (2001)"), "amelie")
        XCTAssertEqual(LibraryStore.normalizedTitle("Spider-Man: Brand New Day"), "spider man brand new day")
        XCTAssertEqual(LibraryStore.normalizedTitle("2012"), "2012", "a title that is only a year keeps it")
        XCTAssertNil(LibraryStore.typeFamily("Live"))
        XCTAssertEqual(LibraryStore.typeFamily("AnimeMovie"), LibraryStore.typeFamily("Movie"))
        XCTAssertEqual(LibraryStore.typeFamily("Anime"), LibraryStore.typeFamily("TvSeries"))
    }
}
