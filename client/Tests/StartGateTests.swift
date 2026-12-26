import XCTest
@testable import CloudStream

/// How long a start waits for a better link, told with a clock of its own.
final class StartGateTests: XCTestCase {
    private let begin = ContinuousClock.now
    private func at(_ seconds: Double) -> ContinuousClock.Instant { begin + .seconds(seconds) }

    private func facts(_ standing: StartGate.Standing, searching: Bool = true, better: Bool = false, opened: Bool = false,
                       picture: Bool = false, shown: Bool = false, preparing: Bool = false, room: Bool = true) -> StartGate.Facts {
        StartGate.Facts(standing: standing, isSearching: searching, isOutranked: better, isPlainlyOutranked: better, isOpened: opened,
                        hasPicture: picture, isShown: shown, isPreparing: preparing, canPrepare: room)
    }

    func testAGoodLinkShowsAtOnce() {
        var gate = StartGate(firstLinkAt: begin)
        XCTAssertFalse(gate.holds(.good, isSearching: true, now: at(0)))
        XCTAssertEqual(gate.next(facts(.good, opened: true, picture: true), now: at(0.1)).step, .show)
    }

    func testAPoorLinksPictureIsHeldForABoundedTime() {
        for (standing, seconds) in [(StartGate.Standing.lowQuality, 1.5), (.wrongAudio, 3)] {
            var gate = StartGate(firstLinkAt: begin)
            XCTAssertTrue(gate.holds(standing, isSearching: true, now: at(seconds - 0.1)))
            XCTAssertFalse(gate.holds(standing, isSearching: true, now: at(seconds)))
            let held = gate.next(facts(standing, opened: true, picture: true), now: at(0.5))
            XCTAssertEqual(held.step, .nothing)
            XCTAssertEqual(held.again, at(seconds), "asks again when the time is up")
            XCTAssertEqual(gate.next(facts(standing, opened: true, picture: true), now: at(seconds)).step, .show)
        }
    }

    func testNothingIsHeldOnceTheSearchIsOver() {
        var gate = StartGate(firstLinkAt: begin)
        XCTAssertFalse(gate.holds(.wrongAudio, isSearching: false, now: at(0.2)))
        XCTAssertEqual(gate.next(facts(.wrongAudio, searching: false, opened: true, picture: true), now: at(0.2)).step, .show)
    }

    func testBetterLinksAreCollectedBeforeOneIsLoaded() {
        var gate = StartGate(firstLinkAt: begin)
        gate.betterLinkArrived(now: at(0.2))
        XCTAssertEqual(gate.next(facts(.lowQuality, better: true), now: at(0.2)).again, at(0.5))
        gate.betterLinkArrived(now: at(0.4))
        XCTAssertEqual(gate.next(facts(.lowQuality, better: true), now: at(0.5)).step, .nothing)
        XCTAssertEqual(gate.next(facts(.lowQuality, better: true), now: at(0.7)).step, .reload)
        XCTAssertEqual(gate.changes, 1)
    }

    func testTheEndOfTheSearchEndsTheCollecting() {
        var gate = StartGate(firstLinkAt: begin)
        gate.betterLinkArrived(now: at(0.2))
        XCTAssertEqual(gate.next(facts(.lowQuality, searching: false, better: true), now: at(0.21)).step, .reload)
    }

    /// 360p, 480p, 1080p in a row: the second change was missing before.
    func testTwoChangesBeforeThePictureAndNoMore() {
        var gate = StartGate(firstLinkAt: begin)
        for time in [0.2, 1.0] {
            gate.betterLinkArrived(now: at(time))
            XCTAssertEqual(gate.next(facts(.lowQuality, better: true), now: at(time + 0.3)).step, .reload)
        }
        gate.betterLinkArrived(now: at(2))
        XCTAssertEqual(gate.next(facts(.lowQuality, better: true), now: at(2.4)).step, .nothing)
    }

    func testAnOpenStreamIsNotGivenUp() {
        var gate = StartGate(firstLinkAt: begin)
        gate.betterLinkArrived(now: at(2))
        XCTAssertEqual(gate.next(facts(.good, better: true, opened: true), now: at(2.4)).step, .nothing, "its picture comes any moment")
        XCTAssertEqual(gate.next(facts(.lowQuality, better: true, opened: true), now: at(2.4)).step, .prepare, "behind it")
        var noRoom = StartGate(firstLinkAt: begin)
        XCTAssertEqual(noRoom.next(facts(.lowQuality, better: true, opened: true, room: false), now: at(2.4)).step, .reload)
    }

    func testAPictureWaitsForTheBetterOneOnlyAsLongAsForAnyOther() {
        var gate = StartGate(firstLinkAt: begin)
        XCTAssertEqual(gate.next(facts(.wrongAudio, searching: false, opened: true, picture: true, preparing: true), now: at(1)).again, at(3))
        XCTAssertEqual(gate.next(facts(.wrongAudio, searching: false, opened: true, picture: true, preparing: true), now: at(3)).step, .show)
    }

    func testOneLateChange() {
        var gate = StartGate(firstLinkAt: begin)
        XCTAssertEqual(gate.next(facts(.lowQuality, shown: true), now: at(4)).step, .nothing)
        gate.betterLinkArrived(now: at(15))
        let noRoom = gate.next(facts(.lowQuality, better: true, shown: true, room: false), now: at(15.5))
        XCTAssertEqual(noRoom.step, .nothing)
        XCTAssertNotNil(noRoom.again, "no room just now")
        XCTAssertEqual(gate.next(facts(.lowQuality, better: true, shown: true), now: at(16.5)).step, .prepare)
        XCTAssertEqual(gate.next(facts(.lowQuality, better: true, shown: true), now: at(17)).step, .nothing, "once")
        XCTAssertTrue(gate.hasChangedLate)
    }

    func testNoChangeOnceItHasPlayedForAWhile() {
        var gate = StartGate(firstLinkAt: begin)
        _ = gate.next(facts(.wrongAudio, shown: true), now: at(4))
        gate.betterLinkArrived(now: at(24))
        XCTAssertEqual(gate.next(facts(.wrongAudio, better: true, shown: true), now: at(24.4)).step, .nothing)
    }
}
