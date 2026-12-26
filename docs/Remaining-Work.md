# Remaining work

What is left to do, open items only. A finished item is removed; the record of
it is in the commit history and the [changelog](../CHANGELOG.md).

## Parked

- macOS 14 and Intel support.
- The larger library updates (jsoup, Gson, Ktor).

## Licences

- **The app carries no licence texts.** It is GPL-3.0 and contains libraries whose
  licences ask for their text and copyright lines beside the program: mpv,
  FFmpeg, dav1d, FreeType, FriBidi, HarfBuzz, libass, uchardet, libplacebo and the
  engine's packed libraries (the Java runtime brings its own). Collect them when
  the media stack is built, put them into the app and show them from About.
- **`fuzzywuzzy` and `nanojson`** still need a person: see
  [Dependency-Review.md](Dependency-Review.md#licences).

## Needs the maintainer's Mac or network

- **Live channels.** Play two or three real live channels for at least an hour
  each, one of them through the relay (a provider whose links carry cookies),
  pull the network once, and check the log for `player.live_recovery`
  ([ADR-0022](adr/0022-live-playback.md)).
- **Links that carry the provider's cookies** play through the engine's relay.
  Confirm playback and seeking on two or three extensions;
  `relay.manifest_refused` or `relay.upstream_failed` in `daemon-stdout.log`
  would point at it.
- **Delete CloudStream.** One real run on a spare macOS account: install the
  DMG, use it briefly, run Settings ▸ General ▸ Delete CloudStream…, then check
  that the README's list of locations is gone
  ([ADR-0023](adr/0023-delete-cloudstream.md)).
- **First frame on cold starts.** Take the numbers after a few days' use with
  `scripts/start_report.py`, which reads `player.start` in `client.log`. The
  target is 2 to 4 s; before 1.2.0 the median was 15.3 s.
- **Why challenges fail.** Read the `solve.finished` outcomes on a current
  build: 120 of 122 attempts timed out on 8 to 10 December, against 119 of 123
  cleared in October. Since 1.7.0 the `page` field says whether the site showed
  a check at all.
- **TLS handshake failures on some hosts.** The failure's causes are recorded;
  finding the reason needs the maintainer's network.
- **Mac-only checks.** The stall policy under Network Link Conditioner, the
  keychain lock check, and the UI tests once with the Mac idle.
- The interactive list in [qa-ui-checklist.md](qa-ui-checklist.md), as you come
  across those screens.

## Extension compatibility, only if an extension needs it

- Decide which missing Android UI classes to provide, from the numbers of
  `scripts/catalog_compat_run.py --wiki` (11 December: of 765 extensions 537
  install, 219 searches answer, 113 link requests return links).
- A native adapter for configuration the Extension Settings sheet cannot
  handle: sign-in, custom servers, or settings stored outside
  SharedPreferences.
- Page-resolved links on a real JavaScript-heavy site have not been confirmed.
- Method handles and inherited value-class members, APIs reached only by
  reflection, and extensions that look up another extension's providers.

## How to verify a change

- Build the app (`make build`) and use the built app, not only the test suites.
- Search, open a title and load links on two or three extensions you use.
- Check `~/Library/Logs/CloudStreamMac/daemon-stdout.log` for `worker.killed`,
  `worker.crashed` or `daemon.recovery` from that session.
