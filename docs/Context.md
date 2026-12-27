# Context: what the app is and why

## In short

CloudStream for macOS plays, downloads and organises video on Apple silicon
Macs. It has no video source of its own. People add sources by installing
extensions, the same `.cs3` files that the open-source Android app CloudStream
uses.

## Why it exists

The Android app's sources live in extensions that its community writes and keeps
up to date. On a Mac they needed an Android emulator: a second operating system
in memory and an interface made for touch. The Android project's own desktop
target was only a skeleton when this project began, and most of the Android app
can't move to a desktop as it is.

[Suwayomi](https://github.com/Suwayomi) had solved the same problem for a manga
reader: keep the engine that runs the extensions, let it work as a local
service, and put an interface of its own in front. CloudStream for macOS does
that for video.

## What it is made of

- **A Mac app**, not a port of the phone's screens: Swift 6, SwiftUI and
  SwiftData, with a player built on mpv and Metal.
- **A local engine** on a bundled Java 17 runtime. It fetches repositories,
  translates extensions and runs each in a sandboxed process.
- **The Android app's extension library**, built for the Mac, so extensions find
  what they were compiled against.

[Architecture](Architecture.md) describes how they work together.

## What guides decisions

1. **The person's Mac and data come first.** An extension is code from someone
   else. It runs in a sandbox, reaches the internet only through the engine, and
   never reaches the local network or the person's files. Nothing about the user
   is collected, and the library stays on the Mac ([Security](Security.md)).
2. **Extensions work as published.** The app follows the interface of the
   Android app instead of asking authors for a Mac version. When a source
   changes, its extension is updated, not this app.
3. **It feels like a Mac app.** Keyboard, menus, windows, tabs, media keys and
   Spotlight behave as elsewhere ([Design](Design.md)).
4. **No lost features and no lost quality.** A change that makes something
   faster doesn't make the picture worse or take an option away.
5. **It says what it doesn't know.** Budgets that were never measured are marked
   so ([Rules](Rules.md)), and what is missing is listed
   ([Remaining work](Remaining-Work.md)).

## What it isn't

- A streaming service, a catalogue or a host. It ships no extension and names
  none, and the maintainers have no part in any ([Disclaimer](../DISCLAIMER.md)).
- An official client of the Android project.
- A signed product: releases are community builds without an Apple Developer ID
  ([Maintenance](Maintenance.md), "Releasing").
