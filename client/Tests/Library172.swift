import Foundation
import SwiftData

/// The library's models as CloudStream 1.7.2 stored them. Never edited: a
/// store made with them stands for the one on a user's Mac. When a release
/// changes a stored property, freeze that release's models beside these.
enum Library172 {
    static let models: [any PersistentModel.Type] = [
        StoredMediaItem.self,
        DownloadRecord.self,
        EpisodeProgress.self,
        TitlePlaybackPrefs.self,
        LearnedSource.self,
        LibraryMigrationRecord.self,
        LibraryPage.self,
        LibraryPageEntry.self,
        GalleryBoard.self,
        GalleryStill.self,
        GalleryBoardEntry.self,
        TitleFacts.self,
        TitleSignal.self,
    ]

    @Model
    final class StoredMediaItem {
        @Attribute(.unique) var id: String = ""
        var identityVersion: Int = 0
        var legacyItemID: String?
        var identityResolution: String = "legacy"
        var title: String = ""
        var posterURL: String?
        var bannerURL: String?
        var providerName: String = ""
        var providerID: String?
        var providerURL: String = ""
        var mediaType: String = ""
        var watchTypeRaw: Int = 0
        var isFavorite: Bool = false
        var lastEpisodeData: String?
        var lastSeason: Int?
        var lastEpisode: Int?
        var lastAudio: String?
        var progressSeconds: Double = 0
        var totalDurationSeconds: Double = 0
        var lastUpdated: Date = Date()
        var createdAt: Date = Date()
        var releaseYear: Int?
        var releaseDate: Date?
        var runtimeMinutes: Int?
        var imdbID: String?
        var tmdbID: Int?
        var providerMetadataAt: Date?
        var tmdbCheckedAt: Date?
        var factsAt: Date?
        var metadataFailures: Int = 0
        var metadataRetryAt: Date?
        var sortPosition: Double?
        var favoriteSortPosition: Double?
        var knownEpisodeCount: Int = 0
        var newEpisodeCount: Int = 0
        var lastEpisodeCheck: Date?
        var userNote: String?
        var userRating: Int = 0
        var sceneNotesData: String = ""
        var noteUpdatedAt: Date?
        var ratingUpdatedAt: Date?
        var favoriteUpdatedAt: Date?
        var watchTypeUpdatedAt: Date?
        var progressUpdatedAt: Date?
        var mergedIntoID: String?
        var keptSeparate: Bool = false
        var customPosterRef: String?
        var customPosterSourceURL: String?
        var customPosterUpdatedAt: Date?
        init() {}
    }

    @Model
    final class DownloadRecord {
        @Attribute(.unique) var id: UUID = UUID()
        var title: String = ""
        var episodeLabel: String = ""
        var provider: String = ""
        var providerID: String?
        var episodeData: String = ""
        var destinationPath: String = ""
        var statusRaw: Int = 0
        var bytesWritten: Int64 = 0
        var durationSeconds: Double?
        var failureReason: String?
        var createdAt: Date = Date()
        var completedAt: Date?
        var preferredSource: String?
        var originProfileID: UUID?
        var deletionRequestedAt: Date?
        init() {}
    }

    @Model
    final class EpisodeProgress {
        @Attribute(.unique) var id: String = ""
        var itemID: String = ""
        var episodeData: String = ""
        var season: Int?
        var episode: Int?
        var positionSeconds: Double = 0
        var durationSeconds: Double = 0
        var watched: Bool = false
        var updatedAt: Date = Date()
        var kind: String = "episode"
        var audio: String?
        init() {}
    }

    @Model
    final class TitlePlaybackPrefs {
        @Attribute(.unique) var itemID: String = ""
        var audioLanguage: String?
        var audioTrackKey: String?
        var subtitleLanguage: String?
        var subtitlesOff: Bool = false
        var subtitleDelay: Double = 0
        var speed: Double = 1
        var introStart: Double?
        var introEnd: Double?
        var source: String?
        var sourceQuality: Int?
        var updatedAt: Date = Date()
        init() {}
    }

    @Model
    final class LearnedSource {
        @Attribute(.unique) var id: String = ""
        var itemID: String = ""
        var providerKey: String = ""
        var sourceKey: String = ""
        var host: String?
        var quality: Int?
        var score: Double = 0
        var events: Int = 0
        var updatedAt: Date = Date()
        init() {}
    }

    @Model
    final class LibraryMigrationRecord {
        @Attribute(.unique) var name: String = ""
        var completedAt: Date = Date()
        var recoverySnapshotPath: String?
        var schemaRecoverySnapshotPath: String?
        var keyMappingData: Data = Data()
        var unresolvedCount: Int = 0
        init() {}
    }

    @Model
    final class LibraryPage {
        @Attribute(.unique) var id: String = ""
        var name: String = ""
        var createdAt: Date = Date()
        var sortPosition: Double = 0
        var pageDescription: String = ""
        init() {}
    }

    @Model
    final class LibraryPageEntry {
        @Attribute(.unique) var id: String = ""
        var pageID: String = ""
        var itemID: String = ""
        var title: String = ""
        var posterURL: String?
        var bannerURL: String?
        var providerName: String = ""
        var providerID: String?
        var providerURL: String = ""
        var mediaType: String = ""
        var episodeData: String?
        var season: Int?
        var episode: Int?
        var episodeName: String?
        var episodeThumbnailURL: String?
        var audio: String?
        var addedAt: Date = Date()
        var sortPosition: Double?
        init() {}
    }

    @Model
    final class GalleryBoard {
        @Attribute(.unique) var id: String = ""
        var name: String = ""
        var parentID: String?
        var createdAt: Date = Date()
        var sortPosition: Double = 0
        var coverStillID: String?
        init() {}
    }

    @Model
    final class GalleryStill {
        @Attribute(.unique) var id: String = ""
        var capturedAt: Date = Date()
        var pixelWidth: Int = 0
        var pixelHeight: Int = 0
        var title: String = ""
        var year: Int?
        var mediaType: String = ""
        var posterURL: String?
        var providerName: String = ""
        var providerID: String?
        var providerURL: String = ""
        var episodeData: String?
        var season: Int?
        var episode: Int?
        var episodeName: String?
        var audio: String?
        var localDownloadID: String?
        var positionSeconds: Double = 0
        var tagList: String = ""
        var paletteData: String = ""
        var barsTrimmed: Bool = false
        var director: String = ""
        var cinematographer: String = ""
        var creditsCheckedAt: Date?
        var note: String = ""
        init() {}
    }

    @Model
    final class GalleryBoardEntry {
        @Attribute(.unique) var id: String = ""
        var boardID: String = ""
        var stillID: String = ""
        var addedAt: Date = Date()
        init() {}
    }

    @Model
    final class TitleFacts {
        @Attribute(.unique) var itemID: String = ""
        var genreList: String = ""
        var peopleList: String = ""
        var plot: String?
        var score: Int?
        var contentRating: String?
        var backdropURL: String?
        var logoURL: String?
        var tmdbLogoPath: String?
        var tmdbLogoAt: Date?
        var showStatus: String?
        var similarList: String = ""
        var plotVector: Data?
        var updatedAt: Date = Date()
        init() {}
    }

    @Model
    final class TitleSignal {
        @Attribute(.unique) var itemID: String = ""
        var opens: Int = 0
        var lastOpened: Date?
        var shownScore: Double = 0
        var shownDay: Int = 0
        var shownAt: Date?
        var dismissedAt: Date?
        var name: String = ""
        var mediaType: String = ""
        var year: Int?
        var runtimeMinutes: Int?
        var posterURL: String?
        var posterHeadersData: String = ""
        var providerName: String = ""
        var providerID: String?
        var url: String = ""
        init() {}
    }
}
