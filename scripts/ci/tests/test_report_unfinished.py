"""A test step cut short by its deadline still names the test in flight and the planned tests that never started."""
import importlib.util
from pathlib import Path
import sys
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts/ci"))
spec = importlib.util.spec_from_file_location("report_unfinished", ROOT / "scripts/ci/report_unfinished.py")
unfinished = importlib.util.module_from_spec(spec)
spec.loader.exec_module(unfinished)

LOG = """
Test Case '-[ClubhouseGoUITests.TerminalUITests testOne]' started.
Test Case '-[ClubhouseGoUITests.TerminalUITests testOne]' passed (2.000 seconds).
Test Case '-[ClubhouseGoUITests.TerminalUITests testTwo]' started.
"""


class UnfinishedStepTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        source = self.root / "Annex/AnnexUITests/TerminalUITests.swift"
        source.parent.mkdir(parents=True)
        source.write_text(textwrap.dedent("""
            final class TerminalUITests: ReliableUITestCase {
                func testOne() {}
                func testTwo() {}
                func testThree() {}
            }
            """))
        (source.parent / "SearchUITests.swift").write_text("final class SearchUITests: ReliableUITestCase { func testFind() {} }\n")

    def tearDown(self):
        self.directory.cleanup()

    def test_names_the_test_in_flight_and_every_planned_test_that_never_started(self):
        lines, open_case, never = unfinished.report(
            "-only-testing:ClubhouseGoUITests/TerminalUITests -only-testing:ClubhouseGoUITests/SearchUITests/testFind",
            LOG, self.root)
        self.assertEqual(open_case, "ClubhouseGoUITests/TerminalUITests/testTwo")
        self.assertEqual(never, ["ClubhouseGoUITests/SearchUITests/testFind", "ClubhouseGoUITests/TerminalUITests/testThree"])
        self.assertTrue(lines[0].startswith("::error::The test step ended while"))

    def test_a_target_selection_honours_skips_and_an_empty_log_reports_everything(self):
        _, open_case, never = unfinished.report(
            "-only-testing:ClubhouseGoUITests -skip-testing:ClubhouseGoUITests/SearchUITests", "", self.root)
        self.assertIsNone(open_case)
        self.assertEqual(never, [f"ClubhouseGoUITests/TerminalUITests/{m}" for m in ("testOne", "testThree", "testTwo")])

    def test_a_retried_test_that_finished_is_not_in_flight(self):
        log = LOG + "Test Case '-[ClubhouseGoUITests.TerminalUITests testTwo]' failed (3.0 seconds).\n"
        self.assertIsNone(unfinished.progress(log)[2])


if __name__ == "__main__":
    unittest.main()
