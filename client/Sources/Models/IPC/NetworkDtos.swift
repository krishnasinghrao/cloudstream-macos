// IPC JSON values mirrored by the engine (ipc-api.md, contract v6).

struct ResolverOptionDto: Codable, Sendable, Hashable, Identifiable {
    let id: String
    let label: String
    /// The resolver blocks some names, which can include streaming sites.
    let filtering: Bool
}

struct NetworkSettingsDto: Codable, Sendable, Equatable {
    var dns: String
    var customDohUrl: String?
    var httpCacheMb: Int
    /// Download GitHub-hosted repositories through jsDelivr.
    var githubMirror: Bool
    /// Response only.
    var resolvers: [ResolverOptionDto] = []
    /// Response only.
    var cacheSizeBytes: Int64 = 0
}

struct ConnectivityTestRequestDto: Encodable, Sendable {
    let providers: [String]
}

struct ConnectivityResultDto: Codable, Sendable, Hashable, Identifiable {
    let provider: String
    let url: String
    let reachable: Bool
    let status: Int?
    let latencyMs: Int?
    let error: String?

    var id: String { provider + "|" + url }
}
