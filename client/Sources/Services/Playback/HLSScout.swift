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
        /// How long the speed is measured: at least, usually, and while it
        /// still grows. A distant host sends little at first, however fast
        /// the line, and nothing corrects the choice later.
        var shortSample: TimeInterval = 0.2
        var sample: TimeInterval = 0.8
        var longSample: TimeInterval = 2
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
    ///   - limit: the largest height wanted; 0 is any.
    ///   - onLadder: the address turned out to hold several qualities.
    func look(known: Double?, upTo limit: Int = 0, onLadder: @Sendable () async -> Void = {}) async -> Finding? {
        guard let ladder = await self.ladder() else { return nil }
        await onLadder()
        let speed = if let known { Speed.measured(known) } else { await measure(ladder.best(upTo: limit)) }
        let quality = switch speed {
        case .measured(let rate): ladder.best(for: rate * 8, upTo: limit)
        // Something shows, at least.
        case .silent: ladder.best(for: 0, upTo: limit)
        // The player may still be let in where this wasn't.
        case .refused: ladder.best(upTo: limit)
        }
        return Finding(ladder: ladder, quality: quality, rate: speed.rate)
    }

    /// What the address offers, when that is several qualities.
    func ladder() async -> HLSLadder? {
        guard let master = await playlist(source.url), var ladder = HLSLadder(playlist: master.text, from: master.from) else { return nil }
        ladder.cookies = master.cookies
        return ladder
    }

    /// How long a busy host asked to be left alone, in seconds.
    var askedToWait: TimeInterval? { lock.withLock { asked } }

    /// The host answered at least once.
    var hasAnswer: Bool { lock.withLock { heard } }

    // MARK: Measuring

    /// The start of the first piece of the best quality wanted. A line that
    /// carries that quality shows it at once.
    private func measure(_ best: HLSLadder.Quality) async -> Speed {
        guard let list = await playlist(best.address), let piece = Self.firstPiece(in: list.text, from: list.from) else { return .refused }
        let enough = Double(best.bandwidth) / 8 / HLSLadder.share * 1.3
        let sample = Reading(limit: .max, keeps: false)
        guard begin(sample, at: piece.url, from: piece.offset) else { return .refused }
        await sample.wait(answer: limits.sampleAnswer, whole: limits.longSample) { [limits] in
            if let rate = sample.rate(after: limits.shortSample), rate >= enough { return true }
            guard let (now, before) = sample.latest(limits.sample / 2) else { return false }
            return now >= enough || now < before * 1.3
        }
        end(sample)
        guard let rate = sample.rate(after: 0) else { return sample.failed ? .refused : .silent }
        return .measured(max(rate, sample.latest(limits.sample / 2)?.now ?? 0))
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

    private func begin(_ new: Reading, at url: URL, from offset: Int64) -> Bool {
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
                data: { _, data in new.add(data) },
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
        /// When how much came, for a speed.
        private var arrivals: [(at: Date, bytes: Int)] = []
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
                if !keeps { arrivals.append((now, data.count)) } else if bytes <= limit { body.append(data) }
                return bytes > limit
            }
            if tooLong { finish() }
        }

        func ended(_ failure: MediaTransferFailure?) {
            lock.withLock { complete = failure == nil }
            finish()
        }

        func finish() { lock.withLock { over = true } }

        /// Until it ends or is `enough`: after `answer` without a byte, or `whole` after the first one.
        func wait(answer: TimeInterval, whole: TimeInterval, enough: () -> Bool = { false }) async {
            let began = Date()
            while !Task.isCancelled {
                let (over, first) = lock.withLock { (self.over, firstAt) }
                if over || Date().timeIntervalSince(first ?? began) >= (first == nil ? answer : whole) || enough() { return }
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

        /// Bytes a second in the last `stretch` and in the one before it; nil
        /// until both are over.
        func latest(_ stretch: TimeInterval) -> (now: Double, before: Double)? {
            lock.withLock {
                guard let firstAt, let lastAt else { return nil }
                let end = complete ? lastAt : Date(), middle = end.addingTimeInterval(-stretch), start = middle.addingTimeInterval(-stretch)
                guard start >= firstAt else { return nil }
                var now = 0, before = 0
                for arrival in arrivals where arrival.at > start { if arrival.at > middle { now += arrival.bytes } else { before += arrival.bytes } }
                return (Double(now) / stretch, Double(before) / stretch)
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
