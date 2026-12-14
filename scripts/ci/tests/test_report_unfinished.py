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

    def test_fixture_classes_in_a_test_file_plan_no_test_methods(self):
        source = self.root / "Annex/AnnexTests/ComposerTests.swift"
        source.parent.mkdir(parents=True)
        source.write_text(textwrap.dedent("""
            @MainActor final class ComposerTests: XCTestCase {
                func testSend() {}
            }
            extension ComposerTests {
                func testReturn() {}
            }
            @MainActor final class ComposerServiceSpy: CompanionService {
                func send() {}
            }
            """))
        (source.parent / "ReleaseOnlyTests.swift").write_text("#if !DEBUG\nfinal class ReleaseOnlyTests: XCTestCase { func testRelease() {} }\n#endif\n")
        _, _, never = unfinished.report("-only-testing:ClubhouseGoTests", "", self.root)
        self.assertEqual(never, ["ClubhouseGoTests/ComposerTests/testReturn", "ClubhouseGoTests/ComposerTests/testSend"])

    def test_a_finished_case_whose_started_line_was_garbled_did_start(self):
        log = ("Test Case '-[ClubhouseGoUITests.TerminalUITests testOne]' sta2026-12-09 app output\n"
               "Test Case '-[ClubhouseGoUITests.TerminalUITests testOne]' passed (2.000 seconds).\n")
        _, _, never = unfinished.report("-only-testing:ClubhouseGoUITests/TerminalUITests/testOne", log, self.root)
        self.assertEqual(never, [])

    def test_a_swift_testing_run_cut_short_names_its_test_in_flight(self):
        log = LOG.replace("testTwo]' started.", "testTwo]' passed (1.0 seconds).") + textwrap.dedent("""
            ◇ Test run started.
            ◇ Suite PasteTests started.
            ◇ Test pastes() started.
            ✔ Test pastes() passed after 0.018 seconds.
            ✔ Suite PasteTests passed after 0.020 seconds.
            ◇ Suite PrivacyTests started.
            ◇ Test case passing 1 argument hidden → .tab to bounded(hidden:) started.
            ◇ Test snapshotIsBounded() started.
            """)
        lines, open_case, _ = unfinished.report("-only-testing:ClubhouseGoUITests/TerminalUITests/testOne", log, self.root)
        self.assertEqual(open_case, "Swift Testing PrivacyTests/snapshotIsBounded()")
        self.assertIn("::error::The test step ended while Swift Testing PrivacyTests/snapshotIsBounded() was running", lines)
        self.assertIn("Swift Testing run cut short: started 2, finished 1", lines)

    def test_a_finished_swift_testing_run_has_nothing_in_flight(self):
        log = "◇ Test run started.\n◇ Suite S started.\n◇ Test t() started.\n✘ Test t() recorded an issue at S.swift:1:1\n" \
              "✘ Test t() failed after 1.0 seconds with 1 issue.\n✘ Test run with 1 test in 1 suite failed after 1.0 seconds.\n"
        self.assertEqual(unfinished.swift_progress(log), (True, True, 1, 1, None))


if __name__ == "__main__":
    unittest.main()
