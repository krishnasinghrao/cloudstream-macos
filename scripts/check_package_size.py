#!/usr/bin/env python3
"""Fail a package whose DMG or app is over the size limits in docs/Rules.md §3.

    check_package_size.py --dmg CloudStream.dmg --app CloudStream.app
                          [--max-dmg-mb 95] [--max-app-mb 180]

Sizes are in MB of 1,048,576 bytes, the unit GitHub's release page and
`du -h` show. The app's size is the sum of its files' sizes; symbolic links
count as links, not as what they point to. Prints both sizes, adds them to
the GitHub Actions job summary when there is one, and exits 1 when either is
over its limit.
"""
import argparse
import os
import sys
from pathlib import Path

MB = 1024 * 1024


def tree_size(path: Path) -> int:
    if path.is_symlink() or path.is_file():
        return path.lstat().st_size
    total = 0
    for directory, _, files in os.walk(path):
        for name in files:
            total += (Path(directory) / name).lstat().st_size
    return total


def check(dmg: Path, app: Path, max_dmg_mb: float, max_app_mb: float):
    """Returns (report lines, whether both are within their limits)."""
    if not dmg.is_file():
        return [f"no DMG at {dmg}"], False
    if not app.is_dir():
        return [f"no app at {app}"], False
    ok = True
    lines = []
    for label, size, limit in (("DMG", dmg.stat().st_size, max_dmg_mb), ("App", tree_size(app), max_app_mb)):
        within = size < limit * MB
        ok &= within
        lines.append(f"{label}: {size / MB:.1f} MB (limit {limit:g} MB) {'ok' if within else 'OVER THE LIMIT'}")
    return lines, ok


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--dmg", type=Path, required=True)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--max-dmg-mb", type=float, default=95)
    parser.add_argument("--max-app-mb", type=float, default=180)
    args = parser.parse_args(argv)
    lines, ok = check(args.dmg, args.app, args.max_dmg_mb, args.max_app_mb)
    for line in lines:
        print(line)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as out:
            out.write("### Package size\n\n" + "".join(f"- {line}\n" for line in lines))
    if not ok:
        print("error: the package is over the size limits in docs/Rules.md §3", file=sys.stderr)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
