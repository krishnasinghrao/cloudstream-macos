import Foundation

/// The qualities a stream in pieces offers, as its master playlist lists them.
///
/// The player gets a master playlist with one of them (`address(of:)`), so it
/// opens that one alone. Given the whole list it reads the start of every
/// quality before it shows the first picture.
struct HLSLadder: Equatable, Sendable {
    struct Quality: Equatable, Sendable, Identifiable {
        /// What it needs at its peaks (bits/s).
        let bandwidth: Int
        let height: Int?
        /// Its size among the usual ones: a wide film of 1920 by 800 is a 1080p one.
        let size: Int?
        fileprivate let stream: String
        /// Where its own playlist is.
        let address: URL
        fileprivate let groups: Set<String>

        var id: Int { bandwidth }

        /// "1080p", or its speed when the playlist names no picture size.
        var label: String { height.map { "\($0)p" } ?? speedLabel }
        var speedLabel: String { String(format: "%.1f Mbps", Double(bandwidth) / 1_000_000) }
    }

    /// Lowest first. Always two or more.
    let qualities: [Quality]
    /// The separate sound, subtitle and caption tracks: group and line.
    private let media: [(group: String, line: String)]
    private let common: [String]
    /// What the host set with the playlist: it may ask for them again.
    var cookies: String?

    static func == (a: HLSLadder, b: HLSLadder) -> Bool {
        a.qualities == b.qualities && a.cookies == b.cookies && a.common == b.common && a.media.map(\.line) == b.media.map(\.line)
    }

    var top: Quality { qualities[qualities.count - 1] }

    func quality(_ bandwidth: Int) -> Quality? { qualities.first { $0.bandwidth == bandwidth } }

    // MARK: Reading

    /// Nil for anything but a master playlist with two qualities or more: the
    /// player then reads the address itself, as it always did.
    /// - Parameter base: where the playlist came from, after redirects.
    init?(playlist text: String, from base: URL) {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        // Variables would have to be filled in all over.
        guard lines.first?.hasPrefix("#EXTM3U") == true, !lines.contains(where: { $0.hasPrefix("#EXTINF") || $0.hasPrefix("#EXT-X-DEFINE") })
        else { return nil }
        var found: [Quality] = [], media: [(group: String, line: String)] = [], common: [String] = []
        var stream: String?
        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                stream = line
            } else if line.hasPrefix("#EXT-X-MEDIA:") {
                guard let absolute = Self.absolute(line, base: base) else { return nil }
                media.append((Self.attribute("TYPE", in: line).map { "\($0)/\(Self.attribute("GROUP-ID", in: line) ?? "")" } ?? "", absolute))
            } else if line.hasPrefix("#EXT-X-VERSION:") || line == "#EXT-X-INDEPENDENT-SEGMENTS" {
                common.append(line)
            } else if !line.isEmpty, !line.hasPrefix("#"), let header = stream {
                stream = nil
                guard let bandwidth = Self.attribute("BANDWIDTH", in: header).flatMap(Int.init), bandwidth > 0,
                      let address = URL(string: line, relativeTo: base)?.absoluteURL, Self.isWeb(address) else { continue }
                let picture = Self.attribute("RESOLUTION", in: header)?.lowercased().split(separator: "x").compactMap { Int($0) } ?? []
                let height = picture.last
                let size = picture.count == 2 ? max(picture[1], Int((Double(min(picture[0], 1 << 20)) * 9 / 16).rounded())) : height
                let groups = ["AUDIO", "VIDEO", "SUBTITLES", "CLOSED-CAPTIONS"].compactMap { type in
                    Self.attribute(type, in: header).map { "\(type)/\($0)" }
                }
                // Sound alone is offered for radio-like use, not as a quality of the picture.
                let codecs = Self.attribute("CODECS", in: header)?.lowercased() ?? ""
                if height == nil, !codecs.isEmpty, codecs.split(separator: ",").allSatisfy(Self.isSound) { continue }
                found.append(Quality(bandwidth: bandwidth, height: height, size: size, stream: header, address: address, groups: Set(groups)))
            }
        }
        // The same speed twice is a second address for one quality.
        var seen: Set<Int> = []
        found = found.filter { seen.insert($0.bandwidth).inserted }.sorted { $0.bandwidth < $1.bandwidth }
        guard found.count > 1 else { return nil }
        qualities = found
        self.media = media
        self.common = common
    }

    private static func isSound(_ codec: Substring) -> Bool {
        let name = codec.trimmingCharacters(in: .whitespaces)
        return ["mp4a", "ac-3", "ec-3", "ac-4", "opus", "flac", "alac", "mp3", "dts"].contains { name.hasPrefix($0) }
    }

    /// A site on the internet has no business with this Mac's network.
    private static func isWeb(_ url: URL) -> Bool { MediaLoader.allows(url) }

    /// An attribute's value without its quotes.
    static func attribute(_ name: String, in line: String) -> String? {
        range(of: name, in: line).map { String(line[$0]).trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
    }

    /// Walks the list, since a quoted value may hold commas and names.
    private static func range(of name: String, in line: String) -> Range<String.Index>? {
        guard var at = line.firstIndex(of: ":").map(line.index(after:)) else { return nil }
        while at < line.endIndex, let equals = line[at...].firstIndex(of: "=") {
            let key = line[at..<equals].trimmingCharacters(in: .whitespaces)
            let start = line.index(after: equals)
            var end = start, quoted = false
            while end < line.endIndex, quoted || line[end] != "," {
                if line[end] == "\"" { quoted.toggle() }
                end = line.index(after: end)
            }
            if key == name { return start..<end }
            at = end < line.endIndex ? line.index(after: end) : end
        }
        return nil
    }

    /// The line with its address written out; nil when that leads nowhere.
    private static func absolute(_ line: String, base: URL) -> String? {
        guard let range = range(of: "URI", in: line) else { return line }
        let written = String(line[range]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        guard let url = URL(string: written, relativeTo: base)?.absoluteURL, isWeb(url) else { return nil }
        return line.replacingCharacters(in: range, with: "\"\(url.absoluteString)\"")
    }

    /// The sound that belongs to `quality` when it is apart: the stream's own
    /// choice, else the first one.
    func sound(of quality: Quality) -> (address: String, label: String?, language: String?)? {
        let tracks = media.filter { $0.group.hasPrefix("AUDIO/") && quality.groups.contains($0.group) }.map(\.line)
        guard let line = tracks.first(where: { Self.attribute("DEFAULT", in: $0) == "YES" }) ?? tracks.first,
              let address = Self.attribute("URI", in: line) else { return nil }
        return (address, Self.attribute("NAME", in: line), Self.attribute("LANGUAGE", in: line))
    }

    // MARK: Handing it to the player

    /// The master playlist with one quality and the tracks that belong to it.
    func playlist(of quality: Quality) -> String {
        let tracks = media.filter { quality.groups.contains($0.group) }.map(\.line)
        return (["#EXTM3U"] + common + tracks + [quality.stream, quality.address.absoluteString]).joined(separator: "\n") + "\n"
    }

    /// The same as an address that holds the playlist itself.
    func address(of quality: Quality) -> String {
        Self.addressPrefix + Data(playlist(of: quality).utf8).base64EncodedString()
    }

    static let addressPrefix = "data:application/vnd.apple.mpegurl;base64,"

    // MARK: Choosing

    /// The share of the measured speed a quality may need. What is left rides
    /// out the swings of the line and of the picture.
    static let share = 0.7

    /// The best quality that needs no more than its share of `speed` (bits/s),
    /// else the lowest there is.
    /// - Parameter limit: "Maximum quality" in Settings, as a height; 0 is none.
    func best(for speed: Double = .infinity, upTo limit: Int) -> Quality {
        let offered = limit > 0 ? qualities.filter { ($0.size ?? 0) <= limit } : qualities
        return offered.last { Double($0.bandwidth) <= speed * Self.share } ?? offered.first ?? qualities[0]
    }
}
