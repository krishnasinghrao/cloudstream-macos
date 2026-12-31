# Engineering & Security Rules: CloudStream macOS

## 1. How work is done here

[AGENTS.md](../AGENTS.md) holds the rules for branches, commits, names, tests and
the changelog, for people and AI tools alike; [AI-POLICY.md](../AI-POLICY.md)
says what is expected of work done with an AI. This page holds the engineering
rules and budgets.

---

## 2. "Fort Knox" Security & Integrity Invariants (Non-Negotiable)

[Security.md](Security.md) says where the code enforces each of these, and lists the newer ones (SEC-09, SEC-10).

### 2.1 Network & Isolation Invariants
* **Invariant SEC-01 (Loopback Binding Only):** The Kotlin scraper daemon must strictly bind to `127.0.0.1`. Binding to `0.0.0.0` or any external network interface is strictly prohibited.
* **Invariant SEC-02 (Mandatory Ephemeral Authentication):** Every internal IPC HTTP endpoint (except `/health`, and reads of a relay resource by its 256-bit id) must require the `Authorization: Bearer <token>` header. The token must be generated via secure cryptographic random bytes on each app startup and never written to persistent disk.
* **Invariant SEC-03 (Zero Telemetry & Analytics):** No third-party analytics SDKs, crash trackers, or telemetry beacons (Firebase, Sentry, Mixpanel, Google Analytics) are permitted. All debugging logs remain strictly local.
* **Invariant SEC-04 (URL Sanitization Gate):** All scraped URLs must pass through the `URLSanitizer` before being loaded by `libmpv` or `ffmpeg`. Marketing parameters (`utm_*`, click IDs such as `fbclid`) must be stripped; nothing else, since a CDN may sign over it.

### 2.2 Security Architecture & Distribution Invariants
* **Invariant SEC-05 (Hardened Runtime):** Because the app bundles companion binaries (`ffmpeg` and a stripped JRE `java`), the app runs under Apple’s **Hardened Runtime** and outside the Mac App Store sandbox. Releases are ad-hoc signed community builds, not notarized (see Releasing in [Maintenance](Maintenance.md)). Outbound networking is allowed for scraping; user disk writes are strictly confined to the user-chosen download directory.
* **Invariant SEC-06 (Filesystem Restriction):** An extension writes only to its own folder; the macOS sandbox around its worker process enforces it. The engine writes only below its own data root (`~/.cloudstream-macos`).
* **Invariant SEC-07 (Extension Verification):** No plugin (`.cs3`) is loaded unless its bytes match the SHA-256 in its installation receipt. A signed repository is checked down from its key; one that isn't signed needs the user's consent.
* **Invariant SEC-08 (Android Mock / Stub Isolation):** The daemon must provide a dedicated, pure-Java Android API Mock Layer on the JVM classpath (`Context`, `Base64`, `Log`, `Uri`) to ensure community `.cs3` plugins execute reliably without throwing `NoClassDefFoundError`.

---

## 3. Performance & Resource Budgets

The goals, and what was last measured. A change must not make a measured number
clearly worse; where a goal isn't met or was never measured, the table says so
rather than claiming it.

| Metric | Goal | Last measured |
| :--- | :--- | :--- |
| **App bundle** | `< 180 MB` | 159.3 MB (31 December 2026). CI fails a package over the goal |
| **DMG** | `< 95 MB` | 85.1 MB (31 December 2026). CI fails a package over the goal |
| **First picture of a stream** | half within 4 s, 9 of 10 within 8 s | Before 1.7.0: half within 6.2 s, a quarter over 12.1 s, and 30 % of starts without a picture (one user's log, 16 to 25 December 2026). Not yet measured with 1.8.0: `scripts/start_report.py` reads it from `client.log` |
| **Idle CPU** | `< 0.5%` for each process | About 0.1 % (app) and 0.2 % (engine), without extensions: on Home, minimized, hidden, with a paused video and after one (the build of 31 December 2026 on GitHub's Mac). CI fails a package that is far over it (`scripts/idle_cost.py`) |
| **Idle memory** | `< 160 MB`, app and engine together, without extensions | 100 MB on Home: 43 for the app, 57 for the engine (31 December 2026, GitHub's Mac, an empty library). A running extension adds a process of 260 to 360 MB, which is why each stops after five minutes without use. CI fails a package that holds over 150 MB on Home |
| **App window** | `< 200 ms` to the first window with the saved library | Not measured from the click |
| **Engine ready** | `< 1,200 ms` to the first `/health` answer | Not yet measured on a user's Mac: `engine.answered` in `client.log` has it, counted from the app's start |
| **4K playback, downloads** | `< 2.5%` CPU for 4K HEVC with hardware decoding, `< 1.0%` for a download that ffmpeg copies | Not measured: GitHub's Macs have no hardware decoding |

Decoded artwork counts against the idle RAM budget only after macOS reports memory pressure: the cache keeps up to 256 MB while the app is in use, trims to 128 MB when the app is in the background (half of each on a Mac with less than 12 GB, because Core Animation holds a second copy of every drawn picture), and to 48 MB under memory pressure. Card-sized thumbnails on disk make the trimmed artwork cheap to bring back.

---

## 4. Code Architecture & Modularity Standards

### 4.1 Swift 6 & Xcode 26+ Standards (Apple's Latest Toolkits)
* **Toolchain & Language Mode:** Target **Xcode 26+** with **Swift 6 language mode**. Strict concurrency checking (`SWIFT_STRICT_CONCURRENCY = complete`) is enforced. Code must be 100% data-race safe with complete `@MainActor`, `Sendable`, and actor isolation.
* **Modern State & Persistence:** Use Apple's **Observation framework** (`@Observable`) for UI state and **SwiftData** (`@Model`, `@Query`, `ModelContainer`) for local library and history persistence. Legacy `ObservableObject`, `@Published`, and Core Data `.xcdatamodeld` are strictly forbidden.
* **SwiftUI Shelves & Feedback (as implemented):**
  - **Fluid Shelves:** shelves are plain `ScrollView` + `LazyHStack`; cards highlight on hover with a background/border change (no scale jump to clip — `.scrollClipDisabled()` is therefore not needed). `.scrollTargetBehavior(.viewAligned)` snapping is not used.
  - **Dynamic Atmosphere:** category/search cards use semantic system colors (`Color.cardSurface`, `Color.hoverFill` — ADR-0010); `MeshGradient` is not used.
  - **Micro-Animations:** hover state changes animate via `withAnimation`/`.animation`; `.symbolEffect(.bounce/.pulse)` is not used.
* **macOS System Media Integration:**
  - **Control Center & Media Keys:** Integrate with `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter` so hardware keyboard media keys (Play/Pause, Seek, Next) and macOS Control Center widgets sync seamlessly with `libmpv`.
  - **Picture-in-Picture:** per [ADR-0004](adr/0004-pip-scope.md), PiP is a detachable floating mini-window hosting the Metal viewport — `AVPictureInPictureController` is not usable with mpv's render API.
* **Rendering:** per [ADR-0019](adr/0019-gpu-render-bridge.md), video renders through `CAMetalLayer` + `mpv_render_context`. The default OpenGL context draws into IOSurfaces shared with Metal; the software context is the fallback. VideoToolbox keeps hardware decoding. OpenGL usage stays confined to the C bridge required by libmpv's render API.

### 4.2 Kotlin JVM Daemon Standards
* **Pure JVM Runtime:** The daemon runs on standard OpenJDK 17, using this repository's `:library` module (CloudStream's extension API, built for Kotlin/JVM).
* **Coroutines & Non-Blocking I/O:** Every search, scrape, and link extraction call must run on `Dispatchers.IO` using structured concurrency.
* **Reflection & Classloader Isolation:** Plugin loading via `URLClassLoader` must be wrapped in strong exception barriers (`safeAsync`, `try-catch`) so that a malformed or broken plugin never crashes the daemon.
* **Bytecode Cache:** Pre-transpiled `.jar` files from `.cs3` must be cached by SHA-256 hash to eliminate redundant conversions.

### 4.3 Resilience & Fallback Rules
* **Provider Timeout:** A search ends for a provider that hasn't answered after 20 seconds, unless the extension itself asks for longer (`OperationBudget`). Search results from faster providers must stream in progressively without waiting for slow ones.
* **Failover on Stream Errors:** If a resolved video server returns `404 Not Found` or `403 Forbidden`, the engine must automatically failover to the next available server link in the list without prompting the user with an error dialog.
* **Process Recovery:** If the Kotlin daemon process exits unexpectedly, `DaemonSupervisor` in Swift must automatically restart the daemon and re-establish the IPC connection without restarting the macOS application.
* **Just-In-Time Link Resolution:** For download queues, stream links must be resolved dynamically at the moment downloading begins to prevent HTTP 403 expiration on batch jobs.
