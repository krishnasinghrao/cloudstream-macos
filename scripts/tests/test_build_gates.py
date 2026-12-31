"""Exercise failure propagation through the real log wrapper and Make recipe."""
from pathlib import Path
import fnmatch
import os
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class BuildGateTests(unittest.TestCase):
    def test_logged_command_preserves_failure_and_output(self):
        with tempfile.TemporaryDirectory() as work:
            log = Path(work) / "logs" / "build.log"
            result = subprocess.run(
                ["bash", str(ROOT / "scripts/run_logged.sh"), str(log),
                 "bash", "-c", "echo compiler-failed; exit 73"],
                capture_output=True, text=True,
            )
            self.assertEqual(result.returncode, 73)
            self.assertIn("compiler-failed", log.read_text())

    def test_logged_command_preserves_success(self):
        with tempfile.TemporaryDirectory() as work:
            log = Path(work) / "build.log"
            result = subprocess.run(
                ["bash", str(ROOT / "scripts/run_logged.sh"), str(log),
                 "bash", "-c", "echo build-passed"], capture_output=True,
            )
            self.assertEqual(result.returncode, 0)
            self.assertEqual(log.read_text(), "build-passed\n")

    def test_make_rejects_xcodebuild_failure(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            (root / "scripts").mkdir()
            shutil.copy2(ROOT / "Makefile", root / "Makefile")
            shutil.copy2(ROOT / "scripts/run_logged.sh", root / "scripts")
            fake = root / "xcodebuild"
            fake.write_text("#!/bin/bash\necho XCTest-failed\nexit 71\n")
            fake.chmod(0o755)
            generator = root / "xcodegen"
            generator.write_text("#!/bin/bash\n")
            generator.chmod(0o755)
            (root / "client").mkdir()
            result = subprocess.run(
                ["make", "test-client"], cwd=root,
                env={**os.environ, "CI": "true", "PATH": f"{root}:{os.environ['PATH']}"},
                capture_output=True, text=True,
            )
            self.assertNotEqual(result.returncode, 0)
            logs = list((root / "client/build/test-results").glob("*/xcodebuild.log"))
            self.assertEqual(len(logs), 1)
            self.assertIn("XCTest-failed", logs[0].read_text())

    def test_make_stops_when_the_jdk_cannot_be_fetched(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            (root / "scripts").mkdir()
            shutil.copy2(ROOT / "Makefile", root / "Makefile")
            for name, body in (("uname", "echo Darwin"), ("gradlew", "touch gradle-ran"),
                               ("scripts/fetch_vendor_jdk.sh", "echo no network >&2; exit 1")):
                (root / name).write_text(f"#!/bin/bash\n{body}\n")
                (root / name).chmod(0o755)
            environment = {key: value for key, value in os.environ.items() if key not in ("CI", "CS_KEEP_JAVA_HOME")}
            result = subprocess.run(["make", "test-engine"], cwd=root, capture_output=True, text=True,
                                    env={**environment, "PATH": f"{root}:{os.environ['PATH']}"})
            self.assertEqual(result.returncode, 2)
            self.assertIn("could not be fetched", result.stderr)
            self.assertFalse((root / "gradle-ran").exists())

    @unittest.skipUnless(shutil.which("swiftc"), "Swift compiler is not installed on this runner")
    def test_actual_swift_compiler_error_is_not_masked(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            source = root / "Invalid.swift"
            source.write_text('let invalid: Int = "not an integer"\n')
            log = root / "compiler.log"
            result = subprocess.run([
                "bash", str(ROOT / "scripts/run_logged.sh"), str(log),
                shutil.which("swiftc"), "-swift-version", "6", "-module-cache-path",
                str(root / "modules"), str(source), "-o", str(root / "invalid"),
            ], capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("cannot convert value of type", log.read_text())


class WorkflowTests(unittest.TestCase):
    """What the workflows must cover; read as text, since the runners have no YAML parser."""

    @staticmethod
    def workflow(name):
        return (ROOT / ".github/workflows" / name).read_text()

    def test_ci_runs_the_tests_of_both_gradle_modules(self):
        runs = " ".join(re.findall(r"run: (\./gradlew .*)", self.workflow("ci.yml")))
        for task in (":library:test", ":library:checkKotlinAbi", ":engine:test"):
            self.assertIn(task, runs.split())

    def test_the_extension_sandbox_is_tested_on_a_mac(self):
        client = self.workflow("ci.yml").split("\n  client:\n", 1)[1].split("\n  live-repositories:\n", 1)[0]
        self.assertIn("runs-on: macos-", client)
        self.assertIn("run: ./gradlew :engine:test --tests '*WorkerIsolationTest*'", client)

    def test_ci_is_started_for_commits_made_with_the_workflows_own_token(self):
        # GitHub starts nothing for them, and the pull request would wait for ci-ok forever.
        job = self.workflow("release.yml").split("\n  back-merge:\n", 1)[1]
        self.assertIn("\n      actions: write", job.split("\n    steps:\n", 1)[0])
        merged = job.split('/merges"', 1)[1].split("\n            else\n", 1)[0]
        self.assertIn('gh workflow run ci.yml --repo "$GITHUB_REPOSITORY" --ref "$BRANCH"', merged)

    def test_ci_ok_needs_every_job_that_guards_a_rule(self):
        ci = self.workflow("ci.yml")
        gate = ci.split("\n  ci-ok:\n", 1)[1]
        needed = re.search(r"needs: \[(.*)\]", gate).group(1).split(", ")
        jobs = re.findall(r"^  ([a-z-]+):$", ci.split("\njobs:\n", 1)[1], re.M)
        self.assertEqual(sorted(needed), sorted(set(jobs) - {"ci-ok", "live-repositories"}))
        for job in needed:
            self.assertIn("${{ needs.%s.result }}" % job, gate)

    def test_packaging_runs_for_every_file_the_package_is_made_with(self):
        listed = re.search(r"\n    paths:\n((?:      - .*\n)+)", self.workflow("package.yml")).group(1)
        patterns = [line.strip()[2:] for line in listed.splitlines()]
        used = {"client/project.yml", "scripts/package_app.sh"}
        for script in ("package_app.sh", "lib_artifact.sh"):
            text = (ROOT / "scripts" / script).read_text()
            used |= {"scripts/" + name for name in re.findall(r"(?:REPO_ROOT/scripts|ARTIFACT_SCRIPTS)/([\w-]+\.(?:sh|py))", text)}
            used |= {"client/" + name for name in re.findall(r"ARTIFACT_CLIENT/([\w-]+\.entitlements)", text)}
        # Skipped on a runner, which brings its own JDK.
        used.remove("scripts/fetch_vendor_jdk.sh")
        self.assertIn("scripts/record_cds.py", used)
        self.assertIn("client/java.entitlements", used)
        for path in sorted(used):
            with self.subTest(path=path):
                self.assertTrue((ROOT / path).is_file())
                self.assertTrue(any(fnmatch.fnmatchcase(path, pattern) for pattern in patterns))

    def test_only_java_may_compile_code_at_run_time(self):
        import plistlib
        jit = {"com.apple.security.cs.allow-jit", "com.apple.security.cs.allow-unsigned-executable-memory"}
        for path in sorted((ROOT / "client").glob("*.entitlements")):
            with self.subTest(path=path.name):
                granted = {key for key, value in plistlib.loads(path.read_bytes()).items() if value}
                self.assertEqual(granted & jit, jit if path.name == "java.entitlements" else set())

    def test_jitpack_serves_only_its_own_modules_and_they_wait_for_a_maintainer(self):
        lock = (ROOT / "engine/gradle.lockfile").read_text()
        locked = set(re.findall(r"^(com\.github\.[^:]+):([^:]+):", lock, re.M))
        # From Maven Central, despite its name.
        locked.remove(("com.github.albfernandez", "juniversalchardet"))
        settings = (ROOT / "settings.gradle.kts").read_text()
        allowed = set(re.findall(r'includeModule\("([^"]+)", "([^"]+)"\)', settings.split("https://jitpack.io", 1)[1]))
        self.assertEqual(locked, allowed)

        merge, held = self.workflow("dependabot-auto-merge.yml").split("- name: Turn on auto-merge")[1].split("- name: Leave ")
        dependabot = (ROOT / ".github/dependabot.yml").read_text()
        for group in sorted({group for group, _ in allowed}):
            with self.subTest(group=group):
                condition = f"contains(steps.meta.outputs.dependency-names, '{group}')"
                self.assertIn(f"&& !{condition}", merge)
                self.assertIn(f"|| {condition}", held)
                self.assertIn(f'- "{group}:*"', dependabot)


if __name__ == "__main__":
    unittest.main()
