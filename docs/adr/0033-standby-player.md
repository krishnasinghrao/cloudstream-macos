# ADR-0033: a second player gets the next source or quality ready

**Status:** Superseded by [ADR-0038](0038-one-source-at-a-time.md). 2026-12-31. (Accepted 2026-12-26.)

## Context

Every change of source was a reload: the picture went away, the next source was
opened, and only then it turned out whether it was any better. So the player
waited long before it gave a source up, 10 seconds for one that stayed silent
at the start and 25 for one that stood still, and each wrong guess cost that
again.

HLS streams in several qualities had the same fault inside one stream. mpv
opens every quality in the playlist before it shows anything and stays with the
one it started. On a 6 Mbit/s line the first picture of a two-quality stream
took 9 seconds, and 29 of the first 45 were spent waiting.

## Decision

**A second `MetalVideoView` loads behind the one that plays**, paused, with a
small buffer. `PlayerStageView` holds both. What the second one reports is
recorded, and when it takes over the view model hears it as though the load had
been its own, so tracks, chapters and saved positions need no second path. Then
the first one is closed. There is never a third.

It is used four times:

- *Starting.* A source that hasn't opened after 4 seconds (8 when data arrives
  or a stream in pieces is on its way, [ADR-0036](0036-streams-in-pieces.md)) gets company, first of the same quality. The first picture wins. Another
  quality wins only once the first source is given up. At most three sources in
  one start. Never for a source the user picked.
- *A source that stands still.* The limits for leaving one stay as they were (25
  seconds at once, 30 of two minutes) and so does the setting that forbids it.
  Its successor gets ready earlier, and takes over before those limits only when
  it has loaded faster than the video plays while the first still stands still.
  It doesn't load early beside a source that still sends half of what it plays,
  or where the line is what is slow, and not again after it took too long once.
- *A source that is running dry* gets a successor before the picture stops.
  mpv goes on reporting the last speed while its reader waits for a dead host,
  so three seconds without a new packet count as no speed at all.
- *Another quality of the same stream.*

A host that failed to deliver goes to the end of the order for five minutes. A
link that is gone or refused says nothing about its host.

**The app chooses the quality of an HLS stream, not mpv.** It reads the
playlist, times the first piece of the best quality for at most 0.8 seconds,
and hands mpv a playlist with only the quality that needs at most 70% of that
speed. It is a `data:` address, so nothing is written or served. A higher
quality is loaded in the standby player once the line has proven fast enough for
it, a lower one before the video in hand runs out. After a step down it waits
before it goes up again. Changing quality is not changing source: it happens
under every setting, except while the user has picked a quality.

Playlists it can't read, streams with one quality, live channels, protected
streams and streams through the relay load as before: a live channel could not go
up again, since its place in the stream is not the same in two players.

## Consequences

- For a few seconds two videos load over one line. So the second one loads
  little, and nothing starts one while the first still delivers well.
- Two decoders and two pools of pictures exist for that time, about 100 MB more
  at 1080p.
- On a line hardly twice as fast as the lowest quality the picture may stop once
  just after it began. Holding every such start back cost more than it gained.
- A source or quality change can be tested without a screen: `PlayerStage` is a
  protocol, and the player test set measures the gap in the picture.
