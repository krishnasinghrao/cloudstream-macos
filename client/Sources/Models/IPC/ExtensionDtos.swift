import Foundation

// IPC JSON values mirrored by the engine (ipc-api.md, contract v6).

/// A repository a discovery page lists that a sync could not take over.
struct SkippedRepositoryDto: Codable, Sendable, Hashable {
    let url: String
    let reason: String
}

struct RepositoryDto: Codable, Sendable, Identifiable, Hashable {
    let name: String
    let url: String
    let description: String?
    let iconUrl: String?
    let pluginCount: Int
    let status: String
    let error: String?
    let verified: Bool
    let keyFingerprint: String?
    /// "verified" (signed by a key the organization pinned), "signed" (signed by
    /// the key first seen for it; installs need consent) or "community"
    /// (unsigned; installs need consent).
    var tier: String = "community"
    var consented: Bool = false
    /// Installing needs the user's first-time consent (every repository whose key policy has not pinned).
    var consentRequired: Bool = true
    var lastSyncedAt: Int? = nil
    var installedCount: Int = 0
    var discoveredVia: String? = nil
    var allowedByPolicy: Bool = true
    /// Filled only in the answer to a sync.
    var skippedRepositories: [SkippedRepositoryDto]? = nil

    var id: String { url }
}

struct RepoPluginDto: Codable, Sendable, Identifiable, Hashable {
    let id: String
    let name: String
    let internalName: String
    let version: Int
    let apiVersion: Int
    let url: String
    let repositoryUrl: String
    let description: String?
    let authors: [String]
    let tvTypes: [String]
    let language: String?
    let iconUrl: String?
    let fileSize: Int?
    let fileHash: String?
    let status: Int
    let isInstalled: Bool
    let isUpdateAvailable: Bool
    var installationAllowed: Bool? = nil
    var installationBlockedReason: String? = nil
    var tier: String? = nil
    var installationId: String? = nil
    var installedVersion: Int? = nil
    /// "none", "update" or "older_in_catalog".
    var updateState: String? = nil
    var requiresConsent: Bool? = nil

    var catalogID: String { "\(repositoryUrl.utf8.count):\(repositoryUrl)\(internalName)" }
}

struct PluginInstallRequestDto: Encodable, Sendable {
    let repoUrl: String
    let internalName: String
    let pluginUrl: String
    let fileHash: String?
}

/// Body for update / rollback / retry / uninstall (IPC v4).
struct InstallationRequestDto: Encodable, Sendable {
    let installationId: String
}

struct RepoConsentRequestDto: Encodable, Sendable {
    let repoUrl: String
    let allow: Bool
}

struct UpdateAllRequestDto: Encodable, Sendable {
    let repoUrl: String?
}

struct UpdateResultDto: Codable, Sendable, Hashable {
    let installationId: String
    let name: String
    let error: String?
}

struct ExtensionSettingsDto: Codable, Sendable, Hashable {
    var autoUpdate: Bool = false
    var autoUpdateManaged: Bool = false
    var allowCommunityTier: Bool = true
    var allowUserRepositories: Bool = true
    var policyManaged: Bool = false
    var safeMode: Bool = false
    /// Outcome of the engine's last periodic catalog refresh.
    var lastBackgroundRefresh: BackgroundRefreshDto?
    /// Local `.cs3` imports are enabled.
    var developerMode = false
    /// False when an organization policy forbids developer mode.
    var developerModeAllowed = true
}

struct DeveloperInstallRequestDto: Encodable, Sendable {
    let path: String
}

struct BackgroundRefreshDto: Codable, Sendable, Hashable {
    let at: Int64
    let repositories: Int
    var updated: [String] = []
}

struct ExtensionSettingsUpdateDto: Encodable, Sendable {
    var autoUpdate: Bool? = nil
    var developerMode: Bool? = nil
}

struct ProviderEnabledRequestDto: Encodable, Sendable {
    let providerId: String
    let enabled: Bool
}

/// Outcome of registering one repository address: `applied`,
/// `already_present` or `rejected` (with a reason).
struct RepoRegistrationDto: Codable, Sendable, Equatable {
    let url: String
    let status: String
    var reason: String? = nil
}

/// One provider setting in a configuration request.
enum ProviderSettingPatch: Equatable, Sendable {
    case unchanged
    case set(String)
    case clear

    var value: String? { if case .set(let value) = self { return value } else { return nil } }
}

struct PluginConfigRequestDto: Encodable, Sendable {
    let providerId: String
    /// nil = unchanged. Clears are explicit flags, never an absent value.
    let url: String?
    let credentials: String?
    var reset: Bool = false
    var clearUrl: Bool = false
    var clearCredentials: Bool = false

    init(providerId: String, url: ProviderSettingPatch = .unchanged, credentials: ProviderSettingPatch = .unchanged, reset: Bool = false) {
        self.providerId = providerId
        self.url = url.value
        self.credentials = credentials.value
        self.reset = reset
        self.clearUrl = url == .clear
        self.clearCredentials = credentials == .clear
    }
}

struct PluginConfigResponseDto: Codable, Sendable {
    let providerId: String
    let mainUrl: String
    /// The running provider uses the requested settings now.
    let applied: Bool
    let detail: String?
    /// Accepted by the engine; takes effect when the extension next loads.
    var pending: Bool? = nil
    var retryable: Bool? = nil

    /// The engine holds the requested state, live or for the next load.
    var accepted: Bool { applied || pending == true }
}

struct RepoRemoveRequestDto: Encodable, Sendable {
    let repoUrl: String
    let deleteDownloadedPlugins: Bool
}

struct ReposSyncRequestDto: Encodable, Sendable {
    let repoUrl: String
}

struct CompatibilityDto: Codable, Sendable, Hashable {
    let profile: String
    let current: Bool
    var coreCode: [String] = []
    var otherCode: [String] = []
    var truncated: Bool = false

    /// Referenced from the extension's entry or provider code: those paths fail if they run.
    var hasCoreGaps: Bool { !coreCode.isEmpty }
}

/// A provider name two installed extensions both register.
struct SharedProviderNameDto: Codable, Sendable, Hashable {
    let provider: String
    let alsoIn: [String]
}

/// Last outcome of one provider operation stage for the installed version.
struct OperationHealthDto: Codable, Sendable, Hashable {
    let provider: String
    let providerId: String
    let stage: String
    let ok: Bool
    var code: String? = nil
    var message: String? = nil
    let at: Int64
    /// For a failure: the error's class or the missing API, redacted by the engine.
    var cause: String? = nil
    /// For a failure: the error's message, redacted by the engine.
    var detail: String? = nil
    /// For a failure: the extension's last stderr lines, redacted; never saved to disk.
    var stderrTail: [String]? = nil
    var retryable: Bool? = nil
    var remoteStatus: Int? = nil

    var stageLabel: String {
        switch stage {
        case "search": "Search"
        case "home": "Home page"
        case "details": "Details"
        case "links": "Video links"
        default: stage.capitalized
        }
    }
}

struct PluginDto: Codable, Sendable, Identifiable, Hashable {
    let id: String
    let name: String
    let internalName: String
    let version: Int
    let apiVersion: Int
    let language: String?
    let description: String?
    let authors: [String]
    let tvTypes: [String]
    let iconUrl: String?
    let repositoryUrl: String?
    let mainUrl: String?
    let fileSize: Int
    let sha256: String?
    let providers: [String]
    let enabled: Bool
    let verified: Bool
    let lastError: String?
    /// running, starting, disabled, failed, revoked, quarantined or safe_mode (IPC v4).
    var state: String? = nil
    var tier: String? = nil
    var availableVersion: Int? = nil
    var updateAvailable: Bool? = nil
    /// Why the update offered could not start when it was last tried; the installed version stayed.
    var updateError: String? = nil
    var previousVersion: Int? = nil
    var missingFromCatalog: Bool? = nil
    var repositoryPresent: Bool? = nil
    var providerIds: [String]? = nil
    var unsupportedFeatures: [String]? = nil
    /// Android/app APIs the extension references that this Mac engine lacks.
    var compatibility: CompatibilityDto? = nil
    /// `not_started`, `running` or `in_process`.
    var process: String? = nil
    var health: [OperationHealthDto]? = nil
    var verificationMode: String? = nil
    /// Provider names other installed extensions also register.
    var sharedProviderNames: [SharedProviderNameDto]? = nil

    var verificationLabel: String {
        switch verificationMode {
        case "signed_catalog": "Signed catalog"
        case "publisher_digest": "Publisher digest checked"
        case "local_observation": "Downloaded bytes recorded locally"
        case "developer_import": "Local developer import"
        default: verified ? "Signed catalog" : "Publisher verification unknown"
        }
    }

    var runState: String { state ?? (enabled ? "running" : "disabled") }
    /// Registered and usable: running now, or ready to start on first use.
    var isOperational: Bool { runState == "running" || runState == "ready" }
    /// Newest outcome, when it was a failure: the stage the user last saw break.
    var latestFailure: OperationHealthDto? { health?.first.flatMap { $0.ok ? nil : $0 } }
    var isExtractorOnly: Bool { providers.isEmpty }
    /// Hashless installs: the catalog cannot show a republished file, so the user can download and compare.
    var canRecheck: Bool { verificationMode == "local_observation" && updateAvailable != true && repositoryPresent != false }
}

/// Catalog sentinels are not displayable versions; shared by UI and isolated tests.
enum ExtensionVersion {
    static func label(_ version: Int) -> String? { version > 0 ? "v\(version)" : nil }
}

struct PluginEnabledRequestDto: Encodable, Sendable {
    let installationId: String
    let enabled: Bool
}

struct ProviderInfoDto: Codable, Sendable, Hashable, Identifiable {
    let name: String
    /// Stable provider identity (IPC v4).
    var providerId: String? = nil
    var enabled: Bool? = nil
    let plugin: String?
    let mainUrl: String
    let language: String
    let tvTypes: [String]
    let hasMainPage: Bool
    let vpnStatus: String
    var id: String { providerId ?? name }

    var needsVPN: Bool { vpnStatus != "None" }
}

struct ExtensionPreferenceDto: Codable, Sendable, Hashable {
    let key: String
    /// `string`, `boolean`, `int`, `long`, `float` or `string_set`.
    let type: String
    var `default`: String? = nil
    var value: String? = nil
    var values: [String]? = nil
    var isSet: Bool = false

    var typeLabel: String {
        switch type {
        case "string": "Text"
        case "boolean": "On or off"
        case "int", "long": "Whole number"
        case "float": "Number"
        case "string_set": "List, one item per line"
        default: type
        }
    }

    /// The stored value as edited in a text control.
    var editableText: String { type == "string_set" ? (values ?? []).joined(separator: "\n") : (value ?? "") }
}

struct ExtensionPreferencesDto: Codable, Sendable {
    var fields: [ExtensionPreferenceDto] = []
    var truncated: Bool = false
}

struct ExtensionPreferenceUpdateDto: Codable, Sendable, Hashable {
    let key: String
    let value: String?
    let values: [String]?
    let remove: Bool
}

struct ExtensionPreflightRequestDto: Encodable, Sendable {
    let path: String
}

struct PreflightMissingTypeDto: Codable, Sendable, Hashable {
    let type: String
    let role: String
    var isMember: Bool = false
}

struct ExtensionPreflightDto: Codable, Sendable, Hashable {
    let runtimeProfile: String
    let sha256: String
    let fileSizeBytes: Int64
    var name: String? = nil
    var internalName: String? = nil
    var pluginClassName: String? = nil
    var version: Int? = nil
    var apiVersion: Int? = nil
    var language: String? = nil
    var tvTypes: [String] = []
    var dexCount: Int = 0
    var assetCount: Int = 0
    var requiresResources: Bool = false
    var hasResourceTable: Bool = false
    var hasAndroidUi: Bool = false
    var usesWebView: Bool = false
    var androidGraphicsRefs: [String] = []
    var missingHostClassCount: Int = 0
    var missingHostMemberCount: Int = 0
    var missingStartupCount: Int = 0
    var missingProviderCount: Int = 0
    var missingOtherCount: Int = 0
    var missing: [PreflightMissingTypeDto] = []
    var truncated: Bool = false
    var oversizedMethodCount: Int = 0
    var oversizedMethods: [String] = []
    var impossibleReason: String? = nil
    var verdict: String = "compatible"
    var warnings: [String] = []
}

struct WorkerLimitsDto: Codable, Sendable, Hashable {
    let maxRunning: Int
    let overflow: Int
    let runningWorkers: Int
    var physicalMemoryBytes: Int64? = nil
    let maxIdleResidentBytes: Int64
    let idleStopMs: Int64
}

