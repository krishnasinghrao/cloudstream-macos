# Adversarial QA Audit: December 2026

**Scope:** whole repository: Swift client (`client/`), Kotlin engine daemon (`engine/`), extension library (`library/`).
**Baseline:** `7ee0434` (release 1.1.1), which includes the remediation commit `f12d5a7` ("resolve 68 audited defects").
**Method:** read-only review. Execution paths were traced across files rather than found by pattern search alone. Nothing in the source was changed.

---

## 1. Headline

I found **14 defects**: 2 high, 6 medium and 6 low.

**12 of the 14 were introduced or left incomplete by the remediation commit `f12d5a7`.** That commit changed about 600 lines of code across 60 files to close the previous audit, and several of its fixes broke working behaviour:

- **Extractors:** two of them break extractors that ship with the app (A-01 and A-02).
- **Locking:** one adds a lock-order inversion while claiming to remove one (A-03).
- **Profiles and backup:** two weaken data-integrity guarantees (A-05 and A-06).
- **Extension API:** two change upstream library behaviour that third-party extensions depend on (A-04 and A-08).

Before trusting the "68 / 68 remediated" sign-off in `00-audit-summary.md`, review the rest of that commit with the same care.

**How each finding was checked:**

- **A-01 and A-02** were confirmed by running the regexes from the source against realistic input. The script is in the appendix.
- **The other findings** come from reading the code and tracing the paths. Their confidence levels are stated with each finding.
- **Client findings** were not run: this review was done in a Linux container, so the macOS app could not be built or launched.

---

## 2. Summary

| ID | Severity | Confidence | Area | Defect | Origin |
|---|---|---|---|---|---|
| A-01 | High | Confirmed | Library | `getPacked` regex cuts every standard packed script short, so unpacking fails | f12d5a7 |
| A-02 | High | Confirmed | Library | JW Player `addMarks` corrupts JSON keys that are already quoted, so sources and subtitles are lost | f12d5a7 |
| A-03 | Medium | High | Engine / Library | Lock-order inversion between extension publish/detach and `getApiFromNameNull` can deadlock | f12d5a7 |
| A-04 | Medium | High | Library | `AesHelper.cryptoAESHandler` encrypt mode changed meaning (extension API break) | f12d5a7 |
| A-05 | Medium | High | Client persistence | Legacy backup merge matches titles by display name and skips the identity-conflict guard | f12d5a7 |
| A-06 | Medium | High | Client security | Keychain "fail closed" state is written to disk and permanently locks every profile | f12d5a7 |
| A-07 | Medium | High | Client lifecycle | Quit or uninstall hangs forever when the engine can't be stopped (CRIT-01 fix incomplete) | Incomplete fix |
| A-08 | Medium | Medium | Library | `safeApiCall` rethrows `TimeoutCancellationException`, so an inner timeout aborts the whole `loadLinks` | f12d5a7 |
| A-09 | Low | High | Engine Android stubs | `Uri` stub drops the scheme and host for strings that contain a line break | f12d5a7 |
| A-10 | Low | High | Library | HLS AES IV is mis-parsed when other attributes follow it; default IV is off by one | Partial fix + upstream |
| A-11 | Low | Medium | Engine | SOCKS egress tunnel cuts off the response when the client half-closes its connection | f12d5a7 |
| A-12 | Low | High | Client | A failed engine connection never re-verifies automatically; 120 s restore deadline | Partly f12d5a7 |
| A-13 | Low | Low | Client UI | New `onOpenURL` guard may drop deep links (needs a check on a real Mac) | f12d5a7 |
| A-14 | Low | Low | Player | Teardown now makes blocking mpv calls on the main thread | f12d5a7 |

---

## 3. Findings

### A-01: `getPacked` cuts every standard packed script short (High, confirmed)

**Location:** `library/src/main/kotlin/com/lagradost/cloudstream3/utils/ExtractorApi.kt:897`

```kotlin
private val packedRegex = Regex("""eval\(function\(p,a,c,k,e,.*?\)\)""")   // was: .*\)\)
```

**Trigger:** the standard packer output (the `eval(function(p,a,c,k,e,d){…})` format) always contains
`e(parseInt(c/a)))` inside its own function body. The lazy `.*?\)\)` stops at that first `))`.

**Evidence:** reproduced; the script is in the appendix.

- Old regex: returns the whole `eval(…{}))` expression.
- New regex: returns `eval(function(p,a,c,k,e,d){e=function(c){return(c<a?'':e(parseInt(c/a))`.

**Impact:** `getAndUnpack()` passes the cut-off text to `JsUnpacker.unpack()`. Its regex needs the `}('…',a,c,'…'.split('|')` tail, so it returns `null`. `getAndUnpack()` then returns the original, still-packed page, and the extractor finds no stream URL.

- **Bundled extractors affected:** Jeniusplay, StreamoUpload, Hxfile, Fastream, VidHidePro, Filesim and StreamWishExtractor.
- **Third-party extensions:** any extension that calls `getPacked` or `getAndUnpack` is affected too.
- **Severity:** this is a widespread, silent "no links" failure.

**Fix:** restore the greedy match, or better, anchor on the packer's tail, e.g.
`eval\(function\(p,a,c,k,e,[rd]?\).*?\.split\('\|'\)[^)]*\)\)`. Add a library test that uses a real packer sample.

---

### A-02: JW Player `addMarks` corrupts JSON keys that are already quoted (High, confirmed)

**Location:** `library/…/extractors/helper/JWPlayerHelper.kt:150-154`

```kotlin
accumulator.replace(Regex("""\b"?$str"?\s*:"""), "\"$str\":")
```

**Trigger:** page JavaScript that already uses JSON-style keys. `sourceRegex` explicitly allows that form (`"?sources"?:`). The `\b` can't match before an opening quote, so the match starts *after* the quote and inserts a second one.

**Evidence (reproduced):**

| Input | Output |
|---|---|
| `[{file:"a.m3u8",label:"HD"}]` | `[{"file":"a.m3u8","label":"HD"}]` (correct) |
| `[{"file":"a.m3u8","label":"HD"}]` | `[{""file":"a.m3u8",""label":"HD"}]` (invalid JSON) |

**Impact:** `tryParseJson` fails.

- **Sources:** these fall back to a bare `.m3u8` regex scan. Quality labels are lost, and non-HLS files are lost entirely.
- **Subtitles:** these have no fallback, so they are always lost.
- **Extractors affected (10):** Up4Stream, LuluStream, Supervideo, Vtbe, Filegram, Jeniusplay, StreamoUpload, Hxfile, Fastream and VidHidePro.

The previous version had a different bug: it also replaced matches inside values, such as URLs that contain `/file/`. The fix should handle both cases.

**Fix:** quote only bare keys, e.g. `(?<=[{,\s])(?<!")\b$str\b(?!")\s*:`. Test four cases: unquoted keys, quoted keys, a URL that contains `file`, and a value that contains `file:`.

---

### A-03: Lock-order inversion between extension publish and provider lookup (Medium, high confidence)

**Locations:**

- `engine/src/main/kotlin/com/lagradost/macos/PluginBridge.kt:259-299`
- `library/src/main/kotlin/com/lagradost/cloudstream3/MainAPI.kt:136-166`

**Lock order:**

| Path | Order |
|---|---|
| `PluginBridge.publish()` / `detach()` | `allProviders.lock` → `extractorApis.lock` → `apisLock` (through `addPluginMapping` / `removePluginMapping`) |
| `APIHolder.getApiFromNameNull()` | `apisLock` → `allProviders.lock` (when the name isn't in `apiMap`) |

**Trigger:** an install, update, uninstall or worker start runs while another thread calls `getApiFromNameNull` for a name that isn't mapped. Callers include `CrossTmdbProvider` and extensions that look up sibling providers. In worker mode this can happen inside a worker, when a coroutine an extension launched during `load()` races the worker's own `publish`.

**Impact:** both threads block forever.

- **Engine host:** the extension lifecycle lock (`ExtensionLifecycle.locked`) never returns.
- **Worker:** startup hangs until the 60 s timeout, and the extension is then counted as crashed.

The remediation (F-library-05) introduced `apisLock` specifically to *remove* an ABBA deadlock.

**Related:** the rollback branch at `PluginBridge.kt:280` writes `APIHolder.apis` and `APIHolder.apiMap` without holding `apisLock` (a data race).

**Fix:**

- In `getApiFromNameNull`, take a snapshot of `allProviders` *before* taking `apisLock`, and never take `allProviders.lock` while holding `apisLock`.
- Do the rollback writes under `apisLock`.
- Document the lock order next to the locks.

---

### A-04: `AesHelper.cryptoAESHandler` encrypt mode changed meaning (Medium, high confidence)

**Location:** `library/…/extractors/helper/AesHelper.kt:32-51`

**Change:** `encrypt = true` is the default.

- **Upstream CloudStream:** encrypt mode parses `data` as `{ct, iv, s}`, derives the key and IV from `pass` and the given salt `s`, encrypts the `ct` field, and returns base64 ciphertext.
- **This build:** it ignores `s` and `iv`, generates a random salt, encrypts the *entire input string* (the JSON itself), and returns a new JSON document.

**Trigger:** any extension compiled against upstream that calls `AesHelper.cryptoAESHandler(data, pass)` or `cryptoAESHandler(data, pass, true)`. A typical use is reproducing a site's CryptoJS request signing.

**Impact:**

- The output format changes from base64 to JSON.
- The output is different on every call (random salt).
- What gets encrypted changes from the `ct` field to the whole document.

Any extension that relies on this function now sends bad tokens. The library is the extension API, so this is a behaviour break even though the binary signature is unchanged.

**Fix:** restore the upstream encrypt branch exactly. If the random-salt "produce CryptoJS JSON" behaviour is wanted, add it as a new function.

**Related, minor:** the decrypt path now uses the JSON's `iv` instead of the derived IV. For CryptoJS-produced JSON they are the same, so this is harmless.

---

### A-05: Legacy backup merge matches titles by display name and skips the identity guard (Medium, high confidence)

**Location:** `client/Sources/Services/LibraryStore.swift:2408-2441`

**Change:**

- A new lookup `existingByProviderAndURL["\(providerName)|\(providerURL)"]` matches backup entries that have no `providerID` against identified titles.
- The conflict guard now passes for every `remote-v2:` row: `guard entry.providerID != nil || item.providerID == nil || item.id.hasPrefix("remote-v2:")`.

**Trigger:** a merge-mode restore of a v1 or legacy backup while two installed extensions share a provider display name, for example two forks of the same extension from different repositories. Their titles can share a URL.

**Impact:**

- **Arbitrary match:** the dictionary keeps whichever title was stored last, so the backup's watch type, note, rating, favourite and episode history (through `importedItemIDs`) are merged into an arbitrary provider's title.
- **Guard bypassed:** the guard that used to refuse "a legacy backup that does not identify the provider owning an existing title" no longer protects any title saved under the current (`remote-v2:`) identity format.
- **Documented rule broken:** `docs/Architecture.md` says unknown legacy owners are resolved *only when exactly one* installed provider ID matches the name, and that conflicts are rejected.

**Fix:**

- Build the name-and-URL index as `[key: [StoredMediaItem]]` and use it only when exactly one title matches.
- Otherwise leave the entry unresolved or raise `identityConflict`.
- Restore the original guard, so a match is allowed only through that single-candidate path.

---

### A-06: Keychain "fail closed" state permanently locks every profile (Medium, high confidence)

**Locations:**

- `client/Sources/Services/ProfileStore.swift:26-42` (initialiser)
- `ProfileStore.swift:121` (`persist()`), called from `add`, `update`, `delete` and `select`
- `client/Sources/Services/Security/GenericPasswordKeychain.swift` (`copyData` maps `errSecInteractionNotAllowed` and `errSecAuthFailed` to `.locked`)

**Trigger:**

1. `ProfileLockSecurity.readLockedStatus()` returns `.inaccessible` at launch. Release builds have no `keychain-access-groups` entitlement, so they always fall back to the file-based login keychain. That keychain can be locked while the user is logged in (the "lock after inactivity" or "lock when sleeping" setting), or access can be denied.
2. The initialiser sets `requiresUnlock = true` on every non-default profile, in memory only.
3. The user does any profile action. `persist()` writes `profiles.v1` with those flags *and* records every one of those profiles as locked in the Keychain.

**Impact:** profiles the user never locked now require device-owner authentication on every switch, permanently.

- On later launches the Keychain status is `.unlocked(set)`, and that merge only ever *adds* locks.
- The plist flag is never cleared, so the plist and Keychain keep the profiles locked on every later launch.

**Fix:**

- Keep the fail-closed requirement in a separate in-memory set used only for enforcement, never in `profiles`.
- Or refuse to `persist()` lock flags while the lock state is unknown, and write only the flags the user explicitly set.
- Add a test: inaccessible status at launch, then `add()` a profile, then relaunch with accessible status. Assert that the original flags are restored.

---

### A-07: Quit or uninstall hangs forever when the engine can't be stopped (Medium, high confidence)

**Location:** `client/Sources/App/DaemonSupervisor.swift:221-228`

```swift
guard exited else {
    state = .error("The previous engine could not be stopped. …")
    completedRevision = requestedRevision
    controlTask = nil
    return   // stopCompletions never run
}
```

**Trigger:** `stop(completion:)` (Quit, SIGTERM, Delete CloudStream) while the engine process doesn't exit within `terminateGrace` (1.5 s) plus `forceWait` (3 s after SIGKILL). Examples:

- the process is stuck in uninterruptible I/O on a hung SMB/NFS home folder or a failing external disk;
- the process is being traced by a debugger.

**Impact:**

- `ApplicationShutdown` never finishes, so `applicationShouldTerminate`'s `.terminateLater` is never answered.
- Every later Quit attempt just queues another completion, so only Force Quit works.
- `Uninstaller.perform` waits forever.

The CRIT-01 fix drained `stopCompletions` only on the *child-process* path below this guard. The engine path above it was left as it was.

**Fix:** on this early return, drain `stopCompletions` too (after setting the error state), exactly as the `!wantsEngine` branch now does. Add a supervisor test with a process that ignores signals, using an injected `terminateAndWait` that returns `false`.

---

### A-08: Inner timeouts now abort the whole link resolution (Medium, medium confidence)

**Location:** `library/…/mvvm/ArchComponentExt.kt:196` (`throwAbleToResource`: `is CancellationException -> throw throwable`) and `:211` (`safeApiCall` rethrows `CancellationException`).

**Trigger:** extension code such as `links.amap { safeApiCall { withTimeout(5_000) { … } } }`. `withTimeout` throws `TimeoutCancellationException`, which is a subclass of `CancellationException`.

**Impact:**

- **Upstream:** this became `Resource.Failure`, and the other branches continued.
- **Now:**
  - The exception escapes `safeApiCall`.
  - The `async` child ends as *cancelled*.
  - `amap`'s `await()` rethrows the exception, and the `coroutineScope` cancels the sibling branches.
  - The engine's `safeProvider` classifies the operation as `"timeout"`.
- **Result:** one slow mirror's local timeout fails the whole `loadLinks` call, even though the operation budget wasn't used up. Links already streamed are kept, but every later link is lost.

Rethrowing *real* cancellation is correct. The defect is treating a block's own timeout as caller cancellation.

**Fix:** rethrow only when the calling coroutine is itself cancelled (`currentCoroutineContext().isActive == false`), or when the exception is a `CancellationException` that is not a `TimeoutCancellationException`. Map `TimeoutCancellationException` to a `Resource.Failure` timeout, as upstream does.

---

### A-09: `android.net.Uri` stub drops the scheme for strings containing a line break (Low, high confidence)

**Location:** `engine/src/main/kotlin/android/net/Uri.kt:27`

```kotlin
val schemeMatch = Regex("^([a-zA-Z][a-zA-Z0-9+.-]*):(.*)$").matchEntire(rest)
```

**Trigger:** `Uri.parse("https://host/path\n")`, which is common when a URL is scraped with a loose regex or `substringAfter`. `.` doesn't match `\n` or `\r`, so `matchEntire` fails.

**Impact:**

- `getScheme()` and `getHost()` return `null`, and the whole string is treated as a relative path.
- Real Android `Uri.parse` and the previous stub (split on `://`) both return the scheme and host.
- Extensions that read `uri.host` then fail or throw a NullPointerException.

**Fix:** match only the prefix, `^([a-zA-Z][a-zA-Z0-9+.-]*):`, and take everything after it as-is. Or compile with `RegexOption.DOT_MATCHES_ALL`. Add a stub-conformance test with trailing `\n` and `\r\n`.

---

### A-10: HLS AES IV handling is still wrong in common cases (Low, high confidence)

**Location:** `library/…/utils/M3u8Helper.kt`:

- `:76-77`: the `ENCRYPTION_URL_IV_REGEX` pattern
- `:91-100`: `toBytes16Big` and `defaultIv`
- `:334-343`: IV parsing

**Triggers and effects:**

1. **An attribute after `IV=`**, e.g.
   `#EXT-X-KEY:METHOD=AES-128,URI="k",IV=0x…,KEYFORMAT="identity"`.
   `IV=(.*)` captures up to the end of the line, the 32-hex-digit check fails, and the code falls back to `rawIv.encodeToByteArray()` (the text's bytes). Decryption then throws on an invalid IV length. The F-library-01 fix only works when `IV` is the last attribute.
2. **No IV attribute.** `defaultIv(index)` uses `index + 1`. RFC 8216 §5.2 says to use the media sequence number: `EXT-X-MEDIA-SEQUENCE` (default 0) plus the segment index. The first 16 bytes of every segment decrypt wrongly, which corrupts the first TS packet of each segment. This one is inherited from upstream.

**Impact:** extensions that download or decrypt through `M3u8Helper2` produce corrupt output. The app's own downloads use ffmpeg and are not affected.

**Fix:**

- Capture `IV=(0[xX][0-9a-fA-F]+)`, and left-pad short hex values to 16 bytes.
- Parse `EXT-X-MEDIA-SEQUENCE` and pass `sequence + index` to `defaultIv`.

---

### A-11: SOCKS egress tunnel cuts off the response when the client half-closes (Low, medium confidence)

**Location:** `engine/src/main/kotlin/com/lagradost/macos/worker/WorkerEgressProxy.kt:107-114`

**Change:** when the upload direction (client → remote) reaches end-of-stream, the new `finally` closes *both* sockets and cancels the download direction. Before, `pipe()` only half-closed the remote (`shutdownOutput`), and the download direction finished on its own.

**Trigger:** a client that sends its request and then half-closes its write side, as some raw-socket and HTTP/1.0-style clients do.

**Impact:** the response still arriving from the remote is cut off. OkHttp and WebKit close fully, so in practice this is rare. The fix traded the original idle-hang for a correctness regression.

**Fix:** after upload end-of-stream, keep the half-close and let the download direction finish. That direction is already bounded by `idleTimeoutMs`. Close both sockets only on an error or idle timeout, or once both directions have finished.

---

### A-12: A failed engine connection never recovers on its own (Low, high confidence)

**Locations:**

- `client/Sources/App/EngineConnection.swift:82-86`: `fail()` now also clears `endpoint`.
- `client/Sources/ViewModels/AppState.swift:275-303`: `watchExtensionRestore` gives up after 120 s.
- `AppState.swift:189-191`: verification restarts only when a new supervisor snapshot arrives.

**Trigger:** any `connection.fail(...)`:

- three failed `connectAndVerify` attempts; or
- extension restore still running after 120 s. This is possible after an app update that changes `TRANSLATION_PROFILE`, when many extensions need re-translation (4 at a time, 20 s each).

**Impact:**

- **The UI shows the engine as failed even though the engine is healthy.** The supervisor's heartbeat keeps succeeding, but it doesn't publish a new snapshot, so verification never runs again.
- **Health replies can't revive it.** `acceptHealth` now returns `false` because `endpoint == nil`.
- **Recovery takes a manual engine restart.** That restart redoes the restore and can hit the same 120 s limit again. The remediation's stated goal ("allowing automatic recovery after cold boot timeouts") is not met.

**Fix:**

- While the supervisor still reports `.ready` with the same endpoint, schedule a re-verification with backoff after `fail()`.
- Derive the restore deadline from the engine's reported restore progress or its per-extension budget, instead of a fixed 120 s.

---

### A-13: New `onOpenURL` guard may drop deep links (Low, low confidence; verify on macOS)

**Location:** `client/Sources/UI/Navigation/RootView.swift:198-203`

```swift
let activeID = WindowSessionRegistry.shared.activeID
guard activeID == nil || windowSession.id == activeID else { return }
```

**Trigger:** the app's `WindowGroup` sets no `.handlesExternalEvents(...)`, and on macOS SwiftUI may open a *new* window for an incoming URL. That new window's `WindowSessionAnchor` registers it, and only makes it active if it is already key or no window is active. If `onOpenURL` runs before the window becomes key, `activeID` still names the previous window.

**Impact:** `cloudstream://`, `cloudstreamrepo://` and `cs3://` links can open an empty window and do nothing. This needs confirming with a UI test on macOS.

**Fix:**

- Route URLs through `WindowSessionRegistry.shared.routedSession` instead of comparing window IDs.
- Or add `.handlesExternalEvents(preferring: ["*"], allowing: ["*"])` so links reuse the existing window.

---

### A-14: Player teardown makes blocking mpv calls on the main thread (Low, low confidence)

**Location:** `client/Sources/UI/Player/MetalVideoView.swift:1624-1625`

```swift
_ = mpv_set_property_string(mpv, "pause", "yes")
_ = mpv_set_property_string(mpv, "mute", "yes")
```

**Problem:** `performShutdown()` says that only cheap work runs on the calling thread ("T1"). `mpv_set_property_string` is synchronous and waits for mpv's core thread. When teardown starts from the main thread (window close, `close()`), a busy core thread blocks the UI for that long.

**Impact:** a possible beachball when closing the player during a stalled load or seek.

**Fix:** use `mpv_set_property_async` (no reply is needed). Or send a `"stop"` command asynchronously, then clear the wakeup callback.

---

## 4. Reviewed and not defects

These suspected problems were checked and found to be correct:

- **`FFmpegJob` force-kill:** the delayed SIGKILL holds the job weakly (`[weak self]`). This is safe because `run()` keeps the job alive until ffmpeg exits.
- **Pausing a download while it resolves links:** this cancels the run without registering a teardown. That is safe: in this state no file job exists, and later writes are blocked by the run token.
- **`persistProgress` profile guard:** `AppLock.switchProfile` closes the player before `ProfileStore.select`, so the final position is saved to the original profile.
- **`ProviderCredentialStore` `break` inside a `switch`:** it leaves only the switch, but the loop's own cancellation check stops the loop on the next iteration.
- **Media relay:**
  - unauthenticated GET/HEAD is limited to the relay path;
  - IDs are 256-bit;
  - there are DNS and IP-literal checks against private and internal addresses;
  - directory escape is blocked;
  - credentials are dropped on cross-origin redirects;
  - session expiry and eviction look correct.
- **`SolveBridge` and `PendingSignal`:** the per-domain split is correct; parking a task bumps both its own version and the default one.
- **Updater swap:** uses an atomic `renamex_np(RENAME_SWAP)`, with a fallback that restores the original app.
- **Engine `AtomicFiles`:** temp file, `force`, atomic move, directory fsync, `F_FULLFSYNC`.
- **`DownloadService.upsertRecord` failure path:** the item is marked failed and its run is stopped, so nothing is left stuck in "resolving".
- **Progress fractions:** every division by duration in the client is guarded against zero, NaN and infinity.
- **Uninstaller footprint:** paths are allow-listed and checked with `isSafeToDelete`.

---

## 5. Coverage limits

- **Not run.** This review was done in a Linux container: the Swift client was neither built nor run, and no Gradle tests were run. Client findings come from reading the code.
- **Read only in part:**
  - `PlayerViewModel.swift` (2,478 lines)
  - `MetalVideoView.swift` (1,953 lines)
  - `LibraryStore.swift` (3,097 lines)
- **Extractors:** the ~140 individual files in `library/…/extractors/` were not reviewed one by one, only where shared helpers changed.
- **Not reviewed:** build, packaging and test scripts (`scripts/`, `Makefile`).
- **Recommendation:** re-review every hunk of `f12d5a7` that this report doesn't mention, given how many of the findings above trace back to it.

---

## Appendix: reproduction for A-01 and A-02

Python's `re` treats `.*?`, `\b` and `\)` the same way Java/Kotlin `Regex` does for these inputs.

```python
import re

packed = r"""<script>eval(function(p,a,c,k,e,d){e=function(c){return(c<a?'':e(parseInt(c/a)))+((c=c%a)>35?String.fromCharCode(c+29):c.toString(36))};if(!''.replace(/^/,String)){while(c--){d[e(c)]=k[c]||e(c)}k=[function(e){return d[e]}];e=function(){return'\\w+'};c=1};while(c--){if(k[c]){p=p.replace(new RegExp('\\b'+e(c)+'\\b','g'),k[c])}}return p}('0 1=2',3,3,'var|a|b'.split('|'),0,{}))</script>"""

old = re.compile(r"eval\(function\(p,a,c,k,e,.*\)\)")
new = re.compile(r"eval\(function\(p,a,c,k,e,.*?\)\)")
print("OLD tail:", old.search(packed).group(0)[-60:])   # ...'var|a|b'.split('|'),0,{}))
print("NEW:     ", new.search(packed).group(0))         # stops at e(parseInt(c/a))

def add_marks(s, *keys):
    for k in keys:
        s = re.sub(r'\b"?' + k + r'"?\s*:', '"' + k + '":', s)
    return s

print(add_marks('[{file:"a.m3u8",label:"HD"}]', "file", "label"))      # [{"file":"a.m3u8","label":"HD"}]
print(add_marks('[{"file":"a.m3u8","label":"HD"}]', "file", "label"))  # [{""file":"a.m3u8",""label":"HD"}]
```
