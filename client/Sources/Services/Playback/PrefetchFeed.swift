import Foundation

/// The next episode's link events as they arrive from the prefetch, kept so
/// that playing that episode starts from what is already in instead of
/// waiting for the whole search to finish.
///
/// One fetch feeds it; any number of readers get every event from the
/// beginning (`replay`), then the rest as they come.
@MainActor
final class PrefetchFeed {
    private(set) var events: [LinksStreamEventDto] = []
    private(set) var isFinished = false
    /// When the first link came.
    private(set) var firstLinkAt: ContinuousClock.Instant?
    private(set) var failure: (any Error)?
    private var readers: [UUID: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation] = [:]
    private var fetch: Task<Void, Never>?

    /// Starts reading `source` into the feed.
    init(_ source: AsyncThrowingStream<LinksStreamEventDto, Error>) {
        fetch = Task { [weak self] in
            do {
                for try await event in source {
                    guard let self else { return }
                    self.append(event)
                    if event.type == "done" { break }
                }
                self?.finish(nil)
            } catch {
                self?.finish(error)
            }
        }
    }

    /// The links received so far.
    var links: [StreamLinkDto] { events.compactMap { $0.type == "link" ? $0.link : nil } }
    var subtitles: [SubtitleDto] { events.compactMap { $0.type == "subtitle" ? $0.subtitle : nil } }

    /// Every event so far, then the rest as they arrive.
    func replay() -> AsyncThrowingStream<LinksStreamEventDto, Error> {
        let (stream, continuation) = AsyncThrowingStream<LinksStreamEventDto, Error>.makeStream()
        for event in events { continuation.yield(event) }
        if isFinished {
            if let failure { continuation.finish(throwing: failure) } else { continuation.finish() }
        } else {
            let id = UUID()
            readers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.readers[id] = nil }
            }
        }
        return stream
    }

    /// Stops the fetch; readers see the feed end.
    func cancel() {
        fetch?.cancel()
        fetch = nil
        finish(CancellationError())
    }

    private func append(_ event: LinksStreamEventDto) {
        guard !isFinished else { return }
        events.append(event)
        if event.type == "link", firstLinkAt == nil { firstLinkAt = .now }
        for reader in readers.values { reader.yield(event) }
    }

    private func finish(_ error: (any Error)?) {
        guard !isFinished else { return }
        isFinished = true
        failure = error
        for reader in readers.values {
            if let error { reader.finish(throwing: error) } else { reader.finish() }
        }
        readers = [:]
    }
}
