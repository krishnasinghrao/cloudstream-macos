# ADR-0038: one source at a time

**Status:** Accepted. 2026-12-31. Supersedes [ADR-0033](0033-standby-player.md).

## Context

The player had grown rules that watched the download and acted by themselves: a
second player loaded another source beside a slow one, a count of stops moved the
video to the next source, and another watch went up and down in quality. They worked
on the test servers. On real ones they made the case they were written for worse:

- A second source loads over the same line. On one day the log had 28 of them beside
  a first source that was only slow ([ADR-0036](0036-streams-in-pieces.md)).
- mpv's speed over the last seconds says little about the next minutes, so the guess
  about source or line was often wrong, and each wrong one cost a new start.
- The rules had to know about each other. Seven of them could change what plays, and
  most repairs since 1.4.0 were to cases that one had made for another.

The Android app has one player, takes the next source when one fails, and leaves the
rest to the person watching.

## Decision

**One player, one source.** The next one plays when a source fails, when its stream
isn't open after 10 seconds (20 for a stream in pieces that is on its way), when it
holds something shorter than the video, or when a waiting video gets nothing at all
for 20 seconds. A source that is only slow stays. The user can pick another one, or a
lower quality.

**The quality of a stream is chosen once**, before its first picture, from the
measured speed of its host. The menu opens the stream anew at the same place, with the
list of qualities already in hand, exactly where it was. A quality that can't be loaded
goes back to the stream.

**A host that didn't deliver is asked last** for the rest of the session. No link is
left out: what a failure jumps over is still untried.

**The buffer follows the video alone:** one minute in memory (128 MiB at least, an
eighth of the Mac's memory at most), ten minutes where a file is kept on disk.

The setting "When a source keeps buffering" is gone. A backup that still has it can
be restored; the value is skipped.

## Consequences

- About 1,500 lines of the app and 1,000 of its tests are gone, among them the second
  player and everything that kept two of them in step.
- A dead first source costs 10 seconds, where a second one showed after 4 to 8.
- A change of quality is a short pause, where it had none.
- On a line that becomes slower than the quality chosen at the start, the video stops
  until a lower one is picked.
- The player test set compares each run with the older player. Where the rule changed
  on purpose, `clips.json` gives the entry limits of its own (`most`).
