import XCTest
@testable import CloudStream

final class BackupValidationTests: XCTestCase {
    private func document() -> BackupDocument {
        BackupDocument(createdAt: Date(timeIntervalSince1970: 1_800_000_000), appVersion: "fixture",
                       items: [], episodes: [], playback: [], preferences: [:], repositories: [], disabledProviders: [])
    }

    func testUntrustedHugeJSONIntegerIsLeftOutOfTheRestore() throws {
        var backup = document()
        backup.preferences = ["maxConcurrentDownloads": .double(1e100)]
        // Serialize raw DTOs to exercise hostile input, bypassing the guarded
        // export API exactly as an externally edited backup would.
        let data = try BackupDocument.encoder.encode(backup)
        let decoded = try BackupDocument.decode(data)
        let (values, dropped) = BackupPreferencePolicy.usable(decoded.preferences)
        XCTAssertTrue(values.isEmpty)
        XCTAssertEqual(dropped, ["maxConcurrentDownloads"])
    }

    func testOneUnusableSettingDoesNotCostTheOthers() {
        let (values, dropped) = BackupPreferencePolicy.usable([
            "stallAction": .string("ask"), "nextEpisodeCountdown": .int(9999), "seekStepSeconds": .int(30),
            "maxConcurrentDownloads": .double(3), "downloadDirectory": .string("/etc"),
        ])
        XCTAssertEqual(values, ["seekStepSeconds": .double(30), "maxConcurrentDownloads": .int(3)])
        XCTAssertEqual(dropped, ["nextEpisodeCountdown", "stallAction"], "an unknown key is not a setting")
        XCTAssertEqual(BackupPreferencePolicy.displayName(for: "nextEpisodeCountdown"), "next episode countdown")
    }

    @MainActor func testSettingsAnOlderBuildWroteAreExportedAsTheAppReadsThem() throws {
        let name = "cloudstream-backup-legacy-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(AppEnvironment.scratchDefaults(name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("ask", forKey: "stallAction")
        defaults.set(SubtitleColor.yellow, forKey: "subtitleTextColor")
        defaults.set(5000, forKey: "nextEpisodeCountdown")
        defaults.set(true, forKey: "subtitleBold")
        let values = UserPreferences(defaults: defaults).backupValues()
        XCTAssertEqual(values["stallAction"], .string(StallAction.switchAutomatically.rawValue))
        XCTAssertEqual(values["subtitleTextColor"], .string(SubtitleColor.yellow))
        XCTAssertNil(values["nextEpisodeCountdown"], "a value no restore would take is left out")
        XCTAssertEqual(values["subtitleBold"], .bool(true))
        XCTAssertNoThrow(try BackupPreferencePolicy.validated(values))

        let otherName = "cloudstream-backup-legacy-restore-\(UUID().uuidString)"
        let otherDefaults = try XCTUnwrap(AppEnvironment.scratchDefaults(otherName))
        defer { otherDefaults.removePersistentDomain(forName: otherName) }
        let restored = UserPreferences(defaults: otherDefaults)
        try restored.applyBackupValues(values)
        XCTAssertEqual(restored.subtitleTextColor, SubtitleColor.yellow)
        XCTAssertEqual(restored.stallAction, .switchAutomatically)
        XCTAssertTrue(restored.subtitleBold)
    }

    // MARK: Repair before an export

    private func item(_ id: String, providerID: String? = nil, updated: TimeInterval = 100) -> BackupDocument.Item {
        BackupDocument.Item(id: id, title: id, posterURL: nil, bannerURL: nil, providerName: "P", providerURL: "https://p.invalid/\(id)",
                            mediaType: "TvSeries", watchTypeRaw: 0, isFavorite: false, lastEpisodeData: nil, lastSeason: nil,
                            lastEpisode: nil, progressSeconds: 0, totalDurationSeconds: 0,
                            lastUpdated: Date(timeIntervalSince1970: updated), createdAt: Date(timeIntervalSince1970: 50),
                            knownEpisodeCount: nil, userNote: nil, userRating: nil, providerID: providerID)
    }

    private func episodeRow(_ data: String, season: Int? = 1, episode: Int? = 1, updated: TimeInterval = 100) -> BackupDocument.Episode {
        .init(itemID: "t", episodeData: data, season: season, episode: episode, positionSeconds: 10, durationSeconds: 100,
              watched: false, updatedAt: Date(timeIntervalSince1970: updated))
    }

    func testAHealthyDocumentIsNotRepaired() {
        var backup = document()
        var title = item("t", providerID: "p-id")
        title.noteUpdatedAt = title.lastUpdated
        title.customPosterSourceURL = "https://example.com/a.jpg"
        backup.items = [title, item("legacy")]
        backup.episodes = [episodeRow("a", season: nil, episode: nil), episodeRow("b", season: 0)]
        backup.playback = [.init(itemID: "t", audioLanguage: nil, subtitleLanguage: nil, subtitlesOff: false, subtitleDelay: -3.5,
                                 speed: 1.5, introStart: 10, introEnd: nil)]
        backup.pages = [.init(id: "p", name: "Page", createdAt: Date(timeIntervalSince1970: 1), sortPosition: 1, entries: [])]
        let before = backup
        XCTAssertEqual(backup.repairForExport(), [])
        XCTAssertEqual(backup, before)
    }

    func testOddValuesAreRepairedSoTheLibraryIsStillSaved() throws {
        var backup = document()
        var odd = item("t")
        odd.lastSeason = -1
        odd.lastEpisode = -1
        odd.knownEpisodeCount = -3
        odd.progressSeconds = -.infinity
        odd.totalDurationSeconds = 1e100
        odd.sortPosition = .nan
        odd.noteUpdatedAt = Date(timeIntervalSince1970: 500)
        odd.ratingUpdatedAt = Date(timeIntervalSince1970: 1e100)
        odd.providerID = ""
        odd.identityVersion = LibraryIdentity.version
        odd.customPoster = "cloudstream-poster:../x"
        backup.items = [odd, item(""), item("twice", updated: 100), item("twice", updated: 200)]
        backup.episodes = [episodeRow("a", season: -1, episode: -1), episodeRow(""), episodeRow("b", updated: 100), episodeRow("b", updated: 300)]
        backup.playback = [.init(itemID: "t", audioLanguage: "ja", subtitleLanguage: nil, subtitlesOff: false, subtitleDelay: .nan,
                                 speed: 0, introStart: 30, introEnd: 5)]
        let long = String(repeating: "x", count: 59) + " "
        func entry(_ season: Int?, url: String = "u") -> BackupDocument.PageEntry {
            .init(itemID: "t", title: "T", posterURL: nil, bannerURL: nil, providerName: "P", providerID: nil, providerURL: url,
                  mediaType: "TvSeries", episodeData: "e", season: season, episode: -1, episodeName: nil, episodeThumbnailURL: nil,
                  audio: nil, addedAt: Date(timeIntervalSince1970: 5))
        }
        backup.pages = [.init(id: "1", name: long, createdAt: Date(timeIntervalSince1970: 1), sortPosition: 1, entries: [entry(-2), entry(1, url: "")]),
                        .init(id: "2", name: long.uppercased(), createdAt: Date(timeIntervalSince1970: 1), sortPosition: .nan, entries: [])]

        XCTAssertThrowsError(try backup.encoded())
        let changes = backup.repairForExport()
        XCTAssertTrue(changes.contains("page name: 2"), changes.joined(separator: ", "))
        XCTAssertTrue(changes.allSatisfy { !$0.contains("twice") }, "the log names no titles")
        let decoded = try BackupDocument.decode(try backup.encoded())

        XCTAssertEqual(decoded.items.map(\.id), ["t", "twice"])
        XCTAssertEqual(decoded.items[1].lastUpdated, Date(timeIntervalSince1970: 200), "the newest of two")
        let title = decoded.items[0]
        XCTAssertNil(title.lastSeason)
        XCTAssertNil(title.lastEpisode)
        XCTAssertEqual(title.knownEpisodeCount, 0)
        XCTAssertEqual(title.progressSeconds, 0)
        XCTAssertGreaterThan(title.totalDurationSeconds, 0)
        XCTAssertEqual(title.lastUpdated, Date(timeIntervalSince1970: 500), "no edit is newer than its title")
        XCTAssertNil(title.ratingUpdatedAt)
        XCTAssertNil(title.providerID)
        XCTAssertNil(title.customPoster)
        XCTAssertEqual(decoded.episodes.map(\.episodeData), ["a", "b"])
        XCTAssertNil(decoded.episodes[0].season)
        XCTAssertEqual(decoded.episodes[1].updatedAt, Date(timeIntervalSince1970: 300))
        XCTAssertEqual(decoded.playback[0].speed, 1)
        XCTAssertEqual(decoded.playback[0].audioLanguage, "ja")
        XCTAssertNil(decoded.playback[0].introStart)
        let pages = try XCTUnwrap(decoded.pages)
        XCTAssertEqual(pages.map(\.name), [String(repeating: "x", count: 59), String(repeating: "X", count: 58) + " 2"])
        XCTAssertEqual(pages[0].entries.map(\.season), [nil])
    }

    func testAPageNameIsItsOwnNormalisedForm() {
        let raw = String(repeating: "x", count: 59) + " and more"
        let name = LibraryPagePolicy.normalizedName(raw)
        XCTAssertEqual(name, String(repeating: "x", count: 59))
        XCTAssertEqual(name.flatMap(LibraryPagePolicy.normalizedName), name)
    }

    func testAFileThatWouldBeTooLargeLeavesOutTheLargestPosterCopies() throws {
        var backup = document()
        backup.items = [9_000, 30_000, 12_000].enumerated().map { index, bytes in
            var title = item("t\(index)")
            title.customPoster = "cloudstream-poster:" + UUID().uuidString
            title.customPosterUpdatedAt = Date(timeIntervalSince1970: 60)
            title.customPosterImage = Data(repeating: 7, count: bytes)
            return title
        }
        let whole = try backup.encodedWithin()
        XCTAssertEqual(whole.postersLeftOut, 0)

        let smaller = try backup.encodedWithin(whole.data.count - 1)
        XCTAssertEqual(smaller.postersLeftOut, 1)
        XCTAssertLessThan(smaller.data.count, whole.data.count)
        let decoded = try BackupDocument.decode(smaller.data)
        XCTAssertEqual(decoded.items.map { $0.customPosterImage?.count }, [9_000, nil, 12_000])
        XCTAssertNil(decoded.items[1].customPoster, "nothing is left to restore it from")
        XCTAssertNil(decoded.items[1].customPosterUpdatedAt)

        XCTAssertThrowsError(try backup.encoded(limit: 100)) {
            XCTAssertEqual($0 as? BackupDocument.ValidationError, .libraryTooLarge(100))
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

    /// Settings ▸ Library ▸ Suggest titles from my library: on until turned
    /// off, kept across launches, and carried by backups.
    @MainActor func testSuggestionsAreOnByDefaultPersistAndRestore() throws {
        let name = "cloudstream-suggestions-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(AppEnvironment.scratchDefaults(name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = UserPreferences(defaults: defaults)
        XCTAssertTrue(preferences.showSuggestions)
        preferences.showSuggestions = false
        XCTAssertFalse(UserPreferences(defaults: defaults).showSuggestions)
        let values = preferences.backupValues()
        XCTAssertEqual(values["showSuggestions"], .bool(false))
        preferences.showSuggestions = true
        try preferences.applyBackupValues(values)
        XCTAssertFalse(preferences.showSuggestions)
    }

    /// Settings ▸ Library ▸ Poster size: standard until the user changes it,
    /// kept across launches and backups, and never outside its range.
    @MainActor func testPosterSizeIsStandardByDefaultPersistsAndRestores() throws {
        let name = "cloudstream-poster-size-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(AppEnvironment.scratchDefaults(name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = UserPreferences(defaults: defaults)
        XCTAssertEqual(preferences.posterSize, 100)
        XCTAssertEqual(preferences.posterScale, 1)
        XCTAssertNil(preferences.backupValues()["posterSize"])

        preferences.posterSize = 140
        XCTAssertEqual(UserPreferences(defaults: defaults).posterSize, 140)
        XCTAssertEqual(preferences.posterScale, 1.4, accuracy: 0.0001)
        let values = preferences.backupValues()
        XCTAssertEqual(values["posterSize"], .int(140))

        let otherName = "cloudstream-poster-size-restore-\(UUID().uuidString)"
        let otherDefaults = try XCTUnwrap(AppEnvironment.scratchDefaults(otherName))
        defer { otherDefaults.removePersistentDomain(forName: otherName) }
        let restored = UserPreferences(defaults: otherDefaults)
        try restored.applyBackupValues(values)
        XCTAssertEqual(restored.posterSize, 140)
        for invalid in [BackupValue.int(0), .int(1000), .string("big")] {
            XCTAssertThrowsError(try restored.applyBackupValues(["posterSize": invalid]))
        }
        XCTAssertEqual(restored.posterSize, 140)

        // A damaged stored value must not leave cards invisible or enormous.
        otherDefaults.set(0, forKey: "posterSize")
        XCTAssertEqual(UserPreferences(defaults: otherDefaults).posterSize, 100)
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
        try preferences.applyBackupValues(["maxConcurrentDownloads": .double(3), "sourcePriority": .strings([" MirrorOne "]),
                                          "downloadDirectory": .string("/etc")])
        XCTAssertEqual(preferences.maxConcurrentDownloads, 3)
        XCTAssertEqual(preferences.sourcePriority, ["mirrorone"])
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
