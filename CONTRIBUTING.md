# Contributing to CloudStream for macOS

Thank you for your interest in contributing to **CloudStream for macOS**!

CloudStream for macOS is an open-source native media workstation designed for Apple Silicon Macs. We welcome bug reports, documentation improvements, and pull requests.

---

## 1. Rules

Treat everyone here with respect: see the [code of conduct](CODE_OF_CONDUCT.md). The rules for every change, for people and AI
tools alike, are in [AGENTS.md](AGENTS.md): branches, commits, what is never
named, tests and the changelog. This page explains the setup in more words.

You may use any AI tool. Say so in the pull request, never in a commit, and be
able to explain every line: see the [AI policy](AI-POLICY.md).

---

## 2. Project Architecture

The repository is organized into three decoupled tiers:

* `client/`: Native macOS frontend written in **Swift 6 (strict concurrency)** and **SwiftUI**. Renders video through a `CAMetalLayer` with embedded `libmpv` and manages local library state with **SwiftData**.
* `engine/`: Headless **Kotlin/JVM 17** daemon (`daemon.jar`). Runs a local Ktor loopback HTTP/NDJSON service, bridges `.cs3` extension bytecode via dynamic DEX-to-JVM translation, and coordinates background workers.
* `library/`: The CloudStream extension API (`MainAPI`, extractors, HTTP layer) compiled for plain Kotlin/JVM.
* `scripts/`: Tooling for runtime bundling (`jlink`), media stack staging, DMG packaging, and signature validation.
* `docs/`: Comprehensive architecture specifications, security threat models, and Architecture Decision Records (ADRs).

---

## 3. Development Prerequisites

Two commands start a clone, on a Mac or on Linux:

```bash
make setup    # the project's anonymous commit identity, and hooks that check commits and pushes
make doctor   # what this machine can build and test, what is missing and how to get it
```

Without a Mac you can still work on the scripts, the documents, the engine and
the extension library, and let CI build and test the app. For the app you need:

* **Hardware:** Apple Silicon Mac running macOS 15.0 Sequoia or newer.
* **Xcode:** Xcode 26.0 or newer (full Xcode installation). CI builds with Xcode 26.3.
* **XcodeGen:** Install via Homebrew:
  ```bash
  brew install xcodegen
  ```
* **Java:** on a Mac nothing; the build fetches its own JDK 17. On Linux, JDK 17.
* **mpv and FFmpeg:** `make media` builds the ones the app ships, once, from pinned sources (about 20 minutes; needs `brew install cmake`). `brew install mpv ffmpeg` is enough to build and run the app, but Homebrew's lack the project's fixes and bring parts the app leaves out, so about 45 unit tests fail with them.

---

## 4. Building and Testing

All common workflows are handled through the root `Makefile`:

```bash
# Build the entire application (daemon fat jar + jlink runtime + Xcode release build)
make build

# Launch the built application
make run

# Run all test suites (Swift unit tests, engine tests, library ABI check)
make test

# Run isolated component tests
make test-scripts       # Build, packaging and rule checks (any machine)
make test-client        # Xcode client unit & UI tests
make test-client ONLY=CloudStreamMacTests   # Unit tests only; add /ClassName for one class
make test-engine        # Engine tests
make test-library       # Extension library ABI stability check

# Package as a disk image (dist/CloudStream.dmg)
make package

# Clean build artifacts
make clean
```

### Common setup problems

* **Java:** on a Mac, `make` targets fetch and use the project's own JDK 17
  (`client/build/vendor-jdk`), whatever `JAVA_HOME` the shell has; set
  `CS_KEEP_JAVA_HOME=1` to use the shell's. Running `./gradlew` directly
  still uses the shell's `JAVA_HOME`.
* **Xcode is installed but not selected:** select it once with
  `sudo xcode-select -s /Applications/Xcode.app`. `DEVELOPER_DIR` alone is
  enough to build, but tests start tools such as `python3` through the selected
  Xcode and fail when that is an older one.
* **A checkout in Desktop or Documents:** the test host can't read files
  there, so tests that launch the engine stage the jar and a JDK in a
  temporary folder; `make test-client-full` does this for you. When running
  them another way, set `CS_LIVE_ENGINE_JAR` and `CS_DAEMON_JAVA` to copies
  outside those folders.
* **UI tests:** they drive the real app. Run them with the Mac otherwise
  idle; the first run asks for automation access, which
  `sudo automationmodetool enable-automationmode-without-authentication`
  allows once. CI runs only the unit tests.

### Working in Xcode
The Xcode project is generated from `client/project.yml` and isn't in Git. Make it
again after pulling or adding a file:
```bash
make project
open client/CloudStreamMac.xcodeproj
```

---

## 5. Non-Negotiable Invariants

All pull requests must respect the project's security and performance invariants:

1. **Loopback Only (SEC-01):** The engine daemon strictly binds to `127.0.0.1`.
2. **Ephemeral Bearer Authentication (SEC-02):** Daemon IPC is guarded by a 32-byte cryptographic random token generated at launch.
3. **Zero Telemetry (SEC-03):** No external tracking, analytics, or remote logging SDKs.
4. **Swift 6 Concurrency:** No data races. Strict concurrency checking is enabled.
5. **No Built-in Piracy Scrapers:** Never submit PRs containing default streaming provider URLs or scrapers into the core repository.

---

## 6. Pull Requests

* Branch from `Development` and open the pull request into `Development`. `main` only changes when a release is made.
* Commits carry the project's anonymous identity, which `make setup` sets, and no credit lines.
* Add a line under `## Unreleased` at the top of [CHANGELOG.md](CHANGELOG.md) for any change a user would notice. Release notes are built from that section only.
* Never name an extension, its provider or a video host. Say what the change does instead.
* A pull request can merge once the `ci-ok` check passes. That includes a check of the rules in [AGENTS.md](AGENTS.md). Its branch is deleted after the merge.

For questions, open an Issue.
