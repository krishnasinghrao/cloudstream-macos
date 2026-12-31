import XCTest
@testable import CloudStream

/// What a failure says about a link's host, and how long a busy one is left alone.
final class SourceChoiceTests: XCTestCase {
    func testOnlyAHostsOwnFailuresCountAgainstItsOtherLinks() {
        for reason in ["silent_source", "load_deadline", "no_data", "loading_failed", "loading_failed/http_503", "loading_failed/http_429",
                       "read_failed/connection"] {
            XCTAssertTrue(SourceChoice.isTheHosts(reason), reason)
        }
        for reason in ["loading_failed/http_404", "loading_failed/http_403", "read_failed/http_403", "unrecognized_file_format", "unknown"] {
            XCTAssertFalse(SourceChoice.isTheHosts(reason), reason)
        }
    }

    func testABusySiteIsLeftAloneAsLongAsItAsks() {
        let policy = GiveUpPolicy()
        XCTAssertEqual(policy.busyWait(asked: nil), .seconds(3))
        XCTAssertEqual(policy.busyWait(asked: .seconds(1)), .seconds(3))
        XCTAssertEqual(policy.busyWait(asked: .seconds(12)), .seconds(12))
        XCTAssertEqual(policy.busyWait(asked: .seconds(600)), .seconds(30))
    }
}
