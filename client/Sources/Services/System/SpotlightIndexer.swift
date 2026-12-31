import CoreSpotlight
import Foundation
import UniformTypeIdentifiers

@MainActor
protocol SpotlightIndexClient {
    func removeLibrary() async throws
    func remove(_ ids: [String]) async throws
    func index(_ items: [CSSearchableItem]) async throws
}

@MainActor
private struct SystemSpotlightIndex: SpotlightIndexClient {
    func removeLibrary() async throws {
        try await CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [SpotlightIndexer.domain])
    }
    func remove(_ ids: [String]) async throws {
        try await CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: ids)
    }
    func index(_ items: [CSSearchableItem]) async throws {
        try await CSSearchableIndex.default().indexSearchableItems(items)
    }
}

/// One ordered writer for the active profile's Spotlight domain. Cancellation
/// cannot undo an OS index call, so newer removal waits behind in-flight writes.
///
/// After the first pass only the titles that changed are sent: rebuilding the
/// whole domain after every favorite or status change kept Spotlight busy
/// with a large library each time.
@MainActor
@Observable
final class SpotlightIndexer {
    static let shared = SpotlightIndexer()
    static let domain = "com.lagradost.cloudstream.library"
    static let debounce: Duration = .seconds(5)

    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private let preferences: UserPreferences
    @ObservationIgnored private let client: any SpotlightIndexClient
    @ObservationIgnored private let available: Bool
    @ObservationIgnored private let debounceDuration: Duration
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var writer: Task<Void, Never>?
    @ObservationIgnored private var desired: Work?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var lastIndexedKey: Key?
    /// What the domain holds, as each title's ID and the hash of its entry;
    /// nil while that is unknown (first pass, a failed or overtaken one),
    /// when the domain is rebuilt.
    @ObservationIgnored private var indexed: (owner: LibraryStore.ProfileOperationContext, entries: [String: Int])?
    /// The domain was emptied and nothing was written to it since.
    @ObservationIgnored private var isKnownEmpty = false
    private(set) var lastFailure: String?

    private struct Key: Equatable {
        let owner: LibraryStore.ProfileOperationContext
        let version: UInt64
    }
    private struct Snapshot {
        let key: Key
        let entries: [Entry]
    }

    /// What Spotlight is told about a title.
    struct Entry: Hashable {
        let id: String
        let title: String
        let mediaType: String
        let providerName: String
        let watchTypeRaw: Int

        init(_ title: SavedTitle) {
            id = title.id
            self.title = title.title
            mediaType = title.mediaType
            providerName = title.providerName
            watchTypeRaw = title.watchTypeRaw
        }
    }
    private struct Work {
        let generation: UInt64
        /// nil means remove the domain; snapshots contain no SwiftData objects.
        let snapshot: Snapshot?
        let clearFailureOnSuccess: Bool
    }

    init(library: LibraryStore = .shared, preferences: UserPreferences = .shared,
         client: (any SpotlightIndexClient)? = nil, debounce: Duration = SpotlightIndexer.debounce) {
        self.library = library
        self.preferences = preferences
        self.client = client ?? SystemSpotlightIndex()
        self.available = client != nil || !AppEnvironment.isIsolated()
        self.debounceDuration = debounce
        preferences.spotlightPreferenceChanged = { [weak self] in self?.invalidateAndSchedule() }
    }

    deinit { pending?.cancel() }

    /// Indexing stops, and the domain is removed, whenever a lock applies: the
    /// global app lock as well as a locked profile.
    private var indexingAllowed: Bool {
        preferences.indexInSpotlight && !preferences.requireUnlock && !ProfileStore.shared.active.requiresUnlock
    }

    func scheduleReindex() {
        guard available else { return }
        guard indexingAllowed else {
            pending?.cancel()
            // Not with every change of the library: it is empty already.
            if isKnownEmpty, desired == nil, writer == nil, lastFailure == nil { return }
            Task { await removeAll() }
            return
        }
        let owner: LibraryStore.ProfileOperationContext
        do { owner = try library.captureProfileOperation() }
        catch {
            _ = submit(nil, clearFailureOnSuccess: false)
            recordFailure(error)
            return
        }
        pending?.cancel()
        let delay = debounceDuration
        pending = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled, self.library.owns(owner), self.indexingAllowed else { return }
            await self.reindex()
        }
    }

    /// Called synchronously when the selected profile or preference changes,
    /// invalidating old work before the debounced replacement is requested.
    func invalidateAndSchedule() {
        guard available else { return }
        pending?.cancel()
        lastIndexedKey = nil
        _ = submit(nil)
        if indexingAllowed { scheduleReindex() }
        else { Task { await removeAll() } }
    }

    func reindex() async {
        guard available else { return }
        guard indexingAllowed else { await removeAll(); return }
        do {
            let key = Key(owner: try library.captureProfileOperation(), version: library.version)
            guard lastIndexedKey != key || lastFailure != nil else { return }
            await submit(Snapshot(key: key, entries: Self.entries(for: try library.titles()))).value
        } catch {
            let cleanup = submit(nil, clearFailureOnSuccess: false)
            recordFailure(error)
            await cleanup.value
        }
    }

    func removeAll() async {
        guard available else { return }
        pending?.cancel()
        lastIndexedKey = nil
        await submit(nil).value
    }

    func retry() async {
        if indexingAllowed { await reindex() }
        else { await removeAll() }
    }

    /// Only the newest queued state is retained; an already executing OS call
    /// must finish before its replacement can delete/index the domain.
    private func submit(_ snapshot: Snapshot?, clearFailureOnSuccess: Bool = true) -> Task<Void, Never> {
        generation &+= 1
        desired = Work(generation: generation, snapshot: snapshot, clearFailureOnSuccess: clearFailureOnSuccess)
        if let writer { return writer }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.drain()
        }
        writer = task
        return task
    }

    private func isCurrent(_ work: Work) -> Bool {
        guard work.generation == generation else { return false }
        guard let snapshot = work.snapshot else { return true }
        return preferences.indexInSpotlight && library.owns(snapshot.key.owner)
    }

    /// Whether a pass should go on: not once another library is shown or the
    /// titles are to be removed. A newer version of the same library waits
    /// for this pass, and then only needs what differs from it.
    private func isWanted(_ work: Work) -> Bool {
        guard let owner = work.snapshot?.key.owner, preferences.indexInSpotlight, library.owns(owner) else { return false }
        return work.generation == generation || desired?.snapshot?.key.owner == owner
    }

    private func drain() async {
        while let work = desired {
            desired = nil
            do {
                lastIndexedKey = nil
                guard let snapshot = work.snapshot else {
                    indexed = nil
                    try await client.removeLibrary()
                    isKnownEmpty = true
                    if isCurrent(work), work.clearFailureOnSuccess { lastFailure = nil }
                    continue
                }
                isKnownEmpty = false
                let owner = snapshot.key.owner
                let known = indexed.flatMap { $0.owner == owner ? $0.entries : nil }
                indexed = nil
                let hashes = Dictionary(snapshot.entries.map { ($0.id, $0.hashValue) }, uniquingKeysWith: { first, _ in first })
                let entries = known.map { known in snapshot.entries.filter { known[$0.id] != hashes[$0.id] } } ?? snapshot.entries
                if let known {
                    let gone = known.keys.filter { hashes[$0] == nil }
                    if !gone.isEmpty { try await client.remove(gone) }
                } else {
                    try await client.removeLibrary()
                }
                guard isWanted(work) else {
                    if known != nil { clearUnlessReplaced() }
                    continue
                }
                var isOvertaken = false
                for start in stride(from: 0, to: entries.count, by: Self.batchSize) {
                    try await client.index(Self.searchableItems(for: entries[start..<min(start + Self.batchSize, entries.count)]))
                    guard isWanted(work) else {
                        isOvertaken = true
                        break
                    }
                }
                guard !isOvertaken else {
                    // Direct store changes also need cleanup even if their
                    // caller did not explicitly submit a replacement.
                    clearUnlessReplaced()
                    continue
                }
                indexed = (owner, hashes)
                guard isCurrent(work) else { continue }
                lastIndexedKey = snapshot.key
                if work.clearFailureOnSuccess { lastFailure = nil }
            } catch {
                if isCurrent(work) { recordFailure(error) }
                // A failed OS index call may have inserted a partial batch.
                if work.snapshot != nil, !isCurrent(work), desired == nil {
                    desired = Work(generation: generation, snapshot: nil, clearFailureOnSuccess: false)
                }
            }
        }
        writer = nil
    }

    /// The domain holds titles of a library that is no longer the one shown,
    /// and nothing newer waits to replace them.
    private func clearUnlessReplaced() {
        guard desired == nil else { return }
        desired = Work(generation: generation, snapshot: nil, clearFailureOnSuccess: false)
    }

    private func recordFailure(_ error: Error) {
        lastIndexedKey = nil
        lastFailure = error.localizedDescription
        DaemonLog.client("spotlight.index_failed", fields: ["error": error.localizedDescription])
    }

    /// Titles per index call: their items are built on the main thread, a
    /// few at a time.
    static let batchSize = 200

    /// Every title in the library, favorite or in progress, once.
    static func entries(for titles: [SavedTitle]) -> [Entry] {
        titles.filter { $0.mediaType != "Download" && ($0.isListed || $0.isInProgress) }.map(Entry.init)
    }

    static func searchableItems(for entries: some Sequence<Entry>) -> [CSSearchableItem] {
        entries.map { entry in
            let attributes = CSSearchableItemAttributeSet(contentType: .movie)
            attributes.title = entry.title
            attributes.displayName = entry.title
            var parts = [MediaTypeDisplay.name(for: entry.mediaType), entry.providerName]
            if let status = WatchType(rawValue: entry.watchTypeRaw)?.label { parts.insert(status, at: 0) }
            attributes.contentDescription = parts.joined(separator: " · ")
            attributes.keywords = [entry.providerName, MediaTypeDisplay.name(for: entry.mediaType), "CloudStream"]
            return CSSearchableItem(uniqueIdentifier: entry.id, domainIdentifier: domain, attributeSet: attributes)
        }
    }
}
