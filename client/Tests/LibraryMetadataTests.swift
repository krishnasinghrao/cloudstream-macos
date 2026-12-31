import XCTest
@testable import CloudStream

/// Answers TMDB requests from fixtures keyed by URL path, and records the
/// paths asked for.
final class TMDbStub: @unchecked Sendable {
    private let lock = NSLock()
    private let fixtures: [String: String]
    private let status: Int
    private var asked: [String] = []
    private var queries: [String] = []

    init(_ fixtures: [String: String], status: Int = 200) {
        self.fixtures = fixtures
        self.status = status
    }

    var paths: [String] { lock.withLock { asked } }
    var queryStrings: [String] { lock.withLock { queries } }

    var fetch: TMDbMetadataClient.Fetch {
        { [self] url in
            lock.withLock {
                asked.append(url.path)
                queries.append(url.query ?? "")
            }
            guard status == 200 else { return (Data(), status) }
            guard let body = fixtures[url.path] else { return (Data(#"{"status_code":34}"#.utf8), 404) }
            return (Data(body.utf8), 200)
        }
    }
}

/// Library release facts: reading provider IDs, dating series, TMDB matching,
/// the Release Date order and what the store keeps.
@MainActor
final class LibraryMetadataTests: XCTestCase {
    private func day(_ year: Int, _ month: Int, _ day: Int) -> Date {
        TitleMetadata.date(year: year, month: month, day: day)!
    }

    private func episode(_ n: Int, season: Int = 1, date: Int?) -> EpisodeDto {
        EpisodeDto(data: "d-\(season)-\(n)", name: nil, season: season, episode: n, posterUrl: nil, description: nil,
                   score: nil, date: date, runTimeMinutes: nil, audio: nil)
    }

    private func details(_ url: String, type: String = "Movie", year: Int? = nil, duration: Int? = nil,
                         episodes: [EpisodeDto] = [], syncIds: [String: String]? = nil) -> DetailsDto {
        var details = DetailsDto(provider: "P", url: url, name: url, type: type, posterUrl: nil, backgroundPosterUrl: nil,
                                 logoUrl: nil, plot: nil, year: year, durationMinutes: duration, score: nil, tags: [],
                                 actors: [], contentRating: nil, comingSoon: false, episodes: episodes, movieData: nil)
        details.syncIds = syncIds
        return details
    }

    private func milliseconds(_ date: Date) -> Int { Int(date.timeIntervalSince1970 * 1000) }

    // MARK: Provider facts

    func testExternalIDsAreReadFromBothSyncDataShapes() {
        XCTAssertEqual(TitleMetadata.externalIDs(from: ["imdb": "tt0000001"]), .init(imdb: "tt0000001", tmdb: nil))
        XCTAssertEqual(TitleMetadata.externalIDs(from: ["": #"{"Imdb":"tt0111161","Tmdb":"278","AniList":"1"}"#]),
                       .init(imdb: "tt0111161", tmdb: 278))
        XCTAssertEqual(TitleMetadata.externalIDs(from: ["": #"{"Tmdb":550}"#, "IMDB": " TT0137523 "]),
                       .init(imdb: "tt0137523", tmdb: 550))
        XCTAssertEqual(TitleMetadata.externalIDs(from: ["imdb": "nm0000001", "tmdb": "abc", "": "{not json"]), .init())
        XCTAssertEqual(TitleMetadata.externalIDs(from: nil), .init())
    }

    func testEpisodeDatesAcceptMillisecondsOrSecondsAndRejectNonsense() {
        let premiere = day(2015, 3, 1)
        XCTAssertEqual(TitleMetadata.episodeDate(milliseconds(premiere)), premiere)
        XCTAssertEqual(TitleMetadata.episodeDate(Int(premiere.timeIntervalSince1970)), premiere)
        XCTAssertNil(TitleMetadata.episodeDate(0))
        XCTAssertNil(TitleMetadata.episodeDate(-5))
        XCTAssertNil(TitleMetadata.day(fromISO: "1800-01-01"))
        XCTAssertNil(TitleMetadata.day(fromISO: "2020-02-30"))
        XCTAssertNil(TitleMetadata.day(fromISO: ""))
        XCTAssertEqual(TitleMetadata.day(fromISO: "2020-02-29"), day(2020, 2, 29))
    }

    func testASeriesIsDatedByItsFirstEpisodeOnly() {
        let pilot = day(2015, 3, 1), later = day(2017, 6, 9)
        let episodes = [episode(2, season: 2, date: milliseconds(later)), episode(1, date: milliseconds(pilot)),
                        episode(0, season: 0, date: milliseconds(day(2014, 1, 1)))]
        XCTAssertEqual(TitleMetadata.firstAired(episodes, year: 2015), pilot, "specials are ignored")
        XCTAssertNil(TitleMetadata.firstAired(episodes, year: 2010), "a date far from the provider's year is not trusted")
        XCTAssertNil(TitleMetadata.firstAired([episode(1, date: nil), episode(2, date: milliseconds(later))], year: nil),
                     "a later episode's date never dates the series")
    }

    func testProviderFactsAreKeptAndTMDbNeverChangesTheYear() throws {
        let store = LibraryStore(inMemory: true)
        let pilot = day(2015, 3, 1)
        let show = details("u/show", type: "TvSeries", year: 2015, duration: 45,
                           episodes: [episode(1, date: milliseconds(pilot))], syncIds: ["": #"{"Imdb":"tt3032476"}"#])
        try store.upsertLibraryEntry(details: details("u/show", type: "TvSeries"), watchType: .watching)
        try store.acknowledgeEpisodes(details: show)
        var item = try XCTUnwrap(try store.items(withWatchType: .watching).first)
        XCTAssertEqual(item.releaseYear, 2015)
        XCTAssertEqual(item.releaseDate, pilot)
        XCTAssertEqual(item.runtimeMinutes, 45)
        XCTAssertEqual(item.imdbID, "tt3032476")
        XCTAssertNotNil(item.providerMetadataAt)

        let premiere = day(2015, 2, 8)
        XCTAssertTrue(try store.absorbTMDb(TMDbFacts(tmdbID: 60059, releaseDate: premiere, runtimeMinutes: 46, imdbID: "tt9999999"),
                                           itemID: item.id))
        item = try XCTUnwrap(try store.items(withWatchType: .watching).first)
        XCTAssertEqual(item.releaseDate, premiere, "TMDB's date replaces the provider's episode date")
        XCTAssertEqual(item.runtimeMinutes, 46)
        XCTAssertEqual(item.tmdbID, 60059)
        XCTAssertEqual(item.imdbID, "tt3032476", "the provider's IMDb ID stays")
        XCTAssertEqual(item.releaseYear, 2015)

        // No match still counts as asked, and changes nothing.
        XCTAssertFalse(try store.absorbTMDb(nil, itemID: item.id))
        XCTAssertEqual(try store.items(withWatchType: .watching).first?.releaseDate, premiere)
        XCTAssertTrue(try store.titlesNeedingMetadata(includeTMDb: true).isEmpty)
    }

    // MARK: TMDB matching

    func testTMDbMatchesByTheProvidersIMDbID() async throws {
        let stub = TMDbStub([
            "/3/find/tt0111161": #"{"movie_results":[{"id":278,"title":"The Shawshank Redemption"}],"tv_results":[]}"#,
            "/3/movie/278": #"{"id":278,"release_date":"1994-09-23","runtime":142,"imdb_id":"tt0111161"}"#,
        ])
        let client = TMDbMetadataClient(apiKey: "key", fetch: stub.fetch)
        let query = try XCTUnwrap(TMDbTitleQuery(title: "Shawshank", mediaType: "Movie", year: 1994, tmdbID: nil, imdbID: "tt0111161"))
        let facts = try await client.lookup(query)
        XCTAssertEqual(facts, TMDbFacts(tmdbID: 278, releaseDate: day(1994, 9, 23), runtimeMinutes: 142, imdbID: "tt0111161"))
        XCTAssertEqual(stub.paths, ["/3/find/tt0111161", "/3/movie/278"], "a name search is not needed")
        XCTAssertTrue(stub.queryStrings[0].contains("external_source=imdb_id"))
    }

    func testTMDbNameSearchNeedsOneClearMatch() async throws {
        let results = #"""
        {"results":[
          {"id":949,"title":"Heat","original_title":"Heat","release_date":"1995-12-15"},
          {"id":1001,"title":"Heat","release_date":"1986-03-14"},
          {"id":1002,"title":"Heat Wave","release_date":"1995-01-01"}
        ]}
        """#
        let stub = TMDbStub(["/3/search/movie": results, "/3/movie/949": #"{"release_date":"1995-12-15","runtime":170}"#])
        let client = TMDbMetadataClient(apiKey: "key", fetch: stub.fetch)
        func lookup(_ title: String, year: Int?) async throws -> TMDbFacts? {
            try await client.lookup(XCTUnwrap(TMDbTitleQuery(title: title, mediaType: "Movie", year: year, tmdbID: nil, imdbID: nil)))
        }
        let heat = try await lookup("Heat (1995)", year: 1995)
        XCTAssertEqual(heat?.tmdbID, 949)
        XCTAssertEqual(heat?.releaseDate, day(1995, 12, 15))
        let yearOff = try await lookup("HEAT", year: 1996)
        XCTAssertEqual(yearOff?.tmdbID, 949, "a year off counts when only one result is")
        let noYear = try await lookup("Heat", year: nil)
        XCTAssertNil(noYear, "two films named Heat and no year: no guess")
        let otherYear = try await lookup("Heat", year: 2010)
        XCTAssertNil(otherYear)
        let lookalike = try await lookup("Heat Waves", year: 1995)
        XCTAssertNil(lookalike, "names must match, not merely resemble")

        XCTAssertNil(TMDbMetadataClient.pick([(id: 1, year: 2000), (id: 2, year: 2000)], year: 2000))
        XCTAssertEqual(TMDbMetadataClient.pick([(id: 1, year: 2000), (id: 2, year: 2001)], year: 2000), 1)
        XCTAssertNil(TMDbMetadataClient.pick([(id: 1, year: 1999), (id: 2, year: 2001)], year: 2000))
    }

    func testTMDbSeriesUseTheTVCatalog() async throws {
        let stub = TMDbStub([
            "/3/search/tv": #"{"results":[{"id":1396,"name":"Breaking Bad","first_air_date":"2008-01-20"}]}"#,
            "/3/tv/1396": #"{"first_air_date":"2008-01-20","episode_run_time":[47],"external_ids":{"imdb_id":"tt0903747"}}"#,
        ])
        let client = TMDbMetadataClient(apiKey: "key", fetch: stub.fetch)
        let query = try XCTUnwrap(TMDbTitleQuery(title: "Breaking Bad", mediaType: "TvSeries", year: 2008, tmdbID: nil, imdbID: nil))
        let facts = try await client.lookup(query)
        XCTAssertEqual(facts, TMDbFacts(tmdbID: 1396, releaseDate: day(2008, 1, 20), runtimeMinutes: 47, imdbID: "tt0903747"))
        XCTAssertNil(TMDbTitleQuery(title: "News 24", mediaType: "Live", year: nil, tmdbID: nil, imdbID: nil),
                     "TMDB is not asked about media it does not list")
    }

    func testATitleWithoutEpisodesIsLookedUpAsAFilm() async throws {
        let stub = TMDbStub([
            "/3/movie/11": #"{"release_date":"2020-05-25","runtime":90}"#,
            "/3/movie/11/images": #"{"posters":[]}"#,
            "/3/tv/11": #"{"first_air_date":"2020-02-01"}"#,
        ])
        let client = TMDbMetadataClient(apiKey: "key", fetch: stub.fetch)
        func query(_ type: String, _ hasEpisodes: Bool?) throws -> TMDbTitleQuery {
            try XCTUnwrap(TMDbTitleQuery(title: "Reefs", mediaType: type, year: 2020, tmdbID: 11, imdbID: nil, hasEpisodes: hasEpisodes))
        }
        _ = try await client.lookup(try query("Documentary", false))
        _ = try await client.lookup(try query("Documentary", true))
        _ = try await client.posters(try query("Anime", false))
        XCTAssertEqual(stub.paths, ["/3/movie/11", "/3/tv/11", "/3/movie/11", "/3/movie/11/images"])
        XCTAssertEqual(try query("Documentary", nil).kind, .tv, "not known: as the type says")
        XCTAssertEqual(try query("TvSeries", false).kind, .tv, "a series whose episodes aren't out yet")
    }

    func testAProviderIDFromAnotherEraIsNotTrusted() async throws {
        let stub = TMDbStub([
            "/3/movie/11": #"{"release_date":"1977-05-25","runtime":121}"#,
            "/3/search/movie": #"{"results":[]}"#,
        ])
        let client = TMDbMetadataClient(apiKey: "key", fetch: stub.fetch)
        let query = try XCTUnwrap(TMDbTitleQuery(title: "Remake", mediaType: "Movie", year: 2021, tmdbID: 11, imdbID: nil))
        let facts = try await client.lookup(query)
        XCTAssertNil(facts)
        XCTAssertEqual(stub.paths, ["/3/movie/11", "/3/search/movie"])
    }

    func testTMDbErrorsAndMissingKey() async throws {
        let query = try XCTUnwrap(TMDbTitleQuery(title: "Heat", mediaType: "Movie", year: 1995, tmdbID: nil, imdbID: nil))
        let cases: [(Int, TMDbLookupError)] = [(401, .unauthorized), (429, .rateLimited), (503, .unavailable)]
        for (status, expected) in cases {
            do {
                _ = try await TMDbMetadataClient(apiKey: "key", fetch: TMDbStub([:], status: status).fetch).lookup(query)
                XCTFail("status \(status) should throw")
            } catch let error as TMDbLookupError {
                XCTAssertEqual(error, expected)
            }
        }
        for key in ["", "  ", "$(TMDB_API_KEY)"] {
            let stub = TMDbStub([:])
            let client = TMDbMetadataClient(apiKey: key, fetch: stub.fetch)
            XCTAssertFalse(client.isEnabled)
            let facts = try await client.lookup(query)
            XCTAssertNil(facts)
            XCTAssertTrue(stub.paths.isEmpty)
        }
    }

    // MARK: Release Date order

    func testReleaseDateOrderUsesTheDayThenTheNameAndKeepsUnknownLast() {
        struct Row { let id: String; let title: String; let key: Date? }
        let rows = [
            Row(id: "1", title: "Zodiac", key: day(2007, 3, 2)),
            Row(id: "2", title: "Unknown", key: nil),
            Row(id: "3", title: "Alien", key: day(2007, 3, 2)),
            Row(id: "4", title: "Year only", key: TitleMetadata.releaseKey(date: nil, year: 2007)),
            Row(id: "5", title: "Arrival", key: day(2016, 11, 11)),
            Row(id: "6", title: "Also unknown", key: nil),
        ]
        func order(_ reversed: Bool) -> [String] {
            TitleMetadata.sortedByRelease(rows, reversed: reversed, key: \.key, title: \.title, tieBreak: { $0.id < $1.id }).map(\.title)
        }
        XCTAssertEqual(order(false), ["Arrival", "Alien", "Zodiac", "Year only", "Also unknown", "Unknown"])
        XCTAssertEqual(order(true), ["Year only", "Alien", "Zodiac", "Arrival", "Also unknown", "Unknown"])
        XCTAssertNil(TitleMetadata.releaseKey(date: nil, year: nil))
    }

    func testLibraryAndPagesSortByReleaseDate() throws {
        let store = LibraryStore(inMemory: true)
        let old = details("u/old", year: 1999), new = details("u/new", year: 2024), spring = details("u/spring", year: 2024)
        for title in [old, new, spring] { try store.upsertLibraryEntry(details: title, watchType: .watching) }
        let springID = LibraryStore.itemID(for: spring), newID = LibraryStore.itemID(for: new)
        try store.absorbTMDb(TMDbFacts(tmdbID: 1, releaseDate: day(2024, 4, 1), runtimeMinutes: nil, imdbID: nil), itemID: springID)
        try store.absorbTMDb(TMDbFacts(tmdbID: 2, releaseDate: day(2024, 1, 5), runtimeMinutes: nil, imdbID: nil), itemID: newID)
        let items = try store.items(withWatchType: .watching)
        XCTAssertEqual(LibraryView.filterAndSort(items, query: "", order: .releaseYear).map(\.providerURL),
                       ["u/spring", "u/new", "u/old"], "the day orders titles of the same year")

        let keys = try store.releaseKeys(itemIDs: Set(items.map(\.id)))
        XCTAssertEqual(keys[springID], day(2024, 4, 1))
        XCTAssertEqual(keys[LibraryStore.itemID(for: old)], day(1999, 1, 1))
        let entries = [old, new, spring, details("u/unsaved")].map {
            LibraryPageEntry(pageID: "p", itemID: LibraryStore.itemID(for: $0), details: $0, episode: nil)
        }
        var options = LibraryViewOptions()
        options.sort = .releaseYear
        XCTAssertEqual(LibraryPageView.content(entries, query: "", options: options, releaseKeys: keys).titles.map(\.providerURL),
                       ["u/spring", "u/new", "u/old", "u/unsaved"])
        options.reversed = true
        XCTAssertEqual(LibraryPageView.content(entries, query: "", options: options, releaseKeys: keys).titles.map(\.providerURL),
                       ["u/old", "u/new", "u/spring", "u/unsaved"])
    }
}
