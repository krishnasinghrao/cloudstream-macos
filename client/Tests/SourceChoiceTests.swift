import XCTest
@testable import CloudStream

/// Which link plays beside or after another one, and when a stream that
/// stands still is left.
final class SourceChoiceTests: XCTestCase {
    private func link(_ name: String, host: String? = nil, quality: Int = 1080) -> StreamLinkDto {
        StreamLinkDto(url: "https://\(host ?? name).example/\(name).mp4", name: name, source: "src-\(name)", quality: quality, type: "video")
    }

    private func companion(of current: Int = 0, _ links: [StreamLinkDto], failed: Set<String> = [], setAside: SetAsideHosts = .init(),
                           canStandBy: (StreamLinkDto) -> Bool = { _ in true }) -> Int? {
        SourceChoice.companion(of: current, in: links, failed: failed, setAside: setAside, canStandBy: canStandBy)
    }

    func testTheCompanionHasTheSameQualityBeforeAnotherOne() {
        let links = [link("a"), link("low", quality: 720), link("b"), link("c")]
        XCTAssertEqual(companion(links), 2, "the best ranked one of the same quality")
        XCTAssertEqual(companion([links[0], links[1]]), 1, "else another quality")
        XCTAssertEqual(companion(of: 2, links), 3, "links before it had their turn")
        XCTAssertNil(companion(of: 3, links))
    }

    func testTheCompanionIsOnAnotherHostAndMayBeLoaded() {
        let links = [link("a", host: "one"), link("b", host: "one"), link("c", host: "two"), link("d", host: "three")]
        XCTAssertEqual(companion(links), 2, "the same host is as silent")
        XCTAssertNil(companion(Array(links.prefix(2))))
        XCTAssertEqual(companion(links, failed: [links[2].url]), 3)
        XCTAssertEqual(companion(links, canStandBy: { $0.name != "c" }), 3)
        var setAside = SetAsideHosts()
        setAside.add(links[2])
        XCTAssertEqual(companion(links, setAside: setAside), 3)
        XCTAssertEqual(companion(Array(links.prefix(3)), setAside: setAside), 2, "set aside is still better than nothing")
    }

    func testAHostSetAsideComesBackAfterFiveMinutes() {
        var hosts = SetAsideHosts()
        let now = ContinuousClock.now
        hosts.add(link("a"), now: now)
        XCTAssertTrue(hosts.contains(link("other", host: "a"), now: now + .seconds(299)))
        XCTAssertFalse(hosts.contains(link("b"), now: now))
        XCTAssertFalse(hosts.contains(link("a"), now: now + .seconds(301)))
        hosts.remove(link("a"))
        XCTAssertFalse(hosts.contains(link("a"), now: now))
    }

    func testOnlyAHostsOwnFailuresSetItAside() {
        for reason in ["silent_source", "load_deadline", "starved", "loading_failed", "loading_failed/http_503", "loading_failed/http_429",
                       "read_failed/connection"] {
            XCTAssertTrue(SetAsideHosts.isTheHosts(reason), reason)
        }
        for reason in ["loading_failed/http_404", "loading_failed/http_403", "read_failed/http_403", "unrecognized_file_format", "unknown"] {
            XCTAssertFalse(SetAsideHosts.isTheHosts(reason), reason)
        }
    }

    func testAfterAFailureAHostSetAsideComesLast() {
        let links = [link("a"), link("b"), link("c")]
        var setAside = SetAsideHosts()
        setAside.add(links[1])
        XCTAssertEqual(SourceChoice.nextLink(after: 0, in: links, failed: [], busyHost: nil, setAside: setAside), 2)
        XCTAssertEqual(SourceChoice.afterStarving(in: links, current: 0, setAside: setAside), 2)
        setAside.add(links[2])
        XCTAssertEqual(SourceChoice.nextLink(after: 0, in: links, failed: [], busyHost: nil, setAside: setAside), 1, "but it is never left out")
        XCTAssertEqual(SourceChoice.afterStarving(in: links, current: 0, setAside: setAside), 1)
    }

    func testDoNothingKeepsAStarvedSource() {
        func step(_ verdict: StreamFit.Verdict, starved: Int = 0, next: Int? = 1, _ action: StallAction = .switchAutomatically) -> SourceChoice.StarvedStep {
            SourceChoice.afterStarvation(verdict, isOnline: true, starvedSources: starved, next: next, action: action)
        }
        XCTAssertEqual(step(.sourceSlow, .never), .hold("setting"))
        XCTAssertEqual(step(.unknown, .never), .hold("setting"))
        XCTAssertEqual(step(.sourceSlow), .change(to: 1))
        XCTAssertEqual(step(.keepingUp), .hold("keeping_up"))
        XCTAssertEqual(step(.connectionSlow), .change(to: 1), "one other source is tried")
        XCTAssertEqual(step(.connectionSlow, starved: 1), .lowerQuality(orHold: "network"), "then the line is to blame")
        XCTAssertEqual(step(.sourceSlow, starved: 2), .lowerQuality(orHold: "network"))
        XCTAssertEqual(step(.sourceSlow, next: nil), .lowerQuality(orHold: "no_mirror"))
        XCTAssertEqual(SourceChoice.afterStarvation(.sourceSlow, isOnline: false, starvedSources: 0, next: 1, action: .switchAutomatically), .hold("offline"))
    }

    // MARK: When a stream has starved

    private let start = ContinuousClock.now
    private func at(_ seconds: Double) -> ContinuousClock.Instant { start + .seconds(seconds) }

    func testTheNextSourceGetsReadyBeforeThisOneIsLeft() {
        var watch = StarvationWatch()
        watch.noteDisruption(now: at(0))
        watch.stallBegan(now: at(20))
        XCTAssertEqual(watch.level(now: at(24)), .fine)
        XCTAssertEqual(watch.nextCheck(now: at(24)), .seconds(1))
        XCTAssertEqual(watch.level(now: at(25)), .prepare)
        XCTAssertEqual(watch.nextCheck(now: at(25)), .seconds(3), "the total comes next")
        XCTAssertEqual(watch.level(now: at(44)), .prepare)
        XCTAssertEqual(watch.level(now: at(45)), .leave("long_stall"), "25 s at once, as before")
        XCTAssertNil(watch.nextCheck(now: at(45)))
    }

    func testShortStopsAddUpAndFade() {
        var watch = StarvationWatch()
        watch.noteDisruption(now: at(-100))
        for round in 0..<3 {
            watch.stallBegan(now: at(Double(round) * 15))
            XCTAssertEqual(watch.stallEnded(now: at(Double(round) * 15 + 10)), .seconds(10))
        }
        XCTAssertEqual(watch.level(now: at(41)), .leave("starved"))
        XCTAssertEqual(watch.level(now: at(125)), .prepare, "older than two minutes counts no more")
        XCTAssertEqual(watch.level(now: at(170)), .fine)
        watch.startOver(now: at(41))
        XCTAssertEqual(watch.level(now: at(41)), .fine)
        XCTAssertNil(watch.stallEnded())
    }

    func testBufferingRightAfterAJumpDoesNotCount() {
        var watch = StarvationWatch()
        watch.noteDisruption(now: at(0))
        watch.stallBegan(now: at(1))
        XCTAssertEqual(watch.starved(now: at(9)).current, .zero)
        XCTAssertEqual(watch.starved(now: at(12)).current, .seconds(2))
        watch.reset()
        XCTAssertFalse(watch.isStalled)
    }

    func testABusySiteIsLeftAloneAsLongAsItAsks() {
        let policy = GiveUpPolicy()
        XCTAssertEqual(policy.busyWait(asked: nil), .seconds(3))
        XCTAssertEqual(policy.busyWait(asked: .seconds(1)), .seconds(3))
        XCTAssertEqual(policy.busyWait(asked: .seconds(12)), .seconds(12))
        XCTAssertEqual(policy.busyWait(asked: .seconds(600)), .seconds(30))
    }
}
