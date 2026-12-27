# ADR-0035: sound and quality are read from a link's name, and chosen apart

**Status:** Accepted. 2026-12-26.

## Context

Some sources offer one link for each language, quality and format, thirty and
more for one episode. The Android app's interface has no field for a link's
language, so it stands only in the name, in many spellings. The player took each
link for a source of its own:

- The first link to arrive played. One better link could replace it, once, within
  three seconds and before the first picture. So a 480p link with foreign words in
  the picture played although 1080p in the original language was there.
- No setting for the audio language reached the choice of a link, and a change
  after a failure or on a slow line could change the language unannounced.
- Every language and format was a row of its own under Quality & Sources.

In 226 starts between 11 and 25 December 2026, 177 began with a single link
known. Of 70 better links that replaced the first, 51 came within half a second.
The picture took a median of 4.4 seconds after the load began.

## Decision

**The app reads the name** (`LinkFacts`): the sound, words burned into the
picture, the quality where the link gives none, and the source without all of
that. The engine still passes on what an extension says. A word counts only where
it can't mean something else, the title's own words never do, and a name that says
nothing gives `unknown`. Such links rank as they did before, among themselves
and against others that count as original. "‹Language› sub Audio" is taken for the
original voices with that language's words in the picture; it is listed in those
words, so a wrong reading can be seen.

**The sound comes before the quality** (`LinkRanker`). The setting "Audio" is an
ordered list, "Original language" and English at first. Unknown counts as
original. A source is ordered, avoided and remembered under its own name,
whatever its links add to it; names kept by older versions still match.

**The first usable link still loads at once** (`StartGate`). If its sound doesn't
fit, its picture is held back until three seconds after the first link arrived, if
only its quality is low for one and a half, and never once the search is over.
Better links are collected for 0.3 seconds and the best one takes its place, twice
at most, as each change is another request to the sites. If the first one is open
already, the better one gets ready in the standby player (ADR-0033). In the first
20 seconds after the first picture one plainly better link may still take over
there, once it has loaded faster than it plays. Never after a pick by hand, for a
live stream, or when a source that keeps buffering is to be left alone.

**A failure keeps the sound before the quality, and speed never changes it.** A
busy host, or one that failed twice, comes last. A sound picked by hand is only
replaced by itself. When no link with that sound is left, the player
says what it plays instead.

**One row for each sound under Audio, one for each quality under Quality**
(`LinkMenu`). Tracks of the open file and links that differ in language share the
audio list. Quality and sources are those of the sound that plays. "Automatic"
gives the choice back to the player.

## Consequences

- A start whose first link is poor may show its picture up to three seconds later.
  Most such starts took longer than that anyway.
- A name can be read wrongly. Tracks named in the file and a pick by hand win over
  it, and no link is ever left out.
- A link that names the language the title was made in ("Korean") isn't known to be
  the original one. With the default list English comes before it, until the user
  picks it for the title or adds the language to the list.
- Downloads don't look at the audio list: they are ordered as before.
- Picking another sound from another link loads it with a short stop, as picking
  another source always did.
- `client.log` gets one line for each start (`player.start_choice`) with numbers
  only: how many links and sounds, the best quality and when it came, what played.
  `scripts/start_report.py` adds them up.
