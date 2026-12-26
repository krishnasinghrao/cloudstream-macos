#!/usr/bin/env python3
"""Says what this machine can build and test, what is missing and how to get it.

    make doctor                 everything
    make doctor NEED=engine     fail unless the engine can be built and tested
                                (scripts, engine, app or commits)

It installs and changes nothing. It opens a connection to the four servers
Gradle downloads from, to see whether this machine may reach them.
"""
from __future__ import annotations

import argparse
import os
import platform
import re
import shutil
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MAC = sys.platform == "darwin"
XCODE = Path("/Applications/Xcode.app/Contents/Developer")
IDENTITY = "Anonymous Contributor <anonymous@cloudstream-macos.invalid>"
GRADLE_HOSTS = {
    "services.gradle.org": "https://services.gradle.org/versions/current",
    "repo.maven.apache.org": "https://repo.maven.apache.org/maven2/",
    "dl.google.com": "https://dl.google.com/dl/android/maven2/index.html",
    "jitpack.io": "https://jitpack.io/",
}
AREAS = {
    "scripts": ("Scripts and documents", "make test-scripts"),
    "engine": ("Engine and extension library", "make test-library test-engine"),
    "app": ("The app (needs a Mac)", "make build, make test-client, make test"),
    "commits": ("Commits", "git commit, git push"),
}


def output(*command) -> str:
    try:
        done = subprocess.run(command, capture_output=True, text=True, cwd=ROOT, timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        return ""
    return (done.stdout + done.stderr).strip() if done.returncode == 0 else ""


def version(text: str) -> tuple:
    match = re.search(r"\d+(?:\.\d+)*", text)
    return tuple(int(part) for part in match.group().split(".")) if match else ()


def java_version() -> str:
    # A line about JAVA_TOOL_OPTIONS may come first.
    home = os.environ.get("JAVA_HOME")
    java = str(Path(home, "bin/java")) if home else "java"  # as gradlew picks it
    return next((line for line in output(java, "-version").splitlines() if " version " in line), "")


def reachable(url: str) -> bool:
    try:
        with urllib.request.urlopen(urllib.request.Request(url, method="HEAD"), timeout=10):
            return True
    except urllib.error.HTTPError:
        return True  # it answered
    except (OSError, ValueError):
        return False


def scripts_checks():
    found = platform.python_version()
    yield sys.version_info >= (3, 9), f"Python {found}", "install Python 3.9 or newer"
    yield bool(shutil.which("git")), "git", "install git"
    yield None if not shutil.which("shellcheck") else True, "shellcheck (optional)", \
        "brew install shellcheck, or apt-get install shellcheck: checks shell scripts"


def engine_checks():
    if MAC:
        yield True, "JDK 17 (make fetches the project's own)", ""
    else:
        found = java_version()
        yield version(found.replace("1.8", "8"))[:1] == (17,), f"JDK 17 ({found or 'no java found'})", \
            "install Temurin or OpenJDK 17 and set JAVA_HOME to it"
    blocked = [host for host, url in GRADLE_HOSTS.items() if not reachable(url)]
    yield not blocked, "the servers Gradle downloads from", \
        f"allow {', '.join(blocked)} in this environment's network settings; without them, let CI build and test"


def app_checks():
    if not MAC:
        yield False, "a Mac with Apple silicon", "none needed: push your branch, and CI builds and tests the app on a Mac"
        return
    yield platform.machine() == "arm64", "Apple silicon", "the app is built for Apple silicon only"
    yield version(platform.mac_ver()[0]) >= (15,), f"macOS {platform.mac_ver()[0]}", "update to macOS 15 or newer"
    # Tests start tools through the selected Xcode, whatever DEVELOPER_DIR says.
    selected = output("env", "-u", "DEVELOPER_DIR", "xcodebuild", "-version")
    found = selected if version(selected) >= (26,) else output("env", f"DEVELOPER_DIR={XCODE}", "xcodebuild", "-version")
    yield version(found) >= (26,), found.splitlines()[0] if found else "Xcode", \
        "install Xcode 26 or newer and open it once; if you have it, select it: sudo xcode-select -s /Applications/<its name>.app"
    if version(found) >= (26,) and found != selected:
        yield False, "Xcode is selected", f"sudo xcode-select -s {XCODE.parents[1]}"
    yield bool(shutil.which("xcodegen")), "xcodegen", "brew install xcodegen"
    own = (ROOT / "client/build/media-stack/lib/libmpv.2.dylib").exists()
    brewed = Path("/opt/homebrew/bin/ffmpeg").exists() and Path("/opt/homebrew/opt/mpv/lib/libmpv.2.dylib").exists()
    if brewed and not own:
        yield None, "mpv and FFmpeg from Homebrew: they build and run the app, but about 45 unit tests fail with them", \
            "make media (once, about 20 minutes) builds the ones the app ships"
    else:
        yield own, "the app's mpv and FFmpeg", \
            "make media (once, about 20 minutes; needs cmake). Only to build and run, brew install mpv ffmpeg is enough"


def commit_checks():
    author = re.sub(r" \d+ [+-]\d+$", "", output("git", "var", "GIT_AUTHOR_IDENT"))
    committer = re.sub(r" \d+ [+-]\d+$", "", output("git", "var", "GIT_COMMITTER_IDENT"))
    yield author == committer == IDENTITY, "the project's anonymous identity", \
        "make setup (and unset GIT_AUTHOR_* and GIT_COMMITTER_* if your tool sets them)"
    yield output("git", "config", "core.hooksPath") == ".githooks", "the hooks that check commits and pushes", "make setup"


CHECKS = {"scripts": scripts_checks, "engine": engine_checks, "app": app_checks, "commits": commit_checks}


def examine(areas) -> dict:
    """Prints each area and returns whether it is ready."""
    ready = {}
    for area in areas:
        title, commands = AREAS[area]
        print(title)
        results = list(CHECKS[area]())
        for fine, what, how in results:
            mark = {True: "ok     ", False: "missing", None: "-      "}[fine]
            print(f"  {mark}  {what}" + (f"\n             {how}" if fine is not True and how else ""))
        ready[area] = all(fine is not False for fine, _, _ in results)
        print(f"  => {'ready: ' + commands if ready[area] else 'not ready'}\n")
    return ready


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--need", action="append", default=[], choices=list(AREAS),
                        help="check only this area, and fail when it is not ready")
    args = parser.parse_args(argv)
    ready = examine(args.need or AREAS)
    if args.need:
        return 0 if all(ready.values()) else 1
    print("Rules and commands: AGENTS.md. Nothing was installed or changed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
