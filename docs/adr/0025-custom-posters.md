# ADR-0025: posters the user chooses

**Status:** Accepted. 2026-12-19.

## Context

Some titles in the library showed no poster, and others showed one the user
didn't want. A title's poster was copied from its provider once, when the
title was first saved, and never filled in later: a title saved while its
provider showed no poster stayed blank even after its details loaded. There
was no way to choose another poster.

## Decision

**Change Poster…** sits in every right-click menu that shows a title's
poster (library, pages, Home shelves, search and browse results, Continue
Watching, History) and on the artwork of the title's page. **Use Default Poster**
appears there once a poster has been chosen.

The picker offers, in one sheet:

- every poster TMDB has for the title (`/movie|tv/{id}/images`, all
  languages), most liked first, with a language filter that includes "No
  Text". The title is matched by the same rules as the background fill
  (`TMDbMetadataClient.lookup`); builds without a TMDB key say so.
- the posters and backdrops of the title's other sources (ADR-0020),
- the profile's Gallery stills (ADR-0024), the title's own first,
- an image file, an image or file on the clipboard, an image link, or an
  image dragged in.

An image not within 3% of 2:3 is cropped by the user (drag to move, slider
to zoom) before it is kept. Posters already 2:3 are kept whole.

### Storage

`StoredMediaItem` gains `customPosterRef`, `customPosterSourceURL` and
`customPosterUpdatedAt` (additive, lightweight migration). The reference is
`cloudstream-poster:<UUID>`; the image is kept as a JPEG (longest side 2000
px, quality 0.92) in `Application Support/CloudStream/Posters/<store>/`,
outside the artwork cache, which prunes. `ImageCache` reads these
references from that folder, so every artwork view shows them like any
other address. A new choice gets a new UUID, so no view shows a stale copy.

A title with no saved row gets one outside the library (watch status none),
so a poster chosen from search shows wherever the title does. A merged
source's poster is stored on its title; merging keeps a source's chosen
poster when the title has none, and when another source comes to front the
title the poster goes with it (the one chosen last, if both have one).
Provider and TMDB refreshes never touch the chosen poster, only `posterURL`
beneath it. Clearing the watch history keeps the row of a title with a chosen
poster, as it does for a title on a page or one with merged sources.

`LibraryStore.customPoster(forItemID:)` answers from a map rebuilt once per
library version; views read it through `displayPosterURL(for:)`.

### Backups and other Macs

Backup items gain `customPoster`, `customPosterSourceURL`,
`customPosterUpdatedAt` and `customPosterImage` (optional; older apps ignore
them). A poster from a public https address (TMDB, a link) travels as that
address; a restore on a Mac without the file downloads it again and points
the title at the new copy. A poster from a file, a paste, the clipboard or a
Gallery still travels as a smaller JPEG copy (1200 px, quality 0.85, written
beside the poster when it is chosen). Copies are capped at 36 MB per backup,
inside the 64 MB backup limit; posters past the cap are left out of that
backup, and so are the largest ones if the file still wouldn't fit (ADR-0012).
A merge restore keeps the newer of two chosen posters, does not bring back one
that was reset after the backup, and never clears one.

Files no title points to are removed when a profile store opens and after a
restore, except files written in the last ten minutes (a poster is written
before its title is saved). Nothing is removed when the titles can't be read.
A deleted profile's poster folder goes with it.

### Save Poster to Gallery

Save Poster to Gallery (ADR-0024) saves the chosen poster when there is
one. A poster taken whole from a public address is fetched there at its
largest size (`GalleryPolicy.posterCandidates`); any other, or when that
fails, is saved from the kept copy. A cropped image keeps no source address,
since the address shows the uncropped image: backups carry its copy.

### Missing default posters

`absorbMetadata` now fills an empty `posterURL` (and `bannerURL`) from the
details being absorbed, and the TMDB step fills an empty `posterURL` with
TMDB's main poster. The background fill asks the provider again, once a
week, for titles still without a poster.

## Consequences

- Chosen posters are per profile, like the rest of the library.
- A poster from a provider address that needs the provider's headers is
  stored with no source address, so backups carry its copy.
- History rows show the chosen poster but have no Change Poster item.
