import Foundation
import Synchronization

/// The user's own OpenSubtitles account, for more downloads a day. Optional.
/// Name, password and token are one Keychain item; nothing else is stored
/// but the name, in the settings, so that the app knows it is signed in
/// without asking the Keychain.
struct OpenSubtitlesLogin: Codable, Equatable, Sendable {
    var username: String
    var password: String
    var token: String? = nil
    var tokenDate: Date? = nil
    var host: String? = nil
}

struct OpenSubtitlesLoginStore: Sendable {
    static let service = "com.lagradost.cloudstream.opensubtitles"
    private static let account = "account"

    var load: @Sendable () throws -> OpenSubtitlesLogin?
    /// nil removes it.
    var save: @Sendable (OpenSubtitlesLogin?) throws -> Void

    static let live = AppEnvironment.isIsolated() ? inMemory() : OpenSubtitlesLoginStore(
        load: {
            switch GenericPasswordKeychain.readResult(service: service, account: account) {
            case let .found(data): return try? JSONDecoder().decode(OpenSubtitlesLogin.self, from: data)
            case .missing: return nil
            case .locked, .unavailable: throw OpenSubtitlesError.keychainLocked
            }
        },
        save: { login in
            guard let login else {
                GenericPasswordKeychain.delete(service: service, account: account)
                return
            }
            guard GenericPasswordKeychain.save(try JSONEncoder().encode(login), service: service, account: account) == errSecSuccess else {
                throw OpenSubtitlesError.keychainLocked
            }
        })

    /// Isolated launches and tests never touch the real Keychain.
    static func inMemory(_ login: OpenSubtitlesLogin? = nil) -> OpenSubtitlesLoginStore {
        let stored = Stored(login)
        return OpenSubtitlesLoginStore(load: { stored.value.withLock { $0 } }, save: { login in stored.value.withLock { $0 = login } })
    }

    private final class Stored: Sendable {
        let value: Mutex<OpenSubtitlesLogin?>
        init(_ login: OpenSubtitlesLogin?) { value = Mutex(login) }
    }
}

/// Signs in and keeps the token, which lasts a day and is reused as long as
/// it does: OpenSubtitles asks apps not to sign in for every request.
actor OpenSubtitlesAccount {
    static let tokenLifetime: TimeInterval = 23 * 3600

    private let client: OpenSubtitlesClient
    private let store: OpenSubtitlesLoginStore
    private let now: @Sendable () -> Date
    private var login: OpenSubtitlesLogin?
    private var isLoaded = false
    /// One sign-in at a time serves everyone who waits for it.
    private var renewal: Task<OpenSubtitlesSession, Error>?
    /// Raised by each sign-in and sign-out: an older renewal's answer is dropped.
    private var generation = 0

    init(client: OpenSubtitlesClient, store: OpenSubtitlesLoginStore = .live, now: @escaping @Sendable () -> Date = { Date() }) {
        self.client = client
        self.store = store
        self.now = now
    }

    func signIn(username: String, password: String) async throws -> OpenSubtitlesSession {
        generation += 1
        let mine = generation
        renewal?.cancel()
        renewal = nil
        let session = try await client.logIn(username: username, password: password)
        guard mine == generation else { throw CancellationError() }
        let login = OpenSubtitlesLogin(username: username, password: password, token: session.token, tokenDate: now(), host: session.host)
        try store.save(login)
        self.login = login
        isLoaded = true
        return session
    }

    /// Forgets the password and the token here first, then ends the token there.
    func signOut() async {
        let session = (try? current()).flatMap { validSession($0) }
        generation += 1
        renewal?.cancel()
        renewal = nil
        login = nil
        isLoaded = true
        try? store.save(nil)
        if let session { try? await client.logOut(session) }
    }

    /// The session to use; nil when nobody is signed in. `rejected` is a
    /// token OpenSubtitles just refused. Throws `signInAgain` when the saved
    /// password isn't accepted any more; it is then deleted, so the app never
    /// asks with it again.
    func session(rejected: String? = nil) async throws -> OpenSubtitlesSession? {
        guard let login = try current() else { return nil }
        if let session = validSession(login), session.token != rejected { return session }
        let mine = generation
        if let renewal {
            let renewed: OpenSubtitlesSession
            do { renewed = try await renewal.value } catch OpenSubtitlesError.wrongPassword { throw OpenSubtitlesError.signInAgain }
            // Signed out, or in as someone else, during the wait.
            guard mine == generation else { throw CancellationError() }
            return renewed
        }
        let client = client
        let task = Task { try await client.logIn(username: login.username, password: login.password) }
        renewal = task
        do {
            let session = try await task.value
            guard mine == generation else { throw CancellationError() }
            renewal = nil
            var renewed = login
            renewed.token = session.token
            renewed.tokenDate = now()
            renewed.host = session.host
            self.login = renewed
            // The token also works from memory; the next launch signs in again.
            try? store.save(renewed)
            return session
        } catch {
            guard mine == generation else { throw CancellationError() }
            renewal = nil
            guard error as? OpenSubtitlesError == .wrongPassword else { throw error }
            self.login = nil
            try? store.save(nil)
            throw OpenSubtitlesError.signInAgain
        }
    }

    private func current() throws -> OpenSubtitlesLogin? {
        if !isLoaded {
            login = try store.load()
            isLoaded = true
        }
        return login
    }

    private func validSession(_ login: OpenSubtitlesLogin) -> OpenSubtitlesSession? {
        guard let token = login.token, let date = login.tokenDate, abs(now().timeIntervalSince(date)) < Self.tokenLifetime else { return nil }
        return OpenSubtitlesSession(token: token, host: login.host ?? OpenSubtitlesClient.defaultHost)
    }
}
