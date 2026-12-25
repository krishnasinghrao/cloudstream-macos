import SQLite3
import Darwin
import SwiftData
import XCTest
@testable import CloudStream

@MainActor
final class IdentityMigrationTests: XCTestCase {
    func testActualOldSchemaUpgradesAndItsOriginalRecoveryOpensWithOldModel() throws {
        guard let tool = ProcessInfo.processInfo.environment["CS_IDENTITY_LEGACY_TOOL"],
              FileManager.default.isExecutableFile(atPath: tool) else {
            throw XCTSkip("Build the frozen legacy schema tool and set CS_IDENTITY_LEGACY_TOOL to run old-schema compatibility")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("old-schema-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("CloudStreamMac.store")
        _ = try runLegacyTool(tool, mode: "create", store: source)
        XCTAssertTrue(try SQLiteRecoverySnapshot.needsSchemaRecovery(source))
        let current = LibraryStore(storeDirectory: root)
        XCTAssertEqual(current.sharedStoreHealth, .available)
        let oldID = "P|https://fixture.test/old"
        XCTAssertEqual(try current.item(id: oldID)?.userNote, "Old schema note")
        let legacyFields = try XCTUnwrap(current.item(id: oldID))
        // History fields added later default to an episode of unknown edition;
        // the one-time backfill keeps the existing row and commits its marker.
        XCTAssertNil(legacyFields.lastAudio)
        let oldHistory = try current.watchHistory()
        XCTAssertEqual(oldHistory.map(\.kind), [EpisodeProgress.episodeKind])
        XCTAssertNil(oldHistory.first?.audio)
        XCTAssertEqual(try current.container!.mainContext.fetch(FetchDescriptor<LibraryMigrationRecord>())
            .filter { $0.name == LibraryStore.historyMigrationName }.count, 1)
        XCTAssertNil(legacyFields.noteUpdatedAt)
        XCTAssertNil(legacyFields.ratingUpdatedAt)
        XCTAssertNil(legacyFields.favoriteUpdatedAt)
        XCTAssertNil(legacyFields.watchTypeUpdatedAt)
        XCTAssertNil(legacyFields.progressUpdatedAt)
        try current.migrateProviderIdentities(providers: [])
        let marker = try XCTUnwrap(current.container!.mainContext.fetch(FetchDescriptor<LibraryMigrationRecord>()).first { $0.name == "provider-identity-v2" })
        let schemaCopy = URL(fileURLWithPath: try XCTUnwrap(marker.schemaRecoverySnapshotPath))
        try SQLiteRecoverySnapshot.verify(schemaCopy)
        XCTAssertTrue(try SQLiteRecoverySnapshot.needsSchemaRecovery(schemaCopy))
        let recovered = try runLegacyTool(tool, mode: "inspect", store: schemaCopy)
        XCTAssertEqual(recovered["itemID"] as? String, oldID)
        XCTAssertEqual(recovered["episodeOwner"] as? String, oldID)
        XCTAssertEqual(recovered["note"] as? String, "Old schema note")
        XCTAssertEqual(recovered["speed"] as? Double, 1.5)
        XCTAssertEqual(recovered["downloads"] as? Int, 1)
        let newID = LibraryIdentity.remote(providerID: "stable-old", url: "https://fixture.test/old")
        XCTAssertEqual(try current.item(id: oldID)?.id, newID)
        XCTAssertEqual(try current.episodeProgress(itemID: newID)["old-episode"]?.positionSeconds, 123)
        XCTAssertEqual(try current.downloadRecords().count, 1)
    }

    func testKilledMigrationReopensSameStoreAndRecoversOriginalSchemaAtEveryBoundary() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let oldTool = environment["CS_IDENTITY_LEGACY_TOOL"],
              let app = environment["CS_IDENTITY_PROCESS_APP"],
              FileManager.default.isExecutableFile(atPath: oldTool), FileManager.default.isExecutableFile(atPath: app) else {
            throw XCTSkip("Run the identity compatibility command to provision the old schema and separate debug app process")
        }
        for profile in [nil, "CloudStreamMac-Profile-fixture"] as [String?] {
          for phase in ["schema-snapshot", "schema-opened", "identity-commit", "identity-committed"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("identity-kill-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let source = root.appendingPathComponent((profile ?? "CloudStreamMac") + ".store")
            if profile != nil { _ = try runLegacyTool(oldTool, mode: "create", store: root.appendingPathComponent("CloudStreamMac.store")) }
            _ = try runLegacyTool(oldTool, mode: profile == nil ? "create" : "create-profile", store: source)
            try await killMigrationProcess(app, phase: phase, root: root, profile: profile)
            let reopened = LibraryStore(storeDirectory: root)
            XCTAssertEqual(reopened.sharedStoreHealth, .available, phase)
            let oldID = "P|https://fixture.test/old"
            let newID = LibraryIdentity.remote(providerID: "stable-old", url: "https://fixture.test/old")
            XCTAssertEqual(try storedKey(source), phase == "identity-committed" ? newID : oldID, phase)
            if let profile { try reopened.activateProfileStore(named: profile) }
            else { try reopened.migrateProviderIdentities(providers: []) }
            let row = try XCTUnwrap(reopened.item(id: oldID))
            XCTAssertEqual(row.id, newID, phase)
            XCTAssertEqual(row.userNote, "Old schema note", phase)
            XCTAssertEqual(try reopened.episodeProgress(itemID: newID)["old-episode"]?.positionSeconds, 123, phase)
            XCTAssertEqual(try reopened.playbackPrefs(itemID: newID)?.speed, 1.5, phase)
            XCTAssertEqual(try reopened.downloadRecords().count, 1, phase)
            let schema = Schema(profile == nil ? LibraryStore.modelTypes : LibraryStore.profileModelTypes)
            let inspected = try ModelContainer(for: schema, configurations: [ModelConfiguration("Inspect", schema: schema, url: source, cloudKitDatabase: .none)])
            let marker = try XCTUnwrap(inspected.mainContext.fetch(FetchDescriptor<LibraryMigrationRecord>()).first { $0.name == "provider-identity-v2" })
            let original = URL(fileURLWithPath: try XCTUnwrap(marker.schemaRecoverySnapshotPath, phase))
            try SQLiteRecoverySnapshot.verify(original)
            let oldModel = try runLegacyTool(oldTool, mode: profile == nil ? "inspect" : "inspect-profile", store: original)
            XCTAssertEqual(oldModel["itemID"] as? String, oldID, phase)
            XCTAssertEqual(oldModel["note"] as? String, "Old schema note", phase)
            XCTAssertTrue(try reopened.migrateProviderIdentities(providers: []).changes.isEmpty, phase)
            if profile != nil {
                let shared = LibraryStore(storeDirectory: root)
                XCTAssertEqual(try shared.item(id: oldID)?.id, oldID, "Profile migration cannot rekey another owner's title")
                XCTAssertEqual(try shared.downloadRecords().count, 1)
            }
          }
        }
    }

    func testRecoveryRediscoveryRejectsSameBasenameFromAnotherStore() throws {
        guard let tool = ProcessInfo.processInfo.environment["CS_IDENTITY_LEGACY_TOOL"],
              FileManager.default.isExecutableFile(atPath: tool) else { throw XCTSkip("Run the identity compatibility command") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("identity-lineage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first/CloudStreamMac.store")
        let second = root.appendingPathComponent("second/CloudStreamMac.store")
        _ = try runLegacyTool(tool, mode: "create", store: first)
        _ = try runLegacyTool(tool, mode: "create", store: second)
        let directory = root.appendingPathComponent("IdentityRecovery")
        let snapshot = try SQLiteRecoverySnapshot.create(source: first, directory: directory, reason: "before-provider-identity-schema-v2")
        XCTAssertEqual(try SQLiteRecoverySnapshot.originalSchemaSnapshot(source: first, directory: directory)?.resolvingSymlinksInPath(), snapshot.resolvingSymlinksInPath())
        XCTAssertNil(try SQLiteRecoverySnapshot.originalSchemaSnapshot(source: second, directory: directory))
        let unpublished = directory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: unpublished, withIntermediateDirectories: true)
        try Data("partial copy".utf8).write(to: unpublished.appendingPathComponent("recovery.store"))
        XCTAssertEqual(try SQLiteRecoverySnapshot.originalSchemaSnapshot(source: first, directory: directory)?.resolvingSymlinksInPath(), snapshot.resolvingSymlinksInPath())
        let unrelated = try SQLiteRecoverySnapshot.create(source: second, directory: directory, reason: "before-provider-identity-schema-v2")
        try Data("malformed unrelated manifest".utf8).write(to: unrelated.deletingLastPathComponent().appendingPathComponent("manifest.json"))
        XCTAssertEqual(try SQLiteRecoverySnapshot.originalSchemaSnapshot(source: first, directory: directory)?.resolvingSymlinksInPath(), snapshot.resolvingSymlinksInPath())
        try Data("corrupt published snapshot".utf8).write(to: snapshot)
        XCTAssertThrowsError(try SQLiteRecoverySnapshot.originalSchemaSnapshot(source: first, directory: directory))
    }

    private func killMigrationProcess(_ app: String, phase: String, root: URL, profile: String?) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: app)
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(),
            "CS_IN_MEMORY_DB": "1", "CS_TEST_ROOT": root.path, "CS_IDENTITY_PROCESS_PHASE": phase]
        if let profile { process.environment?["CS_IDENTITY_PROCESS_PROFILE"] = profile }
        let logURL = root.appendingPathComponent("child.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = try FileHandle(forWritingTo: logURL)
        defer { try? log.close() }
        process.standardOutput = log
        process.standardError = log
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        defer { cleanupMigrationProcess(process, exited: exited) }
        let ready = root.appendingPathComponent("identity-process-ready")
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while !FileManager.default.fileExists(atPath: ready.path) {
            guard process.isRunning, ContinuousClock.now < deadline else {
                XCTFail("Migration process did not reach boundary: \(phase), exit \(process.isRunning ? -1 : process.terminationStatus)")
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try String(contentsOf: ready, encoding: .utf8), phase)
        XCTAssertEqual(kill(process.processIdentifier, SIGKILL), 0)
        let exitDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while process.isRunning, ContinuousClock.now < exitDeadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(process.isRunning)
        guard !process.isRunning else { throw URLError(.timedOut) }
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(process.terminationStatus, SIGKILL)
    }

    private func storedKey(_ source: URL) throws -> String {
        var database: OpaquePointer?, statement: OpaquePointer?
        guard sqlite3_open_v2(source.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw Fault.injected }
        defer { sqlite3_close(database) }
        guard sqlite3_prepare_v2(database, "SELECT ZID FROM ZSTOREDMEDIAITEM", -1, &statement, nil) == SQLITE_OK else { throw Fault.injected }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else { throw Fault.injected }
        return String(cString: value)
    }

    private func cleanupMigrationProcess(_ process: Process, exited: DispatchSemaphore) {
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            _ = exited.wait(timeout: .now() + 3)
        }
    }

    private func runLegacyTool(_ tool: String, mode: String, store: URL) throws -> [String: Any] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = [mode, store.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        guard exited.wait(timeout: .now() + 10) == .success else {
            process.terminate()
            if exited.wait(timeout: .now() + 1) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 3)
            }
            throw URLError(.timedOut)
        }
        guard process.terminationStatus == 0 else { throw NSError(domain: "LegacySchemaFixture", code: Int(process.terminationStatus)) }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: output.fileHandleForReading.readDataToEndOfFile()) as? [String: Any])
    }
    private enum Fault: Error { case injected }
    private func legacy(_ providerID: String? = "stable", id: String = "P|https://fixture.test/title") -> BackupDocument.Item {
        var row = BackupDocument.Item(id: id, title: "Preserved title", posterURL: nil, bannerURL: nil,
            providerName: "P", providerURL: "https://fixture.test/title", mediaType: "TvSeries",
            watchTypeRaw: 3, isFavorite: true, lastEpisodeData: "episode", lastSeason: 1, lastEpisode: 2,
            progressSeconds: 100, totalDurationSeconds: 1000, lastUpdated: Date(timeIntervalSince1970: 100),
            createdAt: Date(timeIntervalSince1970: 50), knownEpisodeCount: 7,
            userNote: "Private note", userRating: 4, providerID: providerID)
        row.identityVersion = 0
        return row
    }
    private func fixture(_ store: LibraryStore, providerID: String? = "stable") throws {
        let item = legacy(providerID)
        try store.importSnapshot(.init(items: [item], episodes: [
            .init(itemID: item.id, episodeData: "episode", season: 1, episode: 2,
                  positionSeconds: 100, durationSeconds: 1000, watched: false, updatedAt: item.lastUpdated)
        ], playback: [
            .init(itemID: item.id, audioLanguage: "ja", subtitleLanguage: "en", subtitlesOff: false,
                  subtitleDelay: -2, speed: 1.5, introStart: 5, introEnd: 30, updatedAt: item.lastUpdated)
        ]), mode: .replace)
    }

    func testLocalDownloadUUIDSeparatesPlaybackAndSurvivesDisplayNameAndPathChanges() throws {
        let store = LibraryStore(inMemory: true)
        let first = UUID(), second = UUID()
        for (id, path) in [(first, "/fixture/a.mkv"), (second, "/fixture/b.mkv")] {
            try store.upsertDownloadRecord(id: id, title: "Local", episodeLabel: "", provider: "P",
                episodeData: "", destinationPath: path, statusRaw: 4)
            try store.markDownloaded(downloadID: id, provider: "P", url: path, title: "Local")
            let item = try XCTUnwrap(store.item(id: LibraryIdentity.localDownload(id)))
            let details = store.detailsPreview(for: item)
            XCTAssertEqual(details.localDownloadID, id)
            XCTAssertEqual(details.id, item.id)
            XCTAssertNil(details.providerId)
            try store.recordProgress(details: details, episode: nil, progressSeconds: id == first ? 10 : 20, totalDurationSeconds: 100)
        }
        XCTAssertEqual(try store.item(id: LibraryIdentity.localDownload(first))?.progressSeconds, 10)
        XCTAssertEqual(try store.item(id: LibraryIdentity.localDownload(second))?.progressSeconds, 20)
        try store.upsertDownloadRecord(id: first, title: "Local", episodeLabel: "", provider: "Renamed",
            episodeData: "", destinationPath: "/fixture/moved.mkv", statusRaw: 4)
        try store.markDownloaded(downloadID: first, provider: "Renamed", url: "/fixture/moved.mkv", title: "Local")
        XCTAssertEqual(try store.container!.mainContext.fetch(FetchDescriptor<StoredMediaItem>()).count, 2)
        XCTAssertEqual(try store.item(id: LibraryIdentity.localDownload(first))?.providerURL, "/fixture/moved.mkv")
        XCTAssertEqual(try store.item(id: LibraryIdentity.localDownload(first))?.progressSeconds, 10)
        XCTAssertTrue(try store.exportSnapshot().items.isEmpty)
        try store.removeDownloadedEntry(downloadID: first, provider: "Renamed", url: "/fixture/moved.mkv")
        XCTAssertNil(try store.item(id: LibraryIdentity.localDownload(first)))
        XCTAssertNotNil(try store.item(id: LibraryIdentity.localDownload(second)))
        XCTAssertThrowsError(try store.markDownloaded(downloadID: UUID(), provider: "P", url: "/fixture/a.mkv", title: "Wrong"))
    }

    func testLegacyLocalRekeyIncludesHistoryPreferencesAndDurableAlias() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("local-rekey-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(storeDirectory: root)
        let id = UUID(), path = "/fixture/local.mkv", old = "P|local:/fixture/local.mkv"
        try store.upsertDownloadRecord(id: id, title: "Local", episodeLabel: "", provider: "P",
            episodeData: "", destinationPath: path, statusRaw: 4)
        let context = try XCTUnwrap(store.container).mainContext
        let row = StoredMediaItem(id: old, title: "Local", providerName: "P", providerURL: path, mediaType: "Download")
        row.userNote = "Keep me"
        context.insert(row)
        try context.save()
        let details = store.detailsPreview(for: row)
        try store.recordProgress(details: details, episode: nil, progressSeconds: 12, totalDurationSeconds: 100)
        try store.updatePlaybackPrefs(itemID: old) { $0.speed = 1.5 }
        let result = try store.migrateProviderIdentities(providers: [])
        XCTAssertTrue(result.changes.isEmpty)
        XCTAssertEqual(result.localChanges.map(\.downloadID), [id])
        try SQLiteRecoverySnapshot.verify(try XCTUnwrap(result.recoverySnapshot))
        let reopened = LibraryStore(storeDirectory: root)
        let migrated = try XCTUnwrap(reopened.item(id: old))
        XCTAssertEqual(migrated.id, LibraryIdentity.localDownload(id))
        XCTAssertEqual(migrated.downloadRecordID, id)
        XCTAssertEqual(migrated.userNote, "Keep me")
        XCTAssertNil(migrated.providerID)
        XCTAssertEqual(try reopened.playbackPrefs(itemID: migrated.id)?.speed, 1.5)
        XCTAssertTrue(try reopened.migrateProviderIdentities(providers: []).localChanges.isEmpty)
    }

    func testExplicitLocalIDsNeverAliasAnotherUUIDAtTheSamePath() throws {
        let store = LibraryStore(inMemory: true)
        let first = UUID(), second = UUID(), path = "/fixture/shared.mkv"
        try store.upsertDownloadRecord(id: first, title: "First", episodeLabel: "", provider: "P",
            episodeData: "", destinationPath: path, statusRaw: 4)
        try store.markDownloaded(downloadID: first, provider: "P", url: path, title: "First")
        var details = store.detailsPreview(for: try XCTUnwrap(store.item(id: LibraryIdentity.localDownload(first))))
        details.localDownloadID = second
        try store.recordProgress(details: details, episode: nil, progressSeconds: 25, totalDurationSeconds: 100)
        XCTAssertEqual(try store.item(id: LibraryIdentity.localDownload(first))?.progressSeconds, 0)
        XCTAssertEqual(try store.item(id: LibraryIdentity.localDownload(second))?.progressSeconds, 25)
    }

    func testAmbiguousLegacyDownloadPathsRemainUnassigned() {
        let path = "/fixture/same.mkv"
        let report = LibraryIdentityMigration.plan(items: [
            .init(id: "P|local:" + path, providerID: nil, providerName: "P", url: path, isDownload: true)
        ], providers: [], downloads: [.init(id: UUID(), path: path), .init(id: UUID(), path: path)])
        XCTAssertTrue(report.localChanges.isEmpty)
        XCTAssertEqual(report.unresolved.count, 1)
    }

    func testExplicitAssignmentResolvesOnlySelectedUnknownTitleAndPreservesDependents() throws {
        let store = LibraryStore(inMemory: true)
        try fixture(store, providerID: nil)
        let providers: [LibraryIdentityMigration.Provider] = [
            .init(id: "first", name: "P"), .init(id: "second", name: "P")
        ]
        XCTAssertEqual(try store.identityMigrationPlan(providers: providers).unresolved.count, 1)
        let oldID = legacy(nil).id
        try store.recordSourceSignal(.fastStart, itemID: oldID, providerKey: "P", sourceKey: "src-a", host: nil, quality: nil)
        let report = try store.reassignProvider(itemID: oldID, providerID: "second", providers: providers)
        XCTAssertEqual(report.changes.count, 1)
        let newID = LibraryIdentity.remote(providerID: "second", url: legacy(nil).providerURL)
        XCTAssertEqual(try store.item(id: oldID)?.id, newID)
        XCTAssertEqual(try store.item(id: newID)?.providerID, "second")
        XCTAssertEqual(try store.item(id: newID)?.userNote, "Private note")
        XCTAssertEqual(try store.episodeProgress(itemID: newID)["episode"]?.positionSeconds, 100)
        XCTAssertEqual(try store.playbackPrefs(itemID: newID)?.speed, 1.5)
        XCTAssertEqual(try store.learnedSources(itemID: newID).map(\.sourceKey), ["src-a"], "learned sources follow the title (PLAY-21)")
        XCTAssertTrue(try store.learnedSources(itemID: oldID).isEmpty)
        XCTAssertThrowsError(try store.reassignProvider(itemID: newID, providerID: "first", providers: providers))
    }

    /// Two installations named alike serve different hosts (an Android
    /// backup records only the name). One choice covers the titles on the
    /// chosen title's host and leaves the other host's titles unresolved.
    func testExplicitAssignmentCoversUnresolvedTitlesOfTheSameNameAndHostOnly() throws {
        let store = LibraryStore(inMemory: true)
        func row(_ url: String, name: String = "P") -> BackupDocument.Item {
            var item = legacy(nil, id: "\(name)|\(url)")
            item.providerName = name
            item.providerURL = url
            item.lastEpisodeData = nil
            return item
        }
        let a1 = row("https://a.fixture.test/1"), a2 = row("https://a.fixture.test/2")
        let b1 = row("https://b.fixture.test/1"), other = row("https://a.fixture.test/3", name: "Q")
        try store.importSnapshot(.init(items: [a1, a2, b1, other], episodes: [], playback: []), mode: .replace)
        let providers: [LibraryIdentityMigration.Provider] = [
            .init(id: "first", name: "P"), .init(id: "second", name: "P")
        ]
        let group = try store.reassignmentGroup(itemID: a1.id, providers: providers)
        XCTAssertEqual(group, .init(providerName: "P", host: "a.fixture.test", url: a1.providerURL, siblings: [a2.id]))

        let batch = try store.reassignableBatch(itemID: a1.id, siblings: group.siblings, providerID: "first")
        XCTAssertEqual(batch, [a1.id, a2.id])
        XCTAssertEqual(try store.reassignProvider(itemIDs: batch, providerID: "first", providers: providers).changes.count, 2)
        for item in [a1, a2] {
            XCTAssertEqual(try store.item(id: LibraryIdentity.remote(providerID: "first", url: item.providerURL))?.providerID, "first")
        }
        XCTAssertNil(try XCTUnwrap(store.item(id: b1.id)).providerID)
        XCTAssertNil(try XCTUnwrap(store.item(id: other.id)).providerID)
        // A bound title is not offered again, and cannot ride along in a batch.
        XCTAssertEqual(try store.reassignmentGroup(itemID: b1.id, providers: providers).siblings, [])
        let bound = LibraryIdentity.remote(providerID: "first", url: a1.providerURL)
        XCTAssertThrowsError(try store.reassignProvider(itemIDs: [b1.id, bound], providerID: "second", providers: providers))
        XCTAssertNil(try XCTUnwrap(store.item(id: b1.id)).providerID)
    }

    /// DATA-04: candidates come from the saved name or site, best first.
    func testCandidatesForTitlesWithoutASourceComeFromTheNameOrTheSite() {
        let catalog: [LibraryIdentityMigration.Provider] = [
            .init(id: "same-site", name: "Other"), .init(id: "same-name", name: "p"), .init(id: "both", name: "P"),
            .init(id: "unrelated", name: "Q"), .init(id: "", name: "P"), .init(id: "both", name: "P"),
        ]
        let sites = ["same-site": "www.a.example.com", "both": "a.example.com", "unrelated": "b.example.com"]
        let found = LibraryIdentityMigration.candidates(providerName: "P", host: "A.example.com", catalog: catalog, sites: sites)
        XCTAssertEqual(found.map(\.id), ["both", "same-name", "same-site"])
        XCTAssertEqual(found.map(\.reason), [.nameAndSite, .name, .site])
        let byName = LibraryIdentityMigration.candidates(providerName: "P", host: nil, catalog: catalog, sites: sites)
        XCTAssertEqual(byName.map(\.id), ["both", "same-name"])
        XCTAssertEqual(byName.map(\.reason), [.name, .name])
        XCTAssertTrue(LibraryIdentityMigration.candidates(providerName: "Gone", host: "c.example.com",
                                                          catalog: catalog, sites: sites).isEmpty)
    }

    /// DATA-04: the Library banner's groups, and Remove.
    func testLibraryTitlesWithoutASourceAreGroupedByNameAndHost() throws {
        let store = LibraryStore(inMemory: true)
        func row(_ url: String, title: String, name: String = "P", providerID: String? = nil,
                 inLibrary: Bool = true) -> BackupDocument.Item {
            var item = legacy(providerID, id: providerID.map { LibraryIdentity.remote(providerID: $0, url: url) } ?? "\(name)|\(url)")
            item.providerName = name
            item.providerURL = url
            item.title = title
            item.lastEpisodeData = nil
            if providerID != nil {
                item.identityVersion = 2
                item.identityResolution = "resolved"
            }
            if !inLibrary {
                item.watchTypeRaw = -1
                item.isFavorite = false
            }
            return item
        }
        let a1 = row("https://a.example.com/1", title: "Beta")
        let a2 = row("https://a.example.com/2", title: "alpha")
        let b1 = row("https://b.example.com/1", title: "Gamma")
        let historyOnly = row("https://a.example.com/3", title: "Watched once", inLibrary: false)
        let gone = row("https://c.example.com/1", title: "Delta", name: "R", providerID: "removed-install")
        let working = row("https://c.example.com/2", title: "Epsilon", name: "R", providerID: "installed")
        let primary = row("https://d.example.com/1", title: "Zeta")
        var mergedSource = row("https://c.example.com/3", title: "Zeta", name: "R", providerID: "installed", inLibrary: false)
        mergedSource.mergedIntoID = primary.id
        try store.importSnapshot(.init(items: [a1, a2, b1, historyOnly, gone, working, primary, mergedSource],
                                       episodes: [], playback: []), mode: .replace)
        let providers: [LibraryIdentityMigration.Provider] = [.init(id: "installed", name: "R")]

        let groups = try store.unresolvedGroups(providers: providers)
        XCTAssertEqual(groups.map(\.providerName), ["P", "P", "R"])
        XCTAssertEqual(groups.map(\.host), ["a.example.com", "b.example.com", "c.example.com"])
        XCTAssertEqual(groups.map { $0.titles.map(\.name) }, [["alpha", "Beta"], ["Gamma"], ["Delta"]],
                       "only library titles, and not one a merged source still serves")

        try store.removeFromLibrary(itemIDs: groups[0].titles.map(\.id))
        XCTAssertEqual(try store.unresolvedGroups(providers: providers).map(\.host), ["b.example.com", "c.example.com"])
        let removed = try XCTUnwrap(store.item(id: a1.id))
        XCTAssertNil(removed.watchType)
        XCTAssertFalse(removed.isFavorite)
        XCTAssertEqual(removed.userNote, "Private note", "Remove keeps notes and history")
    }

    func testTitleWhoseInstallationWasRemovedCanBeReassignedAndLaterChangesResolveLegacyTitles() throws {
        let store = LibraryStore(inMemory: true)
        try fixture(store, providerID: nil)
        let legacyID = legacy(nil).id
        // No provider installed yet: the title waits, untouched.
        XCTAssertEqual(try store.migrateProviderIdentities(providers: []).unresolved.count, 1)
        XCTAssertNil(try store.item(id: legacyID)?.providerID)
        // The provider is installed while the app runs: the same reconciliation binds it.
        XCTAssertEqual(try store.migrateProviderIdentities(providers: [.init(id: "old-install", name: "P")]).changes.count, 1)
        let boundID = LibraryIdentity.remote(providerID: "old-install", url: legacy(nil).providerURL)
        XCTAssertEqual(try store.item(id: boundID)?.providerID, "old-install")

        // That installation is removed and the provider reinstalled under a new identity.
        let reinstalled: [LibraryIdentityMigration.Provider] = [.init(id: "new-install", name: "P")]
        let untouched = try store.migrateProviderIdentities(providers: reinstalled)
        XCTAssertTrue(untouched.changes.isEmpty, "a recorded installation is never rebound by name")
        XCTAssertEqual(try store.item(id: boundID)?.providerID, "old-install")
        // The user may choose, because the recorded installation is gone.
        try store.reassignProvider(itemID: boundID, providerID: "new-install", providers: reinstalled)
        let newID = LibraryIdentity.remote(providerID: "new-install", url: legacy(nil).providerURL)
        XCTAssertEqual(try store.item(id: newID)?.providerID, "new-install")
        XCTAssertEqual(try store.item(id: legacyID)?.id, newID, "older identifiers still find the title")
        XCTAssertEqual(try store.item(id: newID)?.userNote, "Private note")
        XCTAssertEqual(try store.episodeProgress(itemID: newID)["episode"]?.positionSeconds, 100)
        XCTAssertEqual(try store.playbackPrefs(itemID: newID)?.speed, 1.5)
    }

    /// An unavailable selection changes nothing. Choosing the provider that
    /// already holds the title's identity merges the two (#66), where it
    /// used to fail as a collision.
    func testExplicitAssignmentRejectsUnavailableSelectionAndMergesACollision() throws {
        let store = LibraryStore(inMemory: true)
        let unknown = legacy(nil)
        var identified = legacy("chosen", id: LibraryIdentity.remote(providerID: "chosen", url: unknown.providerURL))
        identified.identityVersion = 2
        identified.identityResolution = "resolved"
        try store.importSnapshot(.init(items: [unknown, identified], episodes: [], playback: []), mode: .replace)
        let before = store.version
        XCTAssertThrowsError(try store.reassignProvider(itemID: unknown.id, providerID: "missing", providers: []))
        XCTAssertEqual(store.version, before)
        XCTAssertNil(try store.item(id: unknown.id)?.providerID)
        XCTAssertEqual(try store.allEntries().count, 2)
        let report = try store.reassignProvider(itemID: unknown.id, providerID: "chosen",
                                                providers: [.init(id: "chosen", name: "Renamed")])
        XCTAssertEqual(report.merges.map(\.intoID), [identified.id])
        XCTAssertEqual(try store.item(id: unknown.id)?.id, identified.id)
        XCTAssertEqual(try store.allEntries().map(\.id), [identified.id])
    }

    func testExplicitAssignmentCommitFailureRollsBackAndRetryPreservesAliasOnDisk() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("assignment-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(storeDirectory: root)
        try fixture(store, providerID: nil)
        let oldID = legacy(nil).id
        let providers: [LibraryIdentityMigration.Provider] = [.init(id: "chosen", name: "Renamed")]
        let before = store.version
        store.persistenceFault = { if $0 == .identityCommit { throw Fault.injected } }
        XCTAssertThrowsError(try store.reassignProvider(itemID: oldID, providerID: "chosen", providers: providers))
        XCTAssertEqual(store.version, before)
        XCTAssertNil(try store.item(id: oldID)?.providerID)
        XCTAssertEqual(try store.playbackPrefs(itemID: oldID)?.speed, 1.5)
        store.persistenceFault = nil
        let report = try store.reassignProvider(itemID: oldID, providerID: "chosen", providers: providers)
        try SQLiteRecoverySnapshot.verify(try XCTUnwrap(report.recoverySnapshot))
        let reopened = LibraryStore(storeDirectory: root)
        let row = try XCTUnwrap(reopened.item(id: oldID))
        XCTAssertEqual(row.providerName, "Renamed")
        XCTAssertEqual(row.providerID, "chosen")
        XCTAssertEqual(try reopened.playbackPrefs(itemID: row.id)?.speed, 1.5)
    }

    func testExplicitAssignmentDoesNotMigrateUnrelatedResolvableRows() {
        let report = LibraryIdentityMigration.plan(items: [
            .init(id: "selected", providerID: nil, providerName: "Old", url: "https://fixture.test/a", isDownload: false),
            .init(id: "other", providerID: "known", providerName: "Other", url: "https://fixture.test/b", isDownload: false)
        ], providers: [], assignments: ["selected": .init(id: "chosen", name: "New")])
        XCTAssertEqual(report.changes.map(\.oldID), ["selected"])
        XCTAssertEqual(report.changes.first?.providerID, "chosen")
    }

    func testDiskRekeyPreservesDependentsAliasesAndVerifiedPreMigrationCopy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("migration-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var writer: LibraryStore? = LibraryStore(storeDirectory: root)
        let store = try XCTUnwrap(writer)
        try fixture(store)
        let old = legacy().id
        let new = LibraryIdentity.remote(providerID: "stable", url: legacy().providerURL)
        let plan = try store.identityMigrationPlan(providers: [])
        XCTAssertEqual(plan.changes, [.init(oldID: old, newID: new, providerID: "stable")])
        XCTAssertEqual(try store.allEntries().first?.id, old, "Dry run must not write")
        let result = try store.migrateProviderIdentities(providers: [])
        let recovery = try XCTUnwrap(result.recoverySnapshot)
        try SQLiteRecoverySnapshot.verify(recovery)
        let row = try XCTUnwrap(store.item(id: old))
        XCTAssertEqual(row.id, new)
        XCTAssertEqual(row.legacyItemID, old)
        XCTAssertEqual(row.identityVersion, 2)
        XCTAssertEqual(row.userNote, "Private note")
        XCTAssertEqual(row.userRating, 4)
        XCTAssertEqual(row.watchTypeRaw, 3)
        XCTAssertTrue(row.isFavorite)
        XCTAssertEqual(try store.episodeProgress(itemID: new)["episode"]?.positionSeconds, 100)
        XCTAssertEqual(try store.playbackPrefs(itemID: new)?.speed, 1.5)
        XCTAssertTrue(try store.episodeProgress(itemID: old).isEmpty)
        XCTAssertNil(try store.playbackPrefs(itemID: old))
        let version = store.version
        XCTAssertTrue(try store.migrateProviderIdentities(providers: []).changes.isEmpty)
        XCTAssertEqual(store.version, version)
        let marker = try store.container!.mainContext.fetch(FetchDescriptor<LibraryMigrationRecord>())
            .first { $0.name == "provider-identity-v2" }
        XCTAssertEqual(marker?.recoverySnapshotPath, recovery.path)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: XCTUnwrap(marker).keyMappingData)[old], new)

        writer = nil
        let reopened = LibraryStore(storeDirectory: root)
        XCTAssertEqual(try reopened.item(id: old)?.id, new)
        XCTAssertEqual(try reopened.playbackPrefs(itemID: new)?.subtitleDelay, -2)
        // Open the physical recovery copy separately: it contains old keys and
        // dependents, not merely a JSON export of the new graph.
        let configuration = ModelConfiguration("Recovery", schema: Schema(LibraryStore.modelTypes),
            url: recovery, cloudKitDatabase: .none)
        let recoveryContainer = try ModelContainer(for: Schema(LibraryStore.modelTypes), configurations: [configuration])
        let recovered = try recoveryContainer.mainContext.fetch(FetchDescriptor<StoredMediaItem>()).first
        XCTAssertEqual(recovered?.id, old)
        XCTAssertEqual(try recoveryContainer.mainContext.fetch(FetchDescriptor<EpisodeProgress>()).first?.itemID, old)
    }

    func testSnapshotAndCommitFailuresLeaveOldGraphAndVersionIntact() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("migration-failure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(storeDirectory: root)
        try fixture(store)
        let before = store.version
        for boundary in [LibraryStore.PersistenceBoundary.identitySnapshot, .identityCommit] {
            store.persistenceFault = { if $0 == boundary { throw Fault.injected } }
            XCTAssertThrowsError(try store.migrateProviderIdentities(providers: []))
            XCTAssertNotNil(store.identityMigrationFailure)
            XCTAssertEqual(store.version, before)
            XCTAssertEqual(try store.allEntries().first?.id, legacy().id)
            XCTAssertEqual(try store.episodeProgress(itemID: legacy().id)["episode"]?.positionSeconds, 100)
            XCTAssertEqual(try store.playbackPrefs(itemID: legacy().id)?.speed, 1.5)
        }
        store.persistenceFault = nil
        XCTAssertEqual(try store.migrateProviderIdentities(providers: []).changes.count, 1)
        XCTAssertNil(store.identityMigrationFailure)
    }

    func testFailedNamedProfileMigrationRestoresThePreviousProfileContext() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("migration-profile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "migration-profile-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(AppEnvironment.scratchDefaults(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profiles = ProfileStore(defaults: defaults)
        let other = try profiles.add(name: "Other", symbol: ViewerProfile.symbols[0])
        let store = LibraryStore(storeDirectory: root)
        try profiles.select(other, library: store)
        try fixture(store)
        let main = try XCTUnwrap(profiles.profiles.first { $0.isDefault })
        try profiles.select(main, library: store)
        store.persistenceFault = { if $0 == .identityCommit { throw Fault.injected } }
        XCTAssertThrowsError(try profiles.select(other, library: store))
        XCTAssertEqual(profiles.activeID, main.id)
        XCTAssertTrue(try store.allEntries().isEmpty, "A failed switch cannot expose another profile under the main profile's identity")
        store.persistenceFault = nil
        try profiles.select(other, library: store)
        XCTAssertEqual(profiles.activeID, other.id)
        XCTAssertEqual(try store.allEntries().first?.userNote, "Private note")
        XCTAssertEqual(try store.allEntries().first?.identityVersion, 2)
    }

    func testUnambiguousCatalogResolutionAndMissingOrAmbiguousOwnersStaySeparate() throws {
        let store = LibraryStore(inMemory: true)
        try fixture(store, providerID: nil)
        XCTAssertEqual(try store.identityMigrationPlan(providers: []).unresolved.count, 1)
        let ambiguous = [LibraryIdentityMigration.Provider(id: "one", name: "P"), .init(id: "two", name: "P")]
        XCTAssertTrue(try store.migrateProviderIdentities(providers: ambiguous).changes.isEmpty)
        XCTAssertNil(try store.allEntries().first?.providerID)
        let report = try store.migrateProviderIdentities(providers: [.init(id: "only", name: "P")])
        XCTAssertEqual(report.changes.count, 1)
        XCTAssertEqual(try store.item(id: legacy().id)?.providerID, "only")
    }

    private func watched(_ store: LibraryStore, providerID: String) throws {
        let details = DetailsDto(provider: "P", providerId: providerID, url: "https://fixture.test/title", name: "Preserved title",
            type: "TvSeries", posterUrl: nil, backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: nil, durationMinutes: nil,
            score: nil, tags: [], actors: [], contentRating: nil, comingSoon: false, episodes: [], movieData: nil)
        try store.upsertLibraryEntry(details: details, watchType: .completed)
    }

    func testALegacyTitleUsedThroughItsOnlyProviderIsBoundInsteadOfDuplicated() throws {
        // Remediation 4.3: one installed provider named "P" and it is the one in use.
        let store = LibraryStore(inMemory: true)
        try fixture(store, providerID: nil)
        XCTAssertTrue(try store.migrateProviderIdentities(providers: []).changes.isEmpty)
        XCTAssertEqual(try store.item(id: legacy().id)?.identityResolution, "legacy_unresolved", "the unresolved pass is recorded")
        store.installedProviders = [.init(id: "only", name: "P")]
        try watched(store, providerID: "only")
        let rows = try store.allEntries()
        XCTAssertEqual(rows.count, 1, "no second record next to the legacy one")
        XCTAssertEqual(rows.first?.providerID, "only")
        XCTAssertEqual(rows.first?.userNote, "Private note", "the user's data stays with the title")
        XCTAssertEqual(rows.first?.identityResolution, "resolved_by_use")
        let report = try store.migrateProviderIdentities(providers: [.init(id: "only", name: "P")])
        XCTAssertEqual(report.changes.count, 1, "the next reconcile gives it its durable identifier")
        XCTAssertEqual(try store.allEntries().map(\.id), [LibraryIdentity.remote(providerID: "only", url: "https://fixture.test/title")])
    }

    func testReadingALegacyTitleChangesNothingAndTheNextWriteStillSaves() throws {
        let used = DetailsDto(provider: "P", providerId: "only", url: "https://fixture.test/title", name: "Preserved title",
            type: "Movie", posterUrl: nil, backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: nil, durationMinutes: nil,
            score: nil, tags: [], actors: [], contentRating: nil, comingSoon: false, episodes: [], movieData: nil)
        let unrelated = DetailsDto(provider: "P", url: "https://fixture.test/other", name: "Other", type: "Movie",
            posterUrl: nil, backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: nil, durationMinutes: nil,
            score: nil, tags: [], actors: [], contentRating: nil, comingSoon: false, episodes: [], movieData: nil)
        let store = LibraryStore(inMemory: true)
        try fixture(store, providerID: nil)
        store.installedProviders = [.init(id: "only", name: "P")]

        XCTAssertTrue(try store.isFavorite(details: used), "reads find the legacy title")
        XCTAssertNotNil(try store.watchType(details: used))
        XCTAssertNotNil(try store.resumeItem(for: used))
        XCTAssertEqual(try store.playbackPrefs(details: used)?.speed, 1.5)
        XCTAssertNil(try store.item(id: legacy().id)?.providerID, "a read never saves, so it binds nothing")
        try store.setUserNote(details: unrelated, note: "saved")
        XCTAssertEqual(try store.exportSnapshot().items.count, 2)

        // A film's page opened after its details were already filled in.
        try store.absorbMetadata(details: used, itemID: legacy().id)
        try store.acknowledgeEpisodes(details: used)
        XCTAssertEqual(try store.item(id: legacy().id)?.providerID, "only", "opening the title binds it, and saves that")
        XCTAssertEqual(try store.item(id: legacy().id)?.identityResolution, "resolved_by_use")
        try store.toggleFavorite(details: unrelated)
        XCTAssertNoThrow(try store.exportSnapshot())
    }

    func testALegacyTitleIsNotBoundWhenTheNameIsAmbiguousOrAnotherProviderIsUsed() throws {
        for (catalog, used) in [([LibraryIdentityMigration.Provider(id: "one", name: "P"), .init(id: "two", name: "P")], "two"),
                                ([.init(id: "only", name: "P")], "different")] {
            let store = LibraryStore(inMemory: true)
            try fixture(store, providerID: nil)
            store.installedProviders = catalog
            try watched(store, providerID: used)
            XCTAssertNil(try store.item(id: legacy().id)?.providerID, "a name shared by installations, or another installation, binds nothing")
            XCTAssertEqual(try store.allEntries().count, 2)
        }
    }

    private func storedIDs(_ store: LibraryStore) throws -> Set<String> {
        Set(try ModelContext(XCTUnwrap(store.container)).fetch(FetchDescriptor<StoredMediaItem>()).map(\.id))
    }

    func testATitleSavedTwiceIsNeverMergedAndDoesNotHoldUpTheOthers() throws {
        let store = LibraryStore(inMemory: true)
        let copy = legacy(nil, id: "old-copy")
        let held = survivor(of: copy, providerID: "one")
        var third = legacy(nil, id: "old-third")
        third.providerURL = "https://fixture.test/third"
        try store.importSnapshot(.init(items: [copy, held, third], episodes: [
            .init(itemID: copy.id, episodeData: "episode", season: 1, episode: 2,
                  positionSeconds: 100, durationSeconds: 1000, watched: false, updatedAt: Date(timeIntervalSince1970: 100)),
        ], playback: []), mode: .replace)
        let providers = [LibraryIdentityMigration.Provider(id: "one", name: "P")]
        let report = try store.migrateProviderIdentities(providers: providers)
        XCTAssertEqual(report.changes.map(\.oldID), ["old-third"])
        XCTAssertTrue(report.merges.isEmpty)
        XCTAssertEqual(Array(report.unresolved.keys), ["old-copy"])
        XCTAssertNil(store.identityMigrationFailure)
        XCTAssertEqual(try storedIDs(store), ["old-copy", held.id, LibraryIdentity.remote(providerID: "one", url: third.providerURL)])
        XCTAssertEqual(try store.item(id: "old-copy")?.userNote, "Private note")
        XCTAssertNil(try store.item(id: held.id)?.userNote)
        XCTAssertEqual(try store.episodeProgress(itemID: "old-copy").count, 1, "its history stays with it")
        XCTAssertTrue(try store.unresolvedGroups(providers: providers).flatMap(\.titles).contains { $0.id == "old-copy" }, "the user can choose for it")
        XCTAssertTrue(try store.migrateProviderIdentities(providers: providers).changes.isEmpty, "the next pass has nothing more to do")
    }

    func testOfTwoOldCopiesTheOneUsedLastGetsTheIdentity() throws {
        let store = LibraryStore(inMemory: true)
        var newer = legacy(nil, id: "old-b")
        newer.lastUpdated = Date(timeIntervalSince1970: 200)
        try store.importSnapshot(.init(items: [legacy(nil, id: "old-a"), newer], episodes: [], playback: []), mode: .replace)
        let providers = [LibraryIdentityMigration.Provider(id: "one", name: "P")]
        XCTAssertEqual(try store.migrateProviderIdentities(providers: providers).changes.map(\.oldID), ["old-b"])
        XCTAssertEqual(Array(try store.migrateProviderIdentities(providers: providers).unresolved.keys), ["old-a"])

        let id = UUID(), path = "/fixture/film.mkv"
        let local = LibraryIdentityMigration.plan(items: [
            .init(id: "P|local:" + path, providerID: nil, providerName: "P", url: path, isDownload: true, lastUpdated: Date()),
            .init(id: LibraryIdentity.localDownload(id), providerID: nil, providerName: "P", url: path, isDownload: true),
        ], providers: [], downloads: [.init(id: id, path: path)])
        XCTAssertTrue(local.canApply)
        XCTAssertTrue(local.localChanges.isEmpty, "the entry that has the download keeps it")
        XCTAssertEqual(Array(local.unresolved.keys), ["P|local:" + path])
    }

    func testAnIdentityConflictDoesNotLockTheUserOutOfTheProfile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("conflict-profile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(storeDirectory: root)
        try store.activateProfileStore(named: "profile-conflict")
        // History already stored under the identity the old title would get.
        let old = legacy(nil)
        let rows = [old.id, LibraryIdentity.remote(providerID: "one", url: old.providerURL)].map {
            BackupDocument.Episode(itemID: $0, episodeData: "episode", season: 1, episode: 2, positionSeconds: 100, durationSeconds: 1000,
                                   watched: false, updatedAt: Date(timeIntervalSince1970: 100))
        }
        try store.importSnapshot(.init(items: [old], episodes: rows, playback: []), mode: .replace)
        try store.activateProfileStore(named: nil)
        XCTAssertNoThrow(try store.activateProfileStore(named: "profile-conflict", identityProviders: [.init(id: "one", name: "P")]))
        XCTAssertNotNil(store.identityMigrationFailure, "it is still reported")
        XCTAssertEqual(try store.allEntries().map(\.id), [old.id], "opened as it was")
    }

    func testDeletingAProfileDeletesTheCopiesOfItsLibrary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("profile-copies-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let directory = root.appendingPathComponent("IdentityRecovery")
        func copies(of name: String, _ reasons: [String]) throws -> [URL] {
            let source = root.appendingPathComponent(name + ".store")
            var database: OpaquePointer?
            defer { sqlite3_close(database) }
            XCTAssertEqual(sqlite3_open(source.path, &database), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(database, "CREATE TABLE fixture(value TEXT);", nil, nil, nil), SQLITE_OK)
            return try reasons.map { try SQLiteRecoverySnapshot.create(source: source, directory: directory, reason: $0) }
        }
        let deleted = try copies(of: "profile-1", ["mcp-note", "provider-identity-v2"])
        // Another profile whose name only starts the same.
        let kept = try copies(of: "profile-12", ["mcp-note"])
        LibraryStore.removeRecoveryCopies(ofStoreAt: root.appendingPathComponent("profile-1.store"))
        XCTAssertTrue(deleted.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(kept.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testSchemaInspectionLockFailureIsBoundedAndNeverBecomesAnEmptyStore() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sqlite-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("locked.store")
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(source.path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        XCTAssertEqual(sqlite3_exec(writer, "CREATE TABLE fixture(value TEXT); INSERT INTO fixture VALUES('preserve'); BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        let began = ContinuousClock.now
        XCTAssertThrowsError(try SQLiteRecoverySnapshot.needsSchemaRecovery(source))
        XCTAssertLessThan(began.duration(to: .now), .seconds(5))
        XCTAssertEqual(sqlite3_exec(writer, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        XCTAssertTrue(try SQLiteRecoverySnapshot.needsSchemaRecovery(source))
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(writer, "SELECT value FROM fixture", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(String(cString: sqlite3_column_text(statement, 0)), "preserve")
    }

    func testSQLiteSnapshotIncludesCommittedWALAndRejectsTampering() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sqlite-recovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("source.store")
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(source.path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_exec(database, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE fixture(value TEXT); INSERT INTO fixture VALUES('committed-wal');", nil, nil, nil), SQLITE_OK)
        let recovery = try SQLiteRecoverySnapshot.create(source: source, directory: root.appendingPathComponent("copies"), reason: "fixture")
        try SQLiteRecoverySnapshot.verify(recovery)
        var copy: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(recovery.path, &copy, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(copy) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(copy, "SELECT value FROM fixture", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(String(cString: sqlite3_column_text(statement, 0)), "committed-wal")
        let manifestURL = recovery.deletingLastPathComponent().appendingPathComponent("manifest.json")
        let validManifest = try Data(contentsOf: manifestURL)
        try Data(repeating: 0, count: 64 * 1024 + 1).write(to: manifestURL)
        XCTAssertThrowsError(try SQLiteRecoverySnapshot.verify(recovery))
        try validManifest.write(to: manifestURL)
        try Data("tampered".utf8).write(to: recovery)
        XCTAssertThrowsError(try SQLiteRecoverySnapshot.verify(recovery))
    }

    // MARK: Reassignment onto a title the chosen provider already holds (#66)

    /// The copy of `legacy(nil)` that the surviving installation `first` saved.
    private func survivor(of item: BackupDocument.Item, providerID: String = "first") -> BackupDocument.Item {
        var row = item
        row.id = LibraryIdentity.remote(providerID: providerID, url: item.providerURL)
        row.providerID = providerID
        row.identityVersion = LibraryIdentity.version
        row.identityResolution = "resolved"
        row.watchTypeRaw = WatchType.completed.rawValue
        row.isFavorite = false
        row.userRating = 0
        row.userNote = nil
        row.progressSeconds = 50
        row.lastUpdated = Date(timeIntervalSince1970: 300)
        return row
    }

    func testPlanMergesOnlyExplicitChoicesIntoAnIdentityAlreadyHeld() {
        let url = "https://fixture.test/a"
        let held = LibraryIdentity.remote(providerID: "first", url: url)
        let items: [LibraryIdentityMigration.Item] = [
            .init(id: "P|" + url, providerID: nil, providerName: "P", url: url, isDownload: false),
            .init(id: held, providerID: "first", providerName: "P", url: url, isDownload: false)
        ]
        let chosen = LibraryIdentityMigration.plan(items: items, providers: [.init(id: "first", name: "P")],
            assignments: ["P|" + url: .init(id: "first", name: "P")])
        XCTAssertTrue(chosen.canApply)
        XCTAssertEqual(chosen.merges, [.init(oldID: "P|" + url, intoID: held, providerID: "first")])
        XCTAssertTrue(chosen.changes.isEmpty)
        // Without the user's choice a name match never merges stored titles.
        let automatic = LibraryIdentityMigration.plan(items: items, providers: [.init(id: "first", name: "P")])
        XCTAssertTrue(automatic.canApply)
        XCTAssertTrue(automatic.merges.isEmpty && automatic.changes.isEmpty)
        XCTAssertEqual(Array(automatic.unresolved.keys), ["P|" + url])
    }

    func testChoosingTheSurvivingProviderMergesTheTitleItAlreadyHolds() throws {
        let store = LibraryStore(inMemory: true)
        let old = legacy(nil)
        let kept = survivor(of: old)
        try store.importSnapshot(.init(items: [old, kept], episodes: [
            .init(itemID: old.id, episodeData: "episode", season: 1, episode: 2,
                  positionSeconds: 100, durationSeconds: 1000, watched: false, updatedAt: Date(timeIntervalSince1970: 100)),
            .init(itemID: old.id, episodeData: "episode-2", season: 1, episode: 3,
                  positionSeconds: 10, durationSeconds: 1000, watched: false, updatedAt: Date(timeIntervalSince1970: 100)),
            .init(itemID: kept.id, episodeData: "episode", season: 1, episode: 2,
                  positionSeconds: 50, durationSeconds: 1000, watched: true, updatedAt: Date(timeIntervalSince1970: 200))
        ], playback: [
            .init(itemID: old.id, audioLanguage: "ja", subtitleLanguage: "en", subtitlesOff: false,
                  subtitleDelay: -2, speed: 1.5, introStart: nil, introEnd: nil, updatedAt: Date(timeIntervalSince1970: 100)),
            .init(itemID: kept.id, audioLanguage: "en", subtitleLanguage: nil, subtitlesOff: true,
                  subtitleDelay: 0, speed: 2, introStart: nil, introEnd: nil, updatedAt: Date(timeIntervalSince1970: 300))
        ]), mode: .replace)
        let providers: [LibraryIdentityMigration.Provider] = [.init(id: "first", name: "P")]
        XCTAssertEqual(try store.unresolvedGroups(providers: providers).flatMap(\.titles).map(\.id), [old.id])

        // The clicked title is the one that collides: it is still in the batch.
        let batch = try store.reassignableBatch(itemID: old.id, siblings: [], providerID: "first")
        XCTAssertEqual(batch, [old.id])
        let report = try store.reassignProvider(itemIDs: batch, providerID: "first", providers: providers)
        XCTAssertEqual(report.merges.map(\.intoID), [kept.id])
        XCTAssertTrue(report.changes.isEmpty)

        XCTAssertEqual(try store.container!.mainContext.fetch(FetchDescriptor<StoredMediaItem>()).map(\.id), [kept.id], "one title remains")
        let row = try XCTUnwrap(store.item(id: old.id), "the old link still finds the title")
        XCTAssertEqual(row.id, kept.id)
        XCTAssertEqual(row.providerID, "first")
        XCTAssertEqual(row.watchTypeRaw, WatchType.onHold.rawValue, "the more active status wins")
        XCTAssertTrue(row.isFavorite)
        XCTAssertEqual(row.userRating, 4)
        XCTAssertEqual(row.userNote, "Private note")
        XCTAssertEqual(row.progressSeconds, 100, "the furthest position on the same episode")
        let history = try store.episodeProgress(itemID: kept.id)
        XCTAssertEqual(history["episode"]?.positionSeconds, 100)
        XCTAssertEqual(history["episode"]?.watched, true)
        XCTAssertEqual(history["episode-2"]?.positionSeconds, 10)
        XCTAssertTrue(try store.episodeProgress(itemID: old.id).isEmpty)
        XCTAssertEqual(try store.playbackPrefs(itemID: kept.id)?.speed, 2, "the settings changed last")
        XCTAssertNil(try store.playbackPrefs(itemID: old.id))
        XCTAssertTrue(try store.unresolvedGroups(providers: providers).isEmpty)
    }

    func testMergingKeepsAPositiveRatingAndRewiresMergedSources() throws {
        let store = LibraryStore(inMemory: true)
        var old = legacy(nil)
        old.userRating = 0
        var kept = survivor(of: old)
        kept.userRating = 5
        kept.ratingUpdatedAt = Date(timeIntervalSince1970: 250)
        kept.mergedIntoID = old.id
        kept.watchTypeRaw = -1
        var other = survivor(of: legacy(nil, id: "Q|https://other.test/title"), providerID: "second")
        other.providerURL = "https://other.test/title"
        other.id = LibraryIdentity.remote(providerID: "second", url: other.providerURL)
        other.providerName = "Q"
        other.mergedIntoID = old.id
        other.watchTypeRaw = -1
        try store.importSnapshot(.init(items: [old, kept, other], episodes: [], playback: []), mode: .replace)
        let providers: [LibraryIdentityMigration.Provider] = [.init(id: "first", name: "P"), .init(id: "second", name: "Q")]
        XCTAssertEqual(try store.item(id: kept.id)?.mergedIntoID, old.id)

        try store.reassignProvider(itemIDs: [old.id], providerID: "first", providers: providers)

        let primary = try XCTUnwrap(store.item(id: kept.id))
        XCTAssertNil(primary.mergedIntoID, "the survivor is the title's primary now, never its own source")
        XCTAssertEqual(primary.userRating, 5, "an unrated row never clears a rating")
        XCTAssertEqual(primary.watchTypeRaw, old.watchTypeRaw)
        XCTAssertTrue(primary.isFavorite)
        XCTAssertEqual(try store.item(id: other.id)?.mergedIntoID, kept.id)
        XCTAssertEqual(try store.titleSources(itemID: other.id).map(\.id), [kept.id, other.id])
    }

    func testABatchFoldsCollidingSiblingsAndRekeysTheRest() throws {
        let store = LibraryStore(inMemory: true)
        func row(_ url: String) -> BackupDocument.Item {
            var item = legacy(nil, id: "P|\(url)")
            item.providerURL = url
            item.lastEpisodeData = nil
            return item
        }
        let a1 = row("https://a.fixture.test/1"), a2 = row("https://a.fixture.test/2")
        let held = survivor(of: a2)
        try store.importSnapshot(.init(items: [a1, a2, held], episodes: [], playback: []), mode: .replace)
        let providers: [LibraryIdentityMigration.Provider] = [.init(id: "first", name: "P")]
        let group = try store.reassignmentGroup(itemID: a1.id, providers: providers)
        XCTAssertEqual(group.siblings, [a2.id])
        let batch = try store.reassignableBatch(itemID: a1.id, siblings: group.siblings, providerID: "first")
        XCTAssertEqual(batch, [a1.id, a2.id])
        let report = try store.reassignProvider(itemIDs: batch, providerID: "first", providers: providers)
        XCTAssertEqual(report.changes.map(\.oldID), [a1.id])
        XCTAssertEqual(report.merges.map(\.oldID), [a2.id])
        XCTAssertEqual(Set(try store.container!.mainContext.fetch(FetchDescriptor<StoredMediaItem>()).map(\.id)),
                       [LibraryIdentity.remote(providerID: "first", url: a1.providerURL), held.id])
        XCTAssertEqual(try store.item(id: a2.id)?.id, held.id)
    }

    // MARK: Clean WAL stores without -wal/-shm files (#68)

    /// A WAL-mode store whose last connection closed cleanly: SQLite has
    /// checkpointed it and removed the -wal and -shm files.
    private func cleanWALStore(in folder: URL, migrated: Bool = false) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("CloudStreamMac.store")
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(source.path, &database), SQLITE_OK)
        let marker = migrated ? " CREATE TABLE ZLIBRARYMIGRATIONRECORD(Z_PK INTEGER);" : ""
        XCTAssertEqual(sqlite3_exec(database, "PRAGMA journal_mode=WAL; CREATE TABLE fixture(value TEXT); INSERT INTO fixture VALUES('clean-wal');" + marker, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(database), SQLITE_OK)
        // Closing checkpoints every frame. Builds that keep the sidecars are
        // brought to the state another tool or a restore leaves behind.
        try? FileManager.default.removeItem(atPath: source.path + "-wal")
        try? FileManager.default.removeItem(atPath: source.path + "-shm")
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path + "-wal"))
        return source
    }

    private func fixtureValue(_ store: URL) throws -> String {
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(store.path, &database, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(database, "SELECT value FROM fixture", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        return String(cString: try XCTUnwrap(sqlite3_column_text(statement, 0)))
    }

    func testCleanWALStoreWithoutSidecarsIsInspectedAndCopied() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("clean-wal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try cleanWALStore(in: root.appendingPathComponent("store"))
        XCTAssertTrue(try SQLiteRecoverySnapshot.needsSchemaRecovery(source))
        let recovery = try SQLiteRecoverySnapshot.create(source: source, directory: root.appendingPathComponent("copies"), reason: "fixture")
        try SQLiteRecoverySnapshot.verify(recovery)
        XCTAssertEqual(try fixtureValue(recovery), "clean-wal")

        let migrated = try cleanWALStore(in: root.appendingPathComponent("migrated"), migrated: true)
        XCTAssertFalse(try SQLiteRecoverySnapshot.needsSchemaRecovery(migrated))
    }

    /// A folder the process can't write makes the read-only connection fail to
    /// create the WAL index, which is the failure #68 reported as SQLite 14.
    func testCleanWALStoreInAFolderThatCantBeWrittenIsStillInspectedAndCopied() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("clean-wal-ro-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("store")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: root)
        }
        let source = try cleanWALStore(in: folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        XCTAssertTrue(try SQLiteRecoverySnapshot.needsSchemaRecovery(source))
        let recovery = try SQLiteRecoverySnapshot.create(source: source, directory: root.appendingPathComponent("copies"), reason: "fixture")
        try SQLiteRecoverySnapshot.verify(recovery)
        XCTAssertEqual(try fixtureValue(recovery), "clean-wal")
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path + "-wal"))
    }

    /// Committed WAL frames that only the -wal file holds are never skipped:
    /// with them on disk the store isn't read as immutable, so inspection
    /// either sees them or fails, and never reports the older main file.
    func testWALFramesOnDiskAreNeverSkippedWhenTheFolderCantBeWritten() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wal-frames-ro-\(UUID().uuidString)")
        let live = root.appendingPathComponent("live")
        let folder = root.appendingPathComponent("store")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let writerStore = live.appendingPathComponent("CloudStreamMac.store")
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(writerStore.path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        XCTAssertEqual(sqlite3_exec(writer, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE fixture(value TEXT); PRAGMA wal_checkpoint(TRUNCATE); CREATE TABLE ZLIBRARYMIGRATIONRECORD(Z_PK INTEGER);", nil, nil, nil), SQLITE_OK)
        // The migration marker exists only as a committed frame in the -wal file.
        let source = folder.appendingPathComponent("CloudStreamMac.store")
        try FileManager.default.copyItem(at: writerStore, to: source)
        try FileManager.default.copyItem(atPath: writerStore.path + "-wal", toPath: source.path + "-wal")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        XCTAssertNotEqual(try? SQLiteRecoverySnapshot.needsSchemaRecovery(source), true)
    }
}

/// One provider, several mirrors: a title keeps its entry whichever host
/// answered, and libraries doubled by that are put right (ADR-0020).
@MainActor
final class MirroredTitlesTests: XCTestCase {
    private static let provider = "install:MovieBoxProvider"
    private static let dexter = "4622284752710778936"
    private let old = "https://api3.aoneroom.com", new = "https://apig.inmoviebox.com"

    /// The three ways the provider has written one episode.
    private enum Format { case first, slug, bare }
    private func data(_ format: Format, _ season: Int, _ number: Int, id: String = dexter) -> String {
        switch format {
        case .first: "\(old)/\(id)|\(season)|\(number)"
        case .slug: "\(new)/\(id)|\(season)|\(number)|dexter-resurrection-abc|https://movie-box.co"
        case .bare: "\(new)/\(id)|\(season)|\(number)||"
        }
    }

    private func address(_ host: String, _ id: String = dexter) -> String { "\(host)/wefeed-mobile-bff/subject-api/get?subjectId=\(id)" }

    private func episode(_ data: String, _ season: Int?, _ number: Int?, audio: String? = nil) -> EpisodeDto {
        EpisodeDto(data: data, name: nil, season: season, episode: number, posterUrl: nil, description: nil, score: nil,
                   date: nil, runTimeMinutes: nil, audio: audio)
    }

    private func details(_ url: String, name: String = "Dexter: Resurrection", year: Int? = 2025, type: String = "TvSeries",
                         providerID: String = provider, episodes: [EpisodeDto] = []) -> DetailsDto {
        DetailsDto(provider: "MovieBoxProvider", providerId: providerID, url: url, name: name, type: type,
            posterUrl: nil, backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: year, durationMinutes: nil,
            score: nil, tags: [], actors: [], contentRating: nil, comingSoon: false, episodes: episodes, movieData: nil)
    }

    /// What `load()` answers today: the current mirror, and the current format.
    private func live(seasons: [Int: Int] = [1: 10, 2: 8]) -> DetailsDto {
        details(address(new), episodes: seasons.sorted { $0.key < $1.key }.flatMap { season, count in
            (1...count).map { episode(data(.bare, season, $0), season, $0) }
        })
    }

    @discardableResult
    private func insert(_ details: DetailsDto, at time: TimeInterval, into context: ModelContext,
                        _ configure: (StoredMediaItem) -> Void = { _ in }) -> StoredMediaItem {
        let item = StoredMediaItem(id: details.id, title: details.name, providerName: details.provider, providerID: details.providerId,
                                   providerURL: details.url, mediaType: details.type)
        item.lastUpdated = Date(timeIntervalSince1970: time)
        item.createdAt = item.lastUpdated
        configure(item)
        context.insert(item)
        return item
    }

    private func insertRow(_ itemID: String, _ data: String, _ season: Int, _ number: Int, watched: Bool, position: Double = 0,
                           at time: TimeInterval, into context: ModelContext) {
        let row = EpisodeProgress(itemID: itemID, episodeData: data, season: season, episode: number)
        row.watched = watched
        row.positionSeconds = position
        row.durationSeconds = 3000
        row.updatedAt = Date(timeIntervalSince1970: time)
        context.insert(row)
    }

    /// The report's library as version 1.5.0 left it: the filed entry at one
    /// mirror, the watched episodes on a second entry at another.
    private func doubledLibrary(in context: ModelContext) throws -> (filed: String, played: String) {
        let filed = insert(details(address(old)), at: 100, into: context) {
            $0.watchType = .watching
            $0.watchTypeUpdatedAt = Date(timeIntervalSince1970: 90)
            $0.isFavorite = true
            $0.userRating = 5
            $0.ratingUpdatedAt = Date(timeIntervalSince1970: 95)
            $0.userNote = "Rewatch with Sam"
        }
        // Named and dated differently: the long ID says it is the same title.
        let played = insert(details(address(new), name: "Dexter Resurrection [2025]", year: nil), at: 200, into: context) {
            $0.lastEpisodeData = data(.bare, 2, 8)
            $0.lastSeason = 2
            $0.lastEpisode = 8
            $0.progressSeconds = 1200
            $0.totalDurationSeconds = 3000
            $0.progressUpdatedAt = Date(timeIntervalSince1970: 200)
        }
        for number in 1...4 { insertRow(filed.id, data(.first, 1, number), 1, number, watched: true, at: 100 + Double(number), into: context) }
        insertRow(played.id, data(.slug, 1, 1), 1, 1, watched: true, at: 150, into: context)
        for number in 1...10 { insertRow(played.id, data(.bare, 1, number), 1, number, watched: number != 1, position: 60, at: 160 + Double(number), into: context) }
        for number in 1...7 { insertRow(played.id, data(.bare, 2, number), 2, number, watched: true, at: 180 + Double(number), into: context) }
        insertRow(played.id, data(.bare, 2, 8), 2, 8, watched: false, position: 1200, at: 200, into: context)
        let prefs = TitlePlaybackPrefs(itemID: filed.id)
        prefs.speed = 1.25
        prefs.updatedAt = Date(timeIntervalSince1970: 100)
        context.insert(prefs)
        let page = LibraryPage(id: "page", name: "Favorite Episodes", sortPosition: 1)
        context.insert(page)
        context.insert(LibraryPageEntry(pageID: page.id, itemID: filed.id, details: details(address(old)), episode: nil))
        context.insert(LibraryPageEntry(pageID: page.id, itemID: filed.id, details: details(address(old)),
                                        episode: episode(data(.first, 1, 3), 1, 3)))
        try context.save()
        return (filed.id, played.id)
    }

    // MARK: One title behind several hosts

    func testATitleOpenedThroughAnotherMirrorIsTheSavedOne() throws {
        let store = LibraryStore(inMemory: true)
        store.autoUpdateLibraryStatusOverride = true
        let saved = details(address(old))
        try store.upsertLibraryEntry(details: saved, watchType: .watching)
        try store.setFavorite(details: saved, isFavorite: true)

        for host in [new, "https://api.inmoviebox.com", "http://api3.aoneroom.com"] {
            let opened = details(address(host), episodes: [episode(data(.bare, 1, 1), 1, 1), episode(data(.bare, 1, 2), 1, 2)])
            XCTAssertEqual(try store.watchType(details: opened), .watching, host)
            XCTAssertTrue(try store.isFavorite(details: opened), host)
            XCTAssertEqual(try store.persistedItemID(for: opened), saved.id)
            try store.recordProgress(details: opened, episode: opened.episodes[0], progressSeconds: 2900, totalDurationSeconds: 3000)
            try store.upsertLibraryEntry(details: opened, watchType: .watching)
        }
        XCTAssertEqual(try store.container!.mainContext.fetchCount(FetchDescriptor<StoredMediaItem>()), 1, "nothing is filed twice")
        XCTAssertEqual(try store.watchHistory().count, 1)
    }

    func testDifferentTitlesAreNeverJoined() throws {
        func item(_ url: String, name: String = "Dune", year: Int? = 2021, type: String = "Movie", providerID: String? = "p") -> TitleAddress? {
            TitleAddress(providerID: providerID, url: url, title: name, year: year, mediaType: type)
        }
        func same(_ one: TitleAddress?, _ other: TitleAddress?) -> Bool {
            guard let one, let other else { return false }
            return one.isSameTitle(as: other)
        }
        let base = item("https://a.test/movie/12")
        XCTAssertTrue(same(base, item("https://b.test/movie/12", name: "DUNE (2021)")), "same place, name and year")
        XCTAssertFalse(same(base, item("https://b.test/movie/12", year: 1984)), "two sites that number alike")
        XCTAssertFalse(same(base, item("https://b.test/movie/12", year: nil)), "an unknown year proves nothing")
        XCTAssertFalse(same(base, item("https://b.test/movie/12", name: "Heat")))
        XCTAssertFalse(same(base, item("https://b.test/movie/13")))
        XCTAssertFalse(same(base, item("https://b.test/movie/12", providerID: "q")), "another installation")
        XCTAssertFalse(same(base, item("https://b.test/movie/12", type: "TvSeries")))
        let long = item(address(old), name: "One", year: nil)
        XCTAssertTrue(same(long, item(address(new), name: "Uno", year: 2020)), "a long ID is one title")
        XCTAssertFalse(same(long, item(address(new, "4622284752710778937"), name: "One", year: nil)))
        // A site that gives each title its own host has no place to compare.
        XCTAssertNil(item("https://dune.a.test/"))
        XCTAssertNil(item("https://dune.a.test"))
        XCTAssertNil(item("{\"id\":\"4622284752710778936\"}"))
        XCTAssertNil(item(address(old), providerID: nil), "a name is no installation")
        XCTAssertNil(item(address(old), type: "Live"))
        XCTAssertFalse(TitleAddress.holdsLongID("/season/2021/episode/12345678901"))
        XCTAssertTrue(TitleAddress.holdsLongID("/v/507f1f77bcf86cd799439011"))
        XCTAssertFalse(TitleAddress.holdsLongID("/deadbeefdeadbeefdeadbeef-ish"), "letters alone can be a word")

        let store = LibraryStore(inMemory: true)
        try store.upsertLibraryEntry(details: details("https://a.test/movie/12", name: "Dune", year: 1984, type: "Movie"), watchType: .completed)
        let other = details("https://b.test/movie/12", name: "Dune", year: 2021, type: "Movie")
        XCTAssertNil(try store.watchType(details: other))
        try store.upsertLibraryEntry(details: other, watchType: .planToWatch)
        try store.migrateProviderIdentities(providers: [])
        XCTAssertEqual(try store.items(withWatchType: nil).count, 2)
    }

    func testADoubledTitleBecomesOneAndKeepsEverything() throws {
        let store = LibraryStore(inMemory: true)
        let ids = try doubledLibrary(in: store.container!.mainContext)
        try store.migrateProviderIdentities(providers: [])

        let context = store.container!.mainContext
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<StoredMediaItem>()), 1)
        let title = try XCTUnwrap(store.item(id: ids.filed), "the old link still opens it")
        XCTAssertEqual(try store.item(id: ids.played)?.id, title.id)
        XCTAssertEqual(title.watchType, .watching)
        XCTAssertTrue(title.isFavorite)
        XCTAssertEqual(title.userRating, 5)
        XCTAssertEqual(title.userNote, "Rewatch with Sam")
        XCTAssertEqual(title.lastEpisode, 8, "the position played last")
        XCTAssertEqual(title.progressSeconds, 1200)
        XCTAssertEqual(title.lastUpdated, Date(timeIntervalSince1970: 200), "housekeeping moves no title to the front")
        XCTAssertEqual(try store.playbackPrefs(details: live())?.speed, 1.25)
        XCTAssertEqual(try store.pageIDs(containing: live()), ["page"])
        XCTAssertEqual(try store.pageIDs(containing: live(), episode: live().episodes[2]), ["page"])
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<EpisodeProgress>()), 23, "no history row is dropped")

        let progress = try store.episodeProgress(details: live())
        XCTAssertEqual(live().episodes.filter { progress[$0.data]?.watched == true }.count, 17, "S1E1 to E10 and S2E1 to E7")
        XCTAssertEqual(progress[data(.bare, 2, 8)]?.positionSeconds, 1200)
        XCTAssertEqual(try store.watchHistory().count, 18, "each episode once")
        XCTAssertEqual(try store.watchStats().episodesWatched, 17)

        let version = store.version
        try store.migrateProviderIdentities(providers: [])
        XCTAssertEqual(store.version, version, "a second pass changes nothing")
    }

    func testTheJoinIsMadeOnDiskAfterACopyAndASeparateProfileIsLeftAlone() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mirrors-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        // Joining fails halfway: nothing changes, and the next start does it.
        let ids = try { () throws -> (filed: String, played: String) in
            let failing = LibraryStore(storeDirectory: root)
            let ids = try doubledLibrary(in: failing.container!.mainContext)
            failing.persistenceFault = { if $0 == .identityCommit { throw CocoaError(.fileWriteUnknown) } }
            try failing.migrateProviderIdentities(providers: [])
            failing.persistenceFault = nil
            XCTAssertEqual(try failing.item(id: ids.filed)?.id, ids.filed)
            XCTAssertEqual(try failing.item(id: ids.played)?.id, ids.played)
            return ids
        }()

        let reopened = LibraryStore(storeDirectory: root)
        try reopened.migrateProviderIdentities(providers: [])
        XCTAssertEqual(try reopened.item(id: ids.filed)?.id, try reopened.item(id: ids.played)?.id)
        XCTAssertEqual(try reopened.item(id: ids.filed)?.userRating, 5)
        let marker = try XCTUnwrap(reopened.container!.mainContext.fetch(FetchDescriptor<LibraryMigrationRecord>())
            .first { $0.name == "provider-identity-v2" })
        let copy = URL(fileURLWithPath: try XCTUnwrap(marker.recoverySnapshotPath))
        try SQLiteRecoverySnapshot.verify(copy)
        let schema = Schema(LibraryStore.modelTypes)
        let before = try ModelContainer(for: schema, configurations: [ModelConfiguration("Before", schema: schema, url: copy, cloudKitDatabase: .none)])
        XCTAssertEqual(try before.mainContext.fetchCount(FetchDescriptor<StoredMediaItem>()), 2, "the copy holds both entries")

        // Another profile has its own entries, joined when it is opened.
        try reopened.activateProfileStore(named: "CloudStreamMac-Profile-second")
        XCTAssertNil(try reopened.watchType(details: live()))
        try reopened.upsertLibraryEntry(details: details(address(old)), watchType: .completed)
        XCTAssertEqual(try reopened.watchType(details: live()), .completed)
        try reopened.activateProfileStore(named: nil)
        XCTAssertEqual(try reopened.watchType(details: live()), .watching)
    }

    func testTwinsTheUserTookApartOrMergedElsewhereStayAsTheyAre() throws {
        let apart = LibraryStore(inMemory: true)
        let context = apart.container!.mainContext
        insert(details(address(old)), at: 100, into: context) { $0.watchType = .watching }
        insert(details(address(new)), at: 200, into: context) { $0.watchType = .completed; $0.keptSeparate = true }
        try context.save()
        try apart.migrateProviderIdentities(providers: [])
        XCTAssertEqual(try apart.items(withWatchType: nil).count, 2)

        // One of them is a source of another provider's title: that title keeps both.
        let merged = LibraryStore(inMemory: true)
        let other = merged.container!.mainContext
        let primary = insert(details("https://eclipsia.test/dexter", providerID: "install:Eclipsia"), at: 300, into: other) { $0.watchType = .onHold }
        let source = insert(details(address(old)), at: 100, into: other) { $0.mergedIntoID = primary.id }
        insert(details(address(new)), at: 200, into: other) { $0.isFavorite = true }
        try other.save()
        try merged.migrateProviderIdentities(providers: [])
        XCTAssertEqual(Set(try merged.titleSources(details: live()).map(\.id)), [primary.id, source.id])
        XCTAssertEqual(try merged.watchType(details: live()), .onHold)
        XCTAssertTrue(try merged.isFavorite(details: live()))
        XCTAssertEqual(try merged.items(withWatchType: nil).count, 1)
    }

    func testAnOlderBackupJoinsTheEntryThatIsHere() throws {
        // A backup of the doubled library, made before the join.
        let before = LibraryStore(inMemory: true)
        let ids = try doubledLibrary(in: before.container!.mainContext)
        let backup = try before.exportSnapshot()
        XCTAssertEqual(backup.items.count, 2)
        try before.migrateProviderIdentities(providers: [])
        // Changed since, at a third mirror.
        let third = details(address("https://api.inmoviebox.com"), episodes: live().episodes)
        try before.setWatchType(details: third, watchType: .completed)
        try before.importSnapshot(backup, mode: .merge)
        XCTAssertEqual(try before.items(withWatchType: nil).count, 1)
        XCTAssertEqual(try before.watchType(details: live()), .completed, "the newer status here counts")
        XCTAssertEqual(try before.item(id: ids.filed)?.userRating, 5)

        let fresh = LibraryStore(inMemory: true)
        try fresh.importSnapshot(backup, mode: .replace)
        XCTAssertEqual(try fresh.items(withWatchType: nil).count, 1, "restored doubles are joined too")
        XCTAssertEqual(try fresh.episodeProgress(details: live()).values.filter(\.watched).count, 17)
        XCTAssertEqual(try fresh.pageIDs(containing: live()), ["page"])

        // Into a library that has it from another mirror.
        let elsewhere = LibraryStore(inMemory: true)
        try elsewhere.upsertLibraryEntry(details: third, watchType: .planToWatch)
        try elsewhere.importSnapshot(backup, mode: .merge)
        XCTAssertEqual(try elsewhere.items(withWatchType: nil).count, 1)
        XCTAssertEqual(try elsewhere.episodeProgress(details: live())[data(.bare, 1, 4)]?.watched, true)
    }

    // MARK: Episodes under older data

    func testEpisodesKeepTheirMarksWhenTheProviderChangesItsFormat() throws {
        let store = LibraryStore(inMemory: true)
        store.autoUpdateLibraryStatusOverride = true
        func listed(_ format: Format) -> DetailsDto { details(address(new), episodes: (1...3).map { episode(data(format, 1, $0), 1, $0) }) }
        try store.upsertLibraryEntry(details: listed(.first), watchType: .watching)
        try store.setEpisodesWatched(details: listed(.first), episodes: Array(listed(.first).episodes[..<2]), watched: true)
        try store.recordProgress(details: listed(.slug), episode: listed(.slug).episodes[1], progressSeconds: 600, totalDurationSeconds: 3000)

        var progress = try store.episodeProgress(details: listed(.bare))
        XCTAssertEqual(progress[data(.bare, 1, 1)]?.watched, true)
        XCTAssertEqual(progress[data(.bare, 1, 2)]?.watched, true, "a rewatch doesn't untick it")
        XCTAssertEqual(progress[data(.bare, 1, 2)]?.positionSeconds, 600)
        XCTAssertNil(progress[data(.bare, 1, 3)])
        XCTAssertEqual(NextEpisodeResolver.pick(episodes: listed(.bare).episodes, progress: progress, lastEpisodeData: nil)?.episode.episode, 3)
        XCTAssertEqual(try store.container!.mainContext.fetchCount(FetchDescriptor<EpisodeProgress>()), 2, "a write keeps one row per episode")

        // The last episode, under today's data, completes the show.
        try store.recordProgress(details: listed(.bare), episode: listed(.bare).episodes[2], progressSeconds: 2950, totalDurationSeconds: 3000)
        XCTAssertEqual(try store.watchType(details: listed(.bare)), .completed)

        try store.setEpisodesWatched(details: listed(.bare), episodes: [listed(.bare).episodes[0]], watched: false)
        progress = try store.episodeProgress(details: listed(.bare))
        XCTAssertEqual(progress[data(.bare, 1, 1)]?.watched, false)
        let row = try XCTUnwrap(store.watchHistory().first { $0.episode == 2 })
        try store.deleteHistoryEntry(id: row.id)
        XCTAssertNil(try store.episodeProgress(details: listed(.bare))[data(.bare, 1, 2)])
    }

    func testRemovingAnEntryFromHistoryTakesItsOlderTwinAlong() throws {
        let store = LibraryStore(inMemory: true)
        _ = try doubledLibrary(in: store.container!.mainContext)
        try store.migrateProviderIdentities(providers: [])
        let first = try store.watchHistory().filter { $0.season == 1 && $0.episode == 1 }
        XCTAssertEqual(first.count, 1)
        try store.deleteHistoryEntry(id: first[0].id)
        XCTAssertTrue(try store.watchHistory().filter { $0.season == 1 && $0.episode == 1 }.isEmpty)
        XCTAssertNil(try store.episodeProgress(details: live())[data(.bare, 1, 1)])
        XCTAssertEqual(try store.watchHistory().count, 17)
    }

    func testAnAmbiguousEpisodeIsNotGuessed() {
        let index = EpisodeHistory.Index([episode("sub-1", 1, 1, audio: "sub"), episode("dub-1", 1, 1, audio: "dub"),
                                          episode("a", 1, 2), episode("b", 1, 2), episode("c", nil, 3), episode("d", 1, 4)])
        XCTAssertEqual(index.data(of: "old", season: 1, episode: 1, audio: "dub"), "dub-1")
        XCTAssertNil(index.data(of: "old", season: 1, episode: 1, audio: nil), "either edition")
        XCTAssertNil(index.data(of: "old", season: 1, episode: 2, audio: nil), "two listed episodes")
        XCTAssertEqual(index.data(of: "b", season: 1, episode: 2, audio: nil), "b", "its own data always counts")
        XCTAssertNil(index.data(of: "old", season: nil, episode: 3, audio: nil))
        XCTAssertNil(index.data(of: "old", season: 2, episode: 4, audio: nil))
        XCTAssertEqual(index.data(of: nil, season: 1, episode: 4, audio: "sub"), "d")
    }

    func testAMergedTitleShowsWhatWasWatchedAtItsOtherSources() throws {
        let store = LibraryStore(inMemory: true)
        store.autoUpdateLibraryStatusOverride = false
        func show(_ provider: String, _ data: (Int) -> String) -> DetailsDto {
            details("https://\(provider).test/mr-robot", name: "Mr. Robot", year: 2015, providerID: "install:\(provider)",
                    episodes: (1...4).map { episode(data($0), 1, $0) })
        }
        let eclipsia = show("Eclipsia") { "{\"season\":1,\"episode\":\($0)}" }, movieBox = show("MovieBox") { "https://m.test/7|1|\($0)||" }
        try store.upsertLibraryEntry(details: eclipsia, watchType: .watching)
        try store.setEpisodesWatched(details: eclipsia, episodes: Array(eclipsia.episodes[..<3]), watched: true)
        try store.upsertLibraryEntry(details: movieBox, watchType: .watching)
        XCTAssertEqual(try store.titleSources(details: movieBox).count, 2)

        var progress = try store.episodeProgress(details: movieBox)
        XCTAssertEqual(movieBox.episodes.map { progress[$0.data]?.watched == true }, [true, true, true, false])
        XCTAssertEqual(NextEpisodeResolver.pick(episodes: movieBox.episodes, progress: progress, lastEpisodeData: nil)?.episode.episode, 4)

        try store.setEpisodesWatched(details: movieBox, episodes: [movieBox.episodes[2]], watched: false)
        progress = try store.episodeProgress(details: movieBox)
        XCTAssertEqual(progress[movieBox.episodes[2].data]?.watched, false, "unwatched wherever it shows")
        XCTAssertEqual(try store.episodeProgress(details: eclipsia)[eclipsia.episodes[2].data]?.watched, false)
        XCTAssertEqual(try store.episodeProgress(details: eclipsia)[eclipsia.episodes[1].data]?.watched, true)

        try store.clearWatchHistory(details: movieBox)
        XCTAssertTrue(try store.episodeProgress(details: movieBox).isEmpty)
        XCTAssertTrue(try store.watchHistory().isEmpty)
        XCTAssertEqual(try store.titleSources(details: movieBox).count, 2, "the title and its sources stay")
    }

    // MARK: Duplicates, merging and pages

    func testDuplicatesAreFoundByAddressIDAndNameAlsoWhenOnlyPlayed() throws {
        let store = LibraryStore(inMemory: true)
        let context = store.container!.mainContext
        func other(_ name: String, _ path: String, _ provider: String = "install:Q", year: Int? = nil) -> DetailsDto {
            details("https://q.test/\(path)", name: name, year: year, type: "Movie", providerID: provider)
        }
        // Taken apart by hand, so the library doesn't join them itself.
        insert(details(address(old)), at: 1, into: context) { $0.watchType = .watching; $0.keptSeparate = true }
        insert(details(address(new), name: "Dexter Resurrection [2025]"), at: 1, into: context) { $0.keptSeparate = true }
        insert(other("Life Is Beautiful", "a"), at: 1, into: context) { $0.watchType = .completed; $0.tmdbID = 637 }
        insert(other("Life Is Beautiful [Hindi]", "b"), at: 1, into: context) { $0.tmdbID = 637 }
        insert(other("Mulholland Drive", "c"), at: 1, into: context) { $0.isFavorite = true }
        insert(other("Mulholland Drive (2001)", "d", "install:R"), at: 1, into: context)
        insert(other("The Office", "uk"), at: 1, into: context) { $0.watchType = .completed; $0.tmdbID = 1 }
        insert(other("The Office", "us"), at: 1, into: context) { $0.watchType = .completed; $0.tmdbID = 2 }
        insert(other("Only played", "e"), at: 1, into: context)
        insert(other("Only played", "f"), at: 1, into: context)
        try context.save()
        let groups = try store.duplicateGroups()
        XCTAssertEqual(groups.map(\.match), [.address, .externalID, .titleAndType])
        XCTAssertEqual(groups.map { Set($0.items.map(\.title)) }, [
            ["Dexter Resurrection [2025]", "Dexter: Resurrection"],
            ["Life Is Beautiful", "Life Is Beautiful [Hindi]"],
            ["Mulholland Drive", "Mulholland Drive (2001)"],
        ])
    }

    func testPageEntriesFollowAMergeAndThePreviewNamesTheSurvivor() throws {
        let store = LibraryStore(inMemory: true)
        func film(_ provider: String) -> DetailsDto { details("https://\(provider).test/film", name: "Heat", year: nil, type: "TvSeries", providerID: "install:\(provider)",
                                                              episodes: [episode("\(provider)-1", 1, 1)]) }
        let a = film("a"), b = film("b")
        try store.upsertLibraryEntry(details: a, watchType: .planToWatch)
        try store.upsertLibraryEntry(details: b, watchType: .planToWatch)
        let page = try store.createPage(named: "I Paint Math"), both = try store.createPage(named: "Film School")
        try store.setPageMembership(pageID: page, details: a, isMember: true)
        try store.setPageMembership(pageID: page, details: a, episode: a.episodes[0], isMember: true)
        for title in [a, b] { try store.setPageMembership(pageID: both, details: title, isMember: true) }
        try store.recordProgress(details: b, episode: b.episodes[0], progressSeconds: 600, totalDurationSeconds: 3000)

        XCTAssertEqual(try store.mergePrimary(itemIDs: [a.id, b.id])?.id, b.id, "the one played last")
        XCTAssertEqual(try store.mergeTitles(itemIDs: [a.id, b.id]), b.id)
        XCTAssertNil(try store.mergePrimary(itemIDs: [a.id, b.id]), "one title already")
        XCTAssertEqual(try store.pageEntries(pageID: page).map(\.itemID), [b.id, b.id])
        let whole = try XCTUnwrap(store.pageEntries(pageID: page).first { !$0.isEpisode })
        XCTAssertEqual(whole.providerURL, b.url, "the card opens the source in front")
        let saved = try XCTUnwrap(store.pageEntries(pageID: page).first { $0.isEpisode })
        XCTAssertEqual(saved.providerURL, a.url, "an episode plays from where it was saved")
        XCTAssertEqual(try store.pageEntries(pageID: both).count, 1, "a page lists a title once")
        for title in [a, b] {
            XCTAssertEqual(try store.pageIDs(containing: title), [page, both])
            XCTAssertEqual(try store.pageIDs(containing: title, episode: title.episodes[0]), [page])
        }
        try store.setPageMembership(pageID: page, details: a, isMember: true)
        XCTAssertEqual(try store.pageEntries(pageID: page).count, 2, "nor is it added again from the other source")

        try store.recordProgress(details: a, episode: a.episodes[0], progressSeconds: 700, totalDurationSeconds: 3000)
        XCTAssertEqual(try store.pageEntries(pageID: page).map(\.itemID), [a.id, a.id], "playing the other source moves them along")
        try store.setPageMembership(pageID: page, details: b, isMember: false)
        XCTAssertEqual(try store.pageEntries(pageID: page).map(\.isEpisode), [true])
    }

    func testEntriesAnEarlierMergeLeftBehindMoveWhenTheLibraryOpens() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("stale-pages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var writer: LibraryStore? = LibraryStore(storeDirectory: root)
        let context = try XCTUnwrap(writer?.container).mainContext
        let a = details("https://a.test/film", providerID: "install:a"), b = details("https://b.test/film", providerID: "install:b")
        insert(a, at: 2, into: context) { $0.watchType = .completed }
        insert(b, at: 1, into: context) { $0.mergedIntoID = a.id }
        context.insert(LibraryPage(id: "page", name: "Film School", sortPosition: 1))
        for (title, time) in [(a, 20.0), (b, 10.0)] {
            context.insert(LibraryPageEntry(pageID: "page", itemID: title.id, details: title, episode: nil, addedAt: Date(timeIntervalSince1970: time)))
        }
        context.insert(LibraryPageEntry(pageID: "page", itemID: b.id, details: b, episode: episode("b-1", 1, 1), addedAt: Date(timeIntervalSince1970: 5)))
        try context.save()
        writer = nil

        let store = LibraryStore(storeDirectory: root)
        try store.activateProfileStore(named: nil)
        let entries = try store.pageEntries(pageID: "page")
        XCTAssertEqual(entries.map(\.itemID), [a.id, a.id])
        XCTAssertEqual(entries.map(\.addedAt), [10, 5].map { Date(timeIntervalSince1970: $0) }, "kept since it was first added")
        XCTAssertEqual(entries.last?.episodeData, "b-1")
    }
}
