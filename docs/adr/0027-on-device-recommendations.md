# ADR-0027: recommendations worked out on this Mac

**Status:** Accepted. 2026-12-24.

## Context

A library grows faster than it is watched. Titles saved months ago sit behind
sidebar lists and pages, half-watched shows drop out of Continue Watching, and
a title that was looked at once is gone. Home showed Continue Watching, one
library row and a provider's homepage, so it mostly offered what the provider
wanted to show. "More Like This" on title pages was the provider's list alone,
and empty when the provider has none.

A recommendation service or a cloud model would mean sending somebody's
viewing history away, which this app does not do.

## Decision

Suggestions come from the user's own profile and are worked out on the Mac.
Nothing is requested from, or sent to, any other service for them.

### What is known

- The library as it is: status, favorites, ratings, notes, pages, history and
  positions, downloads, gallery stills, chosen posters, new episodes.
- `TitleFacts` (new, per profile): genres, cast, plot, score, artwork and the
  list of similar titles from each title's provider page. Every full load of a
  page fills it: saving, opening, playing, the episode check and
  `LibraryMetadataHydrator`, which loads titles saved earlier once more
  (`StoredMediaItem.factsAt`), spaced out as before.
- `TitleSignal` (new, per profile): how often a title's page was opened, on
  how many days it was suggested, and "Not Interested". A title that was opened
  but never saved keeps its name, artwork and address there, the newest 300.
- `PlotEmbedder` gives English plots a sentence vector with the model that is
  part of macOS (`NLEmbedding`), a few at a time while Home is open.

Both models are additive with defaults (ADR-0006). They are not in backups:
use collects them again. They follow a provider-identity migration, a
replacing restore drops the signals, and clearing the watch history also
forgets opened pages.

### How titles are chosen

`TasteModel` turns each title into features in six groups (genre, plot words,
people, kind, decade, length), each group worth a fixed share and rare
features worth more. What the user did with a title gives it a weight from
dropped to loved, fading over the years; a title's affinity is its likeness to
the loved ones less its likeness to the disliked ones.

`RecommendationEngine` scores titles that can be opened now and still have
something to watch. Affinity counts for half; the rest is how clearly the user
said they want it, how long it has been out of sight, the provider's score,
news (new episodes, just released) and whether films or shows are watched at
this hour. Suggestions that keep being passed over sink for a while. A row
prefers variety: near copies and films of one series do not stand side by
side. The engine is pure: same input, same answer, no clock and no network.

Every suggestion has a reason that is true and can be shown ("Because you
liked Arrival", "You left off at S2 · E4", "Saved 8 months ago"). A title that
was played anywhere, from a downloaded file too, is never called unwatched. A
download counts for the title of its name from its own provider.

### Where they are shown

- **Home**: a hero of up to five, Continue Watching, the user's own library
  row, then at most three rows: Picked for You and the two themes that fit
  best that day (a page that is waiting, shows left behind, a genre, titles
  saved long ago, films under 100 minutes, new episodes, worth another watch).
  A theme needs enough titles or it is not shown. Last comes the provider's
  homepage, which starts with two shelves when there are suggestions.
- **Title pages**: More Like This holds the provider's titles and the user's
  own that are like this one. Titles both know come first, then two of the
  provider's to one of the user's. Dropped and turned-down titles are left
  out, finished ones go last. Without a provider list the user's own stand
  alone when there are at least three. The row is worked out again when the
  library changed since the last answer, not for the visit the page itself
  records.
- **Logos**: the hero and title pages show the provider's logo artwork. Most
  providers list none, so `TitleLogos` then asks TMDB, by the same certain
  match and over the same routes as release dates, for that one title when it
  is shown (the next pick a little ahead). The answer is kept in `TitleFacts`,
  "none" for 30 days. This fetches a picture; it has no part in what is
  suggested. The name shows as text until a logo is there, and stays when TMDB
  has none in English, the user's languages or without a language.

Nowhere else. A small library is helped out by saved provider homepages.

### Staying calm

A day's arrangement is kept: titles leave when they are watched, removed or
turned down, or are no longer what their row says (no new episodes, off the
page), and new ones fill the gaps, but nothing reshuffles while the app is used
(`HomePlan.settled`). A shown reason stays as long as it is true.
`RecommendationService` reads the store and ranks off the main thread, only while a screen needs it, and waits at least
twenty times as long as the last answer took before the next (0.4 to 12
seconds). 10,000 titles take about 1.7 s in a release build, off the main
thread; a few hundred take a few hundredths.

**Settings ▸ Library ▸ Home** turns suggestions off, which also stops
remembering opened pages, and resets them: visits, refusals and what was kept
about titles that aren't saved.

## Alternatives

- **TMDB or another recommendation API**: sends titles away and needs a key.
- **A trained model** (collaborative filtering, a bundled network): needs
  other people's histories, and one user's library is too small to train on.
- **An on-device language model**: not on every supported Mac, slow for
  hundreds of titles, and it can't show why it chose something.

## Consequences

- Titles saved by earlier versions improve over the first hours as their
  pages are loaded once more in the background.
- Providers that report no genres, cast or plot leave only the kind, decade
  and length to compare, so those titles are suggested less precisely.
- `RecommendationEngineTests` judges the ranking on 95 well-known titles: 95%
  of the first ten fit the made-up viewer's taste, against 17% by chance.
