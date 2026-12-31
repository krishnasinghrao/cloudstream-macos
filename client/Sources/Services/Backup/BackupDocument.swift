import Foundation

/// CloudStream for Mac backup file.
///
/// Versioned JSON: library entries, per-episode history, per-title playback
/// memory, non-sensitive preferences, and the extension setup (repository
/// URLs + disabled providers). Never contains credentials, tokens, cookies or
/// file paths to downloads.
struct BackupDocument: Codable, Sendable, Equatable {
    static let formatIdentifier = "cloudstream-macos-backup"
    static let currentVersion = 2
    /// Refuse absurd inputs before decoding them into memory.
    static let maxFileBytes = 64 * 1024 * 1024
    static let maxRecords = 200_000

    var format: String = BackupDocument.formatIdentifier
    var version: Int = BackupDocument.currentVersion
    var createdAt: Date
    var appVersion: String
    var items: [Item]
    var episodes: [Episode]
    var playback: [Playback]
    var preferences: [String: BackupValue]
    var repositories: [String]
    var disabledProviders: [String]
    /// Additive v1 metadata; old backups remain decodable.
    var profileID: UUID? = nil
    var reason: String? = nil
    /// Stable IDs of disabled providers (v2). `disabledProviders` keeps the
    /// display names for older backups and is matched only when unambiguous.
    var disabledProviderIDs: [String]? = nil
    /// When the extension setup above was read from the engine. nil means it
    /// was not available: the backup holds the library, not a complete setup.
    var extensionSetupCapturedAt: Date? = nil
    /// The profile's own library pages (ADR-0021). nil in backups made
    /// before pages existed: a restore then leaves the local pages alone.
    var pages: [Page]? = nil

    struct Item: Codable, Sendable, Equatable {
        var id: String
        var title: String
        var posterURL: String?
        var bannerURL: String?
        var providerName: String
        var providerURL: String
        var mediaType: String
        var watchTypeRaw: Int
        var isFavorite: Bool
        var lastEpisodeData: String?
        var lastSeason: Int?
        var lastEpisode: Int?
        var progressSeconds: Double
        var totalDurationSeconds: Double
        var lastUpdated: Date
        var createdAt: Date
        var knownEpisodeCount: Int?
        var userNote: String?
        var userRating: Int?
        var providerID: String? = nil
        var identityVersion: Int? = nil
        var legacyItemID: String? = nil
        var identityResolution: String? = nil
        var noteUpdatedAt: Date? = nil
        var ratingUpdatedAt: Date? = nil
        var favoriteUpdatedAt: Date? = nil
        var watchTypeUpdatedAt: Date? = nil
        var progressUpdatedAt: Date? = nil
        var lastAudio: String? = nil
        var releaseYear: Int? = nil
        /// Release facts the background fill learned; older apps ignore them.
        var releaseDate: Date? = nil
        var runtimeMinutes: Int? = nil
        var imdbID: String? = nil
        var tmdbID: Int? = nil
        var sortPosition: Double? = nil
        var favoriteSortPosition: Double? = nil
        /// The title this source was merged into (ADR-0020); older apps ignore it.
        var mergedIntoID: String? = nil
        /// The poster the user chose (ADR-0025): its reference, the public
        /// https address it came from (another Mac downloads it again), and,
        /// for one with no such address, a small JPEG copy. Older apps
        /// ignore them.
        var customPoster: String? = nil
        var customPosterSourceURL: String? = nil
        var customPosterUpdatedAt: Date? = nil
        var customPosterImage: Data? = nil
        /// Notes on single episodes or moments; older apps ignore them.
        var sceneNotes: [SceneNote]? = nil
        /// The user took this source out of its title; older apps ignore it.
        var keptSeparate: Bool? = nil

        /// Leaves out the poster copy, and the poster with it when there is
        /// no address to download it from again.
        mutating func dropPosterCopy() {
            customPosterImage = nil
            guard customPosterSourceURL == nil else { return }
            customPoster = nil
            customPosterUpdatedAt = nil
        }
    }

    struct Episode: Codable, Sendable, Equatable {
        var itemID: String
        var episodeData: String
        var season: Int?
        var episode: Int?
        var positionSeconds: Double
        var durationSeconds: Double
        var watched: Bool
        var updatedAt: Date
        /// nil in older backups means an episode row.
        var kind: String? = nil
        var audio: String? = nil
    }

    struct Page: Codable, Sendable, Equatable {
        var id: String
        var name: String
        var createdAt: Date
        var sortPosition: Double
        var entries: [PageEntry]
        /// Older apps ignore it.
        var pageDescription: String? = nil
    }

    struct PageEntry: Codable, Sendable, Equatable {
        var itemID: String
        var title: String
        var posterURL: String?
        var bannerURL: String?
        var providerName: String
        var providerID: String?
        var providerURL: String
        var mediaType: String
        /// nil when the entry is the whole title.
        var episodeData: String?
        var season: Int?
        var episode: Int?
        var episodeName: String?
        var episodeThumbnailURL: String?
        var audio: String?
        var addedAt: Date
        /// Place on a page arranged by hand; older apps ignore it.
        var sortPosition: Double? = nil
    }

    static let episodeKind = "episode"
    static let movieKind = "movie"
    static let moviePlaybackData = "cloudstream.movie-playback.v1"

    struct Playback: Codable, Sendable, Equatable {
        var itemID: String
        var audioLanguage: String?
        var subtitleLanguage: String?
        var subtitlesOff: Bool
        var subtitleDelay: Double
        var speed: Double
        var introStart: Double?
        var introEnd: Double?
        var updatedAt: Date? = nil
        var source: String? = nil
        var sourceQuality: Int? = nil
        /// The exact audio track picked for the title; older backups omit it.
        var audioTrackKey: String? = nil
    }

    struct Summary: Equatable, Sendable {
        var items = 0
        var libraryEntries = 0
        var favorites = 0
        var episodes = 0
        var repositories = 0
        var pages = 0
    }

    var summary: Summary {
        Summary(
            items: items.count,
            libraryEntries: items.filter { $0.watchTypeRaw >= 0 }.count,
            favorites: items.filter(\.isFavorite).count,
            episodes: episodes.count,
            repositories: repositories.count,
            pages: pages?.count ?? 0,
        )
    }

    enum ValidationError: LocalizedError, Equatable {
        case notABackup
        case newerVersion(Int)
        case tooLarge
        /// The library being saved doesn't fit in a file of this many bytes.
        case libraryTooLarge(Int)
        case corrupt(String)

        var errorDescription: String? {
            switch self {
            case .notABackup: return "This file isn't a CloudStream backup."
            case .newerVersion(let version): return "This backup was made by a newer CloudStream (format \(version)). Update the app to restore it."
            case .tooLarge: return "The backup file is too large to restore."
            case .libraryTooLarge(let limit):
                return "This library is too large for a backup file (at most \(Int64(limit).formatted(.byteCount(style: .memory))))."
            case .corrupt(let detail): return "The backup file is damaged: \(detail)"
            }
        }
    }

    /// ISO 8601 with milliseconds: readable, and precise enough that merge
    /// ("newer side wins") comparisons survive a round trip.
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(try BackupDocument.timestamp(date))
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            if let date = try? Date(text, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted)) {
                return date
            }
            if let date = try? Date(text, strategy: .iso8601) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid date \(text)")
        }
        return decoder
    }()

    /// "2026-09-30T09:33:15.799Z". Milliseconds are *rounded* from the
    /// double, so decode → encode is byte-stable (formatting truncates, and
    /// 15.799 parses back as 15.79899…).
    static func timestamp(_ date: Date) throws -> String {
        guard let millis = Int64(exactly: (date.timeIntervalSince1970 * 1000).rounded()) else {
            throw ValidationError.corrupt("Date is outside the supported timestamp range.")
        }
        let (seconds, fraction) = millis.quotientAndRemainder(dividingBy: 1000)
        let whole = Date(timeIntervalSince1970: TimeInterval(fraction < 0 ? seconds - 1 : seconds))
        let base = whole.formatted(.iso8601)
        return String(base.dropLast()) + String(format: ".%03dZ", fraction < 0 ? fraction + 1000 : fraction)
    }

    /// The backup file's bytes, at most `limit` of them: see `encodedWithin`.
    func encoded(limit: Int = BackupDocument.maxFileBytes) throws -> Data {
        try encodedWithin(limit).data
    }

    /// The backup file's bytes and how many chosen posters were left out. A
    /// file past `limit` could not be read back, so poster copies go first,
    /// largest first; a library that is still too large is refused.
    func encodedWithin(_ limit: Int = BackupDocument.maxFileBytes) throws -> (data: Data, postersLeftOut: Int) {
        try validate()
        var data = try Self.encoder.encode(self)
        guard data.count > limit else { return (data, 0) }
        let copies = items.enumerated()
            .compactMap { index, item -> (index: Int, bytes: Int)? in
                // Base64, as the file holds it.
                item.customPosterImage.map { (index: index, bytes: ($0.count + 2) / 3 * 4) }
            }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.index < $1.index }
        var smaller = self
        var leftOut = 0
        while data.count > limit, leftOut < copies.count {
            var excess = data.count - limit
            while excess > 0, leftOut < copies.count {
                smaller.items[copies[leftOut].index].dropPosterCopy()
                excess -= copies[leftOut].bytes
                leftOut += 1
            }
            data = try Self.encoder.encode(smaller)
        }
        guard data.count <= limit else { throw ValidationError.libraryTooLarge(limit) }
        return (data, leftOut)
    }

    /// Also used for programmatically prepared/Android restore plans, so read
    /// validation cannot be bypassed by constructing Pending directly.
    /// Preferences are not checked here: a restore skips a setting it can't
    /// use (`BackupPreferencePolicy.usable`) instead of refusing the library.
    func validate() throws {
        guard format == Self.formatIdentifier else { throw ValidationError.notABackup }
        guard version > 0, version <= Self.currentVersion else {
            if version > Self.currentVersion { throw ValidationError.newerVersion(version) }
            throw ValidationError.corrupt("Unsupported format version.")
        }
        let pageEntries = (pages ?? []).reduce(0) { $0 + $1.entries.count }
        guard items.count + episodes.count + playback.count + pageEntries <= Self.maxRecords else { throw ValidationError.tooLarge }
        try Self.check(Self.validDate(createdAt), "createdAt")
        try Self.check(extensionSetupCapturedAt.map(Self.validDate) ?? true, "extension setup timestamp")
        try Self.check(repositories.count <= Self.maxRepositories && disabledProviders.count <= Self.maxDisabledProviders
                       && (disabledProviderIDs?.count ?? 0) <= Self.maxDisabledProviders
                       && (repositories + disabledProviders + (disabledProviderIDs ?? [])).allSatisfy(Self.validSetupText), "extension setup")
        var itemIDs = Set<String>()
        var stableIdentities = Set<String>()
        for item in items {
            try Self.checkRecord(item)
            try Self.check(itemIDs.insert(item.id).inserted, "duplicate/empty item identity")
            if let identity = Self.stableIdentity(of: item) {
                try Self.check(stableIdentities.insert(identity).inserted, "duplicate stable provider identity")
            }
        }
        var episodeIDs = Set<String>()
        for episode in episodes {
            try Self.checkRecord(episode)
            try Self.check(episodeIDs.insert(Self.key(of: episode)).inserted, "episode identity")
        }
        var playbackIDs = Set<String>()
        for entry in playback {
            try Self.checkRecord(entry)
            try Self.check(playbackIDs.insert(entry.itemID).inserted, "playback identity")
        }
        guard let pages else { return }
        // Pages: unique IDs and names, usable names, and entries that name a
        // portable title once each.
        try Self.check(pages.count <= Self.maxPages, "page count")
        var pageIDs = Set<String>()
        var names = Set<String>()
        for page in pages {
            try Self.checkRecord(page)
            try Self.check(pageIDs.insert(page.id).inserted, "page identity")
            try Self.check(names.insert(page.name.lowercased()).inserted, "page name")
            var keys = Set<String>()
            for entry in page.entries {
                try Self.checkRecord(entry)
                try Self.check(keys.insert(LibraryPagePolicy.entryKey(pageID: page.id, itemID: entry.itemID, episodeData: entry.episodeData)).inserted,
                               "duplicate page entry")
            }
        }
    }

    // MARK: One record's rules

    private static let maxRepositories = 256
    private static let maxDisabledProviders = 4096
    private static let maxPages = 1_000
    /// Maximum size of one poster copy, matching the app's own limit.
    static let maxCustomPosterImageBytes = 2 * 1024 * 1024

    private static func check(_ condition: Bool, _ field: String) throws {
        if !condition { throw ValidationError.corrupt("Invalid \(field).") }
    }

    private static func validSeconds(_ value: Double) -> Bool {
        // UI timestamps use integer seconds; finite alone is insufficient
        // for values such as 1e100, which would still trap during display.
        value.isFinite && value >= 0 && Int(exactly: value.rounded(.towardZero)) != nil
    }

    private static func validDate(_ date: Date) -> Bool {
        date.timeIntervalSince1970.isFinite && date >= .distantPast && date <= .distantFuture
    }

    private static func validSetupText(_ text: String) -> Bool { text.utf8.count <= 8192 }

    private static func validDelay(_ delay: Double) -> Bool {
        delay.isFinite && abs(delay) <= Double(Float.greatestFiniteMagnitude)
    }

    private static func validSpeed(_ speed: Double) -> Bool { speed.isFinite && (0.01...100).contains(speed) }

    private static func validPosterReference(_ reference: String) -> Bool {
        let prefix = "cloudstream-poster:"
        return reference.hasPrefix(prefix) && UUID(uuidString: String(reference.dropFirst(prefix.count))) != nil
    }

    private static func validPosterSource(_ source: String) -> Bool {
        source.utf8.count <= 2048 && source.lowercased().hasPrefix("https://")
    }

    private static func validPosterImage(_ image: Data) -> Bool {
        !image.isEmpty && image.count <= maxCustomPosterImageBytes
    }

    /// The identity two records of one installation's title share; nil for a
    /// title whose installation is unknown.
    private static func stableIdentity(of item: Item) -> String? {
        item.providerID.map { LibraryIdentity.remote(providerID: $0, url: item.providerURL) }
    }

    private static func key(of episode: Episode) -> String {
        "\(episode.itemID.utf8.count):\(episode.itemID)\(episode.episodeData)"
    }

    private static func checkRecord(_ item: Item) throws {
        try check(!item.id.isEmpty, "duplicate/empty item identity")
        try check(item.mediaType != "Download" && !LibraryIdentity.isLocalDownload(item.id), "local download in portable backup")
        try check((-1...4).contains(item.watchTypeRaw), "watch status")
        try check(validSeconds(item.progressSeconds) && validSeconds(item.totalDurationSeconds), "title position/duration")
        try check(item.lastSeason.map { $0 >= 0 } ?? true, "season")
        try check(item.lastEpisode.map { $0 >= 0 } ?? true, "episode")
        try check(item.knownEpisodeCount.map { $0 >= 0 } ?? true, "episode count")
        try check(item.userRating.map { (0...5).contains($0) } ?? true, "rating")
        try check(validDate(item.createdAt) && validDate(item.lastUpdated), "title timestamp")
        for timestamp in [item.noteUpdatedAt, item.ratingUpdatedAt, item.favoriteUpdatedAt, item.watchTypeUpdatedAt, item.progressUpdatedAt] {
            try check(timestamp.map { validDate($0) && $0 <= item.lastUpdated } ?? true, "field edit timestamp")
        }
        try check(item.ratingUpdatedAt == nil || item.userRating != nil, "rating edit metadata")
        if let identity = stableIdentity(of: item) {
            try check(item.providerID?.isEmpty == false, "provider identity")
            if item.identityVersion == LibraryIdentity.version {
                try check(item.id == identity, "stable item key")
            }
            if item.id.hasPrefix("remote-v2:") {
                try check(item.id == identity, "stable item key")
                try check(item.identityVersion == nil || item.identityVersion == LibraryIdentity.version, "stable identity version")
            }
        }
        if item.identityVersion == LibraryIdentity.version || item.id.hasPrefix("remote-v2:") {
            try check(item.providerID != nil, "missing stable provider identity")
        }
        try check(item.identityVersion.map { (0...LibraryIdentity.version).contains($0) } ?? true, "identity version")
        try check(item.customPoster.map(validPosterReference) ?? true, "poster reference")
        try check(item.customPosterSourceURL.map(validPosterSource) ?? true, "poster address")
        try check(item.customPosterImage.map(validPosterImage) ?? true, "poster image")
        try check(item.customPosterUpdatedAt.map(validDate) ?? true, "poster timestamp")
    }

    private static func checkRecord(_ episode: Episode) throws {
        try check(!episode.itemID.isEmpty && !episode.episodeData.isEmpty, "episode identity")
        try check(validSeconds(episode.positionSeconds) && validSeconds(episode.durationSeconds), "episode position/duration")
        try check(episode.season.map { $0 >= 0 } ?? true, "season")
        try check(episode.episode.map { $0 >= 0 } ?? true, "episode")
        try check(validDate(episode.updatedAt), "history timestamp")
        try check(!LibraryIdentity.isLocalDownload(episode.itemID), "local download in portable backup")
        try check([nil, episodeKind, movieKind].contains(episode.kind), "history kind")
        try check((episode.kind == movieKind) == (episode.episodeData == moviePlaybackData), "movie history identity")
    }

    private static func checkRecord(_ entry: Playback) throws {
        try check(!entry.itemID.isEmpty, "playback identity")
        try check(!LibraryIdentity.isLocalDownload(entry.itemID), "local download in portable backup")
        try check(entry.updatedAt.map(validDate) ?? true, "playback timestamp")
        // Native mpv declares speed 0.01...100 and sub-delay as Float.
        // Preserve signed offsets and speeds outside the UI presets, but
        // reject values that the native types cannot represent safely.
        try check(validDelay(entry.subtitleDelay) && validSpeed(entry.speed), "playback speed/delay")
        try check(entry.introStart.map(validSeconds) ?? true, "intro start")
        try check(entry.introEnd.map(validSeconds) ?? true, "intro end")
        if let start = entry.introStart, let end = entry.introEnd {
            try check(end >= start, "intro interval")
        }
    }

    /// The page itself; its entries have rules of their own.
    private static func checkRecord(_ page: Page) throws {
        try check(!page.id.isEmpty && page.id.utf8.count <= 128, "page identity")
        try check(LibraryPagePolicy.normalizedName(page.name) == page.name, "page name")
        try check(validDate(page.createdAt) && page.sortPosition.isFinite, "page metadata")
    }

    private static func checkRecord(_ entry: PageEntry) throws {
        try check(!entry.itemID.isEmpty && !entry.providerURL.isEmpty, "page entry identity")
        try check(entry.mediaType != "Download" && !LibraryIdentity.isLocalDownload(entry.itemID), "local download in portable backup")
        try check(entry.episodeData.map { !$0.isEmpty } ?? true, "page episode identity")
        try check(entry.season.map { $0 >= 0 } ?? true, "season")
        try check(entry.episode.map { $0 >= 0 } ?? true, "episode")
        try check(validDate(entry.addedAt), "page entry timestamp")
    }

    // MARK: Repair before an export

    /// Corrects or leaves out what `validate()` would refuse, so one odd
    /// value a provider reported can't keep the whole library from being
    /// saved. Only for a backup being made: a file being restored is checked
    /// as it is.
    /// - Returns: what was changed and how often ("season: 2"), for the log;
    ///   no titles.
    mutating func repairForExport() -> [String] {
        var repairs = Repairs()
        if !Self.validDate(createdAt) { createdAt = Date(); repairs.note("backup date") }
        if let date = extensionSetupCapturedAt, !Self.validDate(date) { extensionSetupCapturedAt = nil; repairs.note("setup date") }
        repairs.set(&repositories, to: Array(repositories.filter(Self.validSetupText).prefix(Self.maxRepositories)), "repositories")
        repairs.set(&disabledProviders, to: Array(disabledProviders.filter(Self.validSetupText).prefix(Self.maxDisabledProviders)),
                    "disabled providers")
        if let ids = disabledProviderIDs {
            repairs.set(&disabledProviderIDs, to: Array(ids.filter(Self.validSetupText).prefix(Self.maxDisabledProviders)), "disabled providers")
        }
        let made = createdAt
        items = items.compactMap { record in
            var item = record
            Self.repair(&item, made: made, &repairs)
            return repairs.keep(item, "title", if: Self.checkRecord)
        }
        items = repairs.newest(items, "duplicate title", key: { $0.id }, date: { $0.lastUpdated })
        items = repairs.newest(items, "duplicate title", key: { Self.stableIdentity(of: $0) }, date: { $0.lastUpdated })
        episodes = episodes.compactMap { record in
            var episode = record
            Self.repair(&episode, &repairs)
            return repairs.keep(episode, "history", if: Self.checkRecord)
        }
        episodes = repairs.newest(episodes, "duplicate history", key: { Self.key(of: $0) }, date: { $0.updatedAt })
        playback = playback.compactMap { record in
            var entry = record
            Self.repair(&entry, &repairs)
            return repairs.keep(entry, "playback", if: Self.checkRecord)
        }
        playback = repairs.newest(playback, "duplicate playback", key: { $0.itemID }, date: { $0.updatedAt ?? .distantPast })
        if let pages { self.pages = Self.repaired(pages, made: made, &repairs) }
        return repairs.summary
    }

    /// Counts what `repairForExport` did.
    private struct Repairs {
        private var counts: [String: Int] = [:]

        var summary: [String] { counts.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" } }

        mutating func note(_ field: String, _ count: Int = 1) {
            counts[field, default: 0] += count
        }

        mutating func set<T: Equatable>(_ value: inout T, to repaired: T, _ field: String) {
            guard value != repaired else { return }
            value = repaired
            note(field)
        }

        /// A number that must not be negative, or none.
        mutating func dropNegative(_ value: inout Int?, _ field: String) {
            if let number = value, number < 0 { set(&value, to: nil, field) }
        }

        mutating func clampSeconds(_ value: inout Double, _ field: String) {
            guard !BackupDocument.validSeconds(value) else { return }
            // The largest value `validSeconds` takes.
            set(&value, to: value.isFinite && value > 0 ? Double(Int.max).nextDown : 0, field)
        }

        mutating func dropDate(_ value: inout Date?, _ field: String) {
            if let date = value, !BackupDocument.validDate(date) { set(&value, to: nil, field) }
        }

        /// The record, or nil when it still breaks its own rules.
        mutating func keep<T>(_ record: T, _ field: String, if check: (T) throws -> Void) -> T? {
            do {
                try check(record)
                return record
            } catch {
                note(field + " left out")
                return nil
            }
        }

        /// One record per key, the newest; records without a key all stay.
        mutating func newest<T>(_ records: [T], _ field: String, key: (T) -> String?, date: (T) -> Date) -> [T] {
            var kept: [String: Int] = [:]
            var dropped = Set<Int>()
            for (index, record) in records.enumerated() {
                guard let key = key(record) else { continue }
                if let other = kept[key] {
                    let isNewer = date(record) > date(records[other])
                    dropped.insert(isNewer ? other : index)
                    if isNewer { kept[key] = index }
                } else { kept[key] = index }
            }
            guard !dropped.isEmpty else { return records }
            note(field, dropped.count)
            return records.enumerated().filter { !dropped.contains($0.offset) }.map(\.element)
        }
    }

    private static func repair(_ item: inout Item, made: Date, _ repairs: inout Repairs) {
        if !(-1...4).contains(item.watchTypeRaw) { repairs.set(&item.watchTypeRaw, to: -1, "watch status") }
        repairs.clampSeconds(&item.progressSeconds, "position")
        repairs.clampSeconds(&item.totalDurationSeconds, "duration")
        repairs.dropNegative(&item.lastSeason, "season")
        repairs.dropNegative(&item.lastEpisode, "episode")
        if let count = item.knownEpisodeCount, count < 0 { repairs.set(&item.knownEpisodeCount, to: 0, "episode count") }
        if let rating = item.userRating { repairs.set(&item.userRating, to: min(5, max(0, rating)), "rating") }
        if let position = item.sortPosition, !position.isFinite { repairs.set(&item.sortPosition, to: nil, "order") }
        if let position = item.favoriteSortPosition, !position.isFinite { repairs.set(&item.favoriteSortPosition, to: nil, "order") }

        for date: WritableKeyPath<Item, Date?> in [\.noteUpdatedAt, \.ratingUpdatedAt, \.favoriteUpdatedAt, \.watchTypeUpdatedAt,
                                                   \.progressUpdatedAt, \.releaseDate, \.customPosterUpdatedAt] {
            repairs.dropDate(&item[keyPath: date], "date")
        }
        if item.ratingUpdatedAt != nil, item.userRating == nil { repairs.set(&item.userRating, to: 0, "rating") }
        let edited = [item.noteUpdatedAt, item.ratingUpdatedAt, item.favoriteUpdatedAt, item.watchTypeUpdatedAt, item.progressUpdatedAt]
            .compactMap { $0 }.max()
        if !validDate(item.createdAt) {
            repairs.set(&item.createdAt, to: edited ?? (validDate(item.lastUpdated) ? item.lastUpdated : made), "date")
        }
        if !validDate(item.lastUpdated) { repairs.set(&item.lastUpdated, to: max(item.createdAt, edited ?? item.createdAt), "date") }
        if let edited, edited > item.lastUpdated { repairs.set(&item.lastUpdated, to: edited, "date") }
        if let notes = item.sceneNotes {
            repairs.set(&item.sceneNotes, to: notes.filter { validDate($0.updatedAt) && ($0.timestampSeconds?.isFinite ?? true) }, "scene note")
        }

        // The version claims that the key is made from the provider and the
        // address; a key that isn't keeps both, without the claim.
        if item.providerID?.isEmpty == true { repairs.set(&item.providerID, to: nil, "provider identity") }
        if let version = item.identityVersion {
            if item.id.hasPrefix("remote-v2:") {
                repairs.set(&item.identityVersion, to: LibraryIdentity.version, "identity version")
            } else if !(0..<LibraryIdentity.version).contains(version) {
                repairs.set(&item.identityVersion, to: nil, "identity version")
            }
        }

        if let reference = item.customPoster, !validPosterReference(reference) {
            repairs.set(&item.customPoster, to: nil, "poster")
            item.customPosterUpdatedAt = nil
        }
        if let source = item.customPosterSourceURL, !validPosterSource(source) { repairs.set(&item.customPosterSourceURL, to: nil, "poster") }
        if let image = item.customPosterImage, !validPosterImage(image) {
            item.dropPosterCopy()
            repairs.note("poster")
        }
    }

    private static func repair(_ episode: inout Episode, _ repairs: inout Repairs) {
        repairs.clampSeconds(&episode.positionSeconds, "position")
        repairs.clampSeconds(&episode.durationSeconds, "duration")
        repairs.dropNegative(&episode.season, "season")
        repairs.dropNegative(&episode.episode, "episode")
        if !validDate(episode.updatedAt) { repairs.set(&episode.updatedAt, to: Date(timeIntervalSince1970: 0), "date") }
        if episode.episodeData == moviePlaybackData {
            repairs.set(&episode.kind, to: movieKind, "history kind")
        } else if let kind = episode.kind, kind != episodeKind {
            repairs.set(&episode.kind, to: episodeKind, "history kind")
        }
    }

    private static func repair(_ entry: inout Playback, _ repairs: inout Repairs) {
        repairs.dropDate(&entry.updatedAt, "date")
        if !validDelay(entry.subtitleDelay) { repairs.set(&entry.subtitleDelay, to: 0, "subtitle delay") }
        if !validSpeed(entry.speed) { repairs.set(&entry.speed, to: 1, "speed") }
        if let start = entry.introStart, !validSeconds(start) { repairs.set(&entry.introStart, to: nil, "intro") }
        if let end = entry.introEnd, !validSeconds(end) { repairs.set(&entry.introEnd, to: nil, "intro") }
        if let start = entry.introStart, let end = entry.introEnd, end < start {
            entry.introStart = nil
            entry.introEnd = nil
            repairs.note("intro")
        }
    }

    private static func repaired(_ pages: [Page], made: Date, _ repairs: inout Repairs) -> [Page] {
        var pageIDs = Set<String>()
        var names = Set<String>()
        var result: [Page] = []
        for record in pages {
            var page = record
            repairs.set(&page.name, to: freeName(page.name, taken: names), "page name")
            if !validDate(page.createdAt) { repairs.set(&page.createdAt, to: made, "date") }
            if !page.sortPosition.isFinite { repairs.set(&page.sortPosition, to: 0, "order") }
            guard repairs.keep(page, "page", if: checkRecord) != nil else { continue }
            guard result.count < maxPages, pageIDs.insert(page.id).inserted else {
                repairs.note("page left out")
                continue
            }
            names.insert(page.name.lowercased())
            let (pageID, pageDate) = (page.id, page.createdAt)
            page.entries = page.entries.compactMap { record in
                var entry = record
                repairs.dropNegative(&entry.season, "season")
                repairs.dropNegative(&entry.episode, "episode")
                if !validDate(entry.addedAt) { repairs.set(&entry.addedAt, to: pageDate, "date") }
                if let position = entry.sortPosition, !position.isFinite { repairs.set(&entry.sortPosition, to: nil, "order") }
                return repairs.keep(entry, "page entry", if: checkRecord)
            }
            page.entries = repairs.newest(page.entries, "duplicate page entry",
                                          key: { LibraryPagePolicy.entryKey(pageID: pageID, itemID: $0.itemID, episodeData: $0.episodeData) },
                                          date: { $0.addedAt })
            result.append(page)
        }
        return result
    }

    /// `raw` as the library keeps page names, with a number when another page
    /// already has it.
    private static func freeName(_ raw: String, taken: Set<String>) -> String {
        let name = LibraryPagePolicy.normalizedName(raw) ?? "Page"
        var candidate = name
        var number = 2
        while taken.contains(candidate.lowercased()) {
            let suffix = " \(number)"
            let base = name.prefix(LibraryPagePolicy.maxNameLength - suffix.count).trimmingCharacters(in: .whitespaces)
            candidate = base + suffix
            number += 1
        }
        return candidate
    }

    /// Decodes and validates a macOS backup.
    static func decode(_ data: Data) throws -> BackupDocument {
        guard data.count <= maxFileBytes else { throw ValidationError.tooLarge }
        let document: BackupDocument
        do {
            document = try decoder.decode(BackupDocument.self, from: data)
        } catch {
            // Another file, a backup of a newer version, or a damaged one.
            struct Header: Decodable { let format: String?; let version: Int? }
            guard let header = try? decoder.decode(Header.self, from: data), header.format == formatIdentifier else {
                throw ValidationError.notABackup
            }
            if let version = header.version, version > currentVersion { throw ValidationError.newerVersion(version) }
            throw ValidationError.corrupt(error.localizedDescription)
        }
        try document.validate()
        return document
    }
}

/// JSON-safe preference value.
enum BackupValue: Codable, Sendable, Equatable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case strings([String])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int.self) { self = .int(value) }
        else if let value = try? container.decode(Double.self) { self = .double(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([String].self) { self = .strings(value) }
        else { throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported preference value") }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .strings(let value): try container.encode(value)
        }
    }

    /// A value read from `UserDefaults`. Numbers come back as `NSNumber`,
    /// which Swift also casts to `Bool` when it is 0 or 1, so the number's
    /// own type decides: an integer preference set to 0 (Best available,
    /// for example) stays an integer, or the backup that holds it is refused.
    init?(any value: Any) {
        switch value {
        case let value as NSNumber:
            if CFGetTypeID(value) == CFBooleanGetTypeID() { self = .bool(value.boolValue) }
            else if CFNumberIsFloatType(value) { self = .double(value.doubleValue) }
            else { self = .int(value.intValue) }
        case let value as Bool: self = .bool(value)
        case let value as String: self = .string(value)
        case let value as [String]: self = .strings(value)
        default: return nil
        }
    }
}
