import Foundation

/// The search for one start's links: it collects them as they arrive, says
/// when playback may begin and with which, and hands on what comes later.
@MainActor
final class StartSearch {
    struct Rules {
        var remembered: RememberedSource?
        var preferences: SourcePreferences
        /// A first link that should not start at once waits this long for better ones.
        var betterFirstLinkWait: Duration
        var learnedScores: @MainActor ([StreamLinkDto]) -> [String: Double]
    }

    enum End {
        case ended
        /// No usable link, and why.
        case foundNothing(EmptyLookup)
    }

    private(set) var links: [StreamLinkDto] = []
    private(set) var subtitles: [SubtitleDto] = []
    private(set) var hasStarted = false
    private(set) var firstLinkAt: ContinuousClock.Instant?

    /// Playback begins, with the links found so far.
    var onStart: @MainActor ([StreamLinkDto], [SubtitleDto]) -> Void = { _, _ in }
    var onLateLink: @MainActor (StreamLinkDto) -> Void = { _ in }
    var onLateSubtitle: @MainActor (SubtitleDto) -> Void = { _ in }
    /// The first usable link, or the first of the source the start would
    /// rather have.
    var onArrival: @MainActor (StartTimeline.Stage) -> Void = { _ in }

    private let rules: Rules
    private var waiting: Task<Void, Never>?

    init(_ rules: Rules) { self.rules = rules }

    /// Consumes the progressive `/links/stream`. Playback starts on the first
    /// link that may start at once, else after the wait or at `done`, with the
    /// best link collected so far.
    /// - Parameters:
    ///   - inHand: how many link events are replayed at once because they are
    ///     already in hand (an early search or a prefetch): they are ranked
    ///     together before the first load, instead of the first one starting
    ///     and each better one replacing it.
    ///   - isCurrent: false once another start replaced this one.
    func run(_ events: AsyncThrowingStream<LinksStreamEventDto, Error>, inHand: Int = 0, isCurrent: @MainActor () -> Bool) async -> End {
        var firstRejection: String?
        var linkEvents = 0
        do {
            for try await event in events {
                guard isCurrent(), !Task.isCancelled else { return .ended }
                switch event.type {
                case "link":
                    guard let link = event.link else { continue }
                    linkEvents += 1
                    // One unusable link never ends playback: the others may play.
                    do { try MediaResourcePolicy.validate(link) }
                    catch {
                        firstRejection = firstRejection ?? error.localizedDescription
                        // The last link in hand was unusable: start from the ones before it.
                        if !hasStarted, inHand > 0, linkEvents == inHand { considerStart(with: links) }
                        continue
                    }
                    firstLinkAt = firstLinkAt ?? .now
                    onArrival(.firstLink)
                    if SourceChoice.isPreferredSource(link, remembered: rules.remembered, preferences: rules.preferences) {
                        onArrival(.preferredLink)
                    }
                    if hasStarted {
                        onLateLink(link)
                        continue
                    }
                    links.append(link)
                    // The links in hand arrive together: they are ranked as
                    // one batch before the first load.
                    guard linkEvents >= inHand else { continue }
                    considerStart(with: linkEvents == inHand ? links : [link])
                case "subtitle":
                    guard let subtitle = event.subtitle else { continue }
                    // A malformed subtitle is dropped; it is never a reason not to play.
                    guard (try? PlaybackSubtitle.remote(subtitle)) != nil else { continue }
                    if hasStarted { onLateSubtitle(subtitle) } else { subtitles.append(subtitle) }
                case "error":
                    if !hasStarted, links.isEmpty {
                        return .foundNothing(event.failures?.first.map(EmptyLookup.init)
                            ?? EmptyLookup(detail: event.error ?? "The extension failed to resolve streams"))
                    }
                case "done":
                    if !hasStarted, links.isEmpty, let failure = event.failures?.first { return .foundNothing(EmptyLookup(failure)) }
                default:
                    break
                }
                if event.type == "done" { break }
            }
        } catch {
            guard isCurrent(), !Task.isCancelled else { return .ended }
            if !hasStarted, links.isEmpty { return .foundNothing(EmptyLookup(detail: error.localizedDescription)) }
        }
        guard isCurrent(), !Task.isCancelled else { return .ended }
        if !hasStarted, links.isEmpty { return .foundNothing(EmptyLookup(detail: firstRejection ?? Self.noStreams)) }
        start()
        return .ended
    }

    static let noStreams = "No resolvable streams for this episode"

    /// Playback begins at once when one of these links may start at once (the
    /// ranking then picks the best of all), else after the wait.
    private func considerStart(with new: [StreamLinkDto]) {
        guard !new.isEmpty else { return }
        let learned = rules.learnedScores(new)
        if new.contains(where: {
            SourceChoice.startsImmediately($0, remembered: rules.remembered, preferences: rules.preferences,
                                           learnedScore: learned[SourceLearning.key($0)])
        }) {
            start()
        } else if waiting == nil {
            waiting = Task { [weak self, wait = rules.betterFirstLinkWait] in
                try? await Task.sleep(for: wait)
                guard !Task.isCancelled else { return }
                self?.start()
            }
        }
    }

    private func start() {
        waiting?.cancel()
        waiting = nil
        guard !hasStarted, !links.isEmpty else { return }
        hasStarted = true
        onStart(links, subtitles)
    }

    /// Another start took its place.
    func cancel() {
        waiting?.cancel()
        waiting = nil
    }
}
