"""The hosted job's stall sampler: which test is running, which process is the app, and when a sample is taken."""

import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import sample_stalls


def case(name: str, state: str) -> str:
    return f"Test Case '-[ClubhouseGoTests.{name}]' {state}.\n"


class SampleStallsTests(unittest.TestCase):
    def test_names_only_a_test_that_is_still_running(self):
        started = case("ChatTests testOpens", "started")
        self.assertEqual(sample_stalls.running_test(started + "app output\n"), "ChatTests testOpens")
        self.assertIsNone(sample_stalls.running_test(started + case("ChatTests testOpens", "passed (1.0 seconds)")))
        self.assertIsNone(sample_stalls.running_test("building\n"))

    def test_finds_the_app_and_not_a_process_that_mentions_it(self):
        path = "/sim/data/Containers/Bundle/Application/1/ClubhouseGo.app/ClubhouseGo"
        self.assertEqual(sample_stalls.app_process([f" 7 90.0 0:01.00 /usr/bin/sample {path}",
                                                    f"12 80.0 0:09.00 {path} -flag"]), "12")
        self.assertIsNone(sample_stalls.app_process(["7 1.0 0:01.00 /usr/bin/log"]))

    def test_a_refused_sample_is_retried_as_root_and_otherwise_explained(self):
        refused = subprocess.CompletedProcess([], 255, b"", b"not allowed\n")
        stacks = subprocess.CompletedProcess([], 0, b"Call graph:\n  1 main\n", b"")
        with mock.patch.object(sample_stalls.subprocess, "run", side_effect=[refused, stacks]) as run:
            self.assertEqual(sample_stalls.stacks_of("12"), "Call graph:\n  1 main\n")
        self.assertEqual([call.args[0][0] for call in run.call_args_list], ["sample", "sudo"])
        slow = subprocess.TimeoutExpired("sample", 60)
        with mock.patch.object(sample_stalls.subprocess, "run", side_effect=[slow, refused]):
            text = sample_stalls.stacks_of("12")
        self.assertIn("timed out after 60 seconds", text)
        self.assertIn("exit 255: not allowed", text)

    def test_samples_a_quiet_test_a_bounded_number_of_times(self):
        taken = []

        def finished(test, quiet, destination):
            taken.append(destination.name)

        with tempfile.TemporaryDirectory() as folder, \
                mock.patch.multiple(sample_stalls, QUIET=0.1, PER_TEST=2, PER_RUN=2, record=finished):
            log = Path(folder, "log")
            log.write_text(case("ChatTests testStalls", "started"))
            thread = threading.Thread(target=sample_stalls.watch, args=(log, Path(folder, "stalls")), daemon=True)
            thread.start()
            thread.join(10)
            self.assertFalse(thread.is_alive())
        self.assertEqual(taken, ["ChatTests.testStalls-1.txt", "ChatTests.testStalls-2.txt"])


if __name__ == "__main__":
    unittest.main()
