import Foundation

/// What lists sort and filter titles by: a saved title, or the copy of its
/// values the library keeps (`SavedTitle`).
protocol LibraryTitle {
    var id: String { get }
    var title: String { get }
    var userNote: String? { get }
    var mediaType: String { get }
    var providerName: String { get }
    var lastUpdated: Date { get }
    var createdAt: Date { get }
    var releaseDate: Date? { get }
    var releaseYear: Int? { get }
    var userRating: Int { get }
    var newEpisodeCount: Int { get }
    var sortPosition: Double? { get }
    var favoriteSortPosition: Double? { get }
}

extension StoredMediaItem: LibraryTitle {}

/// One title of the open library with the values lists, counts and passes
/// over the whole library ask for.
///
/// Reading a title from SwiftData builds it anew every time (about half a
/// millisecond each), and a view that reads a model's properties also
/// observes that model. Over a whole library either one held the window up,
/// so `LibraryStore` reads the titles once and keeps these current as it saves.
final class SavedTitle: LibraryTitle {
    let item: StoredMediaItem
    let id: String
    let title: String
    let userNote: String?
    let mediaType: String
    let posterURL: String?
    let bannerURL: String?
    let providerName: String
    let providerID: String?
    let providerURL: String
    let watchTypeRaw: Int
    let isFavorite: Bool
    let isInProgress: Bool
    let mergedIntoID: String?
    let keptSeparate: Bool
    let lastUpdated: Date
    let createdAt: Date
    let releaseDate: Date?
    let releaseYear: Int?
    let userRating: Int
    let newEpisodeCount: Int
    let sortPosition: Double?
    let favoriteSortPosition: Double?
    /// Whether the background fill may still have something to ask its
    /// provider, or TMDB (`LibraryStore.titlesNeedingMetadata`).
    let mayNeedProvider: Bool
    let mayNeedTMDb: Bool

    init(_ item: StoredMediaItem) {
        self.item = item
        id = item.id
        title = item.title
        userNote = item.userNote
        mediaType = item.mediaType
        posterURL = item.posterURL
        bannerURL = item.bannerURL
        providerName = item.providerName
        providerID = item.providerID
        providerURL = item.providerURL
        watchTypeRaw = item.watchTypeRaw
        isFavorite = item.isFavorite
        isInProgress = LibraryStore.isInProgress(item)
        mergedIntoID = item.mergedIntoID
        keptSeparate = item.keptSeparate
        lastUpdated = item.lastUpdated
        createdAt = item.createdAt
        releaseDate = item.releaseDate
        releaseYear = item.releaseYear
        userRating = item.userRating
        newEpisodeCount = item.newEpisodeCount
        sortPosition = item.sortPosition
        favoriteSortPosition = item.favoriteSortPosition
        mayNeedProvider = item.providerMetadataAt == nil || item.factsAt == nil || (item.posterURL ?? "").isEmpty
        mayNeedTMDb = item.tmdbCheckedAt == nil
    }

    /// In one of the lists or Favorites, as a title of its own.
    var isListed: Bool { mergedIntoID == nil && (watchTypeRaw != -1 || isFavorite) }
}

extension Sequence<SavedTitle> {
    /// Most recently used first, as every list reads them.
    func latestFirst() -> [SavedTitle] { sorted { $0.lastUpdated > $1.lastUpdated } }
}
