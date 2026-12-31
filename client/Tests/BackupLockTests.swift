import XCTest
@testable import CloudStream

@MainActor
final class BackupLockTests: XCTestCase {
    func testLockedBackupEntryPointsRejectBeforeReadingOrWriting() async throws {
        let preferences = UserPreferences.shared
        let wasRequired = preferences.requireUnlock
        let oldAuthenticator = AppLock.shared.authenticator
        // Set before the lock: the lock screen asks by itself as soon as it shows,
        // and the system's prompt would stay open and keep the app locked.
        AppLock.shared.authenticator = { _ in .success(()) }
        addTeardownBlock { @MainActor in
            while AppLock.shared.isLocked {
                await AppLock.shared.unlock()
                await Task.yield() // the lock screen may be unlocking already
            }
            AppLock.shared.authenticator = oldAuthenticator
            preferences.requireUnlock = wasRequired
        }
        preferences.requireUnlock = true
        AppLock.shared.lockIfEnabled(reason: "test")
        let service = BackupService()
        let url = try XCTUnwrap(AppEnvironment.directory("locked-backup"))
            .appendingPathComponent("does-not-exist.json")
        let document = BackupDocument(createdAt: Date(), appVersion: "test", items: [], episodes: [],
            playback: [], preferences: [:], repositories: [], disabledProviders: [])
        let pending = BackupService.Pending(source: .mac(document),
            snapshot: .init(items: [], episodes: [], playback: []), document: document)
        XCTAssertThrowsError(try service.makeDocument(appState: nil)) {
            XCTAssertEqual($0 as? BackupService.RestoreError, .locked)
        }
        XCTAssertThrowsError(try service.read(url)) {
            XCTAssertEqual($0 as? BackupService.RestoreError, .locked)
        }
        XCTAssertThrowsError(try service.write(document, to: url)) {
            XCTAssertEqual($0 as? BackupService.RestoreError, .locked)
        }
        do {
            _ = try await service.restore(pending, mode: .replace, includePreferences: true, appState: nil)
            XCTFail("Locked restore must fail")
        } catch {
            XCTAssertEqual(error as? BackupService.RestoreError, .locked)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: Idle time-out in the background

    /// A lock of its own with the wanted settings; the shared ones come back afterwards.
    private func idleLock(required: Bool = true, minutes: Int = 15) throws -> AppLock {
        let preferences = UserPreferences.shared
        let wasRequired = preferences.requireUnlock
        let wasMinutes = preferences.lockAfterMinutes
        addTeardownBlock { @MainActor in
            preferences.requireUnlock = wasRequired
            preferences.lockAfterMinutes = wasMinutes
        }
        try XCTSkipIf(ProfileStore.shared.active.requiresUnlock)
        preferences.requireUnlock = required
        preferences.lockAfterMinutes = minutes
        let lock = AppLock()
        lock.isPlaybackActive = { false }
        return lock
    }

    func testTheIdleTimeoutLocksInTheBackground() throws {
        let lock = try idleLock()
        let left = Date()
        lock.beginAway(at: left)
        XCTAssertFalse(lock.idleTick(now: left.addingTimeInterval(14 * 60)))
        XCTAssertFalse(lock.isLocked)
        XCTAssertTrue(lock.idleTick(now: left.addingTimeInterval(15 * 60)))
        XCTAssertTrue(lock.isLocked, "nobody has to bring the app back for it to lock")
    }

    func testAPlayingVideoHoldsTheIdleTimeoutBack() throws {
        let lock = try idleLock()
        let isPlaying = Flag(true)
        lock.isPlaybackActive = { isPlaying.value }
        let left = Date()
        lock.beginAway(at: left)
        for minute in 1...60 {
            XCTAssertFalse(lock.idleTick(now: left.addingTimeInterval(Double(minute * 60))))
        }
        isPlaying.value = false
        XCTAssertFalse(lock.idleTick(now: left.addingTimeInterval(74 * 60)))
        XCTAssertFalse(lock.isLocked, "the time-out starts again when playback stops")
        XCTAssertTrue(lock.idleTick(now: left.addingTimeInterval(75 * 60)))
        XCTAssertTrue(lock.isLocked)
    }

    func testAPlayerWithoutAVideoDoesNotHoldTheLockOff() throws {
        let player = AppState.shared.player
        try XCTSkipIf(player.session != nil)
        defer { player.setPlaying(false) }
        player.setPlaying(true) // Space on an error card with nothing open behind it
        XCTAssertFalse(AppLock().isPlaybackActive())
    }

    func testNoIdleLockWhenTheLockIsOffOrTheTimeoutIsNever() throws {
        for (required, minutes) in [(false, 15), (true, 0)] {
            let lock = try idleLock(required: required, minutes: minutes)
            let left = Date()
            lock.beginAway(at: left)
            XCTAssertTrue(lock.idleTick(now: left.addingTimeInterval(600 * 60)))
            XCTAssertFalse(lock.isLocked)
        }
    }

    // MARK: Profiles

    func testDeletingALockedProfileAsksFirst() async throws {
        let lock = try idleLock(required: false)
        let store = ProfileStore.shared
        let locked = try store.add(name: "Locked", symbol: ViewerProfile.symbols[1], requiresUnlock: true)
        let open = try store.add(name: "Open", symbol: ViewerProfile.symbols[2])
        addTeardownBlock { @MainActor in
            for profile in [locked, open] where store.profiles.contains(where: { $0.id == profile.id }) { try? store.delete(profile) }
        }
        let asked = Flag(false)
        lock.authenticator = { _ in
            asked.value = true
            return .failure(CancellationError())
        }
        let refused = try await lock.deleteProfile(locked)
        XCTAssertFalse(refused)
        XCTAssertTrue(asked.value)
        XCTAssertTrue(store.profiles.contains { $0.id == locked.id })

        asked.value = false
        let openDeleted = try await lock.deleteProfile(open)
        XCTAssertTrue(openDeleted)
        XCTAssertFalse(asked.value, "an open profile needs no authentication")

        lock.authenticator = { _ in .success(()) }
        let deleted = try await lock.deleteProfile(locked)
        XCTAssertTrue(deleted)
        XCTAssertFalse(store.profiles.contains { $0.id == locked.id })
    }

    func testNoProfileIsDeletedWhileLocked() async throws {
        let lock = try idleLock()
        let store = ProfileStore.shared
        let open = try store.add(name: "Open", symbol: ViewerProfile.symbols[2])
        addTeardownBlock { @MainActor in try? store.delete(open) }
        lock.lockIfEnabled(reason: "test")
        let deleted = try await lock.deleteProfile(open)
        XCTAssertFalse(deleted)
        XCTAssertTrue(store.profiles.contains { $0.id == open.id })
    }

    func testSwitchingProfilesEndsWaitingAuthority() async throws {
        let lock = try idleLock(required: false)
        let before = lock.generation
        // Opening the open profile again takes the same path without moving the shared stores.
        let switched = await lock.switchProfile(to: ProfileStore.shared.active)
        XCTAssertTrue(switched)
        XCTAssertNotEqual(lock.generation, before, "whatever waited for an answer has lost its authority")
    }

    @MainActor
    private final class Flag {
        var value: Bool
        init(_ value: Bool) { self.value = value }
    }
}
