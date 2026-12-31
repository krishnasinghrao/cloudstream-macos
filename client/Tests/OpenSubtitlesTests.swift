import Foundation
import Synchronization
import XCTest
@testable import CloudStream

/// Stands in for OpenSubtitles' server: answers like it, counts what it was
/// asked, and can be slow, busy, broken or out of downloads.
final class OpenSubtitlesStandIn: Sendable {
    struct State {
        var requests: [URLRequest] = []
        /// Answers by path (without /api/v1/), used once each before the usual one.
        var next: [String: [OpenSubtitlesClient.Response]] = [:]
        var failures: [String: [OpenSubtitlesError]] = [:]
        var results: [[String: Any]] = []
        var password = "right"
        var tokens = 0
        var validToken: String?
        var remaining = 5
        var file = Data("1\n00:00:01,000 --> 00:00:02,500\nHello\n".utf8)
        var delay: Duration = .zero
    }

    /// `[String: Any]` keeps the state from being Sendable; the lock guards it.
    private let lock = NSLock()
    private nonisolated(unsafe) var state = State()

    func with<R>(_ body: (inout State) -> R) -> R { lock.withLock { body(&state) } }

    static func json(_ object: Any, status: Int = 200, retryAfter: Double? = nil) -> OpenSubtitlesClient.Response {
        .init(status: status, data: try! JSONSerialization.data(withJSONObject: object), retryAfter: retryAfter)
    }

    static func entry(_ id: Int, language: String = "en", release: String = "", _ more: [String: Any] = [:], title: String = "Night Train", year: Int = 1959) -> [String: Any] {
        var attributes: [String: Any] = [
            "language": language, "release": release, "download_count": 10, "from_trusted": false,
            "feature_details": ["title": title, "year": year], "files": [["file_id": id, "file_name": "\(release).srt"]],
        ]
        attributes.merge(more) { $1 }
        return ["id": String(id), "type": "subtitle", "attributes": attributes]
    }

    func client(key: String = "app-key") -> OpenSubtitlesClient {
        OpenSubtitlesClient(apiKey: key, version: "9.9.9", spacing: .zero) { [self] request, maxBytes in try await answer(request, maxBytes) }
    }

    func asked(_ path: String) -> [URLRequest] { with { $0.requests.filter { $0.url?.path.hasSuffix(path) == true } } }

    private func answer(_ request: URLRequest, _ maxBytes: Int) async throws -> OpenSubtitlesClient.Response {
        let delay = with { $0.requests.append(request); return $0.delay }
        if delay > .zero { try await Task.sleep(for: delay) }
        let path = request.url!.path.replacingOccurrences(of: "/api/v1/", with: "")
        return try lock.withLock {
            if var list = state.failures[path], !list.isEmpty { let first = list.removeFirst(); state.failures[path] = list; throw first }
            if var list = state.next[path], !list.isEmpty { let first = list.removeFirst(); state.next[path] = list; return first }
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            let bearer = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
            switch path {
            case "subtitles":
                return Self.json(["total_pages": 1, "data": state.results])
            case "login":
                guard body["password"] as? String == state.password else { return Self.json(["message": "invalid"], status: 401) }
                state.tokens += 1
                state.validToken = "token-\(state.tokens)"
                return Self.json(["token": state.validToken!, "base_url": "vip-api.opensubtitles.com", "status": 200])
            case "logout":
                state.validToken = nil
                return Self.json(["message": "bye"])
            case "infos/user":
                guard bearer == state.validToken else { return Self.json(["message": "no"], status: 401) }
                return Self.json(["data": ["remaining_downloads": state.remaining, "allowed_downloads": 20]])
            case "download":
                if let bearer, bearer != state.validToken { return Self.json(["message": "no"], status: 401) }
                guard state.remaining > 0 else {
                    return Self.json(["remaining": -1, "message": "quota", "reset_time_utc": "2099-01-02T03:04:05.000Z"], status: 406)
                }
                state.remaining -= 1
                return Self.json(["link": "https://www.opensubtitles.com/download/\(body["file_id"]!)", "remaining": state.remaining,
                                  "reset_time_utc": "2099-01-02T03:04:05.000Z"])
            default:
                return .init(status: 200, data: state.file)
            }
        }
    }
}

final class OpenSubtitlesTests: XCTestCase {
    private var server: OpenSubtitlesStandIn!
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        server = OpenSubtitlesStandIn()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("subtitles-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suite = "subtitles-" + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suite)
    }

    @MainActor
    private func finder(_ login: OpenSubtitlesLogin? = nil, key: String = "app-key") -> SubtitleFinder {
        if let login { defaults.set(login.username, forKey: "openSubtitlesUsername") }
        return SubtitleFinder(client: server.client(key: key), loginStore: .inMemory(login), files: SubtitleFiles(root: directory.appendingPathComponent("saved")),
                              defaults: defaults, log: { _, _ in })
    }

    private let film = SubtitleQuery(title: "Night Train", year: 1959, imdbID: "tt0052456", tmdbID: 7)

    private func target(video: URL? = nil) -> SubtitleTarget {
        SubtitleTarget(query: film, key: "film", video: video, label: "Night Train")
    }

    private func subtitle(_ id: Int = 1, language: String = "en", release: String = "Night.Train.1959.1080p.BluRay") -> FoundSubtitle {
        FoundSubtitle(fileID: id, language: language, release: release)
    }

    @MainActor
    private func assertThrows<T>(_ expected: OpenSubtitlesError, file: StaticString = #filePath, line: UInt = #line, _ body: @MainActor () async throws -> T) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch { XCTAssertEqual(error as? OpenSubtitlesError, expected, file: file, line: line) }
    }

    // MARK: Without a key

    @MainActor
    func testABuildWithoutAKeyShowsNothingAndSendsNothing() async {
        for key in ["", "  ", "$(OPENSUBTITLES_API_KEY)"] {
            let finder = finder(key: key)
            XCTAssertFalse(finder.isAvailable)
            await assertThrows(.unavailable) { try await finder.search(self.film, languages: ["en"], source: "") }
        }
        XCTAssertTrue(server.with { $0.requests.isEmpty })
    }

    // MARK: Search

    @MainActor
    func testASearchByIDAsksInOrderAndSaysWhoAsks() async throws {
        server.with { $0.results = [OpenSubtitlesStandIn.entry(1)] }
        let result = try await finder().search(film, languages: ["pt", "en"], source: "")
        XCTAssertTrue(result.isByID)
        let request = try XCTUnwrap(server.asked("subtitles").first)
        XCTAssertEqual(request.url?.absoluteString,
                       "https://api.opensubtitles.com/api/v1/subtitles?imdb_id=52456&languages=en,pt-br,pt-pt&order_by=download_count&order_direction=desc")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "CloudStream for macOS v9.9.9")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Api-Key"), "app-key")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(server.with { $0.requests.count }, 1)
    }

    func testAnEpisodeIsSearchedThroughItsSeries() {
        func text(_ query: SubtitleQuery, byID: Bool) -> String {
            query.items(languages: ["en"], byID: byID).map { "\($0.name)=\($0.value)" }.joined(separator: "&")
        }
        let episode = SubtitleQuery(title: "Some Show", year: 2020, tmdbID: 12, isSeries: true, season: 2, episode: 5)
        XCTAssertEqual(text(episode, byID: true), "episode_number=5&languages=en&order_by=download_count&order_direction=desc&parent_tmdb_id=12&season_number=2")
        XCTAssertEqual(text(episode, byID: false),
                       "episode_number=5&languages=en&order_by=download_count&order_direction=desc&query=some show&season_number=2&type=episode")
        XCTAssertEqual(OpenSubtitlesClient.encoded("tom & jerry: año+1"), "tom+%26+jerry%3A+a%C3%B1o%2B1")
    }

    @MainActor
    func testANameIsTriedWhenTheIDFindsNothing() async throws {
        server.with {
            $0.next["subtitles"] = [OpenSubtitlesStandIn.json(["total_pages": 0, "data": [Any]()])]
            $0.results = [OpenSubtitlesStandIn.entry(3)]
        }
        let result = try await finder().search(film, languages: ["en"], source: "")
        XCTAssertEqual(result.found.map(\.fileID), [3])
        XCTAssertFalse(result.isByID)
        XCTAssertTrue(server.asked("subtitles").last?.url?.query?.contains("query=night+train&type=movie&year=1959") == true)
    }

    @MainActor
    func testTheMostWantedLanguageIsAskedForByItselfWhenOthersFillThePage() async throws {
        server.with {
            $0.next["subtitles"] = [OpenSubtitlesStandIn.json(["total_pages": 4, "data": [OpenSubtitlesStandIn.entry(1, language: "en")]])]
            $0.results = [OpenSubtitlesStandIn.entry(2, language: "hu")]
        }
        let result = try await finder().search(film, languages: ["hu", "en"], source: "")
        XCTAssertEqual(result.found.map(\.fileID), [2, 1])
        XCTAssertEqual(server.asked("subtitles").count, 2)
    }

    @MainActor
    func testOddEntriesAreLeftOutAndOddAnswersAreSaidToBeOdd() async throws {
        server.with {
            $0.results = [
                ["attributes": ["language": "en", "files": [Any]()]],
                ["attributes": ["language": "en", "files": [["file_id": 1], ["file_id": 2]]]],
                ["attributes": ["files": [["file_id": 3]]]],
                ["something": "else"],
                OpenSubtitlesStandIn.entry(4, release: "Line\nbreak"),
            ]
        }
        let finder = finder()
        let found = try await finder.search(film, languages: ["en"], source: "").found
        XCTAssertEqual(found.map(\.fileID), [4])
        XCTAssertEqual(found.first?.release, "Line break")
        server.with { $0.next["subtitles"] = [.init(status: 200, data: Data("<html>".utf8)), .init(status: 503, data: Data()), .init(status: 403, data: Data())] }
        await assertThrows(.unreadable) { try await finder.search(self.film, languages: ["en"], source: "") }
        await assertThrows(.server(503)) { try await finder.search(self.film, languages: ["en"], source: "") }
        await assertThrows(.refused) { try await finder.search(self.film, languages: ["en"], source: "") }
    }

    @MainActor
    func testABusyServerIsAskedOnceMore() async throws {
        let busy = OpenSubtitlesStandIn.json([String: Any](), status: 429, retryAfter: 0)
        server.with { $0.results = [OpenSubtitlesStandIn.entry(1)]; $0.next["subtitles"] = [busy] }
        let finder = finder()
        let found = try await finder.search(film, languages: ["en"], source: "").found
        XCTAssertEqual(found.count, 1)
        server.with { $0.next["subtitles"] = [busy, busy] }
        await assertThrows(.busy) { try await finder.search(self.film, languages: ["en"], source: "") }
        XCTAssertEqual(server.asked("subtitles").count, 4)
    }

    func testRequestsKeepTheirDistance() async throws {
        let recorder = Times()
        let client = OpenSubtitlesClient(apiKey: "k", version: "1", spacing: .milliseconds(200)) { _, _ in
            recorder.add()
            return OpenSubtitlesStandIn.json(["data": [Any]()])
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 { group.addTask { _ = try await client.search(SubtitleQuery(title: "a"), languages: [], byID: false) } }
            try await group.waitForAll()
        }
        let all = recorder.all.sorted()
        XCTAssertEqual(all.count, 4)
        for (a, b) in zip(all, all.dropFirst()) { XCTAssertGreaterThan(b - a, .milliseconds(120)) }
    }

    private final class Times: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [ContinuousClock.Instant] = []
        func add() { lock.withLock { list.append(.now) } }
        var all: [ContinuousClock.Instant] { lock.withLock { list } }
    }

    // MARK: Order

    func testTheOrderIsLanguageThenReleaseThenTrustWithMachineMadeLast() {
        var machine = subtitle(1); machine.isMachineMade = true; machine.downloads = 9999
        let french = subtitle(2, language: "fr")
        let web = subtitle(3, release: "Night.Train.1959.1080p.WEB-DL.x264")
        let disc = subtitle(4, release: "Night Train 1959 720p BluRay")
        var trusted = subtitle(5, release: "Night Train 1959 720p BluRay"); trusted.isTrusted = true
        var popular = subtitle(6, release: "Night Train 1959 720p BluRay"); popular.downloads = 50
        var foreign = subtitle(7); foreign.isForeignPartsOnly = true
        let sorted = SubtitleRanking.sorted([machine, french, web, disc, trusted, popular, foreign, disc], languages: ["en", "fr"],
                                            source: "Server 2 1080p Night.Train.BDRip.mkv", title: "Night Train")
        XCTAssertEqual(sorted.map(\.fileID), [5, 6, 4, 3, 7, 2, 1])
    }

    func testAnotherCutIsLessLikely() {
        let playing = SubtitleRanking.Release("Night.Train.1080p.WEBRip.mp4", title: "Night Train")
        func likeness(_ name: String) -> Int { SubtitleRanking.Release(name, title: "Night Train").likeness(to: playing) }
        XCTAssertGreaterThan(likeness("Night.Train.1080p.WEB-DL"), likeness("Night.Train.EXTENDED.1080p.WEB-DL"))
        XCTAssertGreaterThan(likeness("Night.Train"), likeness("Night.Train.HDTV"))
    }

    func testLanguagesUseTheirCodes() {
        XCTAssertEqual(SubtitleLanguage.codes(for: ["pt", "en", "English", "zh"]), ["pt-br", "pt-pt", "en", "zh-cn", "zh-tw", "ze"])
        XCTAssertEqual(SubtitleLanguage.fileTag("pt-br"), "pt")
        XCTAssertEqual(SubtitleLanguage.fileTag("123"), "und")
    }

    // MARK: Download

    @MainActor
    func testAPickedFileIsFetchedOnceAndKept() async throws {
        let finder = finder()
        let file = try await finder.fetch(subtitle(), for: target())
        XCTAssertEqual(file.lastPathComponent, "Night.Train.1959.1080p.BluRay.en.srt")
        XCTAssertEqual(PlayerViewModel.localSubtitle(for: file)?.language, "en")
        XCTAssertEqual(finder.allowance?.remaining, 4)
        let again = try await finder.fetch(subtitle(), for: target())
        XCTAssertEqual(again, file)
        XCTAssertEqual(server.asked("download").count, 1)
        XCTAssertEqual(finder.files.saved(for: "film"), [file])
        XCTAssertTrue(finder.files.saved(for: "another").isEmpty)
        // The address of the file gets neither the key nor an account.
        let fetched = try XCTUnwrap(server.asked("download/1").first)
        XCTAssertNil(fetched.value(forHTTPHeaderField: "Api-Key"))
        XCTAssertEqual(server.asked("download").first?.httpMethod, "POST")
    }

    @MainActor
    func testAFileThatBrokeOffCostsNoSecondDownload() async throws {
        let finder = finder()
        server.with { $0.failures["/download/1"] = [.unreachable, .unreachable] }
        await assertThrows(.unreachable) { try await finder.fetch(self.subtitle(), for: self.target()) }
        _ = try await finder.fetch(subtitle(), for: target())
        XCTAssertEqual(server.asked("api/v1/download").count, 1)
    }

    @MainActor
    func testAFileThatIsNoSubtitleIsNotKept() async throws {
        let finder = finder()
        for bad in ["<html><body>Sorry</body></html>", "", "just text", "1\u{0}\n00:00:01,000 --> 00:00:02,000\n"] {
            server.with { $0.file = Data(bad.utf8); $0.remaining = 5 }
            await assertThrows(.notASubtitle) { try await finder.fetch(self.subtitle(), for: self.target()) }
        }
        XCTAssertTrue(finder.files.saved(for: "film").isEmpty)
        XCTAssertThrowsError(try SubtitleText.check(Data(count: BoundedHTTPResource.subtitleBytes + 1)))
        XCTAssertEqual(try SubtitleText.check(Data("WEBVTT\n\n00:01.000 --> 00:02.000\nHi".utf8)).fileExtension, "vtt")
        let utf16 = try XCTUnwrap("1\n00:00:01,000 --> 00:00:02,000\nZażółć".data(using: .utf16))
        XCTAssertEqual(String(data: try SubtitleText.check(utf16).data, encoding: .utf8)?.hasSuffix("Zażółć"), true)
        let latin = Data("1\n00:00:01,000 --> 00:00:02,000\nCaf".utf8) + [0xE9]
        XCTAssertEqual(try SubtitleText.check(latin).data, latin, "an old encoding is left to the player")
    }

    @MainActor
    func testADownloadedVideoGetsItsFileBesideIt() async throws {
        let video = directory.appendingPathComponent("Night Train.mp4")
        try Data("v".utf8).write(to: video)
        try Data("other".utf8).write(to: directory.appendingPathComponent("Night Train.en.srt"))
        let finder = finder()
        let file = try await finder.fetch(subtitle(), for: target(video: video))
        XCTAssertEqual(file.lastPathComponent, "Night Train.en_2.srt")
        let again = try await finder.fetch(subtitle(), for: target(video: video))
        XCTAssertEqual(again, file, "the same text is not copied twice")
        XCTAssertEqual(DownloadService.sidecarSubtitleFiles(for: video).count, 2, "deleted with the video")
        XCTAssertTrue(LanguageMatcher.matches("en_2", "en"))
        try FileManager.default.removeItem(at: video)
        do { _ = try await finder.fetch(subtitle(), for: target(video: video)); XCTFail("nothing is left beside a video that is gone") } catch {}
    }

    func testOldTitlesMakeRoomAndTheLastPickIsRemembered() throws {
        let files = SubtitleFiles(root: directory.appendingPathComponent("few"), limit: 2)
        let checked = try SubtitleText.check(server.with { $0.file })
        for (index, key) in ["a", "b", "c"].enumerated() {
            let file = try files.save(checked, of: subtitle(index), for: key)
            let folder = file.deletingLastPathComponent().deletingLastPathComponent()
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(index) * 1000)], ofItemAtPath: folder.path)
        }
        XCTAssertEqual(["a", "b", "c"].map { files.saved(for: $0).count }, [0, 1, 1])
        files.setChosen("mine.en.srt", for: "c")
        XCTAssertEqual(files.chosen(for: "c"), "mine.en.srt")
        XCTAssertEqual(files.saved(for: "c").count, 1, "the note isn't a file to play")
        files.setChosen(nil, for: "c")
        XCTAssertNil(files.chosen(for: "c"))
        files.setChosen("x", for: "unknown")
        XCTAssertNil(files.chosen(for: "unknown"))
    }

    func testEachProfileHasItsOwnFiles() throws {
        let checked = try SubtitleText.check(server.with { $0.file })
        let first = SubtitleFiles.forProfile(storeName: "first-" + suite), second = SubtitleFiles.forProfile(storeName: "second-" + suite)
        defer { SubtitleFiles.removeFolder(storeName: "second-" + suite) }
        _ = try first.save(checked, of: subtitle(), for: "film")
        XCTAssertTrue(second.saved(for: "film").isEmpty)
        _ = try second.save(checked, of: subtitle(), for: "film")
        SubtitleFiles.removeFolder(storeName: "first-" + suite)
        XCTAssertTrue(first.saved(for: "film").isEmpty)
        XCTAssertEqual(second.saved(for: "film").count, 1)
        SubtitleFiles.removeFolder(storeName: "..")
        XCTAssertTrue(FileManager.default.fileExists(atPath: SubtitleFiles.defaultRoot.path))
    }

    func testFilesOfTheTimeBeforeGoToTheMainProfile() throws {
        let root = directory.appendingPathComponent("shared")
        _ = try SubtitleFiles(root: root).save(try SubtitleText.check(server.with { $0.file }), of: subtitle(), for: "film")
        let other = SubtitleFiles(root: root.appendingPathComponent("CloudStreamMac-Profile-1"))
        _ = try other.save(try SubtitleText.check(server.with { $0.file }), of: subtitle(), for: "show")
        SubtitleFiles.adoptShared(in: root)
        SubtitleFiles.adoptShared(in: root)
        XCTAssertEqual(SubtitleFiles(root: root.appendingPathComponent(LibraryStore.defaultStoreName)).saved(for: "film").count, 1)
        XCTAssertTrue(SubtitleFiles(root: root).saved(for: "film").isEmpty)
        XCTAssertEqual(other.saved(for: "show").count, 1, "another profile's folder stays")
    }

    // MARK: Limits and account

    @MainActor
    func testTheDaysLimitSaysWhenItStartsAgain() async throws {
        let finder = finder()
        server.with { $0.remaining = 0 }
        let resetsAt = try XCTUnwrap(OpenSubtitlesClient.date("2099-01-02T03:04:05.000Z"))
        await assertThrows(.limitReached(resetsAt: resetsAt, signedIn: false)) { try await finder.fetch(self.subtitle(), for: self.target()) }
        XCTAssertEqual(finder.allowance, SubtitleAllowance(remaining: 0, resetsAt: resetsAt))
        XCTAssertTrue(finder.allowance?.isUsedUp() == true)
        XCTAssertEqual(OpenSubtitlesClient.date("2099-01-02T03:04:05Z"), resetsAt)
        XCTAssertNil(OpenSubtitlesClient.date("tomorrow"))
        XCTAssertFalse(finder.allowance?.isUsedUp(now: resetsAt.addingTimeInterval(1)) == true)
        XCTAssertTrue(OpenSubtitlesError.limitReached(resetsAt: resetsAt, signedIn: false).localizedDescription.contains("sign in"))
        XCTAssertFalse(OpenSubtitlesError.limitReached(resetsAt: resetsAt, signedIn: true).localizedDescription.contains("sign in"))

        try await finder.signIn(username: "me", password: "right")
        XCTAssertEqual(finder.allowance?.allowed, 20)
        await assertThrows(.limitReached(resetsAt: resetsAt, signedIn: true)) { try await finder.fetch(self.subtitle(), for: self.target()) }
        XCTAssertEqual(finder.allowance, SubtitleAllowance(remaining: 0, allowed: 20, resetsAt: resetsAt))
    }

    @MainActor
    func testTheTokenIsReusedAndRenewedOnceWhenItRanOut() async throws {
        let finder = finder()
        try await finder.signIn(username: "me", password: "right")
        XCTAssertEqual(finder.username, "me")
        _ = try await finder.fetch(subtitle(1), for: target())
        _ = try await finder.fetch(subtitle(2), for: target())
        XCTAssertEqual(server.asked("login").count, 1, "one sign-in serves the day")
        XCTAssertEqual(server.asked("api/v1/download").first?.url?.host, "vip-api.opensubtitles.com", "the account's own server")
        server.with { $0.validToken = "other" }
        _ = try await finder.fetch(subtitle(3), for: target())
        XCTAssertEqual(server.asked("login").count, 2)
        XCTAssertEqual(server.asked("api/v1/download").count, 4)
    }

    @MainActor
    func testAnOldTokenIsRenewedBeforeItIsUsed() async throws {
        let old = OpenSubtitlesLogin(username: "me", password: "right", token: "old", tokenDate: Date(timeIntervalSinceNow: -24 * 3600), host: nil)
        let finder = finder(old)
        _ = try await finder.fetch(subtitle(), for: target())
        XCTAssertEqual(server.asked("api/v1/download").count, 1)
        XCTAssertEqual(server.asked("api/v1/download").first?.value(forHTTPHeaderField: "Authorization"), "Bearer token-1")
    }

    @MainActor
    func testAPasswordThatStoppedWorkingIsForgottenAndNeverTriedAgain() async throws {
        let finder = finder(OpenSubtitlesLogin(username: "me", password: "wrong"))
        await assertThrows(.signInAgain) { try await finder.fetch(self.subtitle(), for: self.target()) }
        XCTAssertNil(finder.username)
        XCTAssertEqual(server.asked("login").count, 1)
        _ = try await finder.fetch(subtitle(), for: target())
        XCTAssertEqual(server.asked("login").count, 1, "goes on without the account")
    }

    @MainActor
    func testABlockedSignInKeepsTheSavedAccount() async throws {
        let store = OpenSubtitlesLoginStore.inMemory(OpenSubtitlesLogin(username: "me", password: "right"))
        defaults.set("me", forKey: "openSubtitlesUsername")
        let finder = SubtitleFinder(client: server.client(), loginStore: store, files: SubtitleFiles(root: directory), defaults: defaults, log: { _, _ in })
        server.with { $0.next["login"] = [.init(status: 403, data: Data("<html>".utf8))] }
        await assertThrows(.refused) { try await finder.fetch(self.subtitle(), for: self.target()) }
        XCTAssertEqual(finder.username, "me")
        XCTAssertEqual(try store.load()?.password, "right")
        _ = try await finder.fetch(subtitle(), for: target())
        XCTAssertEqual(server.asked("login").count, 2, "signs in once the network lets it")
    }

    @MainActor
    func testAWrongPasswordIsSaidAndNothingIsKept() async throws {
        let store = OpenSubtitlesLoginStore.inMemory()
        let finder = SubtitleFinder(client: server.client(), loginStore: store, files: SubtitleFiles(root: directory), defaults: defaults, log: { _, _ in })
        await assertThrows(.wrongPassword) { try await finder.signIn(username: "me", password: "nope") }
        XCTAssertNil(finder.username)
        XCTAssertNil(try store.load())
        try await finder.signIn(username: "me", password: "right")
        XCTAssertEqual(try store.load()?.password, "right")
        await finder.signOut()
        XCTAssertNil(finder.username)
        XCTAssertNil(try store.load())
        XCTAssertNil(defaults.string(forKey: "openSubtitlesUsername"))
        XCTAssertEqual(server.asked("logout").count, 1)
    }

    // MARK: What is searched for

    func testAPlayersTitleBecomesAQuery() {
        func query(_ name: String, type: String, label: String, season: Int? = nil, episode: Int? = nil) -> SubtitleQuery {
            SubtitleTarget.query(details: DetailsDto(provider: "P", url: "u", name: name, type: type), season: season, episode: episode, label: label,
                                 facts: .init(mediaType: type, year: 1959, tmdbID: 7))
        }
        XCTAssertEqual(query("Night Train (1959)", type: "Movie", label: "Movie"), SubtitleQuery(title: "Night Train", year: 1959, tmdbID: 7))
        XCTAssertEqual(query("Some Show", type: "TvSeries", label: "S2, E3", season: 2, episode: 3),
                       SubtitleQuery(title: "Some Show", year: 1959, tmdbID: 7, isSeries: true, season: 2, episode: 3))
        XCTAssertEqual(query("Some Show (Dub) Season 3", type: "Anime", label: "Episode 4"),
                       SubtitleQuery(title: "Some Show", year: 1959, tmdbID: 7, isSeries: true, season: 3, episode: 4))
        XCTAssertFalse(query("A Film", type: "AnimeMovie", label: "Episode 1", episode: 1).isSeries)
        XCTAssertFalse(query("A Documentary", type: "Documentary", label: "Movie").isSeries)
        XCTAssertEqual(SubtitleTarget.searchName("Season of Rain").title, "Season of Rain")
        XCTAssertEqual(SubtitleTarget.searchName("(500) Days").title, "Days")
        XCTAssertEqual(SubtitleTarget.searchName("[Untitled]").title, "[Untitled]")
    }

    @MainActor
    func testTheAutomaticSearchTakesOnlyWhatIsSure() {
        var one = FoundSubtitle(fileID: 1, language: "en", release: "a"); one.title = "Night Train"; one.year = 1959
        let query = SubtitleQuery(title: "Night Train", year: 1959)
        func choice(_ found: [FoundSubtitle], byID: Bool = false, _ query: SubtitleQuery) -> Int? {
            SubtitleFinder.automaticChoice(.init(found: found, isByID: byID), for: query, languages: ["en"])?.fileID
        }
        XCTAssertEqual(choice([one], query), 1)
        XCTAssertNil(choice([one], SubtitleQuery(title: "Night Train", year: 1998)))
        XCTAssertNil(choice([one], SubtitleQuery(title: "Night Train")))
        XCTAssertNil(choice([one], SubtitleQuery(title: "Day Train", year: 1959)))
        XCTAssertEqual(choice([one], byID: true, SubtitleQuery(title: "Another name", imdbID: "tt1")), 1)
        var machine = one; machine.isMachineMade = true
        var foreign = one; foreign.isForeignPartsOnly = true
        XCTAssertNil(choice([machine, foreign, FoundSubtitle(fileID: 2, language: "fr", release: "b")], byID: true, query))
    }

    // MARK: The window

    @MainActor
    func testATypedNameIsSearchedWithoutTheOldIDs() async throws {
        server.with { $0.results = [OpenSubtitlesStandIn.entry(1)] }
        let model = FindSubtitlesModel(target: target(), finder: finder(), languages: ["en"])
        XCTAssertEqual(model.query, film)
        model.title = " Day Train "
        XCTAssertEqual(model.query, SubtitleQuery(title: "Day Train"))
        model.title = " "
        XCTAssertFalse(model.canSearch)
        model.title = "Night Train"
        XCTAssertTrue(server.with { $0.requests.isEmpty }, "nothing is sent before a search")
        model.startSearch()
        await settle { model.state == .found }
        XCTAssertEqual(model.results.map(\.fileID), [1])
        model.take(model.results[0])
        await settle { model.fetching == nil }
        XCTAssertEqual(model.taken, [1])
        XCTAssertNil(model.problem)
        server.with { $0.failures["subtitles"] = [.unreachable] }
        model.startSearch()
        await settle { model.state != .searching }
        XCTAssertEqual(model.state, .failed(OpenSubtitlesError.unreachable.localizedDescription))
    }

    @MainActor
    func testAVideoThatChangedMeanwhileKeepsItsOwnSubtitles() async throws {
        let model = FindSubtitlesModel(target: target(), finder: finder(), languages: ["en"], attach: { _, _ in false })
        model.take(subtitle())
        await settle { model.fetching == nil }
        XCTAssertTrue(model.taken.isEmpty)
        XCTAssertTrue(model.problem?.contains("Night Train") == true)
    }

    @MainActor
    private func settle(_ done: @MainActor () -> Bool) async {
        for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(done())
    }
}

/// The way there: which addresses, how many bytes, and which way when.
final class OpenSubtitlesTransportTests: XCTestCase {
    /// Answers for a session without a network.
    private final class Stub: URLProtocol, @unchecked Sendable {
        enum Answer { case body(Int, Data), redirect(String), fail(URLError.Code) }
        static let lock = NSLock()
        nonisolated(unsafe) static var answers: [String: Answer] = [:]
        nonisolated(unsafe) static var asked: [String] = []

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            let url = request.url!
            let route = request.value(forHTTPHeaderField: "X-Route") ?? ""
            let answer = Self.lock.withLock { () -> Answer in
                Self.asked.append(route + url.path)
                return Self.answers[route + url.path] ?? Self.answers[url.path] ?? .fail(.badURL)
            }
            switch answer {
            case let .fail(code):
                client?.urlProtocol(self, didFailWithError: URLError(code))
            case let .redirect(target):
                let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target])!
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: target)!), redirectResponse: response)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
            case let .body(status, data):
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "2"])!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    private func transport() -> OpenSubtitlesTransport {
        OpenSubtitlesTransport(session: { route in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [Stub.self]
            configuration.httpAdditionalHeaders = ["X-Route": route.rawValue]
            return URLSession(configuration: configuration)
        })
    }

    private func set(_ answers: [String: Stub.Answer]) { Stub.lock.withLock { Stub.answers = answers; Stub.asked = [] } }
    private var asked: [String] { Stub.lock.withLock { Stub.asked } }

    private func request(_ path: String, method: String = "GET") -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.opensubtitles.com\(path)")!)
        request.httpMethod = method
        return request
    }

    private func error(_ request: URLRequest, on transport: OpenSubtitlesTransport, maxBytes: Int = 100) async -> OpenSubtitlesError? {
        do { _ = try await transport.send(request, maxBytes: maxBytes); return nil } catch { return error as? OpenSubtitlesError }
    }

    func testOnlyTheirOwnAddresses() {
        for good in ["https://api.opensubtitles.com/a", "https://opensubtitles.com/", "https://www.opensubtitles.com:443/x"] {
            XCTAssertTrue(OpenSubtitlesClient.isOwn(URL(string: good)!), good)
        }
        for bad in ["http://api.opensubtitles.com/", "https://opensubtitles.com.example.org/", "https://notopensubtitles.com/", "https://127.0.0.1/",
                    "https://a:b@api.opensubtitles.com/", "https://api.opensubtitles.com:8443/", "file:///etc/hosts"] {
            XCTAssertFalse(OpenSubtitlesClient.isOwn(URL(string: bad)!), bad)
        }
    }

    func testARequestThatCannotHaveArrivedGoesTheOtherWay() async throws {
        set(["engine/api/v1/download": .fail(.cannotFindHost), "direct/api/v1/download": .body(200, Data("ok".utf8))])
        let transport = transport()
        let response = try await transport.send(request("/api/v1/download", method: "POST"), maxBytes: 100)
        XCTAssertEqual(response.data, Data("ok".utf8))
        XCTAssertEqual(response.retryAfter, 2)
        _ = try await transport.send(request("/api/v1/download", method: "POST"), maxBytes: 100)
        XCTAssertEqual(asked, ["engine/api/v1/download", "direct/api/v1/download", "direct/api/v1/download"], "the way that worked goes first")
    }

    func testADownloadThatMayHaveArrivedIsNotSentTwice() async {
        set(["/api/v1/download": .fail(.timedOut), "/api/v1/subtitles": .fail(.timedOut)])
        let transport = transport()
        let download = await error(request("/api/v1/download", method: "POST"), on: transport)
        XCTAssertEqual(download, .unreachable)
        XCTAssertEqual(asked.count, 1)
        let search = await error(request("/api/v1/subtitles"), on: transport)
        XCTAssertEqual(search, .unreachable)
        XCTAssertEqual(asked.count, 3, "a search may be repeated")
    }

    func testABodyIsCutOffAndARedirectStaysAtHome() async throws {
        set(["/big": .body(200, Data(count: 101)), "/away": .redirect("https://example.org/x"), "/here": .redirect("https://www.opensubtitles.com/there"),
             "/there": .body(200, Data("there".utf8)), "/x": .body(200, Data("stolen".utf8))])
        let transport = transport()
        let big = await error(request("/big"), on: transport)
        XCTAssertEqual(big, .unreadable)
        let there = try await transport.send(request("/here"), maxBytes: 100)
        XCTAssertEqual(there.data, Data("there".utf8))
        let away = try? await transport.send(request("/away"), maxBytes: 100)
        XCTAssertNotEqual(away?.data, Data("stolen".utf8))
        XCTAssertFalse(asked.contains { $0.hasSuffix("/x") })
        let elsewhere = await error(URLRequest(url: URL(string: "https://example.org/x")!), on: transport)
        XCTAssertEqual(elsewhere, .unreadable)
    }
}

/// The real service, with the app's own key: one search, one download. Only
/// when asked for (`CS_LIVE_OPENSUBTITLES=1`), in a build that has the key.
final class OpenSubtitlesLiveTests: XCTestCase {
    @MainActor
    func testARealSearchAndDownload() async throws {
        guard ProcessInfo.processInfo.environment["CS_LIVE_OPENSUBTITLES"] == "1" else { throw XCTSkip("Asks the real service; run it by hand") }
        XCTAssertTrue(OpenSubtitlesClient.live.isEnabled, "this build has no key")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("live-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let live = OpenSubtitlesClient.live
        let client = OpenSubtitlesClient(apiKey: live.apiKey, version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0") { request, maxBytes in
            let response = try await live.send(request, maxBytes)
            if request.url?.path.hasSuffix("/download") == true, let json = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any] {
                print("LIVE answer status=\(response.status) fields=\(json.keys.sorted()) reset=\(json["reset_time_utc"] ?? "none")")
            }
            return response
        }
        let finder = SubtitleFinder(client: client, loginStore: .inMemory(), files: SubtitleFiles(root: root))
        // A film in the public domain.
        let film = SubtitleQuery(title: "Night of the Living Dead", year: 1968, imdbID: "tt0063350")
        let result = try await finder.search(film, languages: ["en", "es"], source: "1080p BluRay")
        print("LIVE found=\(result.found.count) by_id=\(result.isByID) languages=\(Set(result.found.map(\.language)).sorted())")
        XCTAssertTrue(result.isByID)
        XCTAssertEqual(result.found.first?.language, "en")
        let byName = try await finder.search(SubtitleQuery(title: film.title, year: film.year), languages: ["en"], source: "")
        print("LIVE by_name=\(byName.found.count) sure=\(byName.found.filter { SubtitleRanking.isSure($0, for: film) }.count)")
        XCTAssertFalse(byName.found.isEmpty)
        let best = try XCTUnwrap(result.found.first)
        let file = try await finder.fetch(best, for: SubtitleTarget(query: film, key: "live", label: film.title))
        let text = try String(contentsOf: file, encoding: .utf8)
        print("LIVE file bytes=\(text.utf8.count) lines=\(text.components(separatedBy: "-->").count - 1) left=\(finder.allowance?.remaining ?? -1) resets=\(finder.allowance?.resetsAt != nil)")
        XCTAssertGreaterThan(text.components(separatedBy: "-->").count, 100)
    }
}

/// Found subtitles in the player: they come back with their film or episode,
/// and the automatic search keeps to its rules.
@MainActor
final class OpenSubtitlesPlayerTests: XCTestCase {
    private func series(_ url: String) -> DetailsDto {
        DetailsDto(provider: "subtitle-test", url: url, name: "Some Show", type: "TvSeries", episodes: [episode(1), episode(2)])
    }

    private func episode(_ number: Int) -> EpisodeDto {
        EpisodeDto(data: "subtitle-ep-\(number)", name: "Ep \(number)", season: 1, episode: number, posterUrl: nil, description: nil,
                   score: nil, date: nil, runTimeMinutes: 24, audio: nil)
    }

    private func play(_ url: String, _ number: Int = 1, persists: Bool = true) -> PlayerViewModel {
        let player = PlayerViewModel()
        player.playResolved(details: series(url), episode: episode(number),
                            links: [StreamLinkDto(url: "https://cdn/a.1080p.BluRay.mkv", name: "A", source: "a", quality: 1080, type: "video")],
                            persistsProgress: persists)
        return player
    }

    private func track(_ id: Int64, _ title: String, _ language: String) -> MpvTrack {
        MpvTrack(id: id, type: "sub", title: title, lang: language, codec: "subrip")
    }

    func testAPickedFileComesBackWithItsEpisodeUntilAnotherTrackIsPicked() throws {
        let url = "u/\(UUID().uuidString)"
        let finder = SubtitleFinder.shared
        var player = play(url)
        defer { player.close() }
        let target = SubtitleTarget(try XCTUnwrap(player.session))
        XCTAssertEqual(target.query, SubtitleQuery(title: "Some Show", isSeries: true, season: 1, episode: 1))
        XCTAssertTrue(target.source.contains("BluRay"))
        let checked = try SubtitleText.check(Data("1\n00:00:01,000 --> 00:00:02,000\nHi\n".utf8))
        let file = try finder.files.save(checked, of: FoundSubtitle(fileID: 9, language: "en", release: "Show.S01E01"), for: target.key)
        XCTAssertTrue(SubtitleFinder.attach(file, to: player, for: target))
        let tracks = [track(1, "English", "en"), track(2, file.lastPathComponent, "en")]
        player.updateTracks(tracks)
        XCTAssertEqual(player.activeSubtitleTrackId, 2)
        player.close()

        player = play(url, 2)
        XCTAssertEqual(player.loadRequest?.subtitles.count, 0, "another episode")
        XCTAssertFalse(SubtitleFinder.attach(file, to: player, for: target))
        player.close()

        player = play(url, persists: false)
        XCTAssertEqual(player.loadRequest?.subtitles.count, 0, "a trailer")
        player.close()

        player = play(url)
        XCTAssertEqual(player.loadRequest?.subtitles.map(\.resource.url), [file.path])
        player.updateTracks(tracks)
        XCTAssertEqual(player.activeSubtitleTrackId, 2, "the file they picked, not the first English one")
        XCTAssertTrue(SubtitleFinder.attach(file, to: player, for: target))
        XCTAssertEqual(player.loadRequest?.subtitles.count, 1, "not opened twice")
        player.selectSubtitleTrack(1)
        player.close()

        player = play(url)
        player.updateTracks(tracks)
        XCTAssertNotEqual(player.activeSubtitleTrackId, 2, "they picked the other one since")
    }

    func testTheAutomaticSearchRunsOnceAndOnlyWhenItMay() async throws {
        let preferences = UserPreferences.shared
        let saved = (preferences.autoSelectSubtitles, preferences.findSubtitlesAutomatically, preferences.preferredSubtitleLanguages)
        defer { (preferences.autoSelectSubtitles, preferences.findSubtitlesAutomatically, preferences.preferredSubtitleLanguages) = saved }
        preferences.preferredSubtitleLanguages = ["en"]
        let server = OpenSubtitlesStandIn()
        func offer(_ fileID: Int) {
            let show: [String: Any] = ["parent_title": "Some Show", "season_number": 1, "episode_number": 1]
            server.with { $0.results = [OpenSubtitlesStandIn.entry(fileID, release: "Show.S01E01", ["feature_details": show])] }
        }
        offer(1)
        let suite = "subtitles-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let finder = SubtitleFinder(client: server.client(), loginStore: .inMemory(), files: SubtitleFiles(root: root), defaults: defaults, log: { _, _ in })
        finder.automaticDelay = .milliseconds(20)

        func run(_ tracks: [MpvTrack] = []) async -> Int {
            let before = server.asked("subtitles").count
            let player = play("u/\(UUID().uuidString)")
            defer { player.close() }
            // The window's own player can't open this address. On a slow Mac it
            // says so late, and its empty list would replace the tracks below.
            for _ in 0..<200 where player.videoView == nil { try? await Task.sleep(for: .milliseconds(10)) }
            guard let engine = player.videoView as? MetalVideoView else { XCTFail("no player in the window"); return -1 }
            engine.onTracksChanged = nil
            engine.onPlaybackFailed = nil
            player.handlePlaybackRestart()
            XCTAssertEqual(player.phase, .ready)
            player.updateTracks(tracks)
            finder.tracksChanged(in: player)
            finder.tracksChanged(in: player)
            for _ in 0..<40 { try? await Task.sleep(for: .milliseconds(10)) }
            finder.tracksChanged(in: player)
            for _ in 0..<10 { try? await Task.sleep(for: .milliseconds(10)) }
            return server.asked("subtitles").count - before
        }
        preferences.autoSelectSubtitles = true
        preferences.findSubtitlesAutomatically = true
        var count = await run()
        XCTAssertEqual(count, 0, "not signed in")
        try await finder.signIn(username: "me", password: "right")
        preferences.findSubtitlesAutomatically = false
        count = await run()
        XCTAssertEqual(count, 0, "off")
        preferences.findSubtitlesAutomatically = true
        preferences.autoSelectSubtitles = false
        count = await run()
        XCTAssertEqual(count, 0, "subtitles aren't wanted")
        preferences.autoSelectSubtitles = true
        count = await run([track(1, "English", "en")])
        XCTAssertEqual(count, 0, "the source has them")
        count = await run([track(1, "French", "fr")])
        XCTAssertEqual(count, 1, "once")
        XCTAssertEqual(server.asked("api/v1/download").count, 1)
        // Another file: the address of the first one is paid for and would be used again.
        offer(2)
        server.with { $0.remaining = 0 }
        count = await run()
        XCTAssertEqual(count, 1)
        count = await run()
        XCTAssertEqual(count, 0, "the day's limit is known")
    }
}
