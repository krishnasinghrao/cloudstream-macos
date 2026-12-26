# ADR 0029: Stand-ins for missing parts of Android

Date: 25 December 2026. Status: accepted. Builds on [ADR 0017](0017-extension-runtime-profile.md).

## Problem

The JVM refuses a class when a type it names is missing. Extensions name much of Android that the Mac has no use for: settings screens, dialogs, captcha windows. One such mention could stop a whole extension, or the class that finds its videos. A static scan of 2,712 public extensions (no extension code was run) found a refused class on the way to start-up or to a source in more than a third of them. Writing every type by hand doesn't end: the extensions name about 1,500 that the engine lacks.

A second group failed for another reason. DEX 037 and later becomes Java 8 classes, which the JVM accepts only with stack frames, and those were not written. R8, which most extensions are built with, also leaves code that Android accepts and the JVM doesn't.

## Decision

Missing types and members are filled in when an extension is translated (`StandIns`), after the host adaptation and over all its DEX files together.

- A missing type becomes an empty class of the right kind and parent (`host-types.txt`), with only the members the extension uses. A missing member of a type the engine has is called through one generated class.
- What only draws, lays out or announces does nothing, and answers null, zero, false, an empty array or the object itself. Anything else throws `MissingPartException`, which names the member and is logged once.
- A check of the app's signature is never answered. Those members stay linkage errors, which an extension's `catch (e: Exception)` doesn't swallow.
- Only names the bytecode refers to are filled in, so an extension that asks whether some other class exists still gets a true answer.
- Code loading (`dalvik.*`) is never filled in. An extension whose start-up or provider code needs it, or the repository manager, is refused at install as before. A mention of the repository manager elsewhere no longer stops the rest.
- The capability report lists everything filled in, and whether it does nothing or fails by name.
- Stack frames are computed for DEX 037 and later. Constructors that R8 removed are added again.

Parts that extensions rely on for real stay hand-written in `engine/src/main/kotlin/android`: files, preferences, caches, network state, HTML to text, the WebView. `Settings.Secure.ANDROID_ID` is a random number for each extension and says nothing about the Mac.

## Consequences

- An extension that loads isn't an extension that works: a source behind a captcha window still finds nothing. The error now says why.
- Code that tests for a class it also refers to directly now finds one.
- The generated classes are part of the cached JAR and covered by its digest, so a start costs nothing extra.
- A new type in Android needs nothing here, unless it has a parent that matters to the verifier. Then it gets a line in `host-types.txt`.
