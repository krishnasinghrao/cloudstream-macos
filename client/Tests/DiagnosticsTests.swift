import XCTest
@testable import CloudStream

/// Log handling and test reports.
final class DiagnosticsTests: XCTestCase {
    @MainActor
    func testAnExportSaysWhatRanBeforeItsLogs() throws {
        let text = DiagnosticsView.exportText(appState: .shared, tests: [
            ProviderTestResultDto(provider: "P", providerId: "inst:P", status: "pass", steps: []),
        ])
        let parts = ["CloudStream for Mac diagnostics", "safe mode off", "== Extensions ==", "P: PASS", "== Engine log ==", "== App log =="]
        let places = try parts.map { part in try XCTUnwrap(text.range(of: part), part).lowerBound }
        XCTAssertEqual(places, places.sorted())
    }

    func testRedactorRemovesSecrets() {
        let raw = #"{"event":"x","Authorization":"Bearer abc.def","cookie":"cf_clearance=123; a=b","url":"https://h/p?token=SECRET&x=1"} password=hunter2 Bearer xyz"#
        let clean = LogRedactor.redact(raw)
        for secret in ["abc.def", "cf_clearance=123", "SECRET", "hunter2", "xyz"] {
            XCTAssertFalse(clean.contains(secret), "leaked \(secret) in \(clean)")
        }
        XCTAssertTrue(clean.contains("x=1"), "harmless query parameters survive")
        XCTAssertTrue(clean.contains("\"event\":\"x\""))
    }

    func testLogsNameNoWebsite() throws {
        // Written now: a host field is left out, and a URL loses its site.
        let line = ClientLogFile.line(event: "solve.finished", fields: [
            "host": "site-one.invalid", "class": "new", "reason": "GET https://site-two.invalid/v/1.m3u8 failed",
        ])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String])
        XCTAssertNil(object["host"])
        XCTAssertEqual(object["class"], "new")
        XCTAssertEqual(object["reason"], "GET https://<host>/v/1.m3u8 failed")

        // Written by an older build, then shown or exported.
        let old = #"{"class":"new","event":"solve.started","host":"site-three.invalid"} {"fields":{"host":"site-four.invalid"}} see http://site-five.invalid/a"#
        let clean = LogRedactor.redact(old)
        for site in ["site-three", "site-four", "site-five"] {
            XCTAssertFalse(clean.contains(site), "named \(site) in \(clean)")
        }
        XCTAssertTrue(clean.contains(#""event":"solve.started""#))
    }

    /// Heat and an empty battery leave a trace in the log; a quiet app leaves none.
    @MainActor
    func testTheLogSaysWhatUsedTheProcessorOnlyWhenSomethingDid() throws {
        let before = UsageLog.Reading(app: 10, engine: [1: 5], extensions: [2: 100, 3: 7])
        let quiet = UsageLog.Reading(app: 12, engine: [1: 7], extensions: [2: 101, 3: 7])
        XCTAssertNil(UsageLog.fields(from: before, to: quiet, over: .seconds(600)), "5 s of work in ten minutes")

        // One extension kept on working, one ended, one began.
        let busy = UsageLog.Reading(app: 12, engine: [1: 11], extensions: [2: 340, 4: 60])
        let fields = try XCTUnwrap(UsageLog.fields(from: before, to: busy, over: .seconds(600)))
        XCTAssertEqual(fields, ["app": "0.3", "engine": "1.0", "extensions": "50.0", "running": "2", "pages": "0"])
        XCTAssertEqual(UsageLog.fields(from: before, to: quiet, over: .seconds(600), pages: 1)?["pages"], "1", "a page left open is worth a line")
        // A new engine starts from nothing.
        XCTAssertNil(UsageLog.fields(from: before, to: .init(app: 12, engine: [9: 3]), over: .seconds(600)))

        let own = try XCTUnwrap(UsageLog.processorSeconds(of: getpid()))
        var sum = 0.0
        while try XCTUnwrap(UsageLog.processorSeconds(of: getpid())) < own + 0.05 { sum += 1 }
        XCTAssertGreaterThan(sum, 0)
        XCTAssertNil(UsageLog.processorSeconds(of: -1))
    }

    @MainActor
    func testAnExportHoldsEachEngineLineOnce() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("output-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }
        let logged = #"{"event":"daemon.starting"}"#
        try "=== engine launch A started ===\n\(logged)\nOut of memory\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(DiagnosticsView.exportedLines(of: .engineOutput, at: url), ["=== engine launch A started ===", "Out of memory"])
        XCTAssertTrue(DiagnosticsView.exportedLines(of: .engine, at: url).contains(logged))
    }

    func testLogTailReadsOnlyTheEnd() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tail-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = (1...5000).map { "line \($0)" }.joined(separator: "\n")
        try text.write(to: url, atomically: true, encoding: .utf8)
        let lines = LogTail.lines(of: url, maxBytes: 200, maxLines: 10)
        XCTAssertEqual(lines.last, "line 5000")
        XCTAssertLessThanOrEqual(lines.count, 10)
        XCTAssertTrue(lines.allSatisfy { $0.hasPrefix("line ") }, "partial first line is dropped")
        XCTAssertEqual(LogTail.lines(of: url.appendingPathExtension("missing")), [])
    }

    @MainActor
    func testLogFilter() {
        let lines = ["{\"level\":\"INFO\",\"event\":\"a\"}", "{\"level\":\"ERROR\",\"event\":\"b\"}", "{\"level\":\"WARN\",\"event\":\"provider.x\"}"]
        XCTAssertEqual(DiagnosticsView.filter(lines, text: "", problemsOnly: true).count, 2)
        XCTAssertEqual(DiagnosticsView.filter(lines, text: "provider", problemsOnly: false).count, 1)
    }

    @MainActor
    func testReportFormatting() {
        let result = ProviderTestResultDto(provider: "P", providerId: "inst:P", status: "partial", steps: [
            ProviderTestStepDto(name: "search", ok: true, latencyMs: 120, detail: "3 results"),
            ProviderTestStepDto(name: "links", ok: false, latencyMs: nil, detail: "0 streams"),
        ])
        let report = DiagnosticsView.report([result])
        XCTAssertTrue(report.contains("P: PARTIAL"))
        XCTAssertTrue(report.contains("✓ search (120 ms): 3 results"))
        XCTAssertTrue(report.contains("✗ links: 0 streams"))
        XCTAssertNil(ProviderStatDto(provider: "x", success: 0, failure: 0, lastError: nil, lastLatencyMs: 0).successRate)
    }

    @MainActor
    func testAFailedSignInNamesTheProviderAndTheReason() {
        let id = String(repeating: "3fa9", count: 16)
        XCTAssertEqual(AppState.credentialMessage(["\(id):Films": "Keychain is locked or inaccessible."]),
                       "Couldn't sign in again to Films: Keychain is locked or inaccessible. Check them in Extensions.")
    }

    @MainActor
    func testDisablingFailingProvidersNamesTheOnesThatStayed() {
        XCTAssertEqual(DiagnosticsView.disableSummary(done: 1, failed: []), "Disabled 1 provider")
        XCTAssertEqual(DiagnosticsView.disableSummary(done: 3, failed: []), "Disabled 3 providers")
        XCTAssertEqual(DiagnosticsView.disableSummary(done: 3, failed: ["A", "B"]),
                       "Disabled 3 of 5 providers. The others couldn't be changed: A, B.")
        XCTAssertEqual(DiagnosticsView.disableSummary(done: 1, failed: ["A"]),
                       "Disabled 1 of 2 providers. The other couldn't be changed: A.")
        XCTAssertEqual(DiagnosticsView.disableSummary(done: 0, failed: ["A", "B"]), "Couldn't disable A, B.")
    }

    @MainActor
    func testDeletingCloudStreamSaysTheGalleryIsNotBackedUp() {
        XCTAssertNil(DeleteCloudStreamView.galleryNote(count: 0))
        XCTAssertEqual(DeleteCloudStreamView.galleryNote(count: 1), "1 still in the Gallery is not part of a backup.")
        XCTAssertEqual(DeleteCloudStreamView.galleryNote(count: 12), "12 stills in the Gallery are not part of a backup.")
    }

    func testGalleryStillsAreCountedInEveryProfileFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gallery-count-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(DeleteCloudStreamView.stillCount(in: root), 0, "no gallery yet")
        let files = GalleryFiles(root: root)
        for store in ["Main", "Kids"] {
            try files.prepareFolder(storeName: store)
            let id = UUID().uuidString
            try Data("x".utf8).write(to: files.imageURL(stillID: id, storeName: store))
            try Data("x".utf8).write(to: files.thumbnailURL(stillID: id, storeName: store))
        }
        XCTAssertEqual(DeleteCloudStreamView.stillCount(in: root), 2, "cards' small copies are not stills")
    }

    func testClientLogLinesAreValidEscapedJSON() throws {
        let line = ClientLogFile.line(event: "e\"vil", fields: ["msg": "a \"quoted\"\nline"])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String])
        XCTAssertEqual(object["event"], "e\"vil")
        XCTAssertEqual(object["msg"], "a \"quoted\"\nline")
        XCTAssertNotNil(object["ts"])
    }

    func testClientLogRotates() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("clientlog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ClientLogFile(directory: directory)
        let big = String(repeating: "x", count: 1024 * 1024)
        for _ in 0..<3 { log.append(big) }
        log.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: log.url.appendingPathExtension("1").path))
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: log.url.path)[.size] as? UInt64)
        XCTAssertLessThan(size, ClientLogFile.maxBytes + 1024 * 1024 + 10)
    }

    func testBackupTimestampsAreStable() throws {
        for offset in stride(from: 0.0, to: 5.0, by: 0.0137) {
            let date = Date(timeIntervalSince1970: 1_790_760_795 + offset)
            let text = try BackupDocument.timestamp(date)
            let decoded = try BackupDocument.decoder.decode(Date.self, from: Data("\"\(text)\"".utf8))
            XCTAssertEqual(try BackupDocument.timestamp(decoded), text)
        }
    }
}

/// Orphaned partial downloads.
final class OrphanedPartialTests: XCTestCase {
    func testOnlyOurUnreferencedPartialsAreOrphans() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("orphans-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sidecar = try JSONEncoder().encode(DirectFileJob.ResumeMetadata(mirrorKey: "m"))

        let orphan = directory.appendingPathComponent("Old.part")
        let live = directory.appendingPathComponent("Live.part")
        let foreign = directory.appendingPathComponent("firefox.part")
        let badSidecar = directory.appendingPathComponent("Bad.part")
        for url in [orphan, live, foreign, badSidecar] { try Data("x".utf8).write(to: url) }
        try sidecar.write(to: DirectFileJob.metadataURL(forPart: orphan))
        try sidecar.write(to: DirectFileJob.metadataURL(forPart: live))
        try Data("not json".utf8).write(to: DirectFileJob.metadataURL(forPart: badSidecar))

        let result = DownloadService.orphanedPartials(in: [directory, directory.appendingPathComponent("missing")],
                                                      live: [DownloadService.realPath(live)])
        XCTAssertEqual(result.map(\.lastPathComponent), ["Old.part"])

        // The same folder through a link: its files are still the queue's.
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
        XCTAssertEqual(DownloadService.orphanedPartials(in: [link], live: [DownloadService.realPath(live)]).map(\.lastPathComponent), ["Old.part"])
        XCTAssertEqual(DownloadService.orphanedPartials(in: [directory], live: [DownloadService.realPath(link.appendingPathComponent("Live.part"))])
            .map(\.lastPathComponent), ["Old.part"])
    }

    func testADownloadStartedDuringTheSweepKeepsItsPartialFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sweep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sidecar = try JSONEncoder().encode(DirectFileJob.ResumeMetadata(mirrorKey: "m"))
        let old = directory.appendingPathComponent("Old.part")
        let queued = directory.appendingPathComponent("Queued.part")
        let started = directory.appendingPathComponent("Started.part")
        for url in [old, queued] {
            try Data("x".utf8).write(to: url)
            try sidecar.write(to: DirectFileJob.metadataURL(forPart: url))
        }
        let removed = await DownloadService.sweepOrphanedPartials(in: [directory]) {
            // Its file appears after the folder was read.
            try? Data("x".utf8).write(to: started)
            try? sidecar.write(to: DirectFileJob.metadataURL(forPart: started))
            return [DownloadService.realPath(queued)]
        }
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: queued.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: started.path))
    }
}
