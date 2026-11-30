import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "src"
sys.path.insert(0, str(SRC))
import wait_for_user  # noqa: E402


class FakeClock:
    def __init__(self, start=0.0):
        self.t = float(start)

    def now(self):
        return self.t

    def sleep(self, dt):
        self.t += float(dt)


class WaitForUserTest(unittest.TestCase):
    def test_completes_after_user_interaction_and_idle(self):
        clk = FakeClock()
        # t=0..3: user idle (10s), t=4..7: user active in System Settings (idle 0.5s), t=8..16: idle grows to 9s
        def hid_idle():
            t = clk.now()
            if t < 4:
                return 10.0
            if t < 8:
                return 0.5
            return t - 7.0

        def frontmost():
            return "System Settings" if clk.now() >= 4 else "Terminal"

        res = wait_for_user.run_wait(
            idle_seconds=8.0,
            timeout_seconds=60.0,
            poll_interval=1.0,
            clock=clk.now,
            sleep_fn=clk.sleep,
            hid_idle_fn=hid_idle,
            frontmost_fn=frontmost,
        )
        self.assertEqual(res["status"], "completed")
        self.assertTrue(res["condition_met"])
        self.assertTrue(res["interacted"])
        self.assertIn("System Settings", res["summary"])
        self.assertIn("idle 8 s", res["summary"])

    def test_until_helper_trusted_returns_immediately_when_met(self):
        clk = FakeClock()
        progress_calls = []

        def helper_trusted():
            return clk.now() >= 20.0

        def hid_idle():
            return 0.5 if 5.0 <= clk.now() <= 19.0 else 10.0

        def frontmost():
            return "System Settings" if 5.0 <= clk.now() <= 20.0 else "Terminal"

        res = wait_for_user.run_wait(
            idle_seconds=8.0,
            timeout_seconds=120.0,
            app="System Settings",
            until="helper_trusted",
            poll_interval=1.0,
            progress_interval=10.0,
            on_progress=lambda e, msg: progress_calls.append((e, msg)),
            clock=clk.now,
            sleep_fn=clk.sleep,
            hid_idle_fn=hid_idle,
            frontmost_fn=frontmost,
            helper_trusted_fn=helper_trusted,
        )
        self.assertEqual(res["status"], "completed")
        self.assertTrue(res["condition_met"])
        self.assertIn("Lanes Helper now trusted", res["summary"])
        self.assertGreaterEqual(len(progress_calls), 1)

    def test_single_call_cap_returns_still_waiting_and_emits_progress(self):
        clk = FakeClock()
        progress = []

        res = wait_for_user.run_wait(
            idle_seconds=8.0,
            timeout_seconds=600.0,
            max_call_seconds=35.0,
            until="helper_trusted",
            poll_interval=1.0,
            progress_interval=15.0,
            on_progress=lambda e, msg: progress.append((e, msg)),
            clock=clk.now,
            sleep_fn=clk.sleep,
            hid_idle_fn=lambda: 50.0,
            frontmost_fn=lambda: "Finder",
            helper_trusted_fn=lambda: False,
        )
        self.assertEqual(res["status"], "still_waiting")
        self.assertFalse(res["condition_met"])
        self.assertGreaterEqual(len(progress), 2)

    def test_app_interaction_switch_away_and_window_closed_and_file_exists(self):
        clk = FakeClock()
        res_switch = wait_for_user.run_wait(
            idle_seconds=8.0,
            timeout_seconds=60.0,
            app="System Settings",
            poll_interval=1.0,
            clock=clk.now,
            sleep_fn=clk.sleep,
            hid_idle_fn=lambda: 0.5 if clk.now() < 6 else 3.0,
            frontmost_fn=lambda: "System Settings" if 2 <= clk.now() < 6 else "ChatGPT",
        )
        self.assertEqual(res_switch["status"], "completed")
        self.assertIn("System Settings", res_switch["summary"])

        clk2 = FakeClock()
        res_win = wait_for_user.run_wait(
            timeout_seconds=30.0,
            app="System Settings",
            window_title="Accessibility",
            until="window_closed",
            poll_interval=1.0,
            clock=clk2.now,
            sleep_fn=clk2.sleep,
            hid_idle_fn=lambda: 5.0,
            frontmost_fn=lambda: "System Settings",
            window_present_fn=lambda a, w: clk2.now() < 4.0,
        )
        self.assertEqual(res_win["status"], "completed")
        self.assertIn("Accessibility closed", res_win["summary"])

        clk3 = FakeClock()
        res_file = wait_for_user.run_wait(
            timeout_seconds=30.0,
            until="file_exists:/tmp/fake-ready",
            poll_interval=1.0,
            clock=clk3.now,
            sleep_fn=clk3.sleep,
            hid_idle_fn=lambda: 5.0,
            frontmost_fn=lambda: "Finder",
            file_exists_fn=lambda p: clk3.now() >= 3.0,
        )
        self.assertEqual(res_file["status"], "completed")
        self.assertIn("file exists", res_file["summary"])

        with self.assertRaises(ValueError):
            wait_for_user.run_wait(until="not_a_real_condition")


if __name__ == "__main__":
    unittest.main()
