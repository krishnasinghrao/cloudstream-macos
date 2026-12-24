import Foundation
import XCTest
@testable import CloudStream

/// TMDB requests reach TMDB over either route, so a network that blocks one
/// way (an internet provider's DNS, a system proxy the engine doesn't use)
/// doesn't stop Change Poster's TMDb tab, release dates, suggestions and
/// credits at once.
final class TMDbTransportTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var routes: [TMDbTransport.Route] = []
        private var lines: [(String, [String: String])] = []
        private var isBlocked = true

        var asked: [TMDbTransport.Route] { lock.withLock { routes } }
        var logged: [(String, [String: String])] { lock.withLock { lines } }

        func ask(_ route: TMDbTransport.Route) { lock.withLock { routes.append(route) } }
        var blocked: Bool {
            get { lock.withLock { isBlocked } }
            set { lock.withLock { isBlocked = newValue } }
        }

        var log: TMDbTransport.Log {
            { [self] event, fields in lock.withLock { lines.append((event, fields)) } }
        }
    }

    private let request = URLRequest(url: URL(string: "https://api.themoviedb.org/3/movie/1")!)

    /// A route that never answers, like a blocked name waiting to time out.
    private static func hang() async throws -> (Data, Int) {
        try await Task.sleep(for: .seconds(30))
        throw URLError(.timedOut)
    }

    func testTheFirstRouteAnswersAloneWhenItIsQuick() async throws {
        let recorder = Recorder()
        let transport = TMDbTransport(headStart: .seconds(5), attempt: { route, _ in
            recorder.ask(route)
            return (Data("{}".utf8), 200)
        }, log: recorder.log)
        let (data, status) = try await transport.fetch(request)
        XCTAssertEqual(status, 200)
        XCTAssertEqual(data, Data("{}".utf8))
        XCTAssertEqual(recorder.asked, [.engine])
        XCTAssertTrue(recorder.logged.isEmpty)
    }

    func testABlockedEngineRouteFallsBackToTheDirectOneAtOnce() async throws {
        let recorder = Recorder()
        let transport = TMDbTransport(headStart: .seconds(30), attempt: { route, _ in
            recorder.ask(route)
            if route == .engine { throw BoundedHTTPResource.Failure.egressUnavailable }
            return (Data("{}".utf8), 200)
        }, log: recorder.log)
        let clock = ContinuousClock()
        let started = clock.now
        _ = try await transport.fetch(request)
        XCTAssertLessThan(clock.now - started, .seconds(5), "a failed route doesn't wait out the head start")
        XCTAssertEqual(Set(recorder.asked), [.engine, .direct])
        XCTAssertEqual(transport.preferred, .direct, "the route that answered goes first next time")
        XCTAssertEqual(recorder.logged.map(\.0), ["tmdb.reached"])
        XCTAssertEqual(recorder.logged.first?.1, ["route": "direct"])
    }

    /// The 1.5.0 report: a request that hangs on a blocked network kept the
    /// TMDb tab loading until it timed out. The other route now answers.
    func testAHangingRouteDoesNotHoldBackTheOtherOne() async throws {
        let recorder = Recorder()
        let transport = TMDbTransport(headStart: .milliseconds(50), preferred: .direct, attempt: { route, _ in
            recorder.ask(route)
            if route == .direct { return try await Self.hang() }
            return (Data(#"{"posters":[]}"#.utf8), 200)
        }, log: recorder.log)
        let clock = ContinuousClock()
        let started = clock.now
        let (_, status) = try await transport.fetch(request)
        XCTAssertEqual(status, 200)
        XCTAssertLessThan(clock.now - started, .seconds(5))
        XCTAssertEqual(recorder.asked, [.direct, .engine])
        XCTAssertEqual(transport.preferred, .engine)
    }

    func testAnyStatusFromTMDbIsAnAnswer() async throws {
        let transport = TMDbTransport(headStart: .seconds(5), attempt: { _, _ in (Data(), 401) }, log: { _, _ in })
        let (_, status) = try await transport.fetch(request)
        XCTAssertEqual(status, 401)
    }

    func testNoAnswerOnEitherRouteSaysWhyOnceUntilItChanges() async throws {
        let recorder = Recorder()
        let transport = TMDbTransport(headStart: .milliseconds(10), attempt: { route, _ in
            recorder.ask(route)
            guard recorder.blocked else { return (Data("{}".utf8), 200) }
            throw route == .engine ? URLError(.networkConnectionLost) : URLError(.timedOut)
        }, log: recorder.log)
        for _ in 0..<2 {
            do {
                _ = try await transport.fetch(request)
                XCTFail("neither route answers")
            } catch let failure as TMDbTransport.Unreachable {
                XCTAssertEqual(failure.reasons, [.engine: "reset", .direct: "timeout"])
            }
        }
        XCTAssertEqual(recorder.logged.map(\.0), ["tmdb.unreachable"], "logged once while nothing changes")
        XCTAssertEqual(recorder.logged.first?.1, ["engine": "reset", "direct": "timeout"])

        recorder.blocked = false
        _ = try await transport.fetch(request)
        XCTAssertEqual(recorder.logged.map(\.0), ["tmdb.unreachable", "tmdb.reached"])
    }

    func testACancelledRequestStopsBothRoutes() async throws {
        let transport = TMDbTransport(headStart: .milliseconds(10), attempt: { _, _ in try await Self.hang() },
                                      log: { _, _ in XCTFail("a cancelled request isn't a failure to report") })
        let request = self.request
        let task = Task { try await transport.fetch(request) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testFailureReasons() {
        XCTAssertEqual(TMDbTransport.reason(for: URLError(.timedOut)), "timeout")
        XCTAssertEqual(TMDbTransport.reason(for: URLError(.cannotFindHost)), "dns")
        XCTAssertEqual(TMDbTransport.reason(for: URLError(.secureConnectionFailed)), "tls")
        XCTAssertEqual(TMDbTransport.reason(for: URLError(.notConnectedToInternet)), "offline")
        XCTAssertEqual(TMDbTransport.reason(for: BoundedHTTPResource.Failure.egressUnavailable), "engine_unavailable")
        XCTAssertEqual(TMDbTransport.reason(for: CocoaError(.fileNoSuchFile)), "other")
    }

    func testTheDirectRouteKeepsNothingOnDisk() {
        let configuration = TMDbTransport.directSession.configuration
        XCTAssertNil(configuration.urlCache, "a TMDB address names a title from the library")
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
    }

    // MARK: What the TMDB features do with no answer

    func testNoAnswerIsUnreachableNotAServerError() async throws {
        let client = TMDbMetadataClient(apiKey: "key", fetch: { _ in throw TMDbTransport.Unreachable(reasons: [:]) })
        let query = try XCTUnwrap(TMDbTitleQuery(title: "Heat", mediaType: "Movie", year: 1995, tmdbID: 949, imdbID: nil))
        do {
            _ = try await client.posters(query)
            XCTFail("no answer")
        } catch let error as TMDbLookupError {
            XCTAssertEqual(error, .unreachable)
        }
    }

    @MainActor
    func testTheTMDbTabOffersTryAgainWhenTMDbDidNotAnswer() {
        guard case let .unavailable(message, canRetry) = ChangePosterSheet.tmdbFailureState(TMDbLookupError.unreachable) else {
            return XCTFail("unavailable")
        }
        XCTAssertTrue(canRetry)
        XCTAssertTrue(message.contains("block"), message)
        guard case let .unavailable(_, keyRetry) = ChangePosterSheet.tmdbFailureState(TMDbLookupError.unauthorized) else {
            return XCTFail("unavailable")
        }
        XCTAssertFalse(keyRetry, "a refused key won't work on a second try")
    }
}
