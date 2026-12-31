# ADR-0016: one sandboxed worker process per extension

**Status:** Accepted. 2026-09-30. Supersedes the process layout of ADR-0015.
**Plan:** Extensions-Remediation-Plan T5.2–T5.7 (D3); findings F18, F19, F30.

## Context

ADR-0015 confined the whole engine, so extension code could not read user
files. All extensions still shared one JVM: a blocking or memory-hungry
extension stalled or killed every other extension and the IPC server, and any
extension could read another's data and the engine's trust state.

A sandboxed macOS process cannot apply a further sandbox to its children
(`sandbox_apply: Operation not permitted`, verified), so per-extension profiles
require an unsandboxed parent.

## Decision

The engine becomes a **control plane** that runs no extension code: state,
catalogs, trust, receipts, routes, caches, solver bridge and built-in providers.
Each installed extension runs in its own **worker** JVM
(`daemon.jar --worker`), launched by the control plane through `sandbox-exec`
with a per-worker profile:

- read: the bundled runtime, the daemon jar, the one verified artifact file,
  system TLS/DNS configuration;
- read/write: only the worker home `workers/<installationId>/` (its translation
  cache, its `Context` storage, its temp directory);
- network: outbound only. No listening sockets; the worker talks to the control
  plane over its stdin/stdout pipes.

The control plane no longer runs inside `sandbox-exec` itself.

**Protocol.** Length-prefixed JSON frames (4-byte big-endian length, ≤ 8 MiB;
`solve`, `extract`, `resolve_media` and `webview` requests ≤ 256 KiB and 4,000
values, except that a `webview` page or script may fill a frame)
on the worker's stdin/stdout, multiplexed by request ID: `init`, `search`,
`home`, `details`, `links` (streamed `event` frames, then `result`), `extract`,
`verify`, `configure`, `cancel`, `shutdown`; worker-initiated `solve` for
anti-bot challenges. Worker `System.out` is redirected to stderr so extension
output cannot corrupt the protocol; stderr is logged, truncated and
rate-limited.

**The seam** is `ExtensionRuntime` (`WorkerExtensionRuntime`) and the provider
object: the control plane registers a `RemoteProvider` stub (a `MainAPI` with
the worker's metadata) so listing, IDs, enable/disable, caches, testers and
verifier jobs are unchanged. `ProviderExecutor` sends calls on stubs to the
worker, which runs the same executor code on the real provider and returns
DTOs. The control plane treats every DTO as untrusted: stream and subtitle URLs
are sanitized again, result counts are bounded and provider IDs are forced into
the extension's namespace.

**Deadlines and budgets.** Each call has a hard deadline; on expiry the control
plane sends `cancel`, waits a short grace period, then kills the worker, failing
only that extension's calls with a timeout. Workers run with a bounded heap
(`-Xmx`, exit on OOM), 8 MiB stacks (Java's regex engine recurses in patterns
that Android's doesn't) and a capped processor count. Three crashes or kills of
one version within an hour quarantine the extension (persisted, audit-logged,
user can Retry). A load that never finishes counts as one.

**Lifecycle.** Receipts cache each extension's provider descriptors, so
startup registers stubs without starting any JVM; a worker starts on its first
call and stops after 10 minutes idle. A start that registers other providers
than the receipt lists (some extensions read their sites from a list that
changes) has the same artifact learned again as a new generation, once no call
or player needs the running worker. Added sources are published at once. A
missing one may only be out of reach, so it stays until a start at least five
minutes later still misses it; after an edit of the extension's settings it
leaves at once. When nothing registers any more, the generation known before
stays, so that the extension is still called, started again and its sources
found once they are back. In safe mode nothing is started: an install or update
is verified and stored, and learned at the next normal start. At most 8
workers run at once; the least recently used idle worker is stopped to make
room. Updates start the new generation's worker; the old worker drains
(≤ 30 s) and stops.

**Solver.** A worker's challenge is parked in the control plane's `SolveBridge`
like any other; the resulting cookies are returned only to that worker, which
caches them. Clearance cookies are never shared across extensions in workers.
With `isolation = in-process` (tests) and for the bundled extractors the engine
runs itself (`/extract`), the engine's one clearance cache serves them all.

**Fallback.** When `sandbox-exec` is unavailable, workers run unsandboxed and
the UI warns; `ExtensionsRequireSandbox` turns that into a refusal. The
in-process runtime remains for tests and for `isolation = in-process`
development launches.

## Consequences

- A hung, crashing or memory-hungry extension affects only itself.
- Extensions cannot read each other's data or the engine's state and trust
  anchors.
- Extensions cannot call each other's code directly. Extractors registered by
  *other* extensions are reached through the control plane (see the 2026-10-01
  amendment); built-in library extractors and an extension's own extractors
  run locally as before.
- Each running worker costs a JVM (~60–120 MB); the running-worker cap bounds
  total memory. The first call to a cold extension pays JVM start and load time
  (≈1–2 s; the translation cache persists in the worker home).
- Extension data moves from `extension-data/<id>` to
  `workers/<id>/extension-data/<id>` (migrated once).

## Amendment — 2026-10-01: worker-initiated requests (runtime plan RT-10 to RT-15)

Isolation removed things Android gets from sharing one process. They are
restored as **requests a worker makes to the control plane**, never as direct
access between workers. Each uses a negative request ID on the existing
pipes, is answered asynchronously (the pipe reader never blocks on a worker),
and is bounded by the latest live call the control plane has outstanding to
that worker — a worker cannot start work that outlives every call that could
use its result. Once no caller waits on the worker any more (the title was left,
the last call ran out of time), its parked and running requests are withdrawn.

| Request | Purpose | Bounds |
| --- | --- | --- |
| `solve` | Anti-bot challenge in the app's WebKit | ≤ 4 per worker; live-call deadline; cookies returned only to the requester |
| `extract` | A URL no local extractor claims is routed to the extension that registered a matching extractor (`ExtractorRouter`) | visited installations (the origin is always added, whatever the worker claims), 3 hops, caller's remaining budget sent as a duration, 3 candidates, 16 concurrent routes, 4 at a time per worker (the rest wait their turn); only loaded, non-retired generations; outputs sanitized and bounded |
| `resolve_media` | `WebViewResolver`: the app loads a page in WebKit and reports its requests (`MediaResolveBridge`) | ≤ 2 at a time per worker, ≤ 8 pending; http(s) only; the control plane matches the extension's patterns with a per-match time budget; per-task ephemeral website data |

Control-plane requests added to the worker protocol: `prefs_get` / `prefs_set`
(an extension's own preferences, edited only for keys and types found in its
code) and extractor descriptors in the `init` result, persisted with the
receipt so stopped and extractor-only extensions are routable.

**Admission.** A pool-owned reservation covers preparation, process launch,
initialization, running and stopping. Startup is shared by callers and has an
independent deadline; cancelling one caller does not cancel that startup.
Preparation/launch failures release a slot; once a process exists, only its
confirmed-exit callback releases the slot. A stopped generation cannot clear a
replacement's reservation. Retirement cancels an unpublished startup and
prevents it from publishing or launching after preparation resumes.

Past the 8-worker soft cap, the least recently used idle worker is stopped and
admission waits for its confirmed exit (amended for searches, below). Callers awaiting startup are counted before obtaining a worker, and call
leases are acquired under the same pool lock as eviction. This closes the gap
between startup publication and sending the request. A provider waiting on routed extraction remains busy.
When all reservations are busy, starting or stopping, up to 4 overflow slots
are allowed. A further start waits up to 30 seconds for a worker to become
idle (it then replaces it) or to exit, and only then returns the typed,
retryable `capacity` failure; the bounded wait keeps nested extraction from
waiting forever on a pool full of waiting callers.
An idle-stop request does not instantly create a free process slot.

**Search admission.** Batch and progressive search both use `searchOne`'s
shared eight-permit operation boundary. Waiting does not occupy a permit;
cancellation releases an acquired permit in `finally`. Fast provider results
remain progressive. The streaming scope attaches to the Netty connection's
close future, cancelling unfinished work even when the text writer is idle;
the close listener is removed on completion. This is deliberately tied to the
daemon's existing Netty engine and must be revalidated on engine upgrades.

**Translation bound.** Translation runs in the worker's 256 MB heap. dex2jar
keeps an object per local variable and statement in its last two passes, which
took over a gigabyte for one large method with many exception handlers. The
engine replaces those passes (`com.lagradost.macos.dex`) with ones that keep a
bit per local at each label, so the largest extension seen needs
about 160 MB in all, and most need under 50 MB. The same code comes out, except
that in large methods copies between variables are joined, which cuts their size
to about a third: the JVM refuses a method over 64 KB. Only a method over that
limit, or past the bounds in `TranslationGuard` that sit just above it, becomes
a named throwing stub, reported on the extension's row and in the failure it
causes.

A worker that runs out of memory while loading is started once more at once
with a 512 MB heap. The engine remembers that for this version of the extension,
in its own state folder, which no extension can write to.

**Residual.** A routed extractor runs with the *target* extension's network
identity and private data, not the caller's; the caller receives only
sanitized links and subtitles. Extensions still cannot read each other's files
or cookies.

## Amendment (26 December 2026): a search doesn't restart what it still needs

A day's log on an 8 GB Mac held 549 worker starts, 296 of them within 5 s of the
same extension's stop. Typing replaces the search with every letter, and each
search asks all extensions. A worker is idle between two of them, so admission
stopped it although its next call was already queued. Now:

- A search says which extensions it will ask (`WorkerHandle.expectCall`) before
  any of them runs. An idle worker with such a call is not stopped for another
  one, unless a start has waited 2 s for a place or can't wait at all.
- Below 8 regular places (Macs under 24 GB), two of the overflow places are
  also used rather than stop a worker used in the last two minutes
  (`WorkerPool.burst`). The most that can run is unchanged: 6 on 8 GB, 9 on
  16 GB. The extra ones stop once unused for two minutes, where they used to
  stay for five.
- Among idle workers, those unused for two minutes go first, then the least
  recently used; the extension whose title is open and the ones worth keeping
  warm go last.
- A start that has no place yet is dropped once nobody waits for it.

`WorkerChurnTest` runs the scripted search with an 8 GB Mac's limits. Three
searches over 8 extensions took 22 starts and now take 12, the fewest possible
with 6 places; over 6 extensions 9 became 6, one each. `worker.started` carries
`sinceStopMs`, `worker.evicted` carries `idleMs`, and `search.finished` says how
many extensions a search had to start.

## Amendment (27 December 2026): nothing is kept warm for nobody

A user reported heat and an empty battery with the app minimized. The two or more
best-ranked extensions stayed up for three hours after their last call and were
started again within ten minutes of their stop, whether or not anyone used the app.
Each holds 260 to 360 MB, and its own timers and threads go on. Two idle test
extensions use 0.04 % of a core together, so one that behaves costs memory, which an
8 GB Mac is short of, and not processor time. What real ones do was never measured:
the log had no figures. Now:

- After 15 minutes without a call to any extension (`WorkerPool.restAfterMs`) none
  counts as warm and none is started ahead. The next call brings the best-ranked
  ones back. A worker the player holds stays.
- An idle worker that uses more than 5 % of a core between two looks, a minute
  apart, is stopped (`worker.idle_stop` with `reason: busy` and `cpuPercent`), and
  isn't started ahead again until it is asked for something.
- `client.log` has an `app.usage` line for ten minutes in which the app, the engine
  and the extensions used more than 3 % of a core together.

In that user's log the median start took 0.8 to 1.4 seconds, which is what a return after
a rest costs once.

## Amendment (30 December 2026): an extension starts on use and stops after five idle minutes

Seven rules decided which extensions run: a ranking by use and library titles, a
longer idle time for the best-ranked ones, starting them ahead, a rest rule on top
of that, a limit on idle processor time, a pin while a title's page is open and a
hold on updates for a quarter of an hour after any call. A start with a kept
translation takes about a second, which is all that the first five saved, and the
hold kept updates back for hours on a day with much use. What is left:

- An extension starts with the first call to it. Every idle worker stops after five
  minutes (`WorkerPool.idleStopMs`), whoever used it, or earlier when it holds more
  than 512 MB. Nothing is ranked and nothing is started ahead.
- The player's pin stays: the extension of the playing title isn't stopped.
- "In use" means a running call or the player's pin. An automatic update waits for
  that and for nothing else.
- An app update can change how extensions are translated. The translations it made
  stale are renewed soon after the launch, one extension at a time, those used last
  first, and only while nothing plays and no extension works (`StaleTranslations`).
  Each is stopped again at once.
- What a worker asks the engine for (site checks, pages, extractions) ends with its
  last call. It has two site checks at a time; the next one waits.
- Whether another extension names a video host is asked before a look-alike of its
  own is tried, and answered at once, so it never waits behind running extractions.
  A trailer is resolved in the process of the extension that gave it.
- Each start empties the extension's temporary folder and a cache folder of its own
  that has grown past 100 MB.
- The engine has no way left to load an extension itself; `isolation` in the launch
  options is ignored. The in-process runtime is part of the tests.
- A worker hands a few known lines to the engine's log (`WorkerLogLine`). It has none
  of its own.
