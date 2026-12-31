"""scripts/idle_cost.py: what counts as too much, and whether a state was reached at all."""
import pathlib
import subprocess
import sys
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import idle_cost  # noqa: E402


def result(app=(0.1, 0.5), engine=(0.2, 17), display=False, memory=(110, 73)):
    rows = {who: {"cpu_percent": cost[0], "wakeups_per_second": cost[1], "memory_mb": held}
            for who, cost, held in (("app", app, memory[0]), ("engine", engine, memory[1])) if cost}
    return {"processes": rows, "display_on": display}


class IdleCostTests(unittest.TestCase):
    def test_a_quiet_app_passes_in_every_state(self):
        for name in idle_cost.LIMITS:
            self.assertEqual(idle_cost.over_limit(name, result()), [], name)

    def test_what_1_7_0_cost_is_refused(self):
        # A paused video woke the processor 109 times a second.
        self.assertEqual(len(idle_cost.over_limit("paused", result(app=(0.65, 108.8)))), 1)
        # A minimized one kept the display on.
        self.assertEqual(idle_cost.over_limit("playing-minimized", result(app=(7.5, 24), display=True)),
                         ["playing-minimized: the app keeps the display on"])

    def test_a_busy_or_missing_process_is_refused(self):
        self.assertIn("engine used 9.00 %", idle_cost.over_limit("home-minimized", result(engine=(9, 17)))[0])
        self.assertIn("wasn't there", idle_cost.over_limit("closed", result(engine=None))[0])

    def test_twice_the_memory_is_refused_until_a_video_was_opened(self):
        self.assertEqual(idle_cost.over_limit("home-front", result(memory=(250, 150))),
                         ["home-front: the app and the engine hold 400 MB, more than 320 MB"])
        self.assertEqual(idle_cost.over_limit("paused", result(memory=(250, 150))), [])

    def test_a_process_that_is_ending_is_left_out(self):
        listed = subprocess.CompletedProcess([], 0, stdout="    1     0   0:01.50 /sbin/launchd -x\n  812     1   0:00.00 \n")
        with mock.patch.object(idle_cost.subprocess, "run", return_value=listed):
            self.assertEqual(idle_cost.processes(), {1: (0, 1.5, "/sbin/launchd -x")})

    def test_playing_in_view_has_no_limit(self):
        self.assertEqual(idle_cost.over_limit("playing", result(app=(90, 500), display=True)), [])

    def test_a_state_that_was_not_reached_is_noticed(self):
        both = "Smoke, Home, {}, false, 870, 489, 1024, 681"
        self.assertTrue(idle_cost.placed("paused", both.format("false")))
        self.assertFalse(idle_cost.placed("paused", both.format("true")))
        self.assertTrue(idle_cost.placed("paused-minimized", both.format("true")))
        self.assertFalse(idle_cost.placed("closed", both.format("false")))
        self.assertTrue(idle_cost.placed("closed", "Home, false, 1024, 681"))
        self.assertFalse(idle_cost.placed("home-minimized", "Home, false, 1024, 681"))
        self.assertFalse(idle_cost.placed("paused", ""))

    def test_processor_time_as_ps_prints_it(self):
        self.assertAlmostEqual(idle_cost.clock("0:12.34"), 12.34)
        self.assertAlmostEqual(idle_cost.clock("75:05.00"), 4505)
        self.assertAlmostEqual(idle_cost.clock("1:02:03.50"), 3723.5)
        self.assertAlmostEqual(idle_cost.clock("2-00:00:01"), 172801)


if __name__ == "__main__":
    unittest.main()
