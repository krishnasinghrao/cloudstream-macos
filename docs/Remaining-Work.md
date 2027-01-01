# Remaining work

The single list of what is left, open items only. A finished item is removed; the
record of it is in the commit history and the [changelog](../CHANGELOG.md).

Version 1.8.0 is a resting point: nothing here is urgent or half done, and
every item can wait for months. The one date to know is 2 August 2027 (item 9).

## The list, best first

Speed and reliability on real sources come first. New features wait for the
maintainer's word (next part). Each item is cut so that one sitting can finish it,
or its first step. **Mac** means that only a real Mac with real sources can prove it.

| # | What | Why | Where, and when it is done |
|---|---|---|---|
| 1 | **Read a log from a week of real use** (Mac: needs an exported log) | Speed was only ever measured on test servers, and they were wrong once: work that passed every test was slow on real sources ([ADR 0035](adr/0035-audio-and-quality.md)). It also shows whether the fixes of [ADR 0036](adr/0036-streams-in-pieces.md) help there. This decides whether items 2 to 4 are worth doing | `scripts/start_report.py` on `client.log`, against the goal in [Rules](Rules.md) §3: half of the starts within 4 s, 9 of 10 within 8 s. Also count the `solve.finished` outcomes: why site checks fail, and whether the site showed one (`page`). Done when the table in Rules holds the new numbers |
| 2 | **What a stream in pieces waits for before it starts** | The app reads the list of qualities, one quality's own list and a first piece, one after another, before the player opens the address. A host that answers slowly makes each of them longer | `HLSScout`. First step: find such starts in the log of item 1. Done when a slow host costs no more than one of the three |
| 3 | **Jump inside loaded 4K** | Takes about 0.7 s, 0.2 s before 1.7.0 | `ReadAheadDisk` and `MediaLoader` ([ADR 0030](adr/0030-media-loader.md)). The player test set measures it |
| 4 | **A line barely faster than the lowest quality** | A stream with several qualities can stop once, for about 1.6 s, at its start | `StreamFit`, `HLSLadder`. Waiting longer at the start cost 2 s on every such stream, so that isn't the answer |
| 5 | **One browser identity, matching the Mac's Safari** | Three places name three Safari versions, and they age. A site that checks can refuse an old one | `MediaResolverService`, `DownloadService`, `SolveBridge.kt`. The app reads the version from WebKit and tells the engine. Done when no version number is written down |
| 6 | **Follow the Android app** | Extensions are built against its library and its versions of jsoup, Gson and Ktor. Going first gains nothing and can break them; falling behind does too | `python3 scripts/upstream_drift.py`, then [Maintenance](Maintenance.md), "Compatibility constraints". jsoup 1.24, Gson 2.15, Ktor 3.6 and kotlinx-datetime 0.9 wait until the Android app has them or a security fault asks for them |
| 7 | **The first start after installing extensions** | Uses 13 to 24 s of processor time in the background, later starts 5 s | Find what it is first (artwork colours, metadata, suggestions). The `client.log` of a first start has the times |
| 8 | **Memory of running extensions** (Mac) | Each takes 260 to 360 MB with real extensions | They stop after five minutes without use. Measure on a Mac with 8 GB, then give each less |
| 9 | **Build on macOS 26** | GitHub takes the `macos-15` machines away: warnings from 2 August 2027, gone on 29 November 2027 | `runs-on` in `ci.yml`, `package.yml`, `player-tests.yml`, `fresh-clone.yml`, and the Xcode version in `.github/actions/mac-toolchain`. The app itself still has to be tested on macOS 15, its oldest version |
| 10 | **Split the player's model** | `PlayerViewModel.swift` has over 4,000 lines, so every change there is slow and risky | One part per sitting, moved with its tests and without a change in behaviour: subtitles, up next, then source changes |
| 11 | **Player pictures in the README, and TMDB's logo in About** (Mac) | The README has no picture of the player, because the old ones showed films that aren't free. TMDB asks for its logo beside the notice that About already shows | Play an openly licensed film (Big Buck Bunny, Sintel) and take two pictures for `docs/screenshots/`. Use one of TMDB's approved logos, smaller than the app's own |
| 12 | **Subtitles that need their own headers** | The engine passes on the headers a subtitle's host asks for. The player still loads the subtitle with the video's | `headers` in the subtitle's DTO, `MetalVideoView`. Done when a test server that refuses other headers gets the right ones |
| 13 | **Silence at the start of some resumed DASH links** | The picture runs before the sound begins | FFmpeg's DASH demuxer, so with the next build of the player's libraries (`scripts/build_media_stack.sh`) |
| 14 | **Sources that offer 4K but play in 720p** (Mac) | Reported for several extensions with 1.7.0 ([issue 130](https://github.com/krishnasinghrao/cloudstream-macos/issues/130)). The player itself plays 4K. Not known: whether the extension gets a 4K link at all, or the app starts a lower quality | First step: play one such title in 1.8.0 and compare **Quality of This Source** with what the Android app lists. Missing there: look at the link the extension gets. There but not started: `HLSLadder` and the measured speed |

## New features, only when the maintainer asks

- **Sound and quality of links that name them.** Sources with a link for each
  language still list every one of them under Quality & Sources, and the first to
  arrive can be a low quality or another language. A first attempt was withdrawn
  ([ADR 0035](adr/0035-audio-and-quality.md)). Only after item 1, and each step
  tried on real sources. Changing the audio without a stop, a title's original
  language and the audio of downloads belong to it.
- **Sources behind a captcha window.** An extension that opens one finds nothing. It
  loads, and the error says why. First step: count how many extensions it would help
  (`scripts/catalog_compat_run.py`).
- **Real HDR** (Mac with an HDR screen). HDR video is converted to standard range
  today: mpv 0.42 can't hand an HDR picture to an app that draws for itself. First
  step: see whether a newer mpv can (its `gpu-next` renderer for libmpv), with a
  small test program. `MetalVideoView`, [ADR 0019](adr/0019-gpu-render-bridge.md).
- **macOS 14.** Everything newer in the app needs a second path, and the engine's
  runtime, mpv and FFmpeg need another build. First step: lower the target and count
  what the compiler refuses.
- **Intel Macs** ([issue 17](https://github.com/krishnasinghrao/cloudstream-macos/issues/17)).
  Needs an Intel Mac to try it on. A second DMG ([ADR 0003](adr/0003-per-arch-dmg.md))
  with its own runtime, mpv and FFmpeg.

## Only on a real Mac, whenever it suits

None of these is known to be broken. They were never proven outside tests.

- **Live channels.** Play two or three for an hour each, one through the relay (a
  source whose links carry cookies), pull the network once, and look for
  `player.live_recovery` in the log ([ADR 0022](adr/0022-live-playback.md)).
- **Links that carry a source's cookies.** Playing and jumping on two or three
  extensions; `relay.manifest_refused` or `relay.upstream_failed` in
  `daemon-stdout.log` would point at a fault.
- **Delete CloudStream.** One run on a spare macOS account: afterwards the places
  the README lists are gone ([ADR 0023](adr/0023-delete-cloudstream.md)).
- **Secure connections that some hosts refuse.** The log records the cause;
  finding the reason needs the network where it happens.
- **A slow line under Network Link Conditioner, the Keychain lock check**, and the
  UI tests once with the Mac idle (`make test`).
- The list in [qa-ui-checklist.md](qa-ui-checklist.md), as you come across those
  screens.

## Only if someone needs it

- Settings of an extension that its sheet can't show: signing in, servers of
  one's own, settings kept outside SharedPreferences.
- Extensions that ask a catalogue or tracking service through the library's own
  clients get nothing from the services this app has no key for. The Android app
  brings those keys; each needs the app registered with that service.
- Extensions that look up another extension's sources, or reach Android only by
  reflection.
- Libraries of 5,000 titles and more: the first letter in a filter takes 2 to 3 s.
- The Gallery inside backups. Exporting it already works.
- Fewer wake-ups while idle: the engine has about 18 a second, a bare Java runtime 8.
- A minimized video is still decoded, for about 7 % of a core on GitHub's Mac. mpv
  can leave the picture out (`vid=no`), but then has to load it again when the window
  comes back, which takes seconds on a slow source.

## Decided against

- **Signing with an Apple Developer ID:** it costs money each year and shows a
  legal name.
- **A plain copy of an encrypted stream,** and Dolby Vision without an HDR10 layer.
- **Rewriting the Git history:** it breaks every clone, tag and pull request.
- **Other subtitle services:** they need a key from each user or have no clear
  terms.

## Picking the project up again

After weeks or months away, in this order:

1. `git switch Development && git pull`, then `make setup` and `make doctor`
   ([AGENTS](../AGENTS.md)). `make doctor` names what the machine lacks.
2. In the Actions tab, run **fresh-clone** by hand on `Development`, then **ci**.
   Together they show what moved while nobody looked:

   | What fails | What to do |
   |---|---|
   | "Xcode … is not installed on this runner image" | Take a version from the list it prints: the default in `.github/actions/mac-toolchain/action.yml`, and the path in `fresh-clone.yml` |
   | "Advisories for the packed dependency versions" | A new advisory was published. Update the library or record a decision in `engine/advisory-triage.json` ([Dependency-Review](Dependency-Review.md)) |
   | "Build media stack" takes 20 minutes | Normal: GitHub drops caches after 7 days without use. If a source can't be fetched, take the same tag and commit from another copy (`scripts/build_media_stack.sh`) |
   | An update test says "mountFailed" | GitHub's Mac was busy. Run the failed job again |
   | The player test set says only that `hevc-4k60-hdr10.mkv` shows fewer pictures a second | GitHub's Macs reach 6 to 7 with every version, and now and then 10 or more by luck. If "before" had the lucky number, run its job once more |

3. Switch library updates on again: both limits in `.github/dependabot.yml` from 0
   to 5. Take the ones for GitHub's own actions first.
4. `python3 scripts/upstream_drift.py` shows what the Android app changed.
5. Run **package** by hand with "Also search OpenSubtitles.com" ticked. It builds a
   disk image, starts it and shows that the keys still work. Nothing is published.
6. Read the open issues, then take the first item of the list above.

**While nobody looks**, nothing in the repository runs by itself, and a published
version keeps working without it: updates come from GitHub's releases, titles
from TMDB, subtitles from OpenSubtitles.com, and each of these can be missing
without stopping the app. What does age is outside: sites change, and extensions
follow the Android app. If many extensions stop at once, start with item 6.

## How to check a change

- Build the app (`make build`) and use it, not only the tests. A change to starts,
  sources or streaming isn't done before it played on real sources: the test servers
  can't show what a real site does.
- Search, open a title and load links on two or three extensions you use.
- Look in `~/Library/Logs/CloudStreamMac/daemon-stdout.log` for `worker.killed`,
  `worker.crashed` or `daemon.recovery` from that session.
