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
        if url.host == "127.0.0.1", ProcessInfo.processInfo.environment["CS_PLAYER_SET_PLAN"] != nil { return true }
        #endif
        return !LocalDestination.isLocal(url)
    }

    static func make(for resource: PlaybackResource, headers: [String: String], userAgent: String, moreConnections: Bool) -> MediaLoader? {
        guard canRead(resource), let url = URL(string: resource.url) else { return nil }
        var sent: [String: String] = [:]
        for (name, value) in headers where !["user-agent", "referrer"].contains(name.lowercased()) { sent[name] = value }
        // Same meaning as `MetalVideoView.splitHeaders`.
        if let referrer = headers.first(where: { $0.key.lowercased() == "referrer" })?.value { sent["Referer"] = referrer }
        if !userAgent.isEmpty { sent["User-Agent"] = userAgent }
        let source = Source(url: url, headers: sent)
        return MediaLoader(source: source, allowsMoreConnections: moreConnections,
                           transport: URLSessionMediaTransport(redirect: { allows($0) ? MediaLoader.headers(source, for: $0) : nil }))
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
