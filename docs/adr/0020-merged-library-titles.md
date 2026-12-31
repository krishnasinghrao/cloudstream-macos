# ADR-0020: one library title, several sources

**Status:** Accepted. 2026-10-08.

## Context

A library entry's identity is its provider and URL (`StoredMediaItem.id`,
ADR-0013/IPC v4). The same show saved from two providers is therefore two
entries, shown twice in every collection. Each entry's resume pointer and
per-episode progress are keyed by that provider's own episode data, which
another provider cannot interpret.

## Decision

A title keeps one row per source. A source that has been merged into another
row records it in `StoredMediaItem.mergedIntoID` (optional, SwiftData
lightweight migration). The row it points to is the title's **primary**.

- **Visibility.** Merging clears the secondary's own status and favourite
  (`watchTypeRaw = -1`, `isFavorite = false`), so every existing query,
  count, badge, shelf and Spotlight index shows only the primary without
  changing them. A secondary is also left out of Continue Watching.
- **Progress stays with its source.** A secondary keeps its resume pointer,
  per-episode progress, playback preferences and history rows; nothing is
  re-keyed between providers. A title page reads the episodes of all its
  sources together, matched by season, number and edition (ADR-0011), so
  what was watched at one is ticked at the others. Marking an episode
  unwatched and Clear Watch History therefore reach every source.
- **The source last played fronts the title.** Recording progress on a
  secondary promotes it: it takes the title's status, favourite, rating,
  note, custom order and chosen poster (ADR-0025), and the other sources point
  at it. Continue Watching
  then resumes exactly where the user stopped. Merging keeps to the same
  rule: the source with the latest play becomes the primary, and only when
  none was played the one changed last. A source added to a title being
  watched therefore joins behind it. A source whose extension is no longer
  installed leads only when none of the sources has one.
- **Edits go to the title.** Status, favourite, rating and note set from any
  source's details page apply to the primary.
- **Merging.** Automatic only on a strong match: the same normalised title,
  the same media type and the same known release year, among titles in the
  library. Anything weaker is the user's choice (Library ▸ select ▸ Merge).
  Conflicts resolve to: the most active status (Watching > On Hold >
  Plan to Watch > Completed > Dropped, by most recent change), favourite if
  any source is, the most recently changed rating, both notes.
  `mergePrimary` tells which source would stay in front, and the MCP tool
  names it before and after merging.
- **Mirrors are one source, not two.** A provider that rotates its host puts
  another one before the same address, and so before the same title.
  `TitleAddress` compares addresses without the host. It takes two for one
  title only within one provider installation and type of title, and only when
  the address holds an ID too long to be shared by chance (12 digits, or 24
  hexadecimal characters) or the name and known year agree too: one provider
  may serve several sites that number their titles alike. Opening such a
  title finds the row it was saved under. Rows already doubled are folded into
  one like an explicit reassignment (#66), after a recovery copy, at launch
  and after a restore, unless the user took them apart or they belong to two
  different merged titles. IDs are never recomputed: they stay what backups
  and older versions know.
- **Pages follow the title.** An entry of a merged source moves to the
  primary, and again when another source is played. A whole title is on a page
  once. An episode keeps the address it was saved from.
- **Separating** a source clears its `mergedIntoID` and gives it a copy of
  the title's status, so it reappears where the title is. It also sets
  `keptSeparate` on that source: automatic merging skips it from then on,
  whichever title it would join. Merging it by hand clears the mark.
- **Backups** carry `mergedIntoID` and `keptSeparate`; older apps ignore them
  and show both sources as before. A restored source whose title is itself a
  source here is attached to the title that is shown; a link that leads
  nowhere, or in a circle, leaves the source standalone. Merging a backup into
  titles already here follows the links as well: a title that is standalone
  here and a source in the backup joins its title and brings its status along
  (unless it was separated here), and what the backup says about a title that
  is a source here goes to the title shown. Android imports run the same
  automatic merge.

## Consequences

- No source's history is ever lost or reinterpreted; a merge is reversible.
- Two sources can still disagree on the next episode; the details page shows
  the title's sources so the user can open either.
- Automatic merging misses titles whose provider reports no year; those are
  merged by hand.

## Which source leads (2026-12-31)

Titles that match strongly are merged once the engine has listed the installed
extensions, no longer when the library opens: without the list, a source whose
extension is gone could be put in front. The same pass hands a title whose
leading extension was removed to a source that still works, together with the
place it was left at when that is the newer one. The source without its
extension keeps its own history.
