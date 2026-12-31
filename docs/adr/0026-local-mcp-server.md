# ADR-0026: Opt-in local MCP server

**Status:** Accepted (Phase 1 implemented; Phases 2–3 tracked as follow-ups). 2026-12-20.

## Context

Issue #67 proposes an opt-in local Model Context Protocol (MCP) server so any MCP-compatible AI client (Claude Desktop, Cursor, Antigravity, or a generic stdio client) can inspect and manage CloudStream-macOS safely through the application's own APIs instead of external scripts or direct SQLite access.

The project already enforces strict boundaries:
- **Loopback-only (`127.0.0.1`, SEC-01)** with DNS-rebinding `Host` checks.
- **No static or hardcoded secrets (SEC-02)**; ephemeral or user-approved scoped authentication only.
- **Zero telemetry (SEC-03)**.
- **Package size budgets (`docs/Rules.md` §3):** uncompressed `.app` < 180 MB, compressed `.dmg` < 95 MB. No Node.js, Electron, or Python runtime may be bundled.
- **Single-writer persistence:** all library mutations must go through `LibraryStore` so SwiftData transactions, WAL state, `IdentityRecovery` snapshots, and field-level merge timestamps remain authoritative. Never expose raw SQLite.
- **Sandboxed extensions & trust invariants:** never bypass repository signing/TOFU verification, Community consent, managed organization policy, Developer Mode gating, or per-extension worker isolation.

## Decision

### 1. Transport & Packaging

We evaluate three packaging options against the size budget, startup latency, and ownership of state:

| Option | Pros | Cons |
|---|---|---|
| Bundled Node.js / Python runtime | Official SDKs available | Violates size budgets (+60–120 MB) and adds runtime maintenance surface |
| Kotlin `--mcp` subcommand in `daemon.jar` | Reuses `CompatibilityAssessment` and `Dex2jar` directly | Cannot access `LibraryStore` (SwiftData), `PlayerViewModel`, or `AppLock` without calling back into the app; spawns a ~50 MB JVM just to relay stdio |
| **Swift CLI (`cloudstream-mcp`) + opt-in app-hosted loopback bridge (chosen)** | Tiny binary (~200 KB), <15 ms startup, ~4 MB RAM, zero external dependencies, pure Foundation/Darwin, direct typed access to `LibraryStore`, `PlayerViewModel`, `AppLock`, and native macOS confirmation dialogs via the running app's loopback bridge | Engine-side static `.cs3` inspection requires a small additive daemon endpoint (`POST /extensions/preflight`) plus `GET /workers/limits` |

**Chosen architecture:**
1. **`CloudStream.app/Contents/MacOS/cloudstream-mcp`** — a tiny Swift 6 command-line executable implementing MCP over line-delimited JSON-RPC 2.0 on `stdin`/`stdout` (zero extra entitlements, signed under Hardened Runtime). It never touches SQLite, Keychain secrets, or the engine's raw bearer token directly.
2. **App-hosted loopback MCP bridge (`MCPBridgeService`)** — disabled by default (the `mcp.enabled` preference is false). When enabled in **Settings → Advanced → AI / MCP**, it binds strictly to `127.0.0.1` on an ephemeral port using `NWListener`, writes **only** `{ "port": N, "version": 1, "pid": P }` to `~/.cloudstream-macos/mcp/bridge.json` (mode `0600` in a `0700` directory — never the token), and serves `POST /mcp/call`. (Amended: `cloudstream-mcp` answers `tools/list` from the catalogue built into it, so there is no route for it.) It also serves the Streamable HTTP MCP endpoint `POST /mcp` behind the same gates, for clients that connect by URL, and remembers its port so that address survives restarts. Both transports speak the handshake-based revisions (`2024-11-05` to `2025-11-25`) and the stateless `2026-07-28` (`server/discover`, version in `_meta`), so any MCP client can connect; Settings writes the setup for the common ones.
3. **Engine IPC stays compatible with `ipcVersion: 7`** — we add two strictly additive read-only endpoints in `ExtensionRoutes.kt`:
   - `GET /workers/limits` — reports RAM-derived worker-pool caps (`WorkerPool.limitsFor`), overflow, warm-worker count, physical memory, and idle stop limits.
   - `POST /extensions/preflight` — static `.cs3` inspection against `RuntimeProfile` using `TranslationGuard.scan`, `Dex2jar`, and `CompatibilityAssessment.assess` **without loading, initializing, or executing any extension code**. Strict path, symlink, file-size (32 MiB), and zip-expansion (64 MiB) limits apply. The engine only reads the file; the translation runs in a short-lived JVM of its own (`daemon.jar --preflight`: 512 MiB heap, the worker sandbox with no network, 40 s, one at a time), because translating DEX inside the engine's small heap could stop it.

### 2. Three-Tier Permission Model

MCP is **disabled by default**. Once enabled by the user:

- **Tier 1 — Read-only** (auto-allowed while MCP is enabled and app is unlocked):
  - `library_summary`, `library_search`, `library_get_title`, `library_list_pages`, `library_list_unresolved`, `library_find_duplicates`, `gallery_list`
  - `extensions_list`, `extensions_health`, `extensions_worker_limits`, `repos_list`
  - `library_history`, `repo_catalog`, `player_status`
  - `library_analytics` (1.5.0); `gallery_list` gives each image's local path; `extensions_health` gives a failed stage's redacted cause, message and the extension's last stderr lines (kept in the engine's memory only, never in its saved health file), and is labelled `extension_output`, untrusted
  - `extension_preflight` (static `.cs3` inspection; never executes extension code)
  - `search_providers`, `title_details`
- **Tier 2 — Reversible writes** (dry-run/preview by default; applies only when `dryRun: false` and either the user enabled the **Auto-approve reversible changes** toggle in Settings or approves the native confirmation prompt):
  - `library_set_status`, `library_set_rating`, `library_set_favorite`, `library_update_note`
  - `library_page_add`, `library_page_remove`
  - `library_reassign_or_merge` (routes through `LibraryStore` native transaction and `IdentityRecovery` snapshot rules)
  - `extension_set_enabled` (warns when enabling would exceed the Mac's RAM-based worker pool cap from `WorkerPool.limitsFor`)
  - `player_control` (play/pause, seek, next/previous episode, close)
  - Added in 1.5.0: `library_add` (deduplicates by provider address, reports same title and year), `library_page_create`, `library_page_rename`, `library_page_reorder` (order kept on the entries, `LibraryPageEntry.sortPosition`), episode entries in `library_page_add`/`library_page_remove`, scene notes in `library_update_note` (`StoredMediaItem.sceneNotesData`, carried by merges and backups), `player_open`, `gallery_update_still` and `gallery_capture_frame`. Each writes a verified `SQLiteRecoverySnapshot` of the profile's store to `IdentityRecovery` before changing it (reason `mcp-<tool>`, newest ten kept) and changes nothing if that copy fails.
- **Tier 3 — High-trust actions** (**always** require an explicit native in-app user click confirmation sheet/alert; AI clients cannot self-approve via parameters or toggles):
  - `repo_add`, `repo_consent`, `repo_remove`, `repo_sync`
  - `extension_install`, `extension_uninstall`, `extension_update`
  - `library_delete` / history wipe
  - Planned (Phase 3): Developer Mode loop `dev_extension_scaffold`, `dev_extension_check`, `dev_extension_install`, additionally gated behind **Settings → Advanced → Developer mode** and sandboxed workers
  - The prompt names the repository, extension or titles involved, is serialised (one at a time), defaults to Cancel and counts as Cancel after 120 s. After the click the bridge checks again that the app did not lock and the profile did not change (`AppLock.generation`), the token did not change, MCP is still on and the client is still there. An auto-approved change, the answer of a read tool and a preview are checked the same way, and a tool that asked a provider first is checked before it reads the library again, because the engine may have taken long to answer.
  - A closed connection withdraws its call. The bridge keeps one read open while a request is worked on, so a client that timed out or was stopped can't have its change approved later (and then made twice by its retry). A client that only stops sending counts as gone. `notifications/cancelled` over `POST /mcp` does the same for the one running call with that token and request ID.
  - `extension_install` takes the download URL and digest from the repository catalog, never from the caller; the engine verifies consent, signing and the digest again.
- **Addresses the assistant made up** (`title_details`, `library_add`): a provider address is opened without a question only when CloudStream gave it out itself (search results, library titles, earlier answers in this run). Any other one is shown to the user first, whatever the auto-approve setting, because opening an address tells the site what is in it.

### 3. Authentication, Pairing, Rate Limits, and Audit Log

- **Scoped per-client bearer token:** generated with 32 bytes from `SecRandomCopyBytes` (64 lowercase hex chars), stored in the Keychain via `GenericPasswordKeychain` (never in `UserDefaults`, never logged, never written to `bridge.json`). Users copy the generated client config snippet from **Settings → Advanced → AI / MCP** and may rotate or revoke the token at any time (taking effect immediately). A token that macOS doesn't let the app read (a denied Keychain question) is not replaced: the server stays off and Settings says so, until it is turned off and on again or the user makes a new token.
- **Never reuses the engine token:** `cloudstream-mcp` authenticates only to the app's MCP bridge with the MCP client token (via `CLOUDSTREAM_MCP_TOKEN` environment variable or `--token-stdin`). The engine's ephemeral IPC token stays strictly between `DaemonSupervisor` and `daemon.jar`.
- **Constant-time comparison** on every bridge request.
- **DNS-rebinding & CSRF defence:** requests without a loopback `Host` header (`127.0.0.1`, `localhost`, `[::1]`, optional valid port) or carrying a non-loopback `Origin` header are rejected with `403 Forbidden` before token evaluation.
- **AppLock enforcement:** while `AppLock.shared.isLocked` is true, every bridge tool request returns `423 Locked`.
- **Bounds & timeouts:**
  - Max stdio JSON-RPC line: 1 MiB.
  - Max HTTP bridge request body: 256 KiB.
  - Max HTTP bridge response body: 2 MiB (truncated cleanly if larger).
  - Max HTTP headers: 16 KiB; at most 8 concurrent bridge connections; a request must arrive within 10 s; chunked bodies are refused.
  - Tool call timeout: 45 s for reads, 90 s for `extension_preflight`, 210 s for calls that may wait on a confirmation.
  - Token-bucket rate limiter (`MCPRateLimiter`): separate buckets for read (60 burst, 20/s refill), write (20 burst, 5/s refill), and high-trust (6 burst, 0.2/s refill), plus a `network` bucket (8 burst, 0.5/s) for tools that reach provider or repository hosts, so runaway loops cannot DoS the app or providers.
- **Redacted audit log (`MCPAuditLog`):** bounded ring buffer (last 500 entries) persisted in memory (and viewable in **Settings → Advanced → AI / MCP**). Records only `timestamp`, `tool`, `tier`, `outcome` (`ok`, `dry_run`, `denied`, `error`, `rate_limited`, `locked`), `clientId` (short non-secret fingerprint prefix), and `durationMs`. Never records tokens, cookies, notes, full URLs, or response payloads.

### 4. Threat Model

| Threat | Mitigation |
|---|---|
| **Prompt injection via scraped plots, titles, or extension descriptions** | Every tool result returning external/provider/catalog strings, library titles included (they were scraped from providers), wraps them inside an explicit untrusted-data envelope (`untrusted: true`, `dataOrigin: "provider" \| "catalog" \| "user_library"`); only `system` data is trusted. Even if an injected string instructs the AI to call `repo_add`, `extension_install`, or `library_delete`, Tier 3 tools **always** block on a native macOS user-click confirmation dialog displaying the exact action and target. |
| **Library text or notes sent out through a provider address** (an injected instruction makes the assistant call `title_details` with `https://site/?q=<notes>`) | Addresses CloudStream did not give out are confirmed by the user, who sees the address; a preview opens nothing. Accepted residual: the text of a `search_providers` query, one line of at most 200 characters, reaches every searched provider without a question, because asking for each search would make the tool useless. |
| **Malicious `.cs3` archives passed to `extension_preflight`** | No class is ever loaded, initialized, or executed. Strict file validation (`isAbsolute`, `.cs3` suffix, regular file, `NOFOLLOW_LINKS`, ≤ 32 MiB), zip entry caps (≤ 32 MiB per entry, ≤ 64 MiB total expanded, ≤ 20,000 entries, ≤ 64 DEX files, ≤ 4,096 assets, ≤ 20,000 classes, `manifest.json` ≤ 64 KiB), manifest text bounded and never quoted back in errors, and the work done in a separate sandboxed JVM with no network, its own heap and a time limit, its temporary home deleted afterwards. |
| **Runaway tool loops / accidental worker-pool exhaustion** | Per-tier token-bucket rate limits; `extension_set_enabled` checks `GET /workers/limits` and returns a structured warning when enabled extensions exceed `maxRunning` (RAM-derived cap); Tier 2 writes support `dryRun` preview. |
| **Browser DNS rebinding / cross-origin local probing** | `NWListener` binds strictly to `127.0.0.1`; `Host` allowlist (`127.0.0.1`, `localhost`, `[::1]`) and `Origin` rejection run before routing; bearer token required on every request. |
| **Secrets exposure** | Bridge never exposes raw cookies, `WKWebView` session state, `ProviderCredentialStore` values, `daemon.jar` bearer token, or Keychain entries. Audit log records metadata only. |
| **Unauthorized local process** | Off by default; scoped token stored in Keychain (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`); revocable/rotatable from Settings; `bridge.json` is `0600` in a `0700` directory and contains no secret. A program that takes the remembered port while CloudStream is closed can receive the token of an app set up with the URL: Settings then says that the port was taken and suggests a new token until it is rotated or revoked. It is not rotated by itself, because a quick relaunch can find the port busy too and every client would break. The command setup is not affected: it reads the port from `bridge.json`. |
| **Raw SQLite corruption** | Bridge never reads or writes `.store` files directly; every library operation routes through `LibraryStore` on `@MainActor`. |

## Phasing

- **Protocol:** MCP `2025-06-18`, `2025-03-26` and `2024-11-05` are negotiated in `initialize`. A tool that cannot run (app closed, locked, token revoked) answers with `isError: true` rather than a JSON-RPC error, and `tools/list` falls back to the catalog bundled with the executable (`MCPToolCatalog`) so clients still see the tools while CloudStream is closed. Cancelled calls get no response and can't be approved afterwards.

- **Phase 1 (this change):**
  - ADR-0026 and `docs/mcp-api.md` (with ready-to-copy client configs).
  - Engine additive endpoints: `GET /workers/limits` and `POST /extensions/preflight` (with full Kotlin unit tests).
  - Swift MCP protocol core, `cloudstream-mcp` stdio CLI binary, `MCPBridgeService`, `MCPSecurity` (Keychain token, `Host`/`Origin` check, rate limits, redacted audit log, native confirmation gate), and **Settings → Advanced → AI / MCP** UI.
  - All Tier 1 read-only tools (library, gallery, extensions, repos, worker limits, static preflight, search, title details).
  - All Tier 2 reversible tools (`library_set_status`, `library_set_rating`, `library_set_favorite`, `library_update_note`, `library_page_add`, `library_page_remove`, `library_reassign_or_merge`, `extension_set_enabled`, `player_control`) with `dryRun` preview support; `player_status`, `library_history` and `repo_catalog` are read-only.
  - Tier 3 repository/extension lifecycle and library deletion tools (`repo_add`, `repo_consent`, `repo_remove`, `repo_sync`, `extension_install`, `extension_uninstall`, `extension_update`, `library_delete`), strictly gated behind mandatory native in-app confirmation with no self-approval bypass.
- **Phase 2 (follow-up PR):**
  - Sandboxed `catalog_compat_run` wrapper integration and extended batch diagnostics.
- **Phase 3 (follow-up PR):**
  - Developer Mode authoring loop (`dev_extension_scaffold`, `dev_extension_check`, `dev_extension_install`) gated behind existing Developer Mode + sandboxed workers.

## Consequences

- Zero impact on users who leave MCP off (no listener socket is bound when disabled).
- Minimal bundle size impact (~200 KB Swift binary; zero new dependencies in `engine/gradle.lockfile` or `client/`).
- No changes to `ipcVersion` (remains `7`).
- `scripts/lib_artifact.sh` signs and verifies `Contents/MacOS/cloudstream-mcp` under Hardened Runtime without extra entitlements.
