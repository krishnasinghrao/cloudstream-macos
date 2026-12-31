import Foundation
import Observation

/// Finds subtitles on OpenSubtitles.com and fetches the one the user picks
/// (ADR-0032). Nothing is sent before the user searches, signs in, or turns
/// on the automatic search.
@MainActor
@Observable
final class SubtitleFinder {
    static let shared = SubtitleFinder()

    private static let usernameKey = "openSubtitlesUsername"

    @ObservationIgnored let client: OpenSubtitlesClient
    @ObservationIgnored let account: OpenSubtitlesAccount
    /// The open profile's, unless a test brought its own.
    var files: SubtitleFiles { ownFiles ?? .forProfile(storeName: LibraryStore.shared.galleryStoreName) }
    @ObservationIgnored private let ownFiles: SubtitleFiles?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let log: @MainActor (String, [String: String]) -> Void
    /// Addresses already paid for with a download but not fetched yet: trying
    /// again costs nothing more. They work for some hours.
    @ObservationIgnored private var links: [Int: (link: URL, date: Date)] = [:]

    /// The signed-in user's name; nil when signed out.
    private(set) var username: String?
    /// As the last answer had it; nil while unknown.
    private(set) var allowance: SubtitleAllowance?

    // The automatic search.
    @ObservationIgnored private var tried: Set<String> = []
    @ObservationIgnored private var automatic: (key: String, task: Task<Void, Never>)?
    /// How long a source has to bring its own subtitles first.
    @ObservationIgnored var automaticDelay: Duration = .seconds(10)

    init(client: OpenSubtitlesClient = .live, loginStore: OpenSubtitlesLoginStore = .live,
         files: SubtitleFiles? = nil, defaults: UserDefaults = AppEnvironment.defaults,
         log: @escaping @MainActor (String, [String: String]) -> Void = { DaemonLog.client($0, fields: $1) }) {
        self.client = client
        account = OpenSubtitlesAccount(client: client, store: loginStore)
        ownFiles = files
        self.defaults = defaults
        self.log = log
        username = defaults.string(forKey: Self.usernameKey)
    }

    /// Without the app's key nothing of this is shown.
    var isAvailable: Bool { client.isEnabled }

    // MARK: Search

    struct SearchResult: Equatable, Sendable {
        /// Best first.
        let found: [FoundSubtitle]
        /// Found by the title's ID, so surely for this title.
        let isByID: Bool
    }

    /// `languages`: the app's codes, the most wanted first; empty for all.
    /// By ID when there is one, by name when there isn't or it finds nothing.
    func search(_ query: SubtitleQuery, languages: [String], source: String) async throws -> SearchResult {
        let codes = SubtitleLanguage.codes(for: languages)
        var found: [FoundSubtitle] = []
        var isByID = false
        for byID in query.hasID ? [true, false] : [false] {
            let first = try await client.search(query, languages: codes, byID: byID)
            found = first.found
            // The page is full of a language with more subtitles: ask for the most wanted by itself.
            if first.pages > 1, codes.count > 1, let wanted = codes.first, !found.contains(where: { $0.language == wanted }) {
                found += try await client.search(query, languages: [wanted], byID: byID).found
            }
            isByID = byID
            if !found.isEmpty { break }
        }
        log("subtitles.searched", ["found": String(found.count), "by_id": String(isByID)])
        return SearchResult(found: SubtitleRanking.sorted(found, languages: languages, source: source, title: query.title), isByID: isByID)
    }

    // MARK: Download

    /// The picked file on this Mac: from an earlier time, or fetched now. For
    /// a downloaded video it is the copy beside it.
    func fetch(_ subtitle: FoundSubtitle, for target: SubtitleTarget) async throws -> URL {
        let file: URL
        // The profile may change during the download.
        let files = files
        if let saved = files.saved(fileID: subtitle.fileID, for: target.key) {
            file = saved
        } else {
            let data = try await data(of: subtitle)
            file = try files.save(try SubtitleText.check(data), of: subtitle, for: target.key)
            log("subtitles.fetched", ["bytes": String(data.count), "signed_in": String(username != nil)])
        }
        guard let video = target.video else { return file }
        return try SubtitleFiles.place(file, beside: video)
    }

    private func data(of subtitle: FoundSubtitle) async throws -> Data {
        let link: URL
        if let paid = links[subtitle.fileID], paid.date.timeIntervalSinceNow > -3600 {
            link = paid.link
        } else {
            link = try await self.link(of: subtitle)
            links[subtitle.fileID] = (link, Date())
        }
        do {
            return try await client.file(link)
        } catch OpenSubtitlesError.refused {
            // The address ran out.
            links[subtitle.fileID] = nil
            throw OpenSubtitlesError.refused
        } catch OpenSubtitlesError.unreachable, OpenSubtitlesError.busy {
            return try await client.file(link)
        }
    }

    private func link(of subtitle: FoundSubtitle) async throws -> URL {
        let session = try await currentSession()
        do {
            return try await link(subtitle.fileID, session)
        } catch OpenSubtitlesError.refused {
            guard let session else { throw OpenSubtitlesError.refused }
            // The token ran out early: a new one, once.
            let renewed = try await currentSession(rejected: session.token)
            do {
                return try await link(subtitle.fileID, renewed)
            } catch OpenSubtitlesError.refused { throw OpenSubtitlesError.signInAgain }
        }
    }

    private func link(_ fileID: Int, _ session: OpenSubtitlesSession?) async throws -> URL {
        do {
            let answer = try await client.link(fileID: fileID, session: session)
            if let left = answer.allowance { note(left) }
            return answer.link
        } catch let OpenSubtitlesError.limitReached(resetsAt, signedIn) {
            note(SubtitleAllowance(remaining: 0, resetsAt: resetsAt))
            log("subtitles.limit_reached", ["signed_in": String(signedIn)])
            throw OpenSubtitlesError.limitReached(resetsAt: resetsAt, signedIn: signedIn)
        }
    }

    /// What the answers leave out (the day's number, when it starts again) stays known.
    private func note(_ new: SubtitleAllowance) {
        allowance = SubtitleAllowance(remaining: new.remaining, allowed: new.allowed ?? allowance?.allowed,
                                      resetsAt: new.resetsAt ?? allowance?.resetsAt)
    }

    // MARK: Account

    func signIn(username: String, password: String) async throws {
        let session = try await account.signIn(username: username, password: password)
        setUsername(username)
        allowance = nil
        if let left = try? await client.allowance(session) { note(left) }
    }

    func signOut() async {
        setUsername(nil)
        allowance = nil
        await account.signOut()
    }

    /// Asks how many downloads are left today, for Settings.
    func refreshAllowance() async throws {
        guard let session = try await currentSession() else { return }
        do {
            note(try await client.allowance(session))
        } catch OpenSubtitlesError.refused {
            guard let renewed = try await currentSession(rejected: session.token) else { return }
            note(try await client.allowance(renewed))
        }
    }

    private func currentSession(rejected: String? = nil) async throws -> OpenSubtitlesSession? {
        guard username != nil else { return nil }
        do {
            let session = try await account.session(rejected: rejected)
            // The Keychain item is gone, deleted by hand for example.
            if session == nil { setUsername(nil) }
            return session
        } catch OpenSubtitlesError.signInAgain {
            setUsername(nil)
            allowance = nil
            throw OpenSubtitlesError.signInAgain
        }
    }

    private func setUsername(_ name: String?) {
        username = name
        defaults.set(name, forKey: Self.usernameKey)
    }

    // MARK: Automatic search

    /// Called whenever the player's tracks change. When a source has no
    /// subtitles in the user's languages after a while, the best match is
    /// fetched: once per film or episode, only when signed in, and never past
    /// the day's limit. Off until switched on.
    func tracksChanged(in player: PlayerViewModel) {
        guard isAvailable, username != nil, UserPreferences.shared.findSubtitlesAutomatically, !player.isLive,
              let session = player.session, session.persistsProgress else { return }
        let key = SubtitleTarget.key(session)
        guard !tried.contains(key), automatic?.key != key else { return }
        automatic?.task.cancel()
        automatic = (key, Task { [weak self, weak player] in
            guard let self else { return }
            try? await Task.sleep(for: self.automaticDelay)
            guard !Task.isCancelled, let player else { return }
            await self.findAutomatically(key: key, player: player)
            if self.automatic?.key == key { self.automatic = nil }
        })
    }

    private func findAutomatically(key: String, player: PlayerViewModel) async {
        // `ready`: not while the player is still looking for a source that works.
        guard let session = player.session, SubtitleTarget.key(session) == key, player.phase == .ready else { return }
        let languages = player.missingSubtitleLanguages
        guard !languages.isEmpty, allowance?.isUsedUp() != true, username != nil else { return }
        tried.insert(key)
        let target = SubtitleTarget(session)
        do {
            let result = try await search(target.query, languages: languages, source: target.source)
            guard let best = Self.automaticChoice(result, for: target.query, languages: languages) else { return }
            // They may have come, or the video changed, during the search.
            guard let now = player.session, SubtitleTarget.key(now) == key, !player.missingSubtitleLanguages.isEmpty else { return }
            let file = try await fetch(best, for: target)
            guard Self.attach(file, to: player, for: target) else { return }
            player.showNotice("Added \(SubtitleLanguage.name(best.language)) subtitles from OpenSubtitles.com")
        } catch {
            log("subtitles.automatic_failed", [:])
        }
    }

    /// Only a subtitle that is surely for this title, in a wanted language,
    /// whole, and made by a person.
    static func automaticChoice(_ result: SearchResult, for query: SubtitleQuery, languages: [String]) -> FoundSubtitle? {
        let codes = SubtitleLanguage.codes(for: languages)
        return result.found.first {
            codes.contains($0.language) && !$0.isMachineMade && !$0.isForeignPartsOnly
                && (result.isByID || SubtitleRanking.isSure($0, for: query))
        }
    }

    // MARK: Into the player

    /// Turns the file on in the player, if the film or episode it was fetched
    /// for is still the one playing.
    @discardableResult
    static func attach(_ file: URL, to player: PlayerViewModel, for target: SubtitleTarget) -> Bool {
        guard let session = player.session, SubtitleTarget.key(session) == target.key else { return false }
        if session.subtitles.contains(where: { $0.resource.url == file.path }),
           let track = player.subtitleTracks.last(where: { $0.title == file.lastPathComponent }) {
            player.selectSubtitleTrack(track.id)
            return true
        }
        return player.addLocalSubtitleFile(file)
    }

    /// The files saved for a film or episode, for the player to open with it.
    func savedSubtitles(for session: PlayerViewModel.Session) -> [PlaybackSubtitle] {
        guard session.persistsProgress, session.localResource == nil else { return [] }
        return files.saved(for: SubtitleTarget.key(session)).compactMap { file in
            PlayerViewModel.localSubtitle(for: file).flatMap { try? .authorizedLocal($0, file: file) }
        }
    }

    /// The user turned on a track: whether it was a file of their own decides
    /// what the next load of this film or episode opens with.
    func trackChosen(_ title: String?, in session: PlayerViewModel.Session?) {
        guard let session, session.persistsProgress else { return }
        files.setChosen(title.flatMap { name in Self.fileNames(session).contains(name) ? name : nil }, for: SubtitleTarget.key(session))
    }

    /// The file the user last picked for this film or episode, over the
    /// source's subtitles in the same language. `pending`: one they just
    /// added, which the player hasn't listed yet.
    func chosenFile(for session: PlayerViewModel.Session?, pending: String?) -> String? {
        guard let session else { return nil }
        let names = Self.fileNames(session)
        if let pending, names.contains(pending) { return pending }
        guard session.persistsProgress, !names.isEmpty else { return nil }
        return files.chosen(for: SubtitleTarget.key(session)).flatMap { names.contains($0) ? $0 : nil }
    }

    private static func fileNames(_ session: PlayerViewModel.Session) -> [String] {
        session.subtitles.filter { $0.resource.origin == .authorizedLocal }.compactMap(\.dto.label)
    }
}
