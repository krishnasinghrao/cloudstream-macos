import Foundation

// MARK: - Arranging stills (ADR-0024, redesign)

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

extension GalleryKind {
    static func of(_ still: GalleryStillSummary) -> GalleryKind {
        if still.mediaType == GalleryPolicy.importedMediaType { return .image }
        switch still.artwork {
        case .poster: return .poster
        case .backdrop: return .backdrop
        case .logo: return .logo
        case nil: break
        }
        if still.episode != nil || still.episodeData != nil { return .series }
        return .film
    }
}

/// Where a board card's collage puts its stills: one large tile on the
/// left, up to two small ones stacked on the right (ADR-0024).
enum GalleryCollageLayout {
    /// Points between tiles.
    static let gap = 2.0

    /// Tiles for the first `count` stills (at most three) in `size`, the
    /// large one first. Rounded to whole points so tiles never overlap.
    static func tiles(count: Int, in size: CGSize) -> [CGRect] {
        let width = size.width.isFinite ? max(0, size.width) : 0
        let height = size.height.isFinite ? max(0, size.height) : 0
        guard count > 0, width > 0, height > 0 else { return [] }
        if count == 1 { return [CGRect(x: 0, y: 0, width: width, height: height)] }
        let side = ((width - gap) / 3).rounded(.down)
        let large = width - gap - side
        let first = CGRect(x: 0, y: 0, width: large, height: height)
        if count == 2 {
            return [first, CGRect(x: large + gap, y: 0, width: side, height: height)]
        }
        let top = ((height - gap) / 2).rounded(.down)
        return [first,
                CGRect(x: large + gap, y: 0, width: side, height: top),
                CGRect(x: large + gap, y: top + gap, width: side, height: height - gap - top)]
    }
}
