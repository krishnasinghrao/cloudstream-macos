import Foundation

/// Loads one video file (MP4, MKV and the like) for the player.
///
/// It reads the file over one connection, as every player does. Only when
/// that one is slower than the video plays does it open more, each reading a
/// piece further ahead. Every request is open-ended: a piece takes over from
/// the request before it only once it has delivered, so a host that refuses
/// a second connection costs nothing, and the last request just runs on.
///
/// The player's own thread calls `Reader.read`, which waits for data; the
/// transport's queue delivers it. One lock guards everything.
final class MediaLoader: @unchecked Sendable {
    struct Source: Sendable {
        var url: URL
        /// Everything to send to the file's own host, the user agent included.
        var headers: [String: String]
    }

    enum Outcome: Equatable, Sendable {
        case open
        /// This loader can't read the file; FFmpeg may (a short code).
        case stepsAside(String)
        /// Nothing can, for now: `http_404`, `connection`.
        case failed(String)
    }

    /// Bytes and times that decide what the loader does.
    struct Limits: Sendable {
        /// Held ahead of the player by the only request, and by the furthest of several.
        var window: Int64 = 8 << 20
        /// Held ahead in all while several requests run.
        var aheadInAll: Int64 = 48 << 20
        /// Kept behind: files whose sound and picture lie apart are read back and forth.
        var behind: Int64 = 4 << 20
        /// A jump ahead shorter than this waits for the running request.
        var shortJump: Int64 = 256 << 10
        var firstPiece: Int64 = 512 << 10
        var largestPiece: Int64 = 16 << 20
        var mostConnections = 5
        /// A source is too slow below this many times the video's rate …
        var enough = 1.15
        /// … and gets as many connections as this many times the rate takes.
        var aim = 1.5
        /// At first there is nothing in hand to ride out the seams between the pieces.
        var firstAim = 2.2
        /// More connections must bring this much more, or they go again.
        var gain = 1.2
        var sample: TimeInterval = 0.8
        var trial: TimeInterval = 4
        /// Without an answer or a byte for this long, a request is given up.
        var silence: TimeInterval = 10
        var helperSilence: TimeInterval = 5
        /// How long a request the player left stays open for its return.
        var parking: TimeInterval = 6
        /// Tries and time before a file that never opened has failed.
        var openingTries = 4
        /// The longest a busy host is waited for before the file opened.
        var openingWait: TimeInterval = 4
        /// Once the player has run dry, a source that keeps failing gets this long.
        var starving: TimeInterval = 15
        /// The start and the index of the file, kept for the timeline previews and the next opening.
        var kept: Int64 = 16 << 20
    }

    /// Numbers for the log.
    struct Summary: Sendable {
        var requests = 0
        var helpers = 0
        var refused = 0
        var mostConnections = 1
        var bytes: Int64 = 0
    }

    /// One open-ended request and what it brought. Guarded by `condition`.
    private final class Span: @unchecked Sendable {
        let start: Int64
        let run: ByteRun
        let isHelper: Bool
        var transfer: MediaTransfer?
        var lane = 0
        var paused = false
        var answered = false
        var delivered = false
        var opened = Date.distantPast
        /// Where its latest request began.
        var openedAt: Int64 = 0
        var lastSign = Date.distantPast

        init(at start: Int64, helper: Bool) { self.start = start; run = ByteRun(at: start); isHelper = helper }
        var edge: Int64 { run.edge }
    }

    let source: Source
    private let limits: Limits
    private let hosts: MediaHosts
    private let transport: MediaTransport
    private let opened: OpenedFiles
    private let allowsMoreConnections: Bool
    private let condition = NSCondition()

    // Everything below is guarded by `condition`.
    private var ending = Outcome.open
    private var closed = false
    private var address: URL
    private var size: Int64?
    /// The requests from the player's position on, in order, without gaps.
    private var chain: [Span] = []
    /// The place the player left last, in case it comes back.
    private var parked: (span: Span, since: Date)?
    private var position: Int64 = 0
    private var reader: Reader?
    private var usedLanes: Set<Int> = []
    private var loaded = false
    /// Some of the file arrived: from here on it is this loader's to finish.
    private var begun = false
    private var summary = Summary()

    // Speed
    private var needed: Double?
    private var connections = 1 {
        didSet {
            guard (connections > 1) != (oldValue > 1), let severalHandler else { return }
            let several = connections > 1
            DispatchQueue.main.async { severalHandler(several) }
        }
    }
    private var sampleStart: Date?
    private var sampleBytes: Int64 = 0
    private var sampleRested = false
    private var trial: (since: Date, from: Double)?
    private var pieceSize: Int64 = 0
    private var lastRate: Double?
    /// How long a request takes to be answered.
    private var latency: TimeInterval = 0
    private var jumps: [Date] = []

    // Trouble
    private var failures = 0
    /// Failures in a row while other requests were open.
    private var crowded = 0
    private var notBefore = Date.distantPast
    private var lastFailure = "connection"
    private var final: String?
    private var retriedSource = false
    /// A busy host said to come back after this long, which is more than the opening waits.
    private var asked: TimeInterval?
    private var starvingSince: Date?
    private var troubleSince: Date?
    /// The player jumped and has had nothing from there yet.
    private var dryAfterJump: Date?

    /// The start and the index, as far as the player read them to open the file.
    private var kept: [ByteRun] = []
    private var keptBytes: Int64 = 0
    /// Whether this file was opened before is known.
    private var recalled = false

    // Previews
    private var side: SideFetch?
    private var sideRuns: [ByteRun] = []
    private var sideNotBefore = Date.distantPast
    private var sideEnd: Int64 = -1
    private var sideLength: Int64 = 0

    init(source: Source, hosts: MediaHosts = .shared, opened: OpenedFiles = .shared, allowsMoreConnections: Bool = true,
         limits: Limits = Limits(), transport: MediaTransport) {
        self.source = source
        self.hosts = hosts
        self.opened = opened
        self.allowsMoreConnections = allowsMoreConnections
        self.limits = limits
        self.transport = transport
        address = source.url
    }

    deinit { transport.close() }

    // MARK: - The owner's side

    /// Asks for the start of the file before the player does.
    func start() {
        withLock { if chain.isEmpty, !closed { fill(now: .now) } }
    }

    var outcome: Outcome { withLock { ending } }
    var log: Summary { withLock { summary } }
    var fileSize: Int64? { withLock { size } }
    /// How long a busy host asked to be left alone; nil when it didn't.
    var askedToWait: TimeInterval? { withLock { asked } }
    var isServing: Bool { withLock { ending == .open && !closed && size != nil && loaded } }

    /// The player knows how long the video is: with the file's size, that
    /// says how fast it has to load. Returns the average in bytes a second.
    @discardableResult
    func noteDuration(_ seconds: Double) -> Double? {
        guard seconds.isFinite, seconds > 1 else { return nil }
        return withLock {
            guard let size else { return nil }
            let average = Double(size) / seconds
            needed = max(needed ?? 0, average)
            evaluate(now: .now)
            return average
        }
    }

    /// The player opened the file: from here on it is one long read.
    func noteLoaded() {
        withLock {
            loaded = true
            if let size { opened.remember(size: size, parts: kept.map { (start: $0.base, data: $0.data) }) }
        }
    }

    /// The player stopped to wait for data, or goes on.
    func noteStarving(_ starving: Bool) {
        withLock {
            starvingSince = starving ? starvingSince ?? .now : nil
            // It waits although the average is met: this part needs more.
            if starving, loaded, let needed, connections == 1, let rate = currentRate(now: .now), rate >= needed * limits.enough {
                self.needed = rate * 1.1
            }
            condition.broadcast()
        }
    }

    /// Ends every request and every waiting read. Final.
    func close() {
        withLock {
            closed = true
            for span in chain { span.transfer = nil }
            chain = []
            parked = nil
            side = nil
            condition.broadcast()
        }
        transport.close()
    }

    /// Called once, off the main thread, when a file that was playing can't
    /// be read any further. The argument is the reason, as in `Outcome`.
    var onFailure: (@Sendable (String) -> Void)? {
        get { withLock { failureHandler } }
        set { withLock { failureHandler = newValue } }
    }
    private var failureHandler: (@Sendable (String) -> Void)?

    /// Called on the main thread when the source turned out too slow for one
    /// connection and gets more, and when it is back at one.
    var onSeveralConnections: (@Sendable (Bool) -> Void)? {
        get { withLock { severalHandler } }
        set { withLock { severalHandler = newValue } }
    }
    private var severalHandler: (@Sendable (Bool) -> Void)?

    private func withLock<T>(_ body: () -> T) -> T {
        condition.lock()
        defer { condition.unlock() }
        return body()
    }

    // MARK: - Reading

    /// One open stream of the player's: the video itself, or a timeline
    /// preview, which looks at places of its own.
    final class Reader: @unchecked Sendable {
        enum Purpose { case video, preview }
        let purpose: Purpose
        private let loader: MediaLoader
        // Guarded by the loader's lock.
        fileprivate var position: Int64 = 0
        fileprivate var cancelled = false

        fileprivate init(loader: MediaLoader, purpose: Purpose) { self.loader = loader; self.purpose = purpose }

        /// Waits for data. 0 at the end of the file, -1 when there won't be any.
        func read(into buffer: UnsafeMutableRawBufferPointer) -> Int {
            purpose == .video ? loader.readVideo(self, buffer) : loader.readPreview(self, buffer)
        }

        func seek(to target: Int64) -> Bool {
            guard target >= 0 else { return false }
            loader.withLock { position = target }
            return true
        }

        /// Waits for the host's first answer; nil when there is none.
        func size() -> Int64? { loader.waitForSize(self) }

        /// Any thread. A read that waits returns.
        func cancel() { loader.withLock { cancelled = true; loader.condition.broadcast() } }

        func close() { loader.detach(self) }
    }

    /// Nil while another stream reads the video.
    func openReader(_ purpose: Reader.Purpose) -> Reader? {
        withLock {
            guard !closed, ending == .open else { return nil }
            let new = Reader(loader: self, purpose: purpose)
            if purpose == .video {
                guard reader == nil else { return nil }
                reader = new
            }
            return new
        }
    }

    private func detach(_ old: Reader) {
        withLock {
            old.cancelled = true
            if reader === old { reader = nil }
            if old.purpose == .preview { cancelSide() }
        }
    }

    private func isOver(_ reader: Reader) -> Bool { closed || reader.cancelled || ending != .open }

    private func waitForSize(_ reader: Reader) -> Int64? {
        withLock {
            while size == nil {
                if isOver(reader) { return nil }
                if reader.purpose == .video { fill(now: .now); checkSilence(now: .now) }
                if size == nil, !isOver(reader) { wait() }
            }
            return size
        }
    }

    private func wait() { _ = condition.wait(until: Date().addingTimeInterval(0.1)) }

    private func readVideo(_ reader: Reader, _ buffer: UnsafeMutableRawBufferPointer) -> Int {
        withLock {
            while true {
                if isOver(reader) { return -1 }
                position = reader.position
                if let size, position >= size { return 0 }
                let now = Date()
                let covering = chainIndex(covering: position)
                if let covering {
                    let run = chain[covering].run
                    let count = run.copy(from: position, into: buffer)
                    if count > 0 {
                        if !loaded { keep(position, buffer, count) }
                        reader.position += Int64(count)
                        position = reader.position
                        dryAfterJump = nil
                        letGo()
                        balance(now: now)
                        fill(now: now)
                        return count
                    }
                }
                // The start or the index once more, after a jump. Not while a request
                // brings the same: reading ahead of it would need another one.
                if covering.map({ !chain[$0].delivered }) ?? true, let count = copyKept(position, buffer) {
                    reader.position += Int64(count)
                    return count
                }
                if covering == nil { jump(now: now) }
                // Also wakes a request that was held just short of here.
                balance(now: now)
                fill(now: now)
                checkSilence(now: now)
                giveUp(now: now)
                if isOver(reader) { return -1 }
                wait()
            }
        }
    }

    /// The part of the chain that has `target`, or will have it soon.
    private func chainIndex(covering target: Int64) -> Int? {
        if let held = chain.firstIndex(where: { $0.run.holds(target) }) { return held }
        return chain.indices.first { index in
            let span = chain[index]
            return span.edge <= target && target - span.edge <= shortJump && target < limit(of: index)
        }
    }

    /// Fast sources get through more in the time a new request would take.
    private var shortJump: Int64 {
        max(limits.shortJump, Int64((currentRate(now: .now) ?? 0) * 0.4))
    }

    /// The player went somewhere the chain doesn't reach. What it leaves is
    /// kept open for a moment: it reads the index at the end of a file and
    /// comes back, or goes back and forth between picture and sound.
    private func jump(now: Date) {
        jumps = jumps.filter { now.timeIntervalSince($0) < 10 } + [now]
        restartSample()
        trial = nil
        if loaded, dryAfterJump == nil { dryAfterJump = now }
        // The one that served it last, and what else it had.
        let leaving = chain.last { $0.start <= lastServed && $0.edge >= lastServed } ?? chain.first
        for span in chain where span !== leaving { stop(span) }
        chain = []
        let back = parked
        parked = nil
        if let leaving {
            if hosts.isSingle(host) || leaving.edge == leaving.start { stop(leaving) }
            else { rest(leaving); parked = (leaving, now) }
        }
        if let span = back?.span {
            if span.run.base <= position, position <= span.edge, position < size ?? .max {
                chain = [span]
                wake(span, now: now)
            } else {
                stop(span)
            }
        }
        if chain.isEmpty { chain = [Span(at: position, helper: false)] }
        pieceSize = firstPiece
        // Another place is another matter for a source in trouble.
        if final == nil { notBefore = min(notBefore, now) }
    }

    private var lastServed: Int64 = 0

    /// Drops what lies behind the player.
    private func letGo() {
        lastServed = position
        let keepFrom = position - limits.behind
        while chain.count > 1, chain[0].edge < keepFrom, isFinished(0) {
            stop(chain[0])
            chain.removeFirst()
        }
        for span in chain where span.run.base < keepFrom { span.run.trim(before: keepFrom) }
    }

    // MARK: - Requests

    /// Where a part ends: at the next one that has delivered, or with the file.
    private func limit(of index: Int) -> Int64 {
        for next in chain[(index + 1)...] where next.delivered { return next.start }
        return size ?? .max
    }

    private func isFinished(_ index: Int) -> Bool { chain[index].edge >= limit(of: index) }

    private var host: String { address.host?.lowercased() ?? "" }

    private var running: Int { chain.count { $0.transfer != nil } }

    /// Opens what is missing: the part the player waits for, then the parts
    /// between, then more pieces ahead while several connections help.
    private func fill(now: Date) {
        guard !closed, ending == .open, final == nil else { return }
        if chain.isEmpty { chain = [Span(at: position, helper: false)] }
        if let since = parked?.since, now.timeIntervalSince(since) > limits.parking, let span = parked?.span, span.transfer != nil { stop(span) }
        guard now >= notBefore else { return }
        let current = chainIndex(covering: position) ?? 0
        for index in chain.indices where index >= current && chain[index].transfer == nil && !isFinished(index) {
            if index == current || running < connections { open(chain[index], now: now) }
        }
        guard connections > 1, let size, pieceSize > 0 else { return }
        while running < connections, let last = chain.last, last.transfer != nil, ahead < limits.aheadInAll, hosts.allowsMore(host, now: now) {
            // Not nearer than the request before it gets while this one is answered.
            let reach = Int64((lastRate ?? 0) / Double(connections) * latency * 1.5)
            let start = max(last.start + pieceSize, last.edge + max(pieceSize / 2, reach))
            guard start < size - (1 << 20) else { return }
            let piece = Span(at: start, helper: true)
            chain.append(piece)
            summary.helpers += 1
            open(piece, now: now)
            pieceSize = min(limits.largestPiece, pieceSize + pieceSize / 2)
        }
    }

    /// Bytes held or on their way in front of the player.
    private var ahead: Int64 {
        var total: Int64 = 0
        for index in chain.indices {
            let span = chain[index]
            let end = index + 1 < chain.count ? chain[index + 1].start : span.edge
            total += max(0, end - max(position, span.start))
        }
        return total
    }

    private func open(_ span: Span, now: Date) {
        let lane = (0...).first { !usedLanes.contains($0) } ?? 0
        usedLanes.insert(lane)
        span.lane = lane
        span.answered = false
        span.paused = false
        span.lastSign = now
        span.opened = now
        span.openedAt = span.edge
        hosts.noteRequest(host, now: now)
        summary.requests += 1
        span.transfer = transport.open(
            MediaRequest(url: address, headers: Self.headers(source, for: address), from: span.edge, through: nil, lane: lane),
            events: MediaTransferEvents(
                response: { [weak self, weak span] transfer, response in
                    guard let self, let span else { return false }
                    return self.withLock { self.answered(span, transfer, response) }
                },
                data: { [weak self, weak span] transfer, data in
                    guard let self, let span else { return }
                    self.withLock { self.received(span, transfer, data) }
                },
                end: { [weak self, weak span] transfer, failure in
                    guard let self, let span else { return }
                    self.withLock { self.ended(span, transfer, failure) }
                }))
        summary.mostConnections = max(summary.mostConnections, running)
    }

    /// A header set for one address: everything for the file's own origin,
    /// only what is no secret for any other a redirect leads to.
    static func headers(_ source: Source, for target: URL) -> [String: String] {
        var headers = source.headers.filter { $0.key.lowercased() != "range" }
        if MediaResourcePolicy.origin(source.url.absoluteString) != MediaResourcePolicy.origin(target.absoluteString) {
            headers = headers.filter { MediaResourcePolicy.shareableHeaders.contains($0.key.lowercased()) }
        }
        headers = headers.filter { $0.key.lowercased() != "accept-encoding" }
        // The bytes as they are: a part of a compressed file is no use.
        headers["Accept-Encoding"] = "identity"
        // Otherwise URLSession names the Mac's languages to every host.
        if !headers.keys.contains(where: { $0.lowercased() == "accept-language" }) { headers["Accept-Language"] = "en-US,en;q=0.9" }
        return headers
    }

    private func stop(_ span: Span) {
        guard let transfer = span.transfer else { return }
        span.transfer = nil
        span.paused = false
        usedLanes.remove(span.lane)
        transfer.cancel()
    }

    private func rest(_ span: Span) {
        guard let transfer = span.transfer, !span.paused else { return }
        span.paused = true
        transfer.pause()
    }

    private func wake(_ span: Span, now: Date) {
        guard let transfer = span.transfer, span.paused else { return }
        span.paused = false
        span.lastSign = now
        transfer.resume()
    }

    /// Holds a request that is far enough ahead, and lets it go on in time.
    private func balance(now: Date) {
        for index in chain.indices {
            let span = chain[index]
            guard span.transfer != nil else { continue }
            let held = span.edge - max(position, span.start)
            // The furthest rests at its window, the others end where the next begins.
            let isLast = !chain[(index + 1)...].contains { $0.delivered }
            let most = isLast ? (connections > 1 ? limits.largestPiece : limits.window) : limits.aheadInAll
            if held >= most {
                if !span.paused { rest(span); sampleRested = true }
            } else if span.paused, held < most / 2 {
                wake(span, now: now)
            }
        }
    }

    // MARK: - Answers

    private func answered(_ span: Span, _ transfer: MediaTransfer, _ response: MediaResponse) -> Bool {
        guard span.transfer === transfer, !closed else { return false }
        span.lastSign = .now
        latency = min(3, max(latency * 0.5, span.lastSign.timeIntervalSince(span.opened)))
        // Some systems report the answer again when a held request goes on.
        if span.answered { return true }
        if response.status == 206, let range = Self.contentRange(response.headers["content-range"]), range.start == span.edge {
            if let total = range.total {
                if let size, size != total { return refuse(span, "changed", response) }
                size = total
            }
            guard size != nil else { return refuse(span, "no_size", response) }
            guard ["", "identity"].contains(response.headers["content-encoding"]?.lowercased() ?? "") else { return refuse(span, "encoded", response) }
            let type = response.headers["content-type"]?.lowercased() ?? ""
            guard !type.contains("mpegurl"), !type.contains("dash+xml") else { return refuse(span, "playlist", response) }
            if let url = response.url { address = url }
            span.answered = true
            condition.broadcast()
            return true
        }
        return refuse(span, response.status < 400 ? "no_ranges" : "http_\(response.status)", response)
    }

    private func refuse(_ span: Span, _ reason: String, _ response: MediaResponse) -> Bool {
        stop(span)
        failed(span, reason, wait: response.retryAfter)
        return false
    }

    /// No file is larger. A server that says so is wrong, and numbers worked
    /// out from its size would not fit an `Int`.
    static let largestFile: Int64 = 1 << 50

    /// `bytes 0-99/1234`; the total is nil for `*`.
    static func contentRange(_ value: String?) -> (start: Int64, total: Int64?)? {
        guard let value, value.lowercased().hasPrefix("bytes ") else { return nil }
        let parts = value.dropFirst(6).split(separator: "/", maxSplits: 1)
        guard parts.count == 2, let start = parts[0].split(separator: "-").first.flatMap({ Int64($0.trimmingCharacters(in: .whitespaces)) }) else { return nil }
        let total = Int64(parts[1].trimmingCharacters(in: .whitespaces))
        guard start >= 0, total.map({ $0 > start && $0 <= largestFile }) ?? true else { return nil }
        return (start, total)
    }

    private func received(_ span: Span, _ transfer: MediaTransfer, _ data: Data) {
        guard span.transfer === transfer, !closed, !data.isEmpty else { return }
        let now = Date()
        span.lastSign = now
        if span.edge == 0, Self.isText(data) {
            stop(span)
            return stepAside("playlist")
        }
        begun = true
        guard let index = chain.firstIndex(where: { $0 === span }) else {
            // Parked: what was on its way still counts.
            span.run.append(data)
            recall(span)
            return
        }
        if !span.delivered {
            // Came too late: the request before it is already past its start.
            if index > 0, chain[index - 1].edge > span.start {
                stop(span)
                chain.remove(at: index)
                pieceSize = min(limits.largestPiece, pieceSize * 2)
                return fill(now: now)
            }
            span.delivered = true
        }
        let room = max(0, limit(of: index) - span.edge)
        let fits = Int64(data.count) <= room ? data : data.prefix(Int(room))
        span.run.append(fits)
        recall(span)
        summary.bytes += Int64(fits.count)
        if sampleStart == nil { sampleStart = now } else { sampleBytes += Int64(fits.count) }
        if failures + crowded > 0, span.edge - span.openedAt > 256 << 10 {
            failures = 0
            crowded = 0
            troubleSince = nil
            retriedSource = false
        }
        if isFinished(index) { stop(span) }
        // The part before this one now ends where this one starts.
        if index > 0, chain[index - 1].transfer != nil, isFinished(index - 1) { stop(chain[index - 1]) }
        balance(now: now)
        evaluate(now: now)
        fill(now: now)
        condition.broadcast()
    }
    private func ended(_ span: Span, _ transfer: MediaTransfer, _ failure: MediaTransferFailure?) {
        guard span.transfer === transfer, !closed else { return }
        stop(span)
        guard let index = chain.firstIndex(where: { $0 === span }) else { return }
        guard failure != nil || !isFinished(index) else { return }
        switch failure {
        case .redirectRefused: failed(span, "redirect_refused")
        case .encryption: failed(span, "encryption")
        case .connection, nil: failed(span, "connection")
        }
    }

    /// A video never begins like a playlist or a web page does.
    static func isText(_ data: Data) -> Bool {
        var start = data.prefix(64)
        if start.starts(with: [0xEF, 0xBB, 0xBF]) { start = start.dropFirst(3) }
        while let byte = start.first, [9, 10, 13, 32].contains(byte) { start = start.dropFirst() }
        return start.first == UInt8(ascii: "<") || start.starts(with: Array("#EXTM3U".utf8))
    }

    // MARK: - Trouble

    /// Answers that mean "not that many", rather than "not here".
    private static let refusals: Set<String> = ["http_429", "http_403", "http_401", "http_400", "http_503", "http_509", "no_ranges"]
    private static let passing: Set<String> = ["http_429", "http_500", "http_502", "http_503", "http_504", "http_509", "connection"]

    private func failed(_ span: Span, _ reason: String, wait: TimeInterval? = nil) {
        defer { condition.broadcast() }
        let now = Date()
        stop(span)
        guard chain.contains(where: { $0 === span }) else { return }
        let refused = Self.refusals.contains(reason)
        if span.isHelper, !span.delivered {
            // One too many. Those that run just run on.
            chain.removeAll { $0 === span }
            summary.refused += 1
            if refused { hosts.allowsOne(host, now: now) } else { hosts.broughtNothing(host, now: now) }
            connections = 1
            trial = nil
            return
        }
        if let index = chain.firstIndex(where: { $0 === span }), index != chainIndex(covering: position) ?? 0, running > 0 {
            // Further ahead than the player: its turn comes.
            connections = 1
            trial = nil
            return
        }
        lastFailure = reason
        if running > 0 || parked?.span.transfer != nil {
            connections = 1
            trial = nil
            crowded += 1
            if let left = parked?.span { stop(left) }
            if crowded == 1 {
                // Perhaps only because another request is open.
                if refused { hosts.allowsOne(host, now: now) }
                notBefore = now.addingTimeInterval(wait ?? 0.5)
                return
            }
            // Again: the others make room, and from here on it counts.
            keepOnly(span)
        }
        troubleSince = troubleSince ?? now
        guard begun else { return failedOpening(reason, wait: wait, now: now) }
        if !Self.passing.contains(reason) {
            // The address a redirect gave may be used up; the link itself may give another.
            if address != source.url, !retriedSource {
                retriedSource = true
                address = source.url
                notBefore = now
            } else {
                final = reason
            }
            return
        }
        delay(reason, wait: wait, now: now)
    }

    /// Ends every other request. What they brought stays.
    private func keepOnly(_ span: Span) {
        for other in chain where other !== span { stop(other) }
        chain.removeAll { $0 !== span && $0.isHelper && !$0.delivered }
    }

    private func failedOpening(_ reason: String, wait: TimeInterval?, now: Date) {
        guard Self.passing.contains(reason) else {
            switch reason {
            case "http_404", "http_410", "redirect_refused": ending = .failed(reason)
            default: stepAside(reason)
            }
            return
        }
        if let wait, wait > limits.openingWait {
            // Asking sooner only makes it longer. The player knows other sources.
            asked = wait
            ending = .failed(reason)
            return
        }
        delay(reason, wait: wait, now: now)
        if failures >= limits.openingTries { ending = .failed(reason) }
    }

    private func delay(_ reason: String, wait: TimeInterval?, now: Date) {
        failures += 1
        // A connection that broke is made again at once; a host that is busy gets time.
        let steps: [TimeInterval] = reason == "connection" ? [0, 0.5, 1, 2, 4, 8] : [1, 2, 4, 8]
        notBefore = now.addingTimeInterval(wait ?? steps[min(failures, steps.count) - 1])
    }

    private func stepAside(_ reason: String) {
        ending = .stepsAside(reason)
        // Another file of this host fares no better; a link that was refused says nothing about the next.
        if ["no_ranges", "no_size", "encoded", "encryption"].contains(reason) { hosts.stepAside(source.url.host?.lowercased() ?? "") }
        for span in chain { stop(span) }
        condition.broadcast()
    }

    /// Requests that got no answer, or went quiet.
    private func checkSilence(now: Date) {
        for span in chain where span.transfer != nil && !span.paused {
            let quiet = now.timeIntervalSince(span.lastSign)
            if span.isHelper, !span.delivered {
                if quiet > limits.helperSilence { failed(span, "connection") }
            } else if quiet > limits.silence {
                failed(span, "connection")
            } else if quiet > 2, let left = parked?.span, left.transfer != nil {
                // Perhaps this host answers one request at a time.
                stop(left)
            }
        }
    }

    /// With video still in hand the player shows nothing of the trouble. Only
    /// when it has run dry does a source that stays broken fail.
    private func giveUp(now: Date) {
        guard begun, ending == .open else { return }
        let dry = [starvingSince, dryAfterJump].compactMap { $0 }.min()
        let reason: String
        if let final {
            guard !loaded || dry != nil else { return }
            reason = final
        } else {
            guard let troubleSince, failures > 0 else { return }
            let ranDry = dry.map { now.timeIntervalSince(max($0, troubleSince)) > limits.starving } ?? false
            guard ranDry || (!loaded && failures >= limits.openingTries) else { return }
            reason = lastFailure
        }
        ending = .failed(reason)
        if loaded, let failureHandler { DispatchQueue.global(qos: .userInitiated).async { failureHandler(reason) } }
    }

    // MARK: - Speed

    private var firstPiece: Int64 {
        max(limits.firstPiece, min(limits.largestPiece / 4, Int64(lastRate ?? 0) / Int64(max(1, connections))))
    }

    private func currentRate(now: Date) -> Double? {
        if let sampleStart, !sampleRested, now.timeIntervalSince(sampleStart) > limits.sample {
            return Double(sampleBytes) / now.timeIntervalSince(sampleStart)
        }
        return lastRate
    }

    private func restartSample() {
        sampleStart = nil
        sampleBytes = 0
        sampleRested = false
    }

    /// Decides how many connections the source needs, from what it delivered
    /// while nothing held it back.
    private func evaluate(now: Date) {
        guard let started = sampleStart else { return }
        let took = now.timeIntervalSince(started), rate = Double(sampleBytes) / max(took, 0.001)
        // Half as long will do when the source is nowhere near.
        guard took >= limits.sample || (took >= limits.sample / 2 && connections == 1 && rate < (needed ?? 0) * 0.8) else { return }
        // Held back, it is fast enough by definition.
        let rested = sampleRested || chain.last?.paused == true
        let several = running
        guard let needed, loaded || size == nil || rested else {
            // Still opening: the sample goes on, so the rate is known at once.
            if rested { restartSample() }
            return
        }
        defer { restartSample() }
        if rested {
            connections = 1
            trial = nil
            return
        }
        lastRate = rate
        if connections == 1 {
            guard allowsMoreConnections, rate < needed * limits.enough, jumps.count < 4 || now.timeIntervalSince(jumps[jumps.count - 4]) > 10,
                  several == 1, hosts.allowsMore(host, now: now) else { return }
            connections = wanted(perConnection: rate, needed, aim: limits.firstAim)
            pieceSize = firstPiece
            trial = (now, rate)
        } else if let trial {
            // A far host needs a while before its connections are up to speed.
            let since = now.timeIntervalSince(trial.since) - 4 * latency
            let settled = since >= limits.trial
            guard settled || (since >= limits.trial / 2 && rate < trial.from * 1.1) else { return }
            self.trial = nil
            guard rate >= trial.from * limits.gain else {
                hosts.broughtNothing(host, now: now)
                connections = 1
                // The whole line for the part that plays next. What the others brought stays.
                let current = chain[chainIndex(covering: position) ?? 0]
                keepOnly(current)
                return
            }
            connections = wanted(perConnection: rate / Double(max(1, several)), needed)
        } else if several >= connections {
            connections = wanted(perConnection: rate / Double(several), needed)
        }
    }

    /// Two at least: one was just measured to be too slow.
    private func wanted(perConnection rate: Double, _ needed: Double, aim: Double? = nil) -> Int {
        guard rate > 0 else { return 2 }
        return min(limits.mostConnections, max(2, Int((needed * (aim ?? limits.aim) / rate).rounded(.up))))
    }

    // MARK: - Timeline previews

    /// A preview's own request, for a small part. Guarded by `condition`.
    private final class SideFetch: @unchecked Sendable {
        let run: ByteRun
        let through: Int64
        var transfer: MediaTransfer?
        var lastSign: Date

        init(from start: Int64, through: Int64, now: Date) { run = ByteRun(at: start); self.through = through; lastSign = now }
    }

    private static let previewLane = 100
    private static let sideRunLimit: Int64 = 12 << 20

    private func readPreview(_ reader: Reader, _ buffer: UnsafeMutableRawBufferPointer) -> Int {
        withLock {
            while true {
                if isOver(reader) { return -1 }
                let now = Date(), target = reader.position
                if let size {
                    if target >= size { return 0 }
                    if let count = copyAny(target, buffer) {
                        reader.position += Int64(count)
                        return count
                    }
                    if let side, side.transfer != nil, side.run.base <= target, target <= side.run.edge + (64 << 10), target <= side.through {
                        if now.timeIntervalSince(side.lastSign) > limits.silence { cancelSide(); sideNotBefore = now.addingTimeInterval(2) }
                    } else if now >= sideNotBefore, starvingSince == nil, loaded {
                        openSide(at: target, size: size, now: now)
                    }
                }
                wait()
            }
        }
    }

    /// Wherever the byte already is: with the video, in the index, or in an earlier preview.
    private func copyAny(_ target: Int64, _ buffer: UnsafeMutableRawBufferPointer) -> Int? {
        for span in chain where span.run.holds(target) { return span.run.copy(from: target, into: buffer) }
        if let run = parked?.span.run, run.holds(target) { return run.copy(from: target, into: buffer) }
        if let count = copyKept(target, buffer) { return count }
        if let run = side?.run, run.holds(target) { return run.copy(from: target, into: buffer) }
        guard let index = sideRuns.lastIndex(where: { $0.holds(target) }) else { return nil }
        return sideRuns[index].copy(from: target, into: buffer)
    }

    private func openSide(at target: Int64, size: Int64, now: Date) {
        cancelSide()
        sideLength = target == sideEnd ? min(4 << 20, sideLength * 2) : 1 << 20
        let through = min(size, target + sideLength) - 1
        sideEnd = through + 1
        let fetch = SideFetch(from: target, through: through, now: now)
        side = fetch
        hosts.noteRequest(host, now: now)
        summary.requests += 1
        fetch.transfer = transport.open(
            MediaRequest(url: address, headers: Self.headers(source, for: address), from: target, through: through, lane: Self.previewLane),
            events: MediaTransferEvents(
                response: { [weak self, weak fetch] transfer, response in
                    guard let self, let fetch else { return false }
                    return self.withLock {
                        guard fetch.transfer === transfer else { return false }
                        fetch.lastSign = .now
                        if response.status == 206, Self.contentRange(response.headers["content-range"])?.start == target { return true }
                        // Too many at once: the video keeps its connection, the preview waits.
                        if response.status == 429 { self.hosts.allowsOne(self.host) }
                        self.sideNotBefore = Date().addingTimeInterval(10)
                        self.cancelSide()
                        return false
                    }
                },
                data: { [weak self, weak fetch] transfer, data in
                    guard let self, let fetch else { return }
                    self.withLock {
                        guard fetch.transfer === transfer else { return }
                        fetch.lastSign = .now
                        fetch.run.append(data)
                        // Some servers send all of the file, whatever part was asked for.
                        if fetch.run.edge > fetch.through + 1 { self.cancelSide() }
                        self.condition.broadcast()
                    }
                },
                end: { [weak self, weak fetch] transfer, failure in
                    guard let self, let fetch else { return }
                    self.withLock {
                        guard fetch.transfer === transfer else { return }
                        fetch.transfer = nil
                        if failure != nil || fetch.run.edge <= fetch.through { self.sideNotBefore = Date().addingTimeInterval(1) }
                        self.condition.broadcast()
                    }
                }))
    }

    private func cancelSide() {
        guard let old = side else { return }
        side = nil
        old.transfer?.cancel()
        old.transfer = nil
        guard old.run.held > 0 else { return }
        sideRuns.append(old.run)
        while sideRuns.reduce(0, { $0 + $1.held }) > Self.sideRunLimit { sideRuns.removeFirst() }
    }

    /// The same file was opened not long ago: its index needn't come again.
    private func recall(_ span: Span) {
        guard !recalled, !loaded, span.run.base == 0, span.edge >= OpenedFiles.beginning, let size else { return }
        recalled = true
        var beginning = Data(count: OpenedFiles.beginning)
        beginning.withUnsafeMutableBytes { _ = span.run.copy(from: 0, into: $0) }
        guard let parts = opened.parts(size: size, beginning: beginning) else { return }
        kept = parts.map { part in
            let run = ByteRun(at: part.start)
            run.append(part.data)
            return run
        }
        keptBytes = kept.reduce(0) { $0 + $1.held }
        condition.broadcast()
    }

    /// While the player opens the file it reads the start and the index,
    /// which is what a preview needs first.
    private func keep(_ start: Int64, _ buffer: UnsafeMutableRawBufferPointer, _ count: Int) {
        guard keptBytes + Int64(count) <= limits.kept, !kept.contains(where: { $0.holds(start) }) else { return }
        let run: ByteRun
        if let last = kept.first(where: { $0.edge == start }) { run = last } else { run = ByteRun(at: start); kept.append(run) }
        run.append(Data(buffer[0..<count]))
        keptBytes += Int64(count)
    }

    private func copyKept(_ target: Int64, _ buffer: UnsafeMutableRawBufferPointer) -> Int? {
        guard let run = kept.first(where: { $0.holds(target) }) else { return nil }
        return run.copy(from: target, into: buffer)
    }
}
