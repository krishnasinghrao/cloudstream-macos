# ADR-0036: streams in pieces open with fewer requests

**Status:** Accepted. 2026-12-27.

## Context

A log of ten days with real sources (17 to 27 December 2026) showed what the
test servers had not:

- All seven DASH links were given up as silent after 10 seconds. The last two that
  had opened, days before, needed 7.6 and 8.2.
- From 25 December on starts took about twice as long, first on 1.5.0, whose
  player had been quick until then. The line or the sources had become slower, to
  about 4 Mbit/s at times. Going back to an older player would not have helped.
- 1.7.0 then loaded a second source beside a slow one 28 times in a day, over the
  same line.

Rebuilt on a server with 200 ms for a round trip, a DASH stream with four
qualities and two sounds took 16 seconds to its first picture at 5 Mbit/s, and
stopped twice in the next 44. FFmpeg opens each of the six one after the other,
with two requests and two new connections. Its HLS demuxer can keep a connection,
but since FFmpeg 9.0 not under mpv.

## Decision

**Two patches to FFmpeg** (`scripts/media-patches`):

- `ffmpeg-dash-starts-sooner`: `best_only` opens the best quality, which is the one
  that played anyway, and the best version of each sound. A connection carries the
  next request.
- `ffmpeg-hls-keeps-its-connections`: the same for HLS, as before FFmpeg 9.0.

Downloads and players outside the app don't use `best_only`.

**A stream on its way gets 20 seconds** before another source takes its place,
and 8 before one loads beside it. It is on its way when its host has answered;
for DASH nobody can tell, so it always counts.

**A second source leaves the line alone** while the first still sends half of what
it plays ([ADR-0033](0033-standby-player.md)).

**The player test set has such a server**: far away, 4 Mbit/s, with a header it
insists on.

## Consequences

- The rebuilt DASH stream shows its picture after 4.6 seconds and doesn't stop. A
  minute of HLS at 2 Mbit/s loads in 16 seconds instead of 35 at 20 Mbit/s, in 31
  instead of 44 at 5. In the player test set, on a Mac at 4 Mbit/s, DASH went from
  15 seconds to 6.5, and what either stream stood still in 45 seconds from 13 and
  16 to 6 and 7.
- Both still stop once near the start there. At 0.4 seconds a request, pieces of
  two seconds arrive hardly faster than they play. FFmpeg could ask for the next
  piece early (`http_multiple`), but that takes from the piece that is needed first
  and doubles the requests a host sees at once.
- Every sound of a DASH stream is still opened before the first picture. Each costs
  a connection and two requests, and mpv has no way to add one later.
- A dead DASH link costs 20 seconds instead of 10 when nothing else is ready.
- A server that closes its connections without a word costs nothing: the next
  request goes over a new one, as before.
