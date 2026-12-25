import Foundation
import SwiftData

/// A board in the shot gallery (ADR-0024), such as "Symmetry". Boards nest:
/// `parentID` is the board it sits in, nil at the top level. Boards belong to
/// the profile whose store they live in.
@Model
final class GalleryBoard {
    @Attribute(.unique) var id: String
    var name: String
    /// The board this one sits in; nil for a top-level board.
    var parentID: String?
    var createdAt: Date
    /// Order among its siblings; lower comes first.
    var sortPosition: Double
    /// The still the person chose to lead the board's cover; nil for the
    /// newest stills. Ignored once that still leaves the board.
    var coverStillID: String? = nil

    init(id: String = UUID().uuidString, name: String, parentID: String?, createdAt: Date = Date(), sortPosition: Double) {
        self.id = id
        self.name = name
        self.parentID = parentID
        self.createdAt = createdAt
        self.sortPosition = sortPosition
    }
}

/// One frame saved from the player. The image lives in the profile's gallery
/// folder (`GalleryFiles`); the row keeps what is needed to show it and to
/// play the film again from that moment, so it outlives the title leaving
/// the library.
@Model
final class GalleryStill {
    @Attribute(.unique) var id: String
    var capturedAt: Date
    /// Pixel size of the saved frame.
    var pixelWidth: Int
    var pixelHeight: Int
    var title: String
    var year: Int?
    var mediaType: String
    var posterURL: String?
    var providerName: String
    var providerID: String?
    var providerURL: String
    /// Episode identity; nil for a film.
    var episodeData: String?
    var season: Int?
    var episode: Int?
    var episodeName: String?
    /// Edition (sub/dub) of the episode.
    var audio: String?
    /// The download the frame was taken from, when it played from a file
    /// in Downloads; it plays from that file again.
    var localDownloadID: String?
    /// Where in the film or episode the frame was taken, in seconds.
    var positionSeconds: Double
    /// The person's own tags, one per line (`GalleryPolicy.tagList`).
    var tagList: String = ""
    /// Main colours, most common first: "#RRGGBB,#RRGGBB" (`GalleryPolicy`).
    var paletteData: String = ""
    /// Black bars were cut from the saved frame; the size is the picture's.
    var barsTrimmed: Bool = false
    /// From TMDB, in builds with a key; names joined with ", ". Empty when
    /// unknown.
    var director: String = ""
    var cinematographer: String = ""
    /// When TMDB was last asked for the credits; nil when never.
    var creditsCheckedAt: Date?
    /// The person's own note on the frame (lighting, lens, blocking); empty when none.
    var note: String = ""

    init(id: String = UUID().uuidString, capture: GalleryCapture, pixelWidth: Int, pixelHeight: Int,
         palette: [UInt32] = [], barsTrimmed: Bool = false, capturedAt: Date = Date()) {
        self.id = id
        self.capturedAt = capturedAt
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        title = capture.title
        year = capture.year
        mediaType = capture.mediaType
        posterURL = capture.posterURL
        providerName = capture.providerName
        providerID = capture.providerID
        providerURL = capture.providerURL
        episodeData = capture.episodeData
        season = capture.season
        episode = capture.episode
        episodeName = capture.episodeName
        audio = capture.audio
        localDownloadID = capture.localDownloadID
        positionSeconds = capture.positionSeconds
        paletteData = GalleryPolicy.paletteData(palette)
        self.barsTrimmed = barsTrimmed
    }
}

/// One still on one board. A still can sit on any number of boards; a still
/// on none is Unsorted.
@Model
final class GalleryBoardEntry {
    /// `GalleryBoardEntry.key(boardID:stillID:)`.
    @Attribute(.unique) var id: String
    var boardID: String
    var stillID: String
    var addedAt: Date

    init(boardID: String, stillID: String, addedAt: Date = Date()) {
        id = Self.key(boardID: boardID, stillID: stillID)
        self.boardID = boardID
        self.stillID = stillID
        self.addedAt = addedAt
    }

    static func key(boardID: String, stillID: String) -> String { boardID + "|" + stillID }
}

/// The pictures of a title that go in the gallery beside its frames. The
/// raw value is the still's media type and what the gallery calls it.
enum TitleArtwork: String, CaseIterable, Sendable {
    case poster = "Poster"
    /// The wide picture behind a title page's top.
    case backdrop = "Backdrop"
    /// The title drawn as artwork, usually on a transparent ground.
    case logo = "Title Logo"
}

/// What the player knows about a frame when it is saved: plain values, taken
/// at the key press, so a later episode change cannot mislabel the still.
struct GalleryCapture: Equatable, Sendable {
    var title: String
    var year: Int?
    var mediaType: String
    var posterURL: String?
    var providerName: String
    var providerID: String?
    var providerURL: String
    var episodeData: String?
    var season: Int?
    var episode: Int?
    var episodeName: String?
    var audio: String?
    var localDownloadID: String?
    var positionSeconds: Double

    /// An image brought in from outside the gallery: an old screenshot whose
    /// name gave its title and moment, or any other picture. Nothing to play.
    init(importedTitle title: String, season: Int? = nil, episode: Int? = nil, positionSeconds: Double = 0) {
        self.title = title
        year = nil
        mediaType = GalleryPolicy.importedMediaType
        posterURL = nil
        providerName = ""
        providerID = nil
        providerURL = ""
        episodeData = nil
        self.season = season
        self.episode = episode
        episodeName = nil
        audio = nil
        localDownloadID = nil
        self.positionSeconds = GalleryPolicy.position(positionSeconds)
    }

    /// A title's poster: its name, year and provider, nothing to play.
    init(poster details: DetailsDto, imageURL: String) {
        self.init(artwork: .poster, of: details)
        posterURL = imageURL
    }

    /// A picture of a title. Whichever it is, the still remembers the
    /// title's poster, which stands for the title beside it.
    init(artwork: TitleArtwork, of details: DetailsDto) {
        self.init(importedTitle: details.name)
        year = details.year
        mediaType = artwork.rawValue
        posterURL = details.posterUrl
        providerName = details.provider
        providerID = details.providerId
    }

    /// `resumable` false (a trailer) keeps the title for the caption but
    /// nothing to play from.
    init(details: DetailsDto, episode: EpisodeDto?, positionSeconds: Double, resumable: Bool = true) {
        title = details.name
        year = details.year
        mediaType = details.type
        posterURL = details.posterUrl
        providerName = details.provider
        providerID = details.providerId
        providerURL = resumable ? details.url : ""
        episodeData = episode?.data
        season = episode?.season
        self.episode = episode?.episode
        episodeName = episode?.name
        audio = episode?.audio
        localDownloadID = resumable ? details.localDownloadID?.uuidString : nil
        self.positionSeconds = GalleryPolicy.position(positionSeconds)
    }
}

/// A still as views show it: plain values, safe to keep across saves.
struct GalleryStillSummary: Identifiable, Hashable, Sendable {
    let id: String
    let capturedAt: Date
    let pixelWidth: Int
    let pixelHeight: Int
    let title: String
    let year: Int?
    let mediaType: String
    let posterURL: String?
    let providerName: String
    let providerID: String?
    let providerURL: String
    let episodeData: String?
    let season: Int?
    let episode: Int?
    let episodeName: String?
    let audio: String?
    let localDownloadID: String?
    let positionSeconds: Double
    let tags: [String]
    /// "#RRGGBB", most common first.
    let palette: [String]
    let barsTrimmed: Bool
    /// Empty when unknown.
    let director: String
    let cinematographer: String
    let creditsChecked: Bool
    /// Empty when none.
    var note: String = ""

    init(_ still: GalleryStill) {
        id = still.id
        capturedAt = still.capturedAt
        pixelWidth = still.pixelWidth
        pixelHeight = still.pixelHeight
        title = still.title
        year = still.year
        mediaType = still.mediaType
        posterURL = still.posterURL
        providerName = still.providerName
        providerID = still.providerID
        providerURL = still.providerURL
        episodeData = still.episodeData
        season = still.season
        episode = still.episode
        episodeName = still.episodeName
        audio = still.audio
        localDownloadID = still.localDownloadID
        positionSeconds = still.positionSeconds
        tags = GalleryPolicy.tags(from: still.tagList)
        palette = GalleryPolicy.palette(from: still.paletteData)
        barsTrimmed = still.barsTrimmed
        director = still.director
        cinematographer = still.cinematographer
        creditsChecked = still.creditsCheckedAt != nil
        note = still.note
    }

    /// "Directed by Denis Villeneuve · Shot by Bradford Young"; nil when
    /// neither is known.
    var creditsLine: String? {
        var parts: [String] = []
        if !director.isEmpty { parts.append("Directed by \(director)") }
        if !cinematographer.isEmpty { parts.append("Shot by \(cinematographer)") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Width over height; nil when the size is unknown.
    var aspectRatio: Double? {
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }
        return Double(pixelWidth) / Double(pixelHeight)
    }

    /// "S1 · E4", "E4" or nil.
    var episodeLabel: String? {
        guard let episode else { return nil }
        return season.map { "S\($0) · E\(episode)" } ?? "E\(episode)"
    }

    /// "2.39:1"; nil when the size is unknown.
    var ratioLabel: String? { StillAnalysis.ratio(width: pixelWidth, height: pixelHeight)?.label }

    /// "Scope", when the ratio is a standard one with a name.
    var ratioName: String? { StillAnalysis.ratio(width: pixelWidth, height: pixelHeight)?.name }

    /// "1:02:15" or "4:05".
    var timestamp: String { GalleryPolicy.timestamp(positionSeconds) }

    /// Which picture of its title this is; nil for a frame or an import.
    var artwork: TitleArtwork? { TitleArtwork(rawValue: mediaType) }

    /// "1:02:15" for a frame; "Poster", "Backdrop" or "Title Logo" for a
    /// title's picture, which has no moment.
    var momentLabel: String { artwork?.rawValue ?? timestamp }

    /// "Arrival (2016)", "Dark · S1 · E4".
    var caption: String {
        var parts = [year.map { "\(title) (\($0))" } ?? title]
        if let episodeLabel { parts.append(episodeLabel) }
        return parts.joined(separator: " · ")
    }

    /// Live channels have no moment to go back to; downloads play their file.
    var canPlayFromHere: Bool {
        PlaybackKind.catalogue(mediaType) != .live && (localDownloadID != nil || !providerURL.isEmpty)
    }

    /// Matches the window's filter field: title, episode name, year, a tag,
    /// the ratio ("2.39", "Scope"), the director or the cinematographer.
    /// "#noir" looks at tags only.
    func matches(_ filter: String) -> Bool {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        if query.hasPrefix("#") {
            let tag = query.dropFirst().trimmingCharacters(in: .whitespaces)
            return tag.isEmpty ? !tags.isEmpty : tags.contains { $0.localizedCaseInsensitiveContains(tag) }
        }
        let fields = [title, episodeName ?? "", year.map(String.init) ?? "", ratioLabel ?? "", ratioName ?? "",
                      director, cinematographer] + tags
        return fields.contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

/// A board as views show it.
struct GalleryBoardSummary: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let parentID: String?
    /// Stills directly on this board.
    let stillCount: Int
    /// Boards directly inside this one.
    let boardCount: Int
    /// Up to three stills for the board's collage cover, the large one
    /// first: the chosen cover, then the newest. A board with no stills of
    /// its own shows the newest from the boards inside it.
    let collageStillIDs: [String]
    /// The still chosen with Use as Cover, while it is still on the board.
    let pinnedCoverID: String?
    /// How deep it sits, 0 at the top level (set in tree listings only).
    var depth: Int = 0

    init(id: String, name: String, parentID: String?, stillCount: Int, boardCount: Int,
         collageStillIDs: [String], pinnedCoverID: String? = nil) {
        self.id = id
        self.name = name
        self.parentID = parentID
        self.stillCount = stillCount
        self.boardCount = boardCount
        self.collageStillIDs = collageStillIDs
        self.pinnedCoverID = pinnedCoverID
    }

    /// The large still of the cover.
    var coverStillID: String? { collageStillIDs.first }
}

/// Shared gallery rules, without SwiftData.
enum GalleryPolicy {
    static let maxNameLength = LibraryPagePolicy.maxNameLength
    /// Longest note a still keeps, in characters.
    static let maxNoteLength = 4_000
    /// Deepest a board may sit, counting the top level as 1. Deep enough for
    /// any filing; a bound keeps every path walk finite.
    static let maxDepth = 12

    static func normalizedName(_ raw: String) -> String? {
        LibraryPagePolicy.normalizedName(raw)
    }

    /// Stills a board's collage cover shows.
    static let collageSize = 3

    /// The collage: the chosen cover first, when there is one, then the
    /// newest stills, without repeats.
    static func collage(pinned: String?, newest: [String], limit: Int = collageSize) -> [String] {
        var result: [String] = []
        for id in [pinned].compactMap({ $0 }) + newest where !result.contains(id) {
            guard result.count < limit else { break }
            result.append(id)
        }
        return result
    }

    /// The media type of an image imported from outside the gallery.
    static let importedMediaType = "Image"

    /// Where to fetch a title's picture from, best first: the largest copy the host
    /// is known to serve, then the address as given. TMDB's sized paths
    /// ("/t/p/w500/") have an "original"; IMDb-style Amazon images drop
    /// their size suffix ("._V1_SX300.jpg" to "._V1_.jpg").
    static func posterCandidates(_ address: String) -> [String] {
        guard var components = URLComponents(string: address), let host = components.host?.lowercased() else { return [address] }
        var best: String?
        if host == "image.tmdb.org" {
            let parts = components.path.split(separator: "/", omittingEmptySubsequences: false)
            // ["", "t", "p", "w500", "file.jpg"]
            if parts.count >= 5, parts[1] == "t", parts[2] == "p", parts[3] != "original" {
                var upgraded = parts
                upgraded[3] = "original"
                components.path = upgraded.joined(separator: "/")
                best = components.string
            }
        } else if host.hasSuffix("media-amazon.com") || host.hasSuffix("images-amazon.com") {
            let path = components.path
            if let range = path.range(of: #"\._V1_[^/]*\.(jpg|jpeg|png)$"#, options: [.regularExpression, .caseInsensitive]) {
                let ext = path[range].split(separator: ".").last.map(String.init) ?? "jpg"
                let upgraded = path.replacingCharacters(in: range, with: "._V1_.\(ext)")
                if upgraded != path {
                    components.path = upgraded
                    best = components.string
                }
            }
        }
        return [best, address].compactMap { $0 }.reduce(into: []) { list, item in if !list.contains(item) { list.append(item) } }
    }

    /// Longest a tag may be.
    static let maxTagLength = 40
    /// Most tags one still may carry.
    static let maxTagsPerStill = 30

    /// A tag as typed, cleaned: one line, spaces collapsed, no leading "#".
    /// nil when nothing is left.
    static func normalizedTag(_ raw: String) -> String? {
        let words = raw.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        var tag = words.joined(separator: " ")
        while tag.hasPrefix("#") { tag.removeFirst() }
        tag = String(tag.trimmingCharacters(in: .whitespaces).prefix(maxTagLength))
            .trimmingCharacters(in: .whitespaces)
        return tag.isEmpty ? nil : tag
    }

    /// Cleaned tags in their order, each once (ignoring case), at most
    /// `maxTagsPerStill`.
    static func cleanTags(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in tags {
            guard let tag = normalizedTag(raw), seen.insert(tag.lowercased()).inserted else { continue }
            result.append(tag)
            if result.count == maxTagsPerStill { break }
        }
        return result
    }

    static func tagList(_ tags: [String]) -> String {
        cleanTags(tags).joined(separator: "\n")
    }

    static func tags(from list: String) -> [String] {
        list.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    static func paletteData(_ colours: [UInt32]) -> String {
        colours.map(StillAnalysis.hex).joined(separator: ",")
    }

    /// The "#RRGGBB" colours of a stored palette, skipping anything else.
    static func palette(from data: String) -> [String] {
        data.split(separator: ",").map(String.init).filter { colour in
            colour.count == 7 && colour.hasPrefix("#") && colour.dropFirst().allSatisfy(\.isHexDigit)
        }
    }

    /// Latest moment a still can have, in seconds: two days, longer than any
    /// film or broadcast recording.
    static let maxPositionSeconds: Double = 172_800

    /// A still's moment as kept: 0 when it can't be one.
    static func position(_ seconds: Double) -> Double {
        seconds.isFinite && (0...maxPositionSeconds).contains(seconds) ? seconds : 0
    }

    static func timestamp(_ seconds: Double) -> String {
        // Int(_:) traps on NaN, infinity and out-of-range values.
        let total = seconds.isFinite ? Int(min(max(seconds, 0), Double(Int32.max)).rounded(.down)) : 0
        let (hours, minutes, secs) = (total / 3600, total / 60 % 60, total % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs) : String(format: "%d:%02d", minutes, secs)
    }
}
