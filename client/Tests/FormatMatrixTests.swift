import AppKit
import VideoToolbox
import XCTest
@testable import CloudStream

/// Throwaway: plays every clip of the format matrix through the app's own player view.
@MainActor
final class FormatMatrixTests: XCTestCase {
    private func cpu() -> Double {
        var u = rusage(); getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }
    private func mb() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return r == KERN_SUCCESS ? Int(info.phys_footprint >> 20) : 0
    }
    private func wait(_ seconds: Double, _ done: @MainActor () -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if done() { return true }; try await Task.sleep(for: .milliseconds(20)) }
        return done()
    }

    func testMatrix() async throws {
        guard let base = ProcessInfo.processInfo.environment["CS_MATRIX_BASE"],
              let names = ProcessInfo.processInfo.environment["CS_MATRIX_LIST"]?.split(separator: " ").map(String.init) else { throw XCTSkip("no matrix") }
        for (name, type) in [("h264", kCMVideoCodecType_H264), ("hevc", kCMVideoCodecType_HEVC), ("av1", kCMVideoCodecType_AV1), ("vp9", kCMVideoCodecType_VP9)] {
            VTRegisterSupplementalVideoDecoderIfAvailable(type)
            print("HW|\(name)|\(VTIsHardwareDecodeSupported(type))")
        }
        print("SCREEN|\(NSScreen.main?.frame.size ?? .zero)|scale \(NSScreen.main?.backingScaleFactor ?? 0)|edr \(NSScreen.main?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 0)|cores \(ProcessInfo.processInfo.activeProcessorCount)|ram \(ProcessInfo.processInfo.physicalMemory >> 20)")
        for name in names {
            let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 1728, height: 972))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1728, height: 972), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.level = .floating; window.contentView = view; window.orderFrontRegardless()
            var restarts = 0, failed = false, ended = false
            view.onPlaybackRestart = { restarts += 1 }; view.onPlaybackFailed = { failed = true }; view.onEndOfFile = { ended = true }
            let start = Date()
            view.setup(streamURL: name.hasPrefix("http") ? name : base + "/" + name, headers: [:], subtitles: [], startAt: nil)
            _ = try await wait(20) { restarts > 0 || failed }
            let first = Int(Date().timeIntervalSince(start) * 1000)
            guard restarts > 0, !failed else {
                print("MATRIX|\(name)|NOT PLAYED|\(failed ? view.lastFailureReason : "timeout")|\(first) ms")
                view.shutdown(); window.close(); try await Task.sleep(for: .milliseconds(300)); continue
            }
            try await Task.sleep(for: .milliseconds(700))
            func prop(_ n: String) -> String { view.diagnosticProperty(n) ?? "-" }
            let c0 = cpu(), f0 = view.presentedFrameCount, t0 = Date(), p0 = Double(prop("time-pos")) ?? 0
            try await Task.sleep(for: .seconds(3))
            let span = Date().timeIntervalSince(t0)
            let load = Int((cpu() - c0) / span * 100), fps = Double(view.presentedFrameCount - f0) / span
            let speed = ((Double(prop("time-pos")) ?? 0) - p0) / span
            let info = [prop("hwdec-current"), prop("video-format"), prop("video-params/pixelformat"), prop("video-params/gamma"),
                        prop("audio-codec-name"), "\(prop("audio-params/channel-count"))ch>\(prop("audio-out-params/channel-count"))ch",
                        "drop \(prop("frame-drop-count"))/\(prop("decoder-frame-drop-count"))", "subs \(prop("track-list/count"))"].joined(separator: " ")
            let memory = mb(), before = restarts, seekStart = Date()
            view.seekForMatrix(1)
            let sought = try await wait(8) { restarts > before }
            print("MATRIX|\(name)|played|first \(first) ms|\(String(format: "%.1f", fps)) fps|speed \(String(format: "%.2f", speed))|cpu \(load)%|\(memory) MB|seek \(sought ? String(Int(Date().timeIntervalSince(seekStart) * 1000)) : "none")|\(info)|failed \(failed) ended \(ended)")
            view.shutdown(); window.close(); try await Task.sleep(for: .milliseconds(400))
        }
    }
}
private extension MetalVideoView {
    func seekForMatrix(_ t: Double) { seek(to: t) }
}
