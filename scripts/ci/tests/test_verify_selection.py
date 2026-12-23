"""A planned UI selection must execute as planned, and the workflow must feed it immutable inputs."""
import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location("verify_selection", ROOT / "scripts/ci/verify_selection.py")
verify = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verify)


def write(root, path, text):
    target = root / path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(textwrap.dedent(text))


class ExecutionVerificationTests(unittest.TestCase):
    """Every declared method of a selected class must report; a skip counts only behind a documented guard."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        write(self.root, "Annex/AnnexUITests/TerminalUITests.swift", """
            final class TerminalUITests: ReliableUITestCase {
                func testOne() {}
                func testLive() throws { try XCTSkipUnless(false, "live only") }
            }
            """)
        write(self.root, "Annex/AnnexTests/StoreTests.swift", "final class StoreTests: XCTestCase { func testStore() {} }\n")

    def tearDown(self):
        self.directory.cleanup()

    @staticmethod
    def record(cases):
        bundles = {}
        for (bundle, suite, method), result in cases.items():
            bundles.setdefault(bundle, {}).setdefault(suite, []).append(
                {"nodeType": "Test Case", "name": f"{method}()", "result": result})
        return {"testNodes": [{"nodeType": "Test Plan", "children": [
            {"nodeType": "UI test bundle" if b.endswith("UITests") else "Unit test bundle", "name": b, "children": [
                {"nodeType": "Test Suite", "name": s, "children": c} for s, c in suites.items()]} for b, suites in bundles.items()]}]}

    def check(self, selection, cases):
        return verify.problems(selection, self.record(cases), self.root)

    def test_all_declared_methods_with_a_guarded_skip_pass(self):
        ran = {("ClubhouseGoUITests", "TerminalUITests", "testOne"): "Passed",
               ("ClubhouseGoUITests", "TerminalUITests", "testLive"): "Skipped",
               ("ClubhouseGoTests", "StoreTests", "testStore"): "Passed"}
        self.assertEqual(self.check("-only-testing:ClubhouseGoUITests/TerminalUITests -only-testing:ClubhouseGoTests", ran), [])

    def test_a_missing_method_fails_even_when_another_case_in_the_class_ran(self):
        ran = {("ClubhouseGoUITests", "TerminalUITests", "testLive"): "Skipped"}
        self.assertEqual(self.check("-only-testing:ClubhouseGoUITests/TerminalUITests", ran),
                         ["ClubhouseGoUITests/TerminalUITests/testOne was selected but produced no result"])

    def test_an_unguarded_skip_is_not_execution(self):
        ran = {("ClubhouseGoUITests", "TerminalUITests", "testOne"): "Skipped",
               ("ClubhouseGoUITests", "TerminalUITests", "testLive"): "Skipped"}
        self.assertEqual(self.check("-only-testing:ClubhouseGoUITests/TerminalUITests", ran),
                         ["ClubhouseGoUITests/TerminalUITests/testOne was skipped without a documented skip guard"])

    def test_a_target_selection_needs_an_executed_case_and_a_passing_bundle_cannot_hide_it(self):
        only_skips = {("ClubhouseGoUITests", "TerminalUITests", "testLive"): "Skipped",
                      ("ClubhouseGoTests", "StoreTests", "testStore"): "Passed"}
        self.assertEqual(self.check("-only-testing:ClubhouseGoUITests -skip-testing:ClubhouseGoUITests/X", only_skips),
                         ["ClubhouseGoUITests was selected but executed no test case"])

    def test_each_source_is_cleaned_once_however_many_classes_are_asked_about(self):
        with mock.patch.object(verify, "code_only", wraps=verify.code_only) as clean:
            for _ in range(3):
                self.assertEqual(verify.declared(self.root, "ClubhouseGoUITests", "TerminalUITests"),
                                 {"testOne": False, "testLive": True})
                self.assertIsNone(verify.declared(self.root, "ClubhouseGoUITests", "Absent"))
        self.assertEqual(clean.call_count, 1)

    def test_an_edited_source_is_read_again(self):
        path = "Annex/AnnexTests/StoreTests.swift"
        self.assertEqual(verify.declared(self.root, "ClubhouseGoTests", "StoreTests"), {"testStore": False})
        write(self.root, path, "final class StoreTests: XCTestCase { func testStore() {}; func testMore() {} }\n")
        self.assertEqual(verify.declared(self.root, "ClubhouseGoTests", "StoreTests"), {"testStore": False, "testMore": False})

    def test_an_edit_that_keeps_the_length_is_read_again(self):
        path = "Annex/AnnexTests/StoreTests.swift"
        write(self.root, path, "final class StoreTests: XCTestCase { func testOld() {} }\n")
        os.utime(self.root / path, ns=(1, 1))
        self.assertEqual(verify.declared(self.root, "ClubhouseGoTests", "StoreTests"), {"testOld": False})
        write(self.root, path, "final class StoreTests: XCTestCase { func testNew() {} }\n")
        os.utime(self.root / path, ns=(2, 2))
        self.assertEqual(verify.declared(self.root, "ClubhouseGoTests", "StoreTests"), {"testNew": False})

    def test_method_selectors_and_unknown_classes(self):
        ran = {("ClubhouseGoUITests", "TerminalUITests", "testOne"): "Passed"}
        self.assertEqual(self.check("-only-testing:ClubhouseGoUITests/TerminalUITests/testOne", ran), [])
        self.assertEqual(self.check("-only-testing:ClubhouseGoUITests/GoneUITests", ran),
                         ["ClubhouseGoUITests/GoneUITests was selected but its source class was not found"])


    def test_a_setup_guard_covers_every_method_and_string_braces_do_not_leak_guards(self):
        write(self.root, "Annex/AnnexUITests/LiveUITests.swift", """
            final class LiveUITests: ReliableUITestCase {
                override func setUpWithError() throws { try XCTSkipUnless(false, "live only") }
                func testA() {}
                func testB() {}
            }
            """)
        write(self.root, "Annex/AnnexUITests/BraceUITests.swift", """
            final class BraceUITests: ReliableUITestCase {
                func testOpen() { let s = "{" // }
                }
                func testLive() throws { try XCTSkipUnless(false, "live only") }
            }
            """)
        skipped = {("ClubhouseGoUITests", "LiveUITests", m): "Skipped" for m in ("testA", "testB")}
        self.assertEqual(self.check("-only-testing:ClubhouseGoUITests/LiveUITests", skipped), [])
        both = {("ClubhouseGoUITests", "BraceUITests", m): "Skipped" for m in ("testOpen", "testLive")}
        self.assertEqual(self.check("-only-testing:ClubhouseGoUITests/BraceUITests", both),
                         ["ClubhouseGoUITests/BraceUITests/testOpen was skipped without a documented skip guard"])

    def test_a_class_owns_its_body_and_extensions_but_not_its_files_fixture_classes(self):
        write(self.root, "Annex/AnnexTests/ComposerTests.swift", """
            final class ComposerTests: XCTestCase {
                func testSend() {}
            }
            extension ComposerTests {
                func testReturn() {}
            }
            final class ComposerSpy: CompanionService {
                func record() {}
            }
            final class SiblingTests: XCTestCase {
                func testSibling() {}
            }
            """)
        self.assertEqual(verify.declared(self.root, "ClubhouseGoTests", "ComposerTests"),
                         {"testSend": False, "testReturn": False})
        self.assertEqual(verify.declared(self.root, "ClubhouseGoTests", "ComposerSpy"), {})
        self.assertEqual(verify.declared(self.root, "ClubhouseGoTests", "SiblingTests"), {"testSibling": False})


class SelectionWorkflowTests(unittest.TestCase):
    def setUp(self):
        self.workflow = (ROOT / ".github/workflows/ci.yml").read_text()

    def test_changes_come_from_one_immutable_local_diff(self):
        self.assertIn('git diff --name-status -M "$DIFF_BASE" HEAD > changed-files.txt', self.workflow)
        self.assertIn("BASE=HEAD^1\n", self.workflow)
        self.assertIn("python3 scripts/ci/ui_scope.py changed-files.txt --diff changes.diff --manifest impact-manifest.json", self.workflow)
        self.assertIn("fetch-depth: 2", self.workflow)
        self.assertNotIn("/files", self.workflow, "No paginated, racing PR files API")

    def test_planned_selection_is_verified_after_running(self):
        self.assertIn('python3 scripts/ci/verify_selection.py "$TEST_SELECTION" TestResults/tests.json || result_status=1', self.workflow)
        self.assertIn("TEST_SELECTION: ${{ matrix.selection }}", self.workflow)
        self.assertIn("--tests-json-output TestResults/tests.json", self.workflow)

    def test_full_runs_daily_by_dispatch_and_by_label_without_write_access(self):
        self.assertIn("schedule:", self.workflow)
        self.assertIn("workflow_dispatch:", self.workflow)
        self.assertIn("grep -qx 'ci:full'", self.workflow)
        self.assertNotIn("labeled", self.workflow.split("jobs:")[0])
        self.assertNotIn("actions: write", self.workflow)
        self.assertFalse((ROOT / ".github/workflows/ci-full-label.yml").exists())

    def plan_outputs(self, event, labels=()):
        """Run the plan step's own shell with a stubbed label lookup and an empty diff; its $GITHUB_OUTPUT lines."""
        step = self.workflow.split("      - name: Choose lanes and UI shards\n", 1)[1].split("\n      # The selection", 1)[0]
        script = "\n".join(line[10:] for line in step.split("        run: |\n", 1)[1].splitlines())
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / "scripts").symlink_to(ROOT / "scripts")
            for name, body in {"gh": "".join(f"echo '{label}'\n" for label in labels), "git": ""}.items():
                (work / name).write_text("#!/bin/sh\n" + body)
                (work / name).chmod(0o755)
            env = dict(os.environ, PATH=directory + os.pathsep + os.environ["PATH"], GITHUB_EVENT_NAME=event,
                       GITHUB_OUTPUT=str(work / "output"), GITHUB_REPOSITORY="o/r", PR_NUMBER="1", PUSHED_COMMITS="[]",
                       DIFF_BASE="HEAD^1")
            result = subprocess.run(["bash", "-c", script], cwd=work, env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            return (work / "output").read_text().splitlines()

    def test_the_live_ci_full_label_reaches_the_jobs_through_the_plan(self):
        self.assertIn("full=true", self.plan_outputs("pull_request", ["bug", "ci:full"]))
        self.assertNotIn("full=true", self.plan_outputs("pull_request", ["bug", "ci:full-ish"]))
        self.assertIn("      full: ${{ steps.plan.outputs.full }}\n", self.workflow)
        # A re-run repeats the event payload, so no job may decide from the payload's labels.
        self.assertNotIn("github.event.pull_request.labels", self.workflow)
        for job in ("release-build", "ui-tests", "hosted-tests", "ipad-tests"):
            header = self.workflow.split(f"\n  {job}:\n", 1)[1].split("    runs-on:", 1)[0]
            self.assertIn("needs.changes.outputs.full == 'true')", header, job)
            self.assertRegex(header, r"needs: (changes\n|\[changes, )", job)

    def test_the_schedule_has_its_own_concurrency_group_and_a_failed_label_lookup_fails(self):
        self.assertIn("github.event_name == 'schedule' && '-schedule'", self.workflow)
        self.assertIn('LABELS=$(gh api "repos/$GITHUB_REPOSITORY/issues/$PR_NUMBER/labels"', self.workflow)


if __name__ == "__main__":
    unittest.main()
