"""Run: python3 -m unittest discover -s scripts/ci/repeat/tests"""
import importlib.util
import io
import json
import pathlib
import re
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout

ROOT = pathlib.Path(__file__).resolve().parents[4]
spec = importlib.util.spec_from_file_location("repeat", pathlib.Path(__file__).resolve().parents[1] / "repeat.py")
repeat = importlib.util.module_from_spec(spec)
spec.loader.exec_module(repeat)

UI = "Annex/AnnexUITests/AlphaUITests.swift"
UNIT = "Annex/AnnexTests/BetaTests.swift"


def tests_json(bundle, suite, cases):
    """cases: {method: [result per run]} in xcresulttool's shape."""
    nodes = []
    for method, runs in cases.items():
        node = {"nodeType": "Test Case", "name": f"{method}()", "result": "Failed" if "Failed" in runs else runs[0]}
        if len(runs) > 1:
            node["children"] = [{"nodeType": "Repetition", "name": f"Iteration {i}", "result": r}
                                for i, r in enumerate(runs, 1)]
        nodes.append(node)
    return {"testNodes": [{"nodeType": "Test Plan", "children": [{"nodeType": "UI test bundle", "name": bundle,
            "children": [{"nodeType": "Test Suite", "name": suite, "children": nodes}]}]}]}


class Fixture(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = pathlib.Path(directory.name)
        for path, text in {
            UI: "final class AlphaUITests: XCTestCase {\n func testOne() {}\n func testTwo() {}\n}\n",
            UNIT: "@Suite struct BetaSuite {\n @Test func checks() {}\n}\n",
        }.items():
            (self.root / path).parent.mkdir(parents=True, exist_ok=True)
            (self.root / path).write_text(text)


class PlanTests(Fixture):
    def test_classes_methods_and_hosted_names_become_only_testing_flags(self):
        self.assertEqual(repeat.plan("AlphaUITests, AlphaUITests/testTwo()\nClubhouseGoTests/BetaSuite AlphaUITests",
                                     "5", self.root),
                         ("-only-testing:ClubhouseGoUITests/AlphaUITests "
                          "-only-testing:ClubhouseGoUITests/AlphaUITests/testTwo "
                          "-only-testing:ClubhouseGoTests/BetaSuite", 5))

    def test_mistyped_or_unsafe_names_and_counts_are_rejected(self):
        for tests, iterations in [("", "5"), ("MissingUITests", "5"), ("AlphaUITests/testThree", "5"),
                                  ("AlphaUITests;rm", "5"), ("AlphaUITests/testOne/x", "5"),
                                  ("-skip-testing:AlphaUITests", "5"), ("AlphaUITests", "0"),
                                  ("AlphaUITests", "101"), ("AlphaUITests", "ten")]:
            with self.assertRaises(repeat.PlanError, msg=(tests, iterations)):
                repeat.plan(tests, iterations, self.root)
        with redirect_stderr(io.StringIO()), redirect_stdout(io.StringIO()) as out:
            self.assertEqual(repeat.main(["plan", "--tests", "Nope", "--iterations", "2", "--root", str(self.root)]), 1)
        self.assertEqual(out.getvalue(), "")


class ReportTests(Fixture):
    SELECTION = "-only-testing:ClubhouseGoUITests/AlphaUITests"

    def problems(self, cases, iterations=3, until_failure=False, selection=SELECTION):
        data = tests_json("ClubhouseGoUITests", "AlphaUITests", cases)
        return repeat.report(data, selection, iterations, until_failure, self.root)

    def test_all_runs_passing_is_green_and_counted(self):
        lines, problems = self.problems({"testOne": ["Passed"] * 3, "testTwo": ["Passed"] * 3})
        self.assertEqual(problems, [])
        self.assertIn("| `ClubhouseGoUITests/AlphaUITests/testOne` | 3 | 3 | 0 | 0 |", lines)

    def test_one_failed_iteration_is_red(self):
        _, problems = self.problems({"testOne": ["Passed", "Failed", "Passed"], "testTwo": ["Passed"] * 3})
        self.assertEqual(problems, ["ClubhouseGoUITests/AlphaUITests/testOne failed 1 of 3 runs"])

    def test_short_or_missing_runs_are_red(self):
        _, problems = self.problems({"testOne": ["Passed"] * 2})
        self.assertEqual(problems, ["ClubhouseGoUITests/AlphaUITests/testTwo was selected but produced no result",
                                    "ClubhouseGoUITests/AlphaUITests/testOne ran 2 of 3 times"])
        _, empty = repeat.report({}, self.SELECTION, 3, False, self.root)
        self.assertIn("the result bundle holds no test result", empty)

    def test_skips_and_a_single_iteration_are_not_short(self):
        _, problems = self.problems({"testOne": ["Skipped"], "testTwo": ["Passed"] * 3})
        self.assertEqual(problems, [])
        _, problems = self.problems({"testOne": ["Passed"], "testTwo": ["Passed"]}, iterations=1)
        self.assertEqual(problems, [])

    def test_until_failure_excuses_early_stops_only_after_a_failure(self):
        _, problems = self.problems({"testOne": ["Failed"], "testTwo": ["Passed"]}, until_failure=True)
        self.assertEqual(problems, ["ClubhouseGoUITests/AlphaUITests/testOne failed 1 of 1 runs"])
        _, problems = self.problems({"testOne": ["Passed"], "testTwo": ["Passed"]}, until_failure=True)
        self.assertEqual(len(problems), 2)

    def test_unreadable_details_fail(self):
        with redirect_stdout(io.StringIO()):
            self.assertEqual(repeat.main(["report", str(self.root / "absent.json"), f"--selection={self.SELECTION}",
                                          "--iterations", "3", "--root", str(self.root)]), 1)


class WorkflowTests(unittest.TestCase):
    workflow = (ROOT / ".github/workflows/ci-repeat.yml").read_text()

    def test_the_pull_request_smoke_names_a_real_test(self):
        name = re.search(r"TESTS: \$\{\{ github.event_name == 'pull_request' && '([^']+)'", self.workflow)[1]
        selection, _ = repeat.plan(name, "2", ROOT)
        self.assertEqual(selection, f"-only-testing:ClubhouseGoUITests/{name}")

    def test_selection_flags_are_passed_so_argparse_does_not_read_them_as_options(self):
        self.assertIn('--selection="$SELECTION"', self.workflow)
        self.assertNotIn('--selection "$SELECTION"', self.workflow)

    def test_the_simulator_boots_after_the_build(self):
        build = self.workflow.index("      - name: Build for testing\n")
        self.assertGreater(self.workflow.index("boot-simulator:"), build)
        self.assertGreater(self.workflow.index("xcrun simctl boot "), build)

    def test_the_job_outlasts_its_step_deadlines_so_it_still_reports(self):
        job = self.workflow.split("\n  repeat:\n", 1)[1]
        limit = int(re.search(r"^    timeout-minutes: (\d+)$", job, re.MULTILINE)[1])
        steps = [int(minutes) for minutes in re.findall(r"^        timeout-minutes: (\d+)$", job, re.MULTILINE)]
        self.assertGreaterEqual(limit, sum(steps) + 10)

    def test_one_macos_job_without_retries(self):
        self.assertEqual(self.workflow.count("runs-on: macos-26"), 1)
        self.assertNotIn("matrix:", self.workflow)
        self.assertNotIn("-retry-tests-on-failure", self.workflow)


if __name__ == "__main__":
    unittest.main()
