#!/usr/bin/env python3
"""upstream_drift.py against small repositories made here; no network."""

import contextlib
import io
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import upstream_drift


class UpstreamDriftTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name) / "ours"
        self.upstream = Path(folder.name) / "upstream"
        self.write(self.root / upstream_drift.HOST_VERSION, 'const val HOST_VERSION_NAME: String = "4.9.1"\n')
        self.write(self.root / upstream_drift.OURS / "a/Kept.kt", "ours")
        self.upstream.mkdir()
        self.git("init", "--quiet")
        self.write(self.upstream / "library/src/commonMain/kotlin/a/Kept.kt", "1")
        self.write(self.upstream / "library/src/jvmMain/kotlin/a/Gone.kt", "1")
        self.release("v4.9.1")

    def write(self, path, text):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def git(self, *arguments):
        subprocess.run(["git", "-C", str(self.upstream), "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                        "-c", "commit.gpgsign=false", *arguments], check=True, capture_output=True)

    def release(self, tag):
        self.git("add", "-A")
        self.git("commit", "--quiet", "-m", tag)
        self.git("tag", tag)

    def report(self):
        return upstream_drift.report(self.root, f"file://{self.upstream}")

    def test_the_newest_release_needs_nothing(self):
        message, lines = self.report()
        self.assertIn("newest release (4.9.1)", message)
        self.assertEqual(lines, [])

    def test_a_newer_release_lists_the_changed_library_files(self):
        self.write(self.upstream / "library/src/commonMain/kotlin/a/Kept.kt", "2")
        self.write(self.upstream / "library/src/jvmCommonMain/kotlin/a/Fresh.kt", "1")
        self.write(self.upstream / "library/src/androidMain/kotlin/a/Other.kt", "1")
        self.write(self.upstream / "library/src/commonMain/kotlin/a/\u00dcber.kt", "1")
        self.write(self.upstream / "app/Screen.kt", "1")
        (self.upstream / "library/src/jvmMain/kotlin/a/Gone.kt").unlink()
        self.release("v4.10.0")
        self.release_tag_only("pre-release")
        message, lines = self.report()
        self.assertIn("4.10.0 is out and changes 4 library file(s)", message)
        self.assertEqual(lines, ["new: a/Fresh.kt", "removed, not in library/: a/Gone.kt", "changed: a/Kept.kt", "new: a/\u00dcber.kt"])

    def release_tag_only(self, tag):
        self.git("tag", tag)

    def test_an_unreachable_upstream_is_a_message_not_a_failure(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            code = upstream_drift.main(["--root", str(self.root), "--upstream", str(self.upstream / "nowhere")])
        self.assertEqual(code, 0)
        self.assertIn("could not be compared", output.getvalue())


if __name__ == "__main__":
    unittest.main()
