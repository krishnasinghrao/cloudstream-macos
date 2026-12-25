# ADR-0011: Per-episode watch history beside the title resume pointer

**Status:** Accepted (2026-09-30) · **Decides:** Offline-Features-Plan Phase 1

## Context

`StoredMediaItem` held one resume position per title. The detail page
could not show which episodes were watched, "Play" could not pick the next
unwatched episode, and marking a season watched had nowhere to go.
Android keeps this per episode (`video_pos_dur`, `result_watch_state`).
Episode identity on the Mac is the provider's `data` string, which can be
several KB of JSON.

## Decision

Add a separate SwiftData model, `EpisodeProgress`, keyed by
`"<itemID>|sha256(episodeData)"` (unique), with position, duration,
`watched` and `updatedAt`. Keep the denormalised title-level pointer on
`StoredMediaItem` so Continue Watching stays a single fetch.

* An episode counts as watched past 90 % or within the credits tail
  (`WatchProgressPolicy`); explicit marks override it.
* Reads fetch every row of a title in one query (`episodeProgress(itemID:)`);
  the detail page caches the map and refreshes on `LibraryStore.version`.
* Bulk marks (season, "all previous") fetch once and upsert in memory.
* Schema change is additive (ADR-0006 rule): the new model and every new
  field has a default, so existing stores migrate lightweight.
* Library status auto-promotes (Plan to Watch → Watching → Completed) only
  for titles the user filed, behind a setting. A series is moved to Completed
  only by a write that turns one of its unwatched regular episodes into a
  watched one, and only when every regular episode of that edition is then
  watched. Specials don't count either way, and a series whose provider says
  it is ongoing, or names a next episode, stays where it is, so the check for
  new episodes still covers it. A rewatch changes nothing, and nothing is
  moved out of Completed by itself.
* The player can report a play as finished (`recordProgress(finished:)`), for
  example when the credits were skipped: the row is watched wherever the
  position stopped, and stays so while the write waits to be saved. The
  title's resume pointer then goes to the end of the episode, so Continue
  Watching drops it; the row keeps the real position.
* Continue Watching, suggestions and the detail page ask the same
  `WatchProgressPolicy`: what counts as watched is offered by none of them.
* Clearing history also drops positions that were still waiting to be saved.
* A check for new episodes never lowers the known episode count, so one short
  answer from a provider doesn't make old episodes new again. Opening the
  title takes the provider's list as it is.

## Consequences

* Ticks, progress bars, "Resume / Start Over" and next-unwatched selection
  are all local and work offline.
* Two sources of truth for "where am I": the pointer is derived and
  rewritten on every progress save, so drift is bounded to one save.
* Keys depend on provider `data`, and providers change it: another mirror's
  host, a new field at the end. `EpisodeHistory` finds such a row again by its
  season, number and edition, but only when exactly one listed episode has
  them; with two, or without a season and number, nothing is guessed. Reading
  combines the rows of one episode (watched when any is, at the position
  played last). The next write to that episode leaves one row, under the data
  the provider uses now. History and the statistics show and count an episode
  once.
* Android per-episode history cannot be imported — Android ids are
  app-internal hashes (see ADR-0012).
