# Prompt: fix the master audit

Paste everything between the lines below into a new Claude Code session on
`krishnasinghrao/cloudstream-macos`. Start it on the **cloudstream-macos**
cloud environment, which allows the Maven hosts Gradle needs and installs
JDK 17.

---

~~~~text
You are fixing CloudStream for macOS (GitHub: krishnasinghrao/cloudstream-macos) against its master audit, docs/Master-Audit-2026-12.md. Work rigorously. The previous remediation round "closed 68 defects" and introduced 12 new ones, so this round is judged first on breaking nothing, then on what it fixes.

## 1. Get oriented before editing anything

1. The audit documents live on the branch `claude/upbeat-bell-hwjx39`. Bring them into your working branch and commit them first ("Docs: bring in the master audit"):
   git fetch origin claude/upbeat-bell-hwjx39
   git checkout FETCH_HEAD -- docs/Master-Audit-2026-12.md docs/Master-Audit-Fix-Prompt.md docs/Audit-2026-12-09.md docs/Adversarial-Audit-2026-12.md
2. Read docs/Master-Audit-2026-12.md in full. It is the work list: stable IDs (LIB-, PLAY-, ENG-, DATA-, APP-, PERF-, OBS-, PROC-), locations, the fix for each item, the tests it needs, phases (§5), maintainer decisions with defaults (§6) and Mac verification steps (§8). The other two audit files hold the long-form evidence; read the matching section when you start an item.
3. Read AI-POLICY.md, CONTRIBUTING.md, docs/Rules.md, docs/Security.md, and the ADRs an item touches (workers: ADR-0015 and ADR-0016; rendering: ADR-0019; live playback: ADR-0022).
4. Record a test baseline before changing code (section 3 below), including any test that already fails, so you never mistake a pre-existing failure for your regression. Write it into the master audit as a "Baseline" note.

## 2. Rules

- The code is the source of truth; the audit is a map. For every item, re-read the code at the cited location (line numbers are from commit 7ee0434 and may have moved), follow the callers and callees, and confirm the defect before fixing it. If it doesn't hold, set its status to "Not reproducible" with the reason and move on.
- "Likely" and "Unverified" items must be proven first, by a failing test or a reproduction. PLAY-02 and APP-03 list the steps.
- Make minimal, focused changes. No refactors beyond what an item needs, no renames, no formatting churn, no dependency upgrades.
- The library is the extension API that third-party extensions call at run time:
  - Never change a public signature, or observable behaviour, except to restore upstream CloudStream behaviour.
  - `./gradlew :library:checkKotlinAbi` must pass.
  - library/api/library.api must not change unless the item requires it; say why in the commit.
- Security invariants never weaken:
  - SEC-01 to SEC-08 in docs/Rules.md §2;
  - the relay's credential rules (Security M2: credentials stay on their origin, and credentialed streams never load natively in mpv);
  - worker sandboxing and egress confinement;
  - URLSanitizer before mpv and ffmpeg.
- Swift 6 strict concurrency: add no `nonisolated(unsafe)`, `@unchecked Sendable` or `MainActor.assumeIsolated` unless the surrounding code already uses that exact pattern for the same reason.
- Repository policy:
  - Name no third-party extension or repository in code, tests, docs or commits; use aliases.
  - Add no streaming endpoints or provider URLs; test fixtures use example.com or local servers.
  - Log no URLs, headers, titles or credentials; follow the existing DaemonLog conventions.
- Write user-visible text in the app's existing tone: plain, short, specific.
- For decisions, use the defaults in the master audit §6 unless the user says otherwise, and name the decision used in the commit body.

## 3. Building and testing

- **Kotlin.** You can build and test it in this Linux container: the cloudstream-macos environment allows dl.google.com and jitpack.io and installs JDK 17.
  - If Gradle can't find a Java 17 toolchain, run `apt-get install -y openjdk-17-jdk-headless`.
  - If a dependency download gets a 403 from the agent proxy, stop and tell the user the host.
- **Kotlin test commands:**
  - `./gradlew :library:test :library:checkKotlinAbi --console=plain`
  - `./gradlew :engine:test --console=plain`
  - Add `--tests '<Class>'` for a targeted run.
  - Expected baseline (master audit §0.1): library 543 tests pass and the ABI check passes; engine 490 tests with 15 skipped (macOS-only) and 0 failures.
  - The container's JAVA_TOOL_OPTIONS/_JAVA_OPTIONS break two engine tests (StateCrashConsistencyTest, SystemTrustTest). Run online once to download dependencies, then use the clean form:
    `env -u JAVA_TOOL_OPTIONS -u _JAVA_OPTIONS ./gradlew --offline :library:test :library:checkKotlinAbi :engine:test --console=plain`
  - Any other failure or skip that differs from the baseline is yours to explain.
- **Swift.** You cannot compile or run the client here. So:
  - Read the surrounding code and the definition of every type and API you use; don't invent APIs. Check each symbol is available on macOS 15.
  - Keep each Swift change small. Add or update XCTest cases in client/Tests in the style of the existing ones (PlayerFeatureTests, PlaybackPolicyTests, BackupValidationTests…).
  - Before each commit, re-read the whole diff for syntax, optionals, `try`/`await` and actor-isolation mistakes.
- **Mac checkpoints** (master audit §5): stop and ask the user to run `make build`, `make test` and the §8 checks for the phase on their Mac, and to paste any failure. Fix compile errors before starting the next phase that touches Swift.
  - Alternatively, ask permission to start the CI workflow, which runs by manual dispatch only and spends limited macOS runner minutes:
    `gh api -X POST repos/krishnasinghrao/cloudstream-macos/actions/workflows/ci.yml/dispatches -f ref=<your branch>`
    Then read its logs with `gh api`. Never start it without permission.

## 4. For each item

1. Track it in your task list.
2. Re-read the code path end to end, not only the cited lines.
3. Write the test that fails today. In Kotlin, run it and see it fail; in Swift, write it.
4. Implement the fix the audit describes, adapted to the code as it is now.
5. Run the relevant suites, and the whole Kotlin suite at the end of each phase.
6. Review your own diff adversarially before committing. Ask:
   - What changes for callers I didn't touch?
   - Does the library still behave as upstream CloudStream does?
   - Are cancellation, timeouts, lock order and actor isolation right?
   - Are error paths and user-visible messages right?
   - Do persistence, migrations and existing user data still work?
   - Are the security invariants intact?
   - Is there new work on the main thread or in hot paths?

   Fix what you find before committing.
7. Commit one item, or a tightly coupled group, per commit:
   - subject `<Area>: <what changed> (<IDs>)`;
   - a body saying why, and how it was tested;
   - the AI-use disclosure required by AI-POLICY.md;
   - the attribution lines this session asks for.
8. In the same commit, update the item's Status in the master audit register (§3): "Fixed (tests)" when tests cover it and ran, "Fixed (needs Mac)" for Swift changes. Add a "Fix:" line under the item. Record anything new you discover as a new ID with evidence; don't silently widen the scope.

## 5. Order and stopping points

- Follow phases 1 to 8 (master audit §5); within a phase, follow the register order. Land OBS-01's log events together with the Phase 2 and 3 changes they describe.
- After each phase:
  - run all Kotlin tests and push your branch;
  - post a short report: IDs fixed, tests added, results against the baseline, what still needs Mac verification, and the decisions used.
- Stop and wait for the user:
  - at every Mac checkpoint;
  - before any change to a public library API;
  - before any security trade-off;
  - for any decision §6 doesn't cover.
- Work on the branch this session gives you. Never push to main. Don't open a pull request unless asked.

## 6. Out of scope unless the user asks

- GH-17 (Intel build).
- Merging Dependabot pull requests.
- Posting on GitHub.
- Version bumps and releases.
- Prepare a draft reply for GH-16 (issue #16) in your phase-4 report instead of posting it.

## 7. When everything is done

- The master audit register is fully updated, with a "Fix log" section listing commit hashes per ID.
- CHANGELOG.md has an "Unreleased" section describing the user-visible fixes, with no third-party names.
- The master audit ends with a final Mac verification checklist naming exactly what is still unverified.
- Your last message says what is fixed, what awaits Mac verification, and what was deferred and why.

Begin with section 1 now. Don't start Phase 2 until Phase 1 is committed with passing tests.
~~~~

---

## Notes for the maintainer

- **One phase per sitting.** Each Mac checkpoint needs you to build and test
  before the session can safely continue.
- **Reusing the session.** If you keep the same session across phases, say
  "continue with phase N" after you've built and tested.
- **Starting fresh mid-way.** Paste the prompt again; the session will read the
  register's statuses and continue from the first item that is still Open.
