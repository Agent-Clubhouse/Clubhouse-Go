"""The hosted job's stall sampler: which test is running, which process is the app, and when a sample is taken."""

import subprocess
import sys
import tempfile
import threading
import time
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

    def test_a_missing_sample_says_why(self):
        stacks = subprocess.CompletedProcess([], 0, b"Call graph:\n  1 main\n", b"")
        refused = subprocess.CompletedProcess([], 255, b"", b"not allowed\n")
        slow = subprocess.TimeoutExpired("sample", 180)
        with mock.patch.object(sample_stalls.subprocess, "run", side_effect=[stacks, refused, slow]):
            self.assertEqual(sample_stalls.stacks_of("12"), "Call graph:\n  1 main\n")
            self.assertIn("exit 255: not allowed", sample_stalls.stacks_of("12"))
            self.assertIn("timed out after 180 seconds", sample_stalls.stacks_of("12"))

    def test_a_report_says_when_it_began_and_what_runs_by_its_end(self):
        with tempfile.TemporaryDirectory() as folder:
            log, report = Path(folder, "log"), Path(folder, "report.txt")
            log.write_text(case("ChatTests testStalls", "started"))

            def slow_stacks(app):
                log.write_text(case("ChatTests testNext", "started"))
                return "Call graph:"

            with mock.patch.multiple(sample_stalls, output_of=lambda *_: "12 1.0 0:01.00 /x/ClubhouseGo.app/ClubhouseGo",
                                     stacks_of=slow_stacks), \
                    mock.patch.object(sample_stalls.time, "gmtime", side_effect=[time.gmtime(0), time.gmtime(60)]):
                sample_stalls.record("ChatTests testStalls", 10, log, report)
            lines = report.read_text().splitlines()
        self.assertEqual(lines[:3], ["ChatTests testStalls", "quiet for 10 s at 00:00:00Z",
                                     "running when the report was done: ChatTests testNext"])

    def test_samples_a_quiet_test_a_bounded_number_of_times(self):
        taken = []

        def finished(test, quiet, log, destination):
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
