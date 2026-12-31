<p align="center">
  <img src="Icons/Cloudstream%20MacOS%20icon.png" width="128" height="128" alt="CloudStream for macOS Logo" />
</p>

<h1 align="center">CloudStream for macOS</h1>

<p align="center">
  <strong>A native media player and library for Apple silicon Macs that runs CloudStream extensions without an Android emulator.</strong>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Platform-macOS%2015.0%2B%20%7C%20Apple%20Silicon-black?logo=apple&style=flat-square" alt="Platform" />
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&style=flat-square" alt="Swift 6" />
  <img src="https://img.shields.io/badge/Kotlin-JVM%2017-7F52FF?logo=kotlin&style=flat-square" alt="Kotlin 17" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPLv3-green.svg?style=flat-square" alt="License: GPL v3" /></a>
  <a href="https://github.com/sponsors/krishnasinghrao"><img src="https://img.shields.io/badge/Sponsor-GitHub%20Sponsors-ea4aaa?logo=githubsponsors&style=flat-square" alt="Sponsor" /></a>
</p>

---

> **⚠️ Legal Notice:** CloudStream for macOS is a media player and library. It comes with **no video sources and hosts none**. What it can show comes only from third-party extensions that you choose to install. Use it only for what you have the right to watch. See [DISCLAIMER.md](DISCLAIMER.md).

---

## Why CloudStream for macOS?

CloudStream is an open-source Android app whose sources come from extensions written by its community. On a Mac, the way to use them was an Android emulator: a second operating system in memory, and an interface made for touch.

**CloudStream for macOS runs the same extensions natively.** A local engine translates an Android `.cs3` extension into Java 17 bytecode and runs it in a sandboxed process of its own. In front of it is a Mac app in **Swift 6 and SwiftUI**, with a player built on **mpv and Metal**.

---

## App Showcase

### 🏠 Home & Library
Shelves, pages and lists of your own, kept only on your Mac:

<p align="center">
  <img src="docs/screenshots/Home%20Page.png" width="95%" alt="CloudStream macOS Home Screen" />
</p>

---

### 🎬 Player
mpv decodes with VideoToolbox, on the Mac's own video hardware where it can, and Metal draws the picture. HDR10 and HLG video is converted to standard range. The player has audio-track and subtitle menus, styled subtitles, timeline previews and a stream info panel.

---

### 🧩 Extensions & Settings
Add a repository by its address, choose extensions, and set how videos play. Every extension runs in a sandboxed process of its own:

<p align="center">
  <img src="docs/screenshots/Extensions%20Page.png" width="55%" alt="Extensions Page" />
  &nbsp;
  <img src="docs/screenshots/Settings%20Menu.png" width="39%" alt="Settings Menu" />
</p>

---

## Key Features

* **⚡ Small:** A download of under 95 MB, with everything it needs inside. The budgets for size, speed and memory, and what was measured, are in [docs/Rules.md](docs/Rules.md).
* **🎥 mpv + Metal Player:** Hardware decoding through VideoToolbox, up to 4K, with HDR converted to standard range.
* **🛡️ Sandboxed Extensions:** Third-party extensions run inside their own isolated JVM processes, confined by macOS native `sandbox-exec` profiles with restricted file and network access. See [docs/Security.md](docs/Security.md) for the threat model and its limits.
* **📥 Built-in Downloader:** Saves single files and HLS streams with the bundled `ffmpeg`.
* **💬 Subtitle Search:** Finds subtitles for what you watch or have downloaded on [OpenSubtitles.com](https://www.opensubtitles.com), your languages and your release first.
* **🏠 Suggestions From Your Own Library:** Worked out on your Mac, without an account or a recommendation service.
* **🤖 AI Assistants, If You Want:** A local MCP server lets an assistant look through your library and ask to change it. It is off until you switch it on ([docs/mcp-api.md](docs/mcp-api.md)).
* **🔄 No Android Tools Needed:** The engine brings its own Java 17 runtime and translates Android bytecode itself. No Android SDK, no emulator, no Java to install.
* **🍎 At Home on the Mac:** Media keys and Now Playing in Control Center, Spotlight, window tabs, an app lock with Touch ID, and a library that works offline.

---

## System Requirements

* **Architecture:** Apple Silicon Mac (M1 / M2 / M3 / M4 / Pro / Max / Ultra) — arm64 native.
* **Operating System:** macOS 15.0 Sequoia or newer.

---

## Installation

### Download Pre-built Disk Image

1. Head to the **[Releases](../../releases)** tab.
2. Download the latest `CloudStream.dmg`.
3. Open the `.dmg` and drag **CloudStream.app** into your `/Applications` folder.

> [!TIP]
> **macOS Gatekeeper First-Launch Note:**
> A release that isn't notarized is ad-hoc signed, so macOS may refuse to open it the first time. To clear this:
> * Either open it once, then go to **System Settings ▸ Privacy & Security** and choose **Open Anyway** (on macOS 15 and later, Control-click ▸ **Open** no longer does this).
> * Or run this one-line command in Terminal:
>   ```bash
>   xattr -cr /Applications/CloudStream.app
>   ```

### Updates

From the release after 1.0.0, CloudStream updates itself. When a new version is published, a small **Update Available** row appears at the bottom of the sidebar, above your profile: choose **Download**, then **Restart** once it is ready (it also installs the next time you quit). Every download is checked against the release's checksum and code signature before it is installed. You can also use **CloudStream ▸ Check for Updates…**, or **Settings ▸ General ▸ Software Update**, where automatic checks can be turned off. Copies of 1.0.0 need to be updated by hand once.

To go back to an earlier version, quit CloudStream, download its disk image under [Releases](../../releases) and replace the app in Applications. Your library, history and extensions stay. Export a backup first (**File ▸ Export Backup…**).

### Uninstalling

Use **Settings ▸ General ▸ Delete CloudStream…**. It shows everything CloudStream keeps on your Mac, offers to save a backup first, asks you to type `DELETE` and confirm with your Mac's password or Touch ID, then removes your library, history, profiles, extensions, settings, caches, logs, saved passwords and Spotlight entries, and moves the app to the Trash. Downloaded videos and screenshots are kept unless you choose to delete your downloads too.

Version 1.0.0 doesn't have this option. To remove it by hand, quit CloudStream, move it to the Trash, and delete `~/.cloudstream-macos`, `~/Library/Application Support/CloudStream`, `~/Library/Application Support/CloudStreamMac*.store*`, `~/Library/Caches/CloudStreamMac`, `~/Library/Caches/com.lagradost.CloudStreamMac`, `~/Library/HTTPStorages/com.lagradost.CloudStreamMac`, `~/Library/WebKit/com.lagradost.CloudStreamMac`, `~/Library/Logs/CloudStreamMac`, and run `defaults delete com.lagradost.CloudStreamMac`.

---

## Adding Extensions

1. Launch **CloudStream**.
2. Choose **Extensions** in the sidebar, then **Add Repository**.
3. Paste the address of a CloudStream repository.
4. Install the extensions you want.

---

## Architecture Overview

CloudStream for macOS has three parts, each in processes of its own:

```
┌────────────────────────────────────────────────────────────────────────┐
│                   Native Client Tier (Swift 6)                         │
│  • SwiftUI + SwiftData                                                 │
│  • Metal + libmpv player with hardware decoding                        │
│  • Control Center & NowPlaying media integration                       │
└───────────────────────────────────┬────────────────────────────────────┘
                                    │ Authenticated Loopback (HTTP/NDJSON)
┌───────────────────────────────────▼────────────────────────────────────┐
│              Engine Control Plane (Headless Kotlin/JVM 17)             │
│  • Bundled minimal JRE (jlink OpenJDK 17 — no Java install required)   │
│  • Dynamic Android DEX -> JVM bytecode translation                     │
│  • Stand-ins for the Android classes extensions use                    │
│  • Egress proxy, link resolver and site checks                         │
└───────────────────────────────────┬────────────────────────────────────┘
                                    │ Stdin / Stdout Frame Pipes
┌───────────────────────────────────▼────────────────────────────────────┐
│              Worker Tier (Per-Extension Sandboxes)                     │
│  • Restricted by macOS native sandbox-exec profiles                    │
│  • Strict egress proxy (refuses private/LAN connections)               │
│  • Isolated memory limits & execution call deadlines                   │
└────────────────────────────────────────────────────────────────────────┘
```

For detailed specifications, see [docs/Architecture.md](docs/Architecture.md) and [docs/Security.md](docs/Security.md).

---

## Developer Quickstart

### Prerequisites
* Mac with Apple Silicon
* Xcode 26.0 or newer (Swift 6.2; the app uses macOS 26 APIs behind availability checks and still runs on macOS 15)
* [XcodeGen](https://github.com/yonaskolb/XcodeGen):
  ```bash
  brew install xcodegen
  ```
* mpv and FFmpeg: `make media` builds the ones the app ships from pinned sources, once (needs `brew install cmake`). To only build and run the app, `brew install mpv ffmpeg` is enough.
* Java: nothing to install. The build fetches Eclipse Temurin 17 once into `client/build/vendor-jdk` (checksum-pinned, `scripts/fetch_vendor_jdk.sh`) and links the app's own runtime from it, so the app runs on every supported Mac.
* For a disk image: the ones from `make media`. `make package` refuses to make a DMG that would only run on the build Mac.

`make doctor` says which of these are missing and how to get them, on a Mac or on Linux.

### Build and Run

```bash
# Once per clone: the project's anonymous commit identity and the hooks that check commits
make setup

# Full build: compiles daemon fat jar, bundles JRE, stages media, and builds Swift client
make build

# Launch the newly built app
make run
```

### Common Targets

| Command | Action |
| :--- | :--- |
| `make test` | Runs the complete test suite (Swift unit tests, engine tests, ABI check) |
| `make test-scripts` | Tests the build and packaging tools; runs on any machine |
| `make test-client` | Runs Xcode client unit and UI tests (`ONLY=CloudStreamMacTests` for the unit tests) |
| `make test-engine` | Runs daemon unit, ABI, and sandbox isolation tests |
| `make test-library` | Verifies library ABI stability against `library/api/library.api` |
| `make package` | Builds and packages a portable disk image (`dist/CloudStream.dmg`) |
| `make clean` | Purges build outputs and DerivedData |

### Working in Xcode
The Xcode project is generated from `client/project.yml`:
```bash
make project && open client/CloudStreamMac.xcodeproj
```

---

## Contributing & Community

Contributions are welcome, by hand or with any AI coding tool. [AGENTS.md](AGENTS.md) holds the rules for both, and [CONTRIBUTING.md](CONTRIBUTING.md) explains the setup. See [CHANGELOG.md](CHANGELOG.md) for what changed in each release.

* **Sponsor:** If you find this project valuable and would like to support ongoing development, consider [sponsoring the project on GitHub](https://github.com/sponsors/krishnasinghrao)!
* **AI Policy:** All automated or AI-assisted contributions must adhere to [AI-POLICY.md](AI-POLICY.md).
* **Security:** Review our threat model in [docs/Security.md](docs/Security.md) and report issues via [SECURITY.md](SECURITY.md).

---

## License & Attribution

This project is licensed under the **GNU General Public License v3.0** — see [LICENSE](LICENSE).

* The extension library derives from the [recloudstream/cloudstream](https://github.com/recloudstream/cloudstream) project by Lagradost and contributors.
* Release dates, posters, logos and search suggestions come from [TMDB](https://www.themoviedb.org). This product uses the TMDB API but is not endorsed or certified by TMDB.
* Subtitles provided by [OpenSubtitles.com](https://www.opensubtitles.com).
* The licences of everything inside the app are under **Help ▸ Open Source Licenses** and in [client/Resources/Licenses.txt](client/Resources/Licenses.txt).
* CloudStream for macOS is an independent, community-driven desktop companion application and is not officially affiliated with or endorsed by the original Android CloudStream team.
