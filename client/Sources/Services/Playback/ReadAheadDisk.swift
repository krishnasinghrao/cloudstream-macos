import Foundation

/// How much of this Mac's disk a playing video may use to be ready minutes
/// ahead. mpv writes the file (`cache-on-disk`) and takes its name away at
/// once, so nothing is left to find when the video closes or the app
/// crashes; our patch gives back what was played.
enum ReadAheadDisk {
    static let most: Int64 = 6 << 30
    /// With less than this the video stays in memory, as it always did.
    static let least: Int64 = 1 << 30
    /// At most one part in this many of what is free.
    static let share: Int64 = 10
    /// Of a video kept on disk, mpv keeps this in memory: where each picture
    /// lies, not the picture.
    static let indexBytes = 64 << 20
    /// The room for what was just played, for going back a little.
    static let behindShare = 0.25
    /// What mpv notes about a second of video, near enough: a hundred
    /// packets of picture and sound, each some 300 bytes.
    static let indexBytesPerSecond = 32 << 10

    static func budget(free: Int64?) -> Int64? {
        guard let free else { return nil }
        let budget = min(most, free / share)
        return budget >= least ? budget : nil
    }

    /// Only this account can read it. Nil when it can't be made.
    static let folder: URL? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let folder = caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.lagradost.cloudstreammac", isDirectory: true)
            .appendingPathComponent("ReadAhead", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return folder
        } catch { return nil }
    }()

    static func budget() -> Int64? {
        guard let folder, let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]) else { return nil }
        return budget(free: values.volumeAvailableCapacity.map(Int64.init))
    }

    /// How many seconds of a video fit ahead, and how many behind.
    static func seconds(of bitrate: Double, in budget: Int64) -> (ahead: Double, behind: Double) {
        let all = Double(budget) * 8 / max(bitrate, 1)
        return (all * (1 - behindShare), all * behindShare)
    }
}
