# ADR-0028: a test set for the player, and what mpv 0.42 may not change

**Status:** Accepted. 2026-12-26.

## Context

A change to the player, mpv or FFmpeg was judged by unit tests and by hand.
Trials that played real formats and bad connections ran on throwaway branches,
so the next change started without their numbers. The player still used mpv
0.41 and FFmpeg 9.0.3 because nobody could say what newer ones would break.

mpv 0.42 (3 November 2026) brings three defaults that reach users:

- it can load over libcurl instead of FFmpeg;
- it checks the certificates of video hosts;
- it lists only the sounds and subtitles of the chosen quality of a stream.

## Decision

**The player test set** (docs/Maintenance.md) plays generated clips, bad
connections and starts with the app before and after a change, on GitHub's
Macs, for every pull request that touches the player or its media stack. It
stands on the app's own player view, so it measures the options and the drawing
the app really uses. A change that stops something from playing, or is clearly
worse, doesn't merge.

**mpv 0.42.0, FFmpeg 9.1 and libplacebo 7.387.0** replace 0.41.0, 9.0.3 and
7.360.1. The test set played the same on both (26 December 2026, two of
GitHub's Macs): 44 of 46 clips, the other two being files that nothing can
play, and every number within what the same player differs by from one Mac to
the other. The app grows by 0.5 MB, to 159.6 MB. The patch for a sound that
begins after its picture stays, since 0.42 doesn't have the fix, and a second
one lets 0.42 build without Vulkan.

**Loading over libcurl stays out** (`-Dlibcurl=disabled`), although macOS
brings libcurl along and it would open servers that speak only TLS 1.3.

- mpv lets libcurl follow a redirect from HTTP to FTP. The list of protocols
  that the app gives FFmpeg (docs/Security.md) is asked about the pieces of a
  stream, never about a redirect.
- The app's retry rules don't reach it. A server that answers 503 once and
  works a moment later ended the video in a trial; with FFmpeg it plays. A
  connection that breaks for good looks like the end of the video.
- On the bad connections of the test set it was no faster.

**Certificates of video hosts stay unchecked** (`tls-verify=no`), as they were.
Checking them would stop sources that play today, and would protect little:
many videos come over plain HTTP, and a stream with credentials never goes to
its host directly but through the engine's relay, which checks.

**Every sound and subtitle of a stream stays in the menus**
(`flatten-editions=yes`), also when only another quality of it offers one.

## Consequences

- A player change needs two more Mac jobs, about half an hour side by side.
- GitHub's Macs draw without a graphics chip. The set can't say how smooth 4K
  is on a real one.
- Servers that speak only TLS 1.3 still don't open. FFmpeg uses Apple's older
  Secure Transport here, which ends at TLS 1.2. The way out is a loader on
  Apple's own networking, not libcurl.
