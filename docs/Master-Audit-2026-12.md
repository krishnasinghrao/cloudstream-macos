# CloudStream for macOS: master audit (December 2026)

The single list of everything known to be wrong, missing or unverified in
CloudStream for macOS as of release 1.1.1 (`7ee0434`). It merges and
supersedes, for planning:

- [Audit-2026-12-09.md](Audit-2026-12-09.md): streaming reliability, speed,
  caching, data and the maintainer's diagnostics export.
- [Adversarial-Audit-2026-12.md](Adversarial-Audit-2026-12.md): 14 defects,
  12 of them from the remediation commit `f12d5a7`.
- The GitHub issues and pull requests, and the open items in
  [Remaining-Work.md](Remaining-Work.md).

Those documents keep the long-form evidence; this one holds the register, the
fix for each item, how to test it and the order to do the work.
[Master-Audit-Fix-Prompt.md](Master-Audit-Fix-Prompt.md) is the prompt for
the session that fixes them.

Third-party extensions are named by alias (Extension A, B…), as elsewhere in
`docs/`. Extractors bundled in `library/` are named, as they are part of this
repository.

---

## 0. How to use this document

**IDs.** `AREA-NN`, stable for good. A fix commit names the IDs it closes.
Appendix B maps the earlier IDs (P1, E3, A-01…) to these.

| Area | Covers |
|---|---|
| LIB | The extension API in `library/` (what extensions call) |
| PLAY | The player and playback policy in `client/` |
| ENG | The engine and extension workers in `engine/` |
| DATA | Library, backups, profiles and preferences |
| APP | App lifecycle and windows |
| PERF | Caching and perceived speed |
| OBS | Logging and diagnostics |
| PROC | Process and documentation |
| GH | GitHub issues and pull requests |
| RW | Items from `Remaining-Work.md` that need the maintainer |

**Severity.**

| Level | Meaning |
|---|---|
| Critical | Data loss, or the app unusable |
| High | A core flow fails or is badly degraded for many users |
| Medium | A real defect with a workaround or narrower reach |
| Low | Edge cases, polish |

**Confidence.**

| Level | Meaning |
|---|---|
| Reproduced | Run against real input |
| Confirmed | Read in the code, and seen in the logs or a deterministic consequence of the code |
| Likely | Read in the code, but depends on runtime behaviour (mpv, FFmpeg, macOS) that must be reproduced before or with the fix |
| Unverified | Needs a Mac to check |

**Status.** Starts as `Open`. The fixing session sets one of:

| Status | Meaning |
|---|---|
| `Fixed (tests)` | Covered by tests that ran |
| `Fixed (needs Mac)` | Swift change, not yet built or run on macOS |
| `Verified` | The maintainer confirmed it on the built app |
| `Not reproducible` | With the reason |
| `Won't fix` | With the reason |
| `Deferred` | With the reason |

**Line numbers** refer to `7ee0434`. Re-locate them before editing; the code
may have moved.

---

## 0.1 Test baseline at `7ee0434` (Linux cloud container, 9 December 2026)

Measured in the `cloudstream-macos` cloud environment (JDK 17; Maven hosts
`dl.google.com` and `jitpack.io` allowed).

| Suite | Result |
|---|---|
| `:library:test` | 543 tests, 0 failures |
| `:library:checkKotlinAbi` | passes |
| `:engine:test` | 490 tests, 15 skipped (macOS-only: `WorkerIsolationTest` ×7, `LocalMediaLinksTest` ×2, `RepositoryServiceTest` ×2, `AndroidDescriptorConformanceTest`, `AndroidSchedulingTest`, `FullFsyncTest`, `ResourceTableTest`), 0 failures |

Two engine tests fail **only because of the container's Java options**, and
pass without them:

- `StateCrashConsistencyTest`: the child JVM prints a "Picked up
  JAVA_TOOL_OPTIONS" banner before its "ready" line.
- `SystemTrustTest` ("a server signed by a supplied anchor…"): the
  container's proxy options reset the local TLS connection.

Clean run, once a first online run has downloaded the dependencies:

```
env -u JAVA_TOOL_OPTIONS -u _JAVA_OPTIONS ./gradlew --offline :library:test :library:checkKotlinAbi :engine:test --console=plain
```

The Swift client (`make test-client`) needs macOS and was not run.

**Baseline (fix session, 9 December 2026).** Re-measured before any code
change, on `claude/zen-rubin-ghtt6v` (`7ee0434` plus the audit documents),
Gradle 9.8.0 with the JDK 17 toolchain:

| Run | Library | ABI check | Engine |
|---|---|---|---|
| Online, with the container's Java options | 543 tests, 0 failures | passes | 490 tests, 2 failures (`StateCrashConsistencyTest`, `SystemTrustTest`: the Java-options failures above), 15 skipped |
| Clean offline form above, `--rerun-tasks` | 543 tests, 0 failures | passes | 490 tests, 0 failures, 15 skipped (the same 15 macOS-only tests) |

No other test failed or was skipped. Any later difference from the clean row
is the fixing session's to explain.

**Phase 2 checkpoint (CI, 10 December 2026).** Workflow run 48485368767 on
`64854c6`: the engine job and the live-repositories job passed. The client
job built under Swift 6 with complete strict concurrency, passed its isolated
harnesses, and ran 731 XCTests: 53 skipped, 1 failure. The failure was in a
test, not the code: `testAnEndFarFromTheDurationIsPremature` expected 1,409 s
of a 1,440 s episode to be premature, but 3 % of 1,440 s is 43.2 s, more than
the 30 s floor, so 1,409 s is a real end. The commit that adds this note
corrects the test values and checks each branch of the rule. The client job
has not run again since, and the manual §8 checks still need a Mac.

**Phase 3 checkpoint (CI, 10 December 2026).** Workflow run 48493546801 on
`9ad851f`: the live-repositories job passed; the engine job stopped while
downloading dependencies (Maven Central answered 429 Too Many Requests), not
in a test. The client job built under Swift 6 with complete strict
concurrency and ran 738 XCTests: 53 skipped, 3 failures, all three in the
tests, not the code. Each test plays through the real player window, whose
own video view also reports to the model: it can take the test's fake
transport's place, report a position of 0, or report itself playing.
`testThePrefetchWaitsUntilItsLinksWillStillBeFreshForThePreload` and
`testLinksThatExpiredBeforeThePreloadAreFetchedAgainOnce` (PLAY-04) checked
the fake's queue after a single progress tick; the second also set the
prepared links' lifetime back before they had been prepared.
`testALongPauseFetchesFreshLinksWithoutReloading` (passed at the Phase 2
checkpoint) paused once, so the window's view reporting itself playing
cancelled the refresh. The commit that adds this note keeps the clock in the
preload window until the model queues the links, checks the model's own
queue, sets the lifetime as each fetch returns, and pauses again when the
window's view reports playing.

**Phase 4 checkpoint (CI, 10 December 2026).** Workflow run 48497866560 on
`85d3b33`: the engine and live-repositories jobs passed. The client job ran
742 XCTests: the three tests above passed, and three others failed that
touch nothing changed since the Phase 3 run, where they passed: two
`EngineLifecycleTests` that start real processes against 0.25 s deadlines
(a fixture wait timed out; safe mode was not yet latched when checked) and
`UpdatePreparationTests.testTamperedWrongOrUnsignedImagesAreRefused`
(`hdiutil` could not mount the image). Re-running the failed job on the
same commit passed (attempt 2), so they are recorded as runner timing, not
defects.

**Phase 5 checkpoint (CI, 10 December 2026).** Workflow run 48533311063 on
`aac50ea`: the engine and live-repositories jobs passed; the client job
failed the same two `EngineLifecycleTests` as the Phase 4 run's first
attempt. Failing twice, they are no longer recorded as runner timing but as
PROC-04 (the tests timed a Python fixture's first start, and one let a
health probe pass before the fixture ran), fixed in `dae6779`. Run
48537328602 on `dae6779` (with PERF-01) passed every job; the client job ran
766 XCTests: 53 skipped, 0 failures. The manual §8 checks still need a Mac.

**Phase 6 checkpoint (CI, 10 December 2026).** Run 48542614919 on
`8438183` failed in the client job's backup suite, which compiles
`UserPreferences.swift` without the UI: the artwork limit read
`ImageCache`'s constants. Fixed in `f40bb39`. Run 48543771009 on `f40bb39`
failed two XCTests: `LibraryDiscoveryTests` (a stale cached file size,
fixed in `25cd7c5`, PERF-02) and `DownloadReliabilityTests` (loopback
timing, PROC-05, `bd8fed9`). Run 48590303989 on `ac2d1dc` (Phase 6, the
Phase 7 engine and library items, PLAY-08 and PLAY-11) passed every job;
the client job ran 777 XCTests: 53 skipped, 0 failures. The manual §8
checks still need a Mac.

**Phase 7 and final checkpoints (CI, 10 December 2026).** Run 48595041569
on `459c026` (Phase 7) passed every job; the client job ran 777 XCTests:
53 skipped, 0 failures. Run 48597819942 on `bcfd9d6` (Phase 8 and the
records) passed every job; the client job ran 778 XCTests, including
OBS-01's new test: 53 skipped, 0 failures. The manual checks in §8's final
checklist still need a Mac.

---

## 1. What the user experiences, and why

| Symptom | Main causes |
|---|---|
| Links that work elsewhere fail to load, or fewer links are found | LIB-01, LIB-02, LIB-03 (library regressions since 1.1.1); PLAY-06 (URLs with spaces or brackets dropped); ENG-01 (cancelled calls kill the extension) |
| Loading errors out, or "All mirrors failed" | PLAY-03 (expired links never refreshed); PLAY-01 (needless switching to worse mirrors); PLAY-07 |
| A small buffer switches the source | PLAY-01 (3 stalls of 1 s in 90 s, `cache-pause-wait=1`, post-seek buffering counted) |
| The next episode errors out or loads slowly | PLAY-04 (prefetched links expire before use); PLAY-05 + ENG-01 (prefetch cancelled, worker killed); ENG-02 (worker cold start every time); PLAY-02 (a mid-file drop treated as the end) |
| Posters reload at every launch; Home and the info page are slow | PERF-01, PERF-02, PERF-03, PERF-04; ENG-02, ENG-03 |
| Extensions get disabled by themselves | ENG-01 (cancellation kills count as crashes, then quarantine); ENG-06 (deadlock at worker start) |
| Backups don't happen | DATA-01 (every automatic backup fails) |
| The source priority list is full of old entries | DATA-05 |
| The Home page fails (issue #16); some providers always fail | ENG-04, ENG-05, ENG-13 |

---

## 2. Evidence base

- **Code:** the whole repository at `7ee0434`, read path by path across the
  client, engine and library.
- **Diagnostics export** (maintainer's Mac, engine log 13 Nov – 9 Dec 2026, app
  log 8 – 9 Dec): summarised in Appendix A.
- **GitHub:** issues #10, #16, #17; pull requests #13, #14, #15, #18; releases
  v1.0.0 – v1.1.1; `Development` equals `main`.
- **December adversarial audit:** each finding re-checked against the code.
  A-01 and A-02 were reproduced with its script.
- **Not done:** no build or run of the macOS app (the audits ran in Linux
  containers). Every Swift finding is from reading the code.

---

## 3. Issue register

| ID | Title | Sev. | Conf. | Phase | Mac | Status |
|---|---|---|---|---|---|---|
| LIB-01 | `getPacked` regex cuts packed scripts short | High | Reproduced | 1 | – | Fixed (tests) |
| LIB-02 | JW Player `addMarks` corrupts already-quoted keys | High | Reproduced | 1 | – | Fixed (tests) |
| LIB-03 | `safeApiCall` rethrows timeouts, aborting whole `loadLinks` | High | Confirmed | 1 | – | Fixed (tests) |
| PLAY-01 | Stall policy switches mirrors on small buffers | High | Confirmed | 2 | yes | Fixed (needs Mac) |
| PLAY-02 | A stream that drops mid-file is treated as the episode's end | High | Reproduced | 2 | yes | Fixed (needs Mac) |
| PLAY-03 | Expired links are retried as-is; no fresh resolution for VOD | High | Confirmed | 2 | yes | Fixed (verified) |
| PLAY-06 | URLs with spaces, brackets or stray `%` are rejected | High | Confirmed | 2 | partly | Fixed (tests) |
| ENG-01 | Cancelled calls kill the worker; kills count towards quarantine | High | Confirmed | 2 | – | Fixed (tests) |
| ENG-06 | Lock-order inversion between publish/detach and `getApiFromNameNull` | Medium | Reproduced | 2 | – | Fixed (tests) |
| PLAY-04 | Next-episode prefetch expires before it is used | Medium | Confirmed | 3 | yes | Fixed (verified) |
| PLAY-05 | Playing an episode cancels its own in-flight prefetch | Medium | Confirmed | 3 | yes | Fixed (verified) |
| ENG-02 | Workers recycled above 256 MB, i.e. after almost every use | High | Confirmed | 3 | – | Fixed (verified) |
| ENG-07 | No de-duplication of identical in-flight link requests | Medium | Confirmed | 3 | – | Fixed (tests) |
| ENG-04 | DNS fallback to the system resolver on NXDOMAIN; filtering resolvers | Medium | Confirmed | 4 | partly | Fixed (verified) |
| ENG-05 | DNS failures reported as "no data"; dead providers retried forever | Low | Confirmed | 4 | partly | Fixed (tests); back-off needs Mac |
| ENG-13 | TLS handshake failures on some provider hosts (investigate) | Medium | Confirmed (symptom) | 4 | – | Step 1 done (tests); cause needs maintainer |
| DATA-01 | Every automatic backup fails ("local download in portable backup") | High | Confirmed | 5 | yes | Fixed (verified) |
| DATA-02 | Legacy backup merge matches titles by display name | Medium | Confirmed | 5 | yes | Fixed (needs Mac) |
| DATA-03 | Keychain fail-closed state persisted; profiles stay locked | Medium | Confirmed | 5 | yes | Fixed (needs Mac) |
| APP-01 | Quit/uninstall hangs when the engine can't be stopped | Medium | Confirmed | 5 | yes | Fixed (verified) |
| APP-02 | A failed engine connection never re-verifies | Low | Confirmed | 5 | yes | Fixed (needs Mac) |
| DATA-05 | Source priority list never forgets; no way to remove entries | Medium | Confirmed | 5 | yes | Fixed (editor verified; Remove and Clean Up by tests) |
| DATA-04 | 214 library titles with no resolvable provider; no bulk fix | Medium | Confirmed | 5 | yes | Fixed (needs Mac) |
| PERF-01 | Artwork cache: 200 MB of originals, decode at launch, trim on deactivate | High | Confirmed | 6 | yes | Fixed (verified) |
| PERF-02 | Home is never persisted | Medium | Confirmed | 6 | yes | Fixed (verified) |
| PERF-03 | Info pages cached for minutes, in memory only | Medium | Confirmed | 6 | yes | Fixed (verified) |
| PERF-04 | "HTTP Cache" setting is forced off in every worker | Medium | Confirmed | 6 | partly | Fixed (tests) |
| PERF-05 | No Settings ▸ Storage page (sizes, limits, per-cache clear) | Medium | Confirmed | 6 | yes | Fixed (verified) |
| PERF-06 | Artwork memory cost counted at the Retina backing scale (4× on a 2× screen) | Medium | Reproduced | Mac | yes | Fixed (tests) |
| PLAY-12 | Split-audio track names lose `,` and `;` since 1.1.1; a live mpv test failed | Low | Reproduced | Mac | yes | Fixed (tests) |
| PERF-07 | The Home provider's worker is started at launch even when Home hides Discover | Low | Reproduced | Mac | yes | Fixed (tests) |
| ENG-16 | A challenge the app gives up on holds its request for 90 s and is solved again twice | Medium | Reproduced | Mac | partly | Fixed (tests); clear rate needs maintainer |
| ENG-17 | A worker's last stderr lines are dropped when it exits | Low | Reproduced | CI | – | Fixed (tests) |
| LIB-04 | `AesHelper.cryptoAESHandler` encrypt mode changed meaning | Medium | Confirmed | 7 | – | Fixed (tests) |
| LIB-05 | HLS AES IV mis-parsed with trailing attributes; default IV off by one | Low | Confirmed | 7 | – | Fixed (tests) |
| LIB-06 | `SyncRedirector` passes extensions the bare ID, not upstream's whole match | Low | Reproduced | 7 | – | Fixed (tests) |
| ENG-11 | `android.net.Uri` stub loses scheme/host on strings with line breaks | Low | Confirmed | 7 | – | Fixed (tests) |
| ENG-12 | SOCKS egress tunnel truncates the response on client half-close | Low | Likely | 7 | – | Fixed (tests) |
| ENG-03 | Search fan-out starts up to 12 worker JVMs at once | Medium | Confirmed | 7 | – | Fixed (tests) |
| ENG-08 | One rate-limit bucket shared by playback, relay, verify and extract | Low | Confirmed | 7 | – | Fixed (tests) |
| ENG-09 | Resident size measured by spawning `/bin/ps` per worker per minute | Low | Confirmed | 7 | – | Fixed (tests) |
| ENG-10 | Engine error log noise (incubator module, SLF4J) | Low | Confirmed | 7 | – | Fixed (tests) |
| ENG-14 | Relayed playlists refuse IPv6-literal hosts since bracket escaping | Low | Reproduced | 7 | – | Fixed (tests) |
| ENG-15 | Egress proxy lets a worker's mid-handshake hang-up escape as an uncaught exception | Low | Reproduced | Mac | – | Fixed (tests) |
| PLAY-07 | Unseekable-resume failover skips sources that could resume | Low | Likely | 7 | yes | Not reproducible |
| PLAY-08 | 1.5 s grace delays most starts | Low | Confirmed | 7 | yes | Fixed (verified); 2–4 s target not met on cold starts |
| PLAY-10 | Cookie-carrying links now always go through the relay (verify) | Medium | Unverified | 7 | yes | Awaits maintainer (Mac) |
| PLAY-11 | Player teardown makes blocking mpv calls on the main thread | Low | Confirmed | 7 | yes | Fixed (verified) |
| APP-03 | `onOpenURL` guard may drop deep links | Low | Reproduced (Mac) | 7 | yes | Fixed (tests) |
| APP-04 | A Dock click with no window open may bring back a hidden window, not a main one | Low | Not reproduced (Mac) | 7 | yes | Not reproducible (Mac) |
| OBS-01 | Player decisions are not logged; the app log is nearly empty | Medium | Confirmed | 8 | yes | Fixed (verified) |
| PROC-01 | The rest of `f12d5a7` needs a line-by-line review | Medium | – | 7 | – | Done (review) |
| PROC-02 | The "68 / 68 remediated" sign-off overstates the state | Low | – | 8 | – | Done (docs) |
| PROC-03 | A link-streaming timing test often fails on a cold JVM | Low | Reproduced | 7 | – | Fixed (tests) |
| PROC-04 | Two engine lifecycle tests time a Python fixture's start | Low | Reproduced | 5 | yes | Fixed (verified) |
| PROC-05 | A download resume test depends on loopback delivery timing | Low | Reproduced | 6 | yes | Fixed (verified) |
| PROC-06 | Two egress proxy tests expect a slot back the moment a tunnel closes | Low | Reproduced | 7 | – | Fixed (tests) |
| PROC-07 | The full client run gives engine tests no JDK on a Mac with only the vendor JDK | Low | Reproduced | Mac | yes | Fixed (verified) |
| PROC-08 | The subtitle download test checks for subtitles before they are saved | Low | Reproduced | CI | – | Fixed (tests) |
| PROC-09 | The ENG-15 test's second connection can arrive while the proxy's only slot is still taken | Low | Reproduced | CI | – | Fixed (tests) |
| PLAY-13 | No per-stage timing of a start: a slow first frame can't be explained | Low | Measured | Mac | – | Done (tests) |
| ENG-18 | A site whose challenge just failed is parked and tried again at once | Medium | Measured | Mac | – | Fixed (tests) |
| PERF-08 | Playing the episode being prefetched waits for the whole link search | Medium | Measured | Mac | – | Fixed (tests) |
| PERF-09 | A first challenge attempt at an unproven site takes the full 30 s | Medium | Measured | Mac | – | Fixed (tests) |
| PERF-10 | Challenges are solved one at a time | Medium | Measured | Mac | – | Fixed (tests) |
| PERF-11 | Pressing Play on a show's page can start its extension from cold | Low | Measured | Mac | – | Fixed (tests) |
| PERF-12 | Link search starts only when Play is pressed | Medium | Measured | Mac | – | Fixed (tests) |
| PERF-13 | The preferred stream's address is looked up only when the player opens it | Low | Plan | Mac | – | Fixed (tests) |
| PLAY-14 | A mirror that sends nothing holds the start for the full 45 s | High | Measured | Mac | – | Fixed (tests) |
| PLAY-15 | An expired prepared link walks its equally stale mirrors first | Low | Reproduced | Mac | – | Fixed (tests) |
| PLAY-16 | The app can crash when the player's GPU view closes with frames still on the GPU | High | Reproduced | Mac | – | Fixed (verified) |
| ENG-19 | Skipping on leaves the old search's challenges parked | Medium | Reproduced | Mac | – | Fixed (tests) |
| PLAY-17 | Offline or just after sleep, failures are blamed on the sources | Low | Reproduced | Mac | – | Fixed (tests) |
| PLAY-18 | A long wait shows only a spinner | Low | Plan | Mac | – | Done (tests) |
| PLAY-19 | No way to start before the search settles on a link | Low | Plan | Mac | – | Done (tests) |
| PLAY-20 | A start on another source does not say the usual one was missing | Low | Plan | Mac | – | Done (tests) |
| PLAY-21 | Nothing remembers which sources work for a show | Medium | Plan | Mac | – | Done (tests) |
| PLAY-22 | Sources are tried in the same order whatever worked before | Medium | Plan | Mac | – | Done (tests) |
| PLAY-23 | What was learned cannot be seen, reset or turned off | Low | Plan | Mac | – | Done (tests) |
| PERF-14 | The poster preview while an info page loads is not smooth | Low | Maintainer | Mac | – | Done |
| GH-16 | Issue #16: Home fails, "provider could not connect" | – | – | 4 | – | Reply drafted; maintainer posts |
| GH-17 | Issue #17: Intel (x86_64) build | – | – | – | – | Open (maintainer decision) |
| GH-DEPS | Dependabot pull requests #13, #14, #15, #18 | – | – | – | – | Open (maintainer) |

Phases are explained in section 5. **Mac** means the fix is Swift, or its
effect can only be confirmed on the built app.

### Fix log (fix session, branch `claude/zen-rubin-ghtt6v`)

The commits that close or record each item, from `7ee0434`. The session
also added the audit (`1d44b14`), its test baseline (`9c4a6f0`) and the
CI checkpoint records (`0943e8b`, `4901341`, `c476081`, then the Phase 7
and final ones after this log).

| ID | Commits | Status |
|---|---|---|
| LIB-01 | `0ba6933` | Fixed (tests) |
| LIB-02 | `0543ff7` | Fixed (tests) |
| LIB-03 | `e81b44d` | Fixed (tests) |
| LIB-04 | `8892dee` | Fixed (tests) |
| LIB-05 | `b63a8fe` | Fixed (tests) |
| LIB-06 | `e9cae9e` | Fixed (tests) |
| PLAY-01 | `855577b` | Fixed (needs Mac) |
| PLAY-02 | `9c8444d`, `37863f5` | Fixed (needs Mac) |
| PLAY-03 | `864f189` | Fixed (verified) |
| PLAY-04 | `0c9e099`, `5030458` | Fixed (verified) |
| PLAY-05 | `b684eca` | Fixed (verified) |
| PLAY-06 | `9422bbb` | Fixed (tests) |
| PLAY-07 | `827149d` (record only) | Not reproducible |
| PLAY-08 | `ac2d1dc` | Fixed (verified); 2–4 s target not met on cold starts |
| PLAY-10 | `8233348` (record only) | Awaits maintainer (Mac) |
| PLAY-11 | `657e77f` | Fixed (verified) |
| ENG-01 | `5f66d24` | Fixed (tests) |
| ENG-02 | `6443ded` | Fixed (verified) |
| ENG-03 | `c2afcbf` | Fixed (tests) |
| ENG-04 | `cad5f6a` | Fixed (verified) |
| ENG-05 | `1c80f7e` | Fixed (tests); back-off needs Mac |
| ENG-06 | `64854c6` | Fixed (tests) |
| ENG-07 | `9ad851f` | Fixed (tests) |
| ENG-08 | `0f2c56e` | Fixed (tests) |
| ENG-09 | `ef99de6` | Fixed (tests) |
| ENG-10 | `1457845` | Fixed (tests) |
| ENG-11 | `57eddcb` | Fixed (tests) |
| ENG-12 | `0ee5290` | Fixed (tests) |
| ENG-13 | `ba02970` | Step 1 done (tests); cause needs maintainer |
| ENG-14 | `1554e54` | Fixed (tests) |
| ENG-15 | `bd8391a` | Fixed (tests) |
| DATA-01 | `907b2f5` | Fixed (verified) |
| DATA-02 | `3b03769` | Fixed (needs Mac) |
| DATA-03 | `547526b` | Fixed (needs Mac) |
| DATA-04 | `aac50ea` | Fixed (needs Mac) |
| DATA-05 | `56def5a`, `6910f9b` | Fixed (editor verified; Remove and Clean Up by tests) |
| APP-01 | `5414bc3` | Fixed (verified) |
| APP-02 | `14332cd` | Fixed (needs Mac) |
| APP-03 | `8233348` (record only), `8bceeee` | Fixed (tests) |
| APP-04 | `459c026` (record only) | Not reproducible (Mac) |
| PERF-01 | `d2d13ab` | Fixed (verified) |
| PERF-02 | `3fd6744`, `25cd7c5` | Fixed (verified) |
| PERF-03 | `606ad74` | Fixed (verified) |
| PERF-04 | `4ab89c7` | Fixed (tests) |
| PERF-05 | `8438183`, `f40bb39` | Fixed (verified) |
| PERF-06 | `e1a904b` | Fixed (tests) |
| PLAY-12 | `375b3d1` | Fixed (tests) |
| PERF-07 | `5cc18b2` | Fixed (tests) |
| ENG-16 | `d4ff455` | Fixed (tests); clear rate needs maintainer |
| ENG-17 | `bc1d29a` | Fixed (tests) |
| OBS-01 | `92e894c`; its other events in `855577b`, `9c8444d`, `864f189`, `0c9e099`, `6443ded` | Fixed (verified) |
| PROC-01 | `459c026` (review; findings LIB-06, ENG-14, APP-04) | Done (review) |
| PROC-02 | `93c2758` | Done (docs) |
| PROC-03 | `38b6621` | Fixed (tests) |
| PROC-04 | `dae6779` | Fixed (verified) |
| PROC-05 | `bd8fed9` | Fixed (verified) |
| PROC-06 | `76712cb` | Fixed (tests) |
| PROC-07 | `08df9ed` | Fixed (verified) |
| PROC-08 | `d98779b` | Fixed (tests) |
| PROC-09 | `2b8e0f7` | Fixed (tests) |
| PLAY-13 | `5e8b601` | Done (tests) |
| ENG-18 | `32955c3` | Fixed (tests) |
| PERF-08 | `eb00eb4` | Fixed (tests) |
| PERF-09 | `d8fd423` | Fixed (tests) |
| PERF-10 | `b6623f0` | Fixed (tests) |
| PERF-11 | `70ad62c` | Fixed (tests) |
| PERF-12 | `f8d924e` | Fixed (tests) |
| PERF-13 | `ee1e763` | Fixed (tests) |
| PLAY-14 | `86d27e7` | Fixed (tests) |
| PLAY-15 | `256dfda` | Fixed (tests) |
| PLAY-16 | `7647fa5` | Fixed (verified) |
| ENG-19 | `5777660` | Fixed (tests) |
| PLAY-17 | `bfdd19c` | Fixed (tests) |
| PLAY-18 | `95b7103` | Done (tests) |
| PLAY-19 | `6b36b45` | Done (tests) |
| PLAY-20 | `963ec76` | Done (tests) |
| PLAY-21 | `4fe428b` | Done (tests) |
| PLAY-22 | `d96145b` | Done (tests) |
| PLAY-23 | `dbd897c` | Done (tests) |
| PERF-14 | this commit (see its subject) | Done |
| GH-16 | `85d3b33` (draft reply) | Reply drafted; maintainer posts |
| GH-17 | – (out of scope) | Open (maintainer decision) |
| GH-DEPS | – (out of scope) | Open (maintainer) |

---

## 4. Issues in detail

### Phase 1: library regressions (the extension API)

These three were introduced by `f12d5a7` and directly cause "no links" for
bundled and third-party extensions alike. Third-party extensions call
`loadExtractor`, `getAndUnpack` and `safeApiCall` from this library at run
time, so a fix here repairs them all.

#### LIB-01: `getPacked` cuts every standard packed script short

- **High · Reproduced · Was:** A-01.
- **Where:** `library/src/main/kotlin/com/lagradost/cloudstream3/utils/ExtractorApi.kt:897`.
  `f12d5a7` changed `eval\(function\(p,a,c,k,e,.*\)\)` to `.*?\)\)`.
- **Problem:** packer output contains `e(parseInt(c/a)))` in its own body, so
  the lazy match stops there. `JsUnpacker.unpack` needs the
  `}('…',a,c,'…'.split('|')` tail (`JsUnpacker.kt:28`) and returns null.
  `getAndUnpack` then returns the page still packed.
- **Impact:** 17 bundled extractors use `getPacked`/`getAndUnpack`:

  > Gdriveplayer, VidMoxy, Jeniusplay, StreamoUpload, Zplayer, Mp4Upload,
  > Hxfile, Filegram, Fastream, VidHidePro, Streamplay, Vido, Acefile,
  > MixDrop, Filesim, StreamWishExtractor (and its subclasses),
  > RapidVidExtractor.

  Many third-party extensions call the same functions.
- **Fix:** match the packer through its tail, e.g.
  `eval\(function\(p,a,c,k,e,[rd]?\)[\s\S]*?\.split\('\|'\)[^)]*\)\)`.
  Use `[\s\S]` or `DOT_MATCHES_ALL` so multi-line packed scripts work.
  Alternatively restore the old greedy pattern exactly, and add a comment
  saying why it must not be made lazy. Keep the function's signature and its
  null return for no match.
- **Tests:** in `library/src/test/…`:
  - a real one-line packer sample;
  - a sample followed by a second `))` later on the page (greedy-overreach
    case);
  - a multi-line sample;
  - no packed script returns null.

  Assert that `getAndUnpack` output contains the unpacked payload.
- **Done when:** tests pass, and `library/api/library.api` is unchanged.
- **Fix:** restored upstream's pattern exactly, `eval\(function\(p,a,c,k,e,.*\)\)`,
  with a comment saying why it must stay greedy. `.` does not cross line
  breaks, so the greedy match ends at the last `))` on the packer's own line,
  not later in the page; `JsUnpacker` anchors on the `.split('|')` tail and
  ignores anything after it. The anchored, line-spanning pattern was not
  adopted: it changes what `getPacked` returns compared with upstream (and
  what `getAndUnpack` returns for pages upstream leaves packed), which the
  library rules allow only with the maintainer's approval. A packer that is
  itself broken across lines is therefore still not unpacked, as upstream;
  the maintainer chose to leave it so (2026-12-10).
  Tests: `PackedScriptTest`, on real packer output (checked by evaluating it
  in a JavaScript engine): a one-line page, a later `))` on the same line, a
  multi-line page, and a page with no packed script. `library.api` unchanged.

#### LIB-02: JW Player `addMarks` corrupts already-quoted keys

- **High · Reproduced · Was:** A-02.
- **Where:** `library/…/extractors/helper/JWPlayerHelper.kt:150-154`.
- **Problem:** `\b"?$str"?\s*:` can't match at the opening quote, so
  `"file":` becomes `""file":`. The previous version (`"?$str"?` everywhere)
  also rewrote matches inside values, e.g. URLs containing `/file/`.
- **Impact:** `tryParseJson` fails for pages that already use quoted keys:
  - sources fall back to a bare `.m3u8` scan, losing labels and non-HLS files;
  - subtitles are always lost.

  Users: the 16 extractors that call `JwPlayerHelper.extractStreamLinks`
  or `canParseJwScript`: Fastream, Filegram, Filemoon, Filesim, GamoVideo,
  Hxfile, JWPlayer, Jeniusplay, LuluStream, StreamWishExtractor (and its
  subclasses), StreamoUpload, Supervideo, Up4Stream, VidHidePro, Vidmoly and
  Vtbe.
- **Fix:** quote only bare keys in key position, e.g.
  `(?<=[{,\s])$str(?=\s*:)` → `"$str"`. Leave already-quoted keys and any
  occurrence inside a string value untouched.
- **Tests:** four cases:
  1. unquoted keys;
  2. quoted keys;
  3. a URL value containing `file`;
  4. a value containing `file:`.

  Also a mixed object. Parse each result as JSON.
- **Fix:** `addMarks` now matches string literals first and keeps them as
  they are, and quotes a listed key only when it is bare and in key position
  (after `{`, `,` or whitespace, before optional spaces and `:`). Quoted keys,
  URLs containing `/file/` and values containing `file:` are untouched; any
  array that upstream's version turned into valid JSON still parses. The
  lookbehind suggested above, on its own, would still rewrite a value such as
  `"a file: b"`. `addMarks` is private; `library.api` unchanged. Tests:
  `JwPlayerHelperTest`: bare keys, quoted keys, a key name inside a URL, a key
  and colon inside a value, and mixed keys with uneven spacing, checking both
  the links and the subtitles.

#### LIB-03: `safeApiCall` rethrows timeouts and aborts the whole `loadLinks`

- **High · Confirmed · Was:** A-08 (raised from Medium: a direct cause of lost
  links).
- **Where:** `library/…/mvvm/ArchComponentExt.kt`. `throwAbleToResource` has
  `is CancellationException -> throw throwable` (around `:196`), and
  `safeApiCall` catches and rethrows `CancellationException` (around `:211`).
  Both were added by `f12d5a7`.
- **Problem:** `withTimeout` inside `safeApiCall` throws
  `TimeoutCancellationException`, a `CancellationException`. Upstream mapped
  it to `Resource.Failure`; here it escapes. In
  `amap { safeApiCall { withTimeout(…) { … } } }`, `awaitAll` rethrows it, the
  `coroutineScope` cancels the sibling branches, and `loadLinks` fails as
  `timeout`.
- **Impact:** one slow mirror's local timeout drops every link not yet
  streamed.
- **Fix:** rethrow only real cancellation of the *calling* coroutine:
  `if (throwable is CancellationException && throwable !is TimeoutCancellationException) throw throwable`,
  or check `currentCoroutineContext().isActive`. Map a
  `TimeoutCancellationException` to `Resource.Failure` as upstream does. Keep
  the `launchSafe` change only if it doesn't swallow real cancellation.
- **Tests:**
  - an `amap` of three branches, one of which times out inside `safeApiCall`;
    the other two must still deliver;
  - cancelling the caller still propagates.
- **Fix:** `throwAbleToResource` maps a `CancellationException` as upstream
  again (through its cause, else `safeFail`). `safeApiCall` rethrows a
  `CancellationException` only when the calling coroutine is no longer
  active, checked inside `ioWork`'s `withContext` (a child of the caller).
  So caller cancellation still propagates, which was F-library-06's intent,
  while an inner `withTimeout` or a cancelled `Deferred` it awaited becomes a
  `Resource.Failure`, as upstream. `launchSafe` keeps `f12d5a7`'s rethrow: it
  never swallows real cancellation, and for a launched job the only
  difference from upstream is one log line. `library.api` unchanged. Tests:
  `SafeApiCallTest`: an `amap` of three branches, one timing out, returns two
  successes and one failure; cancelling the caller cancels the call and the
  code after it never runs; a timeout maps to `Resource.Failure`.

---

### Phase 2: playback reliability

#### PLAY-01: the stall policy switches mirrors on small buffers

- **High · Confirmed · Was:** P1.
- **Where:**
  - `client/Sources/ViewModels/PlayerViewModel.swift:1426` (`StallPolicy`:
    `minimum` 1 s, `long` 12 s, `count` 3, `window` 90 s), `:1437`
    (`trackStall`), `:1459` (`switchMirrorForStalls`);
  - `client/Sources/UI/Player/MetalVideoView.swift:359`
    (`cache-pause-wait=1`).
- **Problem:**
  - mpv resumes after 1 s of buffer, so a slow connection produces many short
    stalls, and three in 90 s switch the mirror.
  - A single 12 s stall also switches.
  - `seekTarget` is cleared when `time-pos` reaches the target or at
    playback-restart, so an underrun right after a user seek counts as a
    stall.
  - A switch discards the buffer (up to 128 MiB), always moves down the list
    and never returns.
  - The policy can't tell a bad mirror from a slow network.
  - There is no setting.
- **Fix:**
  1. Set `cache-pause-wait` to 4 s (D1).
  2. Ignore buffering within 10 s after any load, seek or user resume.
  3. Decide on starvation, not counts: switch only when the cumulative stalled
     time exceeds 30 s within 120 s, or one stall exceeds 25 s, **and** the
     demuxer cache's input rate (`raw-input-rate` in mpv's `demuxer-cache-state`,
     or the `cache-speed` property)
     stays below the stream's bitrate (`video-bitrate` + `audio-bitrate`).
  4. Don't switch while offline (`ConnectivityMonitor`), or when the last two
     sources also starved (the network is the bottleneck).
  5. Add Settings ▸ Playback ▸ "When a source keeps buffering": Ask (default),
     Switch automatically, Do nothing. "Ask" shows a non-blocking pill: "This
     source is slow — Switch to <name>?" with Switch / Keep.
  6. Prefer a mirror on a different host when switching.
  7. Log `player.stall_failover` with reason, stalled seconds and cache speed
     (OBS-01).
- **Tests:** extend `PlayerFeatureTests` (it already drives `stallPolicy`):
  - post-seek buffering never switches;
  - three 1 s stalls don't switch;
  - sustained starvation does;
  - offline does not;
  - "Do nothing" never switches;
  - "Ask" surfaces the prompt and switches only on accept.
- **Done when:** on the Mac, a 4K stream on a throttled link (Network Link
  Conditioner) buffers but stays on its source unless starved for 30 s.
- **Fix:** on-demand video switches only on starvation (`StarvationPolicy`,
  decision D1): 30 s stalled within 120 s, or one 25 s stall, counting
  nothing within 10 s of a load, seek or resume, and only while the
  `cache-speed` average of the last 10 s, in bits, is below `video-bitrate` +
  `audio-bitrate` (an unknown rate counts as slower). It never switches
  offline, while paused, or once two sources of the same play request have
  starved; it then says once that the connection looks too slow. The next
  source is the first untried one on another host, else the next one.
  Settings ▸ Playback ▸ "When a source keeps buffering": Ask (default; a
  non-blocking card with Switch and Keep, up for 30 s, and Keep is final for
  that load), Switch Automatically, Do Nothing; the setting is backed up with
  the others. `cache-pause-wait` is 4 s. Live streams keep ADR-0022's policy
  (one 12 s stall or three of 1 s within 90 s reconnect), unchanged. Logs
  (OBS-01): `player.stall_failover`, `player.stall_prompt` and
  `player.stall_held` (why: offline, network, keeping_up, setting, kept,
  no_mirror), each with reason, stalled seconds and cache speed. Tests in
  `PlayerFeatureTests`: short stalls against sustained starvation, one long
  stall, buffering right after a seek, offline and a download that keeps up,
  Do Nothing, Ask with Keep and with Switch, two starved sources, the host
  preference, buffering while loading. Not compiled or run here.

#### PLAY-02: a stream that drops mid-file is treated as the episode's end

- **High · Likely · Was:** P4.
- **Where:** `PlayerViewModel.swift:1322` (`handleEndOfFile`), and
  `MetalVideoView.swift:327` (`keep-open=always`) with `reportEndOfFile`.
- **Problem:** mpv reports a stream it can no longer read (expired signed URL,
  connection reset after FFmpeg's reconnects, an HLS playlist that stops) as
  `eof-reached`. `handleEndOfFile` has no position check for on-demand video,
  so it auto-advances to the next episode or closes the window. Live streams
  already distinguish this (`handleLiveEndOfFile`).
- **Fix:** if `duration > 0` and
  `elapsed < duration − max(30 s, 0.03 × duration)`, treat the EOF as an
  interruption, not the end:
  1. reload the same link at `elapsed`, once;
  2. if that fails, go to PLAY-03's fresh-link path;
  3. then fail over.

  Log `player.premature_eof`. Unknown duration keeps today's behaviour.
- **Tests:**
  - EOF at 40 % reloads at the position, doesn't advance or close;
  - EOF within the last 30 s advances as before;
  - EOF with unknown duration behaves as today.
- **Verify first on the Mac:** start a progressive MP4 through a local server
  that closes the connection mid-file; confirm mpv reports `eof-reached`.
  Record the result here.
- **Reproduced (fix session, Linux):** mpv 0.37 with FFmpeg 6.1 (the app
  bundles mpv 0.41), using the app's options (`keep-open=always`, the cache
  settings and the `stream-lavf-o` reconnect options). A 120 s MP4 served by
  a local server with Range support, which closed the connection at 40 %
  (byte 2,904,547 of 7,261,368):
  - retries answered 403 (an expired signed URL): `eof-reached=true` at
    `time-pos` 47.04 of 120.02 s, no `end-file` error;
  - retries closed without a response: the same, at 47.04 s;
  - retries served normally (control): FFmpeg reconnected and `eof-reached`
    came at 119.96 s.

  A reload whose URL answers 403 ends with `end-file reason=error` ("loading
  failed"), which the app already handles as a failed mirror. Still to
  confirm on the Mac with mpv 0.41.
- **Fix:** `handleEndOfFile` treats an end more than `max(30 s, 3 %)` before a
  known duration as an interruption. It reloads the same link at the
  position, once per interruption. If that reload breaks off again within
  60 s, the normal failure path follows (`handlePlaybackError`: the next
  mirror; PLAY-03 adds fresh links). If the reload gets no further than 5 s,
  the file really ends there (its duration was wrong), so the end is treated
  as real, as before. An unknown duration and the last 30 s behave as
  before. Log (OBS-01): `player.premature_eof` with position, duration and
  outcome (`reload`, `failed_again`, `ends_here`). Tests in
  `PlayerFeatureTests`: the threshold, a reload at 40 %, a reload that gets
  no further, a reload that breaks off again, and the real end or an unknown
  duration advancing as before. Not compiled or run here.

#### PLAY-03: expired links are retried as-is; no fresh resolution for VOD

- **High · Confirmed · Was:** P5.
- **Where:** `PlayerViewModel.swift:1300` (`retryPlayback` reloads
  `selectedLinkIndex`) and `:1284` (`handlePlaybackError` walks the session's
  original links). Only live recovery calls `freshLinks` with
  `refresh: true` (`:140`, `:2453`).
- **Problem:** signed URLs expire. After a pause or a slow start, every mirror
  in the session may be dead, so the app shows "All N mirrors failed" for a
  title that plays when reopened. In the worst case this takes
  N × (45 s load deadline) before the error.
- **Fix:**
  - On the first "all mirrors failed", and on Retry: call
    `links(provider, data, refresh: true, budgetMs:)` once per failure
    episode, re-rank, replace the untried mirrors and resume at `elapsed`.
    Show "Getting fresh links…".
  - When resuming after a pause longer than 10 minutes, refresh in the
    background before the user presses Play, if the link carries no extractor
    keep-alive.
  - Bound it: one refresh per failure episode, reset after 60 s of healthy
    playback.
- **Tests:**
  - all mirrors fail → one refresh → plays the fresh link at the same
    position;
  - a refresh that returns nothing → error card;
  - Retry triggers a refresh;
  - there is never more than one refresh per failure episode.
- **Fix:** when the last mirror fails, once the progressive resolution has
  finished delivering links, the player asks the provider for fresh links
  (`refresh: true`, 30 s budget) and shows "Getting fresh links…". The fresh
  links are ranked and put first among the untried mirrors; the links
  already tried keep their places. Playback resumes at the position, and a
  refresh that finds nothing shows the error card as before. The same path
  follows a failed PLAY-02 reload, before any other mirror. Automatic
  refreshes are bounded to one per failure, and allowed again after 60 s of
  playback past that point. Retry is the user's action, so it always asks
  once more. After 10 minutes paused, a link without an extractor keep-alive
  gets fresh links in the background, placed first among the untried
  mirrors. Nothing reloads behind the pause or on Play: a link that is still
  valid keeps its buffer, and one that expired fails over straight to a
  fresh link. Live streams, local files and trailers are unchanged. Log
  (OBS-01): `player.links_refreshed` with reason (`all_failed`,
  `premature_eof`, `retry`, `pause`), outcome and link count. Tests in
  `PlayerFeatureTests`: all mirrors fail then fresh links play at the
  position, a refresh that finds nothing, one automatic refresh per failure
  with Retry asking again, a failed reload after a premature end, a long
  pause, and a brief pause or a kept-alive link. Not compiled or run here.

#### PLAY-06: URLs with spaces, brackets or stray `%` are rejected

- **High · Confirmed · Was:** P6.
- **Where:**
  - engine `engine/src/main/kotlin/com/lagradost/macos/MediaResourcePolicy.kt:15`:
    rejects whitespace, and anything strict `java.net.URI` refuses, e.g.
    `[ ] | { } ^ "` in the path;
  - client `client/Sources/Services/Playback/MediaResourcePolicy.swift:39-58`:
    rejects `value <= 32`, and `%` not followed by two hex digits.
  - Also applied to subtitles, audio tracks and playlist segments.
- **Problem:** direct file hosts serve names like
  `…/[Group] Show - 01 (1080p).mkv`. Android plays them (OkHttp and ExoPlayer
  percent-encode). Here the link is skipped as `invalid`.
- **Fix:**
  - Add a single normaliser, used by both the engine (before
    `MediaResourcePolicy.link`, in `LinkIntake.convert` and `cleanSubtitle`)
    and the client (before `remoteURL`). It percent-encodes characters illegal
    in their component: space → `%20`, and `[ ] | { } ^ " < > \` and
    non-ASCII → UTF-8 percent-encoding in path, query and fragment. A `%` not
    followed by two hex digits becomes `%25`.
  - Leave valid `%XX` sequences, the query's byte order, and all reserved
    delimiters untouched, so signatures still match.
  - Keep rejecting control characters, user-info, non-http(s) schemes and
    empty hosts.
  - Mirror OkHttp's `HttpUrl` canonicalisation (the engine can use
    `toHttpUrlOrNull()` as a reference in tests).
  - Run the normaliser before `URLSanitizer` (SEC-04 stays in force).
- **Tests:**
  - Kotlin: table tests with spaces, brackets, pipes, unicode, `100%`,
    already-encoded input (idempotent), and a signed query with `%2F`
    preserved byte-for-byte.
  - Swift: the same table in `MediaResourcePolicyTests`.
- **Fix:** `MediaResourcePolicy.normalizedURL` in the engine runs at intake,
  before validation: `RemoteProvider.cleanLink` (URL, playlist segments,
  audio tracks; `LinkIntake.convert` and worker results both pass there),
  `cleanSubtitle`, and trailer URLs. In the path, query and fragment it
  encodes space, `` " < > ^ ` { | } [ ] `` and non-ASCII (UTF-8), and turns a `%`
  that starts no escape into `%25`. A path's `\` becomes `/`, because that
  is how OkHttp and browsers read it, so the request matches Android's; in a
  query it is encoded. Surrounding whitespace is trimmed, as OkHttp does.
  The scheme and authority are never touched. Valid escapes, delimiters and
  query byte order are kept, so the signed-query fixture is unchanged, and
  the function is idempotent. `remoteURL` stays strict, so control
  characters, other schemes, user-info and empty hosts are still refused,
  and SEC-04 (`URLSanitizer`) runs after it as before.
  **Client:** no normaliser was added there. Every remote URL the player
  gets comes through the engine's intake (provider links, subtitles,
  trailers), and the rest are generated locally (relay addresses, local
  files). The client's last boundary deliberately never repairs a URL (its
  comment and tests say so), so it stays as it is. A Swift test pins the
  contract instead: the engine's normalised outputs pass
  `PlaybackResource.remote` unchanged.
  Tests: `MediaResourcePolicyTest` (the table checked against OkHttp's
  parsing of the raw spelling: the same host, path segments, query values
  and fragment; idempotence; signed bytes kept; nothing the policy refuses
  becomes acceptable; links, segments, audio tracks and subtitles);
  `LinkPipelineTest` (a bracketed file name and its subtitle are emitted, not
  skipped). The three new policy tests fail with the normaliser disabled.
  Swift: `MediaResourcePolicyTests`, not run. On the Mac: a link with `[ ]`
  in its name plays (§8, phase 2).

#### ENG-01: cancelled calls kill the worker; kills count towards quarantine

- **High · Confirmed · Was:** P3 (engine part).
- **Where:**
  - `engine/…/worker/WorkerClient.kt:156` (`abandon`: kill after
    `CANCEL_GRACE_MS` = 3 s, `:388`) and `:353` (`handleExit`:
    `killReason != null` ⇒ not expected);
  - `worker/WorkerRuntime.kt:124` (`recordCrash`), `:256`
    (`CRASH_BUDGET = 3` per hour, then quarantine).
- **Evidence:** 3× `worker.killed "A call ignored cancellation (cancelled)"`
  and 11 `worker_terminated` failures in the log.
- **Problem:** a client cancellation (closing the player while it resolves,
  changing episode, leaving a slow search, PLAY-05) kills the whole worker if
  the extension doesn't stop within 3 s. Every other call on it then fails,
  and the kill counts as a crash. Three in an hour quarantines the extension.
- **Fix:**
  1. Distinguish *caller cancelled* from *deadline passed*. On caller
     cancellation, send `CANCEL` and stop waiting, but don't kill. Let the call
     finish in the background and discard its result.
  2. Cap abandoned-but-running calls per worker (e.g. 4). Past the cap, mark
     the worker for recycling once its other calls finish; never kill mid-call
     for this.
  3. Kill only on deadline expiry plus grace, as today.
  4. Never `recordCrash` for a kill whose reason is cancellation, or for a
     planned recycle.
  5. An abandoned call still counts as busy for `reapIdle` and eviction until
     it ends.
- **Tests (engine):**
  - a fixture call that ignores cancellation: the caller is released at once,
    the worker survives, a concurrent call on the same worker succeeds, and
    the crash count stays 0;
  - a deadline overrun still kills and counts.

  The existing fixtures `HostileApi` and `LoopExtractor` can drive this.
- **Fix (decision D9):** `WorkerClient` treats a caller's cancellation
  apart from a deadline. It sends `cancel` and releases the caller at once,
  but schedules no kill. The call stays pending, so it counts as busy for
  `reapIdle` and eviction until it ends; its events are dropped and its
  answer discarded. Its own deadline still runs, so an extension that ignores
  cancellation *and* overruns its budget is killed and counted as before.
  More than four abandoned calls mark the worker for recycling; the pool
  stops it, under its lock, once it is idle (`WorkerPool.recycleIfIdle`, from
  the last call's end, a released call slot or `reapIdle`). That is a planned
  stop, never counted as a crash. Calls the caller left cannot ask for
  solves or page loads. `docs/Security.md` updated. Tests: the new
  `WorkerCancellationTest`, with a real threaded fake worker that ignores
  `cancel`:
  - a cancelled call is left to finish while a concurrent call runs past
    the old 3 s grace;
  - deadline overruns still kill and count, with or without the caller;
  - four abandoned calls are tolerated and the fifth marks the worker;
  - the pool recycles it with no `worker.killed` and no `worker.crashed`.

  With the old cancellation line restored, every one of these fails with the
  production message "A call ignored cancellation (cancelled)".

#### ENG-06: lock-order inversion between publish/detach and provider lookup

- **Medium · Confirmed · Was:** A-03.
- **Where:**
  - `engine/…/PluginBridge.kt:259-299`: `publish` and `detach` take
    `allProviders` → `extractorApis` → `apisLock`, through
    `addPluginMapping`/`removePluginMapping`;
  - `library/…/MainAPI.kt:136-166`: `getApiFromNameNull` takes `apisLock` →
    `allProviders.withLock`.
  - Also: the rollback at `PluginBridge.kt:280` writes `APIHolder.apis` and
    `apiMap` without `apisLock`.
- **Impact:** a deadlock during install, update, uninstall or worker start.
  In a worker this ends as a 60 s start timeout, counted as a crash (see
  ENG-01).
- **Fix:**
  - In `getApiFromNameNull`, read `apiMap` under `apisLock`, release it, then
    search `allProviders` under its own lock. Never hold both.
  - Do the rollback writes under `apisLock`.
  - Write the lock order down at the lock declarations.
- **Tests:** a concurrency test with lookups for unmapped names running in a
  loop while publishing and detaching in a loop; it must finish within a
  timeout.
- **Reproduced (fix session):** `ProviderRegistryLockTest` runs four
  threads looking up unmapped names while another publishes and detaches
  2,000 times. On the old code the JVM reported `lookup-1`, `lookup-4` and
  `publisher` deadlocked within a minute.
- **Fix:** `getApiFromNameNull` reads `apiMap` under `apisLock`, releases it,
  then searches `allProviders` under that list's own lock, so the two are
  never held together. The rollback in `PluginBridge.publish` restores
  `apis` and `apiMap` through `APIHolder.restorePluginMappings`, which takes
  `apisLock`. That helper is new and marked `@InternalAPI`: the ABI dump
  excludes it, `library.api` is unchanged, and an extension cannot call it
  without an explicit opt-in. The lock order is written at `apisLock` and at
  `publish`. A lookup racing a publish now sees either state, as with any
  read outside the lifecycle lock. The test passes, and `:library:test` and
  `checkKotlinAbi` pass.

---

### Phase 3: fast, reliable episode changes

#### PLAY-04: the next-episode prefetch expires before it is used

- **Medium · Confirmed · Was:** P2.
- **Where:** `PlayerViewModel.swift:298` (`prefetchThreshold = 0.8`), `:2036`
  (`preloadLeadTime = 60`), `:2038` (`preparedEpisodeLifetime = 180 s`),
  `:2008` (prefetch), `:2055` (queue); and the engine link cache TTL of 3 min
  (`ProviderExecutor.kt:340`).
- **Problem:** the gap between prefetch and use is 0.2·D − 60 s. That exceeds
  the 180 s lifetime for any runtime over 20 minutes, so the preload and the
  prepared start almost never happen.
- **Fix:** start the prefetch at `max(0.8·D, D − 150 s)` (and at the Up Next
  or credits start if earlier). If the prepared links are older than their
  lifetime when needed, resolve again in the background at the 60 s mark.
  Keep the lifetime at 180 s; signed URLs expire.
- **Tests:**
  - for D = 24 min and D = 45 min, the prepared links are within their
    lifetime at the queue time and at the end;
  - seeking back out of the window still cancels.
- **Fix:** confirmed in the code: with the prefetch at 0.8·D and the queue at
  D − 60 s, the gap is 228 s for 24 minutes and 480 s for 45, past the 180 s
  lifetime, so `queueNextEpisodeIfDue` found the links expired.
  `PlayerViewModel.prefetchStart` now gives `max(0.8·D, D − 150 s)`, or the
  Up Next countdown or credits start if earlier (credits only past half-way,
  as `UpNextPolicy` already requires). That leaves 90 s to resolve before the
  queue, and the links are at most 150 s old at the end. If the prepared
  links have expired when the 60 s window opens (a long pause), they are
  fetched again in the background, once per episode, and queued when they
  arrive. The lifetime stays 180 s. The prefetch now goes through an
  injectable `prefetchLinks`, like `freshLinks`. Log (OBS-01):
  `player.prefetch` with reason (`ahead`, `expired`), outcome (`ok`, `none`,
  `failed`) and the number of usable links. Tests in `PlayerFeatureTests`:
  the schedule for 24 and 45 minutes, the Up Next, credits and short-episode
  cases, no prefetch at 80 % of 45 minutes and the links still queued at
  D − 60 s, seeking back still drops the queued entry, and expired links
  fetched again once.

#### PLAY-05: playing an episode cancels its own in-flight prefetch

- **Medium · Confirmed · Was:** P3 (client part).
- **Where:** `PlayerViewModel.swift:380`: `play()` cancels `prefetchTask`
  unconditionally.
- **Problem:** if the prefetch for episode N+1 is still running when N+1
  starts, the prefetch is cancelled, which can kill the worker (ENG-01), and
  an identical second resolution starts.
- **Fix:** keep the prefetch's `(provider, detailsURL, data)`. When `play()`
  targets the same episode, await the in-flight prefetch, with the usual
  "Finding streams…" UI, instead of cancelling it. Fall back to normal
  resolution if it fails. ENG-07 covers the engine side.
- **Tests:** starting the prefetched episode mid-prefetch issues no second
  links request and plays the prefetched links.
- **Fix:** confirmed: `play()` matched only a completed prefetch
  (`nextEpisodeLinks`) and cancelled `prefetchTask` unconditionally. The
  prefetch now keeps its request and target (`Prefetch`: generation,
  provider, details URL, data). When `play()` targets exactly that episode,
  in the same session generation and with nothing prepared yet, it shows
  "Finding streams…" and waits for that request instead of cancelling it.
  If it brings usable links they play; if it fails or finds none, the
  episode resolves as before. The wait has the same engine budget as any
  resolution, but it ends with the whole list rather than at the first link
  plus the 1.5 s grace a streaming resolution would use. Any other `play()`,
  `playResolved` and `close()` cancel the request as before
  (`cancelPrefetch`). Log (OBS-01):
  `player.prefetch` with reason `awaited`. Tests in `PlayerGuardTests`: the
  episode started mid-prefetch makes one links request, no resolution, and
  plays the prefetched link; a prefetch that fails while awaited falls back
  to resolving.

#### ENG-02: workers recycled above 256 MB, i.e. after almost every use

- **High · Confirmed · Was:** E1.
- **Where:** `engine/…/worker/WorkerRuntime.kt:243`
  (`DEFAULT_MAX_IDLE_RESIDENT_BYTES` = 256 MB) and `:412` (`reapIdle`, every
  60 s).
- **Evidence:**
  - 49 `worker.recycled` events, all between 256 and 357 MB resident.
  - The playback extension's worker was recycled 8 times in 80 minutes, three
    times within 10–43 s of a `player.first_frame`.
  - First frames took 4.5–15.3 s.
- **Problem:** a JVM worker that did any work sits at 260–360 MB resident, so
  it is stopped a minute after going idle. The next call pays a JVM start plus
  extension init, and in-memory extension state is lost.
- **Fix:**
  1. Raise the threshold to 512 MB (D4). Better: have the worker report its
     used heap after each call and recycle on heap, not RSS.
  2. Add a pin API: `POST /workers/pin {provider}` / `unpin`, or a lease tied
     to the player's verifier and relay lifetime. The player pins the
     current title's provider while a session is open; a pinned worker is
     never recycled or idle-stopped.
  3. Don't recycle within 2 minutes of the last call.
- **Tests (engine):**
  - an idle worker under the new threshold survives `reapIdle`;
  - a pinned worker survives past `idleStopMs`;
  - unpinning restores normal reaping.
- **Fix:** confirmed: `reapIdle` stopped any idle worker over 256 MB a
  minute after its last call. Now (D4, the default):
  1. the threshold is 512 MB resident (`DEFAULT_MAX_IDLE_RESIDENT_BYTES`);
     the heap-based variant was not needed for this;
  2. no worker is recycled for memory within 2 minutes of its last call
     (`RECYCLE_GRACE_MS`);
  3. `POST /workers/pin {provider}` → `{pinId}` and `POST /workers/unpin
     {pinId}`. A pinned worker is never idle-stopped, recycled (for memory or
     for abandoned calls, ENG-01) or evicted for capacity. A pin lasts at
     most 6 hours, at most four exist, a retired generation's pins lapse,
     and locking the app drops them all, because the app closes the player
     behind the lock; so `/workers/unpin` did not need to pass the lock gate.
     The player pins its title's provider in `play()` (not for local files),
     keeps the pin across episodes of the same provider, releases it in
     `close()`, releases a pin that answers after the window closed, and pins
     again after an engine restart. The IPC contract version is unchanged:
     the routes are additive and the client refuses a mismatched engine
     anyway.

  Log (OBS-01): `worker.pinned` and `worker.unpinned` with the installation
  id. `reapIdle` now returns the installations it stopped, for the tests.
  Engine tests in `WorkerAdmissionTest`: 400 MB is kept; 600 MB is kept a
  minute after the last call and recycled after two; a pinned worker
  survives past `idleStopMs` at 10 GB, isn't evicted when the pool is full,
  and is reaped once unpinned; pins are capped, expire, and are dropped by
  the lock. The existing memory-recycle test now reaps past the grace.
  Client tests in `PlayerFeatureTests`: pinned once per provider, kept for
  the next episode, pinned again after an engine restart, released on close;
  a late pin is released. Docs: `ipc-api.md`, `Security.md`.

#### ENG-07: no de-duplication of identical in-flight link requests

- **Medium · Confirmed · Was:** P3 (engine part).
- **Where:** `engine/…/ProviderExecutor.kt:431` (`loadLinksStreaming`). The
  cache only serves *completed* results.
- **Fix:** single-flight per `(providerId, data, refresh=false)`. A second
  request for the same key attaches to the running resolution: it replays the
  links and subtitles emitted so far, then follows live. Cancelling one
  subscriber doesn't cancel the shared work while another subscriber remains.
- **Tests:** two concurrent streaming requests for the same data run the
  extension once and both receive every link; cancelling one leaves the other
  intact.
- **Fix:** confirmed: two requests for the same data each ran the extension
  (the test saw two runs). `loadLinksStreaming` now shares one resolution
  per provider, data and `budgetMs` when `refresh` is false; the budget is
  part of the key so no caller waits past its own budget or gets a result
  cut short by someone else's. The cache check is unchanged and comes first.
  The resolution runs in an engine scope; each request has its own unlimited
  channel, filled under one lock with what was reported so far and then
  with each new link or subtitle, so every request sees them in order and a
  slow one never holds up the others. All get the same response, or the
  same exception. A request that leaves stops waiting; the last one to leave
  cancels the resolution, so a lone request behaves as before (and on the
  worker path ENG-01's cancel applies). Only `ExtractorRoute` is carried in a
  coroutine context, and it is never set around link resolution, so nothing
  is lost by running outside the caller. `refresh: true` still runs on its
  own. Tests in `LinksStreamingTest` (both failed before the change): a
  second request mid-resolution gets the replayed link, then the live one
  and the subtitle, the extension runs once and both responses match;
  cancelling one request leaves the shared work running for the other, and
  cancelling a lone request cancels the extension. `ipc-api.md` updated.

---

### Phase 4: network clarity

#### ENG-04: DNS fallback undoes DoH; filtering resolvers block providers

- **Medium · Confirmed · Was:** E3.
- **Where:**
  - `engine/…/network/DohProviders.kt:70` (`FallbackDns`: any
    `UnknownHostException` → `Dns.SYSTEM`);
  - the Settings footer in `client/Sources/UI/Settings/NetworkSettingsView.swift`.
- **Evidence:**
  - 104 `network.doh_fallback` events.
  - AdGuard (a filtering resolver) was in use for 29 launches.
  - Issue #16 shows the same pattern with CIRA Canadian Shield.
- **Fix:**
  - Fall back to the system resolver only on DoH *transport* failure
    (connect, timeout, TLS, HTTP error from the resolver). Not on NXDOMAIN,
    and not on an empty or blocked answer (`0.0.0.0`, `::`).
  - Mark filtering resolvers (AdGuard, CIRA Shield, Quad9 with blocking,
    Cloudflare for Families) in the picker: "may block streaming sites".
  - Update the footer text accordingly.
- **Tests:** `FallbackDns` with a fake primary that throws NXDOMAIN-style vs
  IO-style failures; only the latter falls back.
- **Fix:** `FallbackDns` keeps the DoH resolver's answer. OkHttp's
  `DnsOverHttps` (5.3.2, read from its bytecode) reports the resolver's
  verdicts as an `UnknownHostException` without a cause (`<name>: NXDOMAIN`,
  `<name>: SERVFAIL`, or `<name>` when no addresses came back) and transport
  failures with the `IOException` as the cause. Only the second kind falls
  back, as does a name `DnsOverHttps` declines to look up (single-label names
  such as `localhost`). When the A and AAAA queries fail differently, a
  suppressed NXDOMAIN or SERVFAIL counts as the answer. An answer of only
  `0.0.0.0` or `::` now fails as unresolved (`network.doh_blocked {host}`)
  instead of being returned. The worker egress proxy then refuses it as
  `unresolved`, not `restricted address`. The fallback log names the cause
  class, not the message. Names that resolve only on the local network
  (split DNS, `.local`) no longer fall back after an NXDOMAIN; every engine
  path already refused private addresses, so nothing reachable before is
  lost. `DohProvider.filtering` marks AdGuard (its default, ad-blocking
  endpoint) and Quad9 (9.9.9.9 blocks threat-listed names);
  `/settings/network` sends it on each resolver (additive). Canadian Shield
  is not marked: the endpoint here is CIRA's "Private" tier, which does not
  filter. Cloudflare for Families is not offered. The picker shows
  "AdGuard (may block streaming sites)", and the footer says the system
  resolver is used only when the encrypted one can't be reached, plus advice
  when a filtering resolver is selected. Tests: `DohFallbackTest` runs a real
  `DnsOverHttps` against a local fake resolver (NXDOMAIN, SERVFAIL, empty,
  blocked: no fallback; HTTP 503 and a closed port: fallback; `localhost`:
  fallback) and fake primaries (IO cause, NXDOMAIN, mixed). Six of its ten
  tests failed before the change. XCTest: `testFilteringResolversAreMarked`.

#### ENG-05: DNS failures reported as "no data"; dead providers retried forever

- **Low · Confirmed · Was:** E4.
- **Evidence:** Extension B's domain returns NXDOMAIN; that produced 68
  details failures classified `provider_no_data`, and 74
  `worker.egress_refused reason=unresolved`.
- **Fix:**
  - When a call's egress was refused as `unresolved` during that call, report
    failure code `dns_unresolved` ("This site's address couldn't be found.
    The site may be down or blocked by your DNS."), whatever the extension
    returned.
  - Back off background callers (episode checker, release-year hydrator) per
    provider after repeated DNS failures: 1 h, then 6 h, then 24 h.
- **Tests:**
  - engine: a call during which egress reports `unresolved` returns
    `dns_unresolved`;
  - client: the back-off schedule.
- **Fix:** the code already had `dns_failure` for exactly this (the
  message, retry and status the client knows), so the call reports that code
  rather than a second one with the same meaning; its message now reads
  "The provider's site address couldn't be found. The site may be down, or
  blocked by your DNS; try another DNS server in Settings ▸ Network, or a
  VPN." How the worker learns it: `WorkerEgressProxy` answers a name that
  didn't resolve with SOCKS reply 4 ("host unreachable") instead of 2 ("not
  allowed"); other refusals are unchanged. The JDK reports reply 4 as
  `SocketException("SOCKS: Host unreachable")`, and OkHttp 5.3.2 (checked in
  its bytecode) and `URLConnection` report every failed connect to the
  default `ProxySelector`, so the worker's selector counts these refusals
  (`WorkerEgress.unresolved`) even when the extension swallows the error.
  `WorkerMain` takes an `EgressWatch` when each call starts; if the count
  moved during the call, the call's failures with codes `provider_no_data`,
  `provider_failure` or `network_failure` become `dns_failure`
  (`OperationFailures.unresolved`): the error frame, the search failure, and
  each failure in a home page, link or routed-extraction response. An HTTP answer, a timeout or
  an incompatible extension keeps its code, and `redactedCause` is kept.
  Calls overlap in a worker, so a failing call that ran alongside another
  one's dead site is reported the same way; a call that succeeded never is.
  The distinct reply tells a worker nothing new: its sandbox already lets it
  resolve names through mDNSResponder. With ENG-04, a resolver's blocked answer (`0.0.0.0`) now counts as
  unresolved too. Client: `ProviderBackoff` (in `EpisodeUpdateChecker.swift`,
  shared by the episode checker and the release-year hydrator) pauses a
  provider for 1 h after a `dns_failure`, then 6 h, then 24 h; any answer
  resets it; other errors leave it as it was; it lasts for the launch. While
  paused, the checker records the attempt (so the title waits its 6 h
  instead of crowding out others) and the hydrator marks the title tried for
  this session, as it already did for a title whose provider is gone. The
  user's own requests are never held back. Logged as
  `provider.background_paused {hours}`. Tests: `EgressUnresolvedTest` (the
  proxy's reply codes; a real OkHttp client through the real proxy counts an
  unresolved name and not a refused address; the code mapping); all three
  failed before the change. The worker glue runs in every real-worker test
  (`OperationHealthTest`, `WorkerCredentialTest`, `ExtensionRoutesTest`); no
  fixture extension makes network calls and fixtures can't be rebuilt here
  (no Android `d8`), so the dead-domain path end to end is a Mac check.
  XCTests: `testProviderBackoffIsOneHourThenSixThenTwentyFour`,
  `testEpisodeCheckLeavesAProviderAloneAfterADNSFailure`,
  `testHydratorLeavesAProviderAloneAfterADNSFailure`.

#### ENG-13: TLS handshake failures on some provider hosts (investigate)

- **Medium · Confirmed symptom, cause unknown.**
- **Evidence:** 45 `tls_failure / SSLHandshakeException` (Extension A's
  details and search hosts, Extension C), under system DNS and Cloudflare DoH
  alike.
- **Work:**
  1. Log the `SSLHandshakeException` cause class and alert description, never
     URLs.
  2. Compare with Android on the same network (maintainer). If Android works,
     compare the enabled protocols, cipher suites and ALPN of the engine's
     OkHttp client (the 1.1.0 "TLS parity" change) with Android's. If Android
     fails too, it is network blocking (SNI): surface `network_blocked` with
     advice.
- **Done when:** the cause is recorded here and either fixed or surfaced
  clearly.
- **Step 1 (done):** a `tls_failure` now records what the handshake failure
  was in its `redactedCause`, which `provider.operation_failed` logs and the
  diagnostics export carries: the exception classes from the TLS exception
  down its causes, the alert the server sent and a fixed word for the kind
  of failure, for example `SSLHandshakeException; alert=handshake_failure` or
  `SSLHandshakeException<EOFException; kind=closed_by_peer`. Kinds:
  `plaintext`, `hostname_mismatch`, `untrusted_certificate`,
  `closed_by_peer`, `no_common_protocol` (read from JSSE's messages, as
  `ExtensionErrors.tlsMessage` already does for repositories). Only class
  names, a lowercase alert token and those words are kept; a host in the
  message never is. Before, the cause was only the outermost exception's
  class. Test: `OperationFailureTest` (TLS failure records causes and alert,
  never the host), failing before the change. Classification is unchanged:
  an extension that wraps the TLS error in its own `IOException` is still
  `network_failure`.
- **Step 2 (maintainer):** after a few failures on the new build, read the
  `cause` field of `provider.operation_failed` for these hosts. `alert=
  handshake_failure` or `kind=no_common_protocol` points at protocol or
  cipher parity with Android; `kind=closed_by_peer` with a working Android on
  the same network points at SNI blocking; `kind=hostname_mismatch` at DNS
  or a filter. Then compare with Android as above.

#### GH-16: issue #16, Home fails with "provider could not connect"

- The reporter runs 1.0.0 (IPC v6, no in-app updater) and switched DNS to
  `canadianshield` just before.
- **Response (maintainer):** install 1.1.1 by hand; set DNS to Cloudflare or
  System.
- **Code:** ENG-04, ENG-05, PERF-02. The promised "more resilient Home" is
  PERF-02 plus per-provider error states. A draft reply is in the fix
  prompt's deliverables.
- **Fix:** ENG-04 and ENG-05 are fixed (tests); PERF-02 is fixed (needs
  Mac): a saved Home and per-section error states. Draft
  reply, for the maintainer to post (nothing was posted from the fix
  session):

  > Thanks for the report. Two changes should bring Home back:
  >
  > 1. Update to 1.1.1. Version 1.0.0 can't update itself, so download 1.1.1
  >    from the Releases page and replace the app in Applications. Your
  >    library and settings stay.
  > 2. In Settings ▸ Network, set DNS to Cloudflare or System Default, then
  >    open Home again.
  >
  > If Home still fails, please attach a file from Settings ▸ Advanced ▸
  > Export Diagnostics… so we can see which step fails.
  >
  > The next release also handles this better: when the DNS server you chose
  > blocks a site or says it doesn't exist, the app now says so and suggests
  > another DNS server, instead of a general connection error; resolvers that
  > block some sites are marked in the DNS list; and background checks leave
  > a site that can't be found alone for a while. Keeping the last Home page
  > and showing an error per provider instead of failing the whole page is
  > planned next.

---

### Phase 5: data safety, lifecycle and housekeeping

#### DATA-01: every automatic backup fails

- **High · Confirmed · Was:** A1.
- **Evidence:** `backup.auto_failed: "The backup file is damaged: Invalid local
  download in portable backup."` at every launch and hourly.
- **Where:**
  - export `client/Sources/Services/LibraryStore.swift:2206-2260`: items and
    page entries are filtered by `mediaType != "Download"`; episodes and
    playback rows only by membership in the set of *current* Download items
    (`:2209`, `:2230`, `:2237`, `:2251`);
  - validation `client/Sources/Services/Backup/BackupDocument.swift:247, 284,
    291, 322`: rejects any row whose ID starts with `local-download-v2:`.
- **Problem:** rows left behind by a deleted download, or an item with a
  `local-download-v2:` ID but another `mediaType`, are exported and then fail
  validation, and the whole backup is refused.
- **Fix:**
  1. In all four export filters, also exclude
     `LibraryIdentity.downloadID(from: id) != nil` (and the same for
     `itemID`).
  2. When a download is deleted, delete its `EpisodeProgress`,
     `TitlePlaybackPrefs` and `LibraryPageEntry` rows.
  3. Run a one-time cleanup of existing orphans at launch.
  4. Notify the user once if automatic backup fails three times in a row.
     It is silent today.
- **Tests:**
  - delete a download, then back up → succeeds and contains no
    `local-download-v2:` rows;
  - an orphaned progress row is excluded;
  - a mismatched item is excluded.
- **Fix:** all four steps. (1) The export drops every row whose item ID is in
  the `local-download-v2:` namespace (`LibraryIdentity.isLocalDownload`, the
  same prefix test validation uses, so an unparseable UUID is excluded too),
  as well as `Download` items. (2) Deleting a download deletes its history,
  playback settings and page entries in the selected profile and in the
  profile that queued it. (3) Each library store, when it is opened, deletes
  once (marker `download-orphans-v1`) the rows of local downloads whose
  download record no longer exists; a download that still exists keeps its
  rows, and a store whose download records can't be read is left alone and
  tried again at the next opening. Rows that other profiles keep for a
  download deleted later are still dropped by step 1. (4) Three failures in
  a row for a profile show one message per run of the app, with the reason
  and the way to export by hand. XCTests in `BackupProfileTests`; needs the
  Mac for the build and a real library with deleted downloads (§8).

#### DATA-02: legacy backup merge matches titles by display name

- **Medium · Confirmed · Was:** A-05.
- **Where:** `LibraryStore.swift:2408-2441` (`existingByProviderAndURL` keeps
  the last title per name and URL; the guard at `:2441` lets every
  `remote-v2:` row through).
- **Fix:** index as `[key: [StoredMediaItem]]`. Use a match only when exactly
  one candidate exists; otherwise leave the entry unresolved or raise
  `identityConflict`. Restore the original guard. This follows
  `docs/Architecture.md`'s single-candidate rule.
- **Tests:**
  - two providers sharing a display name and URL → no arbitrary merge;
  - exactly one match → merged.
- **Fix:** the index holds every identified title per display name and URL;
  a legacy entry joins one only when it is the only candidate. With two or
  more, the entry is left unresolved under its own legacy key (with its
  history), rather than failing the whole restore; the user can assign its
  provider afterwards. The guard is the original one again, except for that
  single match: a legacy entry can no longer reach any other identified
  title. XCTest in `ProviderIdentityTests`.

#### DATA-03: the Keychain fail-closed state is persisted

- **Medium · Confirmed · Was:** A-06.
- **Where:** `client/Sources/Services/ProfileStore.swift:26-42` (init sets
  `requiresUnlock` on every non-default profile when `.inaccessible`) and
  `:121` (`persist()` writes those flags to the plist *and* the Keychain).
- **Fix:** keep the fail-closed requirement in a separate in-memory set used
  only for enforcement. `persist()` writes only flags the user set. Don't
  write lock records while the status is unknown.
- **Tests:** an inaccessible status at launch, then `add()`, then a relaunch
  with an accessible status restores the original flags.
- **Fix:** the profiles locked only because the record couldn't be read are
  kept in an in-memory set: they stay locked for that run, `persist()`
  writes the user's own flags to the plist, and the Keychain record is not
  rewritten while it couldn't be read (it may hold locks the run can't
  see). Changing a profile's lock in that run makes it the user's setting.
  A lock the user turns on in that run is saved to the plist and reaches the
  Keychain at the next save after a launch that can read it; one turned off
  comes back from the Keychain record, the safe direction. `ProfileStore`
  takes the Keychain read and write as defaulted init parameters for the
  test (XCTest in `BackupProfileTests`).

#### APP-01: quit/uninstall hangs when the engine can't be stopped

- **Medium · Confirmed · Was:** A-07.
- **Where:** `client/Sources/App/DaemonSupervisor.swift:221-228`. The early
  return never runs `stopCompletions`.
- **Fix:** drain and invoke `stopCompletions` on that path (after setting the
  error state), as the `!wantsEngine` branch does.
- **Tests:** a supervisor test with an injected `terminateAndWait` returning
  false: `stop(completion:)` completes.
- **Fix:** that path now sets the error state, logs `daemon.stop_failed`,
  and runs the waiting completions, so quit and uninstall go ahead; the
  supervisor still keeps ownership of the live process and never starts
  over it. An engine that survives a quit is stopped by the orphan reaper
  at the next launch. `DaemonSupervisor` takes the stop function as a
  defaulted init parameter for the test (XCTest in `EngineLifecycleTests`).

#### APP-02: a failed engine connection never re-verifies

- **Low · Confirmed · Was:** A-12.
- **Where:**
  - `client/Sources/App/EngineConnection.swift:82-86` (`fail()` clears the
    endpoint);
  - `client/Sources/ViewModels/AppState.swift:275-303` (fixed 120 s restore
    deadline);
  - verification only reruns on a new supervisor snapshot.
- **Fix:** while the supervisor still reports `.ready` with the same
  endpoint, re-verify with back-off after `fail()`. Derive the restore
  deadline from the engine's reported restore progress (or N × per-extension
  budget).
- **Tests:** after `fail()` with a healthy engine, the connection becomes
  usable again without a restart.
- **Fix:** after the three quick attempts fail, the connection shows the
  failure and verification runs again after 2, 4, 8 and 16 s, then every
  30 s, for as long as the supervisor reports the same endpoint ready
  (`engine.reverify` logs each retry); a new supervisor snapshot replaces
  it as before. An incompatible engine or a recovery error still fails for
  good. The restore deadline is now 120 s *without progress* (restored +
  failed + quarantined not increasing), not 120 s in all. XCTests in
  `EnginePolicyTests` cover the back-off, the failed → usable transition and
  the progress deadline; the retry loop itself needs the Mac (§8).

#### DATA-05: the source priority list never forgets

- **Medium · Confirmed · Was:** A3.
- **Where:**
  - `client/Sources/Services/UserPreferences.swift:145` (`knownSources`),
    `:191` (`noteSources`, append-only, cap 200, never refreshed);
  - `client/Sources/ViewModels/PlayerViewModel.swift:708` (notes every
    session's sources: trailers, local files, empty-source name fallbacks);
  - `client/Sources/UI/Settings/PlaybackSettingsView.swift:115`
    (`SourcePriorityEditor`: move only, "Reset" removes nothing).
  - Other places where old names persist: `sourcePriority`, `avoidedSources`,
    backups (`UserPreferences.swift:390`), and per-title remembered mirrors
    (`TitlePlaybackPrefs.source`, which outrank the global order and have no
    reset).
- **Fix:**
  1. Store each source as `KnownSource {key, displayName, lastSeen,
     providerIDs}` (JSON in defaults). Migrate the old list with
     `lastSeen = migration date` and no providers.
  2. Note sources only for real provider sessions (`persistsProgress`, not
     local); skip an empty `source` unless the name is short and has no
     file-like pattern. Refresh `lastSeen` and the providers on every use.
     The cap evicts the oldest `lastSeen`.
  3. In the editor, show "from <extensions> · last used <date>". Add a
     **Remove** action (row menu and ⌫); removing also drops the key from
     Preferred and Avoided.
  4. Add **Clean Up…**: a sheet listing what goes (sources whose extensions
     are all uninstalled; Default sources unused for 90 days). Preferred and
     Avoided rows are listed with checkboxes, never removed silently.
  5. On uninstall or repository removal, prune that extension's
     Default-bucket sources. Ranked ones get "not offered by any installed
     extension".
  6. Add "Forget remembered sources" (all titles) next to "Remember settings
     per title". Backups merge the new structure; old backups map as in
     step 1.
- **Tests:**
  - noting skips trailers and local files;
  - Remove drops from all buckets;
  - Clean Up selects exactly the expected set;
  - uninstall prunes Default only;
  - the migration keeps existing rankings.
- **Fix:** confirmed in the code: `noteSources` only ever added names (every
  session, trailers and local files included) and the editor could only move
  rows. Now each source is a `KnownSource` (key, name, last use, the
  providers that offered it), stored as JSON text under
  `knownSourceRecords`; the names stay under `knownSources` so older builds
  and their backups still read them. The old list migrates once, dated at
  the migration, with no providers; Preferred and Avoided are unchanged.
  Only sessions that keep progress and are not local files note sources,
  and a link without a source counts only when its name is at most 24
  characters with no path, extension, `1080p` or `S01E02`. Every use
  refreshes the date and adds the provider; past 200 the least recently
  used goes. The editor shows "From <extensions> · last used <date>", or
  "Not offered by any installed extension" for a ranked source; Remove (row
  menu or Delete) drops the source from all three buckets at once (the
  maintainer's decision, 2026-12-10: Cancel does not bring it back; it
  first waited for Save). Clean
  Up… lists sources only uninstalled extensions offered and Default
  sources unused for 90 days; Default rows start ticked, Preferred and
  Avoided rows unticked; with the extension list incomplete nothing counts
  as uninstalled. After an uninstall or a repository removal, read back
  from a complete list, Default sources that only the removed extensions
  offered are dropped. Settings ▸ Playback ▸ Resume has Forget Remembered
  Sources… (clears every title's remembered mirror; audio, subtitles and
  speed stay). Backups carry the records and merge them by key (newest use
  names it, providers combine); a backup with names only maps as the
  migration does. XCTests: `SourceListTests` (noting, cap, Remove, Clean
  Up, pruning, migration, backups), `PlayerFeatureTests` (trailers and
  local files add nothing), `ExtensionsStoreTests` (uninstall reports the
  providers, not from an incomplete list).

#### DATA-04: 214 library titles with no resolvable provider

- **Medium · Confirmed · Was:** A2.
- **Evidence:** `library.identity_unresolved count=214` at every launch.
- **Fix:** a Library banner "214 titles need a source". It opens a bulk
  matcher: for each title, candidate providers by name and URL host, with
  "Search other providers", "Keep as is" and "Remove". Use the existing
  identity migration APIs; never auto-pick among several candidates
  (DATA-02's rule).
- **Tests:** UI tests where feasible; unit tests for the candidate list.
- **Fix:** confirmed: unresolved titles could only be fixed one at a time
  from a title's Choose Provider… menu, and nothing in the Library said
  they existed. The Library now shows "N titles need a source" (titles in
  a collection or Favorites whose provider is unknown or not installed,
  leaving out one a merged source still serves, counted only from a
  complete extension list) with Review…. The sheet lists them grouped by
  saved provider name and host, the same grouping Choose Provider… uses.
  Each group offers the installed providers with the same name (any case)
  or the same site (from the providers' main address, `www.` ignored),
  best match first, then every other installed provider; nothing is
  picked for the user. Use checks the provider on one of the titles and
  then rekeys the group with the existing `reassignableBatch` and
  `reassignProvider` (snapshot-backed; a failed check offers Use Anyway,
  as Choose Provider… does). Keep as Is hides the group for that profile.
  Remove… takes the group's titles out of every collection and Favorites
  in one save; history, notes and settings stay. Each title has Search
  Other Providers. XCTests in `IdentityMigrationTests`: the candidate list
  (name, site, both, order, duplicates) and the store's groups and Remove.
  The sheet itself needs the Mac check.

---

### Phase 6: speed and caching

The caches work as written, but they are tuned for the 160 MB idle budget
(`docs/Rules.md` §3), and almost nothing the user sees survives a relaunch.
Decision D3 records the trade-off.

#### PERF-01: the artwork cache

- **High · Confirmed · Was:** C1.
- **Where:** `client/Sources/UI/Components/PosterImage.swift`:
  - `:132` `maxDiskBytes` 200 MB of originals;
  - `:139` 6 concurrent loads, `:149` 24 MP decode budget;
  - `:168` trim to 48 MB on `didResignActive`;
  - `:271` every request awaits `prepareGeometryIndex()`, which reads up to
    20,000 records.
- **Fix:**
  1. Write the thumbnail rendition (640 px, HEIC or JPEG q≈0.8) to disk beside
     the original. Serve cards from it with no downsampling. The original is
     kept for `.full` only.
  2. Default disk cap 1 GB, configurable (PERF-05). Prune least recently used
     as today.
  3. Deactivation trims to 128 MB (D3). Real memory pressure
     (`DispatchSource.makeMemoryPressureSource`) trims to 48 MB.
  4. Serve memory and disk hits without waiting for the geometry index.
  5. Raise disk-read concurrency to 12; thumbnails are small.
- **Tests:**
  - a cached thumbnail serves without the original;
  - the cap and LRU are honoured;
  - deactivation keeps 128 MB;
  - memory pressure trims.

  Measure on the Mac: time to fill the first Home screen from disk on
  relaunch, before and after.
- **Fix:** confirmed at the cited lines. A card request now reads its own
  `<hash>.thumb` file (640 px, JPEG at quality 0.8, PNG when the image has
  transparency) and never decodes the original; the thumbnail is written
  when a card's load or disk read had to downsample, so existing caches
  fill in as cards are shown. `.full` still reads only the original.
  Originals and thumbnails share one limit, 1 GB by default (D2), pruned
  least recently used first as before; the limit is an `ImageCache`
  parameter for PERF-05's picker. Deactivation trims decoded artwork to
  128 MB; a `DispatchSource` memory pressure source (warning or critical)
  trims to 48 MB (D3, `Rules.md` §3 updated). Requests no longer wait for
  the geometry index: it is merged as soon as it is read, and a geometry
  save waits for the merge so it never writes over the stored index. Disk
  reads run 12 at a time. XCTests in `BoundedResourceTests`: a thumbnail
  served after a relaunch with the original deleted and no request, full
  size from the original, no second file for card-sized artwork; the
  limit and LRU order across both kinds of file; 128 MB kept on
  deactivation and 48 MB after memory pressure.

#### PERF-02: Home is never persisted

- **Medium · Confirmed · Was:** C2.
- **Where:** `client/Sources/ViewModels/DiscoverStore.swift` (memory only);
  `engine/…/ProviderExecutor.kt:167` (`loadHome`, no cache).
- **Fix:**
  - Persist page 1 of each provider's Home (JSON in Application Support,
    newest 20 providers) and render it immediately with "Updated <time> ago".
  - Revalidate in the background and merge.
  - At launch, start (warm) the Home provider's worker.
  - Per-shelf error states instead of a full-page failure (GH-16).
- **Tests:** a stored Home renders before the network answers; a failed
  refresh keeps the stored page with a non-blocking notice.
- **Fix:** confirmed at the cited lines: `DiscoverStore` keeps rows in
  memory only and `loadHome` has no cache, so every launch waits for the
  provider. `HomePageStore` (in `DiscoverStore.swift`) saves page 1 of each
  provider to `Application Support/CloudStream/HomePages.json`: the newest
  20 providers (D7), at most 16 MB, written atomically off the main
  thread. Poster request headers other than `Referer` are never written,
  since they can carry cookies or tokens. Test hosts keep the pages in
  memory only. Home shows the saved page at once, also while the engine
  starts, with "Updated <time>." (from the save time); the refresh
  replaces it. A refresh that fails or comes back empty keeps it, with
  "Couldn't refresh. Showing the page from <time>." and Retry, instead of
  the full-page error. The engine's `/home` now lists the sections that
  did not load in `failedSections` (names in the provider's order; at most
  64 of 200 characters from a worker). A section that did not load keeps
  its earlier copy at its place, marked "Not updated"; one with nothing
  to show reads "This section didn't load." with Retry. Only what the
  provider returned is saved. While the app starts, `/workers/warm` starts
  the Home provider's worker in the background, in the same sandbox, not
  while the app is locked; a running or retired worker and a stopping
  pool are left alone, and `worker.warm` logs the installation only.
  Clear Cache removes the saved pages and Settings counts them in the
  cache size. Tests: `ProviderExecutorTest` (the sections that failed and
  those cut off by the budget are listed), `WorkerAdmissionTest` (warming
  starts a worker once, never a retired one); XCTests in
  `LibraryDiscoveryTests`: a saved Home shows before the provider answers,
  is replaced by the refresh and is gone after Clear Cache; a failed
  refresh keeps the saved page and its age; a section that did not load
  keeps its earlier copy in place; the file keeps the newest 20 providers
  and no cookie. Measure on the Mac: time to the first Home content on
  relaunch, before and after.
- **Fix (CI, Phase 6 checkpoint):** the store keeps one `URL` for its file,
  and a URL caches the file size it has read, so after Clear the size
  could still be reported (run 48543771009: 4773 bytes instead of 0). The
  size is now read from the file system each time.

#### PERF-03: info pages cached for minutes, in memory only

- **Medium · Confirmed · Was:** C3.
- **Where:**
  - client `DetailsCache` (`client/Sources/ViewModels/AppState.swift:564`,
    `limit = 12`, memory);
  - engine details cache (`ProviderExecutor.kt:243`: 10 min, 50 entries,
    memory, lost at every launch).
- **Fix:**
  - Persist `DetailsDto` for viewed and library titles on disk (LRU, 500
    titles or 200 MB, 7 days). Show it at once, marked stale, and revalidate
    in the background.
  - For library titles with nothing stored, show the library's own title,
    poster and backdrop while loading.
  - ⌘R still forces a fresh load. Respect the existing generation rules for
    engine and extension changes.
- **Tests:** a stored page renders immediately and is replaced on
  revalidation; a provider change marks it stale.
- **Fix:** confirmed at the cited lines: `DetailsCache` holds 12 pages in
  memory and the engine's cache lives 10 minutes in memory, so every launch
  and every page beyond the twelfth waits for the provider. Each page
  loaded from a provider is now also saved by `DetailsPageStore` (in
  `AppState.swift`): one file per title in `Application
  Support/CloudStream/Details`, named by a SHA-256 of the title's library
  identity; at most 500 titles and 200 MB, least recently used first, and
  none older than 7 days (D7). Request headers other than `Referer` are
  never written. Test hosts keep nothing. Opening a page shows the copy
  held in memory or saved on disk at once, with "Saved <time>. Updating…",
  and replaces it when the provider answers; a failed update keeps it with
  "Couldn't update." and Retry instead of an error screen. A copy read from
  disk is held under no generation, so it is never authoritative: it is
  loaded again whenever an engine can answer, and the existing generation
  rules (engine, extensions, provider settings) still mark held pages
  stale. ⌘R still forces a fresh load. Only a current page acknowledges a
  library title's episodes. With nothing saved, the page shows the
  library's (or the search result's) title, poster and backdrop with a
  spinner while it loads. Clear Cache removes the saved pages and Settings
  counts them. The engine's own cache is unchanged. XCTests in
  `LibraryDiscoveryTests`: a restored page is shown, never authoritative,
  then replaced by the loaded one, and a provider change marks the loaded
  one; pages on disk survive a new store without credentials and expire
  after 7 days; the page and byte limits evict least recently used first;
  Clear empties the store.

#### PERF-04: the "HTTP Cache" setting is forced off in every worker

- **Medium · Confirmed · Was:** C4.
- **Where:** `engine/…/worker/WorkerMain.kt:148` and `:187`
  (`httpCacheMb = 0`). Every provider request runs in a worker.
- **Fix:** give each worker an OkHttp cache directory inside its sandboxed
  home, sized from the setting. Clear clears all of them. "In use" sums them.
  Check the sandbox profile allows it (ADR-0015, ADR-0016) without widening
  anything else.
- **Tests:** a worker started with a 50 MB setting has an OkHttp cache of that
  size in its home; Clear empties it.
- **Fix:** confirmed at the cited lines (both the worker's start and later
  network changes forced `httpCacheMb = 0`). A worker now applies the
  settings as they are, so `NetworkSetup` opens its OkHttp cache in
  `cache/http` under the worker's own home (`cs.cloudstream.home`), at the
  configured size (D8, Android parity). The sandbox profile already grants
  read and write under that home and nothing else, so nothing is widened.
  "In use" (`cacheSizeBytes`) adds every worker home's cache entries,
  counted as OkHttp counts them (no journal). Clear empties the engine's
  cache, asks each running worker to empty its own (new worker operation
  `http_cache_clear`, which answers the cache's limit), and deletes the
  cache directory of every home without a worker; a worker that is
  starting or stopping is left alone. With the cache off, Clear removes
  what an earlier cache left. Removing an extension already deletes its
  home, cache included. Tests: `WorkerIsolationTest` (a real worker with a
  50 MB setting opens its cache in its home with a 50 MB limit; In use sums
  an idle home's entries without the journal; Clear deletes it and the
  running worker keeps its cache open). It failed with the old
  `httpCacheMb = 0`. A macOS-only variant checks a sandboxed worker.

#### PERF-05: no Settings ▸ Storage page

- **Medium · Confirmed.**
- **Fix:** a Storage pane listing size, limit (picker) and Clear for each of:
  Artwork (PERF-01), Saved pages (PERF-02, PERF-03), Extension HTTP cache
  (PERF-04). Downloads and the library are listed read-only with their sizes.
  Move "Clear Cache" here and leave a link in General.
- **Fix:** confirmed: the only control was General ▸ Clear Cache (one
  total, one button) and the HTTP cache lived in Network. Settings now has a
  Storage tab. Caches: Artwork (size, a limit picker with 500 MB, 1 GB,
  2 GB and 5 GB (D2), remembered per Mac and applied at once by pruning
  least recently used first, and Clear); Saved pages (size, the D7 limits
  in its help, and Clear for Home and info pages); Extension HTTP cache
  (size, the per-extension limit picker and Clear, moved from Network,
  whose Apply now keeps the size set here); Clear All for everything,
  including the URL cache. Your data, read-only: Downloads (the recorded
  downloads with their partial files and subtitles) and Library and
  history (every profile's store files). General ▸ Maintenance keeps a
  "Manage Storage…" button that opens the tab. XCTests in
  `BoundedResourceTests`: a new artwork limit prunes at once and is
  remembered, and only an offered limit is used; download and library
  sizes count only their own files.

---

#### PERF-06: posters cost four times their size on a Retina Mac

- **Medium · Reproduced (Mac session, 11 December 2026; found by
  `BoundedResourceTests` failing on the maintainer's Mac but not in CI).**
- **Where:** `client/Sources/UI/Components/PosterImage.swift`,
  `ImageMemoryBox.decodedCost`.
- **Problem:** the memory budget counted an image's pixels from its
  representations. For an `NSImage(cgImage:size:)`, AppKit on macOS 27
  reports the representation's pixels at the main screen's backing scale:
  a 100×150 decode reports 200×300 on a 2× screen. Every decoded poster was
  counted four times over, so the 256 / 128 / 48 MB budgets (D3) held about
  a quarter of that in real pixels, and posters were dropped and decoded
  again far sooner than intended. CI runners have a 1× display, which is
  why CI passed. The decoder itself was right: the CGImage has the
  intended size.
- **Fix (done):** `decodedCost` counts the image's CGImage pixels, falling
  back to the representations and the size when there is none. Test:
  `BoundedResourceTests.testDecodedCostCountsTheImagesOwnPixels` (failed
  before on this Mac: 240,000 bytes for a 100×150 image instead of
  60,000); `testACachedThumbnailServesWithoutTheOriginal` now measures the
  CGImage too.

#### PLAY-12: split-audio track names lose their punctuation

- **Low · Reproduced (Mac session, 11 December 2026).** The PROC-01 review
  accepted this change as cosmetic; the gated live mpv suite, which CI does
  not run, shows it broke a 1.0.0 test.
- **Where:** `client/Sources/Services/Playback/MediaResourcePolicy.swift`,
  `edlSanitizeMeta`.
- **Problem:** `f12d5a7` replaced `,` and `;` in audio track titles and
  languages with spaces, on the belief that mpv splits EDL directives
  before reading `%len%` quoting. It doesn't: `PlayerEngineLiveTests.
  testValidatedGeneratedPlaylistAndSplitAudioStillPlay` (since 1.0.0) plays
  a split stream whose track title is `AAC; !new_stream,file:///…`, checks
  both audio tracks open and the injected file is never opened, and
  expects the title back unchanged. With the stripping it failed ("Metadata
  is literal, not EDL syntax"); without it, it passes against the bundled
  libmpv.
- **Fix (done):** metadata is only trimmed, then `%len%`-quoted as before.
  `MediaResourcePolicyTests.testSplitPlanSanitizesPunctuationInAudioTrackMetadata`
  (added by `f12d5a7`, asserting the stripping) is replaced by
  `testSplitPlanQuotesPunctuationInAudioTrackMetadataLiterally`.

#### PERF-07: an extension process started for a hidden Discover section

- **Low · Reproduced (Mac session, 11 December 2026).**
- **Where:** `client/Sources/ViewModels/AppState.swift`, `bootstrap`
  (PERF-02's warm-up).
- **Problem:** at launch the app asked the engine to start the Home
  provider's worker whenever a Discover provider was chosen, even with
  "Show provider homepage (Discover)" turned off. Nothing then asks that
  provider for anything, so an extension JVM ran until its idle stop. Seen
  on the maintainer's first launch of the branch build: `worker.warm` with
  Discover hidden.
- **Fix (done):** `AppState.homeWorkerToWarm` warms only while Home shows
  Discover, a provider is chosen and the app is unlocked. Test:
  `LibraryDiscoveryTests.testTheHomeWorkerIsWarmedOnlyWhenHomeShowsDiscover`
  (fails with the old condition: "Discover hidden").

#### ENG-16: a challenge the app gives up on blocks for 90 s and is retried

- **Medium · Reproduced (Mac session, 11 December 2026, from the
  maintainer's `client.log`).**
- **Where:** `engine/…/SolveBridge.kt` (`SOLVE_TIMEOUT_MS` = 90 s) and
  `client/Sources/Services/WebViewSolverService.swift` (30 s attempts).
- **Problem:** when a request is challenged, the engine parks it for up to
  90 s while the app's offscreen WebKit tries to earn a clearance. The app
  gives up after 30 s but never told the engine, so the task stayed in
  `/solve/pending`, and the app, which solves one challenge at a time,
  picked the same task up again: three 30 s attempts per challenge, back to
  back (the log shows each host's `solve.started` right after its own
  `solve.finished … timeout`, three times). The extension call waited the
  full 90 s, and every other site's challenge queued behind it. On the
  maintainer's Mac 120 of 122 attempts from 8 to 10 December timed out, so
  this cost 90 s per challenged request; first frames in that period were
  8–22 s.
- **Fix (done):** the app reports an attempt that ends without a clearance
  (`timeout`, `navigation_failed`, `unconfined`) with `POST /solve-failed`;
  the engine (`SolveBridge.fail`) ends the parked request at once as
  unsolved and stops listing it. A clearance or an engine reset is not
  reported. Tests: `SolveBridgeTest` "a failed solve ends the parked
  request at once and leaves the list"; `WebContentNetworkPolicyTests.
  testASolveThatGivesUpIsReportedToTheEngine` (fails without the report).
- **Open (maintainer):** why almost every attempt now times out, when
  `Remaining-Work.md` recorded 119 of 123 cleared in October. Either those
  sites now want a person (which, like Android, this never shows), or the
  solver no longer earns clearance on macOS 27. Check `solve.finished`
  outcomes after a few days on this build.

#### ENG-17: a worker's last stderr lines are dropped when it exits

- **Low · Reproduced (CI run on the branch, 11 December 2026).**
- **Where:** `engine/…/worker/WorkerClient.kt`, `handleExit`.
- **Problem:** stderr is read on its own thread, and exit handling closed
  the pipe straight away. Lines still unread at exit were lost, with the
  suppressed-line count. Those are the lines that explain a crash. On a
  slow CI runner `WorkerPipeTest` "worker stderr is counted, not kept…
  (L1)" timed out waiting for the count.
- **Fix (done):** exit handling waits up to 1 s for the stderr reader to
  reach the end of the pipe before closing it (bounded, since a child
  process can hold stderr open). Test: the same test now writes its line
  after the worker's own exit; it fails without the wait and passes with
  it.

#### PROC-07: the full client run's engine tests need a JDK the Mac may not have

(Its commit `08df9ed` says PROC-06: that ID was already taken by the egress proxy item below, so this one was renumbered.)

- **Low · Reproduced (Mac session, 10 December 2026).**
- **Where:** `scripts/run_full_client_tests.sh`.
- **Problem:** the client tests that launch the engine find a JDK 17
  through `java_home` unless `CS_DAEMON_JAVA` names one. On a Mac whose
  only JDK 17 is the vendor JDK `make build` fetches (under `client/build`,
  which the test host can't read from the Desktop), two
  `DownloadQueueEndToEndTests` failed with "engine did not announce its
  port".
- **Fix (done):** the full run stages that JDK beside the staged engine jar
  and passes it as `CS_DAEMON_JAVA`, unless the caller set one. Verified:
  781 unit tests, 0 failures, 0 skipped.

### Next work (11 December 2026): cold starts and source ranking

Plan: [Next-Work-2026-12-11.md](Next-Work-2026-12-11.md) §3.

#### PLAY-13: log where each start's time goes

- **Low · Measured (maintainer's `client.log`, 8–11 December 2026).**
- **Where:** `client/Sources/Services/Playback/StartTimeline.swift` (new),
  `PlayerViewModel` (`play`, `resolveLinks`, `playPrefetched`,
  `commitLoad`, `handleStreamOpened`, `handlePlaybackRestart`),
  `MetalVideoView`/`MpvPlayerView` (mpv's file-loaded is forwarded),
  `WebViewSolverService`.
- **Problem:** the log had only `player.first_frame` (request to first
  frame), so a slow start could not be split into waiting for links and
  opening the stream. Before numbers: 35 cold starts, median 15.3 s, p75
  20.4 s, range 4.5–56.0 s, none under 2 s; 4 preloaded starts. 124 of 126
  challenge attempts timed out at 30 s.
- **Change (done):** each start that reaches its first frame logs one
  `player.start` event: `path` (`resolved`, `prefetched`, `prepared`,
  `local`), the offset in ms of `links_ms` (links asked for),
  `first_link_ms`, `preferred_ms` (the title's remembered source or the
  first-priority source), `load_ms` (stream handed to the player),
  `opened_ms` (mpv's file-loaded) and `frame_ms`; `links` in hand at the
  load, `challenges` started meanwhile, and the `mirror` that played.
  Challenge events also carry `class` (`new` or `passed_before`, this run).
  Counts and timings only: no URL, title, host or source name. A start
  closed before its first frame, and links handed in directly (deep links,
  trailers), log nothing. `player.first_frame` stays, for comparison.
- **Tests:** `StartTimelineTests` (a stage keeps its first time and only
  counts and timings are logged; a resolved start records every stage in
  order; a prepared episode is timed as prepared; a closed start is not
  logged; challenge classes). They do not compile without the change.

#### ENG-18: a site whose challenge just failed is challenged again at once

- **Medium · Measured (maintainer's `client.log`, 8–11 December 2026).**
- **Where:** `engine/…/SolveBridge.kt` (`solveForWorker`, `fail`),
  `engine/…/SolveInterceptor.kt`.
- **Problem:** after the app gave up on a site's challenge (ENG-16), the
  next request to the same site was parked again and the app spent another
  30 s on it. 79 of the 126 attempts in the log came within 5 minutes of
  the same site's timed-out attempt: about 40 minutes of waiting, and each
  wait held up the extension's link search (plan §2).
- **Fix (done):** `SolveBridge.fail` puts the site's origin in a 5-minute
  back-off. A challenge from that origin then ends at once as unsolved (the
  extension sees the challenge page and moves on), for worker requests
  (`solveForWorker`) and the engine's own (`SolveInterceptor`); no task is
  parked. Other sites are not affected; the back-off ends by itself and is
  cleared with the other challenge state when the app locks. Logged as
  `solve.skipped` with `reason`, no host.
- **Test:** `SolveBridgeTest` "a site whose challenge just failed is not
  parked again until its back-off ends (ENG-18)" (another page of the site
  ends within 1 s with nothing parked; another site still parks; after the
  back-off the site is tried again). It does not build without the change.

#### PERF-08: playing the episode being prefetched waits for the whole search

- **Medium · Measured (maintainer's `client.log`, 11 December 2026).**
- **Where:** `client/Sources/Services/Playback/PrefetchFeed.swift` (new),
  `PlayerViewModel` (`play`, `resolveLinks`, `fetchNextEpisodeLinks`).
- **Problem:** the next-episode prefetch asked for the whole links response.
  Playing that episode while the prefetch ran waited for all of it (PLAY-05
  stopped the second search, not the wait), so one slow source held the
  start even when the preferred link had arrived long before. The 39.4 s
  start of 11 December waited behind two 30 s challenge timeouts that way.
- **Fix (done):** the prefetch reads the link stream into a `PrefetchFeed`
  that keeps every event. A play of that episode takes the feed over and
  reads it through the same path as a fresh start (`resolveLinks`): the
  first usable or preferred link starts at once, later links join the
  mirror list and can still replace the start before the first frame
  (PLAY-08). A feed that ends with nothing usable still falls back to a
  fresh search; an unused prefetch still prepares the episode as before.
  Still one links request per episode; no new requests.
- **Tests:** `PlayerFeatureTests.testPlayingTheEpisodeBeingPrefetchedStartsOnItsFirstLinkWithoutWaitingForTheRest`
  (with one link in and the search still running, the episode starts on
  it; a later link joins the list; one request, no second resolution); the
  PLAY-04 and PLAY-05 prefetch tests now feed link streams and still pass.
  It does not build without the change.

#### PERF-09: a first challenge attempt at an unproven site takes the full 30 s

- **Medium · Measured (maintainer's `client.log`, 8–11 December 2026).**
- **Where:** `client/Sources/Services/WebViewSolverService.swift`.
- **Problem:** every attempt waited 30 s for a clearance. 124 of 126
  attempts timed out, each holding its request (and, one at a time, every
  other challenge) for the full 30 s. The single clearance took 15 s.
- **Fix (done):** an attempt at a site that has not given a clearance in
  this run of the app ends after 18 s; a site that has gets the full 30 s.
  The plan suggested 10–12 s; 18 s keeps the one clearance on record (15 s)
  and still saves 12 s on each attempt that fails. Both limits are single
  constants (`firstAttemptTimeout`, `knownSiteTimeout`), to be revisited
  with `solve.finished` outcomes (`class`, `seconds`) from PLAY-13.
- **Test:** `WebContentNetworkPolicyTests.testAFirstAttemptAtASiteIsCutShortAndAKnownSiteGetsTheFullTime`
  (the policy for new and known sites; an attempt without an explicit limit
  at an unproven site ends at the first-attempt limit). It does not build
  without the change.

#### PERF-10: challenges are solved one at a time

- **Medium · Measured (maintainer's `client.log`, 8–11 December 2026).**
- **Where:** `client/Sources/Services/WebViewSolverService.swift`,
  `AppState` (the solve poll loop).
- **Problem:** the app solved one challenge at a time. With nearly every
  attempt timing out, a link search that hit challenges on several sites
  waited for each in turn, 30 s apiece, before any of them could give a
  link.
- **Fix (done):** each attempt has its own offscreen page, cookie store,
  deadline and poll; up to 3 run at once (`maxConcurrent`). The poll loop
  starts any listed task that is not already being solved, up to the limit,
  so one task is never started twice. No extra requests: the same
  challenges are tried, side by side instead of in a queue. Each attempt
  still loads only through the confined network (H1) and reports a
  give-up to the engine (ENG-16).
- **Test:** `WebContentNetworkPolicyTests.testSeveralChallengesRunAtOnceUpToTheLimit`
  (three tasks start, a fourth and a repeat of the first are refused, all
  three end together and each is reported). It does not build without the
  change.

#### PERF-11: pressing Play on a show's page can start its extension from cold

- **Low · Measured (maintainer's engine log, 13 November – 11 December 2026).**
- **Where:** `client/Sources/Services/Playback/TitleWarmup.swift` (new),
  `MediaDetailView` (page open and close), `AppLock`, `AppState`.
- **Problem:** an extension's worker was started by the first request
  that needed it and stopped when idle: the engine log shows 455 evictions
  and 578 idle stops (plan §2). Reading a show's page and then pressing Play
  could find the worker stopped, adding its start to the first frame.
- **Change (done):** opening a show's page starts its extension's worker
  (`/workers/warm`) and pins it (`/workers/pin`, ENG-02) while the page is
  open and for 10 minutes after it closes. One show at a time: opening
  another show's page releases the previous pin, so the warm-up never holds
  more than one of the engine's 4 pins and the player's own pin always
  fits; returning within the 10 minutes keeps the same pin. A pin that
  answers after the show was let go is released at once. Locking the app
  and an engine restart drop it (the engine drops its pins then too). No
  requests to sites.
- **Tests:** `TitleWarmupTests` (open starts and pins; the pin lasts a
  little after close and then goes; coming back keeps it; another show
  takes over the one pin; a late pin is released). They do not build
  without the change.

#### PERF-12: link search starts only when Play is pressed

- **Medium · Measured (maintainer's `client.log`, 8–11 December 2026).**
- **Where:** `client/Sources/Services/Playback/TitleWarmup.swift`,
  `MediaDetailView`, `PlayerViewModel.play`, `StartTimeline`.
- **Problem:** a cold start's links were searched for only once Play was
  pressed (cold starts: median 15.3 s, PLAY-13), although the user had
  usually been on the show's page for a while by then.
- **Change (done; approved in the plan as written, "costs a few extra
  requests per page view"):** when a show's page opens, the links of the
  episode its Play button would play (or the movie) are searched for, one
  search per page; a new episode replaces it, the same one still fresh is
  left running. A play of exactly that episode takes the search over
  through PERF-08's path (`player.prefetch` reason `early`, timeline path
  `early`) and makes no second request. The links are used for at most
  180 s (they are tokens with a lifetime); after that, or for another
  episode, the player searches as before. Not done for live titles, titles
  not out yet, or while the player is busy; closing the page stops a
  search nobody took. Logged as `player.early_search`, no title or host.
- **Tests:** `TitleWarmupTests` (searched once, taken once and only for the
  same source, page and episode; a new episode replaces it; closing stops
  it; stale links are not used; live, not-out and missing data are
  skipped) and `PlayerFeatureTests.testPlayingTheEpisodeThePageBeganFindingStartsFromThoseLinks`
  / `testAPlayOfAnotherEpisodeIgnoresThePagesEarlySearch`. They do not
  build without the change.

#### PERF-13: the preferred stream's address is looked up only when the player opens it

- **Low · Plan item (no separate measurement: PLAY-13's `opened_ms` will
  show it).**
- **Where:** `client/Sources/Services/Playback/TitleWarmup.swift`.
- **Problem:** the player's first connection to a stream's host began with
  a cold address lookup, after the links were already known.
- **Change (done):** during a show page's early search (PERF-12), the
  first link from the preferred source (the remembered or first-ranked
  one, as the player decides it) has its host looked up once through the
  system resolver, so mpv's own lookup a moment later comes from the
  cache. Nothing is sent to the host and the result is not used. Only
  for streams the player opens itself, which use the system resolver
  anyway: a link with credentials (played through the engine's relay and
  its DNS-over-HTTPS resolver), a segment list, an address written as
  numbers or a loopback name is left alone, and so is anything the media
  policy refuses. No host is logged.
- **Tests:** `TitleWarmupTests.testThePreferredSourcesHostIsLookedUpOnceWhenItsLinkArrives`
  and `testOnlyStreamsThePlayerOpensItselfAreLookedUp`. They do not build
  without the change.

#### PLAY-14: a mirror that sends nothing holds the start for the full 45 s

- **High · Measured (maintainer's `client.log`, 10 December 2026).**
- **Where:** `client/Sources/ViewModels/PlayerViewModel.swift`.
- **Problem:** a mirror whose stream never opened was given up on only at
  the 45 s load deadline; mpv's 20 s network timeout did not end these
  loads. The log has 11 `player.load_deadline` events, all in runs of two
  or three mirrors about 45 s apart: one start spent 2¼ minutes on three
  silent mirrors in a row before the next was tried.
- **Fix (done):** a mirror whose stream has not opened (mpv's file-loaded,
  wired in PLAY-13) within 10 s gives way to the next mirror when there is
  one, logged as `player.silent_source` with the mirror's number only. A
  stream that opened but is slow to give its first frame is left to the
  existing deadline, and so is the last mirror, which keeps the full 45 s.
- **Test:** `PlayerFeatureTests.testASilentMirrorGivesWayToTheNextLongBeforeTheLoadDeadline`
  (a silent first mirror gives way; an opened second one does not; a lone
  mirror keeps the deadline). It does not build without the change.

#### PLAY-15: an expired prepared link walks its equally stale mirrors first

- **Low · Reproduced (test); the maintainer's log records no HTTP status
  for its two `mirror_failed` events (OBS-01 came later).**
- **Where:** `client/Sources/ViewModels/PlayerViewModel.swift`
  (`handlePlaybackError`).
- **Problem:** links fetched ahead of Play (a prepared or prefetched next
  episode, the page's early search, PERF-12) can expire before they are
  used. When the site then refused the link, the player showed "That
  mirror failed" and tried the next prepared mirror, fetched at the same
  moment and as likely expired, before getting fresh links.
- **Fix (done):** while such a start is loading, a failure that ffmpeg
  reports as HTTP 403, 404 or 410 fetches fresh links at once (the
  existing PLAY-03 path: "Getting fresh links…", no error), within the
  usual once-a-minute refresh limit. Links resolved just now walk their
  mirrors as before.
- **Test:** `PlayerFeatureTests.testAPreparedLinkTheSiteRefusesIsFetchedAgainNotItsStaleMirrors`.
  It does not build without the change.

#### PLAY-16: the app can crash when the player's GPU view closes with frames still on the GPU

- **High · Reproduced (2 crash reports from the client test suite on
  11 December 2026; not seen in the maintainer's own crash logs).**
- **Where:** `client/Sources/UI/Player/MetalVideoView.swift` (`present`,
  `FrameResources`).
- **Problem:** each shown frame keeps its Metal texture and pixel buffer
  until the GPU has finished with it, and releases them in Metal's
  completion handler. The view's teardown, on the render queue, drops its
  texture cache meanwhile. A frame completing after that returned its
  buffer to the freed cache: a null dereference inside CoreVideo
  (`CVMetalTextureCache::bufferBackingNotInUse`), seen twice in the live
  4K test as the GPU view closed. The release also ran on Metal's thread
  while the render queue used the same cache.
- **Fix (done):** each frame holds its own reference to the texture cache
  and releases texture, buffer and then cache on the render queue, the
  only place the cache is otherwise used. The in-flight slot is still
  returned at once on completion.
- **Test:** no deterministic test: the crash needs the GPU to finish a
  frame just after teardown, and a standalone reproduction with CoreVideo
  alone did not crash. Checked instead by the full client suite run three
  times in a row with no crash report (before the fix it crashed in 2 of
  4 full runs that day), plus `PlayerEngineLiveTests`.

#### ENG-19: skipping on leaves the old search's challenges parked

- **Medium · Reproduced (engine test).**
- **Where:** `engine/src/main/kotlin/com/lagradost/macos/worker/WorkerClient.kt`,
  `client/Sources/Services/WebViewSolverService.swift`, `AppState` (solve poll).
- **Problem:** when the user skipped to another episode (or closed the
  player) while a link search waited on a challenge, the engine asked the
  worker to cancel the call, but the challenge stayed parked. Inside the
  worker the challenge is awaited in a blocking OkHttp interceptor, which
  a call's cancellation never reaches (ENG-01 leaves the call to finish).
  The app kept spending one of its solver slots (PERF-10) on it for up to
  its full attempt, and the worker's call stayed busy meanwhile.
- **Fix (done):** when the last caller waiting on a worker leaves, the
  engine withdraws that worker's challenges in flight: the parked task is
  removed and the worker hears "unsolved" at once, so its call ends
  sooner. While another caller still waits on the worker its challenges
  are left alone. A withdrawn task is not a failure: it puts no site in
  ENG-18's back-off. In the app, an attempt whose task is no longer listed
  stops (`solve.finished` outcome `withdrawn`, not reported); while
  attempts run, the app asks for the list every 2 s instead of holding
  the request, so it hears of a withdrawal within about 2 s. Logged as
  `solve.withdrawn` with a count only.
- **Tests:** `WorkerCancellationTest` "a challenge nobody is left to use is
  withdrawn when the last caller leaves" (fails without the change: the
  challenge stays parked) and
  `WebContentNetworkPolicyTests.testAnAttemptWhoseTaskWasWithdrawnStopsWithoutReportingAFailure`.

#### PLAY-17: offline or just after sleep, failures are blamed on the sources

- **Low · Reproduced (tests); the maintainer's log has three offline spells
  of about 2 s, none during a start.**
- **Where:** `PlayerViewModel` (`play`, `handlePlaybackError`),
  `ConnectivityMonitor`, `WebViewSolverService`.
- **Problem:** a stall already held its source while offline, but a start
  pressed while offline ran its whole search, a failed load while
  offline walked every mirror and then asked for fresh links before
  failing, and a challenge that failed because the network was down
  was reported, putting the site in ENG-18's back-off. Just after the Mac
  wakes, the network often answers before it works, with the same
  effect.
- **Fix (done):** while offline, Play says "You're offline" at once, and
  a failed load keeps its place ("Press Retry once you're connected")
  without walking mirrors or fetching links. For 20 s after waking, a
  failed load tries the same mirror once more ("Reconnecting…") before
  moving on. A challenge that fails while offline or in those 20 s ends
  as `offline` and is not reported, so no site is put in the back-off.
  3.5's learned ranking will skip these too.
- **Tests:** `PlayerFeatureTests.testOfflineAFailedLoadKeepsItsPlaceAndAStartSaysSoAtOnce`,
  `testJustAfterWakingAFailedLoadRetriesTheSameMirrorOnce`,
  `WebContentNetworkPolicyTests.testAnAttemptThatFailsWhileTheNetworkIsDownIsNotHeldAgainstTheSite`,
  `ConnectivityTests.testTheNetworkIsUnsettledForAWhileAfterWaking`. They
  do not build without the change.

#### PLAY-18: a long wait shows only a spinner

- **Low · Plan item (3.4).**
- **Where:** `PlayerViewModel.waitingCaption`, `PlayerScreenView`
  (`PlayerStatusOverlay`).
- **Problem:** the player showed a bare spinner however long a start took
  (D1), so a 15–56 s cold start (PLAY-13) gave no hint whether it was
  searching, waiting on a site's check or trying sources in turn.
- **Change (done):** a wait of under 3 s still shows the bare spinner. A
  longer one says what it waits on, under the spinner: "Finding
  streams…", "Waiting for a site check…" while a challenge is being
  solved, "Choosing a source…" when links are in but none has started,
  "Checking source 2 of 3…" while a mirror loads (or "Opening the
  stream…" when there is one). The text is hidden from VoiceOver, which
  keeps the existing status label.
- **Test:** `PlayerFeatureTests.testALongWaitSaysWhatItIsWaitingOn`. It
  does not build without the change.

#### PLAY-19: no way to start before the search settles on a link

- **Low · Plan item (3.4).**
- **Where:** `PlayerViewModel.canPlayNow` / `playNow`, `PlayerScreenView`.
- **Problem:** when the links found so far were ones a start waits past
  (an avoided source, above the quality cap, Dolby Vision only), the
  player waited for a better link or the end of the search without
  offering to start with what it had.
- **Change (done):** while links are in but none has started, a "Play Now"
  button under the spinner starts the best link found so far (logged as
  `player.play_now` with the link count). A better link that arrives
  before the first frame can still replace it (PLAY-08).
- **Test:** `PlayerFeatureTests.testPlayNowStartsTheBestLinkFoundSoFar`.
  It does not build without the change.

#### PLAY-20: a start on another source does not say the usual one was missing

- **Low · Plan item (3.4).**
- **Where:** `PlayerViewModel.noteUsualSourceIfMissing`.
- **Problem:** when the title's remembered source, or the user's first
  choice, was not among the links, playback started on another without a
  word, which looks like the preference was ignored.
- **Change (done):** once playback runs and the search is over, if that
  source was not among the links, a notice says "Your usual source wasn't
  available this time — playing …", once per start. Not shown when the
  source was offered (even if another started first), nor before the
  search ends. Logged as `player.usual_source_missing`, no names.
- **Test:** `PlayerFeatureTests.testANoticeSaysWhenTheUsualSourceWasNotAvailable`.
  It fails without the change (no notice).

#### PLAY-21: nothing remembers which sources work for a show

- **Medium · Plan item (3.5, first part).**
- **Where:** `SourceLearning` (new), `LearnedSource` (new SwiftData
  model), `LibraryStore` (learned-source reads and writes),
  `PlayerViewModel` (play events), `UserPreferences.learnSourceRanking`.
- **Problem:** the player kept one hand-picked source per title and
  nothing else. A source that failed every time for a show was tried
  first again on every episode, and one that always started fast had no
  advantage.
- **Change (done):** each title keeps one small record per source: a
  score, an event count, the host it was last seen on (so a renamed
  source still matches) and the quality it last played well at. They are
  written only on play events, with the plan's weights: picked by hand
  +3 (once it has played 10 s), played to near the end +2, first frame
  in under 3 s +1, 10 s or more −1, left by hand within 3 minutes −2,
  failed to load or left for buffering −3. The score halves every 14
  days. A source's failures count only once another source plays: when
  every source fails, none is to blame. Nothing counts against a source
  while offline or for 20 s after waking (PLAY-17), and a hand pick
  abandoned within the 10 s counts neither way. Streams outside the
  history (trailers, downloads, live channels, another profile) and a
  switch to turn learning off count nothing.
  The model is a new one with defaulted fields, so existing stores
  migrate lightweight (ADR-0011). It is not in backups, because use
  rebuilds it. It follows its title when a title's identity is migrated,
  and it goes with a local download's rows and with a library replaced
  by a restore. PLAY-22 uses
  the records to rank sources.
- **Test:** `SourceLearningTests`: the weights, the fade, nothing counting
  before three events, the head start, the rename, labels, the store, and
  each play event and exclusion above;
  `IdentityMigrationTests.testExplicitAssignmentResolvesOnlySelectedUnknownTitleAndPreservesDependents`
  (learned sources follow the title). They do not build without the
  change.

#### PLAY-22: sources are tried in the same order whatever worked before

- **Medium · Plan item (3.5, second part).**
- **Where:** `LinkRanker.rank(_:_:learned:)`, `PlayerViewModel.rankLinks`
  / `learnedScores` / `startsImmediately`, `LibraryStore.learnedSourceContext`.
- **Problem:** with PLAY-21's records in place, nothing used them: a source
  that failed for a show every time still came first.
- **Change (done):** every ranking of a start's links (the first order,
  late links, fresh links, the next episode's prepared links, a better
  start) now uses the show's learned scores. The order of trust is the
  title's hand-picked source first, then the learned score, then the
  global source order, then the extension's order. Avoided sources stay
  last whatever they scored, and Dolby Vision-only streams stay after the
  rest. A source with no score of its own in this show gets a quarter of
  its average across the same extension's other shows, capped at ±1. A
  source this show learned "often fails" (score −3 or lower) no longer
  starts at once: the start waits the grace period for a better one. A
  source that works was already started at once (PLAY-08). The records
  are read once per start, and with learning off nothing changes.
- **Test:** `SourceLearningTests` (the trust order; an avoided source stays
  last; nothing learned leaves the order as before; a source that often
  fails waits unless hand-picked; a show's ranking orders its session,
  and not with learning off). They do not build without the change.

#### PLAY-23: what was learned cannot be seen, reset or turned off

- **Low · Plan item (3.5, last part).**
- **Where:** `PlayerMirrorPicker` (PlayerHUDView), `PlaybackSettingsView`,
  `PlayerViewModel.learnedLabel` / `resetLearnedSources`.
- **Problem:** the learned ranking (PLAY-21, PLAY-22) changed which source
  played without any sign of why, and there was no way to undo it for a
  title or to turn it off.
- **Change (done):** the Quality & Mirrors picker shows "Usually works"
  (score 3 or more) or "Often fails" (−3 or less) beside a source once
  the title has three or more events with it. "Reset Learned Sources for
  This Title" below the picker forgets that title's records and leaves
  other titles' records alone. Settings › Playback has a switch, on by
  default: off, nothing is recorded or used.
- **Test:** `SourceLearningTests.testThePickerLabelsASourceAndATitleCanBeReset`
  (labels, reset, and none with learning off). It does not build without
  the change.

#### PERF-14: the poster preview while an info page loads is not smooth

- **Low · Maintainer request.**
- **Where:** `DetailsDestinationView` (RootView.swift).
- **Problem:** PERF-03 showed the title, poster and backdrop while an
  unsaved info page loaded. In use it did not feel smooth: the artwork
  loaded in while the page was about to replace it.
- **Change (done):** the preview is removed. A page with nothing saved
  shows the plain loading spinner again, as in 1.1.1. The rest of PERF-03
  is unchanged: a page opened before still shows its saved copy at once
  and updates it.
- **Test:** none automated. It is a SwiftUI view with no logic left to
  test, and no test referred to the preview. Full client suite passes.

### Phase 7: API parity, robustness and the rest

#### PROC-08: the subtitle download test checks before the subtitles are saved

- **Low · Reproduced (CI run on the branch, 11 December 2026).**
- **Where:** `client/Tests/DownloadReliabilityTests.swift`,
  `testSubtitleSidecarsAreSavedAndDiscoverable`.
- **Problem:** a download is marked completed when the video is committed;
  its subtitle sidecars are fetched after that, by design. The test looked
  for sidecars as soon as it saw "completed", so on CI's slower runner it
  found none.
- **Fix (done):** the test serves its subtitle with a 1 s pause mid-file,
  so the subtitle always lands after the video (it failed this way before
  the fix), and waits up to 10 s for the sidecar. No app change.

#### PROC-09: the ENG-15 test's second connection can find the slot still taken

- **Low · Reproduced (CI run on the branch, 11 December 2026).**
- **Where:** `engine/…/WorkerEgressProxyTest.kt`, "a client that hangs up
  mid-handshake raises nothing and frees its slot".
- **Problem:** the test gives the proxy one slot, cuts one handshake short,
  then at once opens a second. If the proxy has not yet seen the first
  hang-up, its slot is still taken and it closes the second connection at
  once (correct behaviour), and the test's own write fails with "Broken
  pipe", as on CI.
- **Fix (done):** the first connection now closes 300 ms late, so the
  slot is always taken at first; the test retries the second handshake
  until the proxy answers it (up to 5 s) and asserts that it did. With a
  single attempt it fails; with retries it passes. No engine change.

#### LIB-04: `AesHelper.cryptoAESHandler` encrypt mode changed meaning

- **Medium · Confirmed · Was:** A-04.
- **Where:** `library/…/extractors/helper/AesHelper.kt:32-51`.
- **Fix:** restore upstream encrypt semantics exactly: parse `{ct, iv, s}`,
  derive the key and IV from `pass` and `s`, encrypt `ct`, return base64. Add
  any "produce CryptoJS JSON" behaviour as a new function.
- **Tests:** known-answer vectors produced with CryptoJS.
- **Fix:** confirmed: since `f12d5a7` encrypt ignored `{ct, iv, s}`, made
  a random salt, encrypted the whole `data` string and returned new JSON,
  so an extension that encrypts a token got JSON with a different
  ciphertext on every call. Encrypt is back to the 1.0.0 (upstream) code:
  parse the JSON (null if it isn't), derive the key and IV from `pass` and
  `s`, encrypt `ct`, return base64. Decrypt is unchanged. No "produce
  CryptoJS JSON" function was added: nothing in this repository needs one,
  and it would add public API. `library.api` is unchanged. `AesHelperTest`:
  CryptoJS 4.2.0 known-answer vectors for encrypt and decrypt, a round
  trip, the padding-name overload, and non-JSON input.

#### LIB-05: HLS AES IV parsing

- **Low · Confirmed · Was:** A-10.
- **Where:** `library/…/utils/M3u8Helper.kt:76-77`, `:91-100`, `:334-343`.
- **Fix:** capture `IV=(0[xX][0-9a-fA-F]+)` and left-pad to 16 bytes. The
  default IV is `EXT-X-MEDIA-SEQUENCE + index` (RFC 8216 §5.2).
- **Tests:** an IV followed by `KEYFORMAT`; a short IV; a media sequence of 5.
- **Fix:** confirmed: `(?:,IV=(.*))?` took the rest of the line, so
  `IV=0x…,KEYFORMAT="identity"` or a short IV became the text's bytes and
  the segment failed to decrypt; without an IV, segment `i` used `i + 1`
  and ignored `EXT-X-MEDIA-SEQUENCE`, so the first 16 bytes of every
  segment were wrong. `hslLazy` now reads only the hex after `IV=`,
  left-padded to 16 bytes, and stores the playlist's media sequence in an
  `internal` field of `LazyHlsDownloadData`; `resolveLink(i)` uses
  `sequence + i` when there is no IV. The public `getDecrypted(…, index)`
  keeps its upstream `index + 1` default for extensions that call it
  directly, and no signature changes (`library.api` unchanged).
  `M3u8HelperTest`: segments encrypted with javax.crypto on a local server
  for an IV followed by `KEYFORMAT`, a short IV, and media sequences 5
  and 0; all three failed before the change.

#### ENG-11: `android.net.Uri` stub and line breaks

- **Low · Confirmed · Was:** A-09.
- **Where:** `engine/src/main/kotlin/android/net/Uri.kt:27`.
- **Fix:** match only the scheme prefix, or use `DOT_MATCHES_ALL`.
- **Tests:** `\n` and `\r\n` suffixes in the stub conformance tests.
- **Fix:** confirmed: `.` stopped at the line break, so `matchEntire`
  failed and `https://example.com/a\n` parsed with no scheme and no host.
  The scheme regex uses `DOT_MATCHES_ALL`; the line break stays in the
  path or query, as on Android. Only extensions use the stub; nothing in
  the engine reads hosts through it. `AndroidStubConformanceTest`: `\n` and
  `\r\n` endings and a line break inside the path (failed before).

#### ENG-12: SOCKS egress tunnel and half-close

- **Low · Likely · Was:** A-11.
- **Where:** `engine/…/worker/WorkerEgressProxy.kt:107-114`.
- **Fix:** on upload EOF, `shutdownOutput` the remote and let the download
  direction finish (bounded by `idleTimeoutMs`). Close both sockets on an
  error, an idle timeout, or once both directions are done.
- **Tests:** a client that half-closes still receives the full response;
  the idle tunnel still closes.
- **Fix:** proven (was Likely): a test client that sends its request and
  half-closes got an empty reply, because the upload direction's EOF
  closed both sockets at once. `pipe` now reports whether its side ended
  (EOF) or failed (error, idle timeout). After the worker's EOF the tunnel
  passes the half-close on and waits for the reply, which ends at the
  origin's EOF, an error or `idleTimeoutMs`; an error or idle timeout in
  either direction closes both. `WorkerEgressProxyTest`: a half-closing
  client receives a 58 KB reply sent after the request's EOF (failed
  before), and a half-closed tunnel to a silent origin still closes and
  frees its slot.

#### ENG-03: search fan-out starts up to 12 worker JVMs

- **Medium · Confirmed · Was:** E2.
- **Evidence:** `worker.cap_exceeded` 81×, `worker.evicted` 375×,
  `worker.capacity_refused` 1×. Each worker uses about 300 MB.
- **Fix:**
  - Bound concurrent worker starts per fan-out (search, connectivity test) to
    4 (D5). Results keep streaming as each provider answers.
  - Order providers by recent use.
  - Already-running workers are used first.
- **Tests:** a fan-out over 13 providers never reserves more than
  `maxRunning`.
- **Fix:** confirmed: a search ran up to 8 providers at once (one global
  permit pool) and each cold one started a worker, so with one worker busy
  elsewhere (the player's) a fan-out reserved 9 and overflowed. Each
  fan-out (`/search`, `/search/stream`) now has 4 start slots (D5): a
  search whose worker is not running takes one for the whole search
  before its search permit, so one waiting for a slot holds no permit a
  warm provider could use. Providers are asked running-worker first, then most recently
  used; `/search` still returns results in the listed order. The
  connectivity test starts no workers (it probes sites from the engine),
  so it is unchanged. `WorkerAdmissionTest`: with one worker busy, a
  fan-out over 13 fake-worker providers starts 4 at once (8 before) and
  never reserves more than `maxRunning`; the ordering rule. `ipc-api.md`
  says so.

#### ENG-08, ENG-09, ENG-10: small engine items

- **ENG-08** (`RateLimiter.kt:41`): give `/media/relay`, `/media/inspect` and
  `/links/verify/*` their own bucket, separate from `/links`. Test: exhausting
  `links` doesn't refuse relay registration.
  **Fix (ENG-08):** confirmed: relay registration answered 429 once link
  loading had used up the shared `links` bucket. `/media/relay`,
  `/media/inspect` and `/links/verify/start` now use their own `media`
  bucket (60, 30/s, as `links`); `/links/verify/stop` was never limited.
  `MediaRelayTest`: with `links` exhausted, a relay still registers
  (failed before).
- **ENG-09** (`WorkerRuntime.kt`, `processResidentBytes`): replace the
  per-worker `/bin/ps` spawn with heap reports from the workers (ENG-02), or a
  single `ps` call covering all PIDs.
  **Fix (ENG-09):** confirmed: the idle reaper ran `/bin/ps` once per idle
  worker past its grace period, every minute. It now makes one
  `ps -o pid=,rss= -p <all>` call per reap (PIDs ps can't take are left
  out; exited ones are absent). Heap reports from the workers were not
  used: resident size is what the 512 MB threshold (D4) measures.
  `WorkerAdmissionTest`: two idle workers are measured by one probe (two
  before); the real probe reads two live processes in one call.
- **ENG-10:**
  - Add an SLF4J no-op provider.
  - Drop `jdk.incubator.foreign` from the launch flags if nothing needs it.
    Verify the self-test; the flag may be required by a dependency.
  **Fix (ENG-10):** confirmed: with slf4j-api 2.0.18 and no provider, every
  engine and worker launch printed SLF4J's "no providers" warning. `main`
  (which also starts workers) now names SLF4J's own no-op provider,
  `NOP_FallbackServiceProvider`, and keeps its notices to warnings, unless
  set on the command line; no dependency was added. The incubator flag
  stays: `FullFsync` uses `jdk.incubator.foreign` for `F_FULLFSYNC` on
  durable commits, so its JVM warning remains (JDK 17 has no switch to hide
  it). `EngineLoggingTest`: a child JVM without the setting prints the
  warning; with it, stderr is empty (failed before).

#### PLAY-07: the unseekable-resume failover skips good sources

- **Low · Likely · Was:** P7.
- **Where:** `PlayerViewModel.swift:1371` (`handleSeekable`).
- **Fix:** don't fail over on `seekable=false` alone. Let the per-file
  `start=` resume run; fail over only if the seek's reply reports an error
  (already received in `handleCommandReply`) or playback starts at 0 while a
  resume was requested.
- **Tests:** `seekable=false` with a successful start doesn't switch.
- **Not reproducible:** the case it describes, `seekable=false` while the
  `start=` resume works, did not occur. Reproduction (fix session, mpv 0.37
  on Linux; the app bundles 0.41.0): a 2-minute fixture as MP4, MKV,
  MPEG-TS and HLS VOD, each served by a local server that honours `Range`
  and by one that ignores it, loaded with the app's cache options and
  `start=60`. In all 8 runs, `seekable=false` came only with mpv refusing
  the start seek ("Cannot seek in this stream") and playing from 0;
  `seekable=true` always started at 60 s. The value is reported once,
  between `file-loaded` and the first `playback-restart`, and does not
  change. So a source that reports `seekable=false` could not have resumed,
  and the one failover per play request (then "starting from the
  beginning") is right. No change. If a provider is seen to resume after
  reporting `seekable=false`, reopen with its `player.unseekable_failover`
  log lines.

#### PLAY-08: the 1.5 s grace delays most starts

- **Low · Confirmed · Was:** P7.
- **Where:** `PlayerViewModel.swift:294` and `:583`.
- **Fix:**
  - Start at once on the first link at or below the quality cap from a
    non-avoided source.
  - If a link that ranks higher arrives within 3 s, before the first frame,
    switch to it silently.
  - Keep the remembered-source fast path.
- **Fix:** confirmed: `startsImmediately` (`PlayerViewModel.swift:676`)
  started at once only for the title's remembered source or the
  first-priority source; every other first link waited 1.5 s. Now a first
  link also starts at once when its source is not avoided and its quality is
  at or below the cap (an unknown quality counts as below; a cap of 0 means
  none). The remembered source at its quality and the first-priority source
  still start at once, whatever the cap or the avoided list says. A
  Dolby Vision-only link, an avoided source or a link above the cap still
  waits up to 1.5 s for a better one, as before. After any start, until the
  first frame (or the user picks a mirror), a link that arrives within 3 s
  and ranks above the one loading replaces it, with no notice and without
  changing the title's remembered source. The replaced link stays as an
  untried mirror. Logged as `player.start_switched {ms}`. Tests: a usable
  first link starts in less than the old 1.5 s; a better one replaces it
  before the first frame, silently, and a lower one only joins the list;
  after the first frame, or after the 3 s window, a better link only joins
  the list; the start rules for the cap, avoided, remembered, first-priority,
  unknown-quality and Dolby Vision-only links. Measure on the Mac:
  `player.first_frame` for a few titles, before and after.

#### PLAY-10: cookie-carrying links always go through the relay

- **Medium · Unverified · Was:** P7; `Remaining-Work.md` §7.
- **Where:** `engine/…/LinkIntake.kt:111-118` (adds the engine's cookies to
  every link) and `PlayerViewModel.swift` (`loadPlan` → `credentialedStream`
  → relay).
- **Work:**
  - The maintainer confirms playback and seeking on 2–3 extensions whose
    links carry cookies; check `relay.manifest_refused` and
    `relay.upstream_failed`.
  - If the relay is the bottleneck, consider attaching only cookies the
    stream host set itself, not Cloudflare clearance for unrelated paths.
    Never weaken the credential rules (Security M2).
- **Status (fix session):** the code path is as described:
  `LinkIntake.withSessionHeaders` adds the engine's cookies when the
  extension set none, and any `Cookie` header makes the player load the
  link through the relay (`MediaResourcePolicy.carriesCredentials`). The
  cookies are those the engine's jar returns for the stream's own URL
  (`loadForRequest`), so cookie domain and path rules already apply; they
  are not every clearance cookie the engine holds. Whether playback and
  seeking work through the relay needs real extensions: left to the
  maintainer, as above. No change.

#### PLAY-11: player teardown makes blocking mpv calls on the main thread

- **Low · Confirmed · Was:** A-14.
- **Where:** `MetalVideoView.swift:1624-1625`.
- **Fix:** `mpv_set_property_async`, or an async `stop` command, before
  clearing the wakeup callback.
- **Fix (done):** confirmed: `performShutdown` set `pause` and `mute` with
  `mpv_set_property_string`, which waits for mpv's core thread, on the main
  thread when the player closes. Both now use the file's existing
  `setFlagAsync` (`mpv_set_property_async`), queued before the wakeup
  callback is cleared; the rest of the teardown was already off the main
  thread. No unit test: it needs a real mpv. Mac check: close the player
  while a slow stream is still opening; the window closes at once.

#### APP-03: the `onOpenURL` guard may drop deep links

- **Low · Unverified · Was:** A-13.
- **Where:** `client/Sources/UI/Navigation/RootView.swift:198-203`.
- **Fix (after reproducing on the Mac):** route through
  `WindowSessionRegistry.shared.routedSession`, or add
  `.handlesExternalEvents(preferring: ["*"], allowing: ["*"])`.
- **Status (fix session):** not reproduced: which window's `onOpenURL`
  SwiftUI calls cannot be shown without a Mac. The guard is as cited: a
  link that reaches a window other than the registry's active one is
  dropped, and the `WindowGroup` sets no `handlesExternalEvents`, so
  SwiftUI chooses (or opens) the window. Reproduce on the Mac before
  changing anything:
  1. With one window open and in front, run
     `open "cloudstreamapp://search?q=test"`: the search should run in it.
  2. Repeat with the app in the background, with two windows (File ▸ New
     Window, then click the first one), and with every window closed
     (app still running).
  3. Note any case where nothing happens or a new empty window opens. If
     there is one, apply the fix above and repeat 1–2.
- **Reproduced (Mac session, 11 December 2026):** with one window open and
  the app in the background, `cloudstreamapp://search?q=test` opened a
  second window on Home and the search ran in neither: SwiftUI made a new
  window for the link, and its session was not the registry's active one,
  so the guard dropped the link.
- **Fix (done):** `RootView` accepts the app's link schemes in an open
  window (`handlesExternalEvents(preferring:allowing:)` with the four
  schemes; `"*"` was tried and is not needed), and whichever window
  receives a link runs it in `WindowSessionRegistry.shared.routedSession`,
  the window last used. With no window open, the new window takes the
  link through the registry's pending session. Test:
  `SidebarNavigationUITests.testADeepLinkRunsInTheOpenWindow` (fails
  before: "the link's search did not run"; passes after).
- **Note for testing on a Mac with CloudStream installed:** a plain
  `open cloudstreamapp://…` may go to the copy in `/Applications` rather
  than the build under test, which then starts a second instance and logs
  `daemon.data_root_in_use`. Use `open -a <the running app's path>`.

#### APP-04: a Dock click with no window open may bring back a hidden window

- **Low · Unverified (fix session, PROC-01 review).**
- **Where:** `client/Sources/App/CloudStreamMacApp.swift:155`,
  `applicationShouldHandleReopen`, added by `f12d5a7` for a QA finding
  that was itself not reproduced ("the app does nothing when its Dock icon
  is clicked with every window closed").
- **Problem (suspected):** with no visible window, the handler brings the
  first window in `NSApp.windows` that can become main to the front, and
  then lets the system's own handling run as well. A window that is only
  hidden, such as a closed Settings window that SwiftUI keeps, may come
  back instead of the library window, or alongside a new one. Which windows
  stay in that list after they close can't be checked without a Mac.
- **Not reproduced (Mac session, 11 December 2026):** a reopen event (as a
  Dock click sends) brought back exactly one library window in steps 1–3;
  Settings stayed closed in step 2. No change.
- **Reproduce on the Mac before changing anything:**
  1. With the app running, close every window (⌘W) and click the Dock
     icon: one library window should appear.
  2. Open Settings (⌘,), close it, close the library window, and click the
     Dock icon: note whether Settings comes back, a library window appears,
     or both.
  3. Minimise the library window and click the Dock icon: it should come
     back. Repeat after playing something and closing the player.
  4. If step 2 or 3 brings back the wrong window, limit the handler to
     minimised library windows (or remove it if step 1 works without it)
     and repeat 1–3.

#### LIB-06: `SyncRedirector` passes extensions the bare ID

- **Low · Reproduced (fix session, PROC-01 review).**
- **Where:** `library/…/metaproviders/SyncRedirector.kt:46`.
- **Problem:** `f12d5a7` changed the ID handed to an extension's
  `getLoadUrl` from the whole match (`anilist.co/anime/1234`, as upstream
  passes it) to the captured number (`1234`). Extensions are written for
  upstream and may read the ID from the path they are given. Nothing in the
  engine calls `redirect`, so only an extension that calls it is affected.
- **Fix:** upstream's argument is restored (`.value`). Test:
  `SyncRedirectorTest` (failed before: `getLoadUrl` received `1234`).
  `library.api` is unchanged.

#### ENG-14: relayed playlists refuse IPv6-literal hosts

- **Low · Reproduced (fix session, PROC-01 review).**
- **Where:** `engine/…/ManifestRewriter.kt`, `sanitizeReference`, and
  `MediaRelay.kt`, `under`.
- **Problem:** `f12d5a7` started percent-encoding `[` and `]` in playlist
  references so that segment names holding them map. It encoded them
  everywhere, including the brackets around an IPv6 host. A playlist that
  names `https://[2001:db8::1]/v/seg1.ts` was mapped before `f12d5a7` and
  is refused since ("scheme": the escaped host no longer parses), and a
  directory resource whose base has an IPv6 host resolves to a URL with no
  host. Probe against both versions: the IPv6 reference mapped before and
  is refused now; `seg[1].ts` was refused before and maps now.
- **Fix:** one helper, `ManifestRewriter.escapeBrackets`, encodes brackets
  everywhere except in the authority of an absolute or scheme-relative
  reference; both places use it. Bracketed segment names still map. IPv6
  hosts pass the same public-address check as before `f12d5a7`, when they
  are mapped and on every redirect. Test: `MediaRelayTest`, a master
  playlist naming an IPv6 variant whose segments are `seg[1].ts` and an
  absolute IPv6 URL (failed before: the master answered 415).

#### ENG-15: the egress proxy's threads die on a worker hang-up

- **Low · Reproduced (Mac session, 11 December 2026).**
- **Where:** `engine/…/worker/WorkerEgressProxy.kt`, `acceptLoop`.
- **Problem:** a worker that closes its connection during the SOCKS
  greeting or authentication makes `readUnsignedByte` throw
  `EOFException`. `serve` let it escape, so it ended the pool thread as an
  uncaught exception: a stack trace in `daemon-stderr.log` each time (12 in
  the maintainer's log, 8 – 10 December) and a new thread for the next
  connection. The slot was released and the socket closed, so nothing
  leaked.
- **Fix (done):** the pool task catches `IOException` from `serve`; the
  socket is already closed by `serve`'s `use`. Test:
  `WorkerEgressProxyTest` "a client that hangs up mid-handshake raises
  nothing and frees its slot" (failed before: two uncaught
  `EOFException`s).

#### PROC-01: review the rest of `f12d5a7`

- `f12d5a7` touched 75 files, and 12 of its changes introduced defects.
- Review every hunk not covered above, library first (it is the extension
  API). For each, compare with upstream CloudStream behaviour.
- Record new findings in this document as new IDs.
- **Review (fix session).** Every hunk of the 67 code files (16 library,
  15 engine, 36 client) was read against the code before `f12d5a7` (for
  `library/`, the upstream code imported in `2fd719d`) and its callers. The `qa-audit/` files are
  documents (PROC-02). New findings: LIB-06 and ENG-14 (fixed, with
  tests) and APP-04 (needs a Mac). Hunks already covered elsewhere:
  LIB-01 to LIB-05, ENG-06, ENG-11, ENG-12, DATA-02, DATA-03, APP-01 to
  APP-03 and PLAY-11. The rest:
  - **Library, kept as they are (deviations from upstream an extension
    could notice, judged safe):**
    - `splitUrlParameters(String)`: a query-only string (`?a=1&b=x`) now
      gives its parameters, where upstream gave none, and a malformed URL
      gives an empty map, where upstream threw.
    - `cmap` runs in a `coroutineScope`: one failure cancels the other
      calls and is thrown to the caller, where upstream cancelled the
      caller's job. Nothing in this repository calls it.
    - `AtomicList` locks its own lock: code that synchronises on the list
      object no longer excludes its operations. Nothing here does.
    - `JsInterpreter` refuses lists longer than 100,000 entries; the
      sparse arrays it guards against otherwise used unbounded memory.
    - Input that made upstream throw now gives an empty result:
      `CryptoJS.decrypt` returns `""` for text that is not Base64 or is
      shorter than its 16-byte header (a wrong password still throws);
      `JsHunter` returns `""` for a delimiter index outside its alphabet
      and stops at the end of the input; `getTotalEpisodeIndex` on a title
      with no episodes returns the episode number; `Maxstream` returns no
      links when the page names no source, where upstream requested the
      URL `null`; `WebViewResolver` on the JVM with no WebView host
      returns no result instead of calling `TODO()`. `HlsPlaylistParser`
      clamps integer attributes above `Int.MAX_VALUE`, where upstream threw
      `NumberFormatException` (text that isn't a number now throws its
      `ParserException`), and reads negative values, which HLS doesn't
      allow, as 0. Input that worked upstream gives the same result
      (`JsHunter` digits above 9, which upstream rejected, now read as
      base-36 digits).
  - **Library, no change in behaviour:** `Uqload` (imports only);
    `loadExtractor` iterates a snapshot of the registered extractors, in
    the same order.
  - **Engine, correct:** non-null `Resources`/`Assets` and `getDataDir`
    in the `Context` stub, and `ContextWrapper` delegating to its base
    (as Android); `Looper` and `TextUtils.split` (Android's results);
    `PendingSignal` split per kind (every park site wakes its own waiter
    and the default one); `PluginBridge` resources; `WorkerClient` closes
    its streams; the relay's query separator.
  - **Client, correct:** a ready update is installed on SIGTERM and
    SIGINT as on a normal quit; `cancelDownload` also discards a prepared
    update (the uninstaller uses it); timestamps written and parsed with
    `Date.ISO8601FormatStyle` (same text as before); `hexString` and the
    vault token unchanged; Now Playing drops non-finite values (the
    dictionary is rebuilt on each update); pausing a queued or resolving
    download, and the queue drained after a finalising retry; the ffmpeg
    SIGKILL escalation; the media resolver completes a task it refuses
    instead of letting it time out; the pending extension restore survives
    a relaunch (its file is outside the per-profile backup folders);
    identity migration remaps `mergedIntoID` and drops page entries that
    would collide; the import flag is reset on every path; the library
    and page caches (a profile switch bumps the store version); a page
    selection returns to Home on a profile switch; the duplicate
    bootstrap in Extensions removed (`AppState` bootstraps when the
    engine is ready); one presented frame per display tick, and the GL
    context read under its lock; the windowed frame cleared after full
    screen; stale scrub-preview events drained before a seek; media
    polling sleeps at least 250 ms a pass; Retry after a failed episode
    change plays the requested episode; non-finite subtitle delays and
    intro marks ignored; the display-sleep activity ended on deinit.
  - **Client, accepted:** the recovery snapshot retries a busy database
    for up to about 20 s on the main actor; it runs only before an
    identity migration, and the store's WAL mode means readers are not
    normally blocked. The split-audio EDL strips `,` and `;` from track
    titles and languages; mpv reads `%len%`-escaped values whole, so this
    was not needed, but it only changes how such a title is shown.

---

### Phase 8: observability and records

#### OBS-01: player decisions are not logged

- **Medium · Confirmed.** The app log has 13 lines in two days, and no failover
  or stall events.
- **Fix:** add `DaemonLog.client` events, with no URLs, headers or titles:
  - `player.mirror_failed {mirror, reason}`, where the reason comes from
    mpv's last error or the HTTP status;
  - `player.stall_failover {reason, stalledSeconds, cacheSpeed}`;
  - `player.premature_eof {position, duration}`;
  - `player.links_refreshed {outcome}`;
  - `player.prefetch {outcome}`;
  - `worker.pinned` / `worker.unpinned`.

  Check `DiagnosticsExport` includes them.
- **Fix:** all but one landed with the items they describe:
  `player.stall_failover {reason, stalledSeconds, cacheSpeed}` with
  PLAY-01 (`855577b`), `player.premature_eof {position, duration}` with
  PLAY-02 (`9c8444d`), `player.links_refreshed {outcome}` with PLAY-03
  (`864f189`), `player.prefetch {outcome}` with PLAY-04 (`0c9e099`), and
  the engine's `worker.pinned` / `worker.unpinned` with ENG-02
  (`6443ded`). This commit adds `player.mirror_failed {mirror, reason}`,
  logged when a failure counts (the file was loading or playing). The
  reason is a fixed code: mpv's error name for an END_FILE error
  (`loading_failed`), with the HTTP status ffmpeg logged for that file
  (`loading_failed/http_403`); `load_refused`, `rejected_input`,
  `rejected_key` or `engine_setup` from the video view; `load_deadline`
  or `premature_eof` from the model. Only the three digits after ffmpeg's
  "HTTP error" are read from its log line. Diagnostics ▸ Export Logs
  writes the whole client log, so every event is in an export; no change
  was needed there. Test: `PlayerLifetimeTests` checks the reason codes
  (needs a Mac).

#### PROC-03: a link-streaming timing test fails on a cold JVM

- **Low · Reproduced (fix session, while working on ENG-07).**
- **Where:** `engine/src/test/kotlin/com/lagradost/macos/LinksStreamingTest.kt`,
  `links are reported progressively before resolution completes`.
- **Problem:** it asserts the first link arrives within 200 ms. Run alone, in
  a fresh test JVM, it failed in 4 of 7 runs: 2 of 3 before the ENG-07
  change touched any production code, and 2 of 4 after. One-time
  class loading lands inside the measured window. In the full suite, earlier
  tests warm the JVM and it passes.
- **Fix (proposed):** warm the path with one untimed call before measuring,
  or measure the gap between the two links rather than from the start.
- **Fix:** reproduced again: run alone, it failed 4 of 6 times. The test now
  checks the gap between the two links (at least 250 ms, the slow
  extractor's delay), which still fails if links are held back and sent
  together, instead of the first link's time from the start. Run alone 8
  times: 8 passes. Test-only change.

#### PROC-04: two engine lifecycle tests time a Python fixture's start

- **Low · Reproduced (fix session, CI).** Found at the Phase 4 and Phase 5
  checkpoints: the first attempt of runs 48497866560 and 48533311063 failed
  the same two tests; the Phase 2 and Phase 3 runs passed them. No product
  code is involved.
- **Where:** `client/Tests/EngineLifecycleTests.swift`.
- **Problem:**
  - `testAnOrphanedEngineHoldingTheLockIsStoppedOnceThenTheEngineStarts`
    is the suite's first test and its first `python3` start. On the runner
    that start took about six seconds (the "data root in use" exit was
    logged only after the 5 s wait had failed).
  - `testSustainedHealthResetsRetryBudgetButPreservesDesiredSafeMode`
    answers "healthy" before the fixture process is running, so the 0.1 s
    stable-health window can pass while the interpreter is still starting.
    The retry budget is then reset before each crash (both crashes were
    logged as attempt 1) and safe mode is never requested.
- **Fix:** the suite starts `python3` once, untimed, before its first
  fixture. The sustained-health test is healthy only once its fixture has
  written its start marker, as a real engine answers only after it started,
  and allows 5 s for that start. What the tests check is unchanged.

#### PROC-05: a download resume test depends on loopback delivery timing

- **Low · Reproduced (fix session, CI).** Found at the Phase 6 checkpoint:
  run 48543771009 failed it; earlier runs, including 48537328602, passed
  it. No product code is involved.
- **Where:** `client/Tests/DownloadReliabilityTests.swift`,
  `DirectFileJobTests.testInterruptedTransferResumesWithRange`.
- **Problem:** the fixture server sends the headers and the first 1 MiB at
  once, then closes. Over loopback URLSession can see the early close
  before it has passed any bytes to the job; it then fails the transfer and
  drops what it had buffered ("received (uncompressed): 0" in the log). The
  part file is empty, and the test's first check fails. In use, bytes that
  arrived before a cut have already been written, and a resume starts from
  what the part file holds, so nothing is lost or misplaced.
- **Fix:** the test's server sends the cut transfer in 64 KB chunks 10 ms
  apart, so bytes reach the job before the close, as they do over a real
  network. What the test checks is unchanged.

#### PROC-06: two egress proxy tests expect a slot back the moment a tunnel closes

- **Low · Reproduced (fix session).** Found in the full engine run after
  ENG-12: `an idle tunnel to a silent upstream is closed and frees its slot`
  failed once. No product code is involved.
- **Where:** `engine/src/test/kotlin/com/lagradost/macos/WorkerEgressProxyTest.kt`,
  that test and `a half-closed tunnel to a silent upstream is closed when
  idle` (added for ENG-12).
- **Problem:** both use a proxy with one slot, wait until the proxy closes
  the first tunnel, then open a second. The proxy releases the slot just
  after the client sees the close, once both sockets are closed and the
  reply direction has stopped, so the second tunnel can arrive first and be
  refused ("Broken pipe"). With all cores busy, the older test failed 6 of 8
  runs against the code before ENG-12, so the race predates it; the ENG-12
  test, where the slot is released by the other thread, failed 5 of 6.
- **Fix:** the second tunnel is retried for up to 5 s until it is admitted.
  A slot that is never freed still fails both tests (checked by removing
  the release). Under the same load: 8 of 8 runs pass. Test-only change.

#### PROC-02: correct the "68 / 68 remediated" sign-off

- Add a note to `qa-audit/00-audit-summary.md` pointing to this document and
  the adversarial audit. Don't rewrite history.
- **Fix:** a dated note at the top of `qa-audit/00-audit-summary.md` says
  the sign-off overstates the state and points to both documents; the rest
  of that file is unchanged.

---

## 5. Phases and order

| Phase | Items | Builds/tests possible in Linux | Mac checkpoint after |
|---|---|---|---|
| 1 | LIB-01, LIB-02, LIB-03 | Yes (`:library:test`) | No (but a quick play test is welcome) |
| 2 | PLAY-01, PLAY-02, PLAY-03, PLAY-06, ENG-01, ENG-06 | Engine and library yes; Swift no | **Yes** |
| 3 | PLAY-04, PLAY-05, ENG-02, ENG-07 | Partly | **Yes** |
| 4 | ENG-04, ENG-05, ENG-13, GH-16 | Engine yes | Yes, if Swift was touched |
| 5 | DATA-01, DATA-02, DATA-03, APP-01, APP-02, DATA-05, DATA-04 | No (Swift) | **Yes** |
| 6 | PERF-01 … PERF-05 | Engine part only | **Yes** |
| 7 | LIB-04, LIB-05, ENG-11, ENG-12, ENG-03, ENG-08…10, PLAY-07, PLAY-08, PLAY-10, PLAY-11, APP-03, PROC-01 | Mostly | **Yes** |
| 8 | OBS-01 (land alongside 2–3 where practical), PROC-02 | – | – |

OBS-01's player events belong with the Phase 2 and 3 changes they describe;
land them together.

---

## 6. Decisions for the maintainer

Each has a recommended default. The fixing session uses the default unless
told otherwise, and records the choice here.

| # | Decision | Recommended default |
|---|---|---|
| D1 | Buffering policy default and thresholds (PLAY-01) | "Ask"; `cache-pause-wait` 4 s; switch on 30 s stalled within 120 s or one 25 s stall, with low cache input rate |
| D2 | Artwork disk cache default and options (PERF-01) | 1 GB; options 500 MB / 1 GB / 2 GB / 5 GB |
| D3 | Memory policy vs the 160 MB idle budget (`Rules.md` §3) | Trim to 128 MB on deactivate and 48 MB on memory pressure. Fast disk thumbnails make reloads cheap. Update `Rules.md` to say artwork counts against the budget only after memory pressure. |
| D4 | Worker recycle threshold and pinning (ENG-02) | 512 MB resident (or heap-based); pin the playback provider while the player is open |
| D5 | Fan-out worker concurrency (ENG-03) | 4 |
| D6 | DNS fallback (ENG-04) | Transport failures only; label filtering resolvers |
| D7 | Saved page sizes (PERF-02, PERF-03) | Home: page 1 of the newest 20 providers; details: 500 titles / 200 MB / 7 days |
| D8 | Worker HTTP cache (PERF-04) | Each worker gets the configured size in its own home; "In use" sums them |
| D9 | Cancellation policy (ENG-01) | No kill on caller cancellation; at most 4 abandoned calls per worker, then recycle when idle |
| D10 | Intel build and macOS 14 (GH-17) | Out of scope until the maintainer decides; see GH-17 |

**Choices used by the fixing session:**

- D1: the default, in PLAY-01. Live streams keep ADR-0022's policy.
- D9: the default, in ENG-01 (no kill on caller cancellation; more than four abandoned calls recycle the worker once idle).
- D4: the default, in ENG-02 (512 MB resident, not heap-based; the player pins its provider while it is open).
- D2: the default, in PERF-01 (1 GB), and its options, in PERF-05 (Settings ▸ Storage offers 500 MB, 1 GB, 2 GB and 5 GB).
- D3: the default, in PERF-01 (128 MB on deactivation, 48 MB on memory pressure; `Rules.md` §3 says so).
- D7: the default for Home, in PERF-02 (page 1 of the newest 20 providers, at most 16 MB), and for info pages, in PERF-03 (500 titles, 200 MB, 7 days).
- D8: the default, in PERF-04 (each worker keeps the configured size in its own home; In use sums them).
- D5: the default, in ENG-03 (4 worker starts per search fan-out).

---

## 7. Needs the maintainer (not code)

- **GH-16:** reply (draft from the fix session), and ask the reporter to try
  1.1.1 with Cloudflare DNS.
- **ENG-13:** read the new TLS `cause` field in a diagnostics export after a
  few failures, and compare those hosts with Android on the same network
  (ENG-13, step 2).
- **GH-17:** decide on Intel support. Intel hardware isn't needed to *build*
  (GitHub's Intel macOS runners can build the x86_64 media stack, JRE and DMG
  and run the self-test), but the reporter runs macOS 14 and the app targets
  macOS 15.
- **GH-DEPS:** review and merge #13 (dex-tools 2.4.39), #14 (ktor-http 3.6.1),
  #15 (gson 2.15.0) and #18 (action-gh-release 3.0.5).
- **Remaining-Work.md, still open:**
  - §3: copy the portable build to the other Mac.
  - §7: live channel acceptance; cookie-relay playback (PLAY-10); one real
    Delete CloudStream run.
  - §8: RT-15, RT-11, RT-02/03/05/09/10 as needed.
  - §10: M0 catalog baseline, M4 W3, M5 X1, M6 U4 (Instruments trace).
  - The `qa-ui-checklist.md` pass.
- **Your own settings now:** switch DNS from AdGuard to Cloudflare. Check
  `du -sh ~/Library/Caches/CloudStreamMac/images`: about 200 MB means the cap
  is churning.

---

## 8. Verification on the Mac, per phase

After each Mac checkpoint, run:

1. `make build` and `make test` (or the Xcode equivalents in `CONTRIBUTING.md`).
2. The standing rule in `Remaining-Work.md`: search, open a title and play on
   2–3 extensions you use. Then check `~/Library/Logs/CloudStreamMac/daemon-stdout.log`
   for `worker.killed`, `worker.crashed` and `daemon.recovery`.
3. The phase's own checks:

| Phase | Checks |
|---|---|
| 1 | Titles on MixDrop, Mp4Upload and StreamWish-family hosts list links again |
| 2 | A throttled 4K stream stays on its source; closing the player mid-resolution doesn't produce `worker.killed`; a link with `[ ]` in its name plays; Retry after a long pause gets fresh links |
| 3 | Episode end → next episode first frame in under 1 s when preloaded, under 4 s otherwise; no `worker.recycled` for the playing provider during a session |
| 5 | An automatic backup succeeds (Settings ▸ Backups); the source editor's Remove and Clean Up work; profiles keep their locks across a keychain lock/unlock |
| 6 | Relaunch: Home and cached posters appear with no visible reload; a library title's info page shows at once |

Targets (record before and after in this document):

| Metric | Target |
|---|---|
| First frame (`player.first_frame`) | 2–4 s typical |
| Episode change (preloaded) | Under 1 s |
| Relaunch to a filled Home | Under 1 s from disk |

### Final Mac checklist (fix session)

The CI client job builds the app and runs the XCTests on macOS, so every
"needs Mac" fix above has had its unit tests run there. What CI can't show
is below: one pass, in this order, with results recorded here.

1. **Build and smoke test:** `make build` and `make test`; search, open
   and play on 2–3 extensions you use; no `worker.killed`,
   `worker.crashed` or `daemon.recovery` in `daemon-stdout.log`.
2. **Links (LIB-01 to LIB-06):** titles on MixDrop, Mp4Upload and
   StreamWish-family hosts list links again.
3. **Playback:**
   - PLAY-01: a 4K stream on a throttled link (Network Link Conditioner)
     buffers but stays on its source unless starved for 30 s.
   - PLAY-02: a stream that breaks off mid-file reconnects at its
     position, with the notice "The stream stopped early — reconnecting."
   - PLAY-03: Retry after a long pause gets fresh links
     (`player.links_refreshed` in `client.log`).
   - PLAY-06: a link with `[ ]` or spaces in its name plays.
   - PLAY-08: `player.first_frame` for a few titles, 2–4 s typical; when a
     better link arrives within 3 s, `player.start_switched` and no visible
     error.
   - PLAY-11: close the player while a slow stream is still opening: the
     window closes at once.
   - OBS-01: a mirror that fails (one that answers 403, say) logs
     `player.mirror_failed` with a reason such as `loading_failed/http_403`
     and no URL; Diagnostics ▸ Export Logs contains it.
4. **Episodes (PLAY-04, PLAY-05, ENG-02):** episode end → next episode's
   first frame under 1 s when preloaded, under 4 s otherwise;
   `worker.pinned` while playing and `worker.unpinned` after closing; no
   `worker.recycled` for the playing provider.
5. **Network (ENG-04, ENG-05, ENG-13):** the DNS picker shows "AdGuard
   (may block streaming sites)" and the new footer; a provider whose site
   no longer resolves reports that its address couldn't be found and is
   left alone by background checks; after a TLS failure, a diagnostics
   export shows its `cause` (§7).
6. **Data (DATA-01 to DATA-05):** an automatic backup succeeds (Settings ▸
   Backups) with a deleted download in history; a legacy backup restores
   without merging two providers' titles; locked profiles stay locked
   while the keychain is locked and keep their own flags once it unlocks;
   the source editor's Remove and Clean Up apply at once, even after
   Cancel; titles without a source
   are listed in one place, and Search Other Providers and Remove work.
7. **Lifecycle (APP-01, APP-02):** with the engine stopped by
   `kill -STOP <engine pid>`, ⌘Q quits; with a healthy engine after a
   failed connection, the app becomes usable again without a relaunch
   (`engine.reverify` in `client.log`).
8. **Speed and storage (PERF-01 to PERF-05):** relaunch: Home and its
   posters appear with no visible reload, under 1 s; a library title's
   info page shows at once; at width 640 every Settings tab is reachable,
   and the Storage tab lists each cache with its size, limit and Clear.
9. **Reproduce first (APP-03, APP-04, PLAY-10):** follow the steps in
   their sections, and record what happens before changing anything.
10. **Release decisions (§7):** GH-16 reply, ENG-13 step 2, GH-17 and the
    Dependabot pull requests stay with the maintainer.

### Results: Mac session, 10–11 December 2026

The maintainer's Mac: macOS 27.2.1 (26B131), Xcode 27.2, vendor Temurin
17.0.21+9. The branch build ran on the maintainer's own library (backed up
first) and played real episodes; items that would change that data were
checked by their tests instead and are marked so.

1. **Build and smoke test:** `make build` passes (165 MB, 0 compiler
   warnings, native closure verified, self-test ok). Library 565 and engine
   530 tests pass (2 live-sync tests skipped as designed); `make
   test-client-full`: 781 unit tests, 0 failures, 0 skipped, after PROC-07.
   The 11 UI tests fail on this Mac when the desktop is in use ("app window
   did not appear" from the second launch on; the app itself opens its
   windows): not verified here, run once with the Mac idle. CI runs only
   the unit tests. In about 1 h 20 min of real playback and browsing:
   no `worker.killed`, `worker.crashed` or `daemon.recovery`; 16
   extensions restored, 0 failed. Found and fixed on the way: ENG-15,
   ENG-16, PERF-06, PERF-07, PLAY-12, PROC-07, APP-03.
2. **Links (LIB-01 to LIB-06):** not checked by host: the extensions in use
   didn't offer those hosts during the session. Covered by their tests.
3. **Playback:**
   - PLAY-01: not done (Network Link Conditioner is not installed; it comes
     with Xcode's Additional Tools, which needs the maintainer).
   - PLAY-02, PLAY-06: covered by the gated player tests, which run in the
     full client run and pass (`PlayerEngineLiveTests`, local fixtures).
   - PLAY-03: `player.links_refreshed reason=all_failed outcome=ok` in
     real use: fresh links after every mirror failed.
   - PLAY-08: `player.start_switched` once (1,054 ms). First frames on cold
     starts were 8.4, 14.1, 21.6, 10.9, 26.9 and 8.8 s, against a 2–4 s
     target; 1.1.1's last ten were 0.1–56 s. No mirror failures or
     challenges were logged during the 26.9 s start: the time is link
     resolution and stream opening, which the log does not split. Target
     not met; needs per-stage timing to say where.
   - PLAY-11: closing a player before its first frame closed the window at
     once; no first frame afterwards, no `worker.killed`, app idle (1 % CPU).
   - OBS-01: `player.mirror_failed reason=loading_failed`, no URL, in real
     use.
4. **Episodes:** preloaded episode changes took 184 and 165 ms
   (`player.preload_used`); `worker.pinned` while playing and
   `worker.unpinned` on close; no `worker.recycled` all session.
5. **Network:** the DNS picker lists "AdGuard (may block streaming
   sites)" and "Quad9 (may block streaming sites)", with the new footer.
   ENG-05's back-off and a TLS failure's `cause` did not occur in the
   session: covered by tests.
6. **Data:** DATA-01: `backup.auto_written items=546 reason=daily` on the
   first launch (28 `backup.auto_failed` in 1.1.1 before), and
   `store.download_orphans_removed count=7` (unwatched progress rows of
   downloads whose titles were already gone). The 1.1.1 store migrated
   with no loss (titles 702, downloads 156, pages 1, entries 11, title
   preferences 41 before and after; integrity ok). DATA-05: the source
   editor shows last use, per-row Remove and Clean Up, and says removal
   applies at once; the actions were not run on the maintainer's list.
   DATA-04: no title on this library lacks a source among the installed
   extensions, so the list had nothing to show. DATA-02 and DATA-03 were
   not run: they need a legacy backup restored over real data, or the
   login keychain locked (the maintainer's password). Covered by tests.
7. **Lifecycle:** APP-01: with the engine stopped by `kill -STOP`, ⌘Q quit
   within 1 s and the engine was gone. APP-02: a 25 s engine pause gave two
   `daemon.health_slow` (5.0 and 3.7 s) and no failure, so the
   `engine.reverify` path was not reached; covered by tests.
8. **Speed and storage:** PERF-02: after a relaunch the window was on Home
   within 0.8 s and fully drawn at the first capture, with no visible
   reload (Discover is off on this Mac, so only library rows). PERF-03: a
   title opened before showed at once after a relaunch, "Saved 27 seconds
   ago. Updating…"; a first visit took about 30 s (cold worker). PERF-05:
   Settings opens at 640 wide with all ten tabs; Storage lists Artwork
   (243.5 MB of 1 GB), Saved pages and the extension HTTP cache, each with
   size, limit and Clear. Idle afterwards: app and engine about 100 MB,
   0–0.4 % CPU, no workers.
9. **Reproduce first:** APP-03 reproduced and fixed (see its section).
   APP-04 did not reproduce: with every window closed, after closing
   Settings and the library window, and with the window minimised, a
   reopen brought back exactly one library window. PLAY-10: no
   `relay.manifest_refused`, `relay.upstream_failed` or `relay.refused` in
   three days of the maintainer's logs; which links went through the relay
   is not logged, so this stays with the maintainer.

---

## Appendix A: diagnostics export summary (9 December 2026)

App 1.1.1, engine 1.2.0, macOS 27.2.1; 13 extensions installed.

**Engine log** (13 Nov – 9 Dec, 82 launches):

| Event | Count | Note |
|---|---|---|
| `worker.started` | 989 | |
| `worker.idle_stop` | 509 | |
| `worker.evicted` | 375 | |
| `worker.cap_exceeded` | 81 | up to 11 reservations |
| `worker.recycled` | 49 | all 256–357 MB |
| `worker.killed` / `worker.crashed` | 3 / 3 | all "A call ignored cancellation" |
| `worker.capacity_refused` | 1 | |
| `provider.operation_failed` | 158 | breakdown below |
| `network.doh_fallback` | 104 | 56 NXDOMAIN and 22 SERVFAIL for Extension B's domain; 22 for Extension A's API hosts |
| `worker.egress_refused` (unresolved) | 74 | |
| `solve.parked` | 153 | |

`provider.operation_failed` by cause:

| Cause | Count |
|---|---|
| `details/provider_no_data` | 68, all Extension B (dead domain) |
| `details/tls_failure` | 45 |
| `search/tls_failure` | 11 |
| `details/worker_terminated` | 10 |
| `details/provider_failure` | 8 |
| `details/network_timeout` | 6 |
| `search/provider_failure` | 6 |
| Other | 4 |

DNS setting by launch: Cloudflare 52, AdGuard 29, System 1.

**App log** (8 – 9 Dec):

| Event | Detail |
|---|---|
| `backup.auto_failed` | 5×: "Invalid local download in portable backup" |
| `library.identity_unresolved` | count 214, at each launch |
| `player.first_frame` (ms) | 10,606 · 5,176 · 15,345 · 4,505 · 5,915 · 12,935 |

**Engine errors log:** `jdk.incubator.foreign` warning and SLF4J
"no providers" at each launch. Exit status 143 on a normal quit.

## Appendix B: ID cross-reference

| Earlier ID | Master ID |
|---|---|
| P1 | PLAY-01 |
| P2 | PLAY-04 |
| P3 | PLAY-05, ENG-01, ENG-07 |
| P4 | PLAY-02 |
| P5 | PLAY-03 |
| P6 | PLAY-06 |
| P7 | PLAY-07, PLAY-08, PLAY-10, OBS-01 |
| E1 | ENG-02 |
| E2 | ENG-03 |
| E3 | ENG-04, ENG-13 |
| E4 | ENG-05 |
| E5 | ENG-08, ENG-09, ENG-10 |
| A1 | DATA-01 |
| A2 | DATA-04 |
| A3 | DATA-05 |
| A4 | §8 targets |
| C1 | PERF-01 |
| C2 | PERF-02 |
| C3 | PERF-03 |
| C4 | PERF-04 |
| C5 | PERF-05, D3 |
| A-01 | LIB-01 |
| A-02 | LIB-02 |
| A-03 | ENG-06 |
| A-04 | LIB-04 |
| A-05 | DATA-02 |
| A-06 | DATA-03 |
| A-07 | APP-01 |
| A-08 | LIB-03 |
| A-09 | ENG-11 |
| A-10 | LIB-05 |
| A-11 | ENG-12 |
| A-12 | APP-02 |
| A-13 | APP-03 |
| A-14 | PLAY-11 |

## Appendix C: checked and found correct

From the adversarial audit §4; no action needed:

- `FFmpegJob` force-kill.
- Pausing a download during link resolution.
- The `persistProgress` profile guard.
- `ProviderCredentialStore` loop exit.
- Media relay access control, IDs, private-address checks, redirects and
  expiry.
- The `SolveBridge`/`PendingSignal` split.
- The updater's atomic swap.
- `AtomicFiles`.
- The `DownloadService.upsertRecord` failure path.
- Progress-fraction guards.
- Uninstaller path allow-listing.
