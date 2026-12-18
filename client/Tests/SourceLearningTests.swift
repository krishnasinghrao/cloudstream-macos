import XCTest
@testable import CloudStream

/// 3.5 (PLAY-21): learned source ranking per show, its rules and its store.
@MainActor
final class SourceLearningTests: XCTestCase {
    private let day: TimeInterval = 24 * 60 * 60
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func link(_ source: String, host: String = "cdn.example", quality: Int = 1080) -> StreamLinkDto {
        StreamLinkDto(url: "https://\(host)/\(source).m3u8", name: source, source: source, quality: quality, type: "video")
    }

    /// A record for `source`'s links at `quality` (1080 by default, as `link`).
    private func record(_ source: String, _ signals: [SourceLearning.Signal], at date: Date? = nil,
                        host: String? = nil, quality: Int = 1080) -> SourceLearning.Record {
        var record: SourceLearning.Record?
        for signal in signals {
            record = SourceLearning.recording(signal, into: record, sourceKey: "\(source)@\(quality)", host: host, quality: quality,
                                              now: date ?? start)
        }
        return record!
    }

    private func show(_ name: String) -> DetailsDto {
        DetailsDto(provider: "prov", url: "u/\(name)", name: name, type: "TvSeries", posterUrl: nil, backgroundPosterUrl: nil,
                   logoUrl: nil, plot: nil, year: nil, durationMinutes: nil, score: nil, tags: [], actors: [], contentRating: nil,
                   comingSoon: false, episodes: [], movieData: nil)
    }

    func testTheWeightsAreThePlansTable() {
        let weights = Dictionary(uniqueKeysWithValues: SourceLearning.Signal.allCases.map { ($0, $0.weight) })
        XCTAssertEqual(weights, [.pickedByHand: 3, .playedToTheEnd: 2, .fastStart: 1, .slowStart: -1, .switchedAway: -2, .failed: -3])
    }

    func testOlderEventsFadeToHalfAfterTwoWeeks() {
        XCTAssertEqual(SourceLearning.decayed(4, from: start, to: start.addingTimeInterval(14 * day)), 2, accuracy: 0.001)
        XCTAssertEqual(SourceLearning.decayed(4, from: start, to: start.addingTimeInterval(28 * day)), 1, accuracy: 0.001)
        XCTAssertEqual(SourceLearning.decayed(4, from: start, to: start), 4)
        // A new event adds to the faded score, not the old one.
        let old = record("src-a", [.failed, .failed, .failed])
        let later = SourceLearning.recording(.playedToTheEnd, into: old, sourceKey: "src-a@1080", host: nil, quality: nil,
                                             now: start.addingTimeInterval(14 * day))
        XCTAssertEqual(later.score, -9 / 2 + 2, accuracy: 0.001)
        XCTAssertEqual(later.events, 4)
    }

    func testNothingIsReorderedBeforeThreeEvents() {
        XCTAssertNil(SourceLearning.effectiveScore(record("src-a", [.failed, .failed]), now: start))
        XCTAssertEqual(SourceLearning.effectiveScore(record("src-a", [.failed, .failed, .failed]), now: start), -9)
        let scores = SourceLearning.scores(for: [link("src-a"), link("src-b")],
                                           show: [record("src-a", [.failed, .failed])], otherShows: [], now: start)
        XCTAssertEqual(scores, [:])
    }

    func testOtherShowsOfTheSameExtensionGiveASmallCappedHeadStart() {
        let elsewhere = [record("src-a", [.playedToTheEnd, .playedToTheEnd, .fastStart]),   // +5
                         record("src-a", [.fastStart, .fastStart, .fastStart]),              // +3
                         record("src-b", [.failed, .failed, .failed, .failed])]              // -12
        let scores = SourceLearning.scores(for: [link("src-a"), link("src-b"), link("src-c")], show: [], otherShows: elsewhere, now: start)
        XCTAssertEqual(scores["src-a@1080"] ?? 0, 1, accuracy: 0.001, "a quarter of the average (4), capped at 1")
        XCTAssertEqual(scores["src-b@1080"] ?? 0, -1, accuracy: 0.001, "capped either way")
        XCTAssertNil(scores["src-c@1080"])
        // The show's own record, once it counts, wins over the head start.
        let own = SourceLearning.scores(for: [link("src-a")], show: [record("src-a", [.failed, .failed, .failed])],
                                        otherShows: elsewhere, now: start)
        XCTAssertEqual(own["src-a@1080"], -9)
    }

    func testARenamedSourceKeepsItsRecordThroughItsHost() {
        let learned = record("old-name", [.playedToTheEnd, .playedToTheEnd, .playedToTheEnd], host: "video.example")
        let scores = SourceLearning.scores(for: [link("new-name", host: "video.example"), link("other", host: "elsewhere.example")],
                                           show: [learned], otherShows: [], now: start)
        XCTAssertEqual(scores["new-name@1080"], 6)
        XCTAssertNil(scores["other@1080"])
        // Not when the old name is still offered: then it is a different source.
        let both = SourceLearning.scores(for: [link("new-name", host: "video.example"), link("old-name", host: "video.example")],
                                         show: [learned], otherShows: [], now: start)
        XCTAssertNil(both["new-name@1080"])
        XCTAssertEqual(both["old-name@1080"], 6)
        // Nor at another quality: the old name's 1080p record says nothing about a 720p link.
        let other = SourceLearning.scores(for: [link("new-name", host: "video.example", quality: 720)],
                                          show: [learned], otherShows: [], now: start)
        XCTAssertNil(other["new-name@720"])
    }

    func testEachQualityOfASourceIsLearnedApart() {
        XCTAssertEqual(SourceLearning.key(link("Src-A", quality: 2160)), "src-a@2160")
        XCTAssertEqual(SourceLearning.key(link("src-a", quality: 0)), "src-a@0")
        XCTAssertTrue(SourceLearning.isLearningKey("src-a@2160"))
        XCTAssertFalse(SourceLearning.isLearningKey("src-a"), "a record from before learning was per quality")
        XCTAssertFalse(SourceLearning.isLearningKey("user@example"))
        let fast720 = record("src-a", [.fastStart, .fastStart, .fastStart], quality: 720)
        let scores = SourceLearning.scores(for: [link("src-a", quality: 720), link("src-a", quality: 2160)],
                                           show: [fast720], otherShows: [], now: start)
        XCTAssertEqual(scores, ["src-a@720": 3], "the 720p file's fast starts say nothing about the 4K file")
    }

    func testLabelsNeedEnoughHistory() {
        XCTAssertEqual(SourceLearning.label(record("a", [.playedToTheEnd, .fastStart, .fastStart]), now: start), "Usually works")
        XCTAssertEqual(SourceLearning.label(record("a", [.failed, .fastStart, .fastStart]), now: start), nil)
        XCTAssertEqual(SourceLearning.label(record("a", [.failed, .slowStart, .fastStart]), now: start), "Often fails")
        XCTAssertNil(SourceLearning.label(record("a", [.pickedByHand, .pickedByHand]), now: start), "two events say nothing yet")
        XCTAssertNil(SourceLearning.label(nil, now: start))
    }

    func testTheQualityItPlayedWellAtIsKept() {
        let r = SourceLearning.recording(.playedToTheEnd, into: nil, sourceKey: "a", host: nil, quality: 720, now: start)
        XCTAssertEqual(r.quality, 720)
        let failed = SourceLearning.recording(.failed, into: r, sourceKey: "a", host: nil, quality: 1080, now: start)
        XCTAssertEqual(failed.quality, 720, "a failure does not teach a quality")
    }

    func testTheStoreKeepsEachShowsCountersAndResetsOneShow() throws {
        let store = LibraryStore(inMemory: true)
        let (first, second) = (show("first"), show("second"))
        for _ in 0..<3 {
            try store.recordSourceSignal(.failed, details: first, sourceKey: "src-a", host: "cdn.example", quality: 1080, now: start)
        }
        try store.recordSourceSignal(.playedToTheEnd, details: second, sourceKey: "src-a", host: nil, quality: 720, now: start)
        let firstRecords = try store.learnedSources(details: first)
        XCTAssertEqual(firstRecords.count, 1)
        XCTAssertEqual(firstRecords.first?.events, 3)
        XCTAssertEqual(firstRecords.first?.score ?? 0, -9, accuracy: 0.001)
        XCTAssertEqual(firstRecords.first?.host, "cdn.example")
        let others = try store.learnedSources(providerKey: "prov", excludingItemID: LibraryStore.itemID(for: first))
        XCTAssertEqual(others.map(\.quality), [720], "the other show's record, for the head start")
        XCTAssertEqual(try store.resetLearnedSources(details: first), 1)
        XCTAssertTrue(try store.learnedSources(details: first).isEmpty)
        XCTAssertEqual(try store.learnedSources(details: second).count, 1, "other shows keep theirs")
        // Not in backups: a restore that replaces the library drops them.
        try store.importSnapshot(.init(items: [], episodes: [], playback: []), mode: .replace)
        XCTAssertTrue(try store.learnedSources(details: second).isEmpty)
    }

    // MARK: What the player counts (PLAY-21)

    private func player(learning: Bool = true) -> (PlayerViewModel, () -> [String]) {
        let vm = PlayerViewModel()
        var events: [String] = []
        vm.recordSourceSignal = { signal, _, link in events.append("\(signal.rawValue):\(LinkRanker.sourceKey(link))") }
        vm.isOnline = { true }
        vm.networkSettled = { true }
        vm.fastStartLimit = .seconds(60)
        let saved = UserPreferences.shared.learnSourceRanking
        UserPreferences.shared.learnSourceRanking = learning
        addTeardownBlock { @MainActor in UserPreferences.shared.learnSourceRanking = saved }
        return (vm, { events })
    }

    private func start(_ vm: PlayerViewModel, _ sources: [String]) {
        // A show of its own: a hand pick is remembered for its title.
        vm.playResolved(details: show(UUID().uuidString), episode: nil, links: sources.map { link($0) })
        vm.videoView = FakeTransport()
    }

    func testAFailureCountsOnceAnotherSourcePlaysAndAFastStartCounts() {
        let (vm, events) = player()
        defer { vm.close() }
        start(vm, ["src-a", "src-b"])
        vm.handlePlaybackError(reason: "loading_failed")
        XCTAssertEqual(events(), [], "held until another source plays")
        vm.handlePlaybackRestart()
        XCTAssertEqual(events(), ["failed:src-a", "fastStart:src-b"])
    }

    func testWhenEverySourceFailsNoneIsBlamed() {
        let (vm, events) = player()
        defer { vm.close() }
        start(vm, ["src-a", "src-b"])
        vm.handlePlaybackError(reason: "loading_failed")
        vm.handlePlaybackError(reason: "loading_failed")
        XCTAssertEqual(vm.phase, .failed)
        XCTAssertEqual(events(), [])
    }

    func testOfflineOrJustAfterWakingNothingCountsAgainstASource() {
        let (vm, events) = player()
        defer { vm.close() }
        vm.networkSettled = { false }
        vm.wakeRetryDelay = .zero
        start(vm, ["src-a", "src-b"])
        vm.handlePlaybackError(reason: "loading_failed") // retried once (PLAY-17)
        vm.handlePlaybackError(reason: "loading_failed") // then the next mirror
        vm.handlePlaybackRestart()
        XCTAssertFalse(events().contains { $0.hasPrefix("failed") }, "\(events())")
        XCTAssertEqual(events(), ["fastStart:src-b"], "a good start still counts")
    }

    func testARefusedPickAndABusySiteDoNotCountAgainstTheirSource() async {
        let (vm, events) = player()
        defer { vm.close() }
        vm.rateLimitRetryDelay = .zero
        start(vm, ["src-a", "src-b", "src-c"])
        vm.handlePlaybackRestart()
        vm.selectMirror(1)
        vm.handlePlaybackError(reason: "loading_failed/http_403") // the pick: back to src-a
        vm.handlePlaybackRestart()
        XCTAssertFalse(events().contains("failed:src-b"), "\(events())")
        vm.selectMirror(2)
        vm.handlePlaybackError(reason: "loading_failed/http_429") // tried once more
        try? await Task.sleep(for: .milliseconds(100))
        vm.handlePlaybackError(reason: "loading_failed/http_429")
        vm.handlePlaybackRestart()
        XCTAssertFalse(events().contains { $0.hasPrefix("failed") }, "\(events())")
    }

    func testASlowStartCounts() {
        let (vm, events) = player()
        defer { vm.close() }
        vm.fastStartLimit = .zero
        vm.slowStartLimit = .zero
        start(vm, ["src-a"])
        vm.handlePlaybackRestart()
        XCTAssertEqual(events(), ["slowStart:src-a"])
    }

    func testAHandPickCountsOnceItPlaysAndTheSourceLeftEarlyCountsAgainst() async {
        let (vm, events) = player()
        defer { vm.close() }
        vm.manualPickHold = .milliseconds(50)
        start(vm, ["src-a", "src-b"])
        vm.handlePlaybackRestart()
        vm.selectMirror(1)
        vm.handlePlaybackRestart()
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(events(), ["fastStart:src-a", "switchedAway:src-a", "fastStart:src-b", "pickedByHand:src-b"])
    }

    func testAHandPickAbandonedWithinSecondsCountsNeitherWay() async {
        let (vm, events) = player()
        defer { vm.close() }
        vm.manualPickHold = .seconds(30)
        vm.fastStartLimit = .zero
        start(vm, ["src-a", "src-b"])
        vm.handlePlaybackRestart()
        vm.selectMirror(1)
        vm.handlePlaybackRestart()
        vm.selectMirror(0) // straight back
        vm.handlePlaybackRestart()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(events(), ["switchedAway:src-a"], "src-b: neither picked by hand nor switched away from")
    }

    func testPlayingToNearTheEndCountsOnce() {
        let (vm, events) = player()
        defer { vm.close() }
        vm.fastStartLimit = .zero
        start(vm, ["src-a"])
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 1420, duration: 1440)
        vm.handleEndOfFile()
        XCTAssertEqual(events(), ["playedToTheEnd:src-a"])
    }

    func testASourceLeftForBufferingCountsAsFailed() async throws {
        let (vm, events) = player()
        defer { vm.close() }
        let savedAction = UserPreferences.shared.stallAction
        defer { UserPreferences.shared.stallAction = savedAction }
        UserPreferences.shared.stallAction = .switchAutomatically
        vm.fastStartLimit = .zero
        vm.starvationPolicy = .init(settle: .zero, starvedTotal: .seconds(60), window: .seconds(120), long: .milliseconds(80))
        start(vm, ["src-a", "src-b"])
        vm.handlePlaybackRestart()
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1)
        XCTAssertEqual(events(), ["failed:src-a"])
    }

    func testNothingIsCountedWithLearningOffOrForAStreamOutsideHistory() {
        let (vm, events) = player(learning: false)
        defer { vm.close() }
        start(vm, ["src-a", "src-b"])
        vm.handlePlaybackError(reason: "loading_failed")
        vm.handlePlaybackRestart()
        XCTAssertEqual(events(), [])
        UserPreferences.shared.learnSourceRanking = true
        vm.playResolved(details: show("trailer"), episode: nil, links: [link("src-a")], persistsProgress: false)
        vm.handlePlaybackRestart()
        XCTAssertEqual(events(), [])
    }

    // MARK: Using what was learned (PLAY-22)

    func testTheTrustOrderIsHandPickThenTheUsersOrderThenQualityThenLearned() {
        let links = [link("src-a"), link("src-b"), link("src-c")]
        var prefs = SourcePreferences()
        prefs.priority = ["src-a"]
        let learned = ["src-b@1080": 6.0, "src-a@1080": -9.0, "src-c@1080": -3.0]
        XCTAssertEqual(LinkRanker.rank(links, prefs, remembered: nil, learned: learned).map(LinkRanker.sourceKey), ["src-a", "src-b", "src-c"],
                       "the user's first source stays first whatever it scored; learning orders the sources the user left unranked")
        XCTAssertEqual(LinkRanker.rank(links, prefs, remembered: RememberedSource(key: "src-a", quality: nil), learned: learned)
            .map(LinkRanker.sourceKey).first, "src-a", "the title's hand-picked source always wins")
        XCTAssertEqual(LinkRanker.rank(links, prefs, remembered: nil, learned: [:]).map(LinkRanker.sourceKey), ["src-a", "src-b", "src-c"],
                       "nothing learned: the order as before")
        prefs.avoided = ["src-b"]
        XCTAssertEqual(LinkRanker.rank(links, prefs, remembered: nil, learned: learned).map(LinkRanker.sourceKey).last, "src-b",
                       "an avoided source stays last whatever it scored")
    }

    func testLearningNeverPutsALowerQualityFirst() {
        let links = [link("fast", quality: 720), link("slow", quality: 2160)]
        let learned = ["fast@720": 9.0, "slow@2160": -3.0]
        XCTAssertEqual(LinkRanker.rank(links, SourcePreferences(), remembered: nil, learned: learned).map(\.quality), [2160, 720])
    }

    func testARefusedLinkDoesNotCountAgainstItsSource() {
        let (vm, events) = player()
        defer { vm.close() }
        start(vm, ["src-a", "src-b"])
        vm.handlePlaybackError(reason: "loading_failed/http_403")
        vm.handlePlaybackRestart()
        XCTAssertEqual(events(), ["fastStart:src-b"], "a refusal is most often the request's identity, not the source")
    }

    func testRecordsFromBeforeQualityLearningAreClearedOnce() throws {
        let store = LibraryStore(inMemory: true)
        let details = show("legacy")
        try store.recordSourceSignal(.failed, details: details, sourceKey: "src-a", host: nil, quality: 1080, now: start)
        try store.recordSourceSignal(.failed, details: details, sourceKey: "src-a@1080", host: nil, quality: 1080, now: start)
        try store.clearLegacyLearnedSources(again: true)
        XCTAssertEqual(try store.learnedSources(details: details).map(\.sourceKey), ["src-a@1080"])
    }

    func testASourceThatOftenFailsDoesNotStartAtOnce() {
        let none = SourcePreferences()
        let candidate = link("src-a")
        XCTAssertTrue(PlayerViewModel.startsImmediately(candidate, remembered: nil, preferences: none, learnedScore: -2))
        XCTAssertFalse(PlayerViewModel.startsImmediately(candidate, remembered: nil, preferences: none, learnedScore: -3))
        XCTAssertTrue(PlayerViewModel.startsImmediately(candidate, remembered: RememberedSource(key: "src-a", quality: nil), preferences: none,
                                                        learnedScore: -9), "unless the user picked it for this title")
    }

    func testAShowsLearnedRankingOrdersItsSourcesUnlessLearningIsOff() {
        for learning in [true, false] {
            let (vm, _) = player(learning: learning)
            let now = Date()
            vm.learnedSourceRecords = { _ in
                (show: [self.record("src-b", [.playedToTheEnd, .playedToTheEnd, .fastStart], at: now),
                        self.record("src-a", [.failed, .failed, .failed], at: now)], others: [])
            }
            start(vm, ["src-a", "src-b", "src-c"])
            let order = vm.session?.links.map(LinkRanker.sourceKey)
            XCTAssertEqual(order, learning ? ["src-b", "src-c", "src-a"] : ["src-a", "src-b", "src-c"])
            XCTAssertEqual(vm.activeLink.map(LinkRanker.sourceKey), order?.first)
            vm.close()
        }
    }

    // MARK: What the user sees (PLAY-23)

    func testThePickerLabelsASourceAndATitleCanBeReset() {
        for learning in [true, false] {
            let (vm, _) = player(learning: learning)
            let now = Date()
            var reset: [String] = []
            vm.resetLearnedSourcesAction = { reset.append($0.url) }
            vm.learnedSourceRecords = { _ in
                (show: [self.record("src-b", [.playedToTheEnd, .playedToTheEnd, .fastStart], at: now),
                        self.record("src-a", [.failed, .failed, .failed], at: now),
                        self.record("src-c", [.fastStart], at: now)], others: [])
            }
            start(vm, ["src-a", "src-b", "src-c"])
            let labels = ["src-a", "src-b", "src-c"].map { vm.learnedLabel(for: self.link($0)) }
            XCTAssertEqual(labels, learning ? ["Often fails", "Usually works", nil] : [nil, nil, nil])
            XCTAssertEqual(vm.hasLearnedSources, learning)
            if learning {
                vm.resetLearnedSources()
                XCTAssertEqual(reset, [vm.session?.details.url ?? ""])
                XCTAssertNil(vm.learnedLabel(for: link("src-a")))
                XCTAssertFalse(vm.hasLearnedSources)
            }
            vm.close()
        }
    }
}
