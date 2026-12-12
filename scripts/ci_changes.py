#!/usr/bin/env python3
"""Decide whether a change needs the build and test jobs.

Reads changed paths, one per line, on standard input and prints `true` when
any of them can affect a build or a test, `false` when every one is
documentation only. CI uses it to skip the engine and Mac jobs for docs-only
pull requests; the ci-ok gate still reports, so nothing waits on a skipped
job.

An empty list prints `true`: when the change set is unknown, test it all.
"""
import fnmatch
import sys

# Paths that no build step or test reads. A path not matched here counts as
# code, so a new kind of file is tested until someone adds it to this list.
DOCS_ONLY = (
    "*.md",
    "docs/*",
    "LICENSE",
    ".github/ISSUE_TEMPLATE/*",
    ".github/FUNDING.yml",
)


def is_docs_only(path: str) -> bool:
    return any(fnmatch.fnmatchcase(path, pattern) for pattern in DOCS_ONLY)


def needs_tests(paths) -> bool:
    paths = [p.strip() for p in paths if p.strip()]
    if not paths:
        return True
    return not all(is_docs_only(p) for p in paths)


def main() -> int:
    print("true" if needs_tests(sys.stdin.read().splitlines()) else "false")
    return 0


if __name__ == "__main__":
    sys.exit(main())
