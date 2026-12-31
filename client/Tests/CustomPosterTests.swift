import CoreGraphics
import XCTest
@testable import CloudStream

/// ADR-0025: posters the user chooses for titles.
@MainActor
final class CustomPosterTests: XCTestCase {
    private func film(_ name: String = "Arrival", poster: String? = nil, url: String? = nil) -> DetailsDto {
        DetailsDto(provider: "P", providerId: "P-id", url: url ?? "https://p.invalid/\(name)", name: name, type: "Movie",
                   posterUrl: poster, backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: 2016, durationMinutes: 116,
                   score: nil, tags: [], actors: [], contentRating: nil, comingSoon: false, episodes: [], movieData: nil)
    }

    private func diskStore() throws -> (LibraryStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("posters-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return (LibraryStore(storeDirectory: directory), directory)
    }

    // MARK: Pure rules

    func testReferencesNameOnlyPlainIDs() {
        let id = UUID().uuidString
        XCTAssertEqual(CustomPosterReference.id(from: CustomPosterReference.make(id)), id)
        XCTAssertNil(CustomPosterReference.id(from: "cloudstream-poster:../../etc"))
        XCTAssertNil(CustomPosterReference.id(from: "https://image.tmdb.org/t/p/w500/a.jpg"))
        XCTAssertTrue(CustomPosterReference.isReference("cloudstream-poster:x"))
        XCTAssertFalse(CustomPosterReference.isReference(nil))
    }

    func testOnlyPublicHttpsAddressesTravelInBackups() {
        XCTAssertEqual(CustomPosterPolicy.portableSource("https://image.tmdb.org/t/p/original/a.jpg"),
                       "https://image.tmdb.org/t/p/original/a.jpg")
        XCTAssertNil(CustomPosterPolicy.portableSource("http://example.com/a.jpg"))
        XCTAssertNil(CustomPosterPolicy.portableSource("https://user:pw@example.com/a.jpg"))
        XCTAssertNil(CustomPosterPolicy.portableSource("file:///Users/me/a.jpg"))
        XCTAssertNil(CustomPosterPolicy.portableSource(nil))
        XCTAssertNotNil(CustomPosterPolicy.webImageURL(" http://example.com/a.jpg "))
        XCTAssertNil(CustomPosterPolicy.webImageURL("ftp://example.com/a.jpg"))
        XCTAssertNil(CustomPosterPolicy.webImageURL("not a link"))
    }

    func testPosterShapeAllowsASmallDifference() {
        XCTAssertTrue(CustomPosterPolicy.isPosterShaped(width: 2000, height: 3000))
        XCTAssertTrue(CustomPosterPolicy.isPosterShaped(width: 680, height: 1000))
        XCTAssertFalse(CustomPosterPolicy.isPosterShaped(width: 1920, height: 1080))
        XCTAssertFalse(CustomPosterPolicy.isPosterShaped(width: 1000, height: 1000))
        XCTAssertFalse(CustomPosterPolicy.isPosterShaped(width: 0, height: 10))
    }

    func testCropIsTwoByThreeAndStaysInsideTheImage() {
        // A wide still: the largest frame is the full height.
        let wide = PosterCrop().rect(imageWidth: 1920, imageHeight: 1080)
        XCTAssertEqual(wide.height, 1, accuracy: 0.0001)
        XCTAssertEqual(wide.width * 1920 / (wide.height * 1080), 2.0 / 3.0, accuracy: 0.001)
        XCTAssertEqual(wide.midX, 0.5, accuracy: 0.0001)
        // Pushed past the edge, the frame stops at it.
        let edge = PosterCrop(center: CGPoint(x: 0, y: 0.5), zoom: 1).rect(imageWidth: 1920, imageHeight: 1080)
        XCTAssertEqual(edge.minX, 0, accuracy: 0.0001)
        // A tall image: the largest frame is the full width.
        let tall = PosterCrop().rect(imageWidth: 1000, imageHeight: 3000)
        XCTAssertEqual(tall.width, 1, accuracy: 0.0001)
        XCTAssertEqual(tall.width * 1000 / (tall.height * 3000), 2.0 / 3.0, accuracy: 0.001)
        // Zooming shows less, and the zoom is bounded.
        let zoomed = PosterCrop(center: CGPoint(x: 0.5, y: 0.5), zoom: 2).rect(imageWidth: 1920, imageHeight: 1080)
        XCTAssertEqual(zoomed.height, 0.5, accuracy: 0.0001)
        let capped = PosterCrop(zoom: 100).rect(imageWidth: 1920, imageHeight: 1080)
        XCTAssertEqual(capped.height, 1 / PosterCrop.maxZoom, accuracy: 0.0001)
        // Dragging the picture right shows more of its left.
        let dragged = PosterCrop().dragged(by: CGSize(width: 50, height: 0), previewSize: CGSize(width: 200, height: 300),
                                           imageWidth: 1920, imageHeight: 1080)
        XCTAssertLessThan(dragged.center.x, 0.5)
    }

    func testTMDbPostersAreReadSortedAndChecked() throws {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(#"""
        {"posters":[
          {"file_path":"/en.jpg","iso_639_1":"en","width":2000,"height":3000,"vote_average":5.2,"vote_count":4},
          {"file_path":"/plain.jpg","iso_639_1":null,"width":2000,"height":3000,"vote_average":5.6,"vote_count":10},
          {"file_path":"/fr.jpg","iso_639_1":"fr","width":1000,"height":1500,"vote_average":5.2,"vote_count":9},
          {"file_path":"/../evil.jpg","iso_639_1":"en","width":1,"height":1,"vote_average":9,"vote_count":9},
          {"file_path":"/en.jpg","iso_639_1":"en","width":2000,"height":3000,"vote_average":5.2,"vote_count":4}
        ]}
        """#.utf8)) as? [String: Any])
        let options = TMDbPosterOption.options(fromImages: json)
        XCTAssertEqual(options.map(\.path), ["/plain.jpg", "/fr.jpg", "/en.jpg"])
        XCTAssertNil(options[0].language)
        XCTAssertEqual(options[0].originalURL, "https://image.tmdb.org/t/p/original/plain.jpg")
        XCTAssertEqual(TMDbPosterOption.languages(in: options), [nil, "en", "fr"])
    }

    func testTMDbPosterListUsesTheMatchedTitle() async throws {
        let stub = PosterTMDbStub([
            "/3/movie/329865": #"{"release_date":"2016-11-10","runtime":116}"#,
            "/3/movie/329865/images": #"{"posters":[{"file_path":"/a.jpg","iso_639_1":"en","vote_average":5,"vote_count":1}]}"#,
        ])
        let client = TMDbMetadataClient(apiKey: "k", fetch: stub.fetch)
        let query = try XCTUnwrap(TMDbTitleQuery(title: "Arrival", mediaType: "Movie", year: 2016, tmdbID: 329865, imdbID: nil))
        let options = try await client.posters(query)
        XCTAssertEqual(options.map(\.path), ["/a.jpg"])
        XCTAssertEqual(stub.paths, ["/3/movie/329865", "/3/movie/329865/images"])
        let none = try await TMDbMetadataClient(apiKey: "").posters(query)
        XCTAssertEqual(none, [], "no key, no request")
    }

    func testRenderCropsToTheChosenPartAsJPEG() throws {
        let data = GalleryFixture.png(width: 300, height: 100)
        let crop = PosterCrop().rect(imageWidth: 300, imageHeight: 100)
        let rendered = try XCTUnwrap(CustomPosterFiles.render(data, crop: crop, maxDimension: 2000, quality: 0.9))
        let size = try XCTUnwrap(BoundedImageDecoder.pixelSize(of: rendered))
        XCTAssertEqual(size.width / size.height, 2.0 / 3.0, accuracy: 0.05)
        XCTAssertEqual(Array(rendered.prefix(2)), [0xFF, 0xD8], "a JPEG")
        XCTAssertNil(CustomPosterFiles.render(Data("not an image".utf8), crop: nil, maxDimension: 100, quality: 0.9))
    }

    // MARK: Library

    func testAChosenPosterStaysWhenTheProviderMovesToAnotherMirror() async throws {
        let (store, _) = try diskStore()
        let source = "https://image.tmdb.org/t/p/original/a.jpg"
        try store.upsertLibraryEntry(details: film(poster: "https://p.invalid/default.jpg"), watchType: .watching)
        try await store.setCustomPoster(GalleryFixture.png(width: 200, height: 300), crop: nil, sourceURL: source, for: film(),
                                        owner: store.captureProfileOperation())
        try store.absorbTMDb(TMDbFacts(tmdbID: 329_865, releaseDate: nil, runtimeMinutes: nil, imdbID: "tt2543164"), itemID: film().id)
        let moved = film(url: "https://p-two.invalid/Arrival")
        XCTAssertNotNil(store.customPoster(for: moved))
        XCTAssertEqual(store.customPoster(for: moved), store.customPoster(for: film()))
        XCTAssertEqual(store.customPosterSource(for: moved), source)
        XCTAssertEqual(store.posterQuery(for: moved)?.tmdbID, 329_865)
        XCTAssertEqual(store.sourceArtwork(for: moved), ["https://p.invalid/default.jpg"])
        XCTAssertNil(store.customPoster(for: film("Other")))
        try store.resetCustomPoster(for: moved)
        XCTAssertNil(store.customPoster(for: film()))
    }

    func testWhatIsKnownOfEpisodesTellsAFilmFromASeries() throws {
        let store = LibraryStore(inMemory: true)
        func page(_ name: String, episodes: Int = 0, movieData: String? = nil) -> DetailsDto {
            var page = DetailsDto(provider: "P", url: "https://p.invalid/\(name)", name: name, type: "Documentary", year: 2020)
            page.episodes = (0..<episodes).map {
                EpisodeDto(data: "e\($0)", name: nil, season: 1, episode: $0 + 1, posterUrl: nil, description: nil, score: nil, date: nil,
                           runTimeMinutes: nil, audio: nil)
            }
            page.movieData = movieData
            return page
        }
        let film = page("Film", movieData: "film"), show = page("Show", episodes: 2), preview = page("Preview")
        XCTAssertEqual([film, show, preview].map { store.posterQuery(for: $0)?.kind }, [.movie, .tv, .tv], "a preview says nothing")
        for title in [film, show, preview] { try store.upsertLibraryEntry(details: title, watchType: .watching) }
        XCTAssertEqual(try store.tmdbQuery(itemID: film.id)?.kind, .tv, "not known yet")
        XCTAssertEqual(try store.tmdbQuery(itemID: film.id, hasEpisodes: false)?.kind, .movie, "its page was just loaded")
        try store.recordProgress(details: film, episode: nil, progressSeconds: 60, totalDurationSeconds: 6000)
        XCTAssertEqual(try store.tmdbQuery(itemID: film.id)?.kind, .movie)
        try store.acknowledgeEpisodes(details: show)
        XCTAssertEqual(try store.tmdbQuery(itemID: show.id)?.kind, .tv)
        XCTAssertEqual(try store.tmdbQuery(itemID: preview.id)?.kind, .tv)
    }

    func testAChosenPosterShowsEverywhereAndResets() async throws {
        let (store, _) = try diskStore()
        let details = film(poster: "https://p.invalid/default.jpg")
        try store.upsertLibraryEntry(details: details, watchType: .watching)
        let item = try XCTUnwrap(try store.item(id: details.id))
        XCTAssertEqual(store.displayPosterURL(for: item), "https://p.invalid/default.jpg")

        try await store.setCustomPoster(GalleryFixture.png(width: 200, height: 300), crop: nil,
                                        sourceURL: "https://image.tmdb.org/t/p/original/a.jpg", for: details,
                                        owner: store.captureProfileOperation())
        let reference = try XCTUnwrap(store.customPoster(for: details))
        XCTAssertTrue(CustomPosterReference.isReference(reference))
        XCTAssertEqual(store.displayPosterURL(for: item), reference)
        XCTAssertEqual(item.posterURL, "https://p.invalid/default.jpg", "the default stays underneath")
        let file = try XCTUnwrap(store.customPosterFileURL(for: reference))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(item.customPosterSourceURL, "https://image.tmdb.org/t/p/original/a.jpg")
        let id = try XCTUnwrap(CustomPosterReference.id(from: reference))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.customPosterFiles.backupURL(id: id, storeName: store.galleryStoreName).path),
                       "a poster with a public address needs no backup copy")

        // A refresh from the provider never replaces it.
        try store.acknowledgeEpisodes(details: film(poster: "https://p.invalid/new.jpg"))
        XCTAssertEqual(store.customPoster(for: details), reference)

        // Choosing again replaces the file.
        try await store.setCustomPoster(GalleryFixture.png(width: 300, height: 100), crop: CGRect(x: 0.3, y: 0, width: 0.22, height: 1),
                                        sourceURL: nil, for: details, owner: store.captureProfileOperation())
        let second = try XCTUnwrap(store.customPoster(for: details))
        XCTAssertNotEqual(second, reference)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let secondID = try XCTUnwrap(CustomPosterReference.id(from: second))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.customPosterFiles.backupURL(id: secondID, storeName: store.galleryStoreName).path),
                      "a file or paste keeps a copy for backups")

        try store.resetCustomPoster(for: details)
        XCTAssertNil(store.customPoster(for: details))
        XCTAssertEqual(store.displayPosterURL(for: item), "https://p.invalid/default.jpg")
        XCTAssertFalse(store.customPosterFiles.exists(id: secondID, storeName: store.galleryStoreName))
    }

    func testATitleOutsideTheLibraryGetsARowForItsPoster() async throws {
        let (store, _) = try diskStore()
        let details = film("Stalker")
        try await store.setCustomPoster(GalleryFixture.png(width: 200, height: 300), crop: nil, sourceURL: nil, for: details,
                                        owner: store.captureProfileOperation())
        XCTAssertNotNil(store.customPoster(for: details))
        XCTAssertNotNil(try store.item(id: details.id))
        XCTAssertNil(try store.item(id: details.id)?.watchType, "the title does not join a list")
        XCTAssertTrue(try store.items(withWatchType: .watching).isEmpty)
    }

    func testAnUnreadableImageChangesNothing() async throws {
        let (store, _) = try diskStore()
        let details = film()
        try store.upsertLibraryEntry(details: details, watchType: .watching)
        do {
            try await store.setCustomPoster(Data("nope".utf8), crop: nil, sourceURL: nil, for: details, owner: store.captureProfileOperation())
            XCTFail("expected a failure")
        } catch {}
        XCTAssertNil(store.customPoster(for: details))
    }

    func testMissingDefaultPostersAreFilledButNeverReplaced() throws {
        let store = LibraryStore(inMemory: true)
        let blank = film()
        try store.upsertLibraryEntry(details: blank, watchType: .watching)
        XCTAssertNil(try store.item(id: blank.id)?.posterURL)
        try store.acknowledgeEpisodes(details: film(poster: "https://p.invalid/late.jpg"))
        XCTAssertEqual(try store.item(id: blank.id)?.posterURL, "https://p.invalid/late.jpg")
        try store.acknowledgeEpisodes(details: film(poster: "https://p.invalid/other.jpg"))
        XCTAssertEqual(try store.item(id: blank.id)?.posterURL, "https://p.invalid/late.jpg", "a kept poster is not replaced")

        let other = film("Solaris")
        try store.upsertLibraryEntry(details: other, watchType: .watching)
        try store.absorbTMDb(TMDbFacts(tmdbID: 593, releaseDate: nil, runtimeMinutes: nil, imdbID: nil, posterPath: "/s.jpg"),
                             itemID: other.id)
        XCTAssertEqual(try store.item(id: other.id)?.posterURL, "https://image.tmdb.org/t/p/w780/s.jpg")
    }

    func testSavePosterToGalleryUsesTheChosenPoster() async throws {
        let (store, _) = try diskStore()
        let details = film(poster: "https://p.invalid/default.jpg")
        try store.upsertLibraryEntry(details: details, watchType: .watching)
        let noFetch: @Sendable ([String]) async throws -> Data = { _ in throw URLError(.notConnectedToInternet) }
        let none = try await store.chosenPosterForGallery(details, fetch: noFetch)
        XCTAssertNil(none, "no chosen poster: the provider's is saved as before")

        // From a file: the kept copy is saved, and the still records the default address.
        try await store.setCustomPoster(GalleryFixture.png(width: 200, height: 300), crop: nil, sourceURL: nil, for: details,
                                        owner: store.captureProfileOperation())
        let kept = try Data(contentsOf: try XCTUnwrap(store.customPosterFileURL(for: try XCTUnwrap(store.customPoster(for: details)))))
        let fromFile = try await store.chosenPosterForGallery(details, fetch: noFetch)
        XCTAssertEqual(fromFile?.data, kept)
        XCTAssertEqual(fromFile?.imageURL, "https://p.invalid/default.jpg")
        let still = try await store.addGalleryPoster(try XCTUnwrap(fromFile?.data),
                                                     capture: GalleryCapture(poster: details, imageURL: try XCTUnwrap(fromFile?.imageURL)),
                                                     owner: store.captureProfileOperation())
        XCTAssertEqual(still.pixelWidth, 200, "the chosen poster, not the provider's")

        // Taken whole from TMDB: fetched there at its largest size.
        let original = GalleryFixture.png(width: 400, height: 600)
        try await store.setCustomPoster(GalleryFixture.png(width: 200, height: 300), crop: nil,
                                        sourceURL: "https://image.tmdb.org/t/p/w500/a.jpg", for: details,
                                        owner: store.captureProfileOperation())
        let asked = PosterRequests()
        let fromTMDb = try await store.chosenPosterForGallery(details) { candidates in
            asked.record(candidates)
            return original
        }
        XCTAssertEqual(fromTMDb?.data, original)
        XCTAssertEqual(asked.first?.first, "https://image.tmdb.org/t/p/original/a.jpg")
        XCTAssertEqual(fromTMDb?.imageURL, "https://image.tmdb.org/t/p/w500/a.jpg")
        // Offline, the kept copy is used.
        let offline = try await store.chosenPosterForGallery(details, fetch: noFetch)
        XCTAssertEqual(BoundedImageDecoder.pixelSize(of: try XCTUnwrap(offline?.data))?.height, 300)
    }

    func testACroppedPosterKeepsNoAddressToFetchAgain() async throws {
        let (store, _) = try diskStore()
        let details = film()
        try store.upsertLibraryEntry(details: details, watchType: .watching)
        try await store.setCustomPoster(GalleryFixture.png(width: 300, height: 100), crop: CGRect(x: 0.3, y: 0, width: 0.22, height: 1),
                                        sourceURL: "https://example.com/wide.jpg", for: details, owner: store.captureProfileOperation())
        XCTAssertNil(store.customPosterSource(for: details), "the address shows the uncropped image")
        XCTAssertNil(try store.item(id: details.id)?.customPosterSourceURL)
    }

    func testPlayingAnotherSourceKeepsTheChosenPoster() async throws {
        let (store, _) = try diskStore()
        let first = film(url: "https://p.invalid/a"), second = film(url: "https://p.invalid/b")
        try store.upsertLibraryEntry(details: first, watchType: .watching)
        try store.upsertLibraryEntry(details: second, watchType: .watching)
        let primary = try XCTUnwrap(store.titleSources(details: first).first)
        let other = primary.id == first.id ? second : first
        try await store.setCustomPoster(GalleryFixture.png(width: 200, height: 300), crop: nil, sourceURL: "https://example.com/p.jpg",
                                        for: first, owner: store.captureProfileOperation())
        let chosen = try XCTUnwrap(store.customPoster(for: first))

        try store.recordProgress(details: other, episode: nil, progressSeconds: 600, totalDurationSeconds: 6960)
        XCTAssertEqual(try store.titleSources(details: first).first?.id, other.id, "the source played fronts the title")
        XCTAssertEqual(store.customPoster(for: first), chosen)
        XCTAssertEqual(store.customPoster(for: second), chosen)
        XCTAssertEqual(try store.item(id: other.id)?.customPosterSourceURL, "https://example.com/p.jpg")
        XCTAssertNil(try store.item(id: primary.id)?.customPosterRef, "the title holds it, not the source")

        try store.resetCustomPoster(for: first)
        XCTAssertNil(store.customPoster(for: other))
    }

    func testClearingHistoryKeepsPostersAndPageTitles() async throws {
        let (store, _) = try diskStore()
        let posted = film("Stalker"), paged = film("Mirror"), plain = film("Solaris")
        try await store.setCustomPoster(GalleryFixture.png(width: 200, height: 300), crop: nil, sourceURL: nil, for: posted,
                                        owner: store.captureProfileOperation())
        let page = try store.createPage(named: "Tarkovsky")
        try store.setPageMembership(pageID: page, details: paged, isMember: true)
        for title in [posted, paged, plain] {
            try store.recordProgress(details: title, episode: nil, progressSeconds: 600, totalDurationSeconds: 6000)
        }

        try store.clearAllWatchHistory()
        let reference = try XCTUnwrap(store.customPoster(for: posted))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(store.customPosterFileURL(for: reference)).path))
        XCTAssertNotNil(try store.item(id: paged.id), "the page still needs its release date")
        XCTAssertEqual(try store.pageEntries(pageID: page).map(\.itemID), [paged.id])
        XCTAssertNil(try store.item(id: plain.id), "an entry that only held progress is removed")
        XCTAssertTrue(try store.watchHistory().isEmpty)
    }

    func testPostersAreNotTidiedWhenTheTitlesCantBeRead() async throws {
        let (store, _) = try diskStore()
        let details = film()
        try store.upsertLibraryEntry(details: details, watchType: .watching)
        try await store.setCustomPoster(GalleryFixture.png(width: 200, height: 300), crop: nil, sourceURL: nil, for: details,
                                        owner: store.captureProfileOperation())
        let file = try XCTUnwrap(store.customPosterFileURL(for: try XCTUnwrap(store.customPoster(for: details))))
        // Old enough to be tidied away if no title used it.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -86_400)], ofItemAtPath: file.path)

        store.persistenceFault = { if $0 == .queryRead { throw CocoaError(.fileReadUnknown) } }
        try store.activateProfileStore(named: nil)
        store.persistenceFault = nil
        // The sweep runs behind the opening: give it time to do harm.
        for _ in 0..<25 where FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNotNil(store.customPoster(for: details))
    }

    // MARK: Backups

    func testBackupsCarryCopiesOrAddressesAndRestoreThem() async throws {
        let (source, _) = try diskStore()
        let local = film("Local")
        let linked = film("Linked")
        try source.upsertLibraryEntry(details: local, watchType: .watching)
        try source.upsertLibraryEntry(details: linked, watchType: .watching)
        try await source.setCustomPoster(GalleryFixture.png(width: 200, height: 300), crop: nil, sourceURL: nil, for: local,
                                         owner: source.captureProfileOperation())
        try await source.setCustomPoster(GalleryFixture.png(width: 200, height: 300), crop: nil,
                                         sourceURL: "https://image.tmdb.org/t/p/original/l.jpg", for: linked,
                                         owner: source.captureProfileOperation())

        let snapshot = try source.exportSnapshot()
        let localEntry = try XCTUnwrap(snapshot.items.first { $0.id == local.id })
        let linkedEntry = try XCTUnwrap(snapshot.items.first { $0.id == linked.id })
        XCTAssertNotNil(localEntry.customPosterImage)
        XCTAssertNil(localEntry.customPosterSourceURL)
        XCTAssertNil(linkedEntry.customPosterImage, "an address is enough")
        XCTAssertEqual(linkedEntry.customPosterSourceURL, "https://image.tmdb.org/t/p/original/l.jpg")

        // The document round-trips and validates.
        let document = BackupDocument(createdAt: Date(), appVersion: "test", items: snapshot.items, episodes: snapshot.episodes,
                                      playback: snapshot.playback, preferences: [:], repositories: [], disabledProviders: [])
        let decoded = try JSONDecoder().decode(BackupDocument.self, from: JSONEncoder().encode(document))
        XCTAssertNoThrow(try decoded.validate())
        XCTAssertEqual(decoded.items.first { $0.id == local.id }?.customPosterImage, localEntry.customPosterImage)

        let (target, _) = try diskStore()
        try target.importSnapshot(snapshot, mode: .replace)
        let restored = try XCTUnwrap(target.customPoster(for: local))
        XCTAssertNotEqual(restored, localEntry.customPoster, "a copy is written under a new ID")
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(target.customPosterFileURL(for: restored)).path))
        XCTAssertEqual(target.customPoster(for: linked), linkedEntry.customPoster, "kept, to be downloaded again")
        XCTAssertEqual(try target.item(id: linked.id)?.customPosterSourceURL, "https://image.tmdb.org/t/p/original/l.jpg")
    }

    func testAMergeDoesNotBringBackAPosterThatWasResetSince() async throws {
        let (store, _) = try diskStore()
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        store.mutationClock = { clock }
        let details = film()
        try store.upsertLibraryEntry(details: details, watchType: .watching)
        try await store.setCustomPoster(GalleryFixture.png(width: 200, height: 300), crop: nil, sourceURL: nil, for: details,
                                        owner: store.captureProfileOperation())
        var snapshot = try store.exportSnapshot()
        clock += 10
        try store.resetCustomPoster(for: details)
        try store.importSnapshot(snapshot, mode: .merge)
        XCTAssertNil(store.customPoster(for: details), "the reset is newer than the backup")

        snapshot.items[0].customPosterUpdatedAt = clock + 10
        try store.importSnapshot(snapshot, mode: .merge)
        XCTAssertNotNil(store.customPoster(for: details), "chosen again after the reset")
    }

    func testBackupValidationRefusesBadPosterFields() {
        func document(_ change: (inout BackupDocument.Item) -> Void) -> BackupDocument {
            var item = BackupDocument.Item(id: "legacy-key", title: "T", posterURL: nil, bannerURL: nil, providerName: "P",
                                           providerURL: "u", mediaType: "Movie", watchTypeRaw: 0, isFavorite: false,
                                           lastEpisodeData: nil, lastSeason: nil, lastEpisode: nil, progressSeconds: 0,
                                           totalDurationSeconds: 0, lastUpdated: Date(timeIntervalSince1970: 100),
                                           createdAt: Date(timeIntervalSince1970: 50), knownEpisodeCount: nil, userNote: nil,
                                           userRating: nil)
            change(&item)
            return BackupDocument(createdAt: Date(), appVersion: "t", items: [item], episodes: [], playback: [], preferences: [:],
                                  repositories: [], disabledProviders: [])
        }
        XCTAssertNoThrow(try document { $0.customPoster = CustomPosterReference.make(UUID().uuidString) }.validate())
        XCTAssertThrowsError(try document { $0.customPoster = "cloudstream-poster:../x" }.validate())
        XCTAssertThrowsError(try document { $0.customPosterSourceURL = "http://example.com/a.jpg" }.validate())
        XCTAssertThrowsError(try document { $0.customPosterImage = Data() }.validate())
        XCTAssertThrowsError(try document {
            $0.customPosterImage = Data(count: BackupDocument.maxCustomPosterImageBytes + 1)
        }.validate())
    }
}

/// Addresses a test fetch was asked for.
private final class PosterRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [[String]] = []

    func record(_ candidates: [String]) { lock.withLock { requests.append(candidates) } }
    var first: [String]? { lock.withLock { requests.first } }
}

/// Answers TMDB requests by path.
private final class PosterTMDbStub: @unchecked Sendable {
    private let responses: [String: String]
    private let lock = NSLock()
    private var recorded: [String] = []

    init(_ responses: [String: String]) { self.responses = responses }

    var paths: [String] { lock.withLock { recorded } }

    var fetch: TMDbMetadataClient.Fetch {
        { [self] url in
            let path = url.path
            lock.withLock { recorded.append(path) }
            guard let body = responses[path] else { return (Data(), 404) }
            return (Data(body.utf8), 200)
        }
    }
}
