# ADR-0031: downloads of encrypted streams stay encrypted

**Status:** Accepted. 2026-12-26.

## Context

Some sources send a stream encrypted (CENC) and hand the player its key in the
link (ClearKey). The player has used that key since such links were taken in,
but a download was refused: the saved file would have been scrambled with
nothing to open it.

## Decision

**One ffmpeg run reads the stream with the source's key and writes it encrypted
again with the same key.** The pictures and sound pass through memory only. There
is no unscrambled copy, not even a temporary one, and no option for one.

**Only a key that the source itself hands to the player.** Nothing fetches,
guesses or breaks a key of a protected service.

- **MP4 only.** ffmpeg writes no other container encrypted. Where a stream
  doesn't fit into MP4, the next source is tried; there is no fallback to
  Matroska, and `ffmpegArguments` refuses to build a run that would write the
  stream any other way.
- **Never the direct file path**, even for a single file that could be copied as
  it is: a wrong key would go unnoticed until the video is played.
- **Checked before it counts as finished:** every picture and sound track must be
  there and marked as encrypted, and in at least one of four places a picture and two
  seconds of each sound track must decode with the key.
- **Last choice.** A source without a key comes first, since its file plays
  anywhere, unless the user picks the encrypted one.
- **The key is a file of its own**, owner-only, one per download
  (`DownloadKeys`). Not in the downloads store: the app copies that store before
  a migration and before an AI client changes the library. Not in the Keychain:
  it asks for permission again after each update of an unsigned build, and a
  video on a plane would wait for that. ffmpeg reads this same file.
- **The key never stands in an argument.** ffmpeg can read the value of its own
  options from a file (`-/name file`), but not of a demuxer's. A patch of ten
  lines adds that (`scripts/media-patches`). The alternative without a patch, a
  concat script with `option` lines, loses the stream's duration, and with it
  the progress and the check for a video that broke off.
- **A second patch encrypts AC-3 and E-AC-3 sound.** ffmpeg writes these two
  open while marking the track as encrypted; the review of this change found it.

## Consequences

- A file moved to another player, or to another Mac without its key, doesn't
  play. The downloads list and the player's menu say so.
- Deleting the app's data makes such files unreadable.
- Tried with FFmpeg 9.1 on generated streams: one file, separate sound, DASH and
  HLS with MP4 pieces; H.264, HEVC, VP9 and AV1; AAC, AC-3, E-AC-3, DTS,
  MP3, Opus and FLAC. The files had the source's pictures, none held a piece of
  its open sound, and one over 4 GB opened everywhere. Real sites weren't tried.
- TrueHD sound doesn't go into an MP4, and ALAC and PCM sound can't be read back
  from an encrypted one, so such sources are refused.
- A stream with a different key for each track is refused too: a link carries
  one key.
- A development build that uses Homebrew's ffmpeg lacks the patch, so such
  downloads fail there; the key still stays out of the arguments.
