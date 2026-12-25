import AppKit
import XCTest
@testable import CloudStream

/// Throwaway: the first seconds of playback through the app's own window and player.
@MainActor
final class StartProbeTests: XCTestCase {
    final class Log: @unchecked Sendable {
        let lock = NSLock()
        var frames: [(UInt64, Int)] = []
        var sizes: [(UInt64, Int, Int)] = []
        var lag: [(UInt64, Double)] = []
        var aspect = 16.0 / 9
        /// The frame number is drawn as 16 black or white cells across the top tenth of the picture.
        func frame(_ b: CVPixelBuffer) {
            let now = mach_absolute_time()
            CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(b) else { return }
            let w = Double(CVPixelBufferGetWidth(b)), h = Double(CVPixelBufferGetHeight(b)), row = CVPixelBufferGetBytesPerRow(b)
            let vw = min(w, h * aspect), vh = vw / aspect, x0 = (w - vw) / 2, y = Int((h - vh) / 2 + vh * 0.05)
            var n = 0
            for bit in 0..<16 {
                let x = Int(x0 + vw * (Double(bit) + 0.5) / 16)
                if base.load(fromByteOffset: y * row + x * 4 + 1, as: UInt8.self) > 128 { n |= 1 << bit }
            }
            lock.withLock {
                if n & 0x8000 != 0 { frames.append((now, n & 0x7fff)) }
                if sizes.last.map({ $0.1 != Int(w) || $0.2 != Int(h) }) ?? true { sizes.append((now, Int(w), Int(h))) }
            }
        }
    }

    func testStarts() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let base = env["CS_PROBE_BASE"], let slow = env["CS_PROBE_SLOW"], let list = env["CS_PROBE_LIST"] else { throw XCTSkip("no probe") }
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
        let num = UInt64(tb.numer), den = UInt64(tb.denom)
        let ns: @Sendable (UInt64) -> UInt64 = { $0 * num / den }
        // name:file:server:resume:options (+ separated)
        for item in list.split(separator: " ").map(String.init) {
            let p = item.components(separatedBy: ":")
            let log = Log(); log.aspect = p[1].contains("wide") ? 1280.0 / 536 : 16.0 / 9
            MetalVideoView.probeFrame = { log.frame($0) }
            PlayerWindowController.probeOld = p[4].contains("old")
            MetalVideoView.optionOverridesForTesting = p[4].split(separator: "+").compactMap {
                let kv = $0.split(separator: "=", maxSplits: 1).map(String.init); return kv.count == 2 ? (kv[0], kv[1]) : nil
            }
            AppEnvironment.defaults.removeObject(forKey: "PlayerWindowUserContentSize")
            let pinging = Task.detached {
                while !Task.isCancelled {
                    let sent = mach_absolute_time()
                    await MainActor.run { }
                    let late = Double(ns(mach_absolute_time() - sent)) / 1e6
                    if late > 8 { log.lock.withLock { log.lag.append((sent, late)) } }
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
            let details = DetailsDto(provider: "bench", url: "u", name: "Probe", type: "movie", posterUrl: nil, backgroundPosterUrl: nil,
                                     logoUrl: nil, plot: nil, year: nil, durationMinutes: nil, score: nil, tags: [], actors: [],
                                     contentRating: nil, comingSoon: false, episodes: [], movieData: nil)
            let link = StreamLinkDto(url: (p[2] == "slow" ? slow : base) + "/" + p[1], name: "Probe", source: "a", quality: 720, type: "VIDEO")
            let player = PlayerViewModel()
            player.preferences.autoSelectSubtitles = p[4].contains("subs")
            player.preferences.preferredSubtitleLanguages = ["en"]
            let t0 = mach_absolute_time()
            print("PROBE|\(item)|t0|\(ns(t0))")
            player.playResolved(details: details, episode: nil, links: [link], resumeAt: Double(p[3]).flatMap { $0 > 0 ? $0 : nil }, persistsProgress: false)
            PlayerWindowController.shared.present(player: player)
            try await Task.sleep(for: .seconds(p[2] == "slow" ? 14 : 9))
            let v = player.videoView as? MetalVideoView
            func prop(_ n: String) -> String { v?.diagnosticProperty(n) ?? "-" }
            print("PROBE|\(item)|info|\(v?.rendererName ?? "-") \(prop("hwdec-current")) \(prop("current-ao")) drop \(prop("frame-drop-count")) dec \(prop("decoder-frame-drop-count")) late \(prop("vo-delayed-frame-count")) mistimed \(prop("mistimed-frame-count")) phase \(player.phase) win \(Int(v?.bounds.width ?? 0))x\(Int(v?.bounds.height ?? 0))")
            pinging.cancel()
            let (frames, lag) = log.lock.withLock { (log.frames, log.lag) }
            print("PROBE|\(item)|frames|" + frames.map { "\(ns($0.0)),\($0.1)" }.joined(separator: " "))
            print("PROBE|\(item)|sizes|" + log.lock.withLock { log.sizes }.map { "\((ns($0.0) - ns(t0)) / 1_000_000)ms \($0.1)x\($0.2)" }.joined(separator: ", "))
            print("PROBE|\(item)|lag|" + lag.map { "\(ns($0.0)),\(Int($0.1))" }.joined(separator: " "))
            player.close(); PlayerWindowController.shared.closeWindow()
            MetalVideoView.probeFrame = nil
            try await Task.sleep(for: .seconds(1.5))
        }
        MetalVideoView.optionOverridesForTesting = []
    }
}
