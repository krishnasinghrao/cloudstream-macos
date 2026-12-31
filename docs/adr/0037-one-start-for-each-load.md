# ADR-0037: a load starts once, and the log says what went wrong

**Status:** Accepted. 2026-12-28.

## Context

A log of 28 December 2026 showed a DASH link that opened and then had no picture
for 24 seconds, after which every other source in that player stayed silent too.
Only a source that loaded in the second player ([ADR-0033](0033-standby-player.md))
could still start. [ADR-0036](0036-streams-in-pieces.md) had put such links down to
how slowly they open. That was true, and it was the first of two faults.

Rebuilt with the app's mpv and FFmpeg on a server 250 ms away, at 3 and at 20 Mbit/s:

- On 25 December the player had learned to jump to a keyframe when an exact start
  took more than 1.5 seconds. The same day mpv 0.42 came in, which interrupts the
  reading that is under way when a jump arrives.
- FFmpeg's DASH reader answers an interruption with "here is a packet" and has none.
  Its caller asks again, without end. The player's reading thread never returns:
  one processor core stays busy, `stop` and the next `loadfile` wait for ever, and
  closing the player doesn't end it. Only quitting the app does.
- When a site refuses the pieces of a DASH stream, FFmpeg tries the next 100, one
  after another. After 45 seconds it had still not reported anything.
- When a manifest names one whole file for each quality, FFmpeg can't jump in it and
  reads from the start up to the place.

None of it was in an exported log: what mpv and FFmpeg say went to macOS's own log
only, and a source that the user left had no line at all. The player test set
played its DASH streams from the beginning, where nothing jumps.

## Decision

**A load has one start.** A stream with a position begins at the keyframe before it,
with the jump mpv makes as it opens (`start` with `hr-seek=no` for that file). The
second jump and its timer are gone. Files on this Mac, and a source that takes over
from a playing one, begin exactly. The user's own jumps stay exact.

**FFmpeg's DASH reader is repaired** (`scripts/media-patches/ffmpeg-dash-survives-a-jump.patch`):
an interruption ends the read, three failed pieces in a row (one, when the server
says "not allowed") end the stream with the server's reason, and one-file qualities
can be jumped in.

**The app's log holds what the player said** (`PlayerComplaints`), without addresses,
with every source that failed, was left waiting or showed its picture.

**A stop waits for 2 seconds of video**, as in the Android app, where it waited for 4,
and for 5 to 24 when the source looked slow. On a source slower than the video the
total is the same, in shorter stops; on an uneven one it falls from 8.1 to 5.2
seconds in 150.

**A start waits for 1 second only on a source that needs several connections**
([ADR-0030](0030-media-loader.md)). The player test set tried both others. The
Android app's way, a second for every start, made each one wait 0.2 to 0.9 seconds
more. With none, such a source stopped 0.4 seconds after its picture, and mpv
skipped more than a second of the video when it went on.

**Nothing predicts how long to pause.** The message took the last ten seconds, right
after a stop, for the whole film: on a source that lacked two minutes it said 72.

**The next episode opens ahead with its own headers**, five minutes before the end
instead of one, from links kept for 20 minutes instead of 3. It was refused when the
two links needed different headers.
mpv opens ahead with the options in force, so those are set when it is queued, and
no file carries FFmpeg options of its own any more (`demuxer-lavf-o`): the playing
one's reached the pieces of the next stream, and the next one's made mpv open it twice.

**The player test set starts streams in the middle**, plays a DASH stream made of
whole files, and has a server that refuses the pieces.

## Consequences

- Seconds to the first picture, resuming at 3:05 with 3 Mbit/s and 250 ms, before
  and now: a single file 3.1 and 2.7, HLS 5.6 and 4.1, DASH never and 6.5.
- The player test set, on GitHub's Macs, shows the same: DASH from 0:30 at 4 Mbit/s
  and DASH in whole files had no picture in 45 seconds before, and have one after
  10.5 and 0.9 seconds now. HLS from 0:30 went from 7.0 to 5.6.
- Resuming begins up to one keyframe distance early, mostly 2 to 10 seconds, also on
  a fast line. It did so before wherever a source was slow.
- The next episode of an HLS stream with other headers: a picture 0.1 seconds after
  the switch, before 2.2.
- Not proven on real sources: only that this is what the app did, and that it fits
  the log line by line. The next exported log shows it (`player.shown`,
  `player.left_waiting`, `said`).
