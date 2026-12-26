"""Every library inside the app is named in the licence file the app shows."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
NOTICE = (ROOT / "client/Resources/Licenses.txt").read_text(encoding="utf-8")
# An entry is a line of names, then "License: …".
ENTRIES = {name for names in re.findall(r"^(.+)\nLicense: \S", NOTICE, re.M) for name in names.split(", ")}


class LicenseFileTests(unittest.TestCase):
    def test_every_media_library_is_named(self):
        script = (ROOT / "scripts/build_media_stack.sh").read_text()
        names = re.findall(r'^\s+"([a-z0-9]+)\|https', script, re.M)
        self.assertGreater(len(names), 7)
        self.assertEqual([name for name in names if name not in ENTRIES], [])

    def test_every_library_of_the_engine_is_named(self):
        lock = (ROOT / "engine/gradle.lockfile").read_text()
        modules = {tuple(line.split("=")[0].split(":")[:2]) for line in lock.splitlines()
                   if "runtimeClasspath" in re.split(r"[=,]", line)}
        self.assertGreater(len(modules), 80)
        missing = [f"{group}:{name}" for group, name in sorted(modules)
                   if f"{group}:{name}" not in ENTRIES
                   and not any(group == entry or group.startswith(entry + ".") for entry in ENTRIES)]
        self.assertEqual(missing, [], "add the licence and copyright lines to client/Resources/Licenses.txt")

    def test_the_long_texts_are_there(self):
        for text in ("GNU GENERAL PUBLIC LICENSE\n                       Version 3", "GNU GENERAL PUBLIC LICENSE\n                       Version 2",
                     "GNU LESSER GENERAL PUBLIC LICENSE\n                       Version 2.1", "Apache License\n                           Version 2.0",
                     "Mozilla Public License Version 2.0"):
            self.assertIn(text, NOTICE)


if __name__ == "__main__":
    unittest.main()
