import Foundation
import UserNotifications

/// New-episode checks for titles on the Watching list. Uses only the installed providers — no tracker API. Runs a small
/// batch at a time, sequentially and spaced out, so a large library never
/// hammers a provider; the daemon's details cache absorbs repeats.
@MainActor
final class EpisodeUpdateChecker {
    static let shared = EpisodeUpdateChecker()

    /// A title is re-checked at most this often.
    static let recheckInterval: TimeInterval = 6 * 60 * 60
    /// Titles per run and the pause between provider requests.
    static let batchSize = 12
    static let spacing: Duration = .seconds(3)
    /// First run after launch waits for the engine and the user's first clicks.
    static let launchDelay: Duration = .seconds(90)
    static let runInterval: Duration = .seconds(60 * 60)
    /// After a run that couldn't start or was cut off: asleep, offline, playing.
    static let retryInterval: Duration = .seconds(2 * 60)

    private let library: LibraryStore
    private let preferences: UserPreferences
    private let backoff: ProviderBackoff
    private let loadDetails: @MainActor (String, String) async throws -> DetailsDto
    private let authorization: @MainActor () -> UInt64?
    private let spacingDuration: Duration
    private let requestNotificationAuthorization: @MainActor () async -> Bool
    private let deliverNotification: @MainActor (UNNotificationRequest) async throws -> Void
    private var loop: Task<Void, Never>?
    private var run: Task<Void, Never>?
    var isRunning: Bool { run != nil }

    init(library: LibraryStore = .shared, preferences: UserPreferences = .shared,
         backoff: ProviderBackoff = .shared,
         spacing: Duration = EpisodeUpdateChecker.spacing,
         authorization: @escaping @MainActor () -> UInt64? = {
             AppLock.shared.isLocked ? nil : AppLock.shared.generation
         },
         loadDetails: @escaping @MainActor (String, String) async throws -> DetailsDto = {
             try await DaemonClient.shared.details(provider: $0, url: $1)
         },
         requestNotificationAuthorization: @escaping @MainActor () async -> Bool = {
             (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) == true
         },
         deliverNotification: @escaping @MainActor (UNNotificationRequest) async throws -> Void = {
             try await UNUserNotificationCenter.current().add($0)
         }) {
        self.library = library
        self.preferences = preferences
        self.backoff = backoff
        self.spacingDuration = spacing
        self.authorization = authorization
        self.loadDetails = loadDetails
        self.requestNotificationAuthorization = requestNotificationAuthorization
        self.deliverNotification = deliverNotification
    }

    func start(appState: AppState) {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            do { try await Task.sleep(for: Self.launchDelay) } catch { return }
            while !Task.isCancelled {
                let ran = await self?.runOnce(canCheck: { appState.mayUseExtensionsInBackground },
                                              engineGeneration: { appState.connection.generation },
                                              reportError: { appState.presentError($0) })
                do { try await Task.sleep(for: ran == false ? Self.retryInterval : Self.runInterval) } catch { return }
            }
        }
    }

    func cancelCurrentRun() { run?.cancel() }

    func stop() {
        loop?.cancel()
        loop = nil
        cancelCurrentRun()
    }

    /// One batch at the user's own word, also while a video plays.
    func runOnce(appState: AppState) async {
        await runOnce(canCheck: { appState.isEngineBootstrapped && ConnectivityMonitor.shared.isOnline },
                      engineGeneration: { appState.connection.generation },
                      reportError: { appState.presentError($0) })
    }

    /// The task belongs to the checker, including manual checks. Value snapshots
    /// and a captured store/lock/engine generation fence every suspension.
    /// - Returns: false when it couldn't start or was cut off; what was not
    ///   asked is still due then.
    @discardableResult
    func runOnce(canCheck: @escaping @MainActor () -> Bool, engineGeneration: @escaping @MainActor () -> UInt64,
                 reportError: @escaping @MainActor (String) -> Void) async -> Bool {
        guard preferences.checkForNewEpisodes else { return true }
        guard run == nil, canCheck(), let lockGeneration = authorization() else { return false }
        let owner: LibraryStore.ProfileOperationContext
        let due: [Candidate]
        do {
            owner = try library.captureProfileOperation()
            due = try library.titlesDueForEpisodeCheck(olderThan: Self.recheckInterval, limit: Self.batchSize)
                .map { Candidate(id: $0.id, title: $0.title, provider: $0.providerKey, url: $0.providerURL) }
        } catch { reportError("Couldn’t read the library: \(error.localizedDescription)"); return true }
        let engine = engineGeneration()
        let current = {
            !Task.isCancelled && self.library.owns(owner) && self.authorization() == lockGeneration
                && canCheck() && engineGeneration() == engine && self.preferences.checkForNewEpisodes
        }
        let task = Task { () -> Bool in
            var found: [(title: String, count: Int)] = []
            for (index, item) in due.enumerated() {
                guard current() else { return false }
                if self.backoff.isPaused(item.provider) {
                    // Its site stopped resolving: check the title again later, without asking now.
                    try? self.library.recordEpisodeCheckAttempt(itemID: item.id)
                    continue
                }
                if index > 0 {
                    do { try await Task.sleep(for: self.spacingDuration) } catch { return false }
                    guard current() else { return false }
                }
                let details: DetailsDto
                do { details = try await self.loadDetails(item.provider, item.url) }
                catch {
                    guard current() else { return false }
                    self.backoff.recordFailure(item.provider, error: error)
                    try? self.library.recordEpisodeCheckAttempt(itemID: item.id)
                    continue
                }
                guard current() else { return false }
                self.backoff.recordSuccess(item.provider)
                do {
                    // A returned provider payload cannot redirect the check to
                    // a different title. Resolve only the captured durable row.
                    let added = try self.library.recordEpisodeCheck(details: details, itemID: item.id)
                    if added > 0 { found.append((item.title, added)) }
                } catch { reportError("Couldn’t save the episode check: \(error.localizedDescription)") }
            }
            guard current() else { return false }
            guard !found.isEmpty else { return true }
            DaemonLog.client("episodes.new_found", fields: ["titles": String(found.count)])
            if self.preferences.notifyNewEpisodes { await self.notify(found, isCurrent: current) }
            return true
        }
        run = task
        let ran = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        run = nil
        return ran
    }

    private struct Candidate {
        let id: String
        let title: String
        let provider: String
        let url: String
    }

    private func notify(_ found: [(title: String, count: Int)], isCurrent: () -> Bool) async {
        let content = UNMutableNotificationContent()
        if found.count == 1, let only = found.first {
            content.title = only.title
            content.body = only.count == 1 ? "A new episode is available." : "\(only.count) new episodes are available."
        } else {
            content.title = "New episodes"
            content.body = found.prefix(3).map { "\($0.title) (+\($0.count))" }.joined(separator: ", ")
                + (found.count > 3 ? " and \(found.count - 3) more" : "")
        }
        content.sound = .default
        let request = UNNotificationRequest(identifier: "new-episodes-\(UUID().uuidString)", content: content, trigger: nil)
        guard await requestNotificationAuthorization(), isCurrent(), preferences.notifyNewEpisodes else { return }
        do {
            try await deliverNotification(request)
            if !isCurrent() {
                let center = UNUserNotificationCenter.current()
                center.removePendingNotificationRequests(withIdentifiers: [request.identifier])
                center.removeDeliveredNotifications(withIdentifiers: [request.identifier])
            }
        } catch {
            if isCurrent() { DaemonLog.client("episodes.notification_failed") }
        }
    }
}

/// Background provider requests (the episode checker and the release-year
/// hydrator) leave a provider alone once its site's address stops resolving:
/// for 1 hour after a DNS failure, then 6 hours, then 24 hours. Any
/// answer from the provider resets it. The user's own requests are never held
/// back. Kept for this launch only.
@MainActor
final class ProviderBackoff {
    static let shared = ProviderBackoff()
    static let schedule: [TimeInterval] = [60 * 60, 6 * 60 * 60, 24 * 60 * 60]

    private struct Entry {
        var failures: Int
        var until: Date
    }

    private var entries: [String: Entry] = [:]
    private let now: @MainActor () -> Date

    init(now: @escaping @MainActor () -> Date = { Date() }) {
        self.now = now
    }

    func isPaused(_ provider: String) -> Bool {
        guard let entry = entries[provider] else { return false }
        return entry.until > now()
    }

    func recordSuccess(_ provider: String) {
        entries[provider] = nil
    }

    /// Only a DNS failure pauses the provider; other errors leave it as it was.
    func recordFailure(_ provider: String, error: Error) {
        guard Self.isDNSFailure(error) else { return }
        let failures = (entries[provider]?.failures ?? 0) + 1
        let delay = Self.schedule[min(failures, Self.schedule.count) - 1]
        entries[provider] = Entry(failures: failures, until: now().addingTimeInterval(delay))
        DaemonLog.client("provider.background_paused", fields: ["hours": String(Int(delay / 3600))])
    }

    static func isDNSFailure(_ error: Error) -> Bool {
        (error as? DaemonClient.DaemonError)?.code == "dns_failure"
    }
}
