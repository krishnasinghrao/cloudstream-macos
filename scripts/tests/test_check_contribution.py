"""What CI refuses in a pull request and what it lets through, on real Git repositories."""
from pathlib import Path
import json
import os
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_contribution as rules  # noqa: E402

PERSON = ("Sam Example", "sam@example.com")
VERSIONS = '    MARKETING_VERSION: "1.7.0"\n    CURRENT_PROJECT_VERSION: "40"\n'
CHANGELOG = "# Changelog\n\n## Unreleased\n\n- **Plays**: something.\n\n## 1.6.2\n\n- Old.\n"


class Repository(unittest.TestCase):
    """A clone with Development and main on origin, on a branch of its own."""

    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        # Nothing of this machine's own Git settings, hooks or identity.
        self.environment = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
        self.environment |= {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1", "GITHUB_ACTIONS": ""}
        self.git("init", "-q", "-b", "Development")
        self.write("client/project.yml", VERSIONS)
        self.write("CHANGELOG.md", CHANGELOG)
        # Old history keeps a name; it is never judged.
        self.commit("Start\n\nCo-authored-by: Sam Example <sam@example.com>", PERSON)
        self.git("update-ref", "refs/remotes/origin/Development", "HEAD")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.git("switch", "-q", "-c", "work/topic")

    def git(self, *args, **extra):
        done = subprocess.run(["git", *args], cwd=self.root, env={**self.environment, **extra}, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.strip()

    def write(self, path, text):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)

    def identity(self, author, committer):
        return {"GIT_AUTHOR_NAME": author[0], "GIT_AUTHOR_EMAIL": author[1],
                "GIT_COMMITTER_NAME": committer[0], "GIT_COMMITTER_EMAIL": committer[1]}

    def commit(self, message, author=rules.ANONYMOUS, committer=None):
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message, **self.identity(author, committer or author))

    def check(self, *args):
        done = subprocess.run([sys.executable, str(ROOT / "scripts/check_contribution.py"), "--root", str(self.root),
                               "range", *args], cwd=self.root, env=self.environment, capture_output=True, text=True)
        return done.returncode, done.stdout + done.stderr

    def passes(self, *args):
        code, text = self.check(*args)
        self.assertEqual(code, 0, text)
        return text

    def refuses(self, reason, *args):
        code, text = self.check(*args)
        self.assertEqual(code, 1, text)
        self.assertIn(reason, text)
        return text


class CommitTests(Repository):
    def test_a_commit_that_follows_every_rule_passes(self):
        self.write("CHANGELOG.md", CHANGELOG.replace("- **Plays**", "- **Sorts**: by date.\n- **Plays**"))
        self.commit("Library: sort by date\n\nKeeps the work on the `@MainActor`. Tested with make test-scripts.")
        self.assertIn("1 new commit(s)", self.passes())

    def test_another_author_or_committer_is_refused_without_repeating_the_name(self):
        self.commit("Change", PERSON)
        text = self.refuses("its author is not")
        self.assertNotIn(PERSON[0], text)
        self.assertNotIn(PERSON[1], text)

    def test_an_amended_commit_by_another_committer_is_refused(self):
        self.commit("Change", rules.ANONYMOUS, PERSON)
        self.assertNotIn("author is not", self.refuses("its committer is not"))

    def test_an_ai_tools_own_identity_is_refused(self):
        for tool in (("Claude", "noreply@anthropic.com"), ("codex", "codex@openai.com"),
                     ("Anonymous Contributor", "noreply@github.com")):
            with self.subTest(tool=tool[0]):
                self.commit("Change", tool)
                self.refuses("its author is not")
                self.git("reset", "-q", "--hard", "origin/Development")

    def test_lines_that_credit_a_person_or_a_tool_are_refused(self):
        for line in ("Co-authored-by: Someone <a@b.example>", "co-authored-by: Codex", "Signed-off-by: Someone",
                     "Assisted-by: a tool", "AI use: written with a model", "Claude-Session: https://example.com/1",
                     "Generated with [Claude Code](https://example.com)", "\N{ROBOT FACE} Made by a robot",
                     "Written by an AI", "Created with OpenAI Codex", "This was coded using Antigravity"):
            with self.subTest(line=line):
                self.commit(f"Change\n\n{line}")
                self.refuses("commit ")
                self.git("reset", "-q", "--hard", "origin/Development")

    def test_ordinary_words_are_not_taken_for_credit(self):
        for line in ("MCP: any AI client can add a title", "Cursor: hide it after three seconds",
                     "The list is made with a plain ScrollView", "Fix: a page created by a restore keeps its order"):
            self.assertEqual(rules.message_problems(line), [], line)

    def test_a_bare_name_or_an_address_is_refused(self):
        self.commit("Change\n\nAs @someone asked")
        self.refuses("a bare @someone")
        self.git("reset", "-q", "--hard", "origin/Development")
        self.commit("Change\n\nWrite to sam@example.com")
        self.refuses("an e-mail address")
        self.assertEqual(rules.message_problems("Update a tool\n\nFrom tool@1.2.3 to tool@1.3.0"), [])

    def test_only_the_new_commits_are_judged(self):
        # Development went on with a name in it, as old history has, and the
        # branch took that in.
        self.commit("Mine")
        self.git("switch", "-q", "Development")
        self.commit("Theirs\n\nCo-authored-by: Someone <a@b.example>", PERSON)
        self.git("update-ref", "refs/remotes/origin/Development", "HEAD")
        self.git("switch", "-q", "work/topic")
        self.git("merge", "-q", "--no-ff", "-m", "Merge Development into work/topic", "Development",
                 **self.identity(rules.ANONYMOUS, rules.ANONYMOUS))
        start = self.git("merge-base", "HEAD~1", "origin/main")
        self.assertIn("2 new commit(s)", self.passes("--base", start))


class MadeByGitHubTests(Repository):
    def test_dependabots_own_pull_request_passes(self):
        self.commit("Build(deps): bump a library\n\nThanks to @someone\n\nSigned-off-by: dependabot[bot] <support@github.com>",
                    rules.DEPENDABOT, rules.GITHUB)
        self.passes("--opened-by", "dependabot[bot]")

    def test_dependabots_name_on_someone_elses_pull_request_is_refused(self):
        self.commit("Build(deps): bump a library", rules.DEPENDABOT, rules.GITHUB)
        self.refuses("its author is not", "--opened-by", "someone")

    def test_another_commit_on_dependabots_pull_request_is_refused(self):
        self.commit("Build(deps): bump a library", rules.DEPENDABOT, rules.GITHUB)
        self.commit("Adapt to it", PERSON)
        self.refuses("its author is not", "--opened-by", "dependabot[bot]")

    def test_the_release_workflows_pass_on_their_branches_alone(self):
        self.write("client/project.yml", VERSIONS.replace("1.7.0", "1.8.0").replace("40", "41"))
        self.commit("Release: version 1.8.0 build 41", rules.ACTIONS)
        self.passes("--branch", "release/1.8.0")
        self.passes("--branch", "back-merge/main")
        self.refuses("its author is not", "--branch", "work/topic")

    def test_githubs_merge_commit_passes_and_an_edit_on_github_does_not(self):
        self.commit("Mine")
        self.git("switch", "-q", "Development")
        self.commit("Theirs")
        self.git("update-ref", "refs/remotes/origin/Development", "HEAD")
        self.git("switch", "-q", "work/topic")
        self.git("merge", "-q", "--no-ff", "-m", "Merge branch 'Development' into work/topic", "Development",
                 **self.identity(PERSON, rules.GITHUB))
        self.passes()
        self.commit("Update README.md", PERSON, rules.GITHUB)
        self.refuses("its author is not")


class FileTests(Repository):
    def test_a_name_in_the_unreleased_changelog_is_refused(self):
        self.write("CHANGELOG.md", CHANGELOG.replace("something.", "something, thanks to @someone."))
        self.commit("Changelog")
        self.refuses("bare @someone")

    def test_a_version_raised_by_hand_is_refused(self):
        self.write("client/project.yml", VERSIONS.replace("1.7.0", "1.7.1"))
        self.commit("Raise the version")
        self.refuses("the prepare-release workflow raises them")

    def test_the_version_of_a_release_merged_back_passes(self):
        self.git("switch", "-q", "--detach", "origin/main")
        self.write("client/project.yml", VERSIONS.replace("1.7.0", "1.8.0").replace("40", "41"))
        self.commit("Release: version 1.8.0 build 41", rules.ACTIONS)
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.git("switch", "-q", "work/topic")
        self.git("merge", "-q", "--no-ff", "-m", "Merge main into work/topic", "origin/main",
                 **self.identity(rules.ANONYMOUS, rules.ANONYMOUS))
        self.passes()


class PullRequestTests(unittest.TestCase):
    def problems(self, title="Sort by date", body="", opened_by="someone"):
        return rules.pull_request_problems(title, body, opened_by)

    def test_the_description_says_which_ai_helped_but_names_no_account(self):
        self.assertEqual(self.problems(body="Written with Codex. Uses `@Observable`.\n\n```swift\n@State var a = 1\n```"), [])
        self.assertIn("a bare @someone", self.problems(body="Asked for by @someone")[0])

    def test_the_title_becomes_a_commit_message(self):
        self.assertTrue(self.problems(title="Sort by date (generated by Copilot)"))
        self.assertTrue(self.problems(title="Sort by date for @someone"))

    def test_dependabots_text_is_not_judged(self):
        self.assertEqual(self.problems(body="Thanks to @someone", opened_by="dependabot[bot]"), [])

    def test_command_line(self):
        pull = json.dumps({"title": "Sort", "body": None, "user": {"login": "someone"}})
        done = subprocess.run([sys.executable, str(ROOT / "scripts/check_contribution.py"), "pull-request"],
                              input=pull, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)


class HookTests(Repository):
    """`make setup` in a clone, then plain git commands."""

    def setUp(self):
        super().setUp()
        for name in ("scripts/check_contribution.py", "scripts/release_version.py", ".githooks/commit-msg", ".githooks/pre-push"):
            self.write(name, (ROOT / name).read_text())
            (self.root / name).chmod(0o755)
        recipe = (ROOT / "Makefile").read_text().split("\nsetup:\n", 1)[1].split("\n\n", 1)[0]
        for line in recipe.splitlines():
            if "git config" in line:
                subprocess.run(line.strip().lstrip("@"), shell=True, check=True, cwd=self.root, env=self.environment)

    def try_git(self, *args, **extra):
        return subprocess.run(["git", *args], cwd=self.root, env={**self.environment, **extra}, capture_output=True, text=True)

    def test_a_commit_carries_the_projects_identity_and_a_bad_one_is_stopped(self):
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "Add the hooks")
        self.assertEqual(self.git("log", "-1", "--format=%an|%ae|%cn|%ce"), "|".join(rules.ANONYMOUS * 2))
        refused = self.try_git("commit", "--allow-empty", "-m", "Change\n\nCo-authored-by: Someone <a@b.example>")
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("credits someone", refused.stderr)
        tool = self.identity(("Claude", "noreply@anthropic.com"), ("Claude", "noreply@anthropic.com"))
        self.assertIn("its author is not", self.try_git("commit", "--allow-empty", "-m", "Change", **tool).stderr)

    def test_a_push_is_checked_and_the_protected_branches_are_refused(self):
        with tempfile.TemporaryDirectory() as remote:
            subprocess.run(["git", "init", "-q", "--bare", remote], check=True, env=self.environment)
            self.git("remote", "add", "origin", remote)
            self.git("add", "-A")
            self.git("commit", "-q", "-m", "Add the hooks")
            self.assertEqual(self.try_git("push", "origin", "work/topic").returncode, 0)
            refused = self.try_git("push", "origin", "HEAD:Development")
            self.assertNotEqual(refused.returncode, 0)
            self.assertIn("through pull requests only", refused.stderr)
            self.git("commit", "-q", "--no-verify", "--allow-empty", "-m", "Change", **self.identity(PERSON, PERSON))
            self.assertIn("its author is not", self.try_git("push", "origin", "work/topic").stderr)


if __name__ == "__main__":
    unittest.main()
