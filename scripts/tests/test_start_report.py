"""The start report, on small client and engine logs written the way the app writes them."""
from pathlib import Path
import json
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/start_report.py"
sys.path.insert(0, str(ROOT / "scripts"))
import start_report  # noqa: E402


def client_line(event, ts, **fields):
    return json.dumps({"event": event, "ts": ts, **{k: str(v) for k, v in fields.items()}}, sort_keys=True)


def engine_line(event, ts, **fields):
    return json.dumps({"ts": ts, "level": "INFO", "event": event, "fields": fields})


class StartReport(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.TemporaryDirectory()
        self.addCleanup(self.work.cleanup)
        self.dir = Path(self.work.name)
        self.client = self.dir / "client.log"
        self.daemon = self.dir / "daemon.log"
        # The rotated client file holds the oldest start.
        (self.dir / "client.log.1").write_text("\n".join([
            client_line("player.start", "2026-12-11T10:00:00Z", path="resolved", links_ms=10, first_link_ms=4010,
                        load_ms=4100, opened_ms=6100, frame_ms=7000, links=3, challenges=0, mirror=1),
        ]) + "\n")
        self.client.write_text("\n".join([
            "not json",
            client_line("player.start", "2026-12-12T10:00:00Z", path="resolved", links_ms=20, first_link_ms=9020,
                        load_ms=9100, opened_ms=12100, frame_ms=13000, links=5, challenges=1, mirror=2),
            client_line("player.start", "2026-12-12T11:00:00Z", path="early", first_link_ms=100, load_ms=200,
                        opened_ms=1200, frame_ms=1500, links=2, challenges=0, mirror=1, retried=1),
            client_line("player.start_ended", "2026-12-12T12:00:00Z", path="resolved", links_ms=15, outcome="closed",
                        ms=8000, links=0, challenges=0, mirror=0),
            client_line("solve.finished", "2026-12-12T10:00:05Z", outcome="passed", seconds=4),
            client_line("solve.finished", "2026-12-12T10:01:05Z", outcome="timeout", seconds=18, page="check"),
            client_line("player.failed", "2026-12-12T12:30:00Z", reason="x"),
        ]) + "\n")
        self.daemon.write_text("\n".join([
            engine_line("worker.started", "2026-12-12T10:00:01Z", installation="a", pid=1, sandboxed=True, ms=3200, waitMs=0),
            engine_line("worker.started", "2026-12-12T10:05:01Z", installation="b", pid=2, sandboxed=True, ms=5200, waitMs=1500),
            engine_line("worker.evicted", "2026-12-12T10:06:01Z", installation="a"),
            engine_line("worker.started", "2026-12-12T10:06:05Z", installation="a", pid=3, sandboxed=True, ms=4200, waitMs=0,
                        sinceStopMs=3000),
            engine_line("search.finished", "2026-12-12T10:06:09Z", extensions=8, started=2, outcome="complete", ms=900),
            engine_line("search.finished", "2026-12-12T10:06:19Z", extensions=8, started=1, outcome="replaced", ms=200),
        ]) + "\n")

    def run_report(self, since=None):
        since_at = start_report.datetime.fromisoformat(since) if since else None
        return start_report.collect([self.client], [self.daemon], since_at)

    def test_counts_every_start_and_the_share_that_never_showed_a_frame(self):
        r = self.run_report()
        self.assertEqual(r["starts"], 4)
        self.assertEqual(r["first_frame"]["n"], 3)
        self.assertEqual(r["first_frame"]["median"], 7000)
        self.assertEqual(r["ended_share"], 0.25)
        self.assertEqual(r["ended_without_frame"]["closed"]["median"], 8000)

    def test_splits_by_path_and_stage(self):
        r = self.run_report()
        self.assertEqual(r["by_path"]["resolved"]["n"], 2)
        self.assertEqual(r["by_path"]["early"]["median"], 1500)
        # The early start never asked for links itself, so it has no links gap.
        self.assertEqual(r["stages"]["links to first link"]["n"], 2)
        self.assertEqual(r["stages"]["links to first link"]["median"], 6500)
        self.assertEqual(r["stages"]["open the stream"]["n"], 3)
        self.assertEqual(r["stages"]["open the stream"]["median"], 2000)

    def test_each_version_stands_against_the_goal(self):
        with self.client.open("a") as log:
            for at, frame in (("13:00", 3000), ("13:10", 9000)):
                log.write(client_line("player.start", f"2026-12-12T{at}:00Z", path="resolved", frame_ms=frame) + "\n")
                if frame == 3000:
                    log.write(client_line("app.started", "2026-12-12T13:05:00Z", version="1.8.0", build=90) + "\n")
        r = self.run_report()
        self.assertEqual(list(r["by_version"]), ["unknown", "1.8.0"])
        self.assertEqual((r["by_version"]["unknown"]["within_4s"], r["by_version"]["unknown"]["ended"]), (0.5, 1))
        self.assertEqual((r["by_version"]["1.8.0"]["n"], r["by_version"]["1.8.0"]["within_8s"]), (1, 0.0))
        self.assertIn("1.8.0: 1, median 9.0 s", start_report.render(r))

    def test_challenges_mirrors_retries_and_workers(self):
        r = self.run_report()
        self.assertEqual(r["with_challenge"]["n"], 1)
        self.assertEqual(r["without_challenge"]["n"], 2)
        self.assertEqual(r["challenges"], {"passed": 1, "timeout": 1})
        self.assertEqual(r["timeout_pages"], {"check": 1})
        self.assertEqual(r["worker_restarts_within_30s"], 1)
        self.assertEqual((r["searches"], r["starts_per_search"]), (2, 1.5))
        self.assertEqual(r["later_mirror"], 1)
        self.assertEqual(r["retried"], 1)
        self.assertEqual(r["worker_start"]["n"], 3)
        self.assertEqual(r["worker_start"]["median"], 4200)
        self.assertEqual(r["worker_wait"]["max"], 1500)

    def test_since_leaves_out_older_lines(self):
        r = self.run_report(since="2026-12-12T00:00:00+00:00")
        self.assertEqual(r["starts"], 3)
        self.assertEqual(r["by_path"]["resolved"]["n"], 1)

    def test_command_line_prints_text_and_json(self):
        text = subprocess.run([sys.executable, str(SCRIPT), "--client", str(self.client), "--daemon", str(self.daemon)],
                              capture_output=True, text=True, check=True).stdout
        self.assertIn("Starts: 4 (3 reached a frame, 25% ended without one)", text)
        self.assertIn("closed: 1, median 8.0 s", text)
        data = json.loads(subprocess.run(
            [sys.executable, str(SCRIPT), "--client", str(self.client), "--daemon", str(self.daemon),
             "--since", "2026-12-12", "--json"], capture_output=True, text=True, check=True).stdout)
        self.assertEqual(data["starts"], 3)

    def test_missing_logs_give_an_empty_report(self):
        r = start_report.collect([self.dir / "none.log"], [self.dir / "none-daemon.log"], None)
        self.assertEqual(r["starts"], 0)
        self.assertIn("Starts: 0", start_report.render(r))


if __name__ == "__main__":
    unittest.main()
