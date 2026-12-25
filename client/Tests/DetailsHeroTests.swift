import AppKit
import SwiftUI
import XCTest
@testable import CloudStream

/// Remediation 1.3: the hero sizes itself to the artwork it actually has.
final class DetailsHeroTests: XCTestCase {
    private func details(banner: String?, poster: String?) -> DetailsDto {
        DetailsDto(provider: "P", url: "https://p.invalid/t", name: "Title", type: "Movie",
            posterUrl: poster, backgroundPosterUrl: banner, logoUrl: nil, plot: nil, year: 2020, durationMinutes: nil,
            score: nil, tags: [], actors: [], contentRating: nil, comingSoon: false, episodes: [], movieData: nil)
    }

    private func geometry(_ width: Int, _ height: Int) -> ArtworkGeometry {
        ArtworkGeometry(width: width, height: height)!
    }

    func testTheHeroUsesTheBackdropThenTheLonePosterThenACompactGradient() {
        typealias Hero = MediaDetailView.HeroArtwork
        let backdrop = Hero(details: details(banner: "https://img.invalid/b.jpg", poster: "https://img.invalid/p.jpg"))
        XCTAssertEqual(backdrop, .backdrop("https://img.invalid/b.jpg"), "a widescreen backdrop wins over the poster")
        XCTAssertEqual(backdrop.height, 580)

        let poster = Hero(details: details(banner: nil, poster: "https://img.invalid/p.jpg"))
        XCTAssertEqual(poster, .poster("https://img.invalid/p.jpg"), "a lone portrait poster is shown as a poster, not stretched")
        XCTAssertLessThan(poster.height, backdrop.height)

        for empty in [details(banner: nil, poster: nil), details(banner: "", poster: "")] {
            let none = Hero(details: empty)
            XCTAssertEqual(none, .none, "empty URLs count as no artwork")
            XCTAssertEqual(none.height, 260, "no artwork collapses to the compact banner, never a vacant 580 pt box")
        }
    }

    func testOnlyALandscapeLonePosterBecomesTheBanner() {
        typealias Hero = MediaDetailView.HeroArtwork
        let landscape = geometry(1280, 720)
        let both = details(banner: "https://img.invalid/b.jpg", poster: "https://img.invalid/p.jpg")
        let lone = details(banner: nil, poster: "https://img.invalid/p.jpg")

        XCTAssertEqual(Hero(details: lone, posterShape: landscape), .thumbnail("https://img.invalid/p.jpg"),
                       "a 16:9 thumbnail fills the full-height banner instead of sitting beside it")
        XCTAssertEqual(Hero(details: lone, posterShape: geometry(480, 360)), .thumbnail("https://img.invalid/p.jpg"),
                       "4:3 video thumbnails count as landscape too")
        XCTAssertEqual(Hero(details: lone, posterShape: landscape).height, 580)

        // Everything else is exactly the original behaviour.
        XCTAssertEqual(Hero(details: both, posterShape: landscape), .backdrop("https://img.invalid/b.jpg"))
        XCTAssertEqual(Hero(details: lone, posterShape: geometry(600, 900)), .poster("https://img.invalid/p.jpg"))
        XCTAssertEqual(Hero(details: lone, posterShape: geometry(800, 800)), .poster("https://img.invalid/p.jpg"),
                       "square artwork keeps the poster layout")
        XCTAssertEqual(Hero(details: lone, posterShape: nil), .poster("https://img.invalid/p.jpg"),
                       "an unknown shape keeps the original poster layout")

        XCTAssertEqual(Hero.posterToMeasure(in: lone), "https://img.invalid/p.jpg")
        XCTAssertNil(Hero.posterToMeasure(in: both), "titles with a backdrop never measure the poster")
        XCTAssertNil(Hero.posterToMeasure(in: details(banner: nil, poster: " ")))
    }

    func testOnlyABackdropIsOfferedAsABackdrop() {
        typealias Hero = MediaDetailView.HeroArtwork
        let headers = ["Referer": "https://p.invalid/"]
        let backdrop = Hero(details: details(banner: "https://img.invalid/b.jpg", poster: "https://img.invalid/p.jpg"))
        XCTAssertEqual(backdrop.backdropRequest(headers: headers)?.url, "https://img.invalid/b.jpg", "what is shown, not the poster")
        XCTAssertEqual(backdrop.backdropRequest(headers: headers)?.headers, headers)
        for other: Hero in [.poster("https://img.invalid/p.jpg"), .thumbnail("https://img.invalid/p.jpg"), .none] {
            XCTAssertNil(other.backdropRequest(headers: headers), "the poster is saved as the poster")
        }
    }

    // MARK: Loading and leaving a page

    func testALoadThatWasCutOffSaysNothing() {
        typealias View = DetailsDestinationView
        let page = details(banner: nil, poster: nil)
        for result: Result<DetailsDto, Error> in [.failure(URLError(.cancelled)), .success(page)] {
            for hasDetails in [true, false] {
                guard case .ignored = View.outcome(of: result, isCancelled: true, hasDetails: hasDetails, isSaved: hasDetails) else {
                    return XCTFail("a page that was left, or loads again, shows no error")
                }
            }
        }
        let failure: Result<DetailsDto, Error> = .failure(URLError(.timedOut))
        guard case .savedCopyStays = View.outcome(of: failure, isCancelled: false, hasDetails: true, isSaved: true) else { return XCTFail() }
        guard case .pageStays = View.outcome(of: failure, isCancelled: false, hasDetails: true, isSaved: false) else { return XCTFail() }
        guard case .nothingToShow = View.outcome(of: failure, isCancelled: false, hasDetails: false, isSaved: false) else { return XCTFail() }
        guard case .loaded(let shown) = View.outcome(of: .success(page), isCancelled: false, hasDetails: true, isSaved: true) else { return XCTFail() }
        XCTAssertEqual(shown.name, page.name)
    }

    // MARK: The note

    func testANoteIsSavedOnlyWhenItWasTypedHere() {
        func note(_ draft: String, _ loaded: String, _ stored: String) -> String? {
            MediaDetailView.noteToSave(draft: draft, loaded: loaded, stored: stored)
        }
        XCTAssertNil(note("old", "old", "old"))
        XCTAssertNil(note("old", "old", "newer, from elsewhere"), "a field that was only clicked into puts nothing back")
        XCTAssertNil(note(" old\n", "old", "old"), "white space around it is no change")
        XCTAssertEqual(note(" new ", "", ""), "new")
        XCTAssertEqual(note("new", "old", "old"), "new")
        XCTAssertEqual(note("", "old", "old"), "", "clearing it is a change")
        XCTAssertNil(note("same", "old", "same"), "both made the same change")
        XCTAssertNil(note("old and more", "old", "old and more"), "added in both places, kept once")
    }

    func testANoteChangedInTwoPlacesKeepsBoth() {
        func note(_ draft: String, _ loaded: String, _ stored: String) -> String? {
            MediaDetailView.noteToSave(draft: draft, loaded: loaded, stored: stored)
        }
        XCTAssertEqual(note("old, edited", "old", "old\n\nadded"), "old, edited\n\nadded")
        XCTAssertEqual(note("typed", "", "added"), "added\n\ntyped")
        XCTAssertEqual(note("typed", "old", "rewritten"), "rewritten\n\ntyped")
        XCTAssertEqual(note("typed", "old", ""), "typed")
        XCTAssertEqual(note("", "old", "old\n\nadded"), "added")
        XCTAssertNil(note("", "old", "rewritten"), "clearing the old note doesn't take the new one along")
    }

    func testCardGeometryPreservesCommonRatiosAndBoundsExtremeArtwork() {
        let landscape = geometry(1280, 720)
        let portrait = geometry(600, 900)
        let square = geometry(800, 800)
        XCTAssertEqual(landscape.cardAspectRatio, 16 / 9, accuracy: 0.001)
        XCTAssertEqual(portrait.cardAspectRatio, 2 / 3, accuracy: 0.001)
        XCTAssertEqual(square.cardAspectRatio, 1)
        XCTAssertGreaterThan(landscape.shelfWidth(posterWidth: 168), portrait.shelfWidth(posterWidth: 168))
        XCTAssertEqual(geometry(10000, 50).cardAspectRatio, 2.2)
        XCTAssertEqual(geometry(50, 10000).cardAspectRatio, 0.55)
        XCTAssertNil(ArtworkGeometry(width: 0, height: 20))
        XCTAssertNil(ArtworkGeometry(width: 20, height: -1))
        XCTAssertNil(ArtworkCardLayout.grid.width(for: landscape))
        let hinted = ArtworkCardLayout.shelf(posterWidth: 168, landscapeHint: true)
        XCTAssertEqual(hinted.placeholderRatio, 16 / 9)
        XCTAssertEqual(hinted.width(for: portrait), 168, "decoded dimensions override a provider shelf hint")
    }

    func testCardsSnapToPosterWidescreenOrSquareOutsideTheGallery() {
        let shapes: [(ArtworkGeometry, standard: CGFloat)] = [
            (geometry(600, 900), 2 / 3), (geometry(500, 800), 2 / 3), (geometry(700, 900), 2 / 3),
            (geometry(800, 800), 1), (geometry(900, 1000), 1), (geometry(1100, 1000), 1), (geometry(1280, 720), 16 / 9), (geometry(480, 360), 16 / 9),
            (geometry(2560, 1080), 16 / 9),
        ]
        for (shape, standard) in shapes {
            XCTAssertEqual(ArtworkCardShape.standard.ratio(for: shape, placeholder: 2 / 3), standard, accuracy: 0.001,
                           "\(shape.width)×\(shape.height) becomes one of the three card shapes")
            XCTAssertEqual(ArtworkCardShape.natural.ratio(for: shape, placeholder: 2 / 3), shape.cardAspectRatio,
                           "the gallery keeps the artwork's own shape")
        }
        XCTAssertEqual(ArtworkCardShape.standard.ratio(for: nil, placeholder: 16 / 9), 16 / 9)
        XCTAssertEqual(ArtworkCardShape.standard.contentMode, .fill, "a snapped box is filled, never letterboxed")
        XCTAssertEqual(ArtworkCardShape.natural.contentMode, .fit)
        // Row-height parity: every shelf card is as tall as a 2:3 poster (252pt for 168pt posters).
        for shape in [geometry(600, 900), geometry(800, 800), geometry(1280, 720), geometry(2560, 1080)] {
            let width = shape.shelfWidth(posterWidth: 168)
            XCTAssertEqual(width / shape.standardCardRatio, 252, accuracy: 0.001, "\(shape.width)×\(shape.height) matches the poster row height")
        }
        XCTAssertEqual(geometry(800, 800).shelfWidth(posterWidth: 168), 252, accuracy: 0.001)
        XCTAssertEqual(geometry(1280, 720).shelfWidth(posterWidth: 168), 448, accuracy: 0.001)
        XCTAssertEqual(ArtworkCardLayout.shelf(posterWidth: 150, landscapeHint: true).width(for: nil)! / (16 / 9), 225, accuracy: 0.001,
                       "a hinted placeholder already has the row height")
    }

    func testPosterSizeScalesEveryShelfShapeAndKeepsOneRowHeight() throws {
        let shelf = ArtworkCardLayout.shelf(posterWidth: 168)
        for scale in [0.6, 1, 1.6] as [CGFloat] {
            for shape in [geometry(600, 900), geometry(800, 800), geometry(1280, 720)] {
                let width = try XCTUnwrap(shelf.width(for: shape, scale: scale))
                XCTAssertEqual(width / shape.standardCardRatio, 252 * scale, accuracy: 0.001,
                               "\(shape.width)×\(shape.height) keeps the row's height at \(scale)")
            }
            XCTAssertEqual(try XCTUnwrap(shelf.width(for: nil, scale: scale)), 168 * scale, accuracy: 0.001)
            let hinted = ArtworkCardLayout.shelf(posterWidth: 150, landscapeHint: true)
            XCTAssertEqual(try XCTUnwrap(hinted.width(for: nil, scale: scale)), 400 * scale, accuracy: 0.001)
        }
        XCTAssertNil(ArtworkCardLayout.grid.width(for: nil, scale: 1.6), "a grid's columns set the width")
        XCTAssertEqual(ArtworkRendition.card(scale: 0.6), .thumbnail)
        XCTAssertEqual(ArtworkRendition.card(scale: 1), .thumbnail)
        XCTAssertEqual(ArtworkRendition.card(scale: 1.1), .large)
    }

    func testRequestIdentityMatchesCacheCredentialsAndRendition() throws {
        let request = try XCTUnwrap(ArtworkRequest(url: " https://example.invalid/art.jpg\n", headers: ["Referer": "a"]))
        XCTAssertEqual(request, ArtworkRequest(url: request.url, headers: ["referer": "a", "Host": "ignored"]))
        XCTAssertNotEqual(request, ArtworkRequest(url: request.url, headers: ["Referer": "b"]))
        XCTAssertNotEqual(request, ArtworkRequest(url: request.url, headers: request.headers, rendition: .full))
        XCTAssertNil(ArtworkRequest(url: " \n\t"))
    }


    @MainActor
    func testActionsWrapToMeasuredRows() throws {
        let renderer = ImageRenderer(content: DetailsControlFlow {
            Text("Play").frame(width: 110, height: 36)
            Text("Add to Library").frame(width: 160, height: 36)
            Text("Download Season").frame(width: 180, height: 36)
        }.frame(width: 348))
        renderer.scale = 1
        let wrapped = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        XCTAssertEqual(wrapped.pixelsWide, 348)
        XCTAssertEqual(wrapped.pixelsHigh, 82, "actions wrap to two measured rows")
    }

    /// A logo slower than the patience used to leave the title as text for
    /// the whole visit; it now replaces the text when it arrives.
    func testATitleLogoThatArrivesLateStillReplacesTheText() {
        typealias P = HeroTitlePresentation
        XCTAssertEqual(P.of(hasLogoRequest: true, logoLoaded: false, logoFailed: false, patienceOver: false), .waiting)
        XCTAssertEqual(P.of(hasLogoRequest: true, logoLoaded: false, logoFailed: false, patienceOver: true), .text)
        XCTAssertEqual(P.of(hasLogoRequest: true, logoLoaded: true, logoFailed: false, patienceOver: true), .logo,
                       "the logo arrived after the text was shown")
        XCTAssertEqual(P.of(hasLogoRequest: true, logoLoaded: false, logoFailed: true, patienceOver: false), .text)
        XCTAssertEqual(P.of(hasLogoRequest: false, logoLoaded: false, logoFailed: false, patienceOver: false), .text)
    }


    // MARK: - Loading a title's page while the pointer rests on its card

    @MainActor
    func testAPointerThatRestsOnACardLoadsItsPageOnce() async throws {
        let intent = HoverIntent(delay: .milliseconds(30))
        let loads = HoverCount()
        intent.begin { loads.value += 1 }
        XCTAssertTrue(intent.isWaiting)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(loads.value, 1)
        XCTAssertFalse(intent.isWaiting)
    }

    @MainActor
    func testAPointerThatPassesOverACardLoadsNothing() async throws {
        let intent = HoverIntent(delay: .milliseconds(80))
        let loads = HoverCount()
        intent.begin { loads.value += 1 }
        intent.end()
        // Moving on to the next card replaces the wait instead of adding one.
        intent.begin { loads.value += 10 }
        intent.end()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(loads.value, 0)
        XCTAssertFalse(intent.isWaiting)
    }

    @MainActor
    func testLeavingACardDoesNotStopAPageThatHasStartedLoading() async throws {
        let intent = HoverIntent(delay: .milliseconds(20))
        let finished = HoverCount()
        intent.begin {
            try? await Task.sleep(for: .milliseconds(100))
            finished.value += 1
        }
        try await Task.sleep(for: .milliseconds(60))
        intent.end()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(finished.value, 1)
    }

    @MainActor
    func testALibraryCardLoadsThePageItsClickOpens() {
        let item = StoredMediaItem(id: "lib-1", title: "Show", providerName: "Provider", providerID: "provider-id",
                                   providerURL: "https://example.com/show", mediaType: "TvSeries")
        let session = WindowSession()
        session.openLibraryItem(id: item.id, provider: item.providerName, providerID: item.providerID, url: item.providerURL)
        XCTAssertEqual(session.detailPath, [item.detailCoordinate])
        XCTAssertTrue(item.hasDetailsPage)
        let file = StoredMediaItem(id: LibraryIdentity.localDownload(UUID()), title: "Show", providerName: "Provider",
                                   providerURL: "/Movies/show.mp4", mediaType: "Download")
        XCTAssertFalse(file.hasDetailsPage, "a file played from Downloads has no page for More Info to open")
    }
}

@MainActor
private final class HoverCount {
    var value = 0
}
