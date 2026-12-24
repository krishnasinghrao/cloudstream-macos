import CoreGraphics
import Foundation

/// A poster the user chose for a title (ADR-0025) is stored as a copy in the
/// profile's poster folder and named in the library by a reference that
/// artwork views load like any other address: `cloudstream-poster:<UUID>`.
enum CustomPosterReference {
    static let prefix = "cloudstream-poster:"

    static func make(_ id: String) -> String { prefix + id }

    static func isReference(_ address: String?) -> Bool {
        address?.hasPrefix(prefix) == true
    }

    /// The file ID a reference names; nil unless it is a plain UUID, since
    /// the ID names a file in the folder.
    static func id(from reference: String?) -> String? {
        guard let reference, reference.hasPrefix(prefix) else { return nil }
        let id = String(reference.dropFirst(prefix.count))
        return UUID(uuidString: id) != nil ? id : nil
    }
}

/// Sizes and limits for chosen posters.
enum CustomPosterPolicy {
    /// Posters are 2:3, the shape every card is drawn in.
    static let ratio: CGFloat = 2.0 / 3.0
    /// An image within this much of 2:3 is used whole; anything else is
    /// cropped by the user first.
    static let ratioTolerance: CGFloat = 0.03
    /// Longest side of the kept copy, in pixels: sharp on the title page.
    static let storedDimension = 2000
    static let storedQuality: CGFloat = 0.92
    /// Longest side and quality of the smaller copy a backup carries for a
    /// poster with no public address.
    static let backupDimension = 1200
    static let backupQuality: CGFloat = 0.85
    /// A backup carries at most this many bytes of poster copies, so it
    /// stays well inside the backup size limit; posters past it are left out.
    static let backupBudgetBytes = 36 * 1024 * 1024
    /// One poster copy in a backup is refused above this size.
    static let maxBackupImageBytes = 2 * 1024 * 1024
    static let maxSourceURLBytes = 2048

    /// Whether an image of this size is used whole, without a crop.
    static func isPosterShaped(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0 else { return false }
        return abs(CGFloat(width) / CGFloat(height) - ratio) <= ratioTolerance
    }

    /// The address a backup may carry so another Mac can download the
    /// poster again: public https only. nil means the backup carries a copy.
    static func portableSource(_ address: String?) -> String? {
        guard let address = address?.trimmingCharacters(in: .whitespacesAndNewlines),
              address.utf8.count <= maxSourceURLBytes,
              let components = URLComponents(string: address), components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil
        else { return nil }
        return address
    }

    /// An address typed or pasted as a poster: http or https with a host.
    static func webImageURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= maxSourceURLBytes, let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}

/// The part of an image a poster keeps, as fractions of the image's width and
/// height (origin top left). The frame is always 2:3 on the image itself.
struct PosterCrop: Equatable, Sendable {
    /// Centre of the frame, 0...1 on each axis.
    var center: CGPoint = CGPoint(x: 0.5, y: 0.5)
    /// 1 is the largest 2:3 frame the image holds; larger values show less.
    var zoom: CGFloat = 1

    static let maxZoom: CGFloat = 4

    /// The frame in fractions of the image, clamped inside it.
    func rect(imageWidth: CGFloat, imageHeight: CGFloat) -> CGRect {
        guard imageWidth > 0, imageHeight > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let zoom = min(max(zoom, 1), Self.maxZoom)
        // The largest 2:3 frame in pixels, then scaled down by the zoom.
        var frameWidth = imageWidth
        var frameHeight = imageWidth / CustomPosterPolicy.ratio
        if frameHeight > imageHeight {
            frameHeight = imageHeight
            frameWidth = imageHeight * CustomPosterPolicy.ratio
        }
        let width = frameWidth / zoom / imageWidth
        let height = frameHeight / zoom / imageHeight
        let x = min(max(center.x - width / 2, 0), 1 - width)
        let y = min(max(center.y - height / 2, 0), 1 - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// The frame moved by a drag of `translation` points on a preview
    /// `previewSize` points large that shows the frame.
    func dragged(by translation: CGSize, previewSize: CGSize, imageWidth: CGFloat, imageHeight: CGFloat) -> PosterCrop {
        guard previewSize.width > 0, previewSize.height > 0 else { return self }
        let frame = rect(imageWidth: imageWidth, imageHeight: imageHeight)
        var moved = self
        // Dragging the picture right shows more of its left side.
        moved.center.x = frame.midX - translation.width / previewSize.width * frame.width
        moved.center.y = frame.midY - translation.height / previewSize.height * frame.height
        return moved.clamped(imageWidth: imageWidth, imageHeight: imageHeight)
    }

    /// The same frame with its centre where `rect` would draw it.
    func clamped(imageWidth: CGFloat, imageHeight: CGFloat) -> PosterCrop {
        let frame = rect(imageWidth: imageWidth, imageHeight: imageHeight)
        return PosterCrop(center: CGPoint(x: frame.midX, y: frame.midY), zoom: min(max(zoom, 1), Self.maxZoom))
    }
}

/// One poster TMDB offers for a title.
struct TMDbPosterOption: Equatable, Sendable, Identifiable, Hashable {
    /// TMDB's file path, such as `/abc123.jpg`.
    let path: String
    /// ISO 639-1 language of the poster's text; nil for a poster with none.
    let language: String?
    let width: Int
    let height: Int
    let voteAverage: Double
    let voteCount: Int

    var id: String { path }
    var previewURL: String { "https://image.tmdb.org/t/p/w342" + path }
    var originalURL: String { "https://image.tmdb.org/t/p/original" + path }

    /// The posters (or `logos`) of a `/images` answer, most liked first. Entries without a
    /// plain file path are skipped.
    static func options(fromImages json: [String: Any], key: String = "posters") -> [TMDbPosterOption] {
        let posters = json[key] as? [[String: Any]] ?? []
        var seen = Set<String>()
        let options: [TMDbPosterOption] = posters.compactMap { poster in
            guard let path = poster["file_path"] as? String, isPlainPath(path), seen.insert(path).inserted else { return nil }
            let language = (poster["iso_639_1"] as? String).flatMap { $0.isEmpty ? nil : $0.lowercased() }
            return TMDbPosterOption(path: path, language: language,
                                    width: poster["width"] as? Int ?? 0, height: poster["height"] as? Int ?? 0,
                                    voteAverage: (poster["vote_average"] as? NSNumber)?.doubleValue ?? 0,
                                    voteCount: poster["vote_count"] as? Int ?? 0)
        }
        return options.enumerated().sorted { lhs, rhs in
            if lhs.element.voteAverage != rhs.element.voteAverage { return lhs.element.voteAverage > rhs.element.voteAverage }
            if lhs.element.voteCount != rhs.element.voteCount { return lhs.element.voteCount > rhs.element.voteCount }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// `/name.ext` with letters, digits, `_`, `-` and one dot only.
    static func isPlainPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.count > 1, path.count <= 128 else { return false }
        let name = path.dropFirst()
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.")
        return name.unicodeScalars.allSatisfy { allowed.contains($0) } && name.filter { $0 == "." }.count == 1
            && !name.hasPrefix(".")
    }

    /// The languages among `options`, posters with no text first, then by
    /// how many posters each has.
    static func languages(in options: [TMDbPosterOption]) -> [String?] {
        var counts: [String?: Int] = [:]
        for option in options { counts[option.language, default: 0] += 1 }
        return counts.keys.sorted { lhs, rhs in
            if (lhs == nil) != (rhs == nil) { return lhs == nil }
            if counts[lhs]! != counts[rhs]! { return counts[lhs]! > counts[rhs]! }
            return (lhs ?? "") < (rhs ?? "")
        }
    }
}
