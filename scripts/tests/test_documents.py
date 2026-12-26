"""The documents people and AI tools start from: found, short enough, and true."""
from pathlib import Path
import re
import subprocess
import sys
import unittest
import urllib.parse

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_contribution  # noqa: E402
import doctor  # noqa: E402


def tracked(*patterns):
    listed = subprocess.run(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", *patterns],
                            cwd=ROOT, capture_output=True, text=True, check=True)
    return [ROOT / name for name in listed.stdout.split("\0") if name]


class AgentRulesTests(unittest.TestCase):
    rules = (ROOT / "AGENTS.md").read_text(encoding="utf-8")

    def test_every_tool_reads_the_whole_file(self):
        # Antigravity cuts a rules file at 24,000 bytes, Codex the whole chain at 32 KiB.
        self.assertLess(len(self.rules.encode()), 24_000)

    def test_there_is_one_source_of_rules(self):
        # Claude Code reads CLAUDE.md and not AGENTS.md where both exist; the import brings it in.
        self.assertEqual((ROOT / "CLAUDE.md").read_text().splitlines()[0], "@AGENTS.md")
        copies = tracked("GEMINI.md", ".agents", ".cursor", ".cursorrules", ".windsurfrules", ".codex",
                         ".github/copilot-instructions.md", "**/AGENTS.md", "**/AGENTS.override.md")
        self.assertEqual([path.relative_to(ROOT).as_posix() for path in copies if path != ROOT / "AGENTS.md"], [])

    def test_the_commands_it_names_exist(self):
        targets = set(re.findall(r"^([a-z-]+):", (ROOT / "Makefile").read_text(), re.M))
        written = self.rules + (ROOT / "CONTRIBUTING.md").read_text()
        commands = re.findall(r"`make ([a-z -]+)", written) + re.findall(r"^make ([a-z -]+)", written, re.M)
        commands += [part.strip()[len("make "):] for _, use in doctor.AREAS.values() for part in use.split(",") if "make" in part]
        self.assertGreater(len(commands), 15)
        for target in sorted(set(" ".join(commands).split())):
            self.assertIn(target, targets)

    def test_the_paths_it_names_exist(self):
        for path in re.findall(r"`((?:client|engine|library|scripts|docs)/[\w./-]*)`", self.rules):
            if path != "client/LocalSecrets.xcconfig":  # never in the repository
                self.assertTrue((ROOT / path).exists(), path)

    def test_everyone_states_the_same_identity(self):
        identity = "{} <{}>".format(*check_contribution.ANONYMOUS)
        self.assertEqual(doctor.IDENTITY, identity)
        self.assertIn(identity, re.sub(r"\s+", " ", self.rules))
        makefile = (ROOT / "Makefile").read_text()
        for value in check_contribution.ANONYMOUS:
            self.assertIn(f'"{value}"', makefile)


class LinkTests(unittest.TestCase):
    def test_links_between_documents_lead_somewhere(self):
        for document in tracked("*.md"):
            for link in re.findall(r"\]\((?![a-z][a-z0-9+.-]*:|#)([^)#\s]+)", document.read_text(encoding="utf-8")):
                if link.startswith("../../releases"):  # a page of the repository on GitHub
                    continue
                with self.subTest(document=document.relative_to(ROOT).as_posix(), link=link):
                    self.assertTrue((document.parent / urllib.parse.unquote(link)).exists())


class DoctorTests(unittest.TestCase):
    def test_versions_are_read_from_what_the_tools_print(self):
        for text, expected in (('openjdk version "17.0.21" 2026-10-20', (17, 0, 21)), ("Xcode 26.3\nBuild version 17C1", (26, 3)),
                               ("", ())):
            self.assertEqual(doctor.version(text), expected)

    def test_it_fails_only_for_what_was_asked(self):
        from unittest import mock
        import contextlib
        import io

        def missing():
            yield False, "a tool", "install it"

        with mock.patch.dict(doctor.CHECKS, {name: missing for name in doctor.CHECKS}):
            for arguments, code in (([], 0), (["--need", "app"], 1)):
                printed = io.StringIO()
                with contextlib.redirect_stdout(printed):
                    self.assertEqual(doctor.main(arguments), code)
                self.assertIn("install it", printed.getvalue())


if __name__ == "__main__":
    unittest.main()
