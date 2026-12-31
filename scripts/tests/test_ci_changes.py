"""Docs-only changes skip the build jobs; anything else is tested."""
from pathlib import Path
import os
import re
import subprocess
import sys
import tempfile
import textwrap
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
                     "client/Sources/ViewModels/PlayerViewModel.swift",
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

    def test_a_release_is_compared_with_the_last_release(self):
        workflow = (ROOT / ".github/workflows/ci.yml").read_text()
        step = workflow.split("        id: filter\n", 1)[1].split("        run: |\n", 1)[1].split("\n\n", 1)[0]
        with tempfile.TemporaryDirectory() as work:
            repo = Path(work) / "repo"

            def git(*arguments):
                return subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                                       "-c", "commit.gpgsign=false", *arguments],
                                      cwd=repo, check=True, capture_output=True, text=True).stdout.strip()

            def commit(path, text):
                (repo / path).parent.mkdir(parents=True, exist_ok=True)
                (repo / path).write_text(text)
                git("add", ".")
                git("commit", "--quiet", "-m", path)
                return git("rev-parse", "HEAD")

            def decide(ref):
                output = Path(work) / "output"
                output.write_text("")
                subprocess.run(["bash", "-c", textwrap.dedent(step)], cwd=repo, check=True, capture_output=True,
                               env={**os.environ, "EVENT": "workflow_dispatch", "BASE": "", "HEAD": git("rev-parse", "HEAD"),
                                    "GITHUB_REF": f"refs/heads/{ref}", "GITHUB_OUTPUT": str(output), "RUNNER_TEMP": work})
                return dict(line.split("=", 1) for line in output.read_text().split())

            repo.mkdir()
            git("init", "--quiet")
            released = commit("scripts/ci_changes.py", (ROOT / "scripts/ci_changes.py").read_text())
            git("update-ref", "refs/remotes/origin/main", released)
            engine = commit("engine/x.kt", "fun x() = 1\n")
            git("update-ref", "refs/remotes/origin/Development", engine)
            commit("CHANGELOG.md", "## 9.9.9\n")
            self.assertEqual(decide("release/9.9.9"), {"code": "true", "player": "false", "base": released})
            self.assertEqual(decide("a-branch"), {"code": "true", "player": "true", "base": engine})

            git("checkout", "--quiet", "--detach", engine)
            player = commit("client/Sources/UI/Player/MpvCore.swift", "let x = 1\n")
            git("update-ref", "refs/remotes/origin/Development", player)
            commit("CHANGELOG.md", "## 9.9.9\n")
            self.assertEqual(decide("release/9.9.9"), {"code": "true", "player": "true", "base": released})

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
