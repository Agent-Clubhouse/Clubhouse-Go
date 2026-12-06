"""The iPad lane runs as two bounded serial jobs whose deadlines cover the measured worst case."""
from pathlib import Path
import re
import sys
import unittest

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import ui_scope  # noqa: E402

# Measured on main (issue #658), before the #805 containment and #867 device-copy cases. Budget the new cases
# with the planner's unsampled estimate until CI supplies its own timing.
MEASURED_MAX = {"hosted tests": 16.2, "UI smoke": 3.8}
SMOKE = {"FeedbackTriggersUITests/testClearQueuedFeedbackIsReachableFromEnrollmentSheetAndSettings",
         "FeedbackTriggersUITests/testHeldReportsRequireConfirmationAndCanBeClearedWhileUnenrolled",
         "CompanionAgentTreeUITests/testProjectUsesSameTreeAndCrossProjectCaption",
         "CompanionDispatcherPresentationUITests/testSidebarOrCompactLauncherPresentsAboveTheWholeSceneAndReturnsHome",
         "CompanionSettingsRegroupUITests/testSettingsNamesTheActualDeviceWithoutRenamingPairedComputers"}


class IPadLaneTests(unittest.TestCase):
    def setUp(self):
        workflow = (ROOT / ".github/workflows/ci.yml").read_text()
        self.block = re.search(r"\n  ipad-tests:\n(.*?)(?=\n  [\w-]+:\n)", workflow, re.S).group(1)
        self.entries = []
        for chunk in self.block.split("          - name: ")[1:]:
            name = chunk.split("\n", 1)[0]
            selection = re.search(r"selection: (?:>-\n)?(.*?)\n            step-minutes", chunk, re.S).group(1).split()
            step = float(re.search(r"step-minutes: (\d+)", chunk).group(1))
            job = float(re.search(r"job-minutes: (\d+)", chunk).group(1))
            self.entries.append((name, selection, step, job))

    def test_two_serial_jobs_cover_the_hosted_bundle_and_all_declared_ui_methods(self):
        self.assertIn("max-parallel: 1", self.block)
        names = {name: selection for name, selection, _, _ in self.entries}
        self.assertEqual(names["hosted tests"], ["-only-testing:ClubhouseGoTests"])
        self.assertEqual({flag.split("ClubhouseGoUITests/", 1)[1] for flag in names["UI smoke"]}, SMOKE)

    def test_deadlines_cover_the_measured_worst_case_and_each_job_outlasts_its_step(self):
        self.assertIn("timeout-minutes: ${{ matrix.job-minutes }}", self.block)
        self.assertIn("timeout-minutes: ${{ matrix.step-minutes }}", self.block)
        for name, _, step, job in self.entries:
            unmeasured = (len(SMOKE) - 3) * ui_scope.UNSAMPLED_SECONDS / 60 if name == "UI smoke" else 0
            self.assertLessEqual(MEASURED_MAX[name] + unmeasured + ui_scope.JOB_RESERVE_MINUTES, step, name)
            self.assertGreaterEqual(job, ui_scope.JOB_SETUP_MINUTES + step + ui_scope.UPLOAD_MINUTES, name)

    def test_no_retries_on_ipad_and_every_planned_test_is_checked(self):
        self.assertNotIn("-retry-tests-on-failure", self.block)
        self.assertIn("--no-retries-in ClubhouseGoTests --no-retries-in ClubhouseGoUITests", self.block)
        self.assertIn('python3 scripts/ci/verify_selection.py "$TEST_SELECTION" TestResults/tests.json', self.block)

    def test_the_planner_still_reads_the_ipad_ui_classes(self):
        self.assertEqual(ui_scope.Inventory(ROOT).ipad_classes(), {s.split("/")[0] for s in SMOKE})


if __name__ == "__main__":
    unittest.main()
