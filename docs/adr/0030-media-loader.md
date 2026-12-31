# ADR-0030: the app loads single files itself, and keeps minutes of them on disk

**Status:** Accepted. 2026-12-26.

## Context

Many video servers limit each connection. A 15 Mbit/s video from one that
gives 6 Mbit/s stood still for 30 of its first 45 seconds, on any line. mpv
and FFmpeg read a file over one connection and have no way to use more. FFmpeg
also ends at TLS 1.2 here (ADR-0028), and mpv keeps what it loads ahead in
memory, where minutes of 4K don't fit on a Mac with 8 GB.

## Decision

**`MediaLoader` reads single files** (MP4, MKV and the like from the internet)
with Apple's networking and hands them to mpv as a stream of the app's own
(`csmedia://`, `mpv_stream_cb_add_ro`). Everything else loads through FFmpeg as
before: HLS and DASH, live channels, split streams, the relay, servers on the
local network, a host that wants small requests.

- *One connection is the rule.* The loader knows how fast the video has to
  load (size over length) and measures how fast it does. Only a source that is
  slower gets more connections, five at most, and a host at most 12 requests
  in 30 seconds.
- *A refusal costs nothing.* Every request is open-ended. A piece further
  ahead takes over from the request before it only once it has delivered; when
  a host refuses, the requests that run just run on.
- *It learns.* A host that answers 429 or 403 is left at one connection from
  then on (kept as a hash, for 30 days). Where more connections break, or bring
  under a fifth more because the line is the limit, they go again, for ten
  minutes.
- *The place it left stays open for six seconds.* Files with their index at
  the end, and files whose picture and sound lie apart, are read back and
  forth without a new request each time.
- *It keeps the index of the last files* (amended 2026-12-31): up to four, 32 MB, in
  memory (`OpenedFiles`). Nothing of a film shows before its whole index is there: for
  two hours in one MP4 file about 3.6 MB, 9 seconds at 4 Mbit/s. A file of the same size
  that begins with the same 4 KB is the same one, whatever its link.
- *It steps aside.* A server without ranges, a playlist behind a file's
  address, an encryption that fails, a 403 at the start: the same load goes to
  FFmpeg, so nothing that played stops playing.
- *A slow source starts with a second more in hand.* Only when it needs more
  connections; every other video starts as soon as it can. Without it the
  sound output takes all there is at once, and the picture stops again right
  after it began.
- *Trouble stays hidden while there is video in hand.* A broken connection is
  made again; a link that expired is asked for once more. The file fails only
  when the player has run dry.
- *Timeline previews read through it too.* The start and the index of the file
  are there already, their own requests are small, and they wait while the
  video is out of data.

Request headers go to the file's own origin; another host that a redirect
leads to gets only those that are no secret (`shareableHeaders`). A redirect
to this Mac or the local network is refused. Certificates of video hosts stay
unchecked, for the reasons in ADR-0028.

**A single file is kept on disk while it plays, five to thirty minutes
ahead**, with mpv's `cache-on-disk`, when a tenth of the free space is 1 GB or
more, and never more than 6 GB. mpv takes the file's name away as soon as it is
made, so a crash leaves nothing behind either. Everything else stays in memory:
live channels, files with a key, and HLS and DASH, whose playlists can name a
key of their own. What mpv keeps is already unscrambled, and an unscrambled
copy of a protected stream never touches the disk.

Two patches to mpv (`scripts/media-patches`):

- a stream that comes from the app counts as a network stream. Without that,
  mpv plays on without data instead of waiting for it.
  And the stream lets go of its cancel callback before it closes, so a cancel
  at that moment can't reach what is gone;
- the cache file gives its space back once it was played. mpv only ever lets
  it grow, to the size of the whole film.

## Consequences

- Servers that speak only TLS 1.3 open for single files. Their streams in
  pieces still don't.
- The Mac's own proxy settings now apply to single files.
- The DNS setting doesn't reach the player, as before: it belongs to the
  engine, and a film shouldn't stop when the engine restarts.
- What plays differs by one path more. The player test set plays every clip
  and bad connection through the loader, and the fallback has tests.
