import XCTest
@testable import CloudStream

/// Logos for titles whose provider gives none (`TitleLogos`).
@MainActor
final class TitleLogosTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 1_798_000_000)
    private let arrival = TitleLogos.Title(id: "arrival", name: "Arrival", mediaType: "Movie", year: 2016)

    private static let search = #"{"results":[{"id":329865,"title":"Arrival","release_date":"2016-11-10"}]}"#
    private static func movie(logos: String) -> String {
        #"{"release_date":"2016-11-10","runtime":116,"images":{"logos":["# + logos + "]}}"
    }
    private static let logos = movie(logos: #"""
        {"file_path":"/ja.png","iso_639_1":"ja","vote_average":9,"vote_count":9},
        {"file_path":"/bare.png","iso_639_1":null,"vote_average":8,"vote_count":4},
        {"file_path":"/en-low.png","iso_639_1":"en","vote_average":1,"vote_count":1},
        {"file_path":"/en.svg","iso_639_1":"en","vote_average":6,"vote_count":3}
        """#)

    private func makeStore() -> LibraryStore {
        let store = LibraryStore(inMemory: true)
        store.mutationClock = { [unowned self] in clock }
        return store
    }

    private func makeLogos(_ store: LibraryStore, _ fetch: @escaping TMDbMetadataClient.Fetch) -> TitleLogos {
        TitleLogos(library: store, tmdb: TMDbMetadataClient(apiKey: "k", fetch: fetch), languages: ["en-IN"], now: { [unowned self] in clock })
    }

    private func details(_ name: String) -> DetailsDto {
        DetailsDto(provider: "P", providerId: "p1", url: "https://a.test/\(name)", name: name, type: "Movie",
                   posterUrl: "https://a.test/p.jpg", backgroundPosterUrl: nil, logoUrl: nil, plot: "A linguist meets visitors.", year: 2016,
                   durationMinutes: nil, score: nil, tags: ["Drama"], actors: [], contentRating: nil, comingSoon: false, episodes: [], movieData: nil)
    }

    func testTheBestLikedReadableLogoIsFoundInOneAnswer() async throws {
        let stub = TMDbStub(["/3/search/movie": Self.search, "/3/movie/329865": Self.logos])
        let logos = makeLogos(makeStore(), stub.fetch)
        XCTAssertNil(logos.found(for: arrival))
        let logo = await logos.find(for: arrival)
        XCTAssertEqual(logo?.url, "https://image.tmdb.org/t/p/w500/en.png", "English first, and an SVG as the PNG TMDB makes of it")
        XCTAssertEqual(stub.paths, ["/3/search/movie", "/3/movie/329865"], "the logos come with the match")
        XCTAssertTrue(stub.queryStrings[1].contains("include_image_language=en,null"))
        XCTAssertEqual(logos.found(for: arrival), logo)
        _ = await logos.find(for: arrival)
        XCTAssertEqual(stub.paths.count, 2, "asked once")
    }

    func testLogosAreChosenByLanguageThenByLikes() throws {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.logos.utf8)) as? [String: Any])
        let images = try XCTUnwrap(json["images"] as? [String: Any])
        func path(_ languages: [String]) -> String? { TMDbMetadataClient.logoPath(fromImages: images, languages: languages) }
        XCTAssertEqual(path(["en"]), "/en.svg")
        XCTAssertEqual(path(["fr", "ja"]), "/ja.png")
        XCTAssertEqual(path(["fr"]), "/bare.png", "one without a language reads everywhere")
        XCTAssertNil(TMDbMetadataClient.logoPath(fromImages: ["logos": [["file_path": "/ja.png", "iso_639_1": "ja"]]], languages: ["en"]),
                     "the name as text says more than a script the user may not read")
        XCTAssertEqual(TitleLogos.readable(["hi-IN", "en-IN", "hi"]), ["en", "hi"])
    }

    func testAnswersAreKeptWithTheTitleAndNoLogoIsAskedAgainLater() async throws {
        let store = makeStore()
        try store.upsertLibraryEntry(details: details("Arrival"), watchType: .planToWatch)
        let id = try XCTUnwrap(try store.items(withWatchType: .planToWatch).first).id
        let title = TitleLogos.Title(id: id, name: "Arrival", mediaType: "Movie", year: 2016)
        let version = store.version

        let bare = TMDbStub(["/3/search/movie": Self.search, "/3/movie/329865": Self.movie(logos: "")])
        let none = await makeLogos(store, bare.fetch).find(for: title)
        XCTAssertNil(none)
        XCTAssertEqual(try store.tmdbLogo(itemID: id)?.path, TitleLogos.noLogo)

        let stub = TMDbStub(["/3/search/movie": Self.search, "/3/movie/329865": Self.logos])
        let tooSoon = await makeLogos(store, stub.fetch).find(for: title)
        XCTAssertNil(tooSoon)
        XCTAssertTrue(stub.paths.isEmpty, "another launch knows the answer")
        clock += TitleLogos.recheckInterval + 1
        let added = await makeLogos(store, stub.fetch).find(for: title)
        XCTAssertNotNil(added, "someone added one since")

        let silent = makeLogos(store) { _ in throw URLError(.timedOut) }
        XCTAssertEqual(silent.found(for: title), added, "there at once in the next launch, without TMDB")
        XCTAssertEqual(store.version, version, "no screen reads the library again for a logo")
    }

    /// A title saved from a card has no year yet, so its name may match two.
    func testATitleIsAskedAboutAgainOnceItsYearIsKnown() async throws {
        let store = makeStore()
        let bare = DetailsDto(provider: "P", providerId: "p1", url: "https://a.test/Arrival", name: "Arrival", type: "Movie",
                              posterUrl: nil, backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: nil, durationMinutes: nil,
                              score: nil, tags: [], actors: [], contentRating: nil, comingSoon: false, episodes: [], movieData: nil)
        try store.upsertLibraryEntry(details: bare, watchType: .planToWatch)
        let id = try XCTUnwrap(try store.items(withWatchType: .planToWatch).first).id
        let two = #"{"results":[{"id":1,"title":"Arrival","release_date":"1996-05-31"},{"id":329865,"title":"Arrival","release_date":"2016-11-10"}]}"#
        let logos = makeLogos(store, TMDbStub(["/3/search/movie": two, "/3/movie/329865": Self.logos]).fetch)
        let unsure = await logos.find(for: .init(id: id, name: "Arrival", mediaType: "Movie", year: nil))
        XCTAssertNil(unsure)
        try store.absorbMetadata(details: details("Arrival"), itemID: id, notify: false)
        XCTAssertNil(try store.tmdbLogo(itemID: id))
        let sure = await logos.find(for: .init(id: id, name: "Arrival", mediaType: "Movie", year: 2016))
        XCTAssertNotNil(sure)
    }

    func testANetworkThatBlocksTMDbIsAskedOnceAndLearnsNothing() async throws {
        let store = makeStore()
        let stub = TMDbStub(["/3/search/movie": Self.search, "/3/movie/329865": Self.logos])
        let network = Network()
        let logos = makeLogos(store) { url in
            guard network.answers() else { throw URLError(.timedOut) }
            return try await stub.fetch(url)
        }
        for name in ["Arrival", "Contact", "Dune"] {
            let logo = await logos.find(for: .init(id: name, name: name, mediaType: "Movie", year: 2016))
            XCTAssertNil(logo)
        }
        XCTAssertEqual(network.asked, 1, "the other titles don't wait out the same timeout")
        network.isUp = true
        clock += LibraryMetadataHydrator.tmdbUnreachablePause + 1
        let logo = await logos.find(for: arrival)
        XCTAssertNotNil(logo)
    }

    func testTwoScreensShareOneLookup() async throws {
        let stub = TMDbStub(["/3/search/movie": Self.search, "/3/movie/329865": Self.logos])
        let logos = makeLogos(makeStore(), stub.fetch)
        let title = arrival
        async let first = logos.find(for: title)
        async let second = logos.find(for: title)
        let both = await [first, second]
        XCTAssertEqual(both[0], both[1])
        XCTAssertNotNil(both[0])
        XCTAssertEqual(stub.paths.count, 2)
    }

    func testOnlyTMDbsVectorLogosAreRenamed() {
        XCTAssertEqual(TitleLogos.request("https://image.tmdb.org/t/p/original/a.svg")?.url, "https://image.tmdb.org/t/p/w500/a.png")
        XCTAssertEqual(TitleLogos.request("https://image.tmdb.org/t/p/w500/a.png")?.url, "https://image.tmdb.org/t/p/w500/a.png")
        XCTAssertEqual(TitleLogos.request("https://a.test/a.svg")?.url, "https://a.test/a.svg")
        XCTAssertNil(TitleLogos.request(nil))
    }

    /// Facts from the background fill reach Home without a library change.
    func testFactsLearnedInTheBackgroundAreAnnouncedOnTheirOwn() throws {
        let store = makeStore()
        try store.upsertLibraryEntry(details: details("Arrival"), watchType: .planToWatch)
        let id = try XCTUnwrap(try store.items(withWatchType: .planToWatch).first).id
        store.publishBackgroundFacts()
        XCTAssertEqual(store.factsVersion, 0, "nothing learned, nothing announced")
        let version = store.version
        var page = details("Arrival")
        page.recommendations = [SearchResultDto(name: "Contact", url: "https://a.test/c", provider: "P", providerId: "p1", type: "Movie",
                                                posterUrl: nil, quality: nil, score: nil, language: nil, episodes: nil, year: 1997, isMovie: true)]
        XCTAssertFalse(try store.absorbMetadata(details: page, itemID: id, notify: false))
        store.publishBackgroundFacts()
        XCTAssertEqual(store.factsVersion, 1)
        XCTAssertEqual(store.version, version)
        store.publishBackgroundFacts()
        XCTAssertEqual(store.factsVersion, 1)
    }

    private final class Network: @unchecked Sendable {
        private let lock = NSLock()
        private var up = false
        private var count = 0
        var isUp: Bool {
            get { lock.withLock { up } }
            set { lock.withLock { up = newValue } }
        }
        var asked: Int { lock.withLock { count } }
        func answers() -> Bool { lock.withLock { count += 1; return up } }
    }
}
