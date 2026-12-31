# Architecture Specification: CloudStream macOS

## 1. System Overview & Architectural Topology

### Engine connection and shutdown ownership

`AppDelegate.applicationDidFinishLaunching` starts application-scoped engine
observation once. Opening another `WindowGroup` window does not replace its
subscription. `DaemonSupervisor` owns each launch and its output handles until
confirmed exit, coalesces restart requests, and waits for TERM/KILL cleanup
before starting a replacement. Independent ffmpeg transfers survive engine
restart and are stopped during application shutdown. Recovery uses monotonic
deadlines, capped backoff and a finite retry budget; requested safe mode remains
latched until an explicit clear. Sustained health resets the retry budget.

Each main `RootView` owns a `WindowSession` through SwiftUI state. Sidebar
selection, pushed detail coordinates, library filter, progressive search tasks/
results, pending repository presentation and shortcut sheets are private to
that window. Main-window views receive the session through their environment;
Go commands use the focused scene. A weak window/session registry routes
application entry points (Shortcuts and menu-bar actions) to the last active
main window and preserves pending routes before a window exists. Settings and
player-window commands retain their last-main-window target. Closing a window
cancels only its search; engine changes cancel all obsolete searches, but a
search or a title page asked for before the engine is usable waits for it, while
profile activation clears every window's profile-specific navigation. The
shared details cache retains coordinates active in any main window. Player,
connection, downloads and durable stores remain application-scoped.

### Stable media identity foundation

`LibraryIdentity` generates new remote keys from the stable provider ID and
original URL bytes using length framing and SHA-256. Display names are excluded
from identified keys. Search/detail DTO identities, preview constructors and
library writes use the same contract; library/history navigation and Handoff/
deep links carry the provider ID separately from the display name. Older
name-only routes remain readable.

Existing known-provider rows are located by exact provider ID and URL, or by the
same address at another mirror of the provider (`TitleAddress`, ADR-0020).
Before titles get a new identity, a verified SQLite backup of the library is
taken (the newest five of each kind stay). SQLite backup includes committed WAL
contents. One owned SwiftData transaction updates titles, history and playback
preference keys and commits a migration record with legacy aliases and the copy's
path. Repeated migration does not rewrite rows or publish a new version. When it
fails, the library opens as it was and the banner offers a retry; only a store
that can't be read stays shut.

Unknown legacy owners resolve only when the restored catalog contains exactly
one distinct installed provider ID for the saved name. Ambiguous/unavailable
owners remain unchanged. Backup exports use format v2 with identity metadata and
playback timestamps; v1 remains readable with unknown fields kept unknown. Merge
maps incoming references to the local stable owner's key and rejects conflicts.
Explicit reassignment, minimum-OS and per-field chronological merge acceptance
remain separate gates.

The supervisor publishes independent replayable connection snapshots containing
state, endpoint and launch identity, including disconnection. `AppState` consumes
one snapshot stream, rejects superseded snapshots and fences verification,
bootstrap, solver and media tasks by connection generation. `EngineConnection`
is the UI readiness authority: a verified endpoint is distinct from completed
provider restoration and usable services. Only `ready` or `safe_mode` restoration
phases count as complete; an early `idle` phase does not. Credential resend is
awaited and provider-specific failures are reported without blocking healthy
providers. Production downloads await a cancellable connection signal and
receive an actionable terminal recovery error.

Normal quit, SIGTERM and SIGINT share the idempotent `ApplicationShutdown`
coordinator: persist playback, quiesce application tasks/transfers, then stop
owned processes before completing quit. An export of the gallery is stopped too and
gets up to five seconds to remove what it wrote. An ordinary quit asks first when it
would cut a download or a gallery transfer short, or a save failed. A signal-path save failure is recorded while cleanup
continues. Signal-level durable-store acceptance remains a separate test gate.

AppCDS remains optional. Recording uses a private safe-mode worker root and
records jar, JRE modules and archive SHA-256 hashes. Before launch, the client
validates these hashes off the main actor; missing, malformed, oversized,
unsupported or stale metadata disables the archive. Older metadata without an
archive hash requires regeneration and falls back to normal JVM startup.

CloudStream macOS utilizes a **decoupled 3-tier architecture**: a native Apple SwiftUI client, a local headless Kotlin JVM scraping engine, and bundled native UNIX media processing tools (`ffmpeg` and `libmpv`).

```mermaid
graph TD
    subgraph "Native macOS Client (SwiftUI)"
        UI["SwiftUI UI (semantic system colors)"]
        State["App State / Library Store (SwiftData)"]
        ProcMgr["Daemon Process Supervisor (Subprocess Life Cycle)"]
        Player["libmpv Video Player (CAMetalLayer + mpv_render_context)"]
        Downloader["Download Queue Controller (JIT Link Resolver)"]
        WebBridge["WKWebView Anti-Bot Resolver (Cloudflare Bridge)"]
    end

    subgraph "Secure Local IPC (127.0.0.1:<random-port>)"
        Auth["Bearer Token Auth (In-Memory Cryptographic Secret)"]
    end

    subgraph "Headless Scraper Daemon (Kotlin JVM 17)"
        Ktor["Ktor Embedded Server (Netty Engine)"]
        CSCore["CloudStream :library Engine"]
        AndroidStubs["Android API Mock Layer (Context, Base64, Log, Uri)"]
        PluginMgr["Dynamic Plugin Loader (dex2jar Bridge + Cache)"]
        RepoMgr["Repository & SHA-256 Verifier"]
        Sanitizer["URL & Header Sanitizer"]
    end

    subgraph "External Streaming Ecosystem"
        CommunityRepos["CloudStream Community Repos (.cs3)"]
        VideoHosts["Third-Party Video Hosts / CDNs (.m3u8, .mp4)"]
    end

    subgraph "Native Media Worker"
        FFmpeg["Bundled arm64 ffmpeg CLI Binary"]
    end

    UI --> State
    UI --> Player
    UI --> Downloader
    Downloader -->|JIT Link Fetch| Ktor
    Downloader -->|Executes -c copy| FFmpeg
    ProcMgr -->|Spawns & Monitors| Ktor
    UI <-->|JSON REST over HTTP| Ktor
    WebBridge <-->|Solves Cloudflare Challenges| Ktor

    Ktor --> CSCore
    CSCore --> PluginMgr
    PluginMgr --> AndroidStubs
    PluginMgr --> RepoMgr
    RepoMgr -->|Fetch Plugins| CommunityRepos
    CSCore -->|Scrape Links| VideoHosts
    FFmpeg -->|Stream Segments| VideoHosts
    Player -->|Direct Metal Stream| VideoHosts
```

---

## 2. Tier 1: Native macOS Client (Swift 6 & SwiftUI 6)

The frontend is a 100% native macOS application compiled in **Swift 6** using **Xcode 26+** and **SwiftUI**, strictly adhering to Apple’s Human Interface Guidelines and the Apple TV app aesthetic.

### 2.1 Responsibilities
* **Process Supervision:** Launches the Kotlin daemon on application startup on a randomized loopback port; manages health pings (`/health`) and handles graceful shutdown (`SIGTERM`) on quit.
* **Interface:** Home, Search, Library, Downloads, Gallery, Extensions and Settings in a native sidebar window, and a title page with its episodes; [Design.md](Design.md) describes each.
* **Playback:** hosts `libmpv` in an AppKit view on a `CAMetalLayer` (§4.1), with the controls drawn over it.
* **System media:** `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter` show what plays in Control Center and answer the media keys. Picture in Picture is a floating window of the app's own ([ADR-0004](adr/0004-pip-scope.md)).
* **Just-In-Time Download Execution:** Resolves stream links dynamically at the moment of download, invoking the bundled `ffmpeg` binary with custom headers and lossless `-c copy` muxing.
* **Security & Challenge Bridge:** Hosts an offscreen `WKWebView` to execute Cloudflare clearance / anti-bot scripts on behalf of the Kotlin daemon.

### 2.2 Core Modules in Swift

`client/Sources/`, by folder; [Maintenance.md](Maintenance.md) says which type owns what.

| Folder | What is in it |
| :--- | :--- |
| `App/` | The app's entry point, engine launch and recovery (`DaemonSupervisor`, `EngineConnection`), shutdown |
| `Models/` | What is stored (SwiftData) and shown; `Models/IPC` mirrors the engine's messages |
| `Services/` | Work without a view: library, downloads, playback decisions, backup, metadata, subtitles, the local MCP server, updates |
| `ViewModels/` | State shared by views: `AppState`, `WindowSession` for each window, `PlayerViewModel` |
| `UI/` | One folder for each screen; `UI/Components` holds the shared parts and colours |
| `PlayerSupport/` | The C bridge to mpv's render API |

`client/MCPServer/` is the small program AI apps start to reach the local MCP server.

### 2.3 Local Data & Offline Features

Everything the user owns lives on the Mac; nothing below talks to a
service other than the providers themselves.

| Concern | Where | Notes |
| :--- | :--- | :--- |
| Library, favorites, Continue Watching | `StoredMediaItem` (SwiftData) | Title-level resume pointer; `LibraryStore.version` drives UI (ADR-0009) |
| Per-episode history | `EpisodeProgress` | Watched ticks, positions, next-unwatched (ADR-0011) |
| Per-show playback memory | `TitlePlaybackPrefs` | Audio/subtitle language, subtitle delay/speed, marked intro |
| Downloads | `DownloadRecord` (shared store) | Per-Mac, never per-profile; orphaned `.part` files cleaned at launch |
| Profiles | one SwiftData store per profile | ADR-0013 |
| Backup / restore | `Services/Backup/` | Versioned JSON, merge or replace, Android import (all accounts or one), per-profile daily backups scheduled for the life of the app, 7 kept per profile (ADR-0012) |
| Lock | `AppLock` | System owner authentication; covers main window, Settings, menus and links (ADR-0014) |
| Network policy | daemon `NetworkSetup` + `network/` | DoH resolvers, HTTP disk cache; configured via `/settings/network` |
| Offline detection | `ConnectivityMonitor` | Banner; downloads pause and resume automatically |
| Details cache | daemon `ProviderExecutor`, client `DetailsCache` | Engine: 10 min per `(provider, url)`; `⌘R` sends `refresh=1`. Client: an entry is authoritative only for the engine generation, installed-extension generation and provider-settings generation it was loaded under, for 10 min; least recently used entries are evicted; without a usable engine the copy is display-only and is revalidated when one answers |
| Movie and episode history | `EpisodeProgress` (`kind`) | Movies have one row per title under a fixed key; statistics count the rows History shows; deleting a row moves or clears the title's resume pointer in the same transaction |
| Diagnostics | Settings ▸ Diagnostics | `/test/run` provider tester, `/diagnostics` health, redacted log viewer (`~/.cloudstream-macos/logs/daemon.log`, `~/Library/Logs/CloudStreamMac/client.log`); Export Logs… writes one file with the versions, each extension and its last error, the provider tests and the four logs |
| System integration | `Services/System/`, `UI/Navigation/SystemIntegration.swift` | Spotlight index of the library, menu bar extra, Dock menu/badge, Handoff, App Intents, external players (IINA/VLC/mpv/QuickTime), `cloudstreamapp://` routes |

`LibraryStore` owns separate non-autosaving contexts for the active profile's
library and the shared download records. Queries and mutations throw; a failed
read is distinct from a successful empty library. Mutations save only their
owned context, roll back on failure, and count up after commit: `version` counts
changes of titles, history and pages, `downloadsVersion` those of download records
and `galleryVersion` those of the gallery; a save moves only the counters of what
it changed (ADR-0009). Spotlight hears of a new `version` through `versionChanged`
and the Dock badge follows the download service itself, so both also work while no
window is open. Restore
uses a separate transaction context, so it cannot commit or roll back another
operation's pending changes. Views use `readForDisplay` to defer error publication
until after rendering; the main window offers explicit library recovery while
preserving the selected profile. A failed selected-profile startup never displays
or restores into the default profile's data.

Failed playback writes retain the latest position per owned title/episode for
explicit retry. Retried episodes commit in monotonic event order, preserving their
original timestamps. Profile activation and backup refuse to proceed while these
writes remain unsaved. Normal quit flushes after closing playback and offers to
keep the app open if saving fails.

`cloudstreamapp://` routes: `search?q=`, `open?provider=&url=`, `continue`,
`history`, `downloads`; the legacy `cloudstreamapp://<query>` form still
searches. Repository schemes (`cloudstreamrepo://`, `cs3://`, …) add a
repository. All routes are parsed by `DeepLinkRouter` and executed by
`AppState.perform`.

---

## 3. Tier 2: Headless Scraper Daemon (Kotlin JVM)

The backend is a lightweight Kotlin JVM daemon that embeds the CloudStream extension API, built here as the Kotlin/JVM [`:library`](../library) module.

### 3.1 Responsibilities
* **Android API Mock Layer:** Provides pure Java stub implementations of `android.content.Context`, `android.util.Base64`, `android.util.Log`, and `android.net.Uri` so that community `.cs3` plugins run seamlessly on OpenJDK without Android runtime dependencies. Any other Android part an extension names is filled in when it is translated ([ADR 0029](adr/0029-stand-ins.md)).
* **Extension Lifecycle:** `InstallationManager` is the only authority for installing, updating, rolling back, enabling and removing extensions. Committed installation receipts (repository + internal name → installation ID, artifact SHA-256, content-addressed catalog evidence, trust tier) are the only execution authority; see [`repository-signing.md`](repository-signing.md) for the Verified and Community tiers.
* **Search & Extractor Execution:** Executes searches across multiple providers in parallel using Kotlin Coroutines (`Dispatchers.IO`), returning structured metadata.
* **Stream Resolution:** Executes `loadLinks()` for selected media items, resolving direct video URLs, HLS streams, required HTTP request headers, and subtitle tracks.
* **URL Sanitization:** Strips tracking parameters, affiliate tokens, and advertising redirect scripts.

### 3.2 Extension Loading Pipeline
```
[Repository catalog] — Verified: signed root → list digests → artifact digest
        │               Community: exact list bytes + recorded user consent
        ▼ (download, SHA-256 + length check, atomic content-addressed store)
[Committed receipt] (per-installation operation lock; durable commit first)
        │
        ▼ (every load: source re-hashed against the receipt)
[dex2jar translation] (cache keyed by source digest + translation profile;
        │              reused only when its digest matches the receipt)
        ▼
[VerifiedClassLoader] (in-memory verified bytes; :library + Android stubs as parent)
        │
        ▼ (plugin load() into a staged registration, per-installation Context)
[Atomic publication of a generation] (old generation drains, then retires;
                                      its verifier jobs are cancelled)
```
In production every step from translation onward runs in the extension's own **worker** process (ADR-0016): the engine launches `daemon.jar --worker` under a per-worker macOS sandbox profile, sends the committed receipt and the verified artifact path, and registers `RemoteProvider` stubs built from the provider metadata the worker reports (cached in the receipt, so restore starts no worker until the first call). The engine calls the worker over length-prefixed JSON frames on its pipes, enforces hard deadlines (cancel, then kill), reserves up to 8 base worker slots plus 4 bounded overflow slots across startup/running/stopping (a further start waits up to 30 seconds for a slot before a retryable `capacity` failure), releases process slots only on confirmed exit, stops idle ones after 5 minutes, and quarantines an extension after three crashes in an hour. Most tests load an extension in the test's own process; the ones for isolation use real workers. Batch and streaming search share an eight-permit operation limit; streaming disconnects cancel outstanding provider work through the Netty connection-close event.

Startup serves `/health` first, then restores receipts in the background. `BackgroundRefresh` looks every 20 minutes for repositories whose catalog is 6 hours old and syncs those, to apply publisher revocations and automatic updates.

### 3.3 Daemon Endpoints (Ktor HTTP on `127.0.0.1:<port>`)
Every request requires the `Authorization: Bearer <ephemeral_token>` header.

The contract is [`ipc-api.md`](ipc-api.md).

---

## 4. Tier 3: Media Engines (`libmpv` & `ffmpeg`)

### 4.1 Player Pipeline (`libmpv` with Metal presentation)
* **Engine:** embedded `libmpv` linked as `mpv.framework`; SwiftUI hosts an AppKit `MetalVideoView`.
* **Rendering:** The default renderer uses mpv's OpenGL API on a private CGL context to draw into pooled IOSurfaces; Metal presents them on a `CAMetalLayer`. The software render API remains the fallback (`CS_PLAYER_RENDERER=sw`). See [ADR-0019](adr/0019-gpu-render-bridge.md). Frame storage belongs to a render-queue generation; teardown retains that generation until its context and GPU work finish. A main-actor event sink is invalidated before native shutdown, fencing late events.
* **Resource boundary:** `MediaResourcePolicy` accepts provider HTTP(S) URLs with a host and no userinfo/control characters, preserving their original URI spelling. It validates root, playlist, audio and subtitle resources plus request-header syntax before native requests. `PlaybackResource` distinguishes remote resources, closed application-generated EDL plans and explicitly authorized local files. Providers cannot supply pseudo-protocols or claim local authority; selected/downloaded local media and selected subtitle sidecars retain their explicit authorization through reloads. The daemon applies the same validation before URL cleanup and returns terminal `rejected_media_resource` failures without secret URL/header values.
* **Nested access:** libmpv disables configuration/scripts, file autoload and unsafe playlists, and passes a remote protocol whitelist to both lavf demuxing and streaming. Setup fails if a required boundary option is rejected. Local fixtures verify valid HLS, generated playlists/split tracks, local playback, and rejection of remote manifests/redirects referencing local files. External-player recursive confinement and final packaged validation remain remediation gates.
* **Header forwarding:** headers are rejected as a whole if names, control characters, case-insensitive duplicates or connection/framing fields are unsafe. Native HTTP header lists preserve commas using mpv's list API; Referer/User-Agent use their dedicated options. Reload clears previous resource headers. Split streams whose audio needs other headers than the video are read through the engine's relay (see Split streams); downloader inputs carry separate scoped headers.
* **Subtitles:** validated remote `.vtt`/`.srt` resources and explicitly authorized local subtitle files attach after file load, with the existing ASS appearance settings. At most 16 provider subtitles are opened per file, the title's remembered language and the preferred ones first (`SubtitleSelection`); up to 4 more in those languages may join late, and files the user adds don't count. Find Subtitles… searches OpenSubtitles.com (`Services/Subtitles`, [ADR-0032](adr/0032-opensubtitles.md)); a picked file is kept for its film or episode and opened with it again.
* **Sequence:** `PlaybackSequence` is the episode order and edition of one session: the sub/dub edition of the episode that started it, then season/episode, with provider order kept for episodes without coordinates. The details screen builds its order with the same type; next/previous, Up Next, autoplay and prefetch read the session's sequence, never the provider's raw list. An episode opened from a downloaded one, or without a network, plays from its downloaded file when there is one; a stream otherwise goes on streaming.
* **Saved position:** a source that cannot seek to the saved position plays from the start, and nothing is saved until it has played 5 minutes, passed that position, or the user seeks. Moving on from the credits saves the episode as finished, and so does every later save of that session from there on.
* **Split streams:** video and separate audio are merged into one EDL request, and the native player has one request-header set for all of it. A split link is loaded directly only when every audio track would receive the same headers anyway and the video's credentials cannot reach another audio origin. Otherwise the player registers the video and each audio track with the engine's relay (`MediaRelay`, `/media/relay`), each with its own headers, and loads the same EDL with the relay's loopback addresses: the engine fetches every resource with exactly its headers, forwards only the player's byte range, and the player's own header set never leaves this Mac. An audio track without headers of its own inherits the video's, minus credentials when it lives on another origin. The relay belongs to one load: a mirror switch, a new episode, a failure and closing the player revoke it, and a registration that returns after its load was replaced is revoked instead of used. It serves progressive media and rewritten HLS/DASH manifests; if it cannot be set up (no usable engine, capacity) or a manifest cannot be expressed through it, the mirror is skipped and the reason is shown when no other mirror is left. A link that carries credentials (a cookie the provider's session holds for the stream's host, an authorization header) always goes through it, a segment list included. An upstream request belongs to the read that started it and is cancelled when the player disconnects or the session is revoked. After an engine restart the stream is registered again and resumes where it was. Proven end to end with the real engine jar and mpv 0.41 (`scripts/tests/test_media_relay_playback.py`): two files behind different cookies play from a seek, and the audio origin never sees the video's cookie. External players are handed one address, so they are not offered split or encrypted streams.
* **Outcomes:** engine start failures (core, initialization, renderer) are reported separately from a failed file and end the attempt without consuming mirrors. Seek and screenshot commands carry a reply tag: a rejected seek stops the pending-position wait, and a screenshot is announced only after a successful reply and an existing file. A load that produces no first frame within 45 s (extended once while buffering) fails over like any failed mirror.
* **Starting and requests:** a stream with a position begins at the keyframe before it, a few seconds early, with the one jump mpv makes as it opens (`startOptions`, [ADR-0037](adr/0037-one-start-for-each-load.md)): an exact start shows nothing until everything from that keyframe on is downloaded. Files on this Mac, and a quality picked by hand, begin exactly. What loads through FFmpeg is read in one open request; only the servers that slow long requests down are read in 4 MiB requests (`httpStreamOptions(for:)`), because other hosts answer the many requests with 429.
* **Loading single files (ADR-0030):** `MediaLoader` (Services/Playback/Loader) reads MP4, MKV and the like through `URLSession` and hands them to mpv as `csmedia://` streams (`MediaLoaderStream`). `MediaLoader.canRead` says which; the rest, and whatever the loader can't read (`Outcome.stepsAside`), loads through FFmpeg (`MetalVideoView.handleFileError`). mpv's thread waits in `Reader.read`, the transport's queue delivers, one lock guards both. `MediaHosts` keeps what each host allowed. `OpenedFiles` keeps the index of the last files, so that a film opened again needn't load it twice. Its rules are tested against a make-believe host (`MediaLoaderTests`), the whole path by the player test set.
* **Ahead on disk (ADR-0030):** `ReadAheadDisk` says how much disk a video may use, `StreamFit.bufferPlan` how much to keep (ten minutes on disk, one in memory), `MetalVideoView.applyBufferPlan` tells mpv. After a stop, a video goes on with 2 seconds in hand (`StreamFit.resumeSeconds`). `DownloadPace` holds what mpv reports about the download of one load.
* **One source at a time ([ADR-0038](adr/0038-one-source-at-a-time.md)):** the window holds a `PlayerStageView` with the one `MetalVideoView`: loads go in, reports come out. Every change of source or quality is a plain load at the same place, and the user's choices of sound, subtitles, speed and volume hold for the whole session.
* **Which source, and when to leave it:** `SourceChoice` picks the link (first, and after a failure), `GiveUpPolicy` holds every limit. The links of the first second are ranked together and the best starts, sooner when nothing can rank above one ([ADR-0039](adr/0039-one-choice-at-the-start.md)). A source changes by itself only when it fails, doesn't open in time, holds something shorter than the video, or sends nothing for 20 seconds while the video waits (`waitForData`). A slow one stays. Links of a host that didn't deliver come after the others for the rest of the session; a link that a failure jumped over is still tried.
* **Qualities of an HLS stream:** the library hands over a stream whole (`M3u8Helper`), named after its best quality. `HLSScout` reads what it offers before the first picture, also for the next episode that is opened ahead, and `HLSLadder` picks a quality within "Maximum quality" that needs at most 70% of the measured speed. A new connection is measured for up to two seconds while it still speeds up. mpv gets a playlist with only that quality. It stays until the user picks another in the menu, which opens the stream anew at that place with the list in hand. Timeline previews use the lowest one, and a download the one that "Download quality" asks for (`DownloadPolicy.oneQuality`).
* **Timeline previews:** they read through the video's loader, or over a connection of their own where there is none. Either way they need the line, so `updatePreviewPace` fits them to the video in hand: at once from 10 s buffered or with a full buffer, below that only where the pointer rests (0.4 s, or 2 s with under 3 s buffered), and not before the first frame or while the video buffers. Frames already loaded always show.
* **Asking ahead (`TitleWarmup`):** an open title page asks its extension for no links. Play and Continue Watching ask for them at the press, beside the page's own load, and the player takes that search over.
* **Keep-alive:** links carrying `extractorData` start the engine's verifier for the active link; it is stopped on mirror switch, new play, close and failure, and a start that returns after its link was replaced is stopped instead of attached. Start failures retry twice, then the user is told the stream may stop early. Trailers and local files have none.
* **External players:** mpv and IINA receive the same nested-protocol whitelist and `load-unsafe-playlists=no` for remote streams; VLC and QuickTime Player accept no equivalent arguments and apply their own policy to nested resources.

* **Loads are fenced:** every load moves a generation in `MpvEventSink` on the caller's thread; the event queue flushes the outgoing file's queued events under the old generation and discards everything up to the new file's START_FILE (`MpvCore.enqueueLoad`). A replaced file's late error, restart or track list can therefore not be taken for the new file's. The model moves the fence as soon as it commits to another file, also while a relay registers.
* **Live channels (ADR-0022):** the catalogue type decides (`PlaybackKind.catalogue`), never the stream. A live session has no start position, saves no progress and records one visit in history. Seeks are clamped to mpv's cached seekable ranges; Go Live reopens the stream. A stream error, an unexpected end or a stall starts one reconnect with a shared budget (45 s, three loads, one fresh link resolution through IPC v7 `refresh`) that only 30 s of healthy playback refills; a pause defers it. The end of a file closes the player only when the playlist itself says the broadcast is complete (`/media/inspect`).

### 4.2 Downloader Pipeline (JIT resolution, resumable transfers, ffmpeg remux)
* **Admission:** every way into an active transfer passes `drainQueue`: queued items, direct-file resumes and frozen ffmpeg processes alike. A paused remux stays stopped (no SIGCONT) until a global and per-provider slot is free and the network is available. Resume intent, a user pause and a network hold are separate; a user pause during a network hold stays paused on reconnect. Only a pause the user chose is saved as one: a held item, or one waiting for a slot to continue, is saved as queued and goes on after a relaunch. A pause while the transfer is still being prepared drops the run; while a finished HLS file is checked for holes it does nothing, because the next attempt would download everything again. Link resolution that finishes or fails while offline re-queues instead of starting IO or failing.
* **Waiting for room, a drive or the internet:** what concerns the destination or the line is no failure of an item. Before links are asked for, the folder is checked off the main thread (`DownloadPolicy.destinationProblem`): with less than 512 MB free, less than the rest of a file whose size is known, or an external drive that isn't connected, the item is *held* (`QueueItem.isHeld`): it stays in the queue, no site is asked, and one notice for each drive says so. `DirectFileJob` checks again once the host has named the size, before a byte is written, and the watchdog pauses the transfers to a drive that falls below 512 MB; their parts stay. When links or the last source fail and no name can be looked up (`DownloadPolicy.internetWorks`), the whole queue waits (`isInternetHeld`). `lookAgain` runs when a volume is mounted, when the app comes to the front and every minute while something is held, and lets go on what can; Resume, Retry and Download Next do it at once. A hold is saved as queued.
* **Engine down:** an engine that can't be started is not the item's failure. Items waiting for it go back to the queue ("The engine isn’t running"), nothing queued starts, and `AppState` drains the queue when an engine is usable again. Transfers already running need no engine: `DaemonSupervisor` stops them only when the app itself ends. An engine that restarts behind the lock screen becomes usable only after the unlock, because provider credentials are sent back only then; queued downloads wait until that moment, and the restore deadline doesn't run while locked.
* **Queue model:** one structured task per item run (`DownloadService.runItem`), keyed by a generation token. Every completion path checks its token, so a superseded run (cancel → retry, app quit) can never touch a newer attempt. A cancelled run is fully torn down before the item may start again. Concurrency is bounded globally and per provider (Settings ▸ Downloads; defaults 3 and 2). "Download Next" reorders waiting items.
* **Just-In-Time Link Resolution:** links are resolved immediately before the first attempt and **re-resolved** before any retry or mirror failover once older than 2 minutes, so late failovers never start on an expired token. Only an item's first resolution may be answered from the engine's short-lived memory of links; retries, failovers, Retry and stale links ask with `refresh`. Resolution waits for the engine to be bootstrapped (queue restored at launch) and retries transient daemon errors with backoff; `422` (provider missing/disabled) is terminal.
* **Mirror selection:** candidates exclude playlists, torrents/magnets and non-http(s) URLs, and are ordered by the preferred download quality. Encrypted (ClearKey) streams come after all others, because their files play only in CloudStream; one that the user picks goes first. Mirrors are identified by source/name/quality (stable across token rotation). A partial direct file names its mirror, which goes first while it is offered and no other is better.
* **Failure disposition** (`DownloadPolicy`, Android `DownloadStatus` parity): a full disk or a missing drive holds the item (above); other local problems (permission, unavailable folder, missing provider) and a title whose encrypted sources can't be saved fail immediately; transient ones (network, stall, truncation, 5xx/429) retry the same mirror once after re-resolving; mirror-specific ones (403/404, bad media, unsupported protocol, live streams) move to the next mirror. An interruption after at least 1 MiB more of a direct file that can be resumed doesn't use up the retry (at most 20 times in a row). Streams MP4 can't hold are retried once as Matroska.
* **Transfers:**
  - *Direct files* (`VIDEO`, without separate audio) use `DirectFileJob`: HTTP download into `<base>.part`. Resume requires the same mirror/total and a strong ETag or a date validator with sufficient saved clock evidence; the returned validator and complete remaining byte range must match. Missing, weak, ambiguous or changed validators restart. The request forces identity encoding; content-coded bodies are rejected because decoded bytes cannot be spliced by representation offsets. Invalid ranges are cancelled before at most one fresh request, with the prior writer closed before another opens. Streamed bytes cannot exceed the declared total and completion requires exact length plus successful file synchronization. Sidecars retain ownership metadata even when resume is unavailable; recovering an already complete partial requires a validated completion marker. A "direct" link that serves a playlist or manifest is handed to ffmpeg, with `-f hls` for a playlist. Validator semantics follow [RFC 9110 §13.1.5](https://www.rfc-editor.org/rfc/rfc9110.html#section-13.1.5); old insufficient sidecars safely refetch.
  - *Encrypted streams* ([ADR-0031](adr/0031-keyed-downloads.md)) always go through `FFmpegJob`, never `DirectFileJob`. One run reads them with the key that the source gave and writes them encrypted again with the same key (`KeyedDownload`), into MP4 only, so nothing unscrambled reaches the disk. The arguments name files that hold the key. Before the video counts as finished, every track must be encrypted and one picture must open with the key. The key stays in `DownloadKeys` and goes with the download; the player gets it through `DownloadService.savedKey(for:)`.
  - *HLS/DASH and direct video with separate audio* use `FFmpegJob` (bundled ffmpeg, `-c copy`, no re-encode). Each input has its own request headers. A link with any header but those every browser sends (`DownloadPolicy.needsRelay`) is read through the engine's relay and gets none:
  ```bash
  ffmpeg -hide_banner -nostdin -y -loglevel info -progress pipe:1 -nostats \
    -protocol_whitelist http,https,tls,tcp,crypto,httpproxy \
    [HLS: … -seg_max_retry 5] \
    -reconnect 1 -reconnect_streamed 1 -reconnect_on_network_error 1 -reconnect_delay_max 10 \
    -rw_timeout 30000000 -headers "<headers every browser sends>" -referer <ref> -user_agent <ua> \
    -i "<stream.m3u8>" [-i <separate audio> … -map 0:v:0 -map 1:a:0 … -map 0:a?] \
    -c copy -sn -dn -f mp4 "<dir>/<Show>/<Show S1, E1>.part"
  ```
* **Completion:** output is validated (minimum size; ffmpeg's `out_time` against the source's own `Duration`, which catches playlists that die mid-way with exit 0). Segments that ffmpeg skipped or got only in part are counted from its log (`SegmentGapCounter`): with any missing, the same mirror is tried once more, then the others. When none delivers the whole video, a file that lacks at most 5 pieces is kept and the row and the notification say so; with more missing the job stops itself at the piece that decides it, and the download fails. An HLS input without a duration is a live stream: the job stops itself and the download fails with that reason. The record is then saved as `finalizing` with the planned final path and byte count, the part is renamed, and the completed video is committed at once; resume metadata is removed only after that commit. When the final name turns out to be taken, the part is renamed along with the new name before that name is saved. Subtitle sidecars in the user's subtitle language (up to 3, `<base>.<lang>.<ext>`, 5 MiB each enforced while receiving), the notification and the optional library entry follow the committed state and cannot undo it. A subtitle is written only while its video is there. While the app is locked, notifications name neither the title nor the reason. At launch a `finalizing` record is settled from the files: a final file of the recorded size is completed, a finished part is renamed, and anything else (both present, another size, missing) is an explicit failure that overwrites nothing. When its disk is not connected the item is paused, and Resume settles it the same way. A file and a database row cannot be committed together; the journal is what repairs the gap, and it has been exercised by stopping finalization inside the process, not by killing a separate process.
* **What views show:** `DownloadService.files` holds for each finished video whether it is there, its size and whether it has a key. One look off the main thread fills it at launch, after a download or deletion, when a volume comes or goes and when the app comes to the front; `shownRecord`, the Downloads page and the episode rows read only that, so a sleeping disk or a lost share can't stop the app while it draws. `completedRecord` asks the drive and decides whether to play or download.
* **Names:** a destination is free when no file, queue item or completed record has it, compared without case and accent spelling as Mac volumes do. Queueing an episode whose earlier try failed or was cancelled continues that try; a season is saved in one transaction.
* **Deletion:** returns a structured result. A deletion intent is saved before the file is touched and the record is removed only after the video is gone; a refused removal withdraws the intent. A missing file and an unmounted volume are reported separately and neither removes the record; "Remove from List" is an explicit action offered only when the file is really absent. Only `<base>.<lang>.<ext>` subtitles, with no dot in `<lang>` and no video of that name, are deleted with a video; `<base>.<ext>` is offered for playback but is the user's own.
* **Ownership:** a download belongs to the Mac, but records the profile that queued it. The optional library entry is written into that profile's own store when the transfer completes, whichever profile is selected then. If that profile was deleted the download stays and the user is told; records with no owner are filed only by an explicit "Add to Library".
* **Progress:** ffmpeg's `-progress` key/value blocks (one main-actor hop per block) and the source duration from stderr; bytes/Content-Length for direct files. A watchdog stops attempts with no progress for 2 minutes, not counting time the Mac slept.
* **Lifecycle:** idle system sleep is blocked while transfers run; quitting asks for confirmation (not on logout/shutdown), also for a paused streamed download, which would start over, and leaves queue state intact for the next launch. An ffmpeg that outlived a crash of the app and still writes a file of the queue is stopped at the next launch. Extractor links carrying `extractorData` get a daemon-side `extractorVerifierJob` keep-alive for the duration of the attempt (`/links/verify/start|stop`).

---

## 5. Security & Anti-Bot Architecture

### 5.1 Hardened Runtime & Sandboxing
1. **Localhost Isolation:** The Ktor server listens strictly on `127.0.0.1`. It never binds to `0.0.0.0` or public network interfaces.
2. **Ephemeral Cryptographic Token:**
   * When the Swift app launches, it generates a 32-byte cryptographically secure random token (via `SecRandomCopyBytes`).
   * It passes this token to the daemon process on its standard input, never as an argument or in the environment.
   * Every HTTP call from the frontend must include this bearer token; any rogue request from local system processes without the token is rejected with `401 Unauthorized`.
3. **Hardened Runtime Entitlements:**
   * Distributed outside the Mac App Store, as ad-hoc signed community builds that are not notarized.
   * `com.apple.security.cs.allow-jit`: Only the bundled `java` has it. The app itself compiles no code at run time.
   * `com.apple.security.network.client`: Allowed (outbound scraping/streaming).
   * The app and the engine are not App Sandboxed. Each extension runs in its own worker under a deny-by-default sandbox profile that allows writes only to that extension's directory and no reads of user files, engine state or other extensions' data (ADR-0016, [`Security.md`](Security.md)).

### 5.2 The `WKWebView` Fallback Bridge
When a scraper encounters a Cloudflare Turnstile or anti-bot challenge (which throws a 503 or relies on dynamic JavaScript):
1. The Kotlin daemon pauses the worker coroutine and sends an internal event to the Swift app: `{ "taskId": "123", "targetUrl": "..." }`.
2. The Swift app instantiates an offscreen `WKWebView` with a real Safari/WebKit user agent.
3. Once the page successfully executes its scripts and receives the clearance cookie (`cf_clearance`), Swift extracts `WKHTTPCookieStore` cookies.
4. Swift calls `/solve-callback` on the daemon, which injects the cookies into `OkHttp` and completes the scrape seamlessly.

Requests to one site share one attempt, whichever extensions they come from. An attempt whose requests were withdrawn (each letter typed replaces the search) goes on until it is 10 s old, so the next search joins it. An ordinary page without a check ends the attempt after 5 s. A page that still says it is a check (`cf-mitigated: challenge`) after 12 s needs a person: the window offers it (`SiteCheckBanner`), and Answer opens the site's page in a sheet. The app never answers a check for them. Once they pass, `/solve-passed` ends the site's back-off and the clearance is reused for up to 30 minutes. `solve.finished` records what the page was (`check`, `refused`, `ordinary`, `none`).


Provider reassignment for unresolved library entries is an explicit Library card or History row action.
The user selects an installed stable provider ID; display names are presentation
only. Reassignment changes only that unknown remote row, rejects collisions with
another title, and uses the existing verified-store-snapshot and one-save rekey
transaction for title/history/playback preferences and legacy aliases. The dialog
checks profile/store ownership and lock state immediately before the synchronous
commit; an engine generation must have completed bootstrap to supply a current
catalog. Already identified titles and local download entries are excluded. Locking or
changing the active profile/store dismisses the dialog before further input.


Local downloaded media uses `local-download-v2:<download UUID>` as durable
library/playback identity. `StoredMediaItem.downloadRecordID` resolves that
namespace to the shared `DownloadRecord.id`; source provider display names and
filesystem paths do not determine ownership. Downloaded-file playback carries
that UUID and the real destination path, so two files from one provider retain
independent resume/history/settings. Remote provider IDs remain separate.
`markDownloaded` requires a matching completed shared record, and existing local
rows keep their identity when the record's path/display name changes. Backup
exports continue to omit machine-specific local titles and files.

Download origin-profile admission, completion/deletion journals, interruption
and minimum-OS acceptance remain separate pending remediation gates.


Title merge metadata is additive: optional note/rating/favorite/list/resume edit
dates default to nil for old rows. User mutations and automatic list promotion
stamp only their affected fields; a playback tick cannot make an old note newer.
Each field's edits preserve at least millisecond ordering for JSON round trips,
including when the wall clock moves backwards; aggregate lastUpdated is the
maximum applied known edit and never advances from a rejected backup value.
Explicit list removal retains its clear metadata and independent user data.

Portable backup v2 carries these dates. Merge requires a known edit date on both
sides, applies strictly newer values including nil notes, zero ratings, false
favorites and cleared list/resume values, and preserves local values on ties.
Unknown dates are not converted into an invented oldest or import-time date;
local values remain and restore reports the ambiguity. Per-title playback
settings similarly replace as one complete value only when newer, allowing nil
language and intro fields to clear. An imported legacy playback row uses the
internal distant-past sentinel for unknown time, and export translates it to nil.
Version-1 and Android source version is preserved in LibrarySnapshot so Merge
cannot accidentally treat legacy data as v2 edits. Replace applies the requested
snapshot values; known dates remain known and unknown dates remain unknown.

A known-provider backup sharing an old display-name key with an unidentified
local title creates its own canonical row instead of claiming the unknown owner;
incoming history/preferences follow that row. An unidentified backup sharing a
key with an identified legacy title is rejected atomically rather than guessing
ownership. Portable input cannot contain local download namespaces/types and
cannot replace a retained local placeholder through a forged portable ID.
Restore exposes equal-time/unknown-time warnings and an actual failed pre-merge
safety-copy warning. The remaining external restore phases, catalog lifecycle,
history tombstones and per-profile backup scheduler are still separate work.


Profile-sensitive episode checks capture `LibraryStore.ProfileOperationContext`
(the facade, selected context, and profile activation generation) and immutable
candidate values before requesting details. A successful profile activation or
startup suspension invalidates earlier ownership; returning to the same profile
cannot revive old work. Context replacement during restore or identity migration
also invalidates a captured check. Ordinary library edits do not invalidate the
profile generation.

EpisodeUpdateChecker owns scheduled and manual batches, rejects overlapping
runs, and requires usable providers plus connectivity. A scheduled run, like the
background fill of facts (`LibraryMetadataHydrator`), also waits while a video plays
and just after the Mac woke (`AppState.mayUseExtensionsInBackground`); one that was
cut off goes on after two minutes instead of an hour. It rechecks store, engine,
lock authorization, cancellation, and preference state after requests and spacing.
The update targets the captured durable item ID rather than an ID inferred from a
returned provider payload. Locking or switching profiles through AppLock cancels
the batch; generation checks also protect direct store switches. Notification
permission and delivery remain in the owned batch, with ownership checked after
permission and stale delivered/pending requests removed by their unique identifier.
Other profile-sensitive restore and download paths remain separate D03
acceptance work; this check does not certify them.

Spotlight has one ordered writer (`SpotlightIndexer`) for the library domain.
It keeps only the newest desired state, and an OS call that is already running
finishes before its replacement deletes or indexes. Snapshots are values tagged
with the selected-store operation token and library version. The writer rechecks
generation, the Spotlight preference and store ownership after every OS call; an
insertion that became obsolete in flight is followed by domain cleanup. Success
is remembered only after completed current work, so failed, disabled or replaced
work is retried rather than suppressed. While a lock or the setting forbids an index,
the domain is emptied once, not with every change of the library. Profile activation, startup and
preference changes (Settings or restore) invalidate and reschedule. Settings
shows the last failure and offers a retry. Test hosts use an injected backend
and never touch the system index. Live query results, minimum-OS and packaged
behavior are still unverified.


Continue Watching entry points (Home, Dock, menu bar, and Shortcuts) capture a
`LibraryStore.ResumeRequest` synchronously before starting application-owned
work. The request contains values and the selected-store operation token; stale
SwiftData models from a former context cannot be recaptured. A response rechecks
profile ownership, lock epoch, usable engine generation, cancellation, and the
current persisted resume values before invoking playback. Privacy clears,
deletion, or changed resume values during details loading suppress the old intent.
AppLock and successful store activation cancel owned resume tasks. Late failures
are not presented in a newly selected profile.

Continue Watching matches exact episode data before coordinate fallback. The
fallback requires non-nil season and episode and exactly one candidate; ambiguous
editions and unavailable series episodes produce an actionable title-selection
error instead of selecting an arbitrary episode or attempting movie playback.
Player link resolution propagates cancellation from its awaiting caller, and a
cancelled old caller can close only its own playback generation. This leaves
D04’s durable edition/sequence/history work and the broader playback-intent
coordination in R02 pending. Local-download Continue Watching now uses the authorized-local route described
below; Downloads’ direct local playback remains available.


Downloaded Continue Watching bypasses provider details and readiness. The stored
local-download UUID must match a completed shared DownloadRecord and its exact
absolute destination path. A missing record/file, different UUID at the same
path, changed destination, incomplete record, or directory is rejected with an
actionable Downloads error. The check reads one shared record by UUID, then
verifies readability and a regular file; it does not erase or repair metadata
when a volume/file is unavailable.

The native player receives an explicitly authorized local URL and the original
UUID-backed local DetailsDto, preserving independent profile resume/preferences
and optional subtitle sidecars. Legacy episode metadata on a downloaded entry
cannot trigger provider/episode resolution. Local requests still require the
captured profile/lock/cancellation/current-resume authorization, but engine
unavailability/replacement alone does not invalidate local playback. Conversely,
a provider details response cannot claim type Download or an application-owned
local download UUID to acquire this privilege. Remote movie resume retains its
provider lookup and stored position.


## Remote artwork and sidecars

`BoundedHTTPResource` loads small remote bodies with a per-request delegate:
an oversized declared length is refused before the body, the load is cancelled
when received (decoded) bytes pass the budget, redirects must stay valid
HTTP(S), and request headers are dropped when a redirect changes origin.
Artwork has a 32 MiB response budget, a MIME check, a 64-megapixel source limit
checked before any pixel buffer exists, and is decoded to at most 2560 px on
its long side with ImageIO. Six network loads run at once; the cache key
includes the request headers that select the response. A rejected poster or
sidecar is simply absent; it never fails playback or a completed download.

Memory is bounded at three points. A load keeps its turn until its image is
decoded, so at most six response bodies from the network (and six from the
disk cache, which has its own turns) are held. Decoding shares a budget of 24
million source pixels across all loads — about 96 MB, a dozen 1080p backdrops
or two 12-megapixel ones at once; a larger image is decoded alone. The memory
cache keeps its own account of 256 MB (128 MB on a Mac with less than 12 GB)
and evicts oldest-first, because `NSCache` treats its cost limit as a hint.
Core Animation keeps a second copy of every picture it has drawn while the
picture lives, so the app's footprint grows by twice that account. Measured with 24 simultaneous
4000x3000 JPEGs of 10 MB each (Debug, development Mac): peak process growth
went from 914 MB (decodes unbounded) to 502 MB, 328 MB of it retained by the
cache and the test itself, with no change in total time.

## Provider settings

A provider's address and credential are each unchanged, set or cleared, in the
request, the engine and the worker. The client applies them as one small
transaction with the Keychain: a new credential keeps the previous Keychain
value until the engine accepts it; a clear removes the Keychain value first and
never restores it, and if the engine cannot drop its in-memory copy the engine
is restarted. A running extension that does not accept a change is stopped, so
it can only restart with the committed settings.

A worker receives its providers' settings at every start from the settings
themselves, not from a list of provider names: a worker restarted in the
session in which its extension was installed used to start without them. With
a compiled fixture provider that reports its live address and credential
(`WorkerCredentialTest`), set, replace and clear are confirmed inside one
running worker process, across restarts, and for a frozen worker, which is
stopped and killed and restarts without the secret.

Anti-bot retries merge cookies by name on the same request: the provider's own
cookies stay and only the cookies the solver returned are replaced. Solver
cookies are cached per origin; a provider's login cookie is never cached.

## Engine logs and the smoke launch

The engine's stdout and stderr files are appended, never overwritten. Each
launch writes a start marker and an exit marker with its own identifier and
exit status; a file over 2 MiB becomes `<name>.1` before the next launch.
Diagnostics shows and exports them with the same redaction as the other logs.

`scripts/smoke_launch.sh` launches one built app with a private temporary
root. The app itself publishes which engine process it owns and how far that
engine's verified connection has come (`CS_SMOKE_STATUS_FILE`, honoured only in
an isolated launch). The script requires a usable engine that is a child of the
launched app, the player prerequisites, a second of a small video played by the
app's own player, a page's script run by its web view, a bounded quit of both
processes and the launch markers, and exits nonzero otherwise. It signals only the app it
started and that app's children.

## Build and publication

`dist` has one writer, `scripts/publish_artifact.sh`. Build scripts
produce a private candidate, sign it (`sign_bundle`), verify it
(`verify_bundle`: signatures, native closure, minimum macOS, entry points) and
only then publish. The publisher copies the candidate into
`dist/generations/<buildID>`, verifies the copy and switches the `dist/current`
symlink with one rename; `dist/CloudStream.app`, `CloudStream.dmg` and
`BUILD_INFO.json` are links through `current`. A failed build leaves the last
generation in place and concurrent publishers are serialized by a lock. Xcode
builds no longer copy anything to `dist`.

`scripts/verify_macho_closure.py` resolves every load command of every Mach-O
in a bundle (absolute, `@rpath`, `@loader_path`, `@executable_path`) and fails
on anything unresolved or outside the bundle, on a run path that leaves it, on a
wrong architecture and on a newer minimum macOS. `scripts/stage_media.py`
stages ffmpeg and libmpv with that rule, removes outside run paths, runs the
staged ffmpeg and writes `media-manifest.json`; staged media is trusted only
when that manifest matches its sources. `bundle_runtime.sh` applies the same
check to the jlink image and writes `tools/runtime-provenance.json`.

Builds are signed ad hoc. A disk image must be portable: it loads only from its
own bundle, or packaging fails. An app built for this Mac alone may be
"not-portable" (it then says so in `BUILD_INFO.json`). A JDK built against a
package manager's libraries (Homebrew OpenJDK links `java.desktop` against
`/opt/homebrew`) can't produce a portable build; a vendor JDK is required.

The daemon's packed dependency graph is locked in `engine/gradle.lockfile`;
the media stack is pinned by tag and commit and records
`media-provenance.json`; its build tools are pinned in
`scripts/media-build-requirements.txt`. Two clean builds of the daemon jar
from the same sources are byte-identical; an incrementally compiled jar is
not. A release is built from a fresh checkout, so it is always a clean build.
`scripts/dependency_report.py` reports licences and known advisories for the
packed versions; decisions on advisories are recorded in
`engine/advisory-triage.json` and explained in
[Dependency-Review.md](Dependency-Review.md).

## Library availability and restore

Playback progress recorded while the selected profile's store cannot be
opened is kept in memory for that store, coalesced to the latest position per
title and episode, and reported as unsaved. It is written when that same store
opens and is never written to another profile; it is lost if the app quits
first.

A restore runs its single transaction on a background context
(`importSnapshotInBackground`), so the app stays responsive: 10,000 titles
with 50,000 history rows take about twelve seconds in a Release build. Until
it commits, that profile's library refuses other writes, profile switches and
identity changes with "A restore is still being applied"; reads answer with
the state before the restore; playback positions are kept and saved onto the
restored library afterwards. Settings shows "Restoring…" and disables Import
and Export meanwhile.

Titles saved before provider identity was recorded are matched against the
installed providers when an engine becomes usable and again whenever the
installed providers change, so installing the one provider a title can belong
to binds it without a relaunch. A title whose recorded installation is no
longer installed (removed, or reinstalled under a new identity) is never
rebound by name; Library and History offer "Choose Provider…" for it, which
rekeys the title with its notes, history and playback settings.

## Idle behavior

The two bridge polls (anti-bot solve, web-view media) run at full speed (2 s,
0.5 s) while a request to the engine is in flight or finished less than 20 s
ago, and at 6 s and 3 s otherwise. Measured on the development Mac with an
isolated launch and no extensions: about 1.0 % (app) and 1.4 % (engine) CPU
before, about 0.3 % and 0.5 % after (final Release build). Idle memory was
sampled twice with different results for the app (about 150 MB and about 51 MB)
and about 73 MB for the engine; against the 160 MB budget in Rules.md that is
unresolved and needs a controlled measurement.
