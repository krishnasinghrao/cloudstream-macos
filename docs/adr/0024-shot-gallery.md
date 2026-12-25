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

The gallery stays out of backups: an export doesn't carry it, and a
Replace restore leaves it as it is. Rows without their images would show
nothing on another Mac, and the images don't fit the single JSON document
(ADR-0012). A gallery moves between Macs by exporting it as a folder and
importing that folder (Part 3).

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

### Part 3: export, import and credits

- **Export.** A board (with the boards inside it), Unsorted or the whole
  gallery is written as a new folder of full-size PNGs in the folder the
  person picks. Boards become folders by name, each still is named after
  its film and moment ("Arrival (2016) 1.02.15.png"), and a still on
  several boards is copied into each. Beside them, "CloudStream
  Gallery.json" (format `cloudstream-gallery`, version 1) lists the boards
  and, for each still, its first file, film, episode, moment, tags,
  palette, credits, note (when it has one) and boards. The folder is useful in Finder as it is.
- **Import.** Images, folders of images (looked through, at most 2,000
  files; the result says when there were more) or an export folder, which
  only the 16 MB limit on its gallery file bounds. A plain image is copied in as a PNG, upright,
  loses its bars like a saved frame, and goes to Unsorted or the board it
  was imported to; the name of an old CloudStream screenshot ("Dark S1, E4
  12.34") gives its title, episode and moment, and any other name is the
  title. Such stills have nothing to play. An export folder brings back its
  boards, joining a board of the same name in the same place, and its
  stills with their tags, palettes, credits and notes; a moment past two
  days, which only a damaged file has, becomes 0; a still already in the
  gallery (by ID) is not copied again but is put on the export's boards.
  The gallery file's paths are read only inside the export folder.
- **Moving between Macs.** Export the whole gallery and import it on the
  other Mac. Stills keep their provider and moment, so Play from Here
  works where the provider is installed; downloads stay on the Mac that
  made them.
- **Credits.** In builds with a TMDB key, a still from a film or a series
  episode asks TMDB once for the director and the director of photography
  (the library's TMDB or IMDb ID when it has the title, else the same
  careful name match as the library's TMDB lookup). The still view shows
  "Directed by … · Shot by …" and the filter field finds stills by either
  name. A failed request is asked again the next time the still is
  opened; an answer, even an empty one, is kept.

### Redesign: one Gallery, collage boards and a still viewer

The first interface spread the gallery over a sidebar section (All Stills,
Unsorted and every top-level board) and showed a still in a sheet. It is
replaced by:

- **One sidebar row, Gallery.** Its page switches between Stills and Boards.
  Unsorted is gone as a place: the stills on no board are a filter (Boards:
  Not on a Board), and Export uses that filter to export them.
- **Boards as collage cards.** A card shows one large still and two small
  ones with "12 stills · 2 boards". The large one is the still chosen with
  Use as Board Cover (`GalleryBoard.coverStillID`, kept only while that
  still is on the board), then the newest stills on the board
  (`GalleryPolicy.collage`). A board with no stills of its own shows the
  newest from the boards inside it. Stills dropped on a card go onto that
  board, and a board dropped on another card takes its place among them.
- **A board is its own page**, with its path ("Gallery › Lighting ›
  Night"), the boards inside it as cards and then its stills. New Board
  sits in the toolbar.
- **Views like library pages.** Layout (Rows keeps each frame's shape,
  Columns stacks them, Grid gives every still one size), Group By (film
  with its poster, aspect ratio, month saved or tag), Sort (date added,
  film name, film year, moment in film, aspect ratio or colour, either
  way), filters (ratio, tag, kind, on a board or not) and a card size
  slider. `GalleryArrangement` does the filtering, sorting and grouping
  without SwiftUI. The Gallery page and each board remember their own
  view (`UserPreferences.galleryViewOptions`, keyed "all" or
  "board:<id>", for every profile's boards), and an unknown value falls back
  to its default. Deleting a board forgets its view and no other.
- **Colour sort** orders by the hue of a still's first clearly coloured
  swatch, red to violet, then grey stills light to dark, then stills with
  no palette.
- **The still viewer** covers the window on black, with the window's
  toolbar hidden. The arrow keys step through the stills in the order the
  page showed them, F or a double-click goes full screen (and leaving the
  viewer leaves full screen if the viewer entered it), I shows or hides
  the details, and Esc goes back. The title, moment and Play from Here sit
  in a bar that fades while the pointer rests. Play from Here from full
  screen opens the player in full screen.
- **The details panel** beside the viewer has labelled sections: Film,
  Moment, Credits, Frame (size, ratio, bars), Colours, Tags and Boards
  (each a link to the board), with the date saved, Use as Board Cover and
  Delete at the bottom. It stays hidden in full screen unless I is
  pressed.

### Fixes after the redesign, posters and exporting chosen stills

- **Images keep to their frames.** A filled image reports a size larger
  than the frame it fills, so a wide still pushed past grid cells and
  collage tiles. `StillImage` now draws the image in an overlay of its
  frame, and a board's collage places its tiles at fixed rectangles
  (`GalleryCollageLayout`: one large tile, two stacked beside it).
- **The viewer draws its own top bar** where the hidden toolbar was,
  ignoring the safe area, so full screen has no empty band. In a window the
  bar sits level with the traffic lights and stays shown; in full screen it
  fades. Decoded images are bounded by memory as well as by count.
- **Covers follow their stills.** Taking a still off a board, or deleting
  it, clears it as that board's cover. Views remembered for deleted boards
  are dropped.
- **Save Poster to Gallery.** Right-clicking a title (Home, Library, pages,
  search and discover results, or the title page's artwork) saves its
  poster as a gallery item of kind Poster (`TitleArtwork.poster`).
  The poster is fetched at the largest size its host is known to serve
  (TMDB's "original", IMDb-style images without their size suffix), then
  the address as given, through the same bounded loader as artwork, never
  from this Mac or the local network. Posters keep their borders, have no
  moment and nothing to play, sit with their film when grouped by film, and
  go on boards like stills.
- **Save Backdrop and Save Title Logo.** A title page's top had one menu,
  so it offered the poster wherever it was clicked. The backdrop's menu now
  starts with Save Backdrop to Gallery and the logo has its own, Save Title
  Logo to Gallery; each saves the picture the page shows, TMDB's stand-in
  logo included, by the poster's rules. The kinds are `TitleArtwork`, and a
  still of any of them remembers the title's poster. Cards show a logo
  whole on a dark ground, and its palette skips see-through pixels.
- **Exporting chosen stills.** ⌘-click picks a still and ⇧-click a run of
  them; while any are picked a click adds or removes one. A bar shows the
  count with Select All, Add to Board, Export and Done. Export Still… on a
  still's menu exports it, or all the picked stills when it is one of
  them, as one folder with their tags and credits and no boards.

### The viewer's full screen and zoom

- **Full screen is the viewer's own window.** Putting the main window in
  full screen kept its hidden title bar across the top, which took the
  clicks meant for the viewer's bar. F (or the bar's button) now opens a
  borderless window over the window's screen with the menu bar and Dock
  hidden (`StillPresentationController`); F or Esc goes back to the
  window, Back closes the still. A main window already in full screen
  shows the window on its space.
- **The bar stays clear of the title bar.** In a window the viewer reads
  the title bar's height from the safe area and puts its 56-point bar
  below it, with the details panel's first heading level with it.
- **Zoom.** An NSScrollView magnifies the still, as Preview's does:
  pinch, ⌘+ ⌘- ⌘0, the bar's zoom buttons, double-click (actual pixels,
  or fit again), drag or scroll to look around. Zoom runs from the fit to
  800% of actual pixels (`StillZoomMath`); a new still starts fitted, and
  the viewer decodes the full frame at its own size so every pixel shows.
- Going to another screen (⌘1, the Go menu) closes a still left open.

## Consequences

- A still's copy of the title does not follow later changes on the
  provider.
- Stills are per profile, like the rest of the library.
- The gallery's images take disk space that backups don't cover; an
  export is the way to keep a copy.
