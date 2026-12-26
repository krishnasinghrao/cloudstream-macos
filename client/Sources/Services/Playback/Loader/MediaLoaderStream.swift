import Foundation
import Synchronization

/// Hands a ``MediaLoader`` to mpv as a stream of its own kind,
/// `csmedia://<number>/video.<ending>`. Only an address made here names a
/// loader; mpv refuses the scheme inside playlists that come from a server.
enum MediaLoaderStream {
    static let scheme = "csmedia"

    private struct Registry {
        var last: UInt64 = 0
        var loaders: [UInt64: MediaLoader] = [:]
    }

    private static let registry = Mutex(Registry())

    /// Makes the loader reachable until `release`.
    static func register(_ loader: MediaLoader) -> UInt64 {
        registry.withLock { registry in
            registry.last += 1
            registry.loaders[registry.last] = loader
            return registry.last
        }
    }

    /// Ends the loader and everything that reads from it.
    static func release(_ id: UInt64) {
        registry.withLock { $0.loaders.removeValue(forKey: id) }?.close()
    }

    static func address(_ id: UInt64, for url: URL) -> String {
        // Some formats are told apart by the name's ending alone.
        let ending = url.pathExtension.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(5)
        return "\(scheme)://\(id)/video" + (ending.isEmpty ? "" : ".\(ending)")
    }

    static func id(in address: String) -> UInt64? {
        guard address.hasPrefix(scheme + "://") else { return nil }
        return UInt64(address.dropFirst(scheme.count + 3).prefix { $0 != "/" })
    }

    /// The address of a loader that plays exactly this file now, for the previews.
    static func playing(_ url: String) -> String? {
        registry.withLock { registry in
            registry.loaders.first { $0.value.source.url.absoluteString == url && $0.value.isServing }
                .map { address($0.key, for: $0.value.source.url) }
        }
    }

    /// Teaches an mpv core the scheme. Call before anything is loaded.
    @discardableResult
    static func attach(to mpv: OpaquePointer, as purpose: MediaLoader.Reader.Purpose) -> Bool {
        let status = switch purpose {
        case .video: mpv_stream_cb_add_ro(mpv, scheme, nil) { _, address, info in MediaLoaderStream.open(address, info, .video) }
        case .preview: mpv_stream_cb_add_ro(mpv, scheme, nil) { _, address, info in MediaLoaderStream.open(address, info, .preview) }
        }
        return status >= 0
    }

    private static func open(_ address: UnsafeMutablePointer<CChar>?, _ info: UnsafeMutablePointer<mpv_stream_cb_info>?,
                             _ purpose: MediaLoader.Reader.Purpose) -> Int32 {
        guard let address, let info, let id = id(in: String(cString: address)),
              let reader = registry.withLock({ $0.loaders[id] })?.openReader(purpose) else { return Int32(MPV_ERROR_LOADING_FAILED.rawValue) }
        // Balanced in `close_fn`, which mpv calls once, last.
        info.pointee.cookie = Unmanaged.passRetained(reader).toOpaque()
        info.pointee.read_fn = { cookie, buffer, count in
            guard let cookie, let buffer else { return -1 }
            let reader = Unmanaged<MediaLoader.Reader>.fromOpaque(cookie).takeUnretainedValue()
            return Int64(reader.read(into: UnsafeMutableRawBufferPointer(start: buffer, count: Int(clamping: count))))
        }
        info.pointee.seek_fn = { cookie, offset in
            guard let cookie else { return -1 }
            return Unmanaged<MediaLoader.Reader>.fromOpaque(cookie).takeUnretainedValue().seek(to: offset) ? offset : -1
        }
        info.pointee.size_fn = { cookie in
            guard let cookie else { return -1 }
            return Unmanaged<MediaLoader.Reader>.fromOpaque(cookie).takeUnretainedValue().size() ?? -1
        }
        info.pointee.cancel_fn = { cookie in
            guard let cookie else { return }
            Unmanaged<MediaLoader.Reader>.fromOpaque(cookie).takeUnretainedValue().cancel()
        }
        info.pointee.close_fn = { cookie in
            guard let cookie else { return }
            Unmanaged<MediaLoader.Reader>.fromOpaque(cookie).takeRetainedValue().close()
        }
        return 0
    }
}
