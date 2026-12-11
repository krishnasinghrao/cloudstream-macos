# Release readiness, 11 December 2026

The result of the Mac session in [Mac-Session-Handoff.md](Mac-Session-Handoff.md):
the December audit's fixes checked on the maintainer's Mac and library, the
production-readiness review, and what is left. Branch
`claude/zen-rubin-ghtt6v`; the numbers below are from builds of this branch.

**Recommendation: no-go for a tagged release yet, go once the four
blockers below that remain open are closed.** No defect found here blocks the code: every
suite passes, and each problem found this session was reproduced, fixed and
tested. The blockers are checks and decisions that need the maintainer.

## Blockers (maintainer)

1. **CI on this branch (done).** Green on `58bea14` (run 48732903644:
   engine, client and live-repository jobs pass; packaging not requested).
   The first runs failed on three timing-sensitive tests, fixed as ENG-17,
   PROC-08 and PROC-09 below.
2. **Commit authorship (done).** 64 of the branch's commits from before
   this session were authored "Claude" with `Co-Authored-By` trailers. At
   the maintainer's request the branch was rewritten to the anonymous author
   without trailers (trees unchanged) and force-pushed; the commit hashes
   in the audit's fix log were updated to match.
3. **First frame on cold starts (PLAY-08).** 8.4–26.9 s this session
   against a 2–4 s target (1.1.1: 0.1–56 s). Preloaded episode changes take
   under 0.2 s. Decide whether this blocks the release; finding where the
   time goes needs per-stage timing (links resolved, stream opened), which
   the log does not record today.
4. **The DMG is at its budget.** 94.8 MB against the 95 MB limit in
   `Rules.md` §3. The next dependency bump will cross it: either raise the
   budget deliberately or find the bytes before tagging.

## Verified on the Mac (with numbers)

Full detail is in `Master-Audit-2026-12.md` §8, "Results: Mac session".

| Area | Result |
|---|---|
| Build | `make build` ok: 165 MB app (budget 180), 0 compiler warnings, native closure verified, self-test ok. A fresh checkout builds the same way. |
| Tests | Library 565 and engine 532 pass (2 live-sync tests skipped by design); client 781 unit tests, 0 failures, 0 skipped; script tests ok. Thread Sanitizer over the 781 client unit tests: no data races reported; the one failure is the 4K performance test, which can't reach its frame rate under instrumentation (it passes in the normal run). |
| Real use | About 1 h 20 min of playback and browsing on the maintainer's library: no `worker.killed`, `worker.crashed` or `daemon.recovery`; 16 extensions restored, 0 failed. |
| Episodes | Preloaded episode change 165 and 184 ms; worker pinned while playing, unpinned on close, never recycled (PLAY-04, PLAY-05, ENG-02). |
| Data | First automatic backup on the new build succeeded (546 items) after 28 failures in 1.1.1 (DATA-01); the 1.1.1 store migrated with no loss (titles 702, downloads 156, title preferences 41 before and after; integrity ok). |
| Speed | Relaunch: on Home within 0.8 s, posters drawn at once (PERF-02); a saved info page shows at once after a relaunch (PERF-03); Storage page at 640 wide (PERF-05). |
| Idle | App and engine about 100 MB together, 0–0.4 % CPU, no workers (budgets 160 MB, 0.5 %). |
| Lifecycle | ⌘Q with the engine stopped by `kill -STOP` quits in 1 s (APP-01); a reopen with no windows brings back one library window (APP-04 not reproduced). |
| Security | Engine listens on 127.0.0.1 only; every route but `/health` answers 401 without the token; the token goes over stdin, not argv; no telemetry; the branch's security review found nothing; 0 untriaged advisories (11 mitigated by isolation, 5 not applicable). |
| Logs | No URLs, `Bearer`, `Cookie` or titles in the client or engine logs; Export Logs redacts. |
| Package | `make package` (development): DMG 94.8 MB, checksum valid, ad hoc signature verifies; Gatekeeper refuses it, as expected without notarization. |

## Fixed this session

Each has a failing test before the fix and passes after; see its section in
the audit.

| Item | Commit | What |
|---|---|---|
| ENG-15 | `bd8391a` | A worker hanging up mid-handshake no longer throws an uncaught exception in the egress proxy |
| PERF-06 | `e1a904b` | Posters count their own pixels against the memory budget (Retina counted four times over) |
| PLAY-12 | `375b3d1` | Split-audio track names keep commas and semicolons |
| PERF-07 | `5cc18b2` | The Discover provider's worker starts at launch only when Home shows Discover |
| ENG-16 | `d4ff455` | A challenge the app gives up on ends its request at once instead of holding it 90 s and retrying it twice |
| PROC-07 | `08df9ed` | The full client run gives engine tests the build's own JDK |
| APP-03 | `8bceeee` | A deep link runs in the open window instead of opening an empty one |
| ENG-17 | `bc1d29a` | A worker's last stderr lines are kept when it exits (found by CI) |
| PROC-08 | `d98779b` | The subtitle download test waits for subtitles saved after the video (found by CI) |
| PROC-09 | `2b8e0f7` | The ENG-15 proxy test waits for the proxy's only slot before its second handshake (found by CI) |

Also: the changelog's Unreleased section, CONTRIBUTING's setup problems,
the U4 trace (no steady background cost during playback), and the §8
results.

## Built after the session (Next-Work section 3)

The plan in [Next-Work-2026-12-11.md](Next-Work-2026-12-11.md) was built the
same day: 21 items (PLAY-13 to PLAY-23, ENG-18, ENG-19, PERF-08 to PERF-13),
one commit each, all suites passing (client 833, engine 534, library 565,
scripts 46; library ABI unchanged). It measures each start, cuts the time
spent on challenges and searches, recovers from silent or expired
mirrors, fixes a GPU texture-cache crash found by the suite, says what a
wait is for, and learns which sources work for each show. First frame
before: median 15.3 s over 35 cold starts (p75 20.4 s). After: to be
taken from a few days' use, now that each start is logged. See section 6
of that file for the list, the M0 catalog numbers and what is left.

## Not verified here, with the reason

| Item | Why | Covered by |
|---|---|---|
| UI tests (11) | Fail on this Mac from the second launch on while the desktop is in use; the app itself opens its windows. CI runs only unit tests. | Run once with the Mac idle |
| PLAY-01 | Network Link Conditioner is not installed (Xcode Additional Tools: system software) | Unit tests |
| PLAY-02, PLAY-06 | Need a breaking stream or an odd link name from a real extension | Gated player tests, which pass in the full run |
| LIB-01 to LIB-06 | The extensions in use didn't offer those hosts | Library tests |
| DATA-02, DATA-03 | Restoring a legacy backup over real data; locking the login keychain needs the maintainer's password | Unit tests |
| DATA-04, DATA-05 actions | Would change the maintainer's library and source list; no title lacked a source | Unit tests; the screens were checked |
| APP-02 recovery | A 25 s engine pause produced slow health checks, not a failed connection | Unit tests |
| ENG-05 back-off, TLS cause | Did not occur in the session | Engine tests |
| 4K playback CPU, Energy Log, Instruments leaks over 20 player opens | Need a 4K HEVC stream and a long dedicated run | — |
| VoiceOver and keyboard pass (`qa-ui-checklist.md`) | Needs a person at the Mac | Accessibility audits in the UI tests |

## Remaining work (owner and reason)

| Item | Owner | Reason |
|---|---|---|
| ENG-16 clear rate | Maintainer | 120 of 122 challenge attempts timed out (8–10 December), against 119 of 123 cleared in October. The fix stops the waste; why clearance now fails needs a look at `solve.finished` outcomes on this build. |
| PLAY-08 timing | Maintainer | Timing added and the plan built (above); after numbers need a few days' use. |
| PLAY-10 cookie relay | Maintainer | No relay failures in three days of logs, but which links went through the relay isn't logged. Confirm playback and seeking on 2–3 extensions whose links carry cookies. |
| Live channels (Remaining-Work §7) | Maintainer | An hour per channel on real providers. |
| Delete CloudStream, one real run | Maintainer | Deletes the app and its data: a spare account only. |
| Portable build on another Mac (§3) | Maintainer | Needs the other Mac. |
| RT-11, RT-15, RT-02/03/05/09/10 | Deferred | Only when an extension needs them (as the plan says). |
| M0 catalog baseline | Done | 32 repositories, 765 extensions: 537 install, 195 fail to load, 15 untrusted, 14 blocked, 2 unsupported; 219 searches answer, 113 link requests return links. W3 waits on the missing Android UI classes. |
| M4 W3, M5 X1 | Deferred | W3 waits for the M0 numbers below; X1 is deferred by its ADR. |
| Notarization, tag, release | Maintainer | Developer ID and the decision to ship. The app is versioned 1.2.0 (`7b7b8d5`), so a `v1.2.0` tag passes CI's version check. |
| GH-16 reply, GH-17, ENG-13 step 2, Dependabot PRs | Maintainer | Left to the maintainer by the audit. |
| App entitlements | Maintainer | The app process has `allow-jit` and `allow-unsigned-executable-memory`; nothing in the app process appears to need them (the JVM has its own). Removing them is a hardening step that needs a test on a notarized build. |
| Hostnames in logs | Done | Decided: logs drop them. No engine or app log line names a website, and Export Logs cleans older lines (`ce0f90a`, `7383383`). |

## Environment notes for this Mac

- The shell profile sets `JAVA_HOME` to a Homebrew JDK that is no longer
  installed, which stops `make build`; CONTRIBUTING now explains the fix.
- `xcode-select` points to the Command Line Tools; builds here used
  `DEVELOPER_DIR`.
- A plain `open cloudstreamapp://…` goes to the copy in `/Applications`
  (1.1.1), not a build under test.

## Data safety

Before anything ran, the maintainer's data was backed up to
`~/CloudStream-Backups/2026-12-10-pre-handoff` (application support, the
library store with a consistent SQLite copy, `~/.cloudstream-macos`,
preferences and logs; Keychain items not included). The session played and
browsed on the real library; nothing was deleted from it beyond the DATA-01
cleanup of 7 orphan progress rows. The Time Profiler trace and the catalog
report are in `~/CloudStream-Backups`.
