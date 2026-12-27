"""Exercise bounded simulator startup decisions without launching any simulator."""
import subprocess
import unittest
from unittest.mock import Mock

import ios_simulator_preview as preview


LIVE_APP = "127 0 UIKitApplication:app.hikatube.ios[abc][rb-legacy]\n"


class SimulatorStartupTests(unittest.TestCase):
    def test_process_filter_requires_exact_bundle_and_live_pid(self):
        output = LIVE_APP + "\n".join([
            "128 0 UIKitApplication:app.hikatube.ios.other[abc][rb-legacy]",
            "129 0 UIKitApplication:other.app.hikatube.ios[abc][rb-legacy]",
            "130 0 app.hikatube.ios",
            "- 0 UIKitApplication:app.hikatube.ios[abc][rb-legacy]",
            "0 0 UIKitApplication:app.hikatube.ios[abc][rb-legacy]",
            "not-a-pid 0 UIKitApplication:app.hikatube.ios[abc][rb-legacy]",
        ])
        self.assertEqual(preview.live_app_processes(output), (127,))

    def test_successful_launch_still_requires_process_verification(self):
        runner = Mock(side_effect=["app.hikatube.ios: 127", LIVE_APP])
        self.assertEqual(preview.launch_verified_app("test-device", runner=runner), (127,))
        self.assertEqual(runner.call_args_list[1].args,
                         ("xcrun", "simctl", "spawn", "test-device", "launchctl", "list"))

    def test_timed_out_launch_with_live_app_does_not_launch_twice(self):
        runner = Mock(side_effect=[subprocess.TimeoutExpired("launch", 120), LIVE_APP])
        self.assertEqual(preview.launch_verified_app("test-device", runner=runner), (127,))
        self.assertEqual(runner.call_count, 2)

    def test_missing_app_retries_only_the_same_bundle_once(self):
        runner = Mock(side_effect=[subprocess.TimeoutExpired("launch", 120), "", "launched", LIVE_APP])
        self.assertEqual(preview.launch_verified_app("test-device", runner=runner), (127,))
        launches = [call for call in runner.call_args_list if call.args[2] == "launch"]
        self.assertEqual(len(launches), 2)
        for call in launches:
            self.assertEqual(call.args,
                             ("xcrun", "simctl", "launch", "test-device", preview.BUNDLE_IDENTIFIER))

    def test_two_missing_processes_are_a_failure(self):
        runner = Mock(side_effect=["launched", "", subprocess.TimeoutExpired("launch", 120), ""])
        with self.assertRaisesRegex(RuntimeError, "two launch attempts"):
            preview.launch_verified_app("test-device", runner=runner)
        self.assertEqual(runner.call_count, 4)

    def test_explicit_launch_and_process_query_errors_propagate(self):
        for responses in ([subprocess.CalledProcessError(1, "launch")],
                          ["launched", subprocess.TimeoutExpired("launchctl", 20)]):
            with self.subTest(responses=responses):
                runner = Mock(side_effect=responses)
                with self.assertRaises((subprocess.CalledProcessError, subprocess.TimeoutExpired)):
                    preview.launch_verified_app("test-device", runner=runner)
                self.assertEqual(runner.call_count, len(responses))


if __name__ == "__main__":
    unittest.main()
