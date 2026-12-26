import Foundation
import Synchronization

/// How one load may go about its download.
struct MediaLoading: Equatable, Sendable {
    /// One file, not a playlist or a live stream: ``MediaLoader`` may read it.
    var isFile = true
    /// Settings: more connections when one is too slow for the video.
    var moreConnections = true
    /// The video may be kept on disk, minutes ahead. Single files only: a
    /// playlist can name a key of its own, and what mpv keeps is unscrambled.
    var aheadOnDisk = true
    /// For a stream in pieces: its qualities are read before one starts. Nil
    /// leaves the stream to the player as it is.
    var hls: HLSPlan? = HLSPlan()
    /// Loaded in a second player behind the first: paused, and with less in hand.
    var standsBy = false
    /// The first picture has to be the one asked for, however long that takes.
    var startsExactly = false
}

/// What is known about a stream in pieces before it loads.
struct HLSPlan: Equatable, Sendable {
    /// It is one, whatever its address looks like.
    var isCertain = false
    /// What its host delivered lately (bytes/s).
    var rate: Double?
    /// No quality that needs more than this (bits/s).
    var ceiling: Int?
    /// The quality to play, by its bandwidth, if it is there.
    var wanted: Int?
    /// Read already: nothing is asked again.
    var ladder: HLSLadder?
}

extension MediaLoader {
    /// Whether the loader is the one to read this. What it leaves out loads
    /// through FFmpeg, as everything did before it.
    static func canRead(_ resource: PlaybackResource, hosts: MediaHosts = .shared) -> Bool {
        guard resource.origin == .providerRemote, let url = URL(string: resource.url), url.absoluteString == resource.url,
              let host = url.host?.lowercased(), !hosts.isSteppedAside(host), allows(url) else { return false }
        // Playlists, and a host that wants its files read in small pieces.
        return !isPlaylist(resource) && MetalVideoView.httpStreamOptions(for: resource.url) == MetalVideoView.httpStreamOptions
    }

    static func isPlaylist(_ resource: PlaybackResource) -> Bool {
        resource.origin == .generatedRemote || ["m3u8", "m3u", "mpd"].contains((URL(string: resource.url)?.pathExtension ?? "").lowercased())
    }

    /// Never this Mac or the local network, not even through a redirect.
    static func allows(_ url: URL) -> Bool {
        guard (try? MediaResourcePolicy.remoteURL(url.absoluteString)) != nil else { return false }
        #if DEBUG
        // The player test set's servers are on this Mac.
        if ["127.0.0.1", "localhost"].contains(url.host), ProcessInfo.processInfo.environment["CS_PLAYER_SET_PLAN"] != nil { return true }
        #endif
        return !LocalDestination.isLocal(url)
    }

    static func make(for resource: PlaybackResource, headers: [String: String], userAgent: String, moreConnections: Bool) -> MediaLoader? {
        guard canRead(resource), let url = URL(string: resource.url) else { return nil }
        let source = Source(url: url, player: headers, userAgent: userAgent)
        return MediaLoader(source: source, allowsMoreConnections: moreConnections, transport: source.transport())
    }
}

extension MediaLoader.Source {
    /// The headers as the player would send them (`MetalVideoView.splitHeaders`).
    init(url: URL, player headers: [String: String], userAgent: String) {
        var sent: [String: String] = [:]
        for (name, value) in headers where !["user-agent", "referrer"].contains(name.lowercased()) { sent[name] = value }
        if let referrer = headers.first(where: { $0.key.lowercased() == "referrer" })?.value { sent["Referer"] = referrer }
        if !userAgent.isEmpty { sent["User-Agent"] = userAgent }
        self.init(url: url, headers: sent)
    }

    func transport() -> URLSessionMediaTransport {
        URLSessionMediaTransport(redirect: { MediaLoader.allows($0) ? MediaLoader.headers(self, for: $0) : nil })
    }
}

extension HLSScout {
    /// Nil for what isn't a playlist from the internet.
    static func make(for resource: PlaybackResource, headers: [String: String], userAgent: String, isCertain: Bool) -> HLSScout? {
        guard resource.origin == .providerRemote, let url = URL(string: resource.url), MediaLoader.allows(url),
              isCertain || ["m3u8", "m3u"].contains(url.pathExtension.lowercased()) else { return nil }
        let source = MediaLoader.Source(url: url, player: headers, userAgent: userAgent)
        return HLSScout(source: source, transport: source.transport())
    }
}

/// The loaders of one player: the one for the playing file and one for the
/// episode that comes next. Thread-safe, since a player is torn down off the
/// main thread.
final class MediaLoaderSlot: Sendable {
    struct Entry: Sendable {
        let id: UInt64
        let url: String
        let loader: MediaLoader
        var address: String { MediaLoaderStream.address(id, for: loader.source.url) }
    }

    private struct State { var current: Entry?; var next: Entry? }
    private let state = Mutex(State())

    deinit { clear() }

    var current: Entry? { state.withLock { $0.current } }

    /// Replaces the playing file's loader; the old one ends at once.
    func setCurrent(_ loader: MediaLoader?) -> Entry? {
        let entry = loader.map(Self.entry)
        let old = state.withLock { state -> [Entry] in
            defer { state.current = entry; state.next = nil }
            return [state.current, state.next].compactMap { $0 }
        }
        for entry in old { MediaLoaderStream.release(entry.id) }
        return entry
    }

    func setNext(_ loader: MediaLoader?) -> Entry? {
        let entry = loader.map(Self.entry)
        let old = state.withLock { state -> Entry? in
            defer { state.next = entry }
            return state.next
        }
        if let old { MediaLoaderStream.release(old.id) }
        return entry
    }

    /// The queued episode plays now.
    func advance() -> Entry? {
        let (old, entry) = state.withLock { state -> (Entry?, Entry?) in
            defer { state.current = state.next; state.next = nil }
            return (state.current, state.next)
        }
        if let old { MediaLoaderStream.release(old.id) }
        return entry
    }

    func clear() { _ = setCurrent(nil) }

    private static func entry(_ loader: MediaLoader) -> Entry {
        Entry(id: MediaLoaderStream.register(loader), url: loader.source.url.absoluteString, loader: loader)
    }
}
