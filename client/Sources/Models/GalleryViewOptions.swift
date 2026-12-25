import Foundation

// Kept free of other app types: the isolated preferences tests
// (scripts/test_swift_core.sh backup) compile it with UserPreferences.

// MARK: - Gallery view options (ADR-0024, redesign)

/// What the Gallery tab shows: every still, or the boards.
enum GallerySection: String, CaseIterable, Identifiable, Codable, Sendable {
    case stills
    case boards

    var id: String { rawValue }
    var title: String {
        switch self {
        case .stills: "Stills"
        case .boards: "Boards"
        }
    }
}

/// How stills are laid out.
enum GalleryLayout: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Justified rows that keep each frame's shape.
    case rows
    /// Columns of even width, each still at its own height.
    case columns
    /// Tiles of one size.
    case grid

    var id: String { rawValue }
    var title: String {
        switch self {
        case .rows: "Rows"
        case .columns: "Columns"
        case .grid: "Grid"
        }
    }
    var symbol: String {
        switch self {
        case .rows: "rectangle.3.group"
        case .columns: "rectangle.split.3x1"
        case .grid: "square.grid.2x2"
        }
    }
}

/// Sections the stills are split into.
enum GalleryGrouping: String, CaseIterable, Identifiable, Codable, Sendable {
    /// One run of stills, no headings.
    case flat
    case film
    case ratio
    case month
    case tag

    var id: String { rawValue }
    var title: String {
        switch self {
        case .flat: "None"
        case .film: "Film"
        case .ratio: "Aspect Ratio"
        case .month: "Month Saved"
        case .tag: "Tag"
        }
    }
}

enum GallerySort: String, CaseIterable, Identifiable, Codable, Sendable {
    /// When the still was saved (on a board: when it was added there).
    case added
    case filmName
    case filmYear
    /// The film's name, then where in it the frame was taken.
    case moment
    case ratio
    /// By the hue of the frame's main colour.
    case colour

    var id: String { rawValue }
    var title: String {
        switch self {
        case .added: "Date Added"
        case .filmName: "Film Name"
        case .filmYear: "Film Year"
        case .moment: "Moment in Film"
        case .ratio: "Aspect Ratio"
        case .colour: "Colour"
        }
    }

    /// Menu labels for the natural direction and its reverse.
    var directionTitles: (natural: String, reversed: String) {
        switch self {
        case .added, .filmYear: ("Newest First", "Oldest First")
        case .filmName: ("A to Z", "Z to A")
        case .moment: ("Earliest First", "Latest First")
        case .ratio: ("Widest First", "Narrowest First")
        case .colour: ("Red to Violet", "Violet to Red")
        }
    }
}

/// Where a still came from.
enum GalleryKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case film
    case series
    /// A title's poster.
    case poster
    case backdrop
    case logo
    case image

    var id: String { rawValue }
    var title: String {
        switch self {
        case .film: "Films"
        case .series: "Series"
        case .poster: "Posters"
        case .backdrop: "Backdrops"
        case .logo: "Title Logos"
        case .image: "Imported Images"
        }
    }

}

/// Whether a still sits on any board.
enum GalleryBoardFilter: String, CaseIterable, Identifiable, Codable, Sendable {
    case onBoard
    case notOnBoard

    var id: String { rawValue }
    var title: String {
        switch self {
        case .onBoard: "On a Board"
        case .notOnBoard: "Not on a Board"
        }
    }
}

/// What the Gallery tab and each board page remember between visits, as
/// library pages do (`UserPreferences.galleryViewOptions`).
struct GalleryViewOptions: Codable, Equatable, Sendable {
    /// Gallery tab only.
    var section: GallerySection = .stills
    var layout: GalleryLayout = .rows
    var grouping: GalleryGrouping = .flat
    var sort: GallerySort = .added
    var reversed = false
    /// A ratio label ("2.39:1").
    var ratio: String?
    var tag: String?
    var kind: GalleryKind?
    /// Gallery tab only.
    var boardFilter: GalleryBoardFilter?
    /// Scales cards; 1 is the standard size.
    var cardSize: Double = 1

    static let cardSizeRange: ClosedRange<Double> = 0.6...1.6

    init() {}

    /// The key for the Gallery tab or one board's page.
    static func key(boardID: String?) -> String {
        boardID.map { "board:" + $0 } ?? "all"
    }

    var isFiltered: Bool { ratio != nil || tag != nil || kind != nil || boardFilter != nil }

    /// Card size, kept inside the range.
    var scale: Double { min(Self.cardSizeRange.upperBound, max(Self.cardSizeRange.lowerBound, cardSize)) }

    /// Only what changes which stills show and in what order: switching the
    /// layout or the size must not read the gallery again.
    var arrangement: Self {
        var value = self
        value.layout = .rows
        value.cardSize = 1
        return value
    }

    mutating func clearFilters() {
        ratio = nil
        tag = nil
        kind = nil
        boardFilter = nil
    }

    /// Tolerant: a value this build does not know falls back to its default.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        section = (try? container.decode(GallerySection.self, forKey: .section)) ?? .stills
        layout = (try? container.decode(GalleryLayout.self, forKey: .layout)) ?? .rows
        grouping = (try? container.decode(GalleryGrouping.self, forKey: .grouping)) ?? .flat
        sort = (try? container.decode(GallerySort.self, forKey: .sort)) ?? .added
        reversed = (try? container.decode(Bool.self, forKey: .reversed)) ?? false
        ratio = try? container.decodeIfPresent(String.self, forKey: .ratio)
        tag = try? container.decodeIfPresent(String.self, forKey: .tag)
        kind = try? container.decodeIfPresent(GalleryKind.self, forKey: .kind)
        boardFilter = try? container.decodeIfPresent(GalleryBoardFilter.self, forKey: .boardFilter)
        cardSize = (try? container.decode(Double.self, forKey: .cardSize)) ?? 1
    }
}
