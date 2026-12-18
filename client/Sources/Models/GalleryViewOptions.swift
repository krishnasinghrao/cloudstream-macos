import Foundation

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
        case .rows: "rectangle.grid.1x2"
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
    case image

    var id: String { rawValue }
    var title: String {
        switch self {
        case .film: "Films"
        case .series: "Series"
        case .image: "Imported Images"
        }
    }

    static func of(_ still: GalleryStillSummary) -> GalleryKind {
        if still.mediaType == GalleryPolicy.importedMediaType { return .image }
        if still.episode != nil || still.episodeData != nil { return .series }
        return .film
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

// MARK: - Arranging stills

/// A section of stills under one heading.
struct GalleryGroup: Identifiable, Equatable, Sendable {
    let id: String
    /// Empty when the stills are not grouped.
    let title: String
    /// A film's poster, for its heading.
    let posterURL: String?
    let stills: [GalleryStillSummary]
}

/// Filtering, sorting and grouping, without SwiftUI (unit-tested).
enum GalleryArrangement {
    /// The stills the options show, in their order. `filed` holds the IDs
    /// of stills on any board; only the board filter reads it.
    static func arranged(_ stills: [GalleryStillSummary], query: String, options: GalleryViewOptions,
                         filed: Set<String>) -> [GalleryStillSummary] {
        sorted(stills.filter { shows($0, query: query, options: options, filed: filed) },
               by: options.sort, reversed: options.reversed)
    }

    static func shows(_ still: GalleryStillSummary, query: String, options: GalleryViewOptions, filed: Set<String>) -> Bool {
        guard still.matches(query) else { return false }
        if let ratio = options.ratio, still.ratioLabel != ratio { return false }
        if let tag = options.tag, !still.tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
            return false
        }
        if let kind = options.kind, GalleryKind.of(still) != kind { return false }
        switch options.boardFilter {
        case .onBoard?: if !filed.contains(still.id) { return false }
        case .notOnBoard?: if filed.contains(still.id) { return false }
        case nil: break
        }
        return true
    }

    /// Stable: stills that compare equal keep the order they came in (the
    /// store's newest first).
    static func sorted(_ stills: [GalleryStillSummary], by sort: GallerySort, reversed: Bool) -> [GalleryStillSummary] {
        let colourKeys: [String: Double] = sort == .colour
            ? Dictionary(stills.map { ($0.id, colourKey($0.palette)) }, uniquingKeysWith: { first, _ in first })
            : [:]
        let indexed = Array(stills.enumerated())
        let ordered = indexed.sorted { left, right in
            var result = compare(left.element, right.element, by: sort, colourKeys: colourKeys)
            if sort == .added { result = compareValues(left.offset, right.offset) }
            if reversed { result = -result }
            if result != 0 { return result < 0 }
            return left.offset < right.offset
        }
        return ordered.map { $0.element }
    }

    /// Negative when `a` comes first in the natural direction.
    private static func compare(_ a: GalleryStillSummary, _ b: GalleryStillSummary, by sort: GallerySort,
                                colourKeys: [String: Double]) -> Int {
        switch sort {
        case .added:
            return 0
        case .filmName:
            return compareTitles(a, b)
        case .filmYear:
            let years = compareValues(b.year ?? -1, a.year ?? -1)
            return years != 0 ? years : compareTitles(a, b)
        case .moment:
            let titles = compareTitles(a, b)
            if titles != 0 { return titles }
            let years = compareValues(a.year ?? -1, b.year ?? -1)
            if years != 0 { return years }
            let seasons = compareValues(a.season ?? 0, b.season ?? 0)
            if seasons != 0 { return seasons }
            let episodes = compareValues(a.episode ?? 0, b.episode ?? 0)
            if episodes != 0 { return episodes }
            return compareValues(a.positionSeconds, b.positionSeconds)
        case .ratio:
            return compareValues(b.aspectRatio ?? 0, a.aspectRatio ?? 0)
        case .colour:
            return compareValues(colourKeys[a.id] ?? 4, colourKeys[b.id] ?? 4)
        }
    }

    private static func compareTitles(_ a: GalleryStillSummary, _ b: GalleryStillSummary) -> Int {
        a.title.localizedStandardCompare(b.title).rawValue
    }

    private static func compareValues<T: Comparable>(_ a: T, _ b: T) -> Int {
        a < b ? -1 : (a > b ? 1 : 0)
    }

    /// Where a palette sorts by colour: the hue (0 red, up to 1) of its
    /// first clearly coloured swatch; then greys, light to dark (2 to 3);
    /// then stills with no palette (4).
    static func colourKey(_ palette: [String]) -> Double {
        let colours = palette.compactMap(hsv)
        if let vivid = colours.first(where: { $0.saturation >= 0.25 && $0.value >= 0.2 }) {
            return vivid.hue
        }
        guard let first = colours.first else { return 4 }
        return 2 + (1 - first.value)
    }

    /// Hue, saturation and value of "#RRGGBB", each 0 to 1 (hue below 1).
    static func hsv(_ hex: String) -> (hue: Double, saturation: Double, value: Double)? {
        guard hex.count == 7, hex.hasPrefix("#"), let packed = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        let red = Double(packed >> 16 & 0xFF) / 255
        let green = Double(packed >> 8 & 0xFF) / 255
        let blue = Double(packed & 0xFF) / 255
        let high = max(red, green, blue)
        let low = min(red, green, blue)
        let delta = high - low
        let saturation = high == 0 ? 0 : delta / high
        guard delta > 0 else { return (0, saturation, high) }
        var hue: Double
        if high == red {
            hue = (green - blue) / delta
        } else if high == green {
            hue = 2 + (blue - red) / delta
        } else {
            hue = 4 + (red - green) / delta
        }
        hue /= 6
        if hue < 0 { hue += 1 }
        return (min(hue, 0.999_999), saturation, high)
    }

    // MARK: Groups

    /// Sections for `stills`, which are already sorted. Films come in the
    /// order of their first still, ratios widest first, months newest first
    /// (oldest first when `oldestMonthFirst`), tags A to Z with untagged
    /// stills last. A still with several tags shows under each.
    static func groups(_ stills: [GalleryStillSummary], by grouping: GalleryGrouping,
                       oldestMonthFirst: Bool = false, calendar: Calendar = .current) -> [GalleryGroup] {
        guard !stills.isEmpty else { return [] }
        switch grouping {
        case .flat:
            return [GalleryGroup(id: "all", title: "", posterURL: nil, stills: stills)]
        case .film:
            return collect(stills, order: nil) { still in
                if GalleryKind.of(still) == .image { return [("image", "Imported Images")] }
                let key = still.title.lowercased() + "|" + (still.year.map(String.init) ?? "")
                return [(key, still.year.map { "\(still.title) (\($0))" } ?? still.title)]
            }
        case .ratio:
            let values = Dictionary(stills.compactMap { still in still.ratioLabel.map { ($0, still.aspectRatio ?? 0) } },
                                    uniquingKeysWith: { first, _ in first })
            return collect(stills, order: { left, right in
                (values[left] ?? -1) > (values[right] ?? -1)
            }) { still in
                guard let label = still.ratioLabel else { return [("unknown", "Unknown Size")] }
                return [(label, still.ratioName.map { "\(label) · \($0)" } ?? label)]
            }
        case .month:
            return collect(stills, order: { left, right in oldestMonthFirst ? left < right : left > right }) { still in
                let parts = calendar.dateComponents([.year, .month], from: still.capturedAt)
                let key = String(format: "%04ld-%02ld", parts.year ?? 0, parts.month ?? 0)
                return [(key, still.capturedAt.formatted(.dateTime.month(.wide).year()))]
            }
        case .tag:
            let untagged = "\u{10FFFF}"
            return collect(stills, order: { left, right in
                if left == untagged || right == untagged { return right == untagged && left != untagged }
                return left.localizedStandardCompare(right) == .orderedAscending
            }) { still in
                guard !still.tags.isEmpty else { return [(untagged, "No Tags")] }
                var seen = Set<String>()
                return still.tags.compactMap { tag -> (key: String, title: String)? in
                    let key = tag.lowercased()
                    return seen.insert(key).inserted ? (key, tag) : nil
                }
            }
        }
    }

    /// Stills under each key they give, keeping their order inside a group.
    /// Groups follow `order` by key, or the order they first appear in.
    private static func collect(_ stills: [GalleryStillSummary], order: ((String, String) -> Bool)?,
                                keys: (GalleryStillSummary) -> [(key: String, title: String)]) -> [GalleryGroup] {
        var keyOrder: [String] = []
        var titles: [String: String] = [:]
        var posters: [String: String] = [:]
        var members: [String: [GalleryStillSummary]] = [:]
        for still in stills {
            for entry in keys(still) {
                if members[entry.key] == nil {
                    keyOrder.append(entry.key)
                    titles[entry.key] = entry.title
                    members[entry.key] = []
                }
                members[entry.key, default: []].append(still)
                if posters[entry.key] == nil, let poster = still.posterURL, !poster.isEmpty {
                    posters[entry.key] = poster
                }
            }
        }
        if let order { keyOrder.sort(by: order) }
        return keyOrder.map { key in
            GalleryGroup(id: key, title: titles[key] ?? key, posterURL: posters[key], stills: members[key] ?? [])
        }
    }

    /// Every still once, in the order the groups show them: the order the
    /// arrow keys step through.
    static func sequence(_ groups: [GalleryGroup]) -> [String] {
        var seen = Set<String>()
        return groups.flatMap(\.stills).map(\.id).filter { seen.insert($0).inserted }
    }

    // MARK: Columns

    /// How many columns of about `target` points fit in `width`.
    static func columnCount(width: Double, target: Double, spacing: Double) -> Int {
        guard width.isFinite, width > 0, target > 0 else { return 1 }
        return max(1, Int((width + spacing) / (target + spacing)))
    }

    /// Deals stills into `count` columns, each into the shortest so far,
    /// so the columns end close together. `ratios` are width over height.
    static func columns(ids: [String], ratios: [String: Double], count: Int) -> [[String]] {
        guard count > 0 else { return [] }
        var columns = Array(repeating: [String](), count: count)
        var heights = Array(repeating: 0.0, count: count)
        for id in ids {
            let ratio = ratios[id].flatMap { $0 > 0 ? $0 : nil } ?? 16.0 / 9.0
            var shortest = 0
            for index in heights.indices where heights[index] < heights[shortest] { shortest = index }
            columns[shortest].append(id)
            heights[shortest] += 1 / ratio
        }
        return columns
    }
}
