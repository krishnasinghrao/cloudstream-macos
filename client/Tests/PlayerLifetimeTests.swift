import XCTest
@testable import CloudStream

@MainActor
final class PlayerLifetimeTests: XCTestCase {
    func testReplacementLoadRejectsQueuedOutgoingFileEvents() async {
        var deliveries = 0
        var replies = 0
        let sink = MpvEventSink(onProperty: { _, _ in deliveries += 1 },
                                onEndFile: { _ in deliveries += 1 }, onTracks: { _ in deliveries += 1 },
                                onFileLoaded: { deliveries += 1 }, onPlaybackRestart: { deliveries += 1 },
                                onCommandReply: { _, _ in replies += 1 })
        let queue = DispatchQueue(label: "player-load-fixture")
        let core = MpvCore(handle: OpaquePointer(bitPattern: 1)!, queue: queue, sink: sink)
        queue.sync {
            core.deliver { $0.onProperty?("eof-reached", .flag(1)) }
            core.deliver { $0.onEndFile?(.error) }
            core.deliver { $0.onFileLoaded?() }
            core.deliver { $0.onPlaybackRestart?() }
            // What the user asked for by name outlives the file it was taken from.
            core.deliver(scopedToLoad: false) { $0.onCommandReply?(MpvCommandReply.tag(.screenshot, sequence: 1), nil) }
        }
        // The model moved on to another file before the main queue ran.
        let generation = sink.beginLoad()
        let drained = expectation(description: "outgoing deliveries drained")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
        XCTAssertEqual(deliveries, 0, "a replaced file's error or restart must not be taken for the new file's")
        XCTAssertEqual(replies, 1)
        XCTAssertTrue(sink.isCurrentLoad(generation))
        XCTAssertTrue(sink.acceptsEvents, "replacing a file must leave the engine alive")
    }

    func testQueuedEventsAreInvalidatedBeforeMainActorDelivery() async {
        var deliveries = 0
        let sink = MpvEventSink(onProperty: { _, _ in deliveries += 1 },
                                onEndFile: { _ in }, onTracks: { _ in })
        let queue = DispatchQueue(label: "player-lifetime-fixture")
        // This test only exercises the core's queue/delivery/stop path; none
        // of those paths dereference or call mpv with the inert handle.
        let core = MpvCore(handle: OpaquePointer(bitPattern: 1)!, queue: queue, sink: sink)
        queue.sync {
            core.deliver { $0.onProperty?("time-pos", .double(1)) }
            core.stop()
            core.deliver { $0.onProperty?("time-pos", .double(2)) }
        }
        let drained = expectation(description: "main delivery queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
        XCTAssertEqual(deliveries, 0)
        XCTAssertFalse(sink.acceptsEvents)
        XCTAssertNil(sink.onProperty)
    }

    func testConcurrentInvalidationDoesNotMutateActorOwnedHandlers() {
        let sink = MpvEventSink(onProperty: { _, _ in }, onEndFile: { _ in }, onTracks: { _ in })
        DispatchQueue.concurrentPerform(iterations: 500) { _ in
            sink.invalidate()
            XCTAssertFalse(sink.acceptsEvents)
        }
        XCTAssertNotNil(sink.onProperty, "the cross-thread fence must not clear actor-owned closures")
        sink.clear()
        XCTAssertNil(sink.onProperty)
    }

    /// OBS-01: a failed file is logged by mpv's error name and the HTTP
    /// status ffmpeg reported, never by anything a URL could be in.
    func testAFailedFileIsDescribedByItsMpvErrorAndHTTPStatusOnly() {
        XCTAssertEqual(MpvCore.httpStatus(inLog: "HTTP error 403 Forbidden\n"), 403)
        XCTAssertEqual(MpvCore.httpStatus(inLog: "http: HTTP error 503 Service Unavailable"), 503)
        XCTAssertNil(MpvCore.httpStatus(inLog: "HTTP error 200 OK"))
        XCTAssertNil(MpvCore.httpStatus(inLog: "HTTP error 40"))
        XCTAssertNil(MpvCore.httpStatus(inLog: "Failed to open https://media.example.com/v.mp4."))
        XCTAssertEqual(MpvCore.failureReason(mpvError: "loading failed", httpStatus: 403), "loading_failed/http_403")
        XCTAssertEqual(MpvCore.failureReason(mpvError: "unrecognized file format", httpStatus: nil), "unrecognized_file_format")
        XCTAssertEqual(MpvCore.failureReason(mpvError: nil, httpStatus: nil), "unknown")
    }

    /// The exported log says what the player said, and never where from.
    func testComplaintsAreCountedAndHoldNoAddress() {
        var said = PlayerComplaints()
        XCTAssertNil(said.summary)
        for _ in 0..<3 { said.add("http: HTTP error 403 Forbidden\n") }
        said.add("dash: Failed to open fragment of playlist")
        said.add("tcp: Connection to tcp://cdn.example:443 failed: Connection refused")
        said.add("Failed to open https://cdn.example/show/a.mpd?token=x9secret.")
        said.add("tcp: Failed to resolve hostname cdn.example: nodename nor servname provided")
        let summary = said.summary ?? ""
        XCTAssertTrue(summary.hasPrefix("http: HTTP error 403 Forbidden ×3; dash: Failed to open fragment of playlist; "), summary)
        for leaked in ["cdn.example", "x9secret", "a.mpd", "show"] { XCTAssertFalse(summary.contains(leaked), "\(leaked) in \(summary)") }
        for number in 0..<50 { said.add("another one \(number)") }
        var named = PlayerComplaints()
        named.add("tls: certificate for edge-7.video.example does not match 203.0.113.9:8443 (mpv 0.42)")
        XCTAssertEqual(named.summary, "tls: certificate for … does not match … (mpv 0.42)")
        named = PlayerComplaints()
        named.add("Cannot open file '/Users/anna/Movies/CloudStream/The Long Show/S01E02 Pilot.mkv': No such file or directory")
        XCTAssertEqual(named.summary, "Cannot open file '…': No such file or directory")
        XCTAssertLessThan(said.summary?.count ?? .max, 600)
    }

    /// One request brings the first picture: nothing jumps after the start.
    func testAStreamBeginsAtTheKeyframeBeforeItsPlace() {
        XCTAssertEqual(MetalVideoView.startOptions(at: 185.25, exactly: false), ["start=185.250", "hr-seek=no"])
        XCTAssertEqual(MetalVideoView.startOptions(at: 185.25, exactly: true), ["start=185.250"], "a file on this Mac, or a source that takes over")
        XCTAssertEqual(MetalVideoView.startOptions(at: 0.5, exactly: false), [])
        XCTAssertEqual(MetalVideoView.startOptions(at: nil, exactly: false), [])
    }
}
