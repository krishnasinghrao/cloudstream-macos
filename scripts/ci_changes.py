#!/usr/bin/env python3
"""Decide whether a change needs the build and test jobs.

Reads changed paths, one per line, on standard input and prints `true` when
any of them can affect a build or a test, `false` when every one is
documentation only. CI uses it to skip the engine and Mac jobs for docs-only
pull requests; the ci-ok gate still reports, so nothing waits on a skipped
job.

With `--player` it prints `true` when the change can affect how videos play,
which is when CI runs the player test set (docs/Maintenance.md).

An empty list prints `true`: when the change set is unknown, test it all.
"""
import fnmatch
import sys

# Paths that no build step reads, and no test but the script tests, which run
# on every change. A path not matched here counts as code, so a new kind of
# file is tested until someone adds it to this list.
DOCS_ONLY = (
    "*.md",
    "docs/*",
    "LICENSE",
    ".github/ISSUE_TEMPLATE/*",
    ".github/FUNDING.yml",
)

# What the player test set plays through: the native player's view, the media
# stack it is built on, the model that picks and changes the source, and the
# set itself. The controls around the picture aren't part of it; the unit
# tests cover those.
PLAYER = (
    "client/Sources/UI/Player/MetalVideoView.swift",
    "client/Sources/UI/Player/Mpv*.swift",
    "client/Sources/UI/Player/ScrubPreview*.swift",
    "client/Sources/PlayerSupport/*",
    "client/Sources/ViewModels/PlayerViewModel.swift",
    "client/Sources/Services/Playback/*",
    "client/Sources/Services/Downloads/DownloadPolicy.swift",
    "client/Tests/PlayerSetTests.swift",
    "scripts/build_media_stack.sh",
    "scripts/media-patches/*",
    "scripts/media-build-requirements.txt",
    "scripts/bundle_media.sh",
    "scripts/player-set/*",
    "scripts/run_player_set.sh",
    ".github/workflows/player-tests.yml",
)


def is_docs_only(path: str) -> bool:
    return any(fnmatch.fnmatchcase(path, pattern) for pattern in DOCS_ONLY)


def needs_tests(paths) -> bool:
    paths = [p.strip() for p in paths if p.strip()]
    if not paths:
        return True
    return not all(is_docs_only(p) for p in paths)


def needs_player_set(paths) -> bool:
    paths = [p.strip() for p in paths if p.strip()]
    if not paths:
        return True
    return any(fnmatch.fnmatchcase(p, pattern) for p in paths for pattern in PLAYER)


def main() -> int:
    decide = needs_player_set if sys.argv[1:] == ["--player"] else needs_tests
    print("true" if decide(sys.stdin.read().splitlines()) else "false")
    return 0


if __name__ == "__main__":
    sys.exit(main())
