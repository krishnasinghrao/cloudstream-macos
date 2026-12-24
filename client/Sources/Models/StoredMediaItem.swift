import Foundation
import SwiftData

/// Local library + watch history persistence (SwiftData).
@Model
final class StoredMediaItem {
    @Attribute(.unique) var id: String
    /// Old durable keys stay intact until an explicit snapshot-backed rekey.
    var identityVersion: Int = 0
    var legacyItemID: String?
    var identityResolution: String = "legacy"
    var title: String
    var posterURL: String?
    var bannerURL: String?
    var providerName: String
    /// Stable provider identity (IPC v4); nil for items saved by older versions.
    var providerID: String?
    var providerURL: String
    var mediaType: String
    var watchTypeRaw: Int // WatchType.rawValue; -1 = not in library
    var isFavorite: Bool = false
    var lastEpisodeData: String?
    var lastSeason: Int?
    var lastEpisode: Int?
    /// Edition (sub/dub) of the resume pointer; nil for old rows and movies.
    var lastAudio: String?
    var progressSeconds: Double
    var totalDurationSeconds: Double
    var lastUpdated: Date
    /// When the entry entered the library ("Date Added" sort). New property
    /// with a default — SwiftData lightweight-migrates existing stores.
    var createdAt: Date = Date()
    /// Release year the provider reports (with `releaseDate`, the "Release
    /// Date" sort; also the auto-merge key, ADR-0020); nil until a
    /// details page or search result that carries one has been seen.
    var releaseYear: Int?
    /// Day of release (movies) or first airing (series), from TMDB or the
    /// provider's episode dates; nil while only the year is known. The
    /// Release Date sort reads this first, then `releaseYear`. TMDB never
    /// writes `releaseYear`: auto-merge (ADR-0020) keys on the provider's.
    var releaseDate: Date?
    var runtimeMinutes: Int?
    var imdbID: String?
    /// TMDB's ID in its movie or TV catalog (which one follows `mediaType`).
    var tmdbID: Int?
    /// Background enrichment bookkeeping (`LibraryMetadataHydrator`): when the
    /// provider's details were last absorbed, when TMDB was asked (matched or
    /// not), and the backoff after failed attempts. Local only, not backed up.
    var providerMetadataAt: Date?
    var tmdbCheckedAt: Date?
    /// When the provider's details were last read for `TitleFacts` (ADR-0027).
    var factsAt: Date?
    var metadataFailures: Int = 0
    var metadataRetryAt: Date?
    /// Place in the user's hand-arranged order ("Custom Order" sort) of the
    /// title's watch-status collection and of Favorites; lower comes first,
    /// nil = not placed yet (shown first, newest first).
    var sortPosition: Double?
    var favoriteSortPosition: Double?
    /// Episodes the provider listed at the last check (Phase 6 new-episode
    /// badges). 0 = never checked.
    var knownEpisodeCount: Int = 0
    /// Episodes that appeared since the user last opened the title.
    var newEpisodeCount: Int = 0
    var lastEpisodeCheck: Date?
    /// Personal note and 1–5 star rating (0 = unrated).
    var userNote: String?
    var userRating: Int = 0
    /// Notes on single episodes or moments (`SceneNotes`, JSON); empty when none.
    var sceneNotesData: String = ""
    /// Missing dates mean legacy/unknown order; migration never invents edits.
    var noteUpdatedAt: Date?
    var ratingUpdatedAt: Date?
    var favoriteUpdatedAt: Date?
    var watchTypeUpdatedAt: Date?
    var progressUpdatedAt: Date?
    /// The entry this source was merged into (ADR-0020); nil for a title's
    /// primary source or a standalone entry. A merged source keeps its own
    /// progress, history and playback settings; its title-level state lives
    /// on the primary.
    var mergedIntoID: String?
    /// The user took this source out of its title: it is never merged again
    /// on its own, only when the user merges it.
    var keptSeparate: Bool = false
    /// The poster the user chose for this title (ADR-0025): a
    /// `cloudstream-poster:<id>` reference to the copy kept in the profile's
    /// poster folder. nil shows the provider's `posterURL`. Refreshes never
    /// change it; only Change Poster and Use Default Poster do.
    var customPosterRef: String?
    /// Where the chosen poster came from when it is a public https image
    /// (TMDB, say), so a restore on another Mac can download it again.
    /// nil for a file, a paste or a Gallery still: backups carry a copy.
    var customPosterSourceURL: String?
    var customPosterUpdatedAt: Date?

    init(
        id: String,
        title: String,
        posterURL: String? = nil,
        bannerURL: String? = nil,
        providerName: String,
        providerID: String? = nil,
        providerURL: String,
        mediaType: String,
        watchType: WatchType? = nil,
        isFavorite: Bool = false
    ) {
        self.id = id
        self.title = title
        self.posterURL = posterURL
        self.bannerURL = bannerURL
        self.providerName = providerName
        self.providerID = providerID
        if mediaType == "Download", LibraryIdentity.downloadID(from: id) != nil {
            self.providerID = nil
            self.identityVersion = LibraryIdentity.version
            self.identityResolution = "local_download"
        } else if let providerID, !providerID.isEmpty,
           id == LibraryIdentity.remote(providerID: providerID, url: providerURL) {
            self.identityVersion = LibraryIdentity.version
            self.identityResolution = "resolved"
        } else if providerID != nil { self.identityResolution = "resolved_legacy" }
        self.providerURL = providerURL
        self.mediaType = mediaType
        self.watchTypeRaw = watchType?.rawValue ?? -1
        self.isFavorite = isFavorite
        self.progressSeconds = 0
        self.totalDurationSeconds = 0
        self.lastUpdated = Date()
        self.createdAt = Date()
    }

    /// Local ownership is a separate namespace, never a remote installation ID.
    @Transient var downloadRecordID: UUID? {
        mediaType == "Download" ? LibraryIdentity.downloadID(from: id) : nil
    }

    /// Whether a provider page exists for this title. A downloaded file played
    /// from Downloads is known only by its path.
    @Transient var hasDetailsPage: Bool { mediaType != "Download" }

    /// Provider reference for daemon requests: the stable ID when known.
    @Transient var providerKey: String { providerID ?? providerName }

    @Transient var watchType: WatchType? {
        get { WatchType(rawValue: watchTypeRaw) }
        set {
            let raw = newValue?.rawValue ?? -1
            // A place among one collection's titles means nothing in another.
            if raw != watchTypeRaw { sortPosition = nil }
            watchTypeRaw = raw
        }
    }

    /// The poster cards show: the user's choice, else the provider's.
    var displayPosterURL: String? { customPosterRef ?? posterURL }

    /// nil when the total duration is unknown — a progress fraction against
    /// an unknown length is not a fraction.
    var displayProgress: Double? {
        guard totalDurationSeconds > 0 else { return nil }
        return min(1, progressSeconds / totalDurationSeconds)
    }

    /// nil when unknown; sub-minute remains render as "<1m" instead of the
    /// dishonest "0m".
    var remainingLabel: String? {
        guard totalDurationSeconds > 0, totalDurationSeconds.isFinite, progressSeconds.isFinite else { return nil }
        let remaining = max(0, totalDurationSeconds - progressSeconds)
        let minutes = Int(min(remaining / 60, Double(Int32.max)))
        if minutes == 0 { return "<1m" }
        if minutes >= 60 {
            return "\(minutes / 60)h \(minutes % 60)m"
        }
        return "\(minutes)m"
    }
}

extension StoredMediaItem {
    /// "S2 · E5" for the last watched episode (the format the title page,
    /// history and player use), nil before any episode was played.
    var episodePositionLabel: String? {
        guard let lastSeason, let lastEpisode else { return nil }
        return "S\(lastSeason) · E\(lastEpisode)"
    }

    /// Card subtitle: the episode position, else the media type.
    var cardSubtitle: String? { episodePositionLabel ?? MediaTypeDisplay.name(for: mediaType) }
}
