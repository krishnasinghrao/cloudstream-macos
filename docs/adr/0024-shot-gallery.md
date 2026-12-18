# ADR-0024: a gallery of film stills, on boards inside boards

**Status:** Accepted. 2026-12-18. Part 1 of 3.

## Context

People who study films keep frames: for lighting, composition, colour. The
player's Take Screenshot writes a PNG, with subtitles, to a folder in
Finder, with no link back to the film or the moment. There was nowhere in
CloudStream to keep, group and revisit stills.

## Decision

**Saving.** G in the player (and Save Still to Gallery in its menu) writes
the frame on screen with mpv's `screenshot-to-file … video`: the film's own
pixels at its own size, without subtitles or controls. Playback carries on.
The engine's reply (`MpvCommandReply.Kind.still`) files it, so nothing is
announced before the file exists. A still goes to **Unsorted**, and a
button over the video offers Add to Board for a few seconds. Take
Screenshot is unchanged.

**Storage.** Three SwiftData models in each profile's store (additive,
lightweight migration; ADR-0006):

- `GalleryStill`: ID, when it was saved, pixel size, and a copy of where it
  came from (title, year, type, provider and URL, episode data, season,
  number and name, edition, download ID, position).
- `GalleryBoard`: ID, name, parent board (nil at the top level), position.
  Names are one line, at most 60 characters, and unique ignoring case among
  the boards beside them. Boards sit at most 12 levels deep, and a board
  can't move into itself or one of its own boards.
- `GalleryBoardEntry`: one still on one board. A still can be on many
  boards; a still on none is Unsorted.

Images live beside the stores in `Gallery/<profile store>/` (Application
Support, or the isolated test root): `<id>.png` and a 960-pixel
`<id>.thumb.jpg` for the rows. A still whose profile is no longer the active
one when its frame lands is dropped. Deleting a profile deletes its folder;
Delete CloudStream removes the whole CloudStream folder.

**Play from here** reopens the film or episode at the still's moment, as
pages do (`LibraryStore.resumeEpisode`), or the downloaded file when the
still came from one. Stills from a trailer or a live channel have no moment
to go back to and don't offer it.

### Interface

- Sidebar: a **Gallery** section with All Stills, Unsorted and the
  top-level boards, with counts, a + in its header, drag to reorder,
  right-click to make a board inside, rename, move or delete, and stills
  dropped on a row go onto that board.
- A board shows the boards inside it as cards (its newest still as cover)
  and then its stills. Its header links back through the boards it sits in.
- Stills sit in the library Gallery layout's justified rows, which keep
  each frame's shape. Frames may run from 0.5:1 to 3:1
  (`LibraryGalleryLayout.stillBounds`), so 2.39:1 and 2.76:1 stay true;
  artwork keeps its old bounds.
- Clicking a still opens it large with its source, moment, size and ratio,
  Play from Here, Add to Board and Delete. The window's search field filters
  by title, episode name or year.
- Deleting a board deletes the boards inside it; its stills stay in All
  Stills.

### Backups

Part 1 leaves the gallery out of backups: an export doesn't carry it, and a
Replace restore leaves it as it is. Rows without their images would show
nothing on another Mac, and the images don't fit the single JSON document
(ADR-0012). Moving a gallery between Macs comes with board export and
import in part 3.

### Part 2: bars, ratios, tags, palettes and search

- **Black bars.** When a frame is saved, `StillAnalysis.letterboxCrop`
  looks for rows and columns of near-black (luma 24 or less, allowing 1% of
  stray bright pixels) at the edges. Bars are trimmed in pairs, top with
  bottom and left with right: when the pair is uneven by more than a few
  pixels, both lose only the thinner bar's depth, so a dark sky above one
  bar stays in the picture. A bar under 1% of the side is left alone, the
  picture must keep at least half of each side, and a wholly dark frame is
  never trimmed. The trimmed PNG replaces the saved one; the still's size
  is the picture's and `barsTrimmed` records the cut.
- **Ratio.** The size gives a label such as "2.39:1"; within 1.5% of a
  standard ratio it also takes that ratio's name (Academy, Flat, Scope and
  so on). Cards show the label beside the moment.
- **Palette.** Five main colours, by k-means over a 64-pixel copy with
  seeds spread evenly by brightness, so the same frame always gives the
  same colours. Stored as "#RRGGBB" values; the still view shows them as
  swatches that copy their code.
- **Tags.** The person's own words, one line each, cleaned of extra spaces
  and a leading "#", each kept once ignoring case, at most 30 a still.
  Added in the still view (with tags used before one click away) or from
  the card's Tags menu.
- **Search.** The filter field also matches tags and the ratio's label or
  name; "#rain" looks at tags only. Each gallery screen has Ratio and Tag
  pickers over the stills it shows.
- The new fields have defaults, so existing stores move over without a
  migration step; stills saved before Part 2 keep their bars and show no
  palette.

## Later parts

- Part 3: exporting a board as a folder, importing old screenshots and other
  images, and the director and cinematographer from TMDB in builds with a
  TMDB key.

## Consequences

- A still's copy of the title does not follow later changes on the
  provider.
- Stills are per profile, like the rest of the library.
- The gallery's images take disk space that backups don't cover yet.
