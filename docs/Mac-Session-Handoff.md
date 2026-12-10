# Handoff: finish on the Mac (local session)

You are continuing work on CloudStream for macOS in a local session on the
maintainer's Mac, with this repository checked out and the real app,
Xcode, the engine and the maintainer's installed extensions at hand. A cloud
session fixed every audit item it could prove without a Mac. Your job is to
verify those fixes on a real machine, fix what fails, and take the app
to a releasable state: clean, safe, reviewed, tested, and documented.

Work end to end without stopping for routine questions. Stop only where the
"Ask first" list below says to.

## 0. Start here

1. `git fetch origin && git checkout claude/zen-rubin-ghtt6v && git pull`.
   This branch carries the 2026-12 fix round (about 60 commits on top of
   `main`). Develop on it or on a branch made from it. Never push to `main`.
2. Read these files in this order:
   - `docs/Rules.md`: the invariants (SEC-01 to SEC-08) and the budgets.
   - `docs/Master-Audit-2026-12.md`: the register (§2), the fix log (§3),
     every item's "Fix:" note, the §6 decisions (D1 to D10), §7, and §8,
     the Mac checklist.
   - `docs/Master-Audit-Fix-Prompt.md`: the working rules. They all still
     apply.
   - `docs/Remaining-Work.md`: the older open list.
   - `CONTRIBUTING.md` and `Makefile`.
3. Back up the maintainer's data before running anything that writes to
   it: copy `~/Library/Application Support/CloudStreamMac` (and its
   containers, if any) and `~/.cloudstream-macos` to a dated folder
   outside the repository. Say where you put the copy. Test destructive
   flows on that copy or on a scratch profile, never on the only copy.
4. Record a baseline before changing anything:
   - Run `make build` and `make test`.
   - Note the versions of macOS, Xcode and the JDK.
   - Collect the last `player.first_frame` values from `client.log`.
   - Collect the event counts from `daemon-stdout.log`, as in Appendix A
     of the audit.

## 1. Rules (unchanged from the fix round)

- **Breaking nothing comes first.** The round before last "closed 68
  defects" and added 12 new ones. Every change needs a test that fails
  before it and passes after it, and the full suites must pass.
- **The code is the source of truth; the audit is a map.** Reproduce a
  defect before you fix it. If you can't, mark it "Not reproducible" with
  what you tried.
- **Make minimal, focused changes.** Don't refactor beyond what the item
  needs. Don't rename things, churn formatting, or upgrade dependencies
  unasked.
- **`library/` is the extension API.** Don't change public signatures or
  observable behaviour, except to restore upstream CloudStream behaviour.
  `./gradlew :library:checkKotlinAbi` must pass.
- **Security never weakens:**
  - SEC-01 to SEC-08 in `docs/Rules.md`.
  - The relay's credential rules: credentials stay on their origin, and
    credentialed streams never load natively in mpv.
  - Worker sandboxing and egress confinement.
  - URLSanitizer before mpv and ffmpeg.
- **Swift 6 strict concurrency:** add no `nonisolated(unsafe)`,
  `@unchecked Sendable` or `MainActor.assumeIsolated`, unless the
  surrounding code already uses that exact pattern for the same reason.
- **Privacy:**
  - Name no third-party extension or repository in code, tests, docs or
    commits; use aliases (Extension A, B, …).
  - Add no streaming endpoints or provider URLs. Test fixtures use
    example.com or local servers.
  - Log no URLs, headers, titles or credentials. Follow the DaemonLog
    conventions.
- **User-visible text:** plain, short and specific.
- **Xcode project:** new Swift files must be added to the Xcode project
  (the pbxproj lists files explicitly). `UserPreferences.swift` must not
  reference UI types: the backup core suite compiles it on its own.
- **Commits:**
  - One commit per item. Subject: `<Area>: <what changed> (<IDs>)`.
  - The body says why and how it was tested, then the line "AI use:
    written with Claude Code.", then the attribution lines the session
    gives you.
  - In the same commit, update the register status and the item's "Fix:"
    note, and add the commit to the fix log.

## 2. The work, in order

### Phase A: verify the fix round on the Mac (§8, "Final Mac checklist")

Go through checklist items 1 to 9 in order. For each one:
- record the result in §8, with the date and numbers where it asks for
  them;
- if it passes, change the register status from "Fixed (needs Mac)" to
  "Fixed (verified)";
- if it fails, reproduce it, write a failing test, fix it, rerun the
  item, and commit.

The 24 items to verify:
- **Fixed (needs Mac):** APP-01, APP-02, DATA-01 to DATA-05, OBS-01,
  PERF-01, PERF-02, PERF-03, PERF-05, PLAY-01 to PLAY-05, PLAY-08,
  PLAY-11, PROC-04, PROC-05.
- **Partly needs Mac:** ENG-02 (client pin), ENG-04 (picker text) and
  ENG-05 (back-off).

Use the tools the checklist names: Network Link Conditioner for PLAY-01,
`kill -STOP` for APP-01, and a keychain lock for DATA-03. For the playback
items, drive the real app. For PLAY-06 and OBS-01, use local fixture
servers (a 403 mirror, a file whose name has `[ ]`).

Reproduce first, change nothing until you have:
- **APP-03 and APP-04:** "Awaits Mac reproduction". Follow the steps in
  their sections. Fix them only if they reproduce.
- **PLAY-10:** "Awaits maintainer (Mac)". Collect what its section asks
  for, then ask the maintainer.

Measure the §8 targets before and after:
- first frame, 2–4 s typical;
- episode change when preloaded, under 1 s;
- relaunch to a filled Home, under 1 s.

### Phase B: the open items in `docs/Remaining-Work.md`

For each unticked item, decide one of three:
- do it now (anything a Mac session can finish);
- it needs the maintainer (list it);
- defer it, with a reason.

In particular:
- §7: acceptance for live channels on real providers, and links that
  carry cookies through the relay.
- §8: RT-11, page-resolved links.
- §10: M0 baseline (`python3 scripts/catalog_compat_run.py --wiki` after
  `make build`), and the M6 U4 Instruments trace.

"Delete CloudStream: one real run" deletes the maintainer's data. Do it
only on a scratch user account or after the backup in step 0, and only
after asking.

### Phase C: production-readiness review

Review the entire app, not only the diff, and fix what you find under the
same rules. Report each area as passed, fixed (with commits), or open
(with the reason):

1. **Build hygiene:**
   - `make build`, `make test` and `make test-client-full` (no skips)
     pass from a clean checkout after `make clean`.
   - No compiler warnings in our own code.
   - No `TODO`/`FIXME` left without an owner.
   - `git status` is clean after a build. Generated files are ignored.
2. **Security:**
   - Check every SEC invariant against the code and the running app:
     - `lsof -i` shows the daemon on 127.0.0.1 only;
     - requests without a token are refused;
     - the token is never written to disk;
     - no telemetry;
     - URLs are sanitized before mpv and ffmpeg;
     - the worker sandbox and egress rules hold;
     - plugin checksums are verified.
   - Run the repository's security review on the branch.
   - Check the entitlements and hardened runtime with `codesign -d
     --entitlements - --verbose=4` on the built app.
   - Check `engine/advisory-triage.json` against current advisories.
3. **Data safety:**
   - Backup and restore round-trip.
   - Migrations from the last released version's data, using a copy.
   - No data loss on a forced quit during playback, download or backup.
4. **Performance:**
   - The budgets in `docs/Rules.md` §3: idle CPU, memory and worker
     count during a 30-minute session.
   - Check for leaks with Instruments (Leaks, Allocations) across opening
     and closing the player 20 times.
5. **Concurrency and stability:** run the client tests with the Thread
   Sanitizer once. Watch for main-thread hangs over 250 ms (hang
   reporting in Instruments) during search, Home and opening the player.
6. **UI and accessibility:**
   - Go through `docs/qa-ui-checklist.md`.
   - VoiceOver labels on every control.
   - Keyboard reachability.
   - Light and dark appearance.
   - Window widths down to 640.
   - Error states show a reason and a Retry.
7. **Logs and diagnostics:**
   - Diagnostics ▸ Export Logs contains no URLs, titles, headers or
     credentials. Grep the export for `http`, `Bearer`, `Cookie` and
     known title strings.
   - Explain or fix the launch warnings (`jdk.incubator.foreign`, SLF4J
     "no providers") and the exit status 143 on a normal quit.
8. **Packaging:**
   - `make package` builds the DMG.
   - The app launches from a quarantined copy.
   - The closure check passes.
   - Notarization needs the maintainer's credentials (see "Ask first").
9. **Documentation:** README, CONTRIBUTING, CHANGELOG ("Unreleased"
   lists every user-visible change), and help pages that match the app.
   Mark superseded plans as superseded.

### Phase D: release readiness report

Write `docs/Release-Readiness-<date>.md`:
- What was verified, with numbers.
- What was fixed, with commits.
- What remains, each with an owner and a reason.
- A go or no-go recommendation.

Keep it short. Then push the branch and run CI.

## 3. How to work fast and safely

- **Test commands:**
  - Kotlin: `./gradlew :library:test :library:checkKotlinAbi :engine:test
    --console=plain`.
  - Swift: `make test-client`, then `make test-client-full` at the end of
    each phase.
  - The full `make test` before every push.
- **Logs and data:**
  - Logs are in `~/Library/Logs/CloudStreamMac/` (`client.log`,
    `daemon-stdout.log`, and the errors log).
  - After every app session, check for `worker.killed`, `worker.crashed`
    and `daemon.recovery`.
- **Push and CI:**
  - Push after each phase.
  - The CI workflow (`.github/workflows/ci.yml`, workflow_dispatch) may be
    run on your branch at every checkpoint without asking:
    `gh api -X POST repos/krishnasinghrao/cloudstream-macos/actions/workflows/ci.yml/dispatches -f ref=<branch>`.
    Check that the run's head SHA is your latest commit; a dispatch right
    after a push can pick up the previous one.
  - If CI fails, fix the problem and run it again.
- **Progress:** keep a task list. Give a short progress note at the end of
  each phase: done, failed, next.
- **Driving the app:** use the built app in `dist/CloudStream.app`, not
  only the tests. Screenshots and screen control are fine for UI checks.

## 4. Ask first (stop and ask the maintainer)

- Merging into `main`, opening a pull request, tagging, bumping versions,
  or publishing a release.
- Notarization or signing with the maintainer's Developer ID, and anything
  that needs their passwords or keychain approval.
- Anything that deletes or overwrites their real data, library, profiles
  or downloads, including the real "Delete CloudStream" run.
- Installing system software, such as Temurin or Xcode components.
  Changing system settings beyond Network Link Conditioner for a test.
- Posting on GitHub: issue replies (the GH-16 draft), comments, and
  merging Dependabot pull requests.
- Decisions the audit leaves to the maintainer:
  - GH-17;
  - ENG-13 step 2;
  - PLAY-10;
  - any change to `library/` behaviour that differs from upstream.

## 5. Already decided (don't reopen)

- **LIB-01:** `getPacked` stays as upstream for packers split across
  lines.
- **DATA-05:** Remove and Clean Up in the source editor apply at once;
  Cancel does not undo them.
- **D1 to D10:** the defaults in audit §6.
