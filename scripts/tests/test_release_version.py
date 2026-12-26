"""Version bumps touch every version field at once; release notes name no one."""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/release_version.py"
sys.path.insert(0, str(ROOT / "scripts"))
import release_version as rv  # noqa: E402

CHANGELOG = """# Changelog

Intro.

## Unreleased

### Fixed

- **Player:** the spinner stops when a video loads.

## 1.2.0

### Fixed

- Older fix.
"""


class ReleaseVersionTests(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.TemporaryDirectory()
        self.root = Path(self.work.name)
        for path in (rv.PROJECT_YML, rv.PBXPROJ):
            (self.root / path).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / path, self.root / path)
        (self.root / rv.CHANGELOG).write_text(CHANGELOG)
        self.version = rv.current_version(self.root)
        self.build = int(rv.YML_BUILD.search(rv.read(self.root, rv.PROJECT_YML)).group(2))

    def tearDown(self):
        self.work.cleanup()

    def run_cli(self, *args):
        env = {k: v for k, v in os.environ.items() if k != "GITHUB_REPOSITORY"}
        return subprocess.run([sys.executable, str(SCRIPT), "--root", str(self.root), *args],
                              capture_output=True, text=True, env=env)

    def test_next_version(self):
        self.assertEqual(rv.next_version("1.2.0", "patch"), "1.2.1")
        self.assertEqual(rv.next_version("1.2.3", "minor"), "1.3.0")
        self.assertEqual(rv.next_version("1.2.3", "major"), "2.0.0")
        with self.assertRaises(rv.ReleaseError):
            rv.next_version("1.2", "patch")

    def test_bump_updates_project_pbxproj_and_changelog(self):
        result = self.run_cli("bump", "minor")
        self.assertEqual(result.returncode, 0, result.stderr)
        new = rv.next_version(self.version, "minor")
        self.assertEqual(result.stdout.strip(), new)
        self.assertEqual(rv.current_version(self.root), new)
        yml = rv.read(self.root, rv.PROJECT_YML)
        self.assertIn(f'CURRENT_PROJECT_VERSION: "{self.build + 1}"', yml)
        pbx = rv.read(self.root, rv.PBXPROJ)
        self.assertEqual(pbx.count(f"MARKETING_VERSION = {new};"), 2)
        self.assertEqual(pbx.count(f"CURRENT_PROJECT_VERSION = {self.build + 1};"), 2)
        changelog = rv.read(self.root, rv.CHANGELOG)
        self.assertIn(f"## Unreleased\n\n## {new}\n\n### Fixed\n\n- **Player:**", changelog)
        self.assertIn("## 1.2.0", changelog)

    def test_empty_unreleased_changes_nothing(self):
        (self.root / rv.CHANGELOG).write_text("# Changelog\n\n## Unreleased\n\n## 1.2.0\n\n- Old.\n")
        before = {p: rv.read(self.root, p) for p in (rv.PROJECT_YML, rv.PBXPROJ, rv.CHANGELOG)}
        result = self.run_cli("bump", "patch")
        self.assertEqual(result.returncode, 1)
        self.assertIn("nothing to release", result.stderr)
        self.assertEqual(before, {p: rv.read(self.root, p) for p in before})

    def test_mismatched_pbxproj_changes_nothing(self):
        pbx = self.root / rv.PBXPROJ
        pbx.write_text(pbx.read_text().replace(f"MARKETING_VERSION = {self.version};", "MARKETING_VERSION = 9.9.9;", 1))
        before = rv.read(self.root, rv.PROJECT_YML)
        self.assertEqual(self.run_cli("bump", "patch").returncode, 1)
        self.assertEqual(before, rv.read(self.root, rv.PROJECT_YML))

    def test_notes_hold_the_section_and_first_launch_steps_only(self):
        result = self.run_cli("notes", "1.2.0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(result.stdout.startswith("## CloudStream for macOS 1.2.0\n\n### Fixed\n\n- Older fix."))
        self.assertIn("xattr -cr /Applications/CloudStream.app", result.stdout)
        self.assertIn("**Open Anyway**", result.stdout)
        self.assertNotIn("Player", result.stdout)
        self.assertNotIn("@", result.stdout)

    def test_relative_links_become_plain_text(self):
        text = "See [audit](docs/Audit.md), [root](/README.md), [site](https://example.com) and [above](#fixed)."
        self.assertEqual(rv.plain_links(text),
                         "See audit, root, [site](https://example.com) and [above](#fixed).")
        self.assertEqual(rv.plain_links("Player ![screenshot](docs/shot.png) bar"), "Player  bar")

    def test_the_repository_owner_is_never_named(self):
        for text in ("See [audit](https://github.com/Owner-Name/repo/blob/v1.3.0/docs/Audit.md).",
                     "Thanks to owner-name.", "`owner-name`"):
            with self.subTest(text=text), self.assertRaises(rv.ReleaseError):
                rv.check_anonymous(text, "owner-name/repo")
        for text in ("owner-names differ", "the owner-name-bot", "no names"):
            with self.subTest(text=text):
                rv.check_anonymous(text, "owner-name/repo")
        rv.check_anonymous("Thanks to owner-name.", "")  # no repository given: nothing to compare

    def test_missing_section_is_refused(self):
        self.assertEqual(self.run_cli("notes", "7.0.0").returncode, 1)

    def test_names_and_generated_notes_are_refused(self):
        for text in ("Thanks @someone for this.", "- Fix (@octo-cat)",
                     "## What's Changed\n* Release by someone", "## New Contributors"):
            with self.subTest(text=text), self.assertRaises(rv.ReleaseError):
                rv.check_anonymous(text)
        for text in ("Uses `@MainActor` now.", "```swift\n@objc func x()\n```", "mail a@b.example", "no names"):
            with self.subTest(text=text):
                rv.check_anonymous(text)

    def test_real_changelog_notes_pass(self):
        version = rv.current_version(ROOT)
        rv.check_anonymous(rv.notes(ROOT, version))

    def test_check_notes_command(self):
        bad = self.root / "bad.md"
        bad.write_text("* Release 1.2.0 by @someone in #19\n")
        self.assertEqual(self.run_cli("check-notes", str(bad)).returncode, 1)
        good = self.root / "good.md"
        good.write_text(rv.notes(self.root, "1.2.0"))
        self.assertEqual(self.run_cli("check-notes", str(good)).returncode, 0)
        owned = self.root / "owned.md"
        owned.write_text("See https://github.com/someone/cloudstream-macos/blob/v1.2.0/docs/A.md\n")
        self.assertEqual(self.run_cli("check-notes", str(owned), "--repo", "someone/cloudstream-macos").returncode, 1)

    RELEASED = """# Changelog

## Unreleased

## 1.3.0

### Fixed

- **Large files open again**: the app left out the parts
  that read them.
- **Search**: results no longer jump while they load.

## 1.2.0

- **Library**: covers load once.
"""

    def test_released_versions_keep_their_entries(self):
        released = self.RELEASED
        same = (released, released + "\n", released.replace("## Unreleased\n", "## Unreleased\n\n- New.\n"),
                released.replace("the parts\n  that read them", "the\n  parts that read them"))
        for text in same:
            self.assertEqual(rv.check_released(released, text), [])
        late = "- **Late**: it merged in under the version being released.\n"
        search = "- **Search**: results no longer jump while they load.\n"
        library = "- **Library**: covers load once.\n"
        refused = {
            "added": ("1.3.0", released.replace(search, search + late)),
            "added in between": ("1.3.0", released.replace(search, late + search)),
            "added inside an entry": ("1.3.0", released.replace(search, search + "  " + late)),
            "removed": ("1.3.0", released.replace(search, "")),
            "replaced by another": ("1.3.0", released.replace(search, late)),
            "moved to another version": ("1.3.0, 1.2.0", released.replace(search, "").replace(library, library + search)),
            "heading changed": ("1.3.0", released.replace("### Fixed", "### Added")),
            "whole version removed": ("1.2.0", released.replace("## 1.2.0\n\n" + library, "")),
        }
        for case, (versions, text) in refused.items():
            with self.subTest(case), self.assertRaisesRegex(rv.ReleaseError, f"versions: {versions} "):
                self.assertNotEqual(text, released)
                rv.check_released(released, text)

    def test_released_entries_can_be_reworded(self):
        reworded = self.RELEASED.replace("**Large files open again**: the app left out the parts",
                                         "**Big files open again**: the app had left out the parts")
        self.assertEqual(rv.check_released(self.RELEASED, reworded), ["1.3.0"])

    def test_check_released_command(self):
        released = self.root / "released.md"
        released.write_text((self.root / rv.CHANGELOG).read_text())
        self.assertEqual(self.run_cli("check-released", str(released)).returncode, 0)
        released.write_text(released.read_text().replace("## 1.2.0\n", "## 1.2.0\n\n- Never shipped.\n"))
        self.assertEqual(self.run_cli("check-released", str(released)).returncode, 1)


if __name__ == "__main__":
    unittest.main()
