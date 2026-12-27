# ADR 0034: Our own text matching for extensions

Date: 26 December 2026. Status: accepted.

## Problem

Extensions compare titles with a library the Android app ships, `me.xdrop:fuzzywuzzy` 1.4.0, and are compiled against its class names. It is licensed under GPL 2 without "or later", which doesn't fit this app's GPL 3. Leaving it out would break those extensions.

## Decision

The engine has classes of its own under the same names (`engine/src/main/java/me/xdrop`), with the same public members and the same answers.

- They were written from the public signatures, from public descriptions of the scores, and from what the library answers when it is called. Its source was not opened and its code not decompiled. The `Levenshtein` in `library/` was not used either.
- Where several alignments of two texts are equally short, the partial scores depend on which one is taken. The right order was found by trying every order against the library's answers; only one fits them all.
- The library isn't a test dependency. `text-matching.json` holds its members and a sample of its answers, and `TextMatchingTest` compares ours with them. It also runs a DEX file that uses every member, as an extension does.

## Consequences

- Before the change, 820,300 pairs of texts with 14 scores each, 200,000 lists of edits and 20,000 lists of choices gave the same answers as the library.
- Three things differ on purpose. Asking for the best zero choices gives none instead of failing. Lower case doesn't depend on the Mac's language. An empty `EditOp` or `OpCode` can be printed.
- The names and answers are an interface, like the engine's `android.*` classes: nothing here calls them, extensions do.
- A fix must come from the library's behaviour or its documentation, never from its source.
