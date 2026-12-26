#!/usr/bin/env python3
"""Version bump and release notes for CloudStream for macOS.

    release_version.py current                 print MARKETING_VERSION
    release_version.py bump patch|minor|major  bump the version, print it
    release_version.py notes <version>         print the release notes
    release_version.py check-notes <file>      refuse notes that name anyone

`bump` sets MARKETING_VERSION and raises CURRENT_PROJECT_VERSION by one in
client/project.yml and in the committed project.pbxproj, and turns the
"## Unreleased" section of CHANGELOG.md into the new version's section, with
a fresh empty "## Unreleased" above it. It refuses to release an empty
Unreleased section, and changes no file unless every file can be changed.

`notes` builds the GitHub Release text from that version's CHANGELOG section
and the first-launch steps for builds that aren't notarized. Nothing else
goes in: no list of pull requests, authors or contributors. A bare `@name`
is refused, because GitHub links it to that account and shows its avatar on
the release page; write it in backticks instead.
"""
import argparse
import difflib
import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROJECT_YML = Path("client/project.yml")
PBXPROJ = Path("client/CloudStreamMac.xcodeproj/project.pbxproj")
CHANGELOG = Path("CHANGELOG.md")
UNRELEASED = "## Unreleased"
# How much of a released entry must stay for a change to count as rewording.
REWORDED = 0.6

VERSION_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
YML_VERSION = re.compile(r'^(\s*MARKETING_VERSION:\s*")([^"]*)(")', re.M)
YML_BUILD = re.compile(r'^(\s*CURRENT_PROJECT_VERSION:\s*")([^"]*)(")', re.M)
PBX_VERSION = re.compile(r"(\bMARKETING_VERSION = )([^;]+)(;)")
PBX_BUILD = re.compile(r"(\bCURRENT_PROJECT_VERSION = )([^;]+)(;)")

# Phrases only GitHub's generated release notes add.
GENERATED_NOTES = ("What's Changed", "New Contributors", "Full Changelog", "made their first contribution")

FIRST_LAUNCH = """\
### First Launch (macOS Gatekeeper)
If macOS refuses to open the app the first time (a build that isn't notarized):
```bash
xattr -cr /Applications/CloudStream.app
```
Or open it once, then choose **Open Anyway** in System Settings ▸ Privacy & Security.

### Verification
Verify downloaded disk image integrity via SHA-256:
```bash
shasum -a 256 -c CloudStream.dmg.sha256
```
"""


class ReleaseError(Exception):
    pass


def read(root: Path, path: Path) -> str:
    return (root / path).read_text(encoding="utf-8")


def current_version(root: Path) -> str:
    match = YML_VERSION.search(read(root, PROJECT_YML))
    if not match:
        raise ReleaseError(f"no MARKETING_VERSION in {PROJECT_YML}")
    return match.group(2)


def next_version(version: str, part: str) -> str:
    match = VERSION_RE.match(version)
    if not match:
        raise ReleaseError(f"MARKETING_VERSION {version!r} is not MAJOR.MINOR.PATCH")
    major, minor, patch = (int(x) for x in match.groups())
    if part == "major":
        return f"{major + 1}.0.0"
    if part == "minor":
        return f"{major}.{minor + 1}.0"
    if part == "patch":
        return f"{major}.{minor}.{patch + 1}"
    raise ReleaseError(f"unknown part {part!r}")


def replace_all(pattern, text, value, expected_old, count, where):
    found = [m.group(2).strip() for m in pattern.finditer(text)]
    if len(found) != count or any(v != expected_old for v in found):
        raise ReleaseError(f"{where}: expected {count} × {expected_old!r}, found {found}")
    return pattern.sub(lambda m: m.group(1) + value + m.group(3), text)


def section_bounds(text: str, heading: str):
    """(start of body, end of body) of a '## ' section, or None."""
    lines = text.splitlines(keepends=True)
    offset, start = 0, None
    for line in lines:
        if start is None and line.rstrip("\n").rstrip() == heading:
            start = offset + len(line)
        elif start is not None and line.startswith("## "):
            return start, offset
        offset += len(line)
    return (start, len(text)) if start is not None else None


def changelog_section(text: str, version: str) -> str:
    bounds = section_bounds(text, f"## {version}")
    if bounds is None:
        raise ReleaseError(f"CHANGELOG.md has no '## {version}' section")
    body = text[bounds[0]:bounds[1]].strip()
    if not body:
        raise ReleaseError(f"the '## {version}' section of CHANGELOG.md is empty")
    return body


def bump(root: Path, part: str) -> str:
    old = current_version(root)
    new = next_version(old, part)
    yml = read(root, PROJECT_YML)
    build_match = YML_BUILD.search(yml)
    if not build_match or not build_match.group(2).isdigit():
        raise ReleaseError(f"CURRENT_PROJECT_VERSION in {PROJECT_YML} is not a number")
    old_build = build_match.group(2)
    new_build = str(int(old_build) + 1)

    yml = replace_all(YML_VERSION, yml, new, old, 1, str(PROJECT_YML))
    yml = replace_all(YML_BUILD, yml, new_build, old_build, 1, str(PROJECT_YML))
    pbx = read(root, PBXPROJ)
    pbx = replace_all(PBX_VERSION, pbx, new, old, 2, str(PBXPROJ))
    pbx = replace_all(PBX_BUILD, pbx, new_build, old_build, 2, str(PBXPROJ))

    changelog = read(root, CHANGELOG)
    if section_bounds(changelog, f"## {new}") is not None:
        raise ReleaseError(f"CHANGELOG.md already has a '## {new}' section")
    bounds = section_bounds(changelog, UNRELEASED)
    if bounds is None:
        raise ReleaseError(f"CHANGELOG.md has no '{UNRELEASED}' section")
    if not changelog[bounds[0]:bounds[1]].strip():
        raise ReleaseError(f"the '{UNRELEASED}' section of CHANGELOG.md is empty: nothing to release")
    heading_start = changelog.rfind(UNRELEASED, 0, bounds[0])
    changelog = changelog[:heading_start] + f"{UNRELEASED}\n\n## {new}" + changelog[heading_start + len(UNRELEASED):]
    check_anonymous(changelog_section(changelog, new))

    (root / PROJECT_YML).write_text(yml, encoding="utf-8")
    (root / PBXPROJ).write_text(pbx, encoding="utf-8")
    (root / CHANGELOG).write_text(changelog, encoding="utf-8")
    return new


def without_code(text: str) -> str:
    text = re.sub(r"```.*?```", "", text, flags=re.S)
    return re.sub(r"`[^`\n]*`", "", text)


def bare_names(text: str) -> list:
    """Every `@name` in text whose code was taken out."""
    return re.findall(r"(?<![\w.@/`-])@[A-Za-z0-9][A-Za-z0-9-]*", text)


def check_anonymous(text: str, repo: str = "") -> None:
    """Refuses notes that name a person: a bare @handle, GitHub's generated
    notes, or the repository owner's login (a github.com/<owner>/... link
    names the owner as surely as a mention)."""
    problems = []
    owner = repo.split("/", 1)[0] if "/" in repo else ""
    if owner and re.search(rf"(?<![\w-]){re.escape(owner)}(?![\w-])", text, flags=re.I):
        problems.append(f"the repository owner's login '{owner}' (a link or mention names them)")
    for name in bare_names(without_code(text)):
        problems.append(f"bare {name} (GitHub links it to that account; put it in backticks)")
    for phrase in GENERATED_NOTES:
        if phrase.lower() in text.lower():
            problems.append(f"'{phrase}' (GitHub's generated notes, which name contributors)")
    if problems:
        raise ReleaseError("release notes would name people or accounts:\n  " + "\n  ".join(problems))


def plain_links(text: str) -> str:
    """Repository-relative Markdown links become their text: pointed at the
    repository they would carry its owner's login into the notes, and from a
    release page they lead nowhere."""
    return re.sub(r"(!?)\[([^\]]*)\]\((?![a-z][a-z0-9+.-]*:|#)[^)\s]+\)",
                  lambda m: "" if m.group(1) else m.group(2), text)


def notes(root: Path, version: str, repo: str = "") -> str:
    section = plain_links(changelog_section(read(root, CHANGELOG), version))
    body = f"## CloudStream for macOS {version}\n\n{section}\n\n{FIRST_LAUNCH}"
    check_anonymous(body, repo)
    return body


def released_sections(text: str) -> dict:
    """Body of every '## X.Y.Z' section, by version."""
    found = {}
    for match in re.finditer(r"^## (\d+\.\d+\.\d+)[ \t]*$", text, flags=re.M):
        bounds = section_bounds(text, match.group(0).rstrip())
        found[match.group(1)] = text[bounds[0]:bounds[1]].strip()
    return found


def blocks(section: str) -> list:
    """A section's headings, entries and paragraphs in order, each as words."""
    parts = re.split(r"\n(?=\s*- |#|\s*\n)", section)
    return [part.split() for part in parts if part.strip()]


def reworded(before: list, after: list) -> bool:
    """Whether two blocks are one entry in other words. A heading stays as it
    is. Two different entries share less than half of their words in order."""
    if before == after:
        return True
    if before[0].startswith("#") or (before[0] == "-") != (after[0] == "-"):
        return False
    return difflib.SequenceMatcher(None, before, after, autojunk=False).ratio() >= REWORDED


def check_released(released: str, head: str) -> list:
    """Refuses a changelog that adds, removes, moves or replaces an entry of a
    version already released. An entry added while a release is cut can merge
    under the new version's heading without a conflict, and would then be
    missing from the next release. Rewording an entry is allowed, so a mistake
    in it can be corrected. Returns the versions that were reworded."""
    now = released_sections(head)
    changed, rewordings = [], []
    for version, body in released_sections(released).items():
        before, after = blocks(body), blocks(now.get(version, ""))
        if version not in now or len(before) != len(after) or not all(map(reworded, before, after)):
            changed.append(version)
        elif before != after:
            rewordings.append(version)
    if changed:
        raise ReleaseError("CHANGELOG.md adds, removes or replaces entries of released versions: " + ", ".join(changed)
                           + f" (new entries go under '{UNRELEASED}'; only rewording is allowed here)")
    return rewordings


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=ROOT, help=argparse.SUPPRESS)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("current")
    bump_parser = commands.add_parser("bump")
    bump_parser.add_argument("part", choices=["patch", "minor", "major"])
    notes_parser = commands.add_parser("notes")
    notes_parser.add_argument("version")
    notes_parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", ""),
                              help="owner/name, whose owner the notes must not name (default: $GITHUB_REPOSITORY)")
    check_parser = commands.add_parser("check-notes")
    check_parser.add_argument("file", type=Path)
    check_parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", ""),
                              help="owner/name, whose owner the notes must not name (default: $GITHUB_REPOSITORY)")
    released_parser = commands.add_parser("check-released")
    released_parser.add_argument("released", type=Path, help="CHANGELOG.md as released (main's copy)")
    args = parser.parse_args(argv)
    try:
        if args.command == "current":
            print(current_version(args.root))
        elif args.command == "bump":
            print(bump(args.root, args.part))
        elif args.command == "notes":
            sys.stdout.write(notes(args.root, args.version, args.repo))
        elif args.command == "check-notes":
            check_anonymous(args.file.read_text(encoding="utf-8"), args.repo)
            print("release notes name no one")
        elif args.command == "check-released":
            rewordings = check_released(args.released.read_text(encoding="utf-8"), read(args.root, CHANGELOG))
            print("released versions keep their entries" + (f"; reworded: {', '.join(rewordings)}" if rewordings else ""))
    except ReleaseError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
