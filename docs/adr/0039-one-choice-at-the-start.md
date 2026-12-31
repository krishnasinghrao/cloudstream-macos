# ADR-0039: one choice at the start, and nothing learned

**Status:** Accepted. 2026-12-31.

## Context

A start chose its source in four steps. The first usable link began at once; a better
one could replace it within three seconds; the app kept scores of which sources had
worked for a title; and a last source that stayed silent got a second search behind it
while it went on loading.

- In the maintainer's log of December 2026, a better link replaced 86 starts. Each was
  an opening thrown away and one more request to the sites. In 70 of them the better
  link had come within a second of the first.
- The scores decided only between links that were otherwise equal. They took a
  database table, a setting, labels in the menu and seven rules on what counts, and
  a source that was slow on one evening came later on the next.
- The search behind a silent source had to know every other way a load can end.

## Decision

**The links of the first second are ranked together, and the best starts.** It starts
sooner when the search ends, or when a link comes that nothing can rank above: the
source remembered for the title at its quality, or without one the first in the user's
order (any that isn't avoided, without an order) at the quality limit, or 2160p without
a limit. What comes later joins the list. Nothing replaces a start but its failure.

**The order is the user's:** the source picked for the title, the source order in
Settings, the quality, then the order the extension gave. Nothing is learned from
playback.

**A silent source has failed**, whether or not it is the last. The next one plays, or
the next to arrive while the search still runs, or fresh links, asked for once. After
that the last source keeps the whole time a load may take (45 seconds).

The setting "Learn which sources work for each title and try them first" and "Reset
Learned Sources" are gone. What was learned is emptied once; the table stays, so that a
library opens in an older version too. A backup that still has the setting can be
restored; the value is skipped.

## Consequences

- A start waits up to a second for its choice when several links come one by one. A
  remembered source, or a search that ends, waits for nothing.
- One request to one source for each start, unless it fails.
- About 700 lines of the app are gone.
