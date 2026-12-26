#!/usr/bin/env python3
"""Shows what library/ lacks from the Android app's newest release.

library/ is the Android app's extension library, brought up to the release
that the engine names as HOST_VERSION_NAME. This compares that release with
the newest one and lists the library files that changed in between, so the
next update starts from a list. Prerelease tags don't count: extensions are
built against releases.

It informs and never fails a build: without a network it says so and exits 0.
In GitHub Actions the result is also a notice on the run.
"""

import argparse
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
UPSTREAM = "https://github.com/recloudstream/cloudstream"
HOST_VERSION = Path("engine/src/main/kotlin/android/content/pm/PackageManager.kt")
OURS = Path("library/src/main/kotlin")
# The source sets that make up the JVM library; library/ keeps them in one folder.
SOURCES = [f"library/src/{name}/kotlin" for name in ("commonMain", "jvmCommonMain", "jvmMain")]
RELEASE = re.compile(r"refs/tags/v(\d+)\.(\d+)\.(\d+)$")


def git(*arguments, timeout=60):
    return subprocess.run(["git", *arguments], check=True, capture_output=True, text=True, timeout=timeout).stdout


def host_version(root):
    text = (root / HOST_VERSION).read_text(encoding="utf-8")
    match = re.search(r'HOST_VERSION_NAME: String = "(\d+)\.(\d+)\.(\d+)"', text)
    if not match:
        raise ValueError(f"{HOST_VERSION} has no HOST_VERSION_NAME")
    return tuple(map(int, match.groups()))


def newest_release(upstream):
    lines = git("ls-remote", "--tags", "--refs", upstream).splitlines()
    releases = [tuple(map(int, match.groups())) for match in map(RELEASE.search, lines) if match]
    if not releases:
        raise ValueError("no release tags found")
    return max(releases)


def name(version):
    return ".".join(map(str, version))


def changed_files(upstream, base, newest):
    """(status, path inside the library) for each library source changed between two releases."""
    with tempfile.TemporaryDirectory() as folder:
        # History and folders only; file contents are fetched if git needs them.
        git("clone", "--quiet", "--bare", "--filter=blob:none", upstream, folder)
        output = git("-C", folder, "diff", "--no-renames", "--name-status", "-z", f"v{name(base)}", f"v{name(newest)}", "--", *SOURCES)
    changes = []
    # With -z git leaves unusual file names as they are: status, path, status, path.
    fields = output.split("\0")
    for status, path in zip(fields[::2], fields[1::2]):
        source = next(source for source in SOURCES if path.startswith(source + "/"))
        changes.append((status, path[len(source) + 1:]))
    return sorted(changes, key=lambda change: change[1])


def report(root, upstream):
    """The message, and a line for each changed file."""
    base = host_version(root)
    newest = newest_release(upstream)
    if newest <= base:
        return f"library/ follows the Android app's newest release ({name(base)}).", []
    words = {"A": "new", "D": "removed"}
    lines = []
    for status, path in changed_files(upstream, base, newest):
        note = words.get(status, "changed")
        if status != "A" and not (root / OURS / path).is_file():
            note += ", not in library/"
        lines.append(f"{note}: {path}")
    return (f"library/ follows the Android app's {name(base)}; {name(newest)} is out and changes "
            f"{len(lines)} library file(s). See docs/Maintenance.md."), lines


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", type=Path, default=ROOT, help="the checkout to compare")
    parser.add_argument("--upstream", default=UPSTREAM, help="the Android app's repository")
    options = parser.parse_args(arguments)
    try:
        message, lines = report(options.root, options.upstream)
    except (OSError, ValueError, subprocess.SubprocessError) as failure:
        message, lines = f"The Android app's releases could not be compared: {type(failure).__name__}", []
    print(f"::notice title=Extension library::{message}" if os.environ.get("GITHUB_ACTIONS") == "true" else message)
    for line in lines:
        print(line)
    return 0


if __name__ == "__main__":
    sys.exit(main())
