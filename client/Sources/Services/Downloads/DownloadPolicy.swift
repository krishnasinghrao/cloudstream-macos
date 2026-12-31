import Foundation

/// Pure, side-effect-free download policy: failure taxonomy, retry
/// disposition, mirror ordering, header/URL hygiene, and file naming.
/// Everything here is `nonisolated` and unit-tested in isolation from the
/// queue orchestration in `DownloadService`.
enum DownloadPolicy {
    // MARK: - Volume capacity

    struct VolumeCapacity: Equatable, Sendable {
        var name: String?
        var free: Int64
        var total: Int64
        var isInternal: Bool
    }

    /// `volumeAvailableCapacityForImportantUsage` is only meaningful on
    /// APFS; exFAT/HFS+/NTFS/network volumes report 0 (or nil) for it even
    /// when they are nearly empty. Fall back to the plain capacity there.
    nonisolated static func freeBytes(importantUsage: Int64?, available: Int64?) -> Int64? {
        if let importantUsage, importantUsage > 0 { return importantUsage }
        return available ?? importantUsage
    }

    /// Capacity of the volume holding `url`, or nil when it cannot be read
    /// (missing folder, unplugged drive).
    nonisolated static func volumeCapacity(for url: URL) -> VolumeCapacity? {
        // Read fresh values: URL caches resource values per instance.
        var url = url
        url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
            .volumeTotalCapacityKey, .volumeLocalizedNameKey, .volumeIsInternalKey,
        ]) else { return nil }
        guard let free = freeBytes(
            importantUsage: values.volumeAvailableCapacityForImportantUsage,
            available: values.volumeAvailableCapacity.map(Int64.init),
        ) else { return nil }
        return VolumeCapacity(
            name: values.volumeLocalizedName,
            free: free,
            total: Int64(values.volumeTotalCapacity ?? 0),
            isInternal: values.volumeIsInternal ?? true,
        )
    }

    // MARK: - Destination

    /// Every write stops before a drive has less room than this: on a drive
    /// that is full to the last byte nothing else can be saved either.
    nonisolated static let minimumFreeBytes: Int64 = 512 * 1_048_576

    /// What the drives say. Tests answer in their place.
    struct Drives: Sendable {
        var isConnected: @Sendable (_ name: String) -> Bool = { name in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: "/Volumes/\(name)", isDirectory: &isDirectory) && isDirectory.boolValue
        }
        var freeBytes: @Sendable (_ directory: URL) -> Int64? = { DownloadPolicy.volumeCapacity(for: $0)?.free }
    }

    /// The drive a path under /Volumes names; nil for the startup disk.
    nonisolated static func externalDrive(of url: URL) -> String? {
        let components = url.standardizedFileURL.pathComponents
        return components.count >= 3 && components[1] == "Volumes" ? components[2] : nil
    }

    /// Why nothing can be saved in `directory` now, or nil. Reads the drive,
    /// so off the main thread. [needs]: bytes still to come, 0 when unknown.
    nonisolated static func destinationProblem(_ directory: URL, needs: Int64, drives: Drives) -> FailureReason? {
        // An unplugged external drive: /Volumes/<name> is gone. Don't create
        // anything — report it.
        if let drive = externalDrive(of: directory), !drives.isConnected(drive) { return .driveMissing(drive) }
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        catch { return DirectFileJob.fileSystemFailure(error) }
        guard FileManager.default.isWritableFile(atPath: directory.path) else { return .permissionDenied }
        // A drive that gives no number isn't in the way.
        guard let free = drives.freeBytes(directory), free - minimumFreeBytes < needs else { return nil }
        return .diskFull
    }

    /// Whether names can be looked up: a Mac can have a network without the
    /// internet behind it. Both names are asked for anyway, by the update
    /// check and by macOS itself, so nobody new learns anything.
    nonisolated static func internetWorks() async -> Bool {
        if AppEnvironment.isIsolated() { return true } // a test asks no real host
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: ["api.github.com", "captive.apple.com"].contains { host in
                    var found: UnsafeMutablePointer<addrinfo>?
                    defer { if let found { freeaddrinfo(found) } }
                    return getaddrinfo(host, nil, nil, &found) == 0
                })
            }
        }
    }

    // MARK: - Failure taxonomy

    /// What the queue should do after a failed attempt (Android
    /// `DownloadStatus` parity: retrySame / tryNext / invalid input).
    enum Disposition: Equatable {
        /// Transient (network blip, stall, truncated transfer): re-resolve and
        /// retry the same mirror once before moving on.
        case retrySameMirror
        /// Mirror-specific (403/404, bad media, unsupported protocol): skip
        /// to the next mirror.
        case nextMirror
        /// Local or permanent (disk full, unwritable folder, missing
        /// provider): trying other mirrors cannot help.
        case terminal
    }

    enum FailureReason: Equatable, Sendable {
        case forbidden
        case notFound
        case httpStatus(Int)
        case protocolUnsupported
        case diskFull
        case permissionDenied
        case destinationUnavailable(String)
        /// The external drive with this name isn't connected.
        case driveMissing(String)
        case incompatibleContainer
        case invalidMedia
        case truncated
        /// The source is a live stream: it has no end to download.
        case liveStream
        case stalled
        case network(String)
        case noLinks
        /// Every source is encrypted, and none in a way that can be saved.
        case encryptedOnly
        /// An encrypted stream in a format that can't be written encrypted;
        /// it is never written any other way.
        case encryptedFormat
        /// The finished file, or one of its tracks, doesn't open with the key
        /// the source gave.
        case wrongKey
        case keyNotStored
        case providerUnavailable(provider: String, reason: String?)
        case linkResolution(String)
        /// The transfer finished, but the part file could not be renamed to
        /// its final name. The part is kept and the rename retried.
        case finalizeFailed(String)
        /// A credentialed stream could not be routed through the engine relay;
        /// its credentials are never handed to ffmpeg instead.
        case relayUnavailable
        case unknown(String)

        var label: String {
            switch self {
            case .forbidden: return "Access denied by host (403)"
            case .notFound: return "Stream not found (404)"
            case .httpStatus(let code): return "Host returned HTTP \(code)"
            case .protocolUnsupported: return "Unsupported stream protocol"
            case .diskFull: return "Disk is full"
            case .permissionDenied: return "No permission to write to the download folder"
            case .destinationUnavailable(let detail): return "Download folder unavailable — \(detail)"
            case .driveMissing(let name): return "Download folder unavailable — drive “\(name)” is not connected"
            case .incompatibleContainer: return "Stream format could not be saved"
            case .invalidMedia: return "Host did not return a playable video"
            case .truncated: return "The source left out part of the video"
            case .liveStream: return "Live streams can’t be downloaded"
            case .stalled: return "Download stalled (no data received)"
            case .network(let detail): return "Network error — \(detail)"
            case .noLinks: return "No downloadable links found"
            case .encryptedOnly: return "These sources are encrypted and can only be streamed."
            case .encryptedFormat: return "This source is encrypted, in a format that can only be streamed"
            case .wrongKey: return "The saved video doesn’t open with the source’s key"
            case .keyNotStored: return "Couldn’t store the key that opens this video"
            case .providerUnavailable(let name, let reason): return reason ?? "Provider “\(name)” is not installed or is disabled"
            case .linkResolution(let detail): return "Couldn't resolve links — \(detail)"
            case .finalizeFailed(let detail): return "Couldn’t finish the download — \(detail)"
            case .relayUnavailable: return "Couldn’t prepare a protected stream for download"
            case .unknown(let detail): return detail
            }
        }

        /// The kind alone, for the log, which people attach to public issues:
        /// the label can hold a title, a file's or an extension's name.
        var code: String {
            if case .httpStatus(let status) = self { return "http \(status)" }
            return String(String(describing: self).prefix { $0 != "(" })
        }

        /// Not the item's own failure, and gone once there is room or the drive
        /// is back: the item waits for that.
        var isHold: Bool {
            switch self {
            case .diskFull, .driveMissing: true
            default: false
            }
        }

        var disposition: Disposition {
            switch self {
            case .diskFull, .permissionDenied, .destinationUnavailable, .driveMissing, .providerUnavailable, .noLinks,
                 .encryptedOnly, .keyNotStored, .finalizeFailed:
                return .terminal
            case .truncated, .stalled, .network, .incompatibleContainer, .relayUnavailable:
                return .retrySameMirror
            case .httpStatus(let code) where code == 429 || code >= 500:
                return .retrySameMirror
            case .forbidden, .notFound, .httpStatus, .protocolUnsupported, .invalidMedia,
                 .liveStream, .linkResolution, .encryptedFormat, .wrongKey, .unknown:
                return .nextMirror
            }
        }
    }

    /// Classifies ffmpeg's stderr. Patterns are anchored to ffmpeg's actual
    /// messages ("Server returned 403 Forbidden", "HTTP error 404 Not Found")
    /// — bare substrings like "403" would match bitrates ("1403 kb/s") and
    /// "not found" would match "Encoder not found".
    nonisolated static func classifyFFmpegFailure(exitStatus: Int32, stderrTail: String) -> FailureReason {
        let text = stderrTail.lowercased()

        // Local, terminal conditions first: no mirror can fix them.
        if text.contains("no space left on device") || text.contains("disk quota exceeded") {
            return .diskFull
        }
        if text.contains("permission denied") || text.contains("operation not permitted")
            || text.contains("read-only file system") {
            return .permissionDenied
        }
        if text.contains("file name too long") {
            return .destinationUnavailable("file name too long")
        }

        // Stream → container mismatch: retried once as Matroska.
        if text.contains("could not find tag for codec") || text.contains("not currently supported in container")
            || text.contains("could not write header") {
            return .incompatibleContainer
        }

        if text.contains("protocol not found") || text.contains("unsupported protocol")
            || text.contains("not on whitelist") {
            return .protocolUnsupported
        }

        if let status = httpStatus(in: text) {
            switch status {
            case 403: return .forbidden
            case 404: return .notFound
            default: return .httpStatus(status)
            }
        }

        if text.contains("invalid data found when processing input") || text.contains("does not contain any stream")
            || text.contains("matches no streams") || text.contains("output file does not contain any stream") {
            return .invalidMedia
        }

        let networkMarkers = [
            "connection timed out", "operation timed out", "connection reset", "connection refused",
            "network is unreachable", "network is down", "i/o error", "input/output error",
            "failed to resolve hostname", "broken pipe", "end of file",
        ]
        if let marker = networkMarkers.first(where: text.contains) {
            return .network(marker)
        }

        return .unknown("ffmpeg exit \(exitStatus)")
    }

    /// Extracts the HTTP status from ffmpeg's two HTTP error phrasings.
    nonisolated static func httpStatus(in loweredText: String) -> Int? {
        for prefix in ["server returned ", "http error "] {
            var searchRange = loweredText.startIndex..<loweredText.endIndex
            while let range = loweredText.range(of: prefix, range: searchRange) {
                let digits = loweredText[range.upperBound...].prefix(3)
                if digits.count == 3, digits.allSatisfy(\.isNumber), let code = Int(digits), (400...599).contains(code) {
                    return code
                }
                searchRange = range.upperBound..<loweredText.endIndex
            }
        }
        return nil
    }

    // MARK: - Link selection

    /// Link types a file download can handle. Torrents/magnets need a
    /// different client entirely; playlists are the player's concern. An
    /// encrypted stream is saved encrypted, with its key (`KeyedDownload`).
    nonisolated static func isDownloadable(_ link: StreamLinkDto) -> Bool {
        guard !link.isPlaylist, isAllowedRemoteURL(link.url) else { return false }
        do { try MediaResourcePolicy.validate(link) } catch { return false }
        switch link.type.uppercased() {
        case "TORRENT", "MAGNET": return false
        default: return true
        }
    }

    /// Nothing in `links` can be saved, and encryption is why.
    nonisolated static func isEncryptedOnly(_ links: [StreamLinkDto]) -> Bool {
        links.contains { $0.drm != nil } && !links.contains(where: isDownloadable)
    }

    /// Thrown to a caller that asked for the sources of a title which can
    /// only be streamed.
    struct EncryptedOnly: LocalizedError, Equatable {
        var errorDescription: String? { FailureReason.encryptedOnly.label }
    }

    /// Direct files use the resumable HTTP downloader; everything else
    /// (HLS, DASH) is remuxed by ffmpeg. So is an encrypted file: ffmpeg
    /// checks on the way that its key fits.
    nonisolated static func isDirectFile(_ link: StreamLinkDto) -> Bool {
        guard link.type.uppercased() == "VIDEO", link.audioTracks.isEmpty, link.drm == nil else { return false }
        let path = (URL(string: link.url)?.path ?? "").lowercased()
        return !(path.hasSuffix(".m3u8") || path.hasSuffix(".m3u") || path.hasSuffix(".mpd"))
    }

    /// Candidate order: preferred quality first (closest at-or-below, then
    /// the rest by descending quality), unknown qualities last. `0` means
    /// "best available". Stable for equal qualities (provider order kept).
    /// The user's source priority (Settings ▸ Playback ▸ Sources) ranks
    /// first; avoided sources go last but are kept as fallbacks. Encrypted
    /// streams come after all others: their files play only in CloudStream.
    nonisolated static func orderedCandidates(
        _ links: [StreamLinkDto],
        preferredQuality: Int,
        sources: SourcePreferences = .none,
        choice: SourceChoice? = nil,
    ) -> [StreamLinkDto] {
        var prefs = sources
        prefs.maxQuality = preferredQuality
        let all = LinkRanker.rank(links.filter(isDownloadable), prefs)
        let ranked = all.filter { $0.drm == nil } + all.filter { $0.drm != nil }
        guard let choice else { return ranked }
        // The user's pick goes first (closest match leading); everything
        // else keeps its automatic order as the fallback chain.
        return ranked.enumerated().sorted { lhs, rhs in
            let l = choice.matchRank(lhs.element) ?? Int.max
            let r = choice.matchRank(rhs.element) ?? Int.max
            return l != r ? l < r : lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// A source the user picked for a download. Stored by identity, never by
    /// URL: links are re-resolved just in time and CDN URLs rotate. For a
    /// season the pick comes from one episode and is matched loosely on the
    /// others.
    struct SourceChoice: Codable, Hashable, Sendable {
        var source: String
        var name: String
        var quality: Int

        init(source: String, name: String, quality: Int) {
            self.source = source
            self.name = name
            self.quality = quality
        }

        init(_ link: StreamLinkDto) {
            self.init(source: link.source, name: link.name, quality: link.quality)
        }

        /// 0 = same source, name and quality; 1 = same source and name;
        /// 2 = same source; nil = a different source.
        func matchRank(_ link: StreamLinkDto) -> Int? {
            guard LinkRanker.sourceKey(link) == LinkRanker.sourceKey(source.isEmpty ? name : source) else { return nil }
            guard LinkRanker.sourceKey(link.name) == LinkRanker.sourceKey(name) else { return 2 }
            return link.quality == quality ? 0 : 1
        }

        /// Persisted form (`DownloadRecord.preferredSource`).
        var storage: String? {
            (try? JSONEncoder().encode(self)).flatMap { String(data: $0, encoding: .utf8) }
        }

        init?(storage: String?) {
            guard let data = storage?.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(SourceChoice.self, from: data) else { return nil }
            self = decoded
        }
    }

    /// Stable identity of a mirror across re-resolutions: CDN URLs rotate
    /// tokens on every resolve, but source/name/quality stay put. Repeated
    /// identities are disambiguated by occurrence.
    nonisolated static func mirrorKeys(for links: [StreamLinkDto]) -> [String] {
        var seen: [String: Int] = [:]
        return links.map { link in
            let base = "\(link.source)|\(link.name)|\(link.quality)|\(link.type.uppercased())" + (link.drm == nil ? "" : "|encrypted")
            let occurrence = seen[base, default: 0]
            seen[base] = occurrence + 1
            return "\(base)#\(occurrence)"
        }
    }

    // MARK: - URL & header hygiene

    /// Only plain web URLs may reach ffmpeg or URLSession: `file:`,
    /// `concat:`, `subfile:`, `pipe:` etc. would let a malicious page or
    /// plugin read local files or open raw sockets.
    nonisolated static func isAllowedRemoteURL(_ raw: String) -> Bool {
        do { try MediaResourcePolicy.remoteURL(raw); return true }
        catch { return false }
    }

    /// Protocols ffmpeg may open for the input and anything it references
    /// (HLS segments, keys). `data` carries inline bytes only (DASH
    /// initialization segments and keys written into the manifest, which the
    /// DASH demuxer needs); it reaches no file or host, so it
    /// widens nothing a playlist could not already serve over http. Excludes
    /// `file`, `concat`, `subfile`, `pipe`, `udp`, `rtmp`…
    nonisolated static let ffmpegProtocolWhitelist = "http,https,tls,tcp,crypto,httpproxy,data"

    /// HLS demuxer options. Scraped playlists often disguise segments as
    /// `.jpg`, `.png` or `.html`, which FFmpeg 7.1+ refuses by default
    /// (`extension_picky`). Accepting any extension does not widen what can
    /// be opened: the protocol whitelist still confines every segment and key
    /// to http(s), and mpv keeps `load-unsafe-playlists=no`.
    nonisolated static let hlsDemuxerOptions = [
        ("allowed_extensions", "ALL"),
        ("allowed_segment_extensions", "ALL"),
        ("extension_picky", "0"),
    ]

    /// ``hlsDemuxerOptions`` as ffmpeg command-line input options, plus
    /// retries for a segment that fails: ffmpeg otherwise skips it at the
    /// first error, and the saved video has a hole there.
    nonisolated static let ffmpegHLSInputOptions = (hlsDemuxerOptions + [("seg_max_retry", "5")]).flatMap { ["-\($0.0)", $0.1] }

    /// `link` cut down to the quality that is wanted (0: the best), with that
    /// quality's sound when it is apart. ffmpeg would take the largest one, or
    /// the first one listed when the link has sound of its own.
    nonisolated static func oneQuality(of link: StreamLinkDto, in ladder: HLSLadder, preferred: Int) -> StreamLinkDto {
        let quality = ladder.best(upTo: preferred)
        let sound = link.audioTracks.isEmpty ? ladder.sound(of: quality) : nil
        return StreamLinkDto(url: quality.address.absoluteString, name: link.name, source: link.source, quality: link.quality,
                             type: "M3U8", headers: link.headers,
                             audioTracks: sound.map { [AudioTrackDto(url: $0.address, label: $0.label, language: $0.language)] } ?? link.audioTracks)
    }

    /// Whether ffmpeg will open this input with its HLS demuxer.
    nonisolated static func isHLS(url: String, type: String?) -> Bool {
        if type?.uppercased() == "M3U8" { return true }
        let path = (URL(string: url)?.path ?? url).lowercased()
        return path.hasSuffix(".m3u8") || path.hasSuffix(".m3u")
    }

    /// The same rejecting header boundary used by native/external playback.
    nonisolated static func sanitizedHeaders(_ headers: [String: String]) throws -> [(name: String, value: String)] {
        try MediaResourcePolicy.headers(headers)
    }

    /// Case-insensitive header lookup ("Referer", "referer", "REFERER").
    nonisolated static func header(_ name: String, in headers: [(name: String, value: String)]) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// Header names that may stand in ffmpeg's arguments, which any program of
    /// this user can read: what every browser sends. Anything else, known or
    /// not, may be a credential.
    private nonisolated static let openHeaders: Set<String> = MediaResourcePolicy.shareableHeaders
        .union(DirectFileJob.transferHeaders)
        .union(["x-requested-with", "cache-control", "pragma", "dnt", "upgrade-insecure-requests", "priority"])

    /// Whether ffmpeg reads this link through the engine's relay, which adds
    /// the headers itself, instead of getting them as arguments.
    nonisolated static func needsRelay(_ link: StreamLinkDto) -> Bool {
        ([link.headers] + link.audioTracks.map(\.headers)).contains { headers in
            headers.keys.contains { raw in
                let name = raw.lowercased()
                return !openHeaders.contains(name) && !name.hasPrefix("sec-fetch-") && !name.hasPrefix("sec-ch-ua")
            }
        }
    }

    /// Without those that belong to one request of the app, not to a source.
    nonisolated static func withoutTransferHeaders(_ headers: [String: String]) -> [String: String] {
        headers.filter { !DirectFileJob.transferHeaders.contains($0.key.lowercased()) }
    }

    // MARK: - File naming

    /// The unfinished file of a download: `<dir>/<name>.part`, whatever the
    /// final extension is.
    nonisolated static func partURL(for destination: URL) -> URL {
        destination.deletingPathExtension().appendingPathExtension("part")
    }

    /// Longest base name in UTF-8 bytes. APFS allows 255 bytes per component;
    /// the rest is budget for " (99)", ".part", ".en.vtt" and friends.
    nonisolated static let maxBaseNameBytes = 180

    nonisolated static func sanitizedFileName(_ raw: String) -> String {
        var name = raw
            .replacing("/", with: "_")
            .replacing(":", with: " -")
        name = name.components(separatedBy: .newlines.union(.controlCharacters)).joined(separator: " ")
        // A leading dot would make the file invisible in Finder (".hack//Sign").
        while name.hasPrefix(".") || name.hasPrefix(" ") {
            name.removeFirst()
        }
        name = truncatedToUTF8(name, maxBytes: maxBaseNameBytes)
        while name.hasSuffix(".") || name.hasSuffix(" ") {
            name.removeLast()
        }
        return name.isEmpty ? "Download" : name
    }

    /// Truncates on a Character boundary so multi-byte glyphs never split.
    nonisolated static func truncatedToUTF8(_ string: String, maxBytes: Int) -> String {
        guard string.utf8.count > maxBytes else { return string }
        var result = ""
        var bytes = 0
        for character in string {
            let size = String(character).utf8.count
            if bytes + size > maxBytes { break }
            result.append(character)
            bytes += size
        }
        return result
    }

    /// Video extensions a finished download may carry; used for collision
    /// checks so "Show.mkv" also blocks a new "Show.mp4".
    nonisolated static let videoExtensions = ["mp4", "mkv", "webm", "m4v", "mov", "ts", "avi"]
    nonisolated static let subtitleExtensions = ["vtt", "srt", "ass", "ssa"]

    /// Final extension for a direct file from its URL, then its MIME type.
    nonisolated static func directFileExtension(url: URL?, mimeType: String?) -> String {
        if let ext = url?.pathExtension.lowercased(), videoExtensions.contains(ext) {
            return ext
        }
        switch mimeType?.lowercased() {
        case "video/x-matroska": return "mkv"
        case "video/webm": return "webm"
        case "video/quicktime": return "mov"
        case "video/mp2t": return "ts"
        case "video/x-msvideo": return "avi"
        default: return "mp4"
        }
    }

    /// Picks up to `limit` subtitles in the preferred language (code prefix
    /// or label match), mirroring Android's language-filtered sidecar
    /// download. Only http(s) sources are accepted.
    nonisolated static func subtitlesToDownload(_ subtitles: [SubtitleDto], preferredLanguage: String, limit: Int = 3) -> [SubtitleDto] {
        guard let code = LanguageMatcher.code(preferredLanguage) else { return [] }
        // Some sources put something else before the language ("SDH English").
        let name = Locale(identifier: "en").localizedString(forLanguageCode: code)?.lowercased()
        func names(_ text: String?) -> Bool {
            guard let name, let text else { return false }
            return text.lowercased().contains(name)
        }
        var seen = Set<String>()
        return subtitles.filter { sub in
            guard isAllowedRemoteURL(sub.url), seen.insert(sub.url).inserted else { return false }
            return LanguageMatcher.matches(sub.language, preferredLanguage) || LanguageMatcher.matches(sub.label, preferredLanguage)
                || names(sub.language) || names(sub.label)
        }
        .prefix(limit)
        .map { $0 }
    }

    /// Extension for a subtitle sidecar from MIME type or URL.
    nonisolated static func subtitleExtension(for subtitle: SubtitleDto) -> String {
        switch subtitle.mimeType?.lowercased() {
        case "application/x-subrip", "text/srt": return "srt"
        case "text/vtt": return "vtt"
        default: break
        }
        let ext = (URL(string: subtitle.url)?.pathExtension ?? "").lowercased()
        return subtitleExtensions.contains(ext) ? ext : "vtt"
    }

    // MARK: - ffmpeg stderr parsing

    /// Input duration from ffmpeg's "Duration: 01:02:03.45" banner line;
    /// nil for live streams ("Duration: N/A").
    nonisolated static func parseInputDuration(_ text: String) -> Double? {
        guard let range = text.range(of: "Duration: ") else { return nil }
        let token = text[range.upperBound...].prefix(while: { $0 != "," && !$0.isNewline })
        let parts = token.split(separator: ":")
        guard parts.count == 3,
              let hours = Double(parts[0]), let minutes = Double(parts[1]), let seconds = Double(parts[2]) else { return nil }
        let total = hours * 3600 + minutes * 60 + seconds
        return total > 0 ? total : nil
    }

    /// A transfer that stopped well short of the source's own duration is
    /// truncated (e.g. an HLS playlist that 404'd mid-way but ffmpeg still
    /// exited 0). Tolerance covers rounding and trailing short segments.
    nonisolated static func isTruncated(written: Double, expected: Double?) -> Bool {
        guard let expected, expected > 60 else { return false }
        return written < expected * 0.97 && expected - written > 5
    }

    /// A film whose sources all lack the same few pieces is kept (the row and
    /// the notification say so); with more missing, the download fails.
    nonisolated static let acceptedMissingParts = 5

    /// Said about a finished video that lacks some of its pieces.
    nonisolated static func missingPartsNote(_ count: Int) -> String? {
        switch count {
        case ...0: return nil
        case 1: return "1 short part is missing; the source no longer has it"
        default: return "\(count) short parts are missing; the source no longer has them"
        }
    }

    /// Counts the pieces ffmpeg says it left out of an HLS or DASH video. It
    /// says so only in its log: it still exits with 0, and its position
    /// reaches the end of the video.
    struct SegmentGapCounter: Sendable {
        private(set) var skipped = 0
        private var cutShort = 0
        /// Segments never fetched, and segments that ended before their length.
        var missing: Int { skipped + cutShort }

        mutating func consume(_ line: String) {
            if line.contains("failed too many times, skipping") || line.contains("Failed to open fragment") {
                skipped += 1
            } else if line.contains("Stream ends prematurely"), !line.contains("should be 18446744073709551615") {
                // Older ffmpeg versions print the excluded number (no declared
                // length) for bodies that simply ended.
                cutShort += 1
            } else if line.contains("Chunked encoding ended"), line.contains("bytes early") {
                cutShort += 1
            } else if line.contains("Will reconnect at") {
                // Playlists and plain files reconnect where they were cut;
                // only segments don't, so this cut left no hole.
                cutShort = max(0, cutShort - 1)
            }
        }
    }

    // MARK: - Holes in a finished video

    /// How many pieces are missing in the middle of a finished MP4.
    ///
    /// ffmpeg says nothing about a segment whose connection was reset or timed
    /// out: it goes on with the next one. The only certain trace is in the
    /// file, where one frame then lasts as long as the missing piece. (Its
    /// "corrupt input packet" is no proof: some cuts don't cause it, and every
    /// intact join of separately encoded parts does.)
    /// 0 for a file that isn't an MP4 or can't be read.
    nonisolated static func missingPieces(inMP4 url: URL) -> Int {
        guard let header = movieHeader(of: url) else { return 0 }
        var picture = 0, sound = 0
        for track in header.boxes("trak", in: 0..<header.bytes.count) {
            guard let media = header.boxes("mdia", in: track).first,
                  let handler = header.boxes("hdlr", in: media).first,
                  let kind = header.number(at: handler.lowerBound + 8),
                  let holes = header.holes(inMedia: media) else { continue }
            if kind == 0x7669_6465 { picture = max(picture, holes) } // "vide"
            if kind == 0x736F_756E { sound = max(sound, holes) } // "soun"
        }
        // A missing piece takes picture and sound away together; a still picture
        // under a sound track, or a silent stretch, is part of the video. A
        // source edited with gaps has them on every try, so holes only found
        // here are noted but never fail a download.
        return min(picture, sound, acceptedMissingParts)
    }

    /// The number of picture and sound tracks of a finished MP4, when every
    /// one of them is encrypted. nil when one isn't, and for a file that isn't
    /// an MP4 or can't be read.
    nonisolated static func encryptedTracks(inMP4 url: URL) -> Int? {
        guard let header = movieHeader(of: url) else { return nil }
        var tracks = 0
        for track in header.boxes("trak", in: 0..<header.bytes.count) {
            guard let media = header.boxes("mdia", in: track).first,
                  let handler = header.boxes("hdlr", in: media).first,
                  let kind = header.number(at: handler.lowerBound + 8) else { return nil }
            guard kind == 0x7669_6465 || kind == 0x736F_756E else { continue } // "vide", "soun"
            // The first sample description, after a version and a count.
            guard let table = header.boxes("minf", in: media).first.flatMap({ header.boxes("stbl", in: $0).first }),
                  let formats = header.boxes("stsd", in: table).first,
                  header.isNamed(kind == 0x7669_6465 ? "encv" : "enca", at: formats.lowerBound + 8) else { return nil }
            tracks += 1
        }
        return tracks > 0 ? tracks : nil
    }

    /// The contents of a file's "moov" box: everything but the media itself.
    private nonisolated static func movieHeader(of url: URL) -> MP4Boxes? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        var offset: UInt64 = 0
        while (try? file.seek(toOffset: offset)) != nil, let start = try? file.read(upToCount: 16), start.count >= 8 {
            let box = MP4Boxes(bytes: [UInt8](start))
            var size = box.number(at: 0) ?? 0
            if size == 1 { size = box.number(at: 8, count: 8) ?? 0 }
            // 8 is an empty box: ffmpeg writes one ("free") before the media.
            guard size >= 8 else { return nil }
            if box.isNamed("moov", at: 0) {
                // Hours of video need a few megabytes.
                guard size <= 64 * 1_048_576, (try? file.seek(toOffset: offset + 8)) != nil,
                      let body = try? file.read(upToCount: size - 8), body.count == size - 8 else { return nil }
                return MP4Boxes(bytes: [UInt8](body))
            }
            offset += UInt64(size)
        }
        return nil
    }

    /// Reads the nested boxes of an MP4 header; every offset is checked.
    private struct MP4Boxes {
        let bytes: [UInt8]

        func number(at offset: Int, count: Int = 4) -> Int? {
            guard offset >= 0, offset <= bytes.count - count else { return nil }
            return bytes[offset..<offset + count].reduce(0) { $0 << 8 | Int($1) }
        }

        func isNamed(_ name: String, at offset: Int) -> Bool {
            offset <= bytes.count - 8 && bytes[(offset + 4)..<(offset + 8)].elementsEqual(name.utf8)
        }

        /// The contents of the boxes called `name` directly inside `range`.
        func boxes(_ name: String, in range: Range<Int>) -> [Range<Int>] {
            var found: [Range<Int>] = []
            var start = range.lowerBound
            while start <= range.upperBound - 8, let size = number(at: start), size >= 8, size <= range.upperBound - start {
                if isNamed(name, at: start) { found.append((start + 8)..<(start + size)) }
                start += size
            }
            return found
        }

        /// Samples of one track that last longer than a second.
        func holes(inMedia media: Range<Int>) -> Int? {
            guard let header = boxes("mdhd", in: media).first,
                  let isLong = number(at: header.lowerBound, count: 1).map({ $0 == 1 }),
                  let unitsPerSecond = number(at: header.lowerBound + (isLong ? 20 : 12)), unitsPerSecond > 0,
                  let table = boxes("minf", in: media).first.flatMap({ boxes("stbl", in: $0).first }),
                  let times = boxes("stts", in: table).first,
                  let count = number(at: times.lowerBound + 4), count <= (times.count - 8) / 8 else { return nil }
            var holes = 0
            for entry in 0..<count {
                let start = times.lowerBound + 8 + entry * 8
                guard let samples = number(at: start), let duration = number(at: start + 4) else { return nil }
                if duration > unitsPerSecond { holes += samples }
            }
            return holes
        }
    }
}
