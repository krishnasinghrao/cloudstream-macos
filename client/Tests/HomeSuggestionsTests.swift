import SwiftData
import SwiftUI
import XCTest
@testable import CloudStream

/// Suggestions end to end (ADR-0027): what the store keeps for them, what the
/// reader makes of it, how the service keeps Home steady, and Home itself.
@MainActor
final class HomeSuggestionsTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 1_798_000_000)

    private func makeStore() -> LibraryStore {
        let store = LibraryStore(inMemory: true)
        store.mutationClock = { [unowned self] in clock }
        return store
    }

    private func details(_ name: String, type: String = "Movie", year: Int? = 2015, genres: [String] = ["Science Fiction"],
                         plot: String? = "A crew crosses the galaxy.", provider: String = "p1", url: String? = nil,
                         episodes: Int = 0, similar: [String] = []) -> DetailsDto {
        var details = DetailsDto(
            provider: "Provider", providerId: provider, url: url ?? "https://a.test/\(name)", name: name, type: type,
            posterUrl: "https://img.test/\(name).jpg", backgroundPosterUrl: "https://img.test/\(name)-wide.jpg", logoUrl: nil,
            plot: plot, year: year, durationMinutes: 110, score: 78, tags: genres,
            actors: [ActorDto(name: "First Actor", role: nil, image: nil)], contentRating: "PG-13", comingSoon: false,
            episodes: (0..<episodes).map {
                EpisodeDto(data: "\(name)-e\($0 + 1)", name: nil, season: 1, episode: $0 + 1, posterUrl: nil, description: nil,
                           score: nil, date: nil, runTimeMinutes: nil, audio: nil)
            }, movieData: nil)
        details.recommendations = similar.map {
            SearchResultDto(name: $0, url: "https://a.test/\($0)", provider: "Provider", providerId: provider, type: type,
                            posterUrl: nil, quality: nil, score: nil, language: nil, episodes: nil, year: nil, isMovie: type == "Movie")
        }
        return details
    }

    private func preview(_ full: DetailsDto) -> DetailsDto {
        DetailsDto(provider: full.provider, providerId: full.providerId, url: full.url, name: full.name, type: full.type,
                   posterUrl: full.posterUrl, backgroundPosterUrl: full.posterUrl, logoUrl: nil, plot: nil, year: full.year,
                   durationMinutes: nil, score: 50, tags: [], actors: [], contentRating: nil, comingSoon: false, episodes: [], movieData: nil)
    }

    private func rows<T: PersistentModel>(_ type: T.Type, in store: LibraryStore) throws -> [T] {
        try ModelContext(try XCTUnwrap(store.container)).fetch(FetchDescriptor<T>())
    }

    private func read(_ store: LibraryStore, installed: Set<String>? = nil, homepage: [SearchResultDto] = []) throws -> RecommendationReader.Input {
        try RecommendationReader.read(try XCTUnwrap(store.recommendationStores), installed: installed, homepage: homepage,
                                      now: clock, calendar: RecommendationFixtures.calendar)
    }

    // MARK: What the store keeps

    func testAProviderPageLeavesItsFactsAndAPreviewLeavesNone() throws {
        let store = makeStore()
        let arrival = details("Arrival", similar: ["Contact"])
        try store.upsertLibraryEntry(details: preview(arrival), watchType: .planToWatch)
        XCTAssertTrue(try rows(TitleFacts.self, in: store).isEmpty, "a card knows nothing about the title")
        XCTAssertEqual(try store.titlesNeedingMetadata(includeTMDb: false).map(\.needsProvider), [true])

        try store.acknowledgeEpisodes(details: arrival)
        let facts = try XCTUnwrap(rows(TitleFacts.self, in: store).first)
        XCTAssertEqual(facts.genres, ["Science Fiction"])
        XCTAssertEqual(facts.people, ["First Actor"])
        XCTAssertEqual(facts.backdropURL, "https://img.test/Arrival-wide.jpg")
        XCTAssertEqual(facts.similar, ["contact|movie|"])
        XCTAssertEqual(facts.score, 78)
        XCTAssertTrue(try store.titlesNeedingMetadata(includeTMDb: false).isEmpty)

        // A page that leaves something out does not erase it, and facts alone
        // redraw nothing.
        let version = store.version
        try store.acknowledgeEpisodes(details: details("Arrival", genres: ["Drama"], plot: nil))
        let updated = try XCTUnwrap(rows(TitleFacts.self, in: store).first)
        XCTAssertEqual(updated.genres, ["Drama"])
        XCTAssertEqual(updated.plot, "A crew crosses the galaxy.")
        XCTAssertEqual(store.version, version)
    }

    func testATitleFiledBeforeFactsWereKeptIsLoadedOnceMore() throws {
        let store = makeStore()
        try store.upsertLibraryEntry(details: details("Old"), watchType: .planToWatch)
        try store.acknowledgeEpisodes(details: details("Old"))
        let context = ModelContext(try XCTUnwrap(store.container))
        let row = try XCTUnwrap(context.fetch(FetchDescriptor<StoredMediaItem>()).first)
        row.factsAt = nil
        try context.save()
        XCTAssertEqual(try store.titlesNeedingMetadata(includeTMDb: false).map(\.title), ["Old"])
    }

    func testATitlePlayedButNeverSavedIsLearnedFromToo() throws {
        let store = makeStore()
        try store.recordProgress(details: preview(details("Played")), episode: nil, progressSeconds: 900, totalDurationSeconds: 6000)
        XCTAssertEqual(try store.titlesNeedingMetadata(includeTMDb: true).map { [$0.needsProvider, $0.needsTMDb] }, [[true, false]])
        try store.recordProgress(details: details("Played"), episode: nil, progressSeconds: 1000, totalDurationSeconds: 6000)
        XCTAssertTrue(try store.titlesNeedingMetadata(includeTMDb: true).isEmpty, "the page it was played from said what it is")
    }

    func testANewPlotIsReadAgain() throws {
        let store = makeStore()
        try store.upsertLibraryEntry(details: details("A"), watchType: .planToWatch)
        let waiting = try store.plotsWithoutVector(limit: 10)
        XCTAssertEqual(waiting.map(\.plot), ["A crew crosses the galaxy."])
        try store.savePlotVectors([(waiting[0].itemID, waiting[0].plot, Data([1, 2]))])
        XCTAssertTrue(try store.plotsWithoutVector(limit: 10).isEmpty)
        try store.upsertLibraryEntry(details: details("A", plot: "Another story."), watchType: .planToWatch)
        XCTAssertEqual(try store.plotsWithoutVector(limit: 10).map(\.plot), ["Another story."])
        try store.savePlotVectors([(waiting[0].itemID, waiting[0].plot, Data([1, 2]))])
        XCTAssertEqual(try store.plotsWithoutVector(limit: 10).count, 1, "a vector of the old words is not kept")
    }

    func testOpenedPagesAreRememberedOncePerVisitAndForgottenWithTheHistory() throws {
        let store = makeStore()
        let page = details("Seen Once")
        try store.recordOpen(details: page)
        clock += 60
        try store.recordOpen(details: page)
        XCTAssertEqual(try rows(TitleSignal.self, in: store).map(\.opens), [1], "coming straight back is the same visit")
        clock += 86_400
        try store.recordOpen(details: page)

        let title = try XCTUnwrap(read(store).titles.first)
        XCTAssertEqual(title.origin, .visit)
        XCTAssertEqual(title.opens, 2)
        XCTAssertEqual(title.genres, ["Science Fiction"])
        XCTAssertEqual(title.sources.first?.url, page.url)
        XCTAssertTrue(try store.isEmptyLibrary(), "looking at a title does not save it")
        let shelf = try store.createPage(named: "Someday")
        XCTAssertTrue(try store.isEmptyLibrary(), "nor does an empty page")
        try store.setPageMembership(pageID: shelf, details: page, isMember: true)
        XCTAssertFalse(try store.isEmptyLibrary(), "a title on a page is no new user's library")
        try store.setPageMembership(pageID: shelf, details: page, isMember: false)

        try store.upsertLibraryEntry(details: details("Saved"), watchType: .planToWatch)
        try store.clearAllWatchHistory()
        XCTAssertTrue(try rows(TitleSignal.self, in: store).isEmpty)
        XCTAssertEqual(try rows(TitleFacts.self, in: store).count, 1, "only the saved title is still known")
    }

    func testAResetForgetsWhatOpenedPagesSaid() throws {
        let store = makeStore()
        try store.upsertLibraryEntry(details: details("Saved"), watchType: .planToWatch)
        try store.acknowledgeEpisodes(details: details("Saved"))
        try store.recordOpen(details: details("Only Opened"))
        XCTAssertEqual(try rows(TitleFacts.self, in: store).count, 2)
        try store.resetRecommendationSignals()
        XCTAssertTrue(try rows(TitleSignal.self, in: store).isEmpty)
        XCTAssertEqual(try rows(TitleFacts.self, in: store).map(\.itemID), [LibraryStore.itemID(for: details("Saved"))])
    }

    func testVisitsAreBounded() throws {
        let store = makeStore()
        for index in 0..<(LibraryStore.visitLimit + 1) {
            clock += 1
            try store.recordOpen(details: details("T\(index)"))
        }
        try store.pruneVisits()
        let kept = try rows(TitleSignal.self, in: store)
        XCTAssertLessThanOrEqual(kept.count, LibraryStore.visitLimit)
        XCTAssertFalse(kept.contains { $0.name == "T0" }, "the oldest go first")
        XCTAssertEqual(Set(try rows(TitleFacts.self, in: store).map(\.itemID)), Set(kept.map(\.itemID)), "their facts go with them")
    }

    func testATitleTakenOutOfTheLibraryIsNotBroughtBackForHavingBeenOpened() throws {
        let store = makeStore()
        try store.upsertLibraryEntry(details: details("Gone"), watchType: .planToWatch)
        try store.recordOpen(details: details("Gone"))
        clock += 60
        try store.removeFromLibrary(details: details("Gone"))
        XCTAssertEqual(try XCTUnwrap(read(store).titles.first).opens, 0)
    }

    func testSuggestionsCountOnceADayAndNeverChangeTheSameDay() throws {
        let signal = TitleSignal(itemID: "a")
        XCTAssertTrue(signal.markShown(day: 1, now: clock))
        XCTAssertFalse(signal.markShown(day: 1, now: clock))
        XCTAssertEqual(signal.exposure(day: 1, now: clock), 0)
        let later = clock.addingTimeInterval(TitleSignal.shownHalfLife)
        XCTAssertEqual(signal.exposure(day: 2, now: later), 0.5, accuracy: 0.001)
        XCTAssertTrue(signal.markShown(day: 2, now: later))
        XCTAssertEqual(signal.exposure(day: 2, now: later), 0.5, accuracy: 0.001)
    }

    func testIdentityMigrationCarriesFactsAndSignals() throws {
        let store = makeStore()
        var legacy = details("Moved")
        legacy.providerId = nil
        try store.upsertLibraryEntry(details: legacy, watchType: .planToWatch)
        try store.recordOpen(details: legacy)
        try store.migrateProviderIdentities(providers: [.init(id: "p1", name: "Provider")])
        let id = try XCTUnwrap(try store.items(withWatchType: .planToWatch).first).id
        XCTAssertEqual(id, LibraryIdentity.remote(providerID: "p1", url: legacy.url))
        XCTAssertEqual(try rows(TitleFacts.self, in: store).map(\.itemID), [id])
        XCTAssertEqual(try rows(TitleSignal.self, in: store).map(\.itemID), [id])
    }

    // MARK: What the reader makes of it

    func testTheReaderPutsEverythingKnownAboutATitleTogether() throws {
        let store = makeStore()
        let show = details("Show", type: "TvSeries", episodes: 3)
        try store.upsertLibraryEntry(details: show, watchType: .watching)
        try store.acknowledgeEpisodes(details: show)
        try store.setUserRating(details: show, rating: 4)
        try store.setUserNote(details: show, note: "Watch with friends")
        try store.setEpisodesWatched(details: show, episodes: Array(show.episodes.prefix(2)), watched: true)
        let page = try store.createPage(named: "Weekend")
        try store.setPageMembership(pageID: page, details: show, isMember: true)

        var title = try XCTUnwrap(read(store).titles.first)
        XCTAssertEqual(title.status, .watching)
        XCTAssertEqual(title.rating, 4)
        XCTAssertTrue(title.hasNote)
        XCTAssertEqual(title.watchedEpisodes, 2)
        XCTAssertFalse(title.isFinished)
        XCTAssertEqual(title.pages.map(\.name), ["Weekend"])
        XCTAssertEqual(title.backdropURL, "https://img.test/Show-wide.jpg")
        XCTAssertEqual(title.sources.count, 1)

        try store.setEpisodesWatched(details: show, episodes: show.episodes, watched: true)
        title = try XCTUnwrap(read(store).titles.first)
        XCTAssertTrue(title.isFinished, "watched to its last episode")
    }

    func testAFilmOfAnyTypeIsFinishedOnceWatched() throws {
        let store = makeStore()
        let film = details("Free Climb", type: "Documentary")
        try store.recordOpen(details: film)
        try store.recordProgress(details: film, episode: nil, progressSeconds: 5520, totalDurationSeconds: 6000)
        let input = try read(store)
        let title = try XCTUnwrap(input.titles.first)
        XCTAssertTrue(title.isFinished)
        XCTAssertFalse(title.hasResumePoint, "92% is watched here too")
        XCTAssertTrue(RecommendationEngine(model: TasteModel(titles: input.titles, now: clock)).home().isEmpty)
    }

    /// A finished download of `details`, in the shared list and the library.
    private func addDownload(_ details: DetailsDto, label: String, to store: LibraryStore) throws -> DetailsDto {
        let id = UUID(), path = "/fixture/\(id.uuidString).mkv"
        try store.upsertDownloadRecord(id: id, title: details.name, episodeLabel: label, provider: details.provider, episodeData: "data",
                                       destinationPath: path, statusRaw: 4, providerID: details.providerId)
        try store.markDownloaded(downloadID: id, provider: details.provider, url: path, title: details.name)
        return store.detailsPreview(for: try XCTUnwrap(store.item(id: LibraryIdentity.localDownload(id))))
    }

    func testADownloadCountsForItsOwnTitleAndSoDoesWatchingIt() throws {
        let store = makeStore()
        let old = details("Dune", year: 1984, provider: "p1"), new = details("Dune", year: 2021, provider: "p2")
        let show = details("Fargo", type: "TvSeries", episodes: 3)
        for title in [old, new, show] {
            try store.upsertLibraryEntry(details: title, watchType: .planToWatch)
            try store.acknowledgeEpisodes(details: title)
        }
        let film = try addDownload(new, label: DownloadRecord.filmLabel, to: store)
        let episode = try addDownload(show, label: "S1, E1", to: store)
        let otherFargo = try addDownload(details("Fargo", year: 1996), label: DownloadRecord.filmLabel, to: store)
        func title(_ details: DetailsDto) throws -> RecommendationTitle {
            try XCTUnwrap(read(store).titles.first { $0.id == LibraryStore.itemID(for: details) })
        }
        XCTAssertTrue(try title(new).isDownloaded && title(new).isUntouched)
        XCTAssertFalse(try title(old).isDownloaded, "another film of the same name")

        clock += 60
        try store.recordProgress(details: film, episode: nil, progressSeconds: 5900, totalDurationSeconds: 6000)
        try store.recordProgress(details: episode, episode: nil, progressSeconds: 3500, totalDurationSeconds: 3600)
        try store.recordProgress(details: otherFargo, episode: nil, progressSeconds: 5900, totalDurationSeconds: 6000)
        XCTAssertTrue(try title(new).isFinished, "watched from Downloads is watched")
        XCTAssertEqual(try title(new).lastActivity, clock)
        XCTAssertTrue(try title(show).isDownloaded)
        XCTAssertFalse(try title(show).isUntouched)
        XCTAssertFalse(try title(show).isFinished, "neither one episode nor the film of that name is the show")

        // By type too, for titles whose page was never opened.
        let heist = details("Heist", year: 1995), series = details("Heist", type: "TvSeries", year: 2017, url: "https://a.test/heist-series")
        for title in [heist, series] { try store.upsertLibraryEntry(details: title, watchType: .planToWatch) }
        _ = try addDownload(series, label: "S1, E1", to: store)
        XCTAssertFalse(try title(heist).isDownloaded, "an episode is no film")
        let heistFile = try addDownload(heist, label: DownloadRecord.filmLabel, to: store)
        try store.recordProgress(details: heistFile, episode: nil, progressSeconds: 5900, totalDurationSeconds: 6000)
        XCTAssertTrue(try title(heist).isFinished)
        XCTAssertFalse(try title(series).isFinished)
    }

    func testThePositionSaidIsTheOnePlayWouldStartAt() throws {
        let store = makeStore()
        let gone = details("Show", type: "TvSeries", provider: "p1", url: "https://a.test/show", episodes: 6)
        let left = details("Show", type: "TvSeries", provider: "p2", url: "https://b.test/show", episodes: 6)
        try store.recordProgress(details: gone, episode: gone.episodes[3], progressSeconds: 600, totalDurationSeconds: 3000)
        try store.upsertLibraryEntry(details: gone, watchType: .watching)
        try store.upsertLibraryEntry(details: left, watchType: .watching)
        let both = try read(store, installed: ["p1", "p2"]).titles
        XCTAssertEqual(both.map(\.playLabel), ["Resume S1 · E4"])
        let title = try XCTUnwrap(read(store, installed: ["p2"]).titles.first)
        XCTAssertEqual(title.sources.map(\.providerID), ["p2"])
        XCTAssertEqual(title.playLabel, "Play", "that source was never played")
        XCTAssertNil(title.positionLabel)
        XCTAssertFalse(title.isUntouched, "and the title was")
    }

    func testOnlyInstalledProvidersCanBeSuggestedAndKnownTitlesAppearOnce() throws {
        let store = makeStore()
        try store.upsertLibraryEntry(details: details("Saved"), watchType: .planToWatch)
        let result = SearchResultDto(name: "Saved", url: "https://b.test/saved", provider: "Other", providerId: "p2", type: "Movie",
                                     posterUrl: nil, quality: nil, score: nil, language: nil, episodes: nil, year: 2016, isMovie: true)
        XCTAssertEqual(try read(store, homepage: [result]).titles.count, 1, "a homepage copy of a saved title adds nothing")
        XCTAssertEqual(try read(store, installed: ["p1"]).titles.first?.sources.count, 1)
        XCTAssertEqual(try read(store, installed: ["p2"]).titles.first?.sources.count, 0)
    }

    // MARK: The service

    private func fill(_ store: LibraryStore, count: Int = 40) throws {
        for (index, title) in RecommendationFixtures.catalogue.prefix(count).enumerated() {
            let page = details(title.name, type: title.mediaType, year: title.year, genres: title.genres, plot: title.plot)
            clock = RecommendationFixtures.ago(Double(120 - index))
            try store.upsertLibraryEntry(details: page, watchType: index % 4 == 0 ? .completed : .planToWatch)
            if index % 4 == 0 { try store.setUserRating(details: page, rating: 5) }
        }
        clock = RecommendationFixtures.now
    }

    private func makeService(_ store: LibraryStore, embed: @escaping RecommendationService.Embed = { _ in nil }) throws -> RecommendationService {
        let name = "cloudstream-suggestions-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(AppEnvironment.scratchDefaults(name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return RecommendationService(library: store, defaults: defaults, embed: embed, homepage: { [] },
                                     now: { RecommendationFixtures.now }, calendar: RecommendationFixtures.calendar)
    }

    private func trigger(_ store: LibraryStore, _ service: RecommendationService, installed: Set<String>? = nil) -> RecommendationService.Trigger {
        .init(library: store.version, facts: store.factsVersion, profile: store.profileGeneration, revision: service.revision, installed: installed,
              homepage: nil, enabled: true, locked: false)
    }

    func testHomeKeepsItsOrderAndDropsWhatWasTurnedDown() async throws {
        let store = makeStore()
        try fill(store)
        let service = try makeService(store)
        XCTAssertFalse(service.isReady)
        XCTAssertTrue(service.expectsHero, "titles to suggest: the first launch keeps the hero's place too")
        await service.refresh(trigger(store, service))
        XCTAssertTrue(service.isReady)
        XCTAssertFalse(service.expectsHero, "nothing left to wait for")
        let first = service.plan
        XCTAssertEqual(first.hero.count, RecommendationEngine.heroLimit)
        XCTAssertFalse(first.rows.isEmpty)
        XCTAssertLessThanOrEqual(first.rows.count, RecommendationEngine.themeLimit + 1)

        // Nothing changed: nothing is worked out again.
        await service.refresh(trigger(store, service))
        XCTAssertEqual(service.computations, 1)

        let refused = try XCTUnwrap(first.hero.first)
        try service.dismiss(refused.title)
        XCTAssertFalse(service.plan.ids.contains(refused.id), "it leaves at once")
        XCTAssertTrue(service.hidden.contains(refused.id))
        await service.refresh(trigger(store, service))
        XCTAssertEqual(service.computations, 2)
        XCTAssertFalse(service.plan.ids.contains(refused.id))
        XCTAssertEqual(Array(service.plan.hero.map(\.id).prefix(4)), first.hero.dropFirst().map(\.id), "the others stay in place")
        XCTAssertNotNil(try store.item(id: refused.id), "the title stays in the library")

        try service.allow(refused.title)
        try service.reset()
        await service.refresh(trigger(store, service))
        XCTAssertEqual(service.plan.hero.map(\.id), first.hero.map(\.id), "a reset starts from the same library")
    }

    /// The page must not make room for a hero that doesn't come.
    func testAnEmptyOrUnreadableLibraryKeepsNoPlaceForAHero() async throws {
        let store = makeStore()
        let empty = try makeService(store)
        XCTAssertFalse(empty.expectsHero)

        try fill(store, count: 15)
        let service = try makeService(store)
        XCTAssertTrue(service.expectsHero)
        store.suspendProfileAfterStartupFailure(URLError(.cannotOpenFile))
        XCTAssertFalse(service.expectsHero, "not a single title can be read")
        await service.refresh(trigger(store, service))
        XCTAssertFalse(service.expectsHero)
    }

    /// A small library's hero comes from the provider's saved page: the first
    /// answer must know it, or the hero's place closes and opens again.
    func testTheFirstAnswerKnowsTheSavedHomepage() async throws {
        let store = makeStore()
        let page = (0..<12).map { index in
            SearchResultDto(name: "Homepage \(index)", url: "https://a.test/home/\(index)", provider: "Fixture", providerId: "p1", type: "Movie",
                            posterUrl: "https://a.test/\(index).jpg", quality: nil, score: 70, language: nil, episodes: nil, year: 2020, isMovie: true)
        }
        let defaults = try XCTUnwrap(AppEnvironment.scratchDefaults("cloudstream-homepage-\(UUID().uuidString)"))
        let service = RecommendationService(library: store, defaults: defaults, embed: { _ in nil }, homepage: { page },
                                            now: { RecommendationFixtures.now }, calendar: RecommendationFixtures.calendar)
        var trigger = trigger(store, service)
        trigger.usesHomepage = true
        await service.refresh(trigger)
        XCTAssertFalse(service.plan.hero.isEmpty, "before the page itself is on screen")
    }

    func testAnAnswerThatDoesNotKnowOfARefusalYetDoesNotBringItBack() async throws {
        let store = makeStore()
        try fill(store, count: 15)
        let service = try makeService(store)
        await service.refresh(trigger(store, service))
        let refused = try XCTUnwrap(service.plan.hero.first)
        try service.dismiss(refused.title)
        // As read by a run that began before the click.
        try store.setSuggested(true, title: refused.title)
        await service.refresh(trigger(store, service))
        XCTAssertEqual(service.computations, 2)
        XCTAssertFalse(service.plan.ids.contains(refused.id))
    }

    func testATitlePageAsksAgainOnlyWhenTheLibraryChanged() async throws {
        let store = makeStore()
        try fill(store)
        let service = try makeService(store)
        await service.refreshIfLibraryChanged(trigger(store, service, installed: ["p1"]))
        XCTAssertEqual(service.computations, 1, "none yet: worked out for the page")

        let page = details("Contact", year: 1997, genres: ["Science Fiction", "Drama"], plot: "A scientist hears a signal from aliens in space.")
        try store.recordOpen(details: page)
        await service.refreshIfLibraryChanged(trigger(store, service, installed: ["p1"]))
        XCTAssertEqual(service.computations, 1, "opening a page is no reason")

        func own() async -> [RecommendationTitle] {
            await service.related(to: page).compactMap { if case .own(let pick, _) = $0 { pick.title } else { nil } }
        }
        let before = await own()
        let dropped = try XCTUnwrap(before.first { $0.status == .planToWatch })
        try store.setWatchType(itemIDs: [dropped.id], watchType: .dropped)
        await service.refreshIfLibraryChanged(trigger(store, service, installed: ["p1"]))
        XCTAssertEqual(service.computations, 2)
        let after = await own()
        XCTAssertFalse(after.contains { $0.id == dropped.id }, "dropped titles are left out")
    }

    func testATitlePageAsksAgainForAnotherSetOfExtensions() async throws {
        let store = makeStore()
        try store.upsertLibraryEntry(details: details("Only One"), watchType: .planToWatch)
        let service = try makeService(store)
        for (installed, computations) in [("p1", 1), ("p1", 1), ("p2", 2)] {
            await service.refreshIfLibraryChanged(trigger(store, service, installed: [installed]))
            XCTAssertEqual(service.computations, computations, "other titles can be opened with others")
        }
    }

    /// A day that turned, or anything else that changed, behind the lock.
    func testUnlockingAsksAgain() async throws {
        let store = makeStore()
        try fill(store, count: 15)
        let service = try makeService(store)
        let preferences = UserPreferences.shared, lock = AppLock.shared
        let wasRequired = preferences.requireUnlock, oldAuthenticator = lock.authenticator
        preferences.requireUnlock = true
        lock.authenticator = { _ in .success(()) } // the lock screen asks by itself once it shows
        lock.lockIfEnabled(reason: "test")
        XCTAssertTrue(lock.isLocked)
        service.dayChanged()
        let locked = service.trigger(appState: .shared)
        await service.refresh(locked)
        XCTAssertEqual(service.computations, 0, "nothing is worked out behind the lock")
        await lock.unlock()
        lock.authenticator = oldAuthenticator
        preferences.requireUnlock = wasRequired
        let unlocked = service.trigger(appState: .shared)
        XCTAssertNotEqual(unlocked, locked, "the screen's task runs again")
        await service.refresh(unlocked)
        XCTAssertEqual(service.computations, 1)
    }

    /// Two screens, or a change while the first answer is worked out.
    func testRefreshesAtTheSameTimeTakeTurns() async throws {
        let store = makeStore()
        try fill(store)
        let service = try makeService(store)
        let wanted = trigger(store, service)
        let refreshes = (0..<4).map { _ in Task { await service.refresh(wanted) } }
        for refresh in refreshes { await refresh.value }
        XCTAssertTrue(service.isReady)
        XCTAssertEqual(service.computations, 1, "the others found the answer there")
    }

    func testAnotherProfilesSuggestionsAreNeverShown() async throws {
        let store = makeStore()
        try fill(store)
        let service = try makeService(store)
        await service.refresh(trigger(store, service))
        XCTAssertFalse(service.plan.isEmpty)
        try store.activateProfileStore(named: "CloudStreamMac-Profile-suggestions-\(UUID().uuidString)")
        XCTAssertTrue(service.plan.isEmpty)
        XCTAssertFalse(service.isReady)
        await service.refresh(trigger(store, service))
        XCTAssertTrue(service.isReady)
        XCTAssertTrue(service.plan.isEmpty, "the new profile has saved nothing")
    }

    func testShownSuggestionsAreCountedForTomorrow() async throws {
        let store = makeStore()
        try fill(store)
        let service = try makeService(store)
        await service.refresh(trigger(store, service))
        let id = try XCTUnwrap(service.plan.hero.first?.id)
        service.noteShown(id)
        service.noteShown(id)
        let version = store.version
        service.flushShown(profile: store.profileGeneration)
        XCTAssertEqual(try rows(TitleSignal.self, in: store).map(\.itemID), [id])
        XCTAssertEqual(store.version, version, "counting redraws nothing")
    }

    func testTitlePagesBlendTheProvidersListWithTheLibrary() async throws {
        let store = makeStore()
        try fill(store)
        let service = try makeService(store)
        var page = details("Contact", year: 1997, genres: ["Science Fiction", "Drama"], plot: "A scientist hears a signal from aliens in space.",
                           similar: ["Unknown One", "Unknown Two"])
        let alone = await service.related(to: page)
        XCTAssertEqual(alone, [.provider(0), .provider(1)], "before ours are ready the provider's stand alone")
        await service.refresh(trigger(store, service))
        let blended = await service.related(to: page)
        XCTAssertTrue(blended.contains(.provider(0)) && blended.contains(.provider(1)))
        XCTAssertGreaterThan(blended.count, 2)
        page.recommendations = nil
        let own = await service.related(to: page)
        XCTAssertGreaterThanOrEqual(own.count, MoreLikeThisSection.minimumOwn)
        XCTAssertEqual(MoreLikeThisSection.shown(own, listed: 0).count, own.count)
        XCTAssertTrue(MoreLikeThisSection.shown(Array(own.prefix(2)), listed: 0).isEmpty, "two titles are no row")
        XCTAssertEqual(MoreLikeThisSection.shown(nil, listed: 2), [.provider(0), .provider(1)])
        XCTAssertFalse(MoreLikeThisSection.shown(own, listed: 0, hidden: [own[0].id]).contains(own[0]))
    }

    func testTheInstalledProvidersOfTheLastLaunchHoldUntilTheEngineAnswers() async throws {
        let store = makeStore()
        try fill(store)
        let service = try makeService(store)
        await service.refresh(trigger(store, service, installed: ["elsewhere"]))
        XCTAssertTrue(service.plan.isEmpty, "nothing saved can be opened")
        await service.refresh(trigger(store, service, installed: nil))
        XCTAssertTrue(service.plan.isEmpty, "not known yet is not all of them")
        await service.refresh(trigger(store, service, installed: ["p1"]))
        XCTAssertFalse(service.plan.isEmpty)
    }

    func testLargerLibrariesAreWorkedOutLessOften() {
        XCTAssertEqual(RecommendationService.pause(afterCost: .milliseconds(5)), .milliseconds(400))
        XCTAssertEqual(RecommendationService.pause(afterCost: .milliseconds(200)), .seconds(4))
        XCTAssertEqual(RecommendationService.pause(afterCost: .seconds(5)), RecommendationService.longestPause)
    }

    // MARK: Plot vectors

    func testPlotVectorsKeepDirectionsAndSkipWhatTheyCannotRead() throws {
        XCTAssertEqual(PlotEmbedder.quantized([0, 0]), Data())
        XCTAssertEqual(PlotEmbedder.quantized([3, -4]).map { Int8(bitPattern: $0) }, [127, -127])
        guard let vectors = PlotEmbedder.vectors(for: [
            "A crew of astronauts travels through space to save humanity.",
            "Explorers fly a spaceship to a distant planet.",
            "A baker falls in love with a florist in Paris.",
            "Ein Detektiv jagt einen Mörder durch die Straßen von Berlin.",
        ]) else { throw XCTSkip("This Mac has no English sentence model") }
        func likeness(_ a: Data, _ b: Data) -> Double {
            let (x, y) = (a.map { Double(Int8(bitPattern: $0)) }, b.map { Double(Int8(bitPattern: $0)) })
            func dot(_ l: [Double], _ r: [Double]) -> Double { zip(l, r).reduce(0) { $0 + $1.0 * $1.1 } }
            return dot(x, y) / (dot(x, x) * dot(y, y)).squareRoot()
        }
        XCTAssertGreaterThan(likeness(vectors[0], vectors[1]), likeness(vectors[0], vectors[2]))
        XCTAssertEqual(vectors[3], Data(), "another language has another space")
    }

    // MARK: Home

    func testCardsSayWhyOnlyWhereTheRowDoesNot() throws {
        var title = try XCTUnwrap(RecommendationFixtures.catalogue.first)
        title.year = 1982
        let pick = HomePick(title: title, reason: .becauseOf("Dune"))
        XCTAssertEqual(HomeSuggestionRow.subtitle(pick, in: .topPicks), "Because you liked Dune")
        XCTAssertEqual(HomeSuggestionRow.subtitle(pick, in: .genre("science fiction")), "Movie · 1982")
        XCTAssertEqual(title.playLabel, "Play")
        title.hasResumePoint = true
        title.positionLabel = "S1 · E4"
        XCTAssertEqual(title.playLabel, "Resume S1 · E4")
    }

    func testTheHeroTakesTheArtworksShapeInAnyWindow() {
        func size(_ width: CGFloat, _ height: CGFloat) -> CGSize { HomeHero.size(in: CGSize(width: width, height: height)) }
        XCTAssertEqual(size(1060, 800), CGSize(width: 1060, height: 596), "a new window shows the whole 16:9 picture")
        XCTAssertEqual(size(760, 600).height, 428, "the smallest window too")
        XCTAssertEqual(size(760, 1400).height, 428, "a tall window adds rows, not cropping")
        XCTAssertEqual(size(1700, 900).height, 900 - HomeHero.peek, "the next row stays in sight")
        XCTAssertEqual(size(600, 400).height, HomeHero.minimumHeight, "the text and its buttons always fit")
    }

    func testArtworkIsNeverCutToAStrip() {
        typealias Placement = HeroArtworkPlacement
        let wide = ArtworkGeometry(width: 1920, height: 1080), tall = ArtworkGeometry(width: 1000, height: 1500)
        let normal = CGSize(width: 1060, height: 596), strip = CGSize(width: 2300, height: 770)
        XCTAssertEqual(Placement.of(isBackdrop: true, shape: nil, in: normal), .fill, "no jump when the picture arrives")
        XCTAssertEqual(Placement.of(isBackdrop: true, shape: wide, in: normal), .fill)
        XCTAssertEqual(Placement.of(isBackdrop: false, shape: wide, in: normal), .fill, "a landscape poster is a backdrop")
        XCTAssertEqual(Placement.of(isBackdrop: true, shape: tall, in: normal), .poster(height: 416), "a portrait one is not")
        XCTAssertEqual(Placement.of(isBackdrop: false, shape: nil, in: normal), .poster(height: 416))
        XCTAssertEqual(Placement.of(isBackdrop: true, shape: wide, in: strip), .trailing(width: 1602))
    }

    /// The real Home screen, drawn off-screen in both appearances from a made
    /// up library with drawn artwork. The pictures are kept with the results.
    func testHomeRendersItsHeroAndRows() async throws {
        let store = LibraryStore.shared // in memory under tests
        try store.importSnapshot(.init(items: [], episodes: [], playback: []), mode: .replace)
        defer { _ = try? store.importSnapshot(.init(items: [], episodes: [], playback: []), mode: .replace) }
        let preferences = AppState.shared.preferences
        let discover = preferences.showDiscoverOnHome
        preferences.showDiscoverOnHome = false
        defer { preferences.showDiscoverOnHome = discover }
        try HomePreview.fill(store)

        let service = RecommendationService(library: store, defaults: try XCTUnwrap(AppEnvironment.scratchDefaults("cloudstream-home-preview")),
                                            embed: { _ in nil }, homepage: { [] })
        await service.refresh(service.trigger(appState: AppState.shared))
        let first = try XCTUnwrap(service.plan.hero.first)
        XCTAssertFalse(service.plan.rows.isEmpty)

        let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/results/home-previews", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var posterOnly = first.title
        posterOnly.backdropURL = nil
        let poster = HomePick(title: posterOnly, reason: first.reason)
        func home(_ width: CGFloat, _ height: CGFloat) -> (view: AnyView, size: NSSize) {
            (AnyView(HomeView(service: service)), NSSize(width: width, height: height))
        }
        let posterPage = HomePageSize()
        let scenes: [(name: String, dark: Bool, scene: (view: AnyView, size: NSSize))] = [
            ("dark", true, home(1060, 1500)), ("light", false, home(1060, 1500)), ("window", true, home(1060, 800)),
            ("smallest", true, home(760, 600)), ("wide", true, home(2300, 900)),
            ("poster", true, (AnyView(HomeHero(picks: [poster], page: posterPage)), HomeHero.size(in: posterPage.size))),
        ]
        for (name, dark, scene) in scenes {
            let size = scene.size
            let host = NSHostingView(rootView: scene.view
                .environment(AppState.shared).environment(WindowSession()).background(Color.canvas))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.ignoresMouseEvents = true
            window.isExcludedFromWindowsMenu = true
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.alphaValue = 0
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(900))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.size, size, "\(name): the hero never widens the page it measures")
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("home-\(name).png"))
            // The hero covers its place with artwork, not with the window's canvas.
            let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
            let colors = Set((1..<20).compactMap { step in
                bitmap.colorAt(x: Int(CGFloat(step) * size.width / 20 * scale), y: Int(150 * scale))?.usingColorSpace(.deviceRGB)
                    .map { [Int($0.redComponent * 40), Int($0.greenComponent * 40), Int($0.blueComponent * 40)] }
            })
            XCTAssertGreaterThan(colors.count, 4, "\(name): the hero shows artwork")
        }
    }
}

/// A made up library with drawn artwork: no real title or poster is used.
@MainActor
private enum HomePreview {
    struct Sample {
        let name: String, type: String, year: Int, genres: [String], plot: String
        let status: WatchType?
        var rating = 0
        var favorite = false
        var page: String?
        var daysAgo = 90.0
        var progress = 0.0
    }

    static let samples: [Sample] = [
        .init(name: "The Quiet Orbit", type: "Movie", year: 2019, genres: ["Science Fiction", "Drama"], plot: "The last keeper of a distant space station hears a voice on a channel that has been silent for thirty years.", status: .completed, rating: 5),
        .init(name: "Red Horizon", type: "Movie", year: 2021, genres: ["Science Fiction", "Adventure"], plot: "A survey crew stranded on Mars follows a trail of lights across the desert.", status: .completed, rating: 5, favorite: true),
        .init(name: "Copper Moon", type: "Movie", year: 2017, genres: ["Science Fiction", "Drama"], plot: "A miner on the moon finds a letter addressed to her, dated a century ahead.", status: .completed, rating: 4),
        .init(name: "Long Way to Vega", type: "Movie", year: 2022, genres: ["Science Fiction", "Adventure"], plot: "Two rival pilots share one ship, one map and no way home but forward through space.", status: .planToWatch, page: "Friday Night", daysAgo: 210),
        .init(name: "Glass Tide", type: "Movie", year: 2020, genres: ["Science Fiction", "Mystery"], plot: "The sea withdraws from a coastal town and leaves a door behind.", status: .planToWatch, daysAgo: 300),
        .init(name: "Station Nine", type: "TvSeries", year: 2023, genres: ["Science Fiction", "Drama"], plot: "Nine strangers keep a relay station alive at the edge of the solar system.", status: .planToWatch, daysAgo: 150),
        .init(name: "Winter Signal", type: "Movie", year: 2018, genres: ["Science Fiction", "Thriller"], plot: "A radio engineer in the Arctic answers a signal that answers back.", status: .planToWatch, page: "Friday Night", daysAgo: 95),
        .init(name: "The Orchard Keeper", type: "Movie", year: 2016, genres: ["Drama", "Romance"], plot: "A widower inherits an orchard and the argument that came with it.", status: .planToWatch, daysAgo: 400),
        .init(name: "Paper Lanterns", type: "Movie", year: 2014, genres: ["Romance", "Comedy"], plot: "A wedding planner falls for the photographer who ruins every wedding.", status: .planToWatch, page: "Friday Night", daysAgo: 60),
        .init(name: "Harbour Street", type: "TvSeries", year: 2020, genres: ["Crime", "Drama"], plot: "A detective returns to the street she grew up on to find who burned it down.", status: .watching, daysAgo: 70),
        .init(name: "Cold Ledger", type: "TvSeries", year: 2018, genres: ["Crime", "Thriller"], plot: "An accountant discovers that her quietest client launders the whole city.", status: .planToWatch, page: "Friday Night", daysAgo: 180),
        .init(name: "Night Ferry", type: "Movie", year: 2013, genres: ["Crime", "Mystery"], plot: "Eleven passengers board the night ferry and ten walk off.", status: .planToWatch, page: "Friday Night", daysAgo: 500),
        .init(name: "Small Giants", type: "Movie", year: 2011, genres: ["Family", "Animation"], plot: "A village of tiny inventors builds the biggest kite in the world.", status: .planToWatch, daysAgo: 33),
        .init(name: "Dust and Thunder", type: "Movie", year: 2015, genres: ["Adventure", "Western"], plot: "A mapmaker and an outlaw race a storm across three territories.", status: .planToWatch, daysAgo: 260),
        .init(name: "After the Relay", type: "Movie", year: 2024, genres: ["Science Fiction", "Drama"], plot: "When the signal between planets fails, one operator learns why.", status: .planToWatch, daysAgo: 45),
        .init(name: "Tin Sky", type: "Movie", year: 2012, genres: ["Science Fiction", "Family"], plot: "A boy repairs a fallen satellite and it follows him home.", status: .planToWatch, daysAgo: 620),
        .init(name: "Ghosts of Ganymede", type: "Movie", year: 2023, genres: ["Science Fiction", "Horror"], plot: "A salvage crew boards a silent ship above Ganymede and finds its table still set.", status: .planToWatch, daysAgo: 130),
        .init(name: "The Cartographers", type: "TvSeries", year: 2024, genres: ["Science Fiction", "Adventure"], plot: "The first map of a new planet keeps changing overnight.", status: .planToWatch, daysAgo: 240),
        .init(name: "Slow Light", type: "Movie", year: 2016, genres: ["Science Fiction", "Drama"], plot: "Astronauts returning from deep space are met by their grandchildren.", status: .planToWatch, daysAgo: 350),
        .init(name: "Two Tickets North", type: "Movie", year: 2018, genres: ["Romance", "Drama"], plot: "Strangers trade train seats and spend a winter finding each other again.", status: .planToWatch, page: "Friday Night", daysAgo: 170),
        .init(name: "The Understudy", type: "Movie", year: 2021, genres: ["Comedy", "Drama"], plot: "An actor who knows every part is finally asked to play himself.", status: .planToWatch, page: "Friday Night", daysAgo: 75),
        .init(name: "Lanternfish", type: "Movie", year: 2020, genres: ["Documentary", "Nature"], plot: "A year in the deep with the smallest lights in the ocean.", status: .planToWatch, page: "Friday Night", daysAgo: 110),
        .init(name: "Seven Bridges", type: "TvSeries", year: 2019, genres: ["Crime", "Mystery"], plot: "Every bridge in the city hides one half of the same letter.", status: .planToWatch, page: "Friday Night", daysAgo: 220),
        .init(name: "The Lost Season", type: "TvSeries", year: 2021, genres: ["Drama", "Mystery"], plot: "A theatre troupe rehearses a play whose last act nobody wrote.", status: nil, daysAgo: 2, progress: 0.45),
        .init(name: "Blue Harvest Road", type: "Movie", year: 2019, genres: ["Drama"], plot: "Two sisters drive their father's truck across the country to sell it.", status: nil, daysAgo: 4, progress: 0.3),
        .init(name: "Midnight Bakers", type: "TvSeries", year: 2022, genres: ["Comedy", "Romance"], plot: "Three friends open a bakery that only sells after midnight.", status: nil, daysAgo: 6, progress: 0.7),
    ]

    static func fill(_ store: LibraryStore) throws {
        let clock = store.mutationClock
        defer { store.mutationClock = clock }
        var page: String?
        for (index, sample) in samples.enumerated() {
            let date = Date().addingTimeInterval(-sample.daysAgo * 86_400)
            store.mutationClock = { date }
            let poster = "https://preview.invalid/\(index)-poster.png", wide = "https://preview.invalid/\(index)-wide.png"
            let details = DetailsDto(
                provider: "Preview", providerId: "preview", url: "https://preview.invalid/\(index)", name: sample.name, type: sample.type,
                posterUrl: poster, backgroundPosterUrl: wide, logoUrl: nil, plot: sample.plot, year: sample.year,
                durationMinutes: 96 + index * 3, score: 68 + index % 5 * 5, tags: sample.genres, actors: [], contentRating: nil,
                comingSoon: false, episodes: [], movieData: "m")
            if let status = sample.status { try store.upsertLibraryEntry(details: details, watchType: status) }
            if sample.rating > 0 { try store.setUserRating(details: details, rating: sample.rating) }
            if sample.favorite { try store.toggleFavorite(details: details) }
            if let name = sample.page {
                if page == nil { page = try store.createPage(named: name) }
                if let page { try store.setPageMembership(pageID: page, details: details, isMember: true) }
            }
            if sample.progress > 0 {
                try store.recordProgress(details: details, episode: nil, progressSeconds: 6000 * sample.progress, totalDurationSeconds: 6000)
            }
            // Only what Home asks for, well within the cache's budget.
            for (url, size, rendition) in [(poster, NSSize(width: 400, height: 600), ArtworkRendition.card(scale: UserPreferences.shared.posterScale)),
                                           (poster, NSSize(width: 400, height: 600), .full),
                                           (wide, NSSize(width: 1280, height: 720), .full)] {
                ImageCache.shared.memory.set(artwork(sample.name, index: index, size: size),
                                             forKey: ImageCache.memoryKey(for: url, headers: nil, rendition: rendition))
            }
        }
    }

    /// A sky, a sun and hills in the title's own colours, with its name on the poster.
    private static func artwork(_ name: String, index: Int, size: NSSize) -> NSImage {
        let hue = CGFloat((index * 37) % 100) / 100
        let image = NSImage(size: size, flipped: false) { rect in
            NSGradient(starting: NSColor(hue: hue, saturation: 0.75, brightness: 0.25, alpha: 1),
                       ending: NSColor(hue: (hue + 0.12).truncatingRemainder(dividingBy: 1), saturation: 0.55, brightness: 0.95, alpha: 1))!
                .draw(in: rect, angle: -90)
            NSColor(white: 1, alpha: 0.85).setFill()
            let sun = rect.width * 0.16
            NSBezierPath(ovalIn: NSRect(x: rect.width * 0.66, y: rect.height * 0.55, width: sun, height: sun)).fill()
            for layer in 0..<3 {
                NSColor(hue: hue, saturation: 0.7, brightness: 0.42 - CGFloat(layer) * 0.13, alpha: 1).setFill()
                let hill = NSBezierPath()
                hill.move(to: .zero)
                let base = rect.height * (0.42 - CGFloat(layer) * 0.12)
                for step in 0...40 {
                    let x = rect.width * CGFloat(step) / 40
                    hill.line(to: NSPoint(x: x, y: base + sin(CGFloat(step) * (0.25 + CGFloat(layer) * 0.12) + CGFloat(index)) * rect.height * 0.06))
                }
                hill.line(to: NSPoint(x: rect.width, y: 0))
                hill.close()
                hill.fill()
            }
            if size.height > size.width {
                let style = NSMutableParagraphStyle()
                style.alignment = .center
                name.uppercased().draw(in: NSRect(x: 24, y: 40, width: rect.width - 48, height: 150), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 42, weight: .heavy), .foregroundColor: NSColor.white, .paragraphStyle: style,
                ])
            }
            return true
        }
        return image
    }
}
