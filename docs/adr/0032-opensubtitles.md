# ADR-0032: subtitles from OpenSubtitles.com

**Status:** Accepted. 2026-12-26.

## Context

Many sources bring no subtitles, or none in the user's language. Until now the
only help was a file the user had found themselves. OpenSubtitles.com lets an
app search for free with one key for the whole app, and allows a few downloads a
day for each address, or more with the user's own free account.

## Decision

**A search the user starts**, in the player's subtitle menu and on a downloaded
video. The picked file is attached exactly like one the user adds by hand.

- **Their terms decide the shape.** One key, inside the app, from a repository
  secret; users are never asked for one. The User-Agent names the app and its
  version. At most four requests a second. A sign-in's token is reused for the
  day it lasts. "Subtitles provided by OpenSubtitles.com", with a link, stands
  wherever subtitles are searched, in the settings, the About window and the
  README. A file is fetched only for the user who asked for it.
- **No key, no feature.** A build without the key shows none of it.
- **By number first.** An IMDb or TMDB number, for an episode its series' number
  with season and episode; a name only when there is none or it finds nothing.
- **Order:** the user's languages, then likeness of the release name to what is
  known of the video (disc or web release first of all, since these start at
  different moments), then trust and downloads. Machine-made ones are marked and
  come last.
- **A download is precious.** A request that may have arrived is never sent
  again by itself, unlike a search. An address already paid for is used again
  after a broken transfer. A file is kept for its film or episode and comes back
  with it, also after a change of source, until the user picks another track.
- **The automatic search is off by default** and needs the user's account: once
  for each film or episode, only when the source has none of the wanted languages
  after ten seconds, only a match that is certain, never past the day's limit.

## Consequences

- Without an account five downloads a day must do, for everyone behind the same
  address together.
- After each update of an ad-hoc signed build, macOS may ask before the app
  reads the account from the Keychain. The app reads it only for a download
  or in the subtitle settings, never at launch.
- Providers that number anime by season differently from OpenSubtitles may find
  nothing; title, season and episode can be changed in the window.
- Subtitles aren't matched by the video's checksum: a stream has none at hand.

**Amended 31 December 2026:** each profile has a folder of its own for its files.
It goes with the profile, and when all of its history is cleared.
