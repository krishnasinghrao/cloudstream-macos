import XCTest
@testable import CloudStream

/// The order in which a failed link is handled (playback audit, fix 6).
final class GiveUpPolicyTests: XCTestCase {
    private typealias Facts = GiveUpPolicy.FailureFacts

    private func step(_ reason: String, _ change: (inout Facts) -> Void = { _ in }) -> GiveUpPolicy.FailureStep {
        var facts = Facts(kind: .init(reason: reason))
        change(&facts)
        return GiveUpPolicy.afterFailure(facts)
    }

    func testTheSitesAnswerIsReadFromTheReason() {
        XCTAssertEqual(GiveUpPolicy.FailureKind(reason: "loading_failed/http_429"), .rateLimited)
        XCTAssertEqual(GiveUpPolicy.FailureKind(reason: "loading_failed/http_401"), .unauthorized)
        XCTAssertEqual(GiveUpPolicy.FailureKind(reason: "loading_failed/http_403"), .forbidden)
        XCTAssertEqual(GiveUpPolicy.FailureKind(reason: "loading_failed/http_410"), .gone)
        XCTAssertEqual(GiveUpPolicy.FailureKind(reason: "load_deadline"), .other)
        XCTAssertEqual(GiveUpPolicy.FailureKind(reason: "loading_failed/http_503"), .other)
        XCTAssertEqual(GiveUpPolicy.FailureKind(reason: "loading_failed"), .other)
        XCTAssertTrue(GiveUpPolicy.FailureKind(reason: "loading_failed/http_404").mayBeExpired)
        XCTAssertFalse(GiveUpPolicy.FailureKind.unauthorized.mayBeExpired, "a missing login is not an expired address")
    }

    func testLiveOfflineAndWakeComeBeforeAnythingAboutTheSource() {
        XCTAssertEqual(step("loading_failed/http_403") { $0.isLive = true }, .reconnectLive)
        XCTAssertEqual(step("loading_failed/http_403") { $0.isOnline = false }, .waitForNetwork)
        XCTAssertEqual(step("loading_failed/http_403") { $0.networkSettled = false }, .retryAfterWake)
        XCTAssertNotEqual(step("loading_failed/http_403") { $0.networkSettled = false; $0.wakeRetryUsed = true }, .retryAfterWake)
    }

    func testABusySiteIsTriedOnceMoreAndNeverCountsAgainstTheSource() {
        XCTAssertEqual(step("loading_failed/http_429"), .retryAfterBusySite)
        XCTAssertEqual(step("loading_failed/http_429") { $0.rateLimitRetryUsed = true }, .moveOn(countsAgainstSource: false))
    }

    func testAHandPickIsNeitherRefetchedNorLearnedFrom() {
        let picked = step("loading_failed/http_403") { $0.handPicked = true; $0.fetchedAhead = true }
        XCTAssertEqual(picked, .moveOn(countsAgainstSource: false))
        XCTAssertEqual(step("load_deadline") { $0.handPicked = true }, .moveOn(countsAgainstSource: false))
    }

    func testLinksFetchedAheadThatExpiredAreFetchedAgainFirst() {
        XCTAssertEqual(step("loading_failed/http_410") { $0.fetchedAhead = true }, .refreshLinks(reason: "expired", sameSource: false))
        XCTAssertEqual(step("loading_failed/http_410"), .moveOn(countsAgainstSource: true), "links fetched just now are not stale")
        XCTAssertEqual(step("loading_failed/http_410") { $0.fetchedAhead = true; $0.canRefreshLinks = false },
                       .moveOn(countsAgainstSource: true))
    }

    func testAPlayingLinkTheSiteNowRefusesIsFetchedAgainFromTheSameSource() {
        XCTAssertEqual(step("loading_failed/http_403") { $0.starting = false }, .refreshLinks(reason: "refused", sameSource: true))
        XCTAssertEqual(step("loading_failed/http_403") { $0.starting = false; $0.playingLinkKnown = false },
                       .moveOn(countsAgainstSource: false))
    }

    func testAReloadAfterABreakOffThatFailsFetchesFreshLinks() {
        XCTAssertEqual(step("load_deadline") { $0.reloadAfterBreakOff = true }, .refreshLinks(reason: "premature_eof", sameSource: false))
    }

    func testARefusalSaysNothingAboutTheSourceButOtherFailuresDo() {
        XCTAssertEqual(step("loading_failed/http_403"), .moveOn(countsAgainstSource: false))
        XCTAssertEqual(step("loading_failed/http_401"), .moveOn(countsAgainstSource: false))
        XCTAssertEqual(step("load_deadline"), .moveOn(countsAgainstSource: true))
    }

    func testTheNextLinkSkipsFailedOnesAndABusySite() {
        func link(_ host: String, _ n: Int) -> StreamLinkDto {
            StreamLinkDto(url: "https://\(host)/\(n).m3u8", name: "s\(n)", source: "s\(n)", quality: 1080, type: "video")
        }
        let links = [link("a.example", 0), link("busy.example", 1), link("busy.example", 2), link("b.example", 3)]
        XCTAssertEqual(SourceChoice.nextLink(after: 0, in: links, failed: [], busyHost: nil), 1)
        XCTAssertEqual(SourceChoice.nextLink(after: 0, in: links, failed: [links[1].url], busyHost: nil), 2)
        XCTAssertEqual(SourceChoice.nextLink(after: 1, in: links, failed: [], busyHost: "busy.example"), 3)
        XCTAssertEqual(SourceChoice.nextLink(after: 2, in: links, failed: [links[3].url], busyHost: nil), nil)
        XCTAssertEqual(SourceChoice.nextLink(after: 0, in: Array(links.prefix(3)), failed: [], busyHost: "busy.example"), 1,
                       "with only the busy site left, it is tried")
    }
}
