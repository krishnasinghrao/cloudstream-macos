import AppKit
import CryptoKit
import SwiftUI
import Synchronization

// MARK: - Cached Remote Poster Image

/// How large an image is decoded. Cards and rows show artwork a few hundred
/// points wide; decoding a 2000×3000 poster in full for them costs ~24 MB
/// each, evicts its neighbours from the memory cache and makes every
/// scrolled frame resample a huge bitmap.
enum ArtworkRendition: Hashable, Sendable, CaseIterable {
    /// Cards, shelves, rows: sharp up to ~320 pt on a 2× display.
    case thumbnail
    /// Cards the user made bigger than the standard size: as sharp at the
    /// largest poster size as `thumbnail` is at the standard one.
    case large
    /// Hero backdrops and anything shown near window size.
    case full

    var maxDimension: Int {
        switch self {
        case .thumbnail: return 640
        case .large: return 1024
        case .full: return BoundedImageDecoder.maxRenditionDimension
        }
    }

    /// What a card shows at the user's poster size.
    static func card(scale: CGFloat) -> Self { scale > 1 ? .large : .thumbnail }
}

struct PosterImage: View {
    let url: String?
    var alignment: Alignment = .center
    var placeholderIcon: String? = "film"
    /// What shows until the picture is there.
    var surface: Color = .cardSurface
    /// Referer/cookie headers some hosts require (provider `posterHeaders`).
    var headers: [String: String]? = nil
    var rendition: ArtworkRendition = .thumbnail
    var contentMode: ContentMode = .fill
    /// The artwork the page is about: loads ahead of cards (`ImageCache`).
    var urgent = false
    @State private var loader = ArtworkLoader()

    var body: some View {
        let request = ArtworkRequest(url: url, headers: headers, rendition: rendition)
        ArtworkSurface(asset: loader.phase(for: request).asset, contentMode: contentMode,
                       alignment: alignment, placeholderIcon: placeholderIcon, surface: surface)
            .loadsArtwork(request, with: loader, urgent: urgent)
    }
}

// MARK: - Image Cache

/// Thread-safe NSCache box. NSCache is documented thread-safe but not
/// marked `Sendable`, so strict concurrency needs this wrapper to move
/// decoded images across task boundaries.
final class ImageMemoryBox: @unchecked Sendable {
    let cache = NSCache<NSString, NSImage>()
    /// NSCache treats its cost limit as a hint and may hold far more. The
    /// budget is kept here: entries in insertion order with their cost, the
    /// oldest removed as soon as the total passes the limit. An entry NSCache
    /// dropped by itself is only counted a little longer than it lived.
    private let entries = Mutex<(order: [(key: String, cost: Int)], total: Int)>(([], 0))

    func object(forKey key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    func set(_ image: NSImage, forKey key: String) {
        let cost = Self.decodedCost(of: image)
        cache.setObject(image, forKey: key as NSString, cost: cost)
        let limit = cache.totalCostLimit
        let evicted: [String] = entries.withLock { state in
            if let index = state.order.firstIndex(where: { $0.key == key }) {
                state.total -= state.order.remove(at: index).cost
            }
            state.order.append((key, cost))
            state.total += cost
            var removed: [String] = []
            while limit > 0, state.total > limit, state.order.count > 1 {
                let oldest = state.order.removeFirst()
                state.total -= oldest.cost
                removed.append(oldest.key)
            }
            return removed
        }
        for key in evicted { cache.removeObject(forKey: key as NSString) }
    }

    /// Approximate decoded size (RGBA bytes) — what the image costs in RAM.
    static func decodedCost(of image: NSImage) -> Int {
        // A decoded image wraps one CGImage; count its pixels. The
        // representation of an `NSImage(cgImage:size:)` reports pixels at the
        // screen's backing scale (twice each side on Retina), which counted
        // every poster four times over.
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return cgImage.width * cgImage.height * 4
        }
        let pixels = image.representations.map { $0.pixelsWide * $0.pixelsHigh }.max() ?? 0
        let fallback = Int(image.size.width * image.size.height)
        return max(pixels, fallback) * 4
    }

    func removeAll() {
        cache.removeAllObjects()
        entries.withLock { $0 = ([], 0) }
    }

    /// Decoded bytes currently counted against the budget.
    var totalCost: Int { entries.withLock { $0.total } }

    /// Drops the oldest entries until at most `budget` bytes remain.
    func trim(to budget: Int) {
        let evicted: [String] = entries.withLock { state in
            var removed: [String] = []
            while state.total > budget, !state.order.isEmpty {
                let oldest = state.order.removeFirst()
                state.total -= oldest.cost
                removed.append(oldest.key)
            }
            return removed
        }
        for key in evicted { cache.removeObject(forKey: key as NSString) }
    }
}

/// Disk + memory poster cache. Decoding and disk I/O happen off the main
/// actor; only the in-flight bookkeeping is main-actor state.
@MainActor
final class ImageCache {
    static let shared = ImageCache(maxDiskBytes: UserPreferences.shared.artworkCacheLimitBytes)

    let memory = ImageMemoryBox()
    private final class GeometryBox: NSObject {
        let value: ArtworkGeometry
        init(_ value: ArtworkGeometry) { self.value = value }
    }
    private let geometries = NSCache<NSString, GeometryBox>()
    private let disk: URL
    private let layoutMetadata: ArtworkMetadataStore
    private var persistedGeometry: [String: ArtworkMetadataStore.Record] = [:]
    private var restoreGeometry: Task<[String: ArtworkMetadataStore.Record], Never>?
    private var geometrySave: Task<Void, Never>?
    /// A picture on its way and the callers waiting for it.
    @MainActor
    private final class Load {
        /// Its turn has come: it is finished even if nobody waits any more,
        /// since its bytes are nearly there.
        nonisolated let hasBegun = Mutex(false)
        var task: Task<NSImage?, Never>?
        var waiters = 0
    }
    private var inFlight: [String: Load] = [:]
    /// Addresses that just failed, by `cacheKey`. A host that never answers
    /// would otherwise hold a turn for its whole time limit each time one of
    /// its cards comes into view.
    private var failures: [String: ContinuousClock.Instant] = [:]
    nonisolated static let failureMemory: Duration = .seconds(180)
    nonisolated static let maxRememberedFailures = 500
    private var memoryPressure: (any DispatchSourceMemoryPressure)?

    /// Decoded pixels kept while the app is in use; in the background half of
    /// it, because thumbnails on disk make the rest cheap to bring back.
    ///
    /// Core Animation keeps a second copy of every picture it has drawn for
    /// as long as the picture is kept, so the app grows by twice this budget:
    /// 256 MB of posters took 520 MB. A Mac with 8 GB gets half, still more
    /// cards than its screen shows at once.
    nonisolated static func memoryBudget(physicalMemory: UInt64) -> Int {
        (physicalMemory < 12 << 30 ? 128 : 256) * 1024 * 1024
    }
    /// Kept when macOS reports memory pressure.
    nonisolated static let pressureMemoryBudget = 48 * 1024 * 1024

    /// Default disk cache ceiling.
    nonisolated static let defaultMaxDiskBytes: Int64 = UserPreferences.defaultArtworkCacheLimitBytes
    /// Disk cache ceiling, enforced least-recently-used first on launch and while running.
    private(set) var maxDiskBytes: Int64
    /// The limits Settings ▸ Storage offers.
    nonisolated static let diskLimitOptions: [Int64] = UserPreferences.artworkCacheLimitOptions
    /// Bytes written between runtime prunes; keeps directory scans rare.
    nonisolated static let pruneIntervalBytes: Int64 = 20_000_000

    /// Network loads beyond this wait their turn; memory hits are not limited.
    /// A load keeps its turn until its image is decoded, so no more than
    /// this many response bodies are ever held. A poster is mostly waiting
    /// for its host, so a row of cards loads together.
    nonisolated static let maxConcurrentLoads = 12
    /// The newest goes first: it is what the user has scrolled to.
    nonisolated private static let loads = AsyncLimiter(limit: maxConcurrentLoads, newestFirst: true)
    /// The page's own hero artwork and title logo load in a lane of their
    /// own: on a show's page they used to queue behind every cast photo and
    /// episode thumbnail, so the logo often missed its moment and the title
    /// showed as text.
    nonisolated static let maxConcurrentUrgentLoads = 2
    nonisolated private static let urgentLoads = AsyncLimiter(limit: maxConcurrentUrgentLoads)
    /// Disk-cache reads get their own turns: a cached poster must not wait
    /// behind slow network loads. Most are small thumbnail files.
    nonisolated static let maxConcurrentDiskLoads = 12
    nonisolated private static let diskLoads = AsyncLimiter(limit: maxConcurrentDiskLoads)
    /// Extension of a card-sized copy stored beside its original.
    nonisolated private static let thumbnailExtension = "thumb"
    /// Artwork loaded ahead of being shown (`prefetch`) takes at most this
    /// many of the network turns, so cards already on screen keep the rest.
    nonisolated static let maxConcurrentPrefetches = 2
    nonisolated private static let prefetches = AsyncLimiter(limit: maxConcurrentPrefetches)
    /// How many cards of a shelf are loaded ahead: more than a wide window
    /// shows, so the next ones are ready as it scrolls.
    nonisolated static let shelfPrefetchCount = 12
    /// Source pixels being decoded at once, network and disk together. A
    /// decode can need four bytes per source pixel before it is downsampled,
    /// so this is what bounds decode memory when many large images arrive:
    /// about 96 MB, i.e. a dozen 1080p backdrops or two 12-megapixel ones.
    /// A larger image (up to the source limit) is decoded alone.
    nonisolated static let maxConcurrentDecodePixels = 24_000_000
    nonisolated private static let decodes = AsyncLimiter(limit: maxConcurrentDecodePixels)
    /// nil: through the engine's proxy (`ArtworkEgress`).
    nonisolated private let session: URLSession?
    nonisolated private let maxResponseBytes: Int

    nonisolated private static let bytesSincePrune = Mutex<Int64>(0)

    /// Settings ▸ Storage: a new limit applies at once.
    func setMaxDiskBytes(_ limit: Int64) async {
        guard limit > 0, limit != maxDiskBytes else { return }
        maxDiskBytes = limit
        let dir = disk
        await Task.detached(priority: .utility) { Self.pruneDisk(at: dir, limit: limit) }.value
    }

    /// - Parameter directory: tests pass a private cache directory.
    init(directory: URL? = nil, session: URLSession? = nil, maxResponseBytes: Int = BoundedHTTPResource.imageBytes,
         maxDiskBytes: Int64 = ImageCache.defaultMaxDiskBytes,
         memoryBudget: Int = ImageCache.memoryBudget(physicalMemory: ProcessInfo.processInfo.physicalMemory)) {
        self.session = session
        self.maxResponseBytes = maxResponseBytes
        self.maxDiskBytes = maxDiskBytes
        geometries.countLimit = 2000
        memory.cache.countLimit = 600
        // By size, not number: large backdrops cost far more than posters.
        memory.cache.totalCostLimit = memoryBudget
        // While the app is in the background, keep what the screens in use
        // need; under memory pressure keep only the idle budget's share. The
        // disk thumbnails bring scrolled-away artwork back quickly.
        let box = memory
        _ = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: nil) { _ in
            box.trim(to: memoryBudget / 2)
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        disk = directory ?? AppEnvironment.directory("Images") ?? caches.appendingPathComponent("CloudStreamMac/images", isDirectory: true)
        try? FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        let store = ArtworkMetadataStore(directory: disk)
        layoutMetadata = store
        restoreGeometry = Task.detached(priority: .utility) { store.read() }
        let dir = disk
        Task.detached(priority: .utility) {
            Self.pruneDisk(at: dir, limit: maxDiskBytes)
        }
        memoryPressure = Self.watchMemoryPressure { [weak self] in self?.trimForMemoryPressure() }
        // Merged as soon as it is read; artwork requests do not wait for it.
        Task { [weak self] in await self?.prepareGeometryIndex() }
    }

    /// Called when macOS reports memory pressure: artwork then counts
    /// against the idle budget.
    nonisolated func trimForMemoryPressure() {
        memory.trim(to: Self.pressureMemoryBudget)
    }

    nonisolated private static func watchMemoryPressure(_ onPressure: @escaping @Sendable () -> Void) -> any DispatchSourceMemoryPressure {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { onPressure() }
        source.resume()
        return source
    }

    /// Memory identity: one entry per rendition of a file. On disk the
    /// original serves `.full` and `.large`; standard cards read a small
    /// thumbnail file beside it.
    nonisolated static func memoryKey(for urlString: String, headers: [String: String]?, rendition: ArtworkRendition) -> String {
        let key = cacheKey(for: urlString, headers: headers)
        return rendition == .full ? key : key + "\n@\(rendition.maxDimension)"
    }

    /// Cache identity: the URL plus the request headers that select what the
    /// host returns, so one credential's artwork is never served for another.
    nonisolated static func cacheKey(for urlString: String, headers: [String: String]?) -> String {
        let scoped = sanitizedHeaders(headers)
        guard !scoped.isEmpty else { return urlString }
        let fields = scoped.map { "\($0.key.lowercased()):\($0.value)" }.sorted().joined(separator: "\n")
        let digest = SHA256.hash(data: Data(fields.utf8)).hexString
        return urlString + "\n" + digest
    }

    private func diskURL(for key: String) -> URL {
        let hash = SHA256.hash(data: Data(key.utf8))
        let hexString = hash.hexString
        return disk.appendingPathComponent("\(hexString).img")
    }

    /// Fast synchronous memory-only cache hit. Zero latency, zero flicker.
    func synchronousMemoryImage(for urlString: String, headers: [String: String]? = nil,
                                rendition: ArtworkRendition = .full) -> NSImage? {
        memory.object(forKey: Self.memoryKey(for: urlString, headers: headers, rendition: rendition))
    }

    /// The same artwork decoded at another size, for the moment until the
    /// requested one is ready: changing the poster size keeps every card's
    /// picture instead of flashing placeholders.
    func standIn(for request: ArtworkRequest) -> ArtworkAsset? {
        for rendition in ArtworkRendition.allCases where rendition != request.rendition {
            if let image = synchronousMemoryImage(for: request.url, headers: request.headers, rendition: rendition),
               let asset = ArtworkAsset(image: image) { return asset }
        }
        return nil
    }

    /// Lightweight layout metadata survives bitmap eviction. No disk reads,
    /// extra image requests, or global observation invalidations during layout.
    ///
    /// Shape does not depend on rendition, so a bitmap of either rendition
    /// answers: the details hero asks with `.full` while the card the user
    /// just clicked holds `.thumbnail`, and must not lay out as a portrait
    /// banner for a frame before snapping to landscape.
    func geometry(for request: ArtworkRequest) -> ArtworkGeometry? {
        for rendition in [request.rendition] + ArtworkRendition.allCases.filter({ $0 != request.rendition }) {
            if let image = synchronousMemoryImage(for: request.url, headers: request.headers, rendition: rendition),
               let geometry = ArtworkGeometry(image: image) { return geometry }
        }
        return geometries.object(forKey: Self.cacheKey(for: request.url, headers: request.headers) as NSString)?.value
            ?? persistedGeometry[metadataKey(for: request)]?.geometry
    }

    /// Called once by library layouts before reading their cached ratios.
    /// Loading the index never requests artwork or reads bitmap files.
    func prepareGeometryIndex() async {
        guard let task = restoreGeometry else { return }
        let restored = await task.value
        guard restoreGeometry == task else { return }
        restoreGeometry = nil
        persistedGeometry.merge(restored) { current, saved in
            current.updated >= saved.updated ? current : saved
        }
    }

    private func metadataKey(for request: ArtworkRequest) -> String {
        diskURL(for: Self.cacheKey(for: request.url, headers: request.headers)).deletingPathExtension().lastPathComponent
    }

    private func rememberGeometry(_ image: NSImage?, url: String, headers: [String: String]?) {
        guard let image, let geometry = ArtworkGeometry(image: image),
              let request = ArtworkRequest(url: url, headers: headers) else { return }
        geometries.setObject(GeometryBox(geometry), forKey: Self.cacheKey(for: url, headers: headers) as NSString)
        let key = metadataKey(for: request)
        guard persistedGeometry[key]?.geometry != geometry else { return }
        persistedGeometry[key] = .init(geometry: geometry, updated: Date().timeIntervalSince1970)
        if persistedGeometry.count > ArtworkMetadataStore.maximumRecords {
            persistedGeometry = ArtworkMetadataStore.bounded(persistedGeometry)
        }
        geometrySave?.cancel()
        geometrySave = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            // Never save over the stored index before it has been merged in.
            await prepareGeometryIndex()
            guard !Task.isCancelled else { return }
            let snapshot = persistedGeometry
            let generation = layoutMetadata.generation
            let store = layoutMetadata
            await Task.detached(priority: .utility) { store.write(snapshot, generation: generation) }.value
        }
    }

    func flushGeometryMetadata() async { await geometrySave?.value }

    /// nil when the artwork is unavailable: offline, rejected status or type,
    /// over the byte budget, or not a decodable image within the pixel budget.
    /// - Parameter urgent: the artwork the page is about (hero, title logo):
    ///   its network load never waits behind cards.
    /// - Parameter retry: asks again although the address just failed. Urgent
    ///   artwork always does.
    func image(for urlString: String, headers: [String: String]? = nil, rendition: ArtworkRendition = .full,
               urgent: Bool = false, retry: Bool = false) async -> NSImage? {
        let key = Self.memoryKey(for: urlString, headers: headers, rendition: rendition)
        if let cached = memory.object(forKey: key) {
            return cached
        }
        if let load = inFlight[key] { return await wait(for: load, key: key) }
        let load = Load()
        // A poster the user chose is read from the profile's poster folder,
        // never fetched or put in the pruned disk cache (ADR-0025).
        if CustomPosterReference.isReference(urlString) {
            guard let file = LibraryStore.shared.customPosterFileURL(for: urlString) else { return nil }
            let maxDimension = rendition.maxDimension
            load.hasBegun.withLock { $0 = true }
            load.task = Task { await CustomPosterFiles.load(file, maxDimension: maxDimension) }
            inFlight[key] = load
            let image = await wait(for: load, key: key)
            if inFlight[key] === load { inFlight.removeValue(forKey: key) }
            if let image {
                memory.set(image, forKey: key)
                rememberGeometry(image, url: urlString, headers: headers)
            }
            return image
        }

        let address = Self.cacheKey(for: urlString, headers: headers)
        if !urgent, !retry, let failed = failures[address], ContinuousClock.now - failed < Self.failureMemory { return nil }
        let diskURL = diskURL(for: address)
        // Standard cards read their own small file; the rest use the original.
        let thumbnailURL = rendition == .thumbnail
            ? diskURL.deletingPathExtension().appendingPathExtension(Self.thumbnailExtension) : nil
        let memoryCache = memory
        let session = session
        let maxBytes = maxResponseBytes
        let maxDimension = rendition.maxDimension
        let diskLimit = maxDiskBytes
        let lane = urgent ? Self.urgentLoads : Self.loads

        // The user is looking at the placeholder: not background work.
        load.task = Task.detached(priority: .userInitiated) { () -> NSImage? in
            if let thumbnailURL, let cached = await Self.readDisk(thumbnailURL, maxBytes: maxBytes, maxDimension: maxDimension) {
                guard !Task.isCancelled else { return nil }
                memoryCache.set(cached.image, forKey: key)
                Self.markUsed(thumbnailURL)
                return cached.image
            }
            if let cached = await Self.readDisk(diskURL, maxBytes: maxBytes, maxDimension: maxDimension) {
                guard !Task.isCancelled else { return nil }
                if let thumbnailURL, cached.downsampled {
                    Self.writeThumbnail(cached.image, to: thumbnailURL, limit: diskLimit)
                }
                memoryCache.set(cached.image, forKey: key)
                Self.markUsed(diskURL)
                return cached.image
            }
            guard let remote = URL(string: urlString) else { return nil }
            var request = URLRequest(url: remote)
            request.timeoutInterval = 15
            for (field, value) in Self.sanitizedHeaders(headers) {
                request.setValue(value, forHTTPHeaderField: field)
            }
            do {
                // The engine's proxy is found before a network turn is taken:
                // while the engine starts, waiting for it inside a turn held
                // every card's load (and the page's own artwork) behind it.
                let resolved: URLSession
                if let session { resolved = session } else { resolved = try await ArtworkEgress.shared.session() }
                return try await lane.run { [request] () -> NSImage? in
                    load.hasBegun.withLock { $0 = true }
                    let loaded = try await BoundedHTTPResource.load(request, maxBytes: maxBytes, acceptsContentType: Self.acceptsImageType, session: resolved)
                    guard !Task.isCancelled else { return nil }
                    guard let decoded = await Self.decode(loaded, maxDimension: maxDimension) else {
                        DaemonLog.client("image.rejected", fields: ["reason": "undecodable_or_pixel_budget"])
                        return nil
                    }
                    guard !Task.isCancelled else { return nil }
                    if (try? loaded.write(to: diskURL, options: .atomic)) != nil {
                        Self.recordWrite(bytes: Int64(loaded.count), in: diskURL.deletingLastPathComponent(), limit: diskLimit)
                    }
                    if let thumbnailURL, decoded.downsampled {
                        Self.writeThumbnail(decoded.image, to: thumbnailURL, limit: diskLimit)
                    }
                    memoryCache.set(decoded.image, forKey: key)
                    return decoded.image
                }
            } catch {
                // Never log the URL or headers: both can carry credentials.
                if let failure = error as? BoundedHTTPResource.Failure, failure == .tooLarge || failure == .unexpectedContentType {
                    DaemonLog.client("image.rejected", fields: ["reason": failure == .tooLarge ? "byte_budget" : "content_type"])
                }
                return nil
            }
        }

        inFlight[key] = load
        let result = await wait(for: load, key: key)
        // A clear or a newer load may already own this key.
        if inFlight[key] === load {
            rememberGeometry(result, url: urlString, headers: headers)
            inFlight.removeValue(forKey: key)
            // Without a working network the address isn't at fault.
            if result == nil, ConnectivityMonitor.shared.isOnline, ConnectivityMonitor.shared.isSettled {
                if failures.count >= Self.maxRememberedFailures { failures.removeAll() }
                failures[address] = .now
            } else {
                failures[address] = nil
            }
        }
        return result
    }

    /// Waits for a load, and ends one that still waits for its turn when the
    /// last of its callers is cancelled.
    private func wait(for load: Load, key: String) async -> NSImage? {
        guard let task = load.task else { return nil }
        load.waiters += 1
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor in self.leave(load, key: key) }
        }
    }

    private func leave(_ load: Load, key: String) {
        load.waiters -= 1
        guard load.waiters == 0, inFlight[key] === load, !load.hasBegun.withLock({ $0 }) else { return }
        inFlight.removeValue(forKey: key)
        load.task?.cancel()
    }

    /// The network or the engine is back: what failed without it may be asked again.
    func forgetFailures() { failures.removeAll() }

    /// Loads artwork the user is likely to see next (the cards of a shelf
    /// just past the window's edge) into the memory and disk caches, so it
    /// shows at once instead of as a placeholder. Returns when every request
    /// has been tried; cancelling stops the ones still waiting. Nothing is
    /// loaded ahead offline or on a network marked as low data or metered.
    func prefetch(_ requests: [ArtworkRequest]) async {
        let network = ConnectivityMonitor.shared
        guard network.isOnline, !network.isConstrained, !network.isExpensive else { return }
        let wanted = requests.filter { memory.object(forKey: $0.id) == nil && inFlight[$0.id] == nil }
        guard !wanted.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for request in wanted {
                group.addTask { [weak self] in
                    guard let cache = self else { return }
                    _ = try? await ImageCache.prefetches.run { () async -> Bool in
                        guard !Task.isCancelled else { return false }
                        return await cache.image(for: request.url, headers: request.headers, rendition: request.rendition) != nil
                    }
                }
            }
        }
    }

    /// Servers that mislabel artwork as generic binary are tolerated; text or
    /// markup (error pages, captive portals) is not an image.
    nonisolated static func acceptsImageType(_ mime: String?) -> Bool {
        guard let mime else { return true }
        return mime.hasPrefix("image/") || mime == "application/octet-stream" || mime == "binary/octet-stream"
    }

    /// Clears memory and disk (Settings ▸ Clear Cache).
    func clearAll() {
        geometrySave?.cancel()
        geometrySave = nil
        restoreGeometry?.cancel()
        restoreGeometry = nil
        layoutMetadata.invalidate()
        persistedGeometry.removeAll()
        memory.removeAll()
        geometries.removeAllObjects()
        inFlight.values.forEach { $0.task?.cancel() }
        inFlight.removeAll()
        failures.removeAll()
        try? FileManager.default.removeItem(at: disk)
        try? FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        Self.bytesSincePrune.withLock { $0 = 0 }
    }

    /// Bytes the image cache currently occupies on disk.
    func diskUsageBytes() async -> Int64 {
        let dir = disk
        return await Task.detached(priority: .utility) {
            Self.cachedFiles(in: dir).reduce(0) { $0 + $1.size }
        }.value
    }

    /// A cached file decoded for display; nil when it is missing, over the
    /// byte budget or not an image.
    nonisolated private static func readDisk(_ url: URL, maxBytes: Int, maxDimension: Int) async -> (image: NSImage, downsampled: Bool)? {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= maxBytes else { return nil }
        return (try? await diskLoads.run({ () -> (image: NSImage, downsampled: Bool)? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return await decode(data, maxDimension: maxDimension)
        })) ?? nil
    }

    /// Pruning removes the least recently used file, not the oldest download.
    nonisolated private static func markUsed(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    /// Stores the card-sized copy so later launches never decode the original for a card.
    nonisolated private static func writeThumbnail(_ image: NSImage, to url: URL, limit: Int64) {
        guard let data = BoundedImageDecoder.encode(image), (try? data.write(to: url, options: .atomic)) != nil else { return }
        recordWrite(bytes: Int64(data.count), in: url.deletingLastPathComponent(), limit: limit)
    }

    /// Counts a new file and prunes once enough has been written since the
    /// last prune, so the ceiling holds during long sessions, not just at launch.
    nonisolated private static func recordWrite(bytes: Int64, in directory: URL, limit: Int64) {
        let shouldPrune = bytesSincePrune.withLock { total in
            total += bytes
            guard total >= pruneIntervalBytes else { return false }
            total = 0
            return true
        }
        if shouldPrune {
            pruneDisk(at: directory, limit: limit)
        }
    }

    nonisolated private static func cachedFiles(in directory: URL) -> [(url: URL, size: Int64, modified: Date)] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        return urls.filter { $0.pathExtension == "img" || $0.pathExtension == thumbnailExtension }.map { url in
            let values = try? url.resourceValues(forKeys: keys)
            return (url, Int64(values?.fileSize ?? 0), values?.contentModificationDate ?? .distantPast)
        }
    }

    /// Provider-supplied headers, minus anything that could corrupt the
    /// request (CR/LF injection, hop-by-hop or length headers).
    nonisolated static func sanitizedHeaders(_ headers: [String: String]?) -> [String: String] {
        guard let headers else { return [:] }
        let forbidden: Set<String> = ["host", "content-length", "connection", "transfer-encoding", "upgrade"]
        return headers.filter { field, value in
            !field.isEmpty
                && !forbidden.contains(field.lowercased())
                && !field.contains(where: { $0.isNewline || $0 == ":" })
                && !value.contains(where: \.isNewline)
        }
    }

    /// Decoded off the main actor, within the pixel budget and downsampled
    /// to a display rendition, so dimensions cannot dictate memory use.
    /// Decodes within the shared pixel budget; nil for anything that is not
    /// an image within the source limit. `downsampled` is true when the
    /// result is smaller than the source.
    nonisolated private static func decode(_ data: Data, maxDimension: Int) async -> (image: NSImage, downsampled: Bool)? {
        guard let pixels = BoundedImageDecoder.sourcePixels(of: data) else { return nil }
        return (try? await decodes.run(cost: pixels) { () -> (image: NSImage, downsampled: Bool)? in
            BoundedImageDecoder.decode(data, maxDimension: maxDimension).map { (image: $0.image, downsampled: $0.pixelWidth * $0.pixelHeight < pixels) }
        }) ?? nil
    }

    /// Removes the least recently used originals and thumbnails until the
    /// cache fits in `limit` bytes.
    nonisolated static func pruneDisk(at directory: URL, limit: Int64) {
        let files = cachedFiles(in: directory)
        let totalBytes = files.reduce(0) { $0 + $1.size }
        guard totalBytes > limit else { return }
        var toFree = totalBytes - limit
        for file in files.sorted(by: { $0.modified < $1.modified }) where toFree > 0 {
            try? FileManager.default.removeItem(at: file.url)
            toFree -= file.size
        }
    }
}
