import Foundation

/// Consecutive bytes of a file, kept as they arrived. Not thread-safe: its
/// owner (``MediaLoader``) guards it.
final class ByteRun {
    private var chunks: [(start: Int64, data: Data)] = []
    /// Chunks before this index were let go of.
    private var first = 0
    /// The first byte still held.
    private(set) var base: Int64
    /// One past the last byte that arrived.
    private(set) var edge: Int64

    init(at start: Int64) { base = start; edge = start }

    var held: Int64 { edge - base }

    func holds(_ position: Int64) -> Bool { base <= position && position < edge }

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        chunks.append((edge, data))
        edge += Int64(data.count)
    }

    /// Copies from `position` until the chunk ends or `buffer` is full, and returns how much.
    func copy(from position: Int64, into buffer: UnsafeMutableRawBufferPointer) -> Int {
        guard holds(position), !buffer.isEmpty else { return 0 }
        var copied = 0
        var index = chunkIndex(of: position)
        while index < chunks.count, copied < buffer.count {
            let chunk = chunks[index]
            let offset = Int(position + Int64(copied) - chunk.start)
            let count = min(chunk.data.count - offset, buffer.count - copied)
            let from = chunk.data.startIndex + offset
            chunk.data.copyBytes(to: UnsafeMutableRawBufferPointer(rebasing: buffer[copied..<copied + count]), from: from..<from + count)
            copied += count
            index += 1
        }
        return copied
    }

    /// Lets go of whole chunks that end before `position`.
    func trim(before position: Int64) {
        while first < chunks.count, chunks[first].start + Int64(chunks[first].data.count) <= position {
            chunks[first].data = Data()
            first += 1
        }
        base = first < chunks.count ? max(base, chunks[first].start) : edge
        if first > 64, first * 2 > chunks.count {
            chunks.removeFirst(first)
            first = 0
        }
    }

    /// A run that arrived at `start` drops what another already covers.
    func skip(to position: Int64) {
        guard position > base else { return }
        trim(before: position)
        if edge < position { chunks = []; first = 0; edge = position }
        base = max(base, position)
    }

    private func chunkIndex(of position: Int64) -> Int {
        var low = first, high = chunks.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if chunks[middle].start <= position { low = middle } else { high = middle - 1 }
        }
        return low
    }
}
