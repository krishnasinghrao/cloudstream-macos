"""The package size check fails a DMG or app over its limit, and only then."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/check_package_size.py"
MB = 1024 * 1024


class PackageSizeTests(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.TemporaryDirectory()
        root = Path(self.work.name)
        self.dmg = root / "CloudStream.dmg"
        self.app = root / "CloudStream.app"
        (self.app / "Contents/MacOS").mkdir(parents=True)
        self.dmg.write_bytes(b"\0" * (2 * MB))
        (self.app / "Contents/MacOS/CloudStream").write_bytes(b"\0" * (3 * MB))
        (self.app / "Contents/Resources").mkdir()
        (self.app / "Contents/Resources/big").write_bytes(b"\0" * MB)
        os.symlink("big", self.app / "Contents/Resources/link")  # counts as a link, not 1 MB

    def tearDown(self):
        self.work.cleanup()

    def run_check(self, *limits, missing=None):
        env = {k: v for k, v in os.environ.items() if k != "GITHUB_STEP_SUMMARY"}
        return subprocess.run([sys.executable, str(SCRIPT), "--dmg", str(missing or self.dmg),
                               "--app", str(self.app), *limits], capture_output=True, text=True, env=env)

    def test_within_limits_passes(self):
        result = self.run_check("--max-dmg-mb", "3", "--max-app-mb", "5")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("DMG: 2.0 MB (limit 3 MB) ok", result.stdout)
        self.assertIn("App: 4.0 MB (limit 5 MB) ok", result.stdout)

    def test_large_dmg_fails(self):
        result = self.run_check("--max-dmg-mb", "2", "--max-app-mb", "5")
        self.assertEqual(result.returncode, 1)
        self.assertIn("DMG: 2.0 MB (limit 2 MB) OVER THE LIMIT", result.stdout)

    def test_large_app_fails(self):
        result = self.run_check("--max-dmg-mb", "3", "--max-app-mb", "4")
        self.assertEqual(result.returncode, 1)
        self.assertIn("App: 4.0 MB (limit 4 MB) OVER THE LIMIT", result.stdout)

    def test_default_limits_are_the_rules(self):
        self.assertEqual(self.run_check().returncode, 0)

    def test_missing_dmg_fails(self):
        result = self.run_check(missing=Path(self.work.name) / "none.dmg")
        self.assertEqual(result.returncode, 1)
        self.assertIn("no DMG", result.stdout)

    def test_summary_is_written(self):
        summary = Path(self.work.name) / "summary.md"
        subprocess.run([sys.executable, str(SCRIPT), "--dmg", str(self.dmg), "--app", str(self.app)],
                       env={**os.environ, "GITHUB_STEP_SUMMARY": str(summary)}, check=True, capture_output=True)
        self.assertIn("### Package size", summary.read_text())


if __name__ == "__main__":
    unittest.main()
