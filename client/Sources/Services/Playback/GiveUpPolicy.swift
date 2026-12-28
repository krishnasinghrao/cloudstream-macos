import Foundation

/// When the player gives up on a link or a source, and what it does next, in
/// one place (playback audit, fix 6).
///
/// The limits used to be ten separate settings spread through the player,
/// each written to rescue a slow or broken start on its own. They did not
/// know about each other, and several symptoms in 1.3.0 were one rule undoing
/// another: a hand pick refetched by one rule and reverted by the next, a
/// busy site walked through mirror by mirror. Every limit is here now, and so
/// is the order in which a failed link is handled ([afterFailure]), so the
/// rules can be read, and tested, together.
struct GiveUpPolicy: Sendable {
    // MARK: Starting

    /// A first link that should not start at once (an avoided source, above
    /// the quality cap) waits this long for better links.
    var betterFirstLinkWait: Duration = .milliseconds(1500)
    /// After a start, a higher-ranked link that arrives within this time,
    /// before the first frame, replaces the one loading.
    var startSwitchWindow: Duration = .seconds(3)
    /// A link whose stream has not opened by now gets company: another source
    /// loads beside it, and whichever shows a picture first plays.
    var companionAfter: Duration = .seconds(4)
    /// The first source sends data, only the stream isn't open yet: loading a
    /// second one would take from the same line. It gets this long, and so
    /// does a stream in pieces (`silentStream`).
    var companionAfterData: Duration = .seconds(8)
    /// A host that has not answered at all by now gives way to a companion of
    /// another quality too.
    var unansweredSource: Duration = .seconds(6)
    /// A link whose stream has not opened by now gives way to the next one
    /// when there is one. The last link keeps the full deadline.
    var silentSource: Duration = .seconds(10)
    /// The same for a stream in pieces that is on its way: its host answered,
    /// or it is a DASH stream, where nobody can tell. Those need several
    /// requests in a row before they open. All seven in the maintainer's log
    /// of 25 to 27 December 2026 were given up at `silentSource`, and the last
    /// two that did open had needed 7.6 and 8.2 s.
    var silentStream: Duration = .seconds(20)
    /// How many sources one start may try beside the first.
    var companions = 3
    /// How long one load may stay without a first frame before it counts as
    /// failed. Longer than the engine's own 20 s network timeout, so that
    /// timeout normally reports first. Extended once while buffering.
    var loadDeadline: Duration = .seconds(45)
    /// One fresh search's budget, within the engine's 45 s maximum.
    var linksRefreshBudgetMs = 30_000

    /// A search that found nothing this quickly is asked once more, after
    /// `emptyLookupWait`: in the maintainer's logs of December 2026 most
    /// such answers came within 4 s, often just after another title had
    /// played, and passed by themselves.
    var quickEmptyLookup: Duration = .seconds(10)
    var emptyLookupWait: Duration = .seconds(3)

    // MARK: Trying the same link again

    /// A load that fails just after the Mac woke is tried again after this, once.
    var wakeRetryDelay: Duration = .seconds(3)
    /// A site that answered "too many requests" is left alone this long
    /// before the same link is tried once more.
    /// A site that says how long is left alone that long, up to `longestBusyWait`.
    var rateLimitRetryDelay: Duration = .seconds(3)
    var longestBusyWait: Duration = .seconds(30)
    /// The first pause before a live stream reconnects; it doubles twice.
    var liveRecoveryDelay: Duration = .seconds(1)
    /// Paused this long, a stream's links are fetched again, since they may
    /// expire before playback resumes.
    var pauseRefreshDelay: Duration = .seconds(600)

    // MARK: While playing

    var stall = Stall()
    var starvation = Starvation()

    /// Live streams (ADR-0022): one stall of `long`, or `count` stalls of at
    /// least `minimum` within `window`, reconnects the stream. On-demand video
    /// uses [Starvation] instead.
    struct Stall: Sendable {
        var minimum: Duration = .seconds(1)
        var long: Duration = .seconds(12)
        var count = 3
        var window: Duration = .seconds(90)
    }

    /// An on-demand source is left only when playback starved: stalled for
    /// `starvedTotal` within `window`, or for `long` at once, while the
    /// stream downloaded slower than it plays. Buffering within `settle` of a
    /// load, seek or resume is expected and not counted. Decision D1.
    struct Starvation: Sendable {
        var settle: Duration = .seconds(10)
        var starvedTotal: Duration = .seconds(30)
        var window: Duration = .seconds(120)
        var long: Duration = .seconds(25)
        /// From here on the next source gets ready behind this one. It takes
        /// over at the limits above, or sooner when it has proven faster than
        /// the video plays while this one still stands still.
        var prepareTotal: Duration = .seconds(8)
        var prepareLong: Duration = .seconds(5)
    }

    /// How long to leave a busy site alone, which may have asked for a time.
    func busyWait(asked: Duration?) -> Duration {
        max(rateLimitRetryDelay, min(asked ?? .zero, longestBusyWait))
    }

    // MARK: A failed link

    /// What the site's answer says about a failed load. `reason` is the
    /// player's short code, such as "loading_failed/http_403".
    enum FailureKind: Equatable, Sendable {
        /// 429: the site is busy, not broken.
        case rateLimited
        /// 401: the site wants a login the request did not carry.
        case unauthorized
        /// 403: most often the request's identity, which the app sets, or an
        /// address that expired.
        case forbidden
        /// 404 or 410: the address is gone.
        case gone
        /// Anything else: a timeout, a broken stream, an unknown error.
        case other

        init(reason: String) {
            if reason.hasSuffix("/http_429") {
                self = .rateLimited
            } else if reason.hasSuffix("/http_401") {
                self = .unauthorized
            } else if reason.hasSuffix("/http_403") {
                self = .forbidden
            } else if reason.hasSuffix("/http_404") || reason.hasSuffix("/http_410") {
                self = .gone
            } else {
                self = .other
            }
        }

        /// The site refused the request (401 or 403).
        var isRefusal: Bool { self == .unauthorized || self == .forbidden }
        /// The site no longer accepts the link's address (403, 404, 410).
        var mayBeExpired: Bool { self == .forbidden || self == .gone }
    }

    /// What the player knows when a load fails.
    struct FailureFacts: Equatable, Sendable {
        var kind: FailureKind
        var isLive = false
        var isOnline = true
        /// False just after the Mac woke from sleep.
        var networkSettled = true
        var wakeRetryUsed = false
        /// The same link was already retried after a 429.
        var rateLimitRetryUsed = false
        /// The failed load was the reload of a stream that broke off.
        var reloadAfterBreakOff = false
        /// The provider can be asked for fresh links now.
        var canRefreshLinks = true
        /// A first frame had not been shown yet.
        var starting = true
        /// The link that failed is known (it can be fetched again).
        var playingLinkKnown = true
        /// The user picked this link, now or for this start.
        var handPicked = false
        /// The links were fetched ahead (a prepared or prefetched episode,
        /// the page's early search), not just now.
        var fetchedAhead = false
    }

    /// The first thing to do about a failed link.
    enum FailureStep: Equatable, Sendable {
        /// A live stream reconnects.
        case reconnectLive
        /// Offline: the failure says nothing about the source, and the start
        /// keeps its place for Try Again.
        case waitForNetwork
        /// The same link again after `wakeRetryDelay`.
        case retryAfterWake
        /// The same link again after `rateLimitRetryDelay`.
        case retryAfterBusySite
        /// Fresh links from the provider first. `sameSource`: the link that
        /// was playing is fetched again and kept.
        case refreshLinks(reason: String, sameSource: Bool)
        /// Move on to another link. `countsAgainstSource`: the failure is
        /// learned against the source once another source plays.
        case moveOn(countsAgainstSource: Bool)
    }

    /// The order in which a failed link is handled. A hand pick is never
    /// refetched or learned from: it moves on to that source's other links
    /// and then back to what was playing, which the player does on `moveOn`.
    static func afterFailure(_ facts: FailureFacts) -> FailureStep {
        if facts.isLive { return .reconnectLive }
        if !facts.isOnline { return .waitForNetwork }
        if !facts.networkSettled, !facts.wakeRetryUsed { return .retryAfterWake }
        if facts.kind == .rateLimited, !facts.rateLimitRetryUsed { return .retryAfterBusySite }
        if facts.reloadAfterBreakOff, facts.canRefreshLinks {
            return .refreshLinks(reason: "premature_eof", sameSource: false)
        }
        if facts.kind.mayBeExpired, facts.canRefreshLinks {
            if facts.starting {
                // Links fetched ahead expire together: fresh ones before the
                // others. A hand pick was fetched moments ago, so a refusal
                // there is not an expiry, and refetching would fail the same way.
                if facts.fetchedAhead, !facts.handPicked { return .refreshLinks(reason: "expired", sameSource: false) }
            } else if facts.playingLinkKnown {
                // A link that was playing has likely expired: that source again.
                return .refreshLinks(reason: "refused", sameSource: true)
            }
        }
        // A busy site, a refusal and a hand pick say nothing about how the
        // source usually does.
        let counts = facts.kind != .rateLimited && !facts.kind.isRefusal && !facts.handPicked
        return .moveOn(countsAgainstSource: counts)
    }
}

/// A search for a title's sources that ended without one.
struct EmptyLookup: Equatable, Sendable {
    /// What went wrong, for the log.
    var detail: String
    /// The engine's code for it; nil when nobody said why.
    var code: String?
    /// What the provider's site answered, when that was the reason.
    var status: Int?
    /// The engine says that it may work the next time.
    var mayPass = false

    init(detail: String) { self.detail = detail }

    init(_ failure: OperationFailureDto) {
        detail = failure.publicMessage
        code = failure.code
        status = failure.remoteStatus
        mayPass = failure.retryable
    }

    /// Some sites turn a lookup away for a moment, and the extension then
    /// reports that it found nothing. One that said "too many requests" is
    /// left alone, and a search that took long already had its chance.
    func isWorthAnotherLook(after took: Duration, within limit: Duration) -> Bool {
        took < limit && status != 429 && (mayPass || code == "provider_no_data")
    }

    /// The error card's one line, when the reason is plain enough to say;
    /// nil says no more than that the video can't play.
    var message: String? {
        switch code {
        case "provider_no_data":
            // The engine's own words when it knows more than that.
            detail == "The provider returned no data for this operation." ? "The provider has nothing to play here right now." : detail
        case "unsupported_sources": detail
        case "remote_http_failure": status.map { "The provider’s site answered with an error (\($0))." }
        case "timeout", "network_timeout": "The provider took too long to answer."
        case "dns_failure": "The provider’s site couldn’t be found."
        case "tls_failure", "connection_refused", "connection_reset", "network_failure": "The provider’s site couldn’t be reached."
        default: nil
        }
    }
}
