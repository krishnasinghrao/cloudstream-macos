"""The player test set's servers and report (scripts/player-set)."""
import array
import http.client
import importlib.util
import json
import math
from pathlib import Path
import shutil
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
TOOLS = ROOT / "scripts/player-set"


def load(name):
    spec = importlib.util.spec_from_file_location(f"player_set_{name}", TOOLS / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


report, server = load("report"), load("server")
PLAN = json.loads((TOOLS / "clips.json").read_text())


class ServerTests(unittest.TestCase):
    def serve(self, hosts, size=300_000):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        folder = Path(work.name).resolve()
        (folder / "secret").write_text("outside")
        root = folder / "clips"
        root.mkdir()
        self.root = root
        self.data = bytes(range(256)) * (size // 256)
        for name in ("clip.mkv", "2.ts", "3.ts"):
            (root / name).write_bytes(self.data)
        running = server.Server(("127.0.0.1", 0), server.make_handler(str(root), hosts))
        threading.Thread(target=running.serve_forever, daemon=True).start()
        self.addCleanup(running.server_close)
        self.addCleanup(running.shutdown)
        return f"http://127.0.0.1:{running.server_address[1]}"

    def get(self, url, **headers):
        try:
            with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=20) as reply:
                return reply.status, reply.read(), reply.headers
        except urllib.error.HTTPError as error:
            return error.code, b"", error.headers

    def test_serves_whole_files_and_ranges_and_nothing_outside(self):
        base = self.serve({"plain": server.Host()})
        self.assertEqual(self.get(base + "/plain/clip.mkv")[:2], (200, self.data))
        status, body, headers = self.get(base + "/plain/clip.mkv", Range="bytes=10-19")
        self.assertEqual((status, body), (206, self.data[10:20]))
        self.assertEqual(headers["Content-Range"], f"bytes 10-19/{len(self.data)}")
        self.assertEqual(self.get(base + "/plain/clip.mkv", Range=f"bytes={len(self.data)}-")[0], 416)
        for path in ("/plain/../secret", "/plain/%2e%2e/secret", "/plain/", "/other/clip.mkv", "/"):
            with self.subTest(path=path):
                self.assertEqual(self.get(base + path)[0], 404)

    def test_limits_each_connection(self):
        base = self.serve({"slow": server.Host(connection=300_000)})
        start = time.monotonic()
        self.get(base + "/slow/clip.mkv")
        self.assertGreater(time.monotonic() - start, 0.7)

    def test_refuses_past_its_request_limit(self):
        base = self.serve({"refuses": server.Host(requests=2)})
        self.assertEqual([self.get(base + "/refuses/clip.mkv")[0] for _ in range(3)], [200, 200, 429])
        self.assertEqual(json.loads(self.get(base + "/stats/refuses")[1])["refused"], 1)

    def test_cuts_the_connection(self):
        base = self.serve({"drops": server.Host(cut=100_000)})
        with self.assertRaises(Exception):
            self.get(base + "/drops/clip.mkv")

    def test_a_piece_fails_once(self):
        base = self.serve({"flaky": server.Host(flaky=3)})
        self.assertEqual([self.get(base + "/flaky/" + name)[0] for name in ("2.ts", "2.ts", "3.ts")], [503, 200, 200])

    def test_a_silent_host_never_answers(self):
        base = self.serve({"silent": server.Host(silent=True)})
        with self.assertRaises(TimeoutError):
            urllib.request.urlopen(base + "/silent/clip.mkv", timeout=0.5)

    def test_a_far_host_takes_its_time_and_wants_its_header(self):
        base = self.serve({"far": server.Host(trip=0.1, thinks=0.05, needs="Referer")})
        connection = http.client.HTTPConnection(base.removeprefix("http://"), timeout=20)
        self.addCleanup(connection.close)
        took = []
        for headers, status in (({}, 403), ({"Referer": "https://player.test/"}, 200)):
            start = time.monotonic()
            connection.request("GET", "/far/clip.mkv", headers=headers)
            reply = connection.getresponse()
            took.append(time.monotonic() - start)
            reply.read()
            self.assertEqual(reply.status, status)
        self.assertTrue(took[0] > 0.44, "a new connection takes three round trips more")
        self.assertTrue(0.14 < took[1] < 0.4, "a kept one doesn't")

    def test_a_locked_host_refuses_the_pieces_of_a_dash_stream_only(self):
        base = self.serve({"locked": server.Host(locked=True)})
        self.assertEqual([self.get(base + "/locked/" + name)[0] for name in ("clip.mkv", "2.ts")], [200, 200])
        (self.root / "chunk-stream0-00001.m4s").write_bytes(b"piece")
        self.assertEqual(self.get(base + "/locked/chunk-stream0-00001.m4s")[0], 403)

    def test_a_line_that_changes(self):
        base = self.serve({"rising": server.Host(line=300_000, change=(0.5, 30_000_000)), "stops": server.Host(line=300_000, change=(0.5, 0))})
        start = time.monotonic()
        self.assertEqual(self.get(base + "/rising/clip.mkv")[1], self.data)
        self.assertTrue(0.4 < time.monotonic() - start < 0.95)
        with urllib.request.urlopen(base + "/stops/clip.mkv", timeout=1) as reply:
            with self.assertRaises(TimeoutError):
                reply.read()

    @unittest.skipUnless(shutil.which("openssl"), "openssl is not installed")
    def test_speaks_only_the_encryption_it_is_asked_to(self):
        with tempfile.TemporaryDirectory() as work:
            folder = Path(work)
            (folder / "clip.mkv").write_bytes(b"x" * 1000)
            subprocess.run([TOOLS / "make_certificates.sh", folder / "tls"], check=True, capture_output=True)
            process = subprocess.Popen([sys.executable, "-I", TOOLS / "server.py", folder, "--tls", folder / "tls"], stdout=subprocess.PIPE, text=True)
            try:
                ports = json.loads(process.stdout.readline())

                def fetch(name, version=None):
                    context = ssl.create_default_context(cafile=folder / "tls/authority.pem")
                    if version:
                        context.maximum_version = version
                    with urllib.request.urlopen(f"https://127.0.0.1:{ports[name]}/plain/clip.mkv", context=context, timeout=20) as reply:
                        return len(reply.read())

                self.assertEqual(fetch("tls12"), 1000)
                self.assertEqual(fetch("tls13"), 1000)
                for refused in (lambda: fetch("tls13", ssl.TLSVersion.TLSv1_2), lambda: fetch("untrusted")):
                    with self.assertRaises((urllib.error.URLError, ssl.SSLError)):
                        refused()
            finally:
                process.kill()
                process.wait()
                process.stdout.close()


def good_run():
    """Results that meet every expectation of clips.json."""
    results = [{"kind": "versions", "name": "player", "engine": "mpv v1", "ffmpeg": "9"}]
    for clip in PLAN["clips"]:
        result = {"kind": "clip", "name": clip["file"], "played": clip.get("plays", True), "firstMs": 200}
        if result["played"]:
            result |= {"seekMs": 100, "fps": 24.0, "memoryMB": 400, "channels": clip.get("channels", 1), "sounds": clip.get("sounds", 1),
                       "subtitles": clip.get("subtitles", 0), "height": clip.get("height", 1080)}
        results.append(result)
    results += [{"kind": "connection", "name": entry["name"], "played": True, "firstMs": 500, "playedSeconds": 40.0, "waitedSeconds": 2.0}
                for entry in PLAN["connections"]]
    results += [{"kind": "change", "name": entry["name"], "played": True, "firstMs": 500, "playedSeconds": 44.0, "waitedSeconds": 0.0, "gapMs": 300,
                 "source": entry.get("source", len(entry["links"])), "height": 1080}
                for entry in PLAN["changes"]]
    results += [{"kind": "start", "name": entry["name"], "played": True, "firstMs": 300, "aheadMs": 5, "longestGapMs": 50, "skipped": 0}
                for entry in PLAN["starts"]]
    results.append({"kind": "closing", "name": "The app's window", "played": True, "keptMB": 1.0, "alive": 0})
    return results


def changed(results, name, **fields):
    return [result | fields if result["name"] == name else result for result in results]


class ReportTests(unittest.TestCase):
    def test_a_good_run_passes_alone_and_against_itself(self):
        for before in (None, good_run()):
            text, problems = report.compare(PLAN, good_run(), before)
            self.assertEqual(problems, [])
            self.assertIn("Nothing is missing", text)

    def test_what_a_run_gets_wrong(self):
        good = good_run()
        for name, fields, words in (
            ("base", {}, None),
            ("h264-4k.mp4", {"played": False, "reason": "open"}, "h264-4k.mp4: doesn't play (open)"),
            ("web-page.mp4", {"played": True}, "web-page.mp4: plays, which it can't"),
            ("flac-71.mkv", {"channels": 2}, "flac-71.mkv: channels is 2, not 8"),
            ("hls-languages/index.m3u8", {"sounds": 1}, "hls-languages/index.m3u8: sounds is 1, not 2"),
            ("hevc-hlg.mkv", {"seekMs": None}, "hevc-hlg.mkv: a jump didn't arrive"),
            ("24 Mbit/s line", {"played": False}, "24 Mbit/s line: no picture (unknown)"),
            ("First source never answers", {"firstMs": 15_000}, "First source never answers: firstMs is 15000, 14000 at most"),
            ("DASH from far away, another source on the same line", {"source": 2},
             "DASH from far away, another source on the same line: source 2 plays, not 1"),
        ):
            with self.subTest(name=name):
                self.assertEqual(report.compare(PLAN, changed(good, name, **fields))[1], [words] if words else [])
        for name, problems in (("TLS 1.2, file", ["TLS 1.2, file: no secure connection (open)"]), ("TLS 1.3 only, stream", [])):
            refused = {"kind": "encryption", "name": name, "played": False, "reason": "open"}
            self.assertEqual(report.compare(PLAN, good + [refused])[1], problems)
        self.assertIn("alac.mp4: no result", report.compare(PLAN, [r for r in good if r["name"] != "alac.mp4"])[1])

    def test_what_got_worse(self):
        good = good_run()
        slow, change, line = (next(entry["name"] for entry in PLAN[kind] if "most" not in entry) for kind in ("connections", "changes", "starts"))
        for name, fields, worse in (
            ("base", {}, False), ("h264-4k.mp4", {"firstMs": 600}, False), ("h264-4k.mp4", {"firstMs": 900}, True),
            ("h264-4k.mp4", {"fps": 20.0}, False), ("h264-4k.mp4", {"fps": 8.0}, True), ("mpeg2.ts", {"subtitles": 1}, True),
            (slow, {"waitedSeconds": 5.0}, False), (slow, {"waitedSeconds": 9.0}, True), (slow, {"playedSeconds": 20.0}, True),
            (change, {"gapMs": 900}, False), (change, {"gapMs": 1500}, True), (change, {"waitedSeconds": 3.0}, True),
            (line, {"aheadMs": -25}, False), (line, {"aheadMs": -45}, True), (line, {"skipped": 20}, True),
            # Judged by its own limit, whatever the older player did.
            ("First source never answers", {"firstMs": 11_000}, False),
            ("The app's window", {"keptMB": 4.0}, False), ("The app's window", {"keptMB": 20.0}, True), ("The app's window", {"alive": 1}, True),
        ):
            with self.subTest(name=name, fields=fields):
                problems = report.compare(PLAN, changed(good, name, **fields), good)[1]
                self.assertEqual(bool(problems), worse, problems)
                # The other way round it got better.
                self.assertEqual([p for p in report.regressions(good, changed(good, name, **fields)) if "subtitles" not in p], [])

    def test_changed_numbers_show_both(self):
        text = report.compare(PLAN, changed(good_run(), "24 Mbit/s line", waitedSeconds=0.5), good_run())[0]
        self.assertRegex(text, r"\| 24 Mbit/s line \| 500 \| 40 \| 2 → 0\.5 \|")

    def sound(self, began, offset, seconds=5, delay=20):
        """A beep every half second from `offset`, over a quiet tone, as the loopback records it."""
        rate, blocks = report.RATE, b""
        samples = array.array("f", (
            (0.8 if (t := i / rate - offset) >= 0 and t % 0.5 < 0.05 else 0.0) * math.sin(2 * math.pi * 1000 * i / rate)
            + (0.06 * math.sin(2 * math.pi * 3000 * i / rate) if i / rate >= offset else 0) for i in range(rate * seconds)))
        for at in range(0, len(samples), 480):
            chunk = samples[at:at + 480]
            blocks += struct.pack("<QI", began + delay * 1_000_000 + int(at * 1e9 / rate), len(chunk)) + chunk.tobytes()
        return blocks

    def log(self, frames, name="Sound with the picture"):
        return "Test Case started\nPLAYERSET " + json.dumps({"kind": "start", "name": name, "played": True, "startedAtNs": 1_000_000_000, "frames": frames})

    def test_lays_the_sound_beside_the_picture(self):
        shown = 1_300_000_000
        steady = [[shown + int(n * 1e9 / 24), n] for n in range(110)]
        [result] = report.collect(self.log(steady), self.sound(shown, 0))
        self.assertNotIn("frames", result)
        self.assertEqual((result["firstMs"], result["skipped"], result["longestGapMs"]), (300, 0, 42))
        self.assertAlmostEqual(result["soundMs"], 320, delta=3)
        self.assertAlmostEqual(result["aheadMs"], 0, delta=3)
        # A picture that starts 80 ms ahead of its sound and is right a second later.
        early = [[shown + int(n * 1e9 / 24) - (80_000_000 if n < 24 else 0), n] for n in range(110)]
        [result] = report.collect(self.log(early), self.sound(shown, 0))
        self.assertAlmostEqual(result["aheadMs"], 80, delta=42)
        self.assertGreater(result["aheadMs"], 35)

    def test_a_sound_that_begins_later_is_not_a_fault(self):
        shown = 1_300_000_000
        steady = [[shown + int(n * 1e9 / 24), n] for n in range(110)]
        [result] = report.collect(self.log(steady, "Sound 80 ms after the picture"), self.sound(shown, 0.08))
        self.assertAlmostEqual(result["aheadMs"], 0, delta=3)

    def test_without_a_recording_only_the_sound_is_missing(self):
        [result] = report.collect(self.log([[1_200_000_000, 0], [1_300_000_000, 3]]))
        self.assertEqual((result["firstMs"], result["longestGapMs"], result["skipped"]), (200, 100, 2))
        self.assertNotIn("aheadMs", result)

    def test_command_line_fails_on_a_problem(self):
        with tempfile.TemporaryDirectory() as work:
            good, bad = Path(work) / "good.json", Path(work) / "bad.json"
            good.write_text(json.dumps(good_run()))
            bad.write_text(json.dumps(changed(good_run(), "alac.mp4", played=False)))
            run = lambda *files: subprocess.run([sys.executable, str(TOOLS / "report.py"), "compare", *map(str, files)], capture_output=True, text=True)
            self.assertEqual(run(good, bad).returncode, 0)
            self.assertEqual(run(good, Path(work) / "missing.json").returncode, 0)
            worse = run(bad, good)
            self.assertEqual(worse.returncode, 1)
            self.assertIn("alac.mp4: played before", worse.stdout)


class PlanTests(unittest.TestCase):
    def test_every_connection_goes_to_a_known_host(self):
        hosts = server.make_hosts()
        for entry in PLAN["connections"] + PLAN["starts"]:
            self.assertIn(entry["path"].split("/", 1)[0], hosts)
        for entry in PLAN["changes"]:
            self.assertLessEqual({link.split("/", 1)[0] for link in entry["links"]}, hosts.keys())
        self.assertEqual({entry["server"] for entry in PLAN["encryption"]}, {"tls12", "tls13", "untrusted"})


if __name__ == "__main__":
    unittest.main()
