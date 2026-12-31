import Foundation
import Synchronization

/// The start and the index of the files opened last. The index of a two-hour
/// film in one MP4 file is about 3.6 MB, and nothing shows before all of it is
/// there: opening the film again, also by a fresh link, needn't wait for it twice.
final class OpenedFiles: Sendable {
    typealias Part = (start: Int64, data: Data)

    private struct File: Sendable {
        let size: Int64
        let parts: [Part]
        var bytes: Int { parts.reduce(0) { $0 + $1.data.count } }

        func begins(with data: Data) -> Bool { parts.contains { $0.start == 0 && $0.data.starts(with: data) } }
    }

    static let shared = OpenedFiles()
    /// Files of one size that begin with the same bytes, this many, are one file.
    static let beginning = 4 << 10
    private static let mostFiles = 4
    private static let mostBytes = 32 << 20

    private let files = Mutex<[File]>([])

    func parts(size: Int64, beginning: Data) -> [Part]? {
        files.withLock { files in files.first { $0.size == size && $0.begins(with: beginning) }?.parts }
    }

    func remember(size: Int64, parts: [Part]) {
        guard let beginning = parts.first(where: { $0.start == 0 })?.data.prefix(Self.beginning), beginning.count == Self.beginning else { return }
        files.withLock { files in
            files.removeAll { $0.size == size && $0.begins(with: beginning) }
            files.insert(File(size: size, parts: parts), at: 0)
            while files.count > Self.mostFiles || files.count > 1 && files.reduce(0, { $0 + $1.bytes }) > Self.mostBytes { files.removeLast() }
        }
    }
}
