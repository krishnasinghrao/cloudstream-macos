"""Docs-only changes skip the build jobs; anything else is tested."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import ci_changes  # noqa: E402


class CIChangesTests(unittest.TestCase):
    def test_docs_only_changes_skip_tests(self):
        for paths in (["README.md"], ["docs/Architecture.md", "CHANGELOG.md"],
                      ["docs/screenshots/main.png"], ["client/README.md", "LICENSE"],
                      [".github/ISSUE_TEMPLATE/bug.yml"]):
            with self.subTest(paths=paths):
                self.assertFalse(ci_changes.needs_tests(paths))

    def test_any_code_or_build_file_needs_tests(self):
        for paths in (["client/Sources/App/AppEnvironment.swift"], ["README.md", "scripts/package_app.sh"],
                      [".github/workflows/ci.yml"], ["gradle/libs.versions.toml"],
                      ["Icons/AppIcon.png"], ["docs.txt"]):
            with self.subTest(paths=paths):
                self.assertTrue(ci_changes.needs_tests(paths))

    def test_unknown_change_set_is_tested(self):
        self.assertTrue(ci_changes.needs_tests([]))
        self.assertTrue(ci_changes.needs_tests(["", "  "]))

    def test_the_player_test_set_runs_for_the_player_alone(self):
        for path in ("client/Sources/UI/Player/MetalVideoView.swift", "client/Sources/UI/Player/MpvCore.swift",
                     "client/Sources/Services/Playback/StreamFit.swift", "scripts/build_media_stack.sh",
                     "scripts/media-patches/mpv-delayed-audio-start.patch", "scripts/player-set/clips.json"):
            with self.subTest(path=path):
                self.assertTrue((ROOT / path).exists(), "renamed: change ci_changes.PLAYER too")
                self.assertTrue(ci_changes.needs_player_set(["CHANGELOG.md", path]))
        for paths in (["client/Sources/UI/Player/PlayerHUDView.swift"], ["engine/build.gradle.kts", "README.md"]):
            with self.subTest(paths=paths):
                self.assertFalse(ci_changes.needs_player_set(paths))
        self.assertTrue(ci_changes.needs_player_set([]))

    def test_command_line(self):
        run = lambda text: subprocess.run([sys.executable, str(ROOT / "scripts/ci_changes.py")],
                                          input=text, capture_output=True, text=True, check=True).stdout.strip()
        self.assertEqual(run("docs/Rules.md\n"), "false")
        self.assertEqual(run("docs/Rules.md\nengine/build.gradle.kts\n"), "true")
        player = subprocess.run([sys.executable, str(ROOT / "scripts/ci_changes.py"), "--player"], input="engine/x.kt\n",
                                capture_output=True, text=True, check=True).stdout.strip()
        self.assertEqual(player, "false")

    def test_code_moved_into_the_docs_is_tested(self):
        workflow = (ROOT / ".github/workflows/ci.yml").read_text()
        diff = re.search(r"(git diff .*) \| tee", workflow).group(1)
        with tempfile.TemporaryDirectory() as work:
            def git(*arguments):
                subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                                "-c", "commit.gpgsign=false", *arguments],
                               cwd=work, check=True, capture_output=True)
            git("init", "--quiet")
            for folder in ("engine", "docs"):
                (Path(work) / folder).mkdir()
            (Path(work) / "engine/x.kt").write_text("fun x() = 1\n" * 20)
            (Path(work) / "docs/Rules.md").write_text("Rules\n")
            git("add", ".")
            git("commit", "--quiet", "-m", "before")
            git("mv", "engine/x.kt", "docs/x.kt")
            git("commit", "--quiet", "-m", "after")
            changed = subprocess.run(["bash", "-c", f'base=HEAD~1 HEAD=HEAD; {diff}'], cwd=work,
                                     check=True, capture_output=True, text=True).stdout
        self.assertEqual(sorted(changed.split()), ["docs/x.kt", "engine/x.kt"])
        answer = subprocess.run([sys.executable, str(ROOT / "scripts/ci_changes.py")], input=changed,
                                capture_output=True, text=True, check=True).stdout.strip()
        self.assertEqual(answer, "true")


if __name__ == "__main__":
    unittest.main()
