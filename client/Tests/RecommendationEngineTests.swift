import XCTest
@testable import CloudStream

/// What Home and title pages suggest (ADR-0027), judged on well-known titles.
/// Pure: no store, no network, no clock.
final class RecommendationEngineTests: XCTestCase {
    private typealias Fixtures = RecommendationFixtures
    private let everything = RecommendationFixtures.catalogue.map(\.name)

    private func genres(_ name: String) -> [String] {
        GenreNames.normalized(Fixtures.catalogue.first { $0.name == name }?.genres ?? [])
    }

    /// A library where `liked` is finished and loved and the rest waits.
    private func library(liking liked: [String]) -> [RecommendationTitle] {
        Fixtures.library(planned: everything.filter { !liked.contains($0) }, watched: liked) { title in
            if liked.contains(title.name) { title.isFavorite = true }
        }
    }

    // MARK: Quality

    /// For six kinds of viewer: how many of the first ten suggestions are of
    /// the kind they love, against the best-scored titles and against chance.
    func testSuggestionsMatchTheViewersTasteFarBetterThanScoreOrChance() {
        let viewers: [(genre: String, liked: [String])] = [
            ("science fiction", ["Blade Runner", "Arrival", "Interstellar", "The Expanse"]),
            ("romance", ["Notting Hill", "Love Actually", "When Harry Met Sally"]),
            ("horror", ["The Conjuring", "Hereditary", "Get Out"]),
            ("animation", ["Attack on Titan", "Death Note", "Spirited Away", "Cowboy Bebop"]),
            ("crime", ["The Godfather", "Goodfellas", "Breaking Bad"]),
            ("comedy", ["The Office", "Superbad", "Friends"]),
        ]
        var ours = 0.0, byScore = 0.0, chance = 0.0
        for viewer in viewers {
            let titles = library(liking: viewer.liked)
            let plan = Fixtures.engine(titles).home()
            let top = plan.rows.first { $0.kind == .topPicks }?.picks ?? []
            let first = (plan.hero + top).prefix(10).map(\.title.name)
            let waiting = titles.filter { $0.status == .planToWatch }
            let hits = Double(first.count { genres($0).contains(viewer.genre) }) / 10
            let best = waiting.sorted { ($0.score ?? 0) > ($1.score ?? 0) }.prefix(10)
            ours += hits
            byScore += Double(best.count { genres($0.name).contains(viewer.genre) }) / 10
            chance += Double(waiting.count { genres($0.name).contains(viewer.genre) }) / Double(waiting.count)
            XCTAssertGreaterThanOrEqual(hits, 0.6, "\(viewer.genre): \(first)")
        }
        let count = Double(viewers.count)
        print("recommendations precision@10: ours \(ours / count), by score \(byScore / count), chance \(chance / count)")
        XCTAssertGreaterThan(ours / count, 0.75)
        XCTAssertGreaterThan(ours, 2.5 * byScore)
        XCTAssertGreaterThan(ours, 2.5 * chance)
    }

    func testTwoTastesAreBothServed() {
        let plan = Fixtures.engine(library(liking: ["The Conjuring", "Hereditary", "Get Out", "Toy Story", "Up", "Finding Nemo"])).home()
        let shown = plan.hero + (plan.rows.first { $0.kind == .topPicks }?.picks ?? [])
        XCTAssertGreaterThanOrEqual(shown.count { genres($0.title.name).contains("horror") }, 4)
        XCTAssertGreaterThanOrEqual(shown.count { genres($0.title.name).contains("family") || genres($0.title.name).contains("animation") }, 3)
    }

    func testWhatWasDroppedOrRatedLowPushesItsLikeDown() {
        let base = library(liking: ["The Office", "Friends"])
        var turned = base
        for index in turned.indices where ["The Conjuring", "Insidious", "The Exorcist", "Sinister"].contains(turned[index].name) {
            turned[index].status = .dropped
            turned[index].rating = 1
        }
        func affinity(_ titles: [RecommendationTitle], _ name: String) -> Double {
            Fixtures.engine(titles).model.affinity[titles.firstIndex { $0.name == name }!]
        }
        XCTAssertLessThan(affinity(turned, "Hereditary"), affinity(base, "Hereditary") + 0.0001)
        XCTAssertLessThan(affinity(turned, "The Ring"), affinity(turned, "Parks and Recreation"))
        let plan = Fixtures.engine(turned).home()
        XCTAssertFalse(plan.ids.contains("The Conjuring"), "a dropped title is never suggested")
    }

    func testRelatedTitlesAreAlike() {
        let engine = Fixtures.engine(Fixtures.library(planned: everything))
        let expected: [String: Set<String>] = [
            "Dune": ["Dune: Part Two", "The Martian", "Interstellar"],
            "The Conjuring": ["Insidious", "Hereditary", "The Exorcist", "It", "Get Out"],
            "Planet Earth": ["Our Planet", "Blue Planet II"],
            "Breaking Bad": ["Better Call Saul", "Ozark", "The Sopranos"],
            "Notting Hill": ["Bridget Jones's Diary", "Pretty Woman", "You've Got Mail"],
        ]
        for (name, wanted) in expected {
            let seed = Fixtures.catalogue.first { $0.name == name }!
            let related = engine.related(to: seed).map(\.title.name)
            XCTAssertFalse(related.contains(name), "a title is not like itself")
            let missing = wanted.subtracting(related.prefix(9))
            XCTAssertTrue(missing.isEmpty, "\(name) should show \(missing), got \(related)")
        }
        // Nothing like a nature documentary is padded with crime shows.
        let planet = Fixtures.catalogue.first { $0.name == "Planet Earth" }!
        XCTAssertLessThanOrEqual(engine.related(to: planet).count, 3)
    }

    func testAProvidersSimilarListTiesTitlesNothingElseDoes() {
        var titles = Fixtures.library(planned: ["Moon", "Superbad", "Heat"], watched: ["Free Solo"])
        func affinity(_ name: String) -> Double { TasteModel(titles: titles, now: Fixtures.now).affinity[titles.firstIndex { $0.name == name }!] }
        let before = affinity("Superbad")
        titles[titles.firstIndex { $0.name == "Free Solo" }!].similar = [TitleKey(name: "SUPERBAD (2007)", mediaType: "Movie", year: 2008).storage]
        XCTAssertGreaterThan(affinity("Superbad"), before, "matched by name, kind and a year within one")
    }

    // MARK: Home

    func testNothingIsShownTwiceAndRowsStayFew() {
        let titles = Fixtures.library(planned: everything.filter { !["Heat", "Dune", "It"].contains($0) }, watched: ["Heat", "Dune", "It"]) { title in
            if title.isFilm, title.status == .planToWatch, (title.year ?? 0) < 2000 {
                title.pages = [.init(id: "p1", name: "Nineties", addedAt: Fixtures.ago(80))]
            }
        }
        for day in 0..<30 {
            let date = Fixtures.now.addingTimeInterval(Double(day) * 86_400)
            let plan = Fixtures.engine(titles, at: date).home()
            let ids = plan.hero.map(\.id) + plan.rows.flatMap { $0.picks.map(\.id) }
            XCTAssertEqual(ids.count, Set(ids).count, "no title appears twice")
            XCTAssertLessThanOrEqual(plan.hero.count, RecommendationEngine.heroLimit)
            XCTAssertLessThanOrEqual(plan.rows.count, 1 + RecommendationEngine.themeLimit)
            for row in plan.rows {
                XCTAssertGreaterThanOrEqual(row.picks.count, RecommendationEngine.minimumRow(row.kind))
                XCTAssertLessThanOrEqual(row.picks.count, RecommendationEngine.rowLimit)
            }
        }
    }

    func testTheSameDayGivesTheSameHomeAndDaysDiffer() {
        let titles = library(liking: ["Heat", "Goodfellas"])
        let first = Fixtures.engine(titles).home()
        XCTAssertEqual(first, Fixtures.engine(titles).home())
        XCTAssertEqual(first.hero.map(\.id), Fixtures.engine(titles, at: Fixtures.now.addingTimeInterval(3600)).home().hero.map(\.id))
        let heroes = Set((0..<7).map { Fixtures.engine(titles, at: Fixtures.now.addingTimeInterval(Double($0) * 86_400)).home().hero.map(\.id) })
        XCTAssertGreaterThanOrEqual(heroes.count, 5, "a week does not show the same hero every day")
    }

    func testATitleShownForDaysWithoutBeingOpenedGivesWay() {
        var titles = library(liking: ["Heat", "Goodfellas"])
        let engine = Fixtures.engine(titles)
        let top = engine.home().hero[0].id
        let index = titles.firstIndex { $0.id == top }!
        let before = engine.score(index, seed: 1)
        titles[index].exposure = 5
        XCTAssertLessThan(Fixtures.engine(titles).score(index, seed: 1), before - 0.25)
        XCTAssertFalse(Fixtures.engine(titles).home().hero.contains { $0.id == top })
    }

    func testOnlyTitlesThatCanBeWatchedAreSuggested() {
        let names = ["Dune", "Moon", "Alien", "Gravity", "Arrival", "Interstellar", "The Martian", "Ex Machina", "Akira", "District 9", "Annihilation"]
        let titles = Fixtures.library(planned: names) { title in
            switch title.name {
            case "Dune": title.sources = [] // its extension is not installed
            case "Moon": title.isDismissed = true
            case "Alien": title.releaseDate = Fixtures.now.addingTimeInterval(86_400)
            case "Gravity": title.filmWatched = true
            case "Arrival": title.status = .completed
            case "Interstellar": title.rating = 2
            case "The Martian": title.status = .watching; title.hasResumePoint = true; title.lastActivity = Fixtures.ago(3)
            default: break
            }
        }
        let ids = Fixtures.engine(titles, continuing: ["Ex Machina"]).home().ids
        XCTAssertEqual(ids, ["Akira", "District 9", "Annihilation"])
    }

    func testNewEpisodesLeadAndSayHowMany() {
        let titles = Fixtures.library(planned: everything) { title in
            if ["Severance", "Ozark", "Death Note", "Foundation", "Narcos", "Friends", "The Office"].contains(title.name) {
                title.status = .watching
                title.watchedEpisodes = 8
                title.newEpisodes = 2
                title.lastActivity = Fixtures.ago(2)
            }
        }
        let plan = Fixtures.engine(titles).home()
        XCTAssertEqual(plan.rows.first?.kind, .newEpisodes)
        XCTAssertEqual(plan.rows.first?.picks.first?.reason, .newEpisodes(2))
        XCTAssertEqual(PickReason.newEpisodes(1).text(now: Fixtures.now), "1 new episode")
    }

    func testAForgottenPageAndLeftShowsComeBack() {
        let titles = Fixtures.library(planned: everything) { title in
            if title.mediaType == "Anime" {
                title.status = nil
                title.pages = [.init(id: "p", name: "Anime Nights", addedAt: Fixtures.ago(200))]
            }
            if title.mediaType == "TvSeries" {
                title.status = .onHold
                title.watchedEpisodes = 5
                title.positionLabel = "S1 · E6"
                title.lastActivity = Fixtures.ago(150)
            }
        }
        var kinds = Set<HomeRow.Kind>()
        for day in 0..<21 {
            let plan = Fixtures.engine(titles, at: Fixtures.now.addingTimeInterval(Double(day) * 86_400)).home()
            kinds.formUnion(plan.rows.map(\.kind))
            for pick in plan.rows.first(where: { $0.kind == .pickUpAgain })?.picks ?? [] {
                XCTAssertEqual(pick.reason, .leftOff("S1 · E6"))
            }
        }
        XCTAssertTrue(kinds.contains(.pickUpAgain), "\(kinds)")
        XCTAssertTrue(kinds.contains(.page(id: "p", name: "Anime Nights")), "\(kinds)")
    }

    func testASmallLibraryIsFilledFromHomepagesAndALargeOneIsNot() {
        func homepage(_ count: Int) -> [RecommendationTitle] {
            Fixtures.catalogue.suffix(count).map { title in
                var title = title
                title.origin = .homepage
                title.genres = []
                title.people = []
                title.plot = nil
                return title
            }
        }
        XCTAssertTrue(Fixtures.engine([]).home().isEmpty)

        let small = Fixtures.engine(Fixtures.library(planned: ["Dune", "Moon"]) + homepage(12)).home()
        XCTAssertEqual(small.hero.first?.title.origin, .library, "the user's own come first")
        XCTAssertTrue(small.rows.contains { $0.kind == .topPicks })
        XCTAssertEqual(small.rows.flatMap(\.picks).last?.reason, .homepage("P"))

        let large = Fixtures.engine(Fixtures.library(planned: everything.dropLast(12).map { $0 }) + homepage(12)).home()
        XCTAssertFalse((large.hero + large.rows.flatMap(\.picks)).contains { $0.title.origin == .homepage })

        // Two titles alone make a hero, not a row of two.
        let tiny = Fixtures.engine(Fixtures.library(planned: ["Dune", "Moon"])).home()
        XCTAssertEqual(tiny.hero.count, 2)
        XCTAssertTrue(tiny.rows.isEmpty)
    }

    func testLikesOnlyFinishedMonthsAgoMakeWatchAgain() {
        let films = ["Heat", "Alien", "Up", "Coco", "Se7en", "Gladiator", "Die Hard"]
        let titles = Fixtures.library(planned: ["Dune", "Moon"], watched: films) { title in
            if films.contains(title.name) { title.rating = 5; title.lastActivity = Fixtures.ago(400) }
        }
        let plan = Fixtures.engine(titles).home()
        XCTAssertEqual(plan.rows.map(\.kind), [.watchAgain])
        XCTAssertNotNil(Fixtures.engine(titles).current("Heat"))
    }

    // MARK: A day on Home

    func testDuringADayHomeOnlyReplacesWhatLeft() {
        var titles = library(liking: ["Heat", "Goodfellas"])
        let engine = Fixtures.engine(titles)
        let shown = engine.home()
        let watched = shown.hero[1].id
        let removed = shown.rows[0].picks[2].id
        titles[titles.firstIndex { $0.id == watched }!].filmWatched = true
        titles[titles.firstIndex { $0.id == watched }!].status = .completed
        titles.removeAll { $0.id == removed }
        // Enough else changes to reshuffle a plan made from scratch.
        for index in titles.indices where titles[index].status == .planToWatch && index % 3 == 0 { titles[index].exposure = 2 }
        let later = Fixtures.engine(titles)
        func settled(_ plan: HomePlan, after: HomePlan) -> HomePlan {
            plan.settled(after: after, heroLimit: RecommendationEngine.heroLimit, themeLimit: RecommendationEngine.themeLimit,
                         minimumRow: RecommendationEngine.minimumRow, current: later.current, still: later.still, holds: later.holds)
        }
        let plan = settled(later.home(), after: shown)
        XCTAssertEqual(Array(plan.hero.map(\.id).prefix(shown.hero.count - 1)), shown.hero.map(\.id).filter { $0 != watched && $0 != removed })
        XCTAssertEqual(plan.hero.count, shown.hero.count, "the gap is filled")
        let row = shown.rows[0].picks.map(\.id).filter { $0 != removed && $0 != watched }
        XCTAssertEqual(Array(plan.rows[0].picks.map(\.id).prefix(row.count)), row)
        let ids = plan.hero.map(\.id) + plan.rows.flatMap { $0.picks.map(\.id) }
        XCTAssertEqual(ids.count, Set(ids).count)
        XCTAssertFalse(ids.contains(removed) || ids.contains(watched))

        // The next day starts fresh.
        var yesterday = shown
        yesterday.day -= 1
        XCTAssertEqual(settled(later.home(), after: yesterday), later.home())
    }

    func testAReasonThatStoppedBeingTrueLeavesTheSameDay() {
        let shows = ["Severance", "Ozark", "Death Note", "Foundation", "Narcos", "Friends", "The Office"]
        var titles = Fixtures.library(planned: shows) { title in
            title.status = .watching
            title.watchedEpisodes = 8
            title.newEpisodes = 2
            title.lastActivity = Fixtures.ago(40)
        }
        func isNews(_ pick: HomePick) -> Bool { if case .newEpisodes? = pick.reason { true } else { false } }
        let shown = Fixtures.engine(titles).home()
        XCTAssertEqual(shown.rows.first?.kind, .newEpisodes)
        XCTAssertTrue(shown.hero.contains(where: isNews))
        // Their pages were opened: nothing is new about them, though they still wait.
        for index in titles.indices { titles[index].newEpisodes = 0 }
        let later = Fixtures.engine(titles)
        let plan = later.home().settled(after: shown, heroLimit: RecommendationEngine.heroLimit, themeLimit: RecommendationEngine.themeLimit,
                                        minimumRow: RecommendationEngine.minimumRow, current: later.current, still: later.still, holds: later.holds)
        XCTAssertEqual(plan.hero.map(\.id), shown.hero.map(\.id), "the hero keeps its titles")
        XCTAssertFalse((plan.hero + plan.rows.flatMap(\.picks)).contains(where: isNews))
        XCTAssertFalse(plan.rows.contains { $0.kind == .newEpisodes })
    }

    func testAPagesClaimLastsWhileTheTitleIsOnIt() {
        var titles = Fixtures.library(planned: ["Dune", "Moon"]) { title in
            title.pages = [.init(id: "p1", name: "First", addedAt: Fixtures.ago(90)), .init(id: "p2", name: "Second", addedAt: Fixtures.ago(80))]
        }
        XCTAssertEqual(Fixtures.engine(titles).still("Dune", .onPage("Second")), .onPage("Second"), "any page of the title, not only the first")
        XCTAssertTrue(Fixtures.engine(titles).holds("Dune", .page(id: "p2", name: "Second")))
        titles[titles.firstIndex { $0.name == "Dune" }!].pages.removeLast()
        let later = Fixtures.engine(titles)
        XCTAssertNil(later.still("Dune", .onPage("Second")))
        XCTAssertFalse(later.holds("Dune", .page(id: "p2", name: "Second")))
        XCTAssertTrue(later.holds("Dune", .topPicks), "taste may move without making a row untrue")
        XCTAssertEqual(later.still("Dune", .becauseOf("Alien")), .becauseOf("Alien"))
        XCTAssertNil(later.still("Dune", .downloaded))
    }

    func testAStartedTitleIsNeverCalledUnwatched() {
        let titles = Fixtures.library(planned: ["Severance", "Ozark", "Narcos"]) { title in
            title.status = .watching
            title.watchedEpisodes = 5
            title.lastActivity = Fixtures.ago(60)
            title.isDownloaded = true
            title.isFavorite = true
        }
        let engine = Fixtures.engine(titles)
        let hero = engine.home().hero
        XCTAssertEqual(hero.count, 3)
        XCTAssertFalse(hero.contains { $0.reason == .downloaded || $0.reason == .favorite }, "\(hero.map(\.reason))")
        for index in titles.indices {
            XCTAssertFalse(engine.reasons(index).contains(.downloaded) || engine.reasons(index).contains(.favorite))
        }
        let untouched = Fixtures.engine(Fixtures.library(planned: ["Dune"]) { $0.isDownloaded = true; $0.isFavorite = true })
        XCTAssertTrue(untouched.reasons(0).contains(.downloaded) && untouched.reasons(0).contains(.favorite))
    }

    // MARK: Title pages

    func testProviderAndOwnSuggestionsBecomeOneRow() {
        let titles = Fixtures.library(planned: everything.filter { $0 != "Heat" }, watched: ["Alien"]) { title in
            if title.name == "Gravity" { title.status = .dropped }
        }
        let engine = Fixtures.engine(titles)
        let seed = Fixtures.catalogue.first { $0.name == "Interstellar" }!
        let provider = ["Contact", "Gravity", "Alien", "THE MARTIAN", "Sunshine", "Interstellar", "Contact", "Ad Astra"]
            .map { TitleKey(name: $0, mediaType: "Movie", year: nil) }
        let entries = engine.related(to: seed, provider: provider)

        guard case .own(let first, let place) = entries[0] else { return XCTFail("a title both have comes first") }
        XCTAssertEqual(first.title.name, "The Martian")
        XCTAssertEqual(place, 3)
        let providerPlaces = entries.compactMap { if case .provider(let place) = $0 { place } else { nil } }
        XCTAssertEqual(providerPlaces, [0, 4, 7], "the provider's order, once each, without the page's own title")
        let own = entries.compactMap { if case .own(let pick, nil) = $0 { pick.title.name } else { nil } }
        XCTAssertTrue(own.contains("Arrival") || own.contains("Moon"), "\(own)")
        XCTAssertFalse(own.contains("Gravity"))
        XCTAssertEqual(entries[1], .provider(0))
        XCTAssertEqual(entries[2], .provider(4))
        if case .own = entries[3] {} else { XCTFail("ours are among the provider's, not after them") }
        guard case .own(let last, _) = entries.last else { return XCTFail() }
        XCTAssertEqual(last.title.name, "Alien", "what was finished goes last")

        let alone = engine.related(to: seed, provider: [])
        XCTAssertGreaterThanOrEqual(alone.count, 4, "no provider list: the library fills the row")
        // An unknown title from another provider still finds its like.
        var stranger = RecommendationTitle(id: "x", name: "Sunshine", mediaType: "Movie")
        stranger.genres = ["Sci-Fi"]
        stranger.plot = "Astronauts fly a spaceship to reignite the dying sun and save Earth."
        XCTAssertGreaterThanOrEqual(engine.related(to: stranger, provider: []).count, 3)
        XCTAssertTrue(Fixtures.engine([]).related(to: stranger, provider: []).isEmpty)
    }

    // MARK: Parts

    func testTitleKeys() throws {
        XCTAssertTrue(TitleKey(name: "Dune (2021)", mediaType: "Movie", year: 2021).matches(TitleKey(name: "DUNE", mediaType: "movie", year: 2022)))
        XCTAssertFalse(TitleKey(name: "Dune", mediaType: "Movie", year: 1984).matches(TitleKey(name: "Dune", mediaType: "Movie", year: 2021)))
        XCTAssertFalse(TitleKey(name: "Fargo", mediaType: "Movie", year: nil).matches(TitleKey(name: "Fargo", mediaType: "TvSeries", year: nil)))
        XCTAssertFalse(TitleKey(name: "…", mediaType: "Movie", year: nil).matches(TitleKey(name: "!!", mediaType: "Movie", year: nil)))
        // A year that is part of the name tells it from another title.
        XCTAssertFalse(TitleKey(name: "Wonder Woman", mediaType: "Movie", year: 2017).matches(TitleKey(name: "Wonder Woman 1984", mediaType: "Movie", year: nil)))
        XCTAssertFalse(TitleKey(name: "Blade Runner", mediaType: "Movie", year: nil).matches(TitleKey(name: "Blade Runner 2049", mediaType: "Movie", year: 2017)))
        XCTAssertTrue(TitleKey(name: "Blade Runner 2049", mediaType: "Movie", year: nil).matches(TitleKey(name: "Blade Runner 2049 (2017)", mediaType: "Movie", year: nil)))
        XCTAssertTrue(TitleKey(name: "Dune 2021", mediaType: "Movie", year: 2021).matches(TitleKey(name: "Dune", mediaType: "Movie", year: nil)))
        XCTAssertFalse(TitleKey(name: "Dune [1984]", mediaType: "Movie", year: nil).matches(TitleKey(name: "Dune", mediaType: "Movie", year: 2021)))
        XCTAssertTrue(TitleKey(name: "(2012)", mediaType: "Movie", year: nil).isUsable, "nothing but a year is still a name")
        let key = TitleKey(name: "Amélie", mediaType: "Movie", year: 2001)
        XCTAssertEqual(try XCTUnwrap(TitleKey(storage: key.storage)), key)
        XCTAssertNil(TitleKey(storage: "junk"))
        XCTAssertEqual(TitleKey.franchise(of: "John Wick: Chapter 2"), TitleKey.franchise(of: "John Wick 4"))
        XCTAssertEqual(TitleKey.franchise(of: "Dune: Part Two"), "dune")
        XCTAssertNil(TitleKey.franchise(of: "It"))
    }

    func testGenresBecomeOneVocabulary() {
        XCTAssertEqual(GenreNames.normalized(["Sci-Fi & Fantasy", "Action & Adventure"]), ["science fiction", "fantasy", "action", "adventure"])
        XCTAssertEqual(GenreNames.normalized(["Science Fiction", "sci-fi", "HD", "2021", "Movies", "Drama, Crime"]), ["science fiction", "drama", "crime"])
        XCTAssertEqual(GenreNames.display("science fiction"), "Science Fiction")
        XCTAssertTrue(GenreNames.normalized(["", " ", "1080p"]).isEmpty)
    }

    func testHabitsLearnWhatEachHourIsFor() {
        let calendar = Fixtures.calendar
        let tuesdayEvening = calendar.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 21))!
        let saturdayEvening = calendar.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 21))!
        let plays = (0..<20).flatMap { week -> [ViewingHabits.Play] in
            [.init(date: tuesdayEvening.addingTimeInterval(-Double(week) * 7 * 86_400), isFilm: false),
             .init(date: saturdayEvening.addingTimeInterval(-Double(week) * 7 * 86_400), isFilm: true)]
        }
        let habits = ViewingHabits(plays: plays, calendar: calendar)
        XCTAssertGreaterThan(habits.fit(isFilm: true, at: saturdayEvening, calendar: calendar), 0.8)
        XCTAssertLessThan(habits.fit(isFilm: true, at: tuesdayEvening, calendar: calendar), 0.2)
        XCTAssertEqual(ViewingHabits().fit(isFilm: true, at: tuesdayEvening, calendar: calendar), 0.5)
    }

    func testReasonsReadLikeSentences() {
        func text(_ days: Double) -> String {
            PickReason.savedLongAgo(Fixtures.ago(days)).text(now: Fixtures.now, calendar: Fixtures.calendar)
        }
        XCTAssertEqual(text(0.2), "Saved today")
        XCTAssertEqual(text(1.1), "Saved a day ago")
        XCTAssertEqual(text(20), "Saved 2 weeks ago")
        XCTAssertEqual(text(100), "Saved 3 months ago")
        XCTAssertEqual(text(400), "Saved a year ago")
        XCTAssertEqual(text(-5), "Saved today", "a clock set back never counts down")
    }

    func testEngagementOrdersWhatPeopleDo() {
        func weight(_ edit: (inout RecommendationTitle) -> Void) -> Double {
            var title = RecommendationTitle(id: "a", name: "A", mediaType: "Movie")
            title.lastActivity = Fixtures.now
            edit(&title)
            return Engagement.weight(title, now: Fixtures.now)
        }
        let loved = weight { $0.status = .completed; $0.isFavorite = true; $0.rating = 5; $0.filmWatched = true }
        let finished = weight { $0.status = .completed; $0.filmWatched = true }
        let planned = weight { $0.status = .planToWatch }
        let dropped = weight { $0.status = .dropped }
        let left = weight { $0.hasResumePoint = true; $0.progress = 0.05; $0.lastActivity = Fixtures.ago(90) }
        XCTAssertGreaterThan(loved, finished)
        XCTAssertGreaterThan(finished, planned)
        XCTAssertGreaterThan(planned, 0)
        XCTAssertLessThan(left, 0)
        XCTAssertLessThan(dropped, left)
        let old = weight { $0.status = .completed; $0.filmWatched = true; $0.lastActivity = Fixtures.ago(3 * 365) }
        XCTAssertLessThan(old, finished * 0.6)
        XCTAssertGreaterThan(old, finished * 0.3, "an old favourite still counts")
    }

    func testPlotVectorsBringLikePlotsTogether() {
        // Two clusters around a common direction, as sentence vectors have.
        func vector(_ cluster: Int, _ number: Int) -> [Int8] {
            (0..<16).map { index -> Int8 in
                let noise: Int = (index * 7 + number * 5) % 9
                let own: Int = index / 8 == cluster ? 20 : 0
                return Int8(80 + own + noise)
            }
        }
        let vectors = (0..<30).map { vector($0 % 2, $0) } + [[]]
        let space = PlotVectorSpace(vectors)
        var likeness = [Float](repeating: 0, count: 31)
        space.blend(vector(0, 99), into: &likeness)
        XCTAssertGreaterThan(likeness[0], 0.1)
        XCTAssertLessThan(likeness[1], 0.02)
        XCTAssertEqual(likeness[30], 0)
        // Too few vectors, or a different kind: nothing changes.
        var few = [Float](repeating: 0.5, count: 2)
        PlotVectorSpace([vector(0, 1), vector(1, 2)]).blend(vector(0, 1), into: &few)
        XCTAssertEqual(few, [0.5, 0.5])
    }

    // MARK: Size

    func testTenThousandTitlesAreRankedQuickly() {
        let genres = ["Action", "Drama", "Comedy", "Horror", "Romance", "Crime", "Science Fiction", "Fantasy", "Mystery", "Family"]
        let letters = Array("abcdefghijklmnopqrstuvwxyz")
        let words = (0..<4000).map { number -> String in
            "word" + String([letters[number % 26], letters[(number / 26) % 26], letters[(number / 676) % 26]])
        }
        let titles = (0..<10_000).map { number -> RecommendationTitle in
            var title = RecommendationTitle(id: "t\(number)", name: "\(words[(number * 13) % 4000]) \(words[(number * 29 + 7) % 4000])", mediaType: number % 3 == 0 ? "TvSeries" : "Movie")
            title.sources = [.init(id: title.id, providerName: "P", providerID: "p", url: "u")]
            title.genres = [genres[number % 10], genres[(number / 10) % 10], genres[(number / 7) % 10]]
            title.people = (0..<6).map { "Person \((number * 31 + $0 * 977) % 5000)" }
            title.plot = (0..<30).map { words[(number * 17 + $0 * 311) % words.count] }.joined(separator: " ")
            title.year = 1960 + number % 65
            title.score = 40 + number % 55
            title.savedAt = Fixtures.ago(Double(number % 900))
            title.lastActivity = title.savedAt
            title.status = number % 4 == 0 ? .completed : .planToWatch
            title.isFavorite = number % 40 == 0
            return title
        }
        let start = ContinuousClock.now
        let engine = Fixtures.engine(titles)
        let plan = engine.home()
        let took = ContinuousClock.now - start
        let relatedStart = ContinuousClock.now
        let related = engine.related(to: titles[40])
        let relatedTook = ContinuousClock.now - relatedStart
        print("recommendations for 10,000 titles: plan \(took), related \(relatedTook)")
        XCTAssertFalse(plan.isEmpty)
        XCTAssertFalse(related.isEmpty, "nothing like \(titles[40].genres)")
        // Unoptimised test builds are many times slower than the app.
        XCTAssertLessThan(took, .seconds(20))
        XCTAssertLessThan(relatedTook, .seconds(2))
    }
}
