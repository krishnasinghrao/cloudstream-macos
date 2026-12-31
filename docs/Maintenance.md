# Maintaining the macOS implementation

## Code boundaries

- `client/Sources/App/` owns launch, engine supervision, environment isolation
  and application shutdown. Completion callbacks for application shutdown run
  on the main actor.
- `client/Sources/Models/IPC/` contains JSON values by domain: engine health and
  errors, extensions, media, diagnostics, networking and WebView bridges. Keep
  these free of transport methods and UI imports. Preserve coding keys,
  optional-field defaults, identity generation and IPC version compatibility.
  The engine mirrors these domains in
  `engine/src/main/kotlin/com/lagradost/macos/models/`; moving a DTO must preserve
  its package, serializer, fields and defaults. The daemon version comes from
  `client/project.yml` (see Releasing).
- `client/Sources/Services/DaemonClient.swift` owns authenticated loopback
  requests, endpoint wrappers and NDJSON streams. All streams share completion,
  cancellation and line decoding. Every error propagates.
- `client/Sources/Services/EngineDemand.swift` owns bridge-poll activity.
  Health and bridge polls are passive. Provider diagnostics retain their
  existing passive accounting.
- `client/Sources/Models/WatchType.swift`, `LibraryViewOptions.swift` and
  `GalleryViewOptions.swift` contain library values used by preferences,
  persistence and UI. They do not require constructing a view or a SwiftData
  container.
- `client/Sources/Models/MediaPresentation.swift` owns media categories and
  display formatting without SwiftUI. `DesignSystem.swift` contains palette,
  button styling and loading UI; detail components live beside `MediaDetailView`.
- `client/Sources/Services/Contracts/LibraryPagePolicy.swift` owns page name
  normalization and entry identity shared by SwiftData and backup validation.
  Portable backup validation must not depend on constructing persistence models.
- `BoundedHTTPResourceLoader.swift`, `AsyncLimiter.swift` and
  `BoundedImageDecoder.swift` separate bounded network bodies, concurrency
  admission and artwork decoding. Keep their resource limits and cancellation
  contracts when changing any one component.
- `ViewerProfile` is a model value; `ProfileStore` owns observable profile
  operations and `ProfileLockSecurity` owns secure lock records.
  `ProviderCredentialStore` owns credentials and `ProviderConfiguration` owns
  coordination with the running engine. Both secure stores share
  `Services/Security/GenericPasswordKeychain.swift`, preserving their service
  and account keys, accessibility policy, and isolated in-memory test storage.
- `client/Sources/Services/Downloads/DownloadQueueItem.swift` contains queue
  state and transfer metrics. `DownloadService` owns execution, retries,
  finalization and durable queue reconciliation. Internal task handles,
  callbacks and lookup caches are excluded from Observation; UI state remains
  observable.
- `engine/src/main/kotlin/com/lagradost/macos/ArtifactDigest.kt` owns artifact
  SHA-256 identity. File hashing streams through a bounded buffer and both
  overloads emit lowercase hexadecimal.

## Compatibility constraints

The engine's `android.*`, `androidx.*`, `me.xdrop.*` and
`com.lagradost.cloudstream3.*` shims are an extension ABI. An entry point can be necessary even when repository
source has no caller: downloaded bytecode, service discovery and reflection
also call them. Use the descriptor, fixture and worker tests before removing
or changing a shim. Preserve legacy durable keys and backup readers for the
same reason.

`library/` is the Android app's extension library at the release named by
`HOST_VERSION_NAME` in `PackageManager.kt`, plus this port's own changes.
`python3 scripts/upstream_drift.py` lists what a newer release changed; the
prepare-release workflow shows the same as a notice. To follow it, carry those
changes over, keep `:library:checkKotlinAbi` green and raise
`HOST_VERSION_NAME`. What Android itself offers and the Mac doesn't is filled
in when an extension is converted ([ADR 0029](adr/0029-stand-ins.md)); raise
`TRANSLATION_PROFILE` and `RuntimeProfile.VERSION` when that changes.

Engine dependencies are locked in `engine/gradle.lockfile`; media versions
are pinned in `scripts/build_media_stack.sh`, which also applies the fixes in
`scripts/media-patches/`; each file there names the release that makes it
unnecessary. Review an upgrade against
[Dependency-Review.md](Dependency-Review.md), extension ABI tests, the runtime
module closure and the packaged application. A cleanup alone is not a reason
to change these versions or the minimum macOS release.

`client/project.yml` is the Xcode project's source. The `.xcodeproj` is generated
from it and not in Git, because a committed copy went stale with every file that
was added without a Mac. Builds, tests and packaging make it before they
compile; `make project` does it alone. Xcode does not publish releases; the
verified artifact publisher is the only writer of `dist/`.

## Releasing

The app version is `MARKETING_VERSION` in `client/project.yml` (shown in
About and written to `BUILD_INFO.json`); `CURRENT_PROJECT_VERSION` is the build
number and increases with every release. The engine reports the same
version: the engine build reads `MARKETING_VERSION` into
`HealthDto.DAEMON_VERSION`, which also feeds the engine SBOM, so it never
needs a bump of its own.

Releases are community builds: ad-hoc signed and not notarized, so the
release notes carry the Open Anyway steps for the first launch. Everything
runs on GitHub; no Mac is needed to build or publish. To release:

1. In the Actions tab, run **prepare-release** from `Development` and pick
   patch, minor or major. It bumps both version fields in `client/project.yml`,
   turns `## Unreleased` in
   `CHANGELOG.md` into the new version's section, and opens the pull request
   `Release X.Y.Z` from `release/X.Y.Z` into `main`. It refuses an empty
   Unreleased section.
2. Merge that pull request with **Create a merge commit** once `ci-ok`
   passes. The **release** workflow then builds the DMG (the **package**
   workflow) and creates the GitHub Release as a **draft** with
   `CloudStream.dmg`, `CloudStream.dmg.sha256` and the notes.
3. Check the draft under Releases (download the DMG and open it if you want
   to try it) and press **Publish release**. GitHub creates the `vX.Y.Z` tag
   on the released commit at that moment, and only then does the in-app
   updater see the release.
4. Merge the **Back-merge main into Development** pull request that the
   release workflow opens, also with a merge commit. It comes from
   `back-merge/main`, a copy of `main`, so deleting its branch after the
   merge leaves `main` alone. If you resolve a conflict on that branch and
   `main` moves again, the workflow merges `main` into it and starts `ci` on
   the result; when that conflicts too, the run shows a warning and the branch
   waits for you.

A hotfix goes into `main` by pull request; then run prepare-release from
`main` (patch) and continue from step 2.

The release notes are that version's `CHANGELOG.md` section plus the first
launch and checksum steps, and nothing else. GitHub's generated notes are
never used, because they name pull request authors and contributors; the
workflow refuses notes with a bare `@name` and checks the draft's text after
creating it. To try a DMG without releasing, run the **package** workflow by
hand and download its `CloudStream-DMG` artifact.

CI keeps the entries of released versions as they are: it refuses one that is
added, removed, moved or replaced, because an entry that merges in under a
version already cut would ship in no release. Rewording an entry is fine.

Never move or reuse a published tag. When a release is wrong, stop it first:
mark it as a pre-release (or delete it), and the updater offers the one before
to everyone who hasn't installed it, and drops a download that waits for the
next quit. Then repair it with a higher version: the updater never goes back.
People who already have it can go back by hand, as the README says, while the
older app still reads their library. Before you tell them so, check that since
that version no file with an `@Model` changed its stored properties and that
the engine's saved state kept its schema number.

The app icon set in `client/Resources/Assets.xcassets/AppIcon.appiconset` is
generated from `Icons/Cloudstream MacOS icon.png`; after changing the artwork,
run `swift scripts/generate-app-icon.swift` from the repository root and commit
the regenerated images.

## The rules CI checks

[AGENTS.md](../AGENTS.md) is the one source of rules, and every AI tool reads it.
Claude Code reads `CLAUDE.md` where there is one, so that file only imports it.
Keep it under 24,000 bytes, where Antigravity cuts a rules file, and make no
copy for another tool; `scripts/tests/test_documents.py` checks both, and that
the commands and paths it names exist.

`scripts/check_contribution.py` refuses what a program can recognise: another
author or committer, a credit line, a bare `@name`, a raised version. The `rules`
job of `ci.yml` runs it on the commits a pull request adds, on its title and on
its description, and `ci-ok` needs that job. The script tests, which also check
the documents, run on every change, documents alone included. `make setup`
installs the same checks as Git hooks. History before a pull request is never judged: old commits
keep some names and are not rewritten. Dependabot's own pull requests, the
release workflows' branches and GitHub's merge commits pass as they are. An edit
made on github.com doesn't, because GitHub puts the account's name on it.

After a refused commit, commit the same work again on a new branch and open a new
pull request, since a published branch is never force-pushed. After an edited
title or description, re-run the failed job.

The **fresh-clone** workflow follows AGENTS.md on a new Mac and a new Linux
machine whenever a setup step changes, and by hand. When it fails, a step that
nobody wrote down has crept in, or a tool has moved on.

## Local checks

From the repository root:

```sh
make test-scripts    # build, staging, publication and smoke tooling
make test-library    # extension library tests and ABI check (api/library.api)
make test-engine     # engine, ABI, worker and repository tests
make doctor          # what this machine can build and test, and what is missing
make test-client     # app-hosted XCTest and GUI tests (builds the engine jar its end-to-end tests launch)
make test-live-player # live libmpv rendering tests; generates /tmp fixtures (scripts/make_player_fixtures.sh)
shellcheck -S warning *.sh scripts/*.sh scripts/tests/*.sh
```

`make test` runs the scripts, library, engine and client suites.

Full client checks need Xcode, staged native libraries/runtime and permission
to run compiler macro plugins. GUI tests need a logged-in desktop and testing
accessibility permission. Test hosts use isolated data and preferences; never
point a test at the production library or engine data root.

Fixture-dependent player tests and network-dependent tests explicitly skip
unless provisioned: `CS_MPV_ENGINE_TESTS=1` (via `make test-live-player`),
`CS_LARGE_LIBRARY_TESTS=1`, `CS_LIVE_REPO_TESTS=1` for the engine's live
repository syncs (targets from `CS_LIVE_REPO_URL`, `CS_LIVE_EXTENSION`,
`CS_LIVE_QUERY` and `CS_LIVE_CATALOG_URL`, which CI reads from repository
variables; the project names no third-party repository), the identity script below, and the player benchmarks
(`CS_MPV_BENCH`, `CS_YT_DIR`; `make test-player-bench` provisions them).
Live extension playback (`CS_LIVE_PLAYBACK_TESTS`) plays links exported to
`/tmp/cs_live_links.json`, which `scripts/catalog_compat_run.py --installed`
writes from a copy of your own extensions. `make test-client-full`
(`scripts/run_full_client_tests.sh`) provisions every tier: fixtures, the
local CDN, links from the `local-media` fixture extension in a sandboxed
worker (`LocalMediaLinksTest`), and the identity tool. It then runs every
client and UI test in one pass and fails on any skip. `make test` uses it.
To rerun part of it with the same provisioning, set `CS_FULL_ONLY_TESTING`
(space-separated `Target/Class[/test]`). When a live engine fails to start, the
failure includes its stderr, a thread dump and the tail of its `daemon.log`.
A pending macOS permission prompt blocks the process that triggered it, so
answer prompts during a long run. Pass
these to app-hosted tests as `TEST_RUNNER_<NAME>=1` on the `xcodebuild`
command line. A successful default suite does not certify these skipped
paths or macOS 15 behavior. For a built candidate, run
`scripts/smoke_launch.sh /absolute/path/CloudStream.app` to verify isolated engine
startup, prerequisites, playback of a small video and bounded shutdown.
`scripts/idle_cost.py` measures the processor time and wake-ups of a built app that
nobody uses, state by state; the package workflow runs it with `--check`. On a
user's Mac, `app.usage` in `client.log` names the ten minutes in which the app, the
engine or the extensions used more than 3 % of a core. After
`make project`, use
`scripts/tests/run_identity_migration_tests.sh /absolute/private/DerivedData`
for the independently compiled legacy-store and process-kill fixtures.

## Durability

The engine's atomic writes call `FileChannel.force` on the file and on its folder.
On macOS that is `fcntl(F_FULLFSYNC)`, which empties the drive's own cache, so a
committed write survives a power loss, not only a crash. Settings that an
extension saves, and notes that the engine can work out again, are replaced whole
too, but without that wait: only a power loss can take the last change.

## Player benchmarks

`make test-player-bench` (`scripts/run_player_benchmarks.sh`) generates
media into `/tmp/cs-bench`, serves it from two local CDN simulators (with and
without range support, `scripts/bench_cdn.py`) and runs
`PlayerStartupBenchmarkTests` against them, including the split-track
inputs (picture and sound as separate files). The servers are stopped on exit.

## Player test set

The same videos through the player as it was and as it is now, so a change to
the player or to mpv and FFmpeg shows what it does. CI runs it on every pull
request that changes one of the files in `PLAYER` (`scripts/ci_changes.py`):
one of GitHub's Macs plays the set with the app from before the change, another
with the app from the change, and the job summary shows both numbers
(`.github/workflows/player-tests.yml`). `ci-ok` fails when something that
should play doesn't, or when the change is clearly worse. A release plays it
against the last release when a player file changed in between, so many small
losses can't add up unseen.

| Part | What it measures |
|---|---|
| 46 clips | Picture, sound and subtitle formats, containers, HLS and DASH, damaged files: whether they play, time to the first picture and to a jump, pictures a second, processor, memory, tracks |
| 8 bad connections | A video for 45 s from servers that are slow, refuse, hang up, fail or are far away: how much played, how long it waited. Two of them stand for real sources: an HLS and a DASH stream (four qualities, two sounds) over 4 Mbit/s, with 0.2 s for a round trip and a header that the server insists on |
| 6 changes | In the app's own window: a first source that never answers, a source that stops while it plays, a stream with two qualities on a line that is slow, gets faster or gets slower, and the far-away DASH stream with another source on the same line, which must not take its place: first picture, how long the picture stood still, the longest gap |
| Ahead | Five minutes of 4K from a fast server: how much is held ready, the memory that takes, files left once it closes |
| Previews | Timeline previews while a video loads, from a fast and from a slow server |
| 5 starts | The first seconds, with the sound recorded from a loopback device: first picture, first sound, how far the picture runs ahead at first, gaps and skipped pictures |
| Closing | Ten videos opened and closed: memory each leaves taken, players never let go |
| Encryption | TLS 1.2 must play; TLS 1.3 alone and a certificate that no Mac trusts are only reported |

`scripts/player-set/` holds it: `clips.json` says what is played and what must
come of it, `make_clips.sh` generates every clip, `server.py` is the bad
servers, `report.py` the comparison. To try a change to a player option without
changing the app, set `CS_PLAYER_SET_OPTIONS="name=value"`. `make
test-player-set` runs it on your own Mac (a quarter of an hour, about 2 GB in
`/tmp/cs-player-set`), without the sound and the encryption: those need a
loopback device and a certificate that the Mac is told to trust.

GitHub's Macs have no graphics chip for the app's drawing, so the numbers for
4K are those of the software renderer, and two runs of the same player differ:
the limits in `report.py` leave room for that. In twenty runs one 4K clip came to
anything from 13.5 to 24 pictures a second, whichever player it was. So a clip
that plays too slowly is played twice, by both players, and the better numbers
count.
