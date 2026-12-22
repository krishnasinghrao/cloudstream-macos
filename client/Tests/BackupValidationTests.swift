import XCTest
@testable import CloudStream

final class BackupValidationTests: XCTestCase {
    private func document() -> BackupDocument {
        BackupDocument(createdAt: Date(timeIntervalSince1970: 1_800_000_000), appVersion: "fixture",
                       items: [], episodes: [], playback: [], preferences: [:], repositories: [], disabledProviders: [])
    }

    func testUntrustedHugeJSONIntegerFailsBeforeRestore() throws {
        var backup = document()
        backup.preferences = ["maxConcurrentDownloads": .double(1e100)]
        // Serialize raw DTOs to exercise hostile input, bypassing the guarded
        // export API exactly as an externally edited backup would.
        let data = try BackupDocument.encoder.encode(backup)
        XCTAssertThrowsError(try BackupDocument.decode(data)) {
            XCTAssertTrue($0.localizedDescription.contains("maxConcurrentDownloads"))
        }
    }

    func testFractionalAndNonFiniteIntegersAreRejected() {
        for number in [1.5, Double.nan, Double.infinity, -Double.infinity, Double(Int.max)] {
            XCTAssertThrowsError(try BackupPreferencePolicy.validated(["maxConcurrentDownloads": .double(number)]))
        }
        XCTAssertEqual(try BackupPreferencePolicy.validated(["maxConcurrentDownloads": .double(3)]),
                       ["maxConcurrentDownloads": .int(3)])
    }

    /// Diagnostics showed automatic backups refused with "Invalid preference
    /// 'playbackMaxQuality'" while Maximum quality was Best available (0):
    /// the 0 read back from UserDefaults was taken for `false`.
    func testDefaultsNumbersZeroAndOneStayNumbers() {
        XCTAssertEqual(BackupValue(any: NSNumber(value: 0)), .int(0))
        XCTAssertEqual(BackupValue(any: NSNumber(value: 1)), .int(1))
        XCTAssertEqual(BackupValue(any: NSNumber(value: 0.0)), .double(0))
        XCTAssertEqual(BackupValue(any: NSNumber(value: 1.0)), .double(1))
        XCTAssertEqual(BackupValue(any: NSNumber(value: true)), .bool(true))
        XCTAssertEqual(BackupValue(any: NSNumber(value: false)), .bool(false))
        XCTAssertEqual(BackupValue(any: true), .bool(true))
        XCTAssertEqual(BackupValue(any: 0), .int(0))
    }

    func testSceneNotesFromABackupFollowTheAppsRules() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let incoming = [
            SceneNote(season: 1, episode: 2, timestampSeconds: 83.27, text: "  Mirror shot  ", updatedAt: date),
            SceneNote(season: nil, episode: 3, timestampSeconds: -4, text: "Whole episode", updatedAt: date),
            SceneNote(season: 1, episode: 4, timestampSeconds: nil, text: "   ", updatedAt: date),
            SceneNote(season: nil, episode: nil, timestampSeconds: 1, text: String(repeating: "x", count: SceneNotes.maxTextLength + 50),
                      updatedAt: date),
        ]
        let merged = SceneNotes.sorted(SceneNotes.merged([], incoming))
        XCTAssertEqual(merged.count, 3, "an empty note is dropped")
        XCTAssertEqual(merged.first(where: { $0.episode == 2 })?.text, "Mirror shot")
        XCTAssertEqual(merged.first(where: { $0.episode == 2 })?.timestampSeconds, 83.3)
        XCTAssertNil(merged.first(where: { $0.episode == 3 })?.timestampSeconds, "a negative moment means the whole episode")
        XCTAssertEqual(merged.first(where: { $0.episode == nil })?.text.count, SceneNotes.maxTextLength)
    }

    @MainActor func testPreferencesAtZeroOrOneExportAndValidate() throws {
        let name = "cloudstream-backup-zero-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(AppEnvironment.scratchDefaults(name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = UserPreferences(defaults: defaults)
        preferences.playbackMaxQuality = 1080
        preferences.playbackMaxQuality = 0
        preferences.maxConcurrentDownloads = 1
        preferences.nextEpisodeCountdown = 0
        preferences.continuousPlayback = false
        let values = preferences.backupValues()
        XCTAssertEqual(values["playbackMaxQuality"], .int(0))
        XCTAssertEqual(values["maxConcurrentDownloads"], .int(1))
        XCTAssertEqual(values["nextEpisodeCountdown"], .int(0))
        XCTAssertEqual(values["continuousPlayback"], .bool(false))
        XCTAssertNoThrow(try BackupPreferencePolicy.validated(values))
    }

    /// Settings ▸ Library ▸ Show posters only: off until the user turns it
    /// on, kept across launches, and carried by backups.
    @MainActor func testPostersOnlyIsOffByDefaultPersistsAndRestores() throws {
        let name = "cloudstream-posters-only-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(AppEnvironment.scratchDefaults(name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = UserPreferences(defaults: defaults)
        XCTAssertFalse(preferences.showPostersOnly)
        XCTAssertNil(preferences.backupValues()["showPostersOnly"])

        preferences.showPostersOnly = true
        XCTAssertTrue(UserPreferences(defaults: defaults).showPostersOnly)
        let values = preferences.backupValues()
        XCTAssertEqual(values["showPostersOnly"], .bool(true))
        XCTAssertNoThrow(try BackupPreferencePolicy.validated(values))

        let otherName = "cloudstream-posters-only-restore-\(UUID().uuidString)"
        let otherDefaults = try XCTUnwrap(AppEnvironment.scratchDefaults(otherName))
        defer { otherDefaults.removePersistentDomain(forName: otherName) }
        let restored = UserPreferences(defaults: otherDefaults)
        try restored.applyBackupValues(values)
        XCTAssertTrue(restored.showPostersOnly)
        XCTAssertThrowsError(try restored.applyBackupValues(["showPostersOnly": .string("yes")]))
    }

    @MainActor func testActualPreferencesRejectPatchBeforeAnyMutation() throws {
        let name = "cloudstream-backup-validation-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(AppEnvironment.scratchDefaults(name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = UserPreferences(defaults: defaults)
        let previousStep = preferences.seekStepSeconds
        XCTAssertThrowsError(try preferences.applyBackupValues([
            "seekStepSeconds": .double(30), "maxConcurrentDownloads": .double(1e100),
        ]))
        XCTAssertEqual(preferences.seekStepSeconds, previousStep)
        XCTAssertNil(defaults.object(forKey: "seekStepSeconds"))
        try preferences.applyBackupValues(["maxConcurrentDownloads": .double(3), "sourcePriority": .strings([" VidPlay "]),
                                          "downloadDirectory": .string("/etc")])
        XCTAssertEqual(preferences.maxConcurrentDownloads, 3)
        XCTAssertEqual(preferences.sourcePriority, ["vidplay"])
        XCTAssertNotEqual(preferences.downloadDirectory.path, "/etc")
    }

    func testValidSignedDelayAndPartialIntroArePreserved() throws {
        var backup = document()
        backup.playback = [.init(itemID: "legacy-title", audioLanguage: nil, subtitleLanguage: nil,
                                 subtitlesOff: false, subtitleDelay: -3.5, speed: 1.5, introStart: 10, introEnd: nil)]
        let decoded = try BackupDocument.decode(try backup.encoded())
        XCTAssertEqual(decoded.playback.first?.subtitleDelay, -3.5)
        backup.playback[0].introEnd = 5
        XCTAssertThrowsError(try backup.validate())
        backup.playback[0].introEnd = nil
        backup.playback[0].speed = .infinity
        XCTAssertThrowsError(try backup.validate())
    }

    func testInvalidHistoryPositionAndDateDoNotReachPersistence() {
        var backup = document()
        backup.episodes = [.init(itemID: "legacy-title", episodeData: "episode", season: 0, episode: 1,
                                 positionSeconds: -1, durationSeconds: 100, watched: false, updatedAt: Date())]
        XCTAssertThrowsError(try backup.validate())
        backup.episodes[0].positionSeconds = 0
        XCTAssertNoThrow(try backup.validate())
        backup.episodes[0].positionSeconds = 1e100
        XCTAssertThrowsError(try backup.validate(), "finite seconds must also fit UI integer timestamps")
        backup.episodes[0].positionSeconds = 0
        backup.createdAt = Date(timeIntervalSince1970: 1e100)
        XCTAssertThrowsError(try backup.encoded())
        XCTAssertThrowsError(try BackupDocument.timestamp(backup.createdAt))
    }

    func testUniqueSafetyPublicationCannotOverwriteAnExistingBackup() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("backup-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = UUID()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let firstName = BackupFilePolicy.automaticName(profileID: profile, reason: "before-restore", date: date)
        let secondName = BackupFilePolicy.automaticName(profileID: profile, reason: "before-restore", date: date)
        XCTAssertNotEqual(firstName, secondName)
        XCTAssertTrue(firstName.contains(profile.uuidString))
        XCTAssertNotEqual(firstName, BackupFilePolicy.automaticName(profileID: UUID(), reason: "before-restore", date: date))
        let first = directory.appendingPathComponent(firstName)
        let second = directory.appendingPathComponent(secondName)
        try BackupFilePolicy.writeUnique(Data("first".utf8), to: first)
        try BackupFilePolicy.writeUnique(Data("second".utf8), to: second)
        XCTAssertThrowsError(try BackupFilePolicy.writeUnique(Data("replacement".utf8), to: first))
        XCTAssertEqual(try Data(contentsOf: first), Data("first".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2,
                       "publication must clean every temporary file")
    }
}
