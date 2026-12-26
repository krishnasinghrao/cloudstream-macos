import Foundation

/// Reads a stream's master playlist ahead of the player and, when nothing is
/// known about its host yet, loads a little of the best quality to see how
/// fast it comes. The player then opens the one quality that the line carries.
///
/// Whatever goes wrong here ends with nothing found, and the player loads the
/// address by itself as it always did.
final class HLSScout: @unchecked Sendable {
    struct Finding: Equatable, Sendable {
        var ladder: HLSLadder
        var quality: HLSLadder.Quality
        /// What the host delivered just now (bytes/s).
        var rate: Double?
    }

    struct Limits: Sendable {
        /// A playlist longer than this is none, or one the player should judge.
        var playlist = 1 << 20
        var playlistTime: TimeInterval = 5
        /// How long the speed is measured, at most and at least.
        var sample: TimeInterval = 0.8
        var shortSample: TimeInterval = 0.2
        /// Without a first byte the lowest quality starts.
        var sampleAnswer: TimeInterval = 2.5
    }

    private let limits: Limits
    private let transport: MediaTransport
    private let source: MediaLoader.Source
    // The transport calls back on its own queue.
    private let lock = NSLock()
    private var reading: Reading?
    private var closed = false
    private var heard = false
    private var asked: TimeInterval?

    init(source: MediaLoader.Source, transport: MediaTransport, limits: Limits = Limits()) {
        self.source = source
        self.transport = transport
        self.limits = limits
    }

    deinit { transport.close() }

    /// Ends whatever is being read; a waiting `look` finds nothing.
    func close() {
        let old = lock.withLock { closed = true; return reading }
        old?.finish()
        transport.close()
    }

    /// - Parameters:
    ///   - known: what this host delivered lately (bytes/s): no need to measure.
    ///   - ceiling: the most a quality may need (bits/s), after one that was too much.
    ///   - onLadder: the address turned out to hold several qualities.
    func look(known: Double?, ceiling: Int? = nil, onLadder: @Sendable () async -> Void = {}) async -> Finding? {
        guard let master = await playlist(source.url), var ladder = HLSLadder(playlist: master.text, from: master.from) else { return nil }
        ladder.cookies = master.cookies
        await onLadder()
        let speed = if let known { Speed.measured(known) } else { await measure(ladder) }
        var quality = switch speed {
        case .measured(let rate): ladder.best(for: rate * 8)
        // Something shows soon, and a better quality follows if the line has more.
        case .silent: ladder.qualities[0]
        // The player may still be let in where this wasn't.
        case .refused: ladder.top
        }
        if let ceiling, quality.bandwidth > ceiling { quality = ladder.qualities.last { $0.bandwidth <= ceiling } ?? ladder.qualities[0] }
        return Finding(ladder: ladder, quality: quality, rate: speed.rate)
    }

    /// How long a busy host asked to be left alone, in seconds.
    var askedToWait: TimeInterval? { lock.withLock { asked } }

    /// The host answered at least once.
    var hasAnswer: Bool { lock.withLock { heard } }

    // MARK: Measuring

    /// The start of the best quality's first piece, for under a second. A line
    /// that carries that quality shows it at once.
    private func measure(_ ladder: HLSLadder) async -> Speed {
        guard let list = await playlist(ladder.top.address), let piece = Self.firstPiece(in: list.text, from: list.from) else { return .refused }
        let enough = Double(ladder.top.bandwidth) / 8 / HLSLadder.share * 1.3
        let sample = Reading(limit: .max, keeps: false)
        guard begin(sample, at: piece.url, from: piece.offset, onData: { [limits] in
            guard let rate = sample.rate(after: limits.shortSample) else { return }
            if rate >= enough { sample.finish() }
        }) else { return .refused }
        await sample.wait(answer: limits.sampleAnswer, whole: limits.sample)
        end(sample)
        return sample.rate(after: 0).map(Speed.measured) ?? (sample.failed ? .refused : .silent)
    }

    /// How a host's speed turned out, in bytes a second.
    private enum Speed {
        case measured(Double), silent, refused

        var rate: Double? { if case .measured(let rate) = self { rate } else { nil } }
    }

    /// Where the first piece of a quality is, from its own playlist.
    static func firstPiece(in text: String, from base: URL) -> (url: URL, offset: Int64)? {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.first?.hasPrefix("#EXTM3U") == true else { return nil }
        var offset: Int64 = 0
        for line in lines {
            if line.hasPrefix("#EXT-X-BYTERANGE:"), let at = line.firstIndex(of: "@") {
                offset = Int64(line[line.index(after: at)...]) ?? 0
            } else if !line.isEmpty, !line.hasPrefix("#") {
                return URL(string: line, relativeTo: base).map { ($0.absoluteURL, offset) }
            }
        }
        return nil
    }

    // MARK: Reading

    private func playlist(_ url: URL) async -> (text: String, from: URL, cookies: String?)? {
        let reading = Reading(limit: limits.playlist, keeps: true)
        guard begin(reading, at: url, from: 0) else { return nil }
        await reading.wait(answer: limits.playlistTime, whole: limits.playlistTime)
        end(reading)
        return reading.text.map { ($0, reading.address ?? url, reading.cookies(for: reading.address ?? url)) }
    }

    private func begin(_ new: Reading, at url: URL, from offset: Int64, onData: @escaping @Sendable () -> Void = {}) -> Bool {
        let allowed = lock.withLock { () -> Bool in
            guard !closed else { return false }
            reading = new
            return true
        }
        guard allowed, let headers = headers(for: url) else { return false }
        new.transfer = transport.open(
            MediaRequest(url: url, headers: headers, from: offset, through: nil, lane: 0),
            events: MediaTransferEvents(
                response: { [weak self] _, response in
                    self?.lock.withLock {
                        self?.heard = true
                        if response.status == 429 { self?.asked = response.retryAfter }
                    }
                    return new.answered(response)
                },
                data: { _, data in
                    new.add(data)
                    onData()
                },
                end: { _, failure in new.ended(failure) }))
        return true
    }

    private func end(_ old: Reading) {
        old.transfer?.cancel()
        // The two hold each other.
        old.transfer = nil
        lock.withLock { if reading === old { reading = nil } }
    }

    private func headers(for url: URL) -> [String: String]? {
        guard MediaLoader.allows(url) else { return nil }
        return MediaLoader.headers(source, for: url)
    }

    /// One request and what it brought. Everything is guarded by its lock.
    private final class Reading: @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Int
        private let keeps: Bool
        private var bytes = 0
        private var body = Data()
        private var response: MediaResponse?
        private var firstAt: Date?
        private var firstBytes = 0
        private var lastAt: Date?
        private var complete = false
        private var over = false
        private var _transfer: MediaTransfer?

        init(limit: Int, keeps: Bool) { self.limit = limit; self.keeps = keeps }

        var transfer: MediaTransfer? {
            get { lock.withLock { _transfer } }
            set { lock.withLock { _transfer = newValue } }
        }

        func answered(_ new: MediaResponse) -> Bool {
            let good = (200..<300).contains(new.status)
            lock.withLock { response = new }
            if !good { finish() }
            return good
        }

        func add(_ data: Data) {
            let tooLong = lock.withLock { () -> Bool in
                let now = Date()
                if firstAt == nil { firstAt = now; firstBytes = data.count }
                lastAt = now
                bytes += data.count
                if keeps, bytes <= limit { body.append(data) }
                return bytes > limit
            }
            if tooLong { finish() }
        }

        func ended(_ failure: MediaTransferFailure?) {
            lock.withLock { complete = failure == nil }
            finish()
        }

        func finish() { lock.withLock { over = true } }

        /// Until it ends: after `answer` without a byte, or `whole` after the first one.
        func wait(answer: TimeInterval, whole: TimeInterval) async {
            let began = Date()
            while !Task.isCancelled {
                let (over, first) = lock.withLock { (self.over, firstAt) }
                if over || Date().timeIntervalSince(first ?? began) >= (first == nil ? answer : whole) { return }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        /// Bytes a second since the first ones came; nil before `least` seconds.
        /// What came with the first packet waited for it and says nothing.
        func rate(after least: TimeInterval) -> Double? {
            lock.withLock {
                guard let firstAt, let lastAt else { return nil }
                let end = complete ? lastAt : Date()
                let took = end.timeIntervalSince(firstAt)
                guard took >= least else { return complete && least == 0 ? Double(bytes) / 0.05 : nil }
                return took > 0.05 ? Double(bytes - firstBytes) / took : Double(bytes) / 0.05
            }
        }

        var address: URL? { lock.withLock { response?.url } }
        /// It ended without a byte.
        var failed: Bool { lock.withLock { over && bytes == 0 } }

        /// What the host set, as FFmpeg takes cookies: one `Set-Cookie` a line.
        func cookies(for url: URL) -> String? {
            guard let header = lock.withLock({ response?.headers["set-cookie"] }) else { return nil }
            let lines = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url)
                .map { "\($0.name)=\($0.value); path=\($0.path); domain=\($0.domain)" }
                .filter { !$0.contains(where: \.isNewline) }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }

        var text: String? {
            lock.withLock { complete && bytes <= limit && !body.isEmpty ? String(decoding: body, as: UTF8.self) : nil }
        }
    }
}
