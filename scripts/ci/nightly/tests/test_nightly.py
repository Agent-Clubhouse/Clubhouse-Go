"""Tests for the nightly whole-inventory lane (issue #665): plan.py, shard_results.py and collect.py.

The plan is checked against the real tree; result handling against trimmed `xcresulttool` output from real CI runs
(tests/fixtures). No simulator, build or network is used.
"""
import contextlib
import io
import json
from pathlib import Path
import shutil
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
NIGHTLY = HERE.parent
ROOT = NIGHTLY.parents[2]
sys.path.insert(0, str(NIGHTLY))
import collect  # noqa: E402
import plan  # noqa: E402
import shard_results  # noqa: E402

FIXTURES = HERE / "fixtures"


def fixture(name):
    return json.loads((FIXTURES / name).read_text())


def methods_of(inventory, selector):
    return [selector] if "/" in selector else [f"{selector}/{m}" for m in inventory.methods[selector]]


class PlanOnTheRealTree(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.inventory = plan.ui_scope.Inventory(ROOT)
        cls.result = plan.plan(ROOT, quarantine_path=Path("/nonexistent/quarantine.json"))

    def test_every_ui_method_is_planned_exactly_once(self):
        planned = [name for shard in self.result["shards"] for s in shard["tests"] for name in methods_of(self.inventory, s)]
        every = {f"{c}/{m}" for c, ms in self.inventory.methods.items() for m in ms}
        self.assertEqual(len(planned), len(set(planned)))
        self.assertEqual(set(planned), every)
        self.assertEqual(self.result["inventory"]["methods"], len(every))

    def test_shards_are_balanced_and_fit_the_job_limit(self):
        minutes = [s["minutes"] for s in self.result["shards"]]
        self.assertLessEqual(max(minutes), 1.15 * min(minutes), "balance within 15% (#657)")
        ceiling = plan.JOB_LIMIT_MINUTES - plan.JOB_OVERHEAD_MINUTES - plan.GUARD_RESERVE_MINUTES
        self.assertLessEqual(max(minutes), ceiling)
        self.assertLessEqual(self.result["estimate"]["longest_job_minutes"], plan.JOB_LIMIT_MINUTES)

    def test_shard_count_is_in_the_planned_range(self):
        self.assertTrue(15 <= len(self.result["shards"]) <= 24, len(self.result["shards"]))

    def test_plan_is_deterministic(self):
        again = plan.plan(ROOT, quarantine_path=Path("/nonexistent/quarantine.json"))
        self.assertEqual(again["shards"], self.result["shards"])

    def test_selections_are_plain_only_testing_flags(self):
        for shard in self.result["shards"]:
            for flag in shard["selection"].split():
                self.assertRegex(flag, r"^-only-testing:ClubhouseGoUITests/\w+(/\w+)?$")

    def test_ipad_job_keeps_ci_yml_regressions_and_the_whole_hosted_bundle(self):
        self.assertTrue(self.result["ipad_ui"])
        for selector in self.result["ipad_ui"]:
            self.assertTrue(self.inventory.exists(selector), selector)

    def test_github_output_lines(self):
        out, err = io.StringIO(), io.StringIO()
        with tempfile.TemporaryDirectory() as tmp:
            plan.main(["--quarantine", str(Path(tmp) / "none.json"), "--plan", str(Path(tmp) / "p.json")], out, err)
            lines = dict(line.split("=", 1) for line in out.getvalue().splitlines())
            self.assertEqual(json.loads(lines["ui-shards"])["include"][0]["index"], 1)
            self.assertEqual(lines["quarantine"], "false")
            self.assertTrue(lines["ipad-selection"].startswith("-only-testing:ClubhouseGoTests"))
            self.assertTrue((Path(tmp) / "p.json").exists())


class Quarantine(unittest.TestCase):
    def run_plan(self, content):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "quarantine.json"
            path.write_text(content if isinstance(content, str) else json.dumps(content))
            return plan.plan(ROOT, quarantine_path=path)

    def test_unprotected_ui_test_leaves_the_gating_shards_but_still_runs(self):
        target = "CompanionHeaderReflowUITests"
        result = self.run_plan({"tests": [{"selector": target, "issue": 1}]})
        gating = {s for shard in result["shards"] for s in shard["tests"]}
        self.assertNotIn(target, gating)
        self.assertFalse(any(s.startswith(target + "/") for s in gating))
        self.assertEqual(result["quarantine"]["ui"], [target])
        self.assertEqual(result["quarantine"]["selection"], f"-only-testing:ClubhouseGoUITests/{target}")

    def test_protected_entries_are_refused_and_stay_gating(self):
        protected = "CompanionPermissionMenuUITests/testFullAccessConfirmationExplainsUnpromptedEditsAndCommands"
        result = self.run_plan([protected, "ClubhouseGoUITests/CompanionGrantRequestUITests"])
        self.assertEqual(result["quarantine"]["ui"], [])
        self.assertEqual(len(result["quarantine"]["rejected_protected"]), 2)
        gating = {s for shard in result["shards"] for s in shard["tests"]}
        self.assertTrue(protected in gating or "CompanionPermissionMenuUITests" in gating)

    def test_a_whole_class_holding_a_protected_method_is_refused(self):
        result = self.run_plan(["CompanionDispatcherUITests"])
        self.assertEqual(result["quarantine"]["ui"], [])
        self.assertEqual(result["quarantine"]["rejected_protected"], ["CompanionDispatcherUITests"])

    def test_hosted_entries_are_reported_separately_not_excluded(self):
        result = self.run_plan({"entries": ["ClubhouseGoTests/CompanionWakeFocusTests/testBlockedStdoutNeverDelaysWakeDiagnosticProducers"]})
        self.assertEqual(result["quarantine"]["other"], ["ClubhouseGoTests/CompanionWakeFocusTests/testBlockedStdoutNeverDelaysWakeDiagnosticProducers"])

    def test_protected_patterns_in_the_file_are_honoured(self):
        result = self.run_plan({"protected": ["ClubhouseGoTests/*Keychain*"], "tests": ["ClubhouseGoTests/CompanionKeychainTests"]})
        self.assertEqual(result["quarantine"]["other"], [])
        self.assertEqual(result["quarantine"]["rejected_protected"], ["ClubhouseGoTests/CompanionKeychainTests"])

    def test_unreadable_or_unknown_file_quarantines_nothing(self):
        for content in ("{not json", json.dumps({"something": 1})):
            result = self.run_plan(content)
            self.assertEqual(result["quarantine"]["ui"], [])
            self.assertTrue(result["warnings"])

    def test_stale_entries_are_ignored_with_a_warning(self):
        result = self.run_plan(["NoSuchUITests/testNothing"])
        self.assertEqual(result["quarantine"]["ui"], [])
        self.assertTrue(any("names no UI test" in w for w in result["warnings"]))


class Costs(unittest.TestCase):
    def test_overlay_wins_and_unsampled_methods_never_cost_a_flat_minute(self):
        inventory = plan.ui_scope.Inventory(ROOT)
        cls = sorted(inventory.methods)[0]
        method = sorted(inventory.methods[cls])[0]
        costs = plan.Costs(inventory, {"methods": {cls: {method: [600.0, 1]}}})
        self.assertAlmostEqual(costs.method(cls, method), 10.0)
        self.assertEqual(costs.sources["overlay"], 1)

    def test_collector_timings_feed_the_next_plan(self):
        inventory = plan.ui_scope.Inventory(ROOT)
        cls = sorted(inventory.methods)[0]
        method = sorted(inventory.methods[cls])[0]
        rows = [{"selector": f"ClubhouseGoUITests/{cls}/{method}", "status": "passed-on-retry", "seconds": 90.0,
                 "first_attempt_seconds": 60.0}]
        overlay = collect.timings(rows, "url", "sha")
        self.assertEqual(overlay["methods"][cls][method], [90.0, 1, 60.0, 60.0, 60.0, 30.0], "#657's row shape")
        self.assertAlmostEqual(plan.Costs(inventory, overlay).method(cls, method), 1.5)

    def test_both_table_formats(self):
        self.assertAlmostEqual(plan.row_minutes([120.0, 5, 90.0, 100.0, 130.0, 20.0], calibrate=True), 2.0)
        self.assertAlmostEqual(plan.row_minutes([60.0, 3], calibrate=True), plan.CALIBRATION * (1 + plan.RETRY_SHARE))

    def test_the_657_api_is_used_when_present(self):
        inventory = plan.ui_scope.Inventory(ROOT)
        inventory.seconds = lambda cls, method: 300.0
        costs = plan.Costs(inventory)
        cls = sorted(inventory.methods)[0]
        self.assertAlmostEqual(costs.method(cls, sorted(inventory.methods[cls])[0]), 5.0)
        self.assertEqual(costs.sources["table-api"], 1)


class InventoryGuard(unittest.TestCase):
    def test_a_file_with_two_test_classes_fails_the_plan(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Annex/AnnexUITests").mkdir(parents=True)
            (root / "Annex/AnnexUITests/Two.swift").write_text(
                "final class AUITests: ReliableUITestCase {\n func testA() {}\n}\n"
                "final class BUITests: ReliableUITestCase {\n func testB() {}\n}\n")
            with self.assertRaises(SystemExit):
                plan.check_inventory(root)

    def test_refuses_a_selector_that_is_not_an_identifier(self):
        with self.assertRaises(SystemExit):
            plan.flags(["Class/test; rm -rf /"])


class ShardResults(unittest.TestCase):
    def test_real_run_with_a_retry_a_skip_and_an_expected_failure(self):
        out = shard_results.reduce(fixture("run-46148906863-ui1-tests.json"), "UI scope 1", "ui",
                                   "-only-testing:ClubhouseGoTests", "ui:1")
        byname = {(c["suite"], c["method"]): c for c in out["cases"]}
        retried = byname[("CompanionUnicodeFocusTests", "testDraftChangedAfterBookmarkRestoreBeforeNativeMountPreservesGraphemeBytes")]
        self.assertEqual([a["result"] for a in retried["attempts"]], ["Failed", "Passed"])
        self.assertAlmostEqual(retried["first_attempt_seconds"], 30.201, places=2)
        self.assertEqual(collect.classify(retried), "passed-on-retry")
        self.assertIn("Skipped", {c["result"] for c in out["cases"]})
        self.assertIn("Expected Failure", {c["result"] for c in out["cases"]})
        self.assertEqual(out["planned"], ["ClubhouseGoTests"])
        self.assertEqual(out["key"], "ui:1")
        self.assertTrue(retried["failures"], "the first attempt's failure message is kept for the filer")

    def test_real_run_that_failed_every_attempt(self):
        out = shard_results.reduce(fixture("run-46057108342-ui2-tests.json"), "UI scope 2", "ui", "", "ui:2")
        failed = [c for c in out["cases"] if c["result"] == "Failed"]
        self.assertEqual(len(failed), 1)
        self.assertEqual([a["result"] for a in failed[0]["attempts"]], ["Failed", "Failed", "Failed"])
        self.assertEqual(collect.classify(failed[0]), "failed")

    def test_missing_or_empty_result_bundle_records_no_cases(self):
        with tempfile.TemporaryDirectory() as tmp:
            empty = Path(tmp) / "tests.json"
            empty.write_text("")
            target = Path(tmp) / "out.json"
            with contextlib.redirect_stdout(io.StringIO()):
                shard_results.main([str(empty), "--job", "j", "--kind", "ui", "--key", "ui:3", "--selection",
                                    "-only-testing:ClubhouseGoUITests/A", "--out", str(target)])
            self.assertEqual(json.loads(target.read_text())["cases"], [])


def outcome(key, kind, planned, cases, job="job"):
    return {"job": job, "kind": kind, "key": key, "planned": planned, "cases": cases}


def case(suite, method, *results, bundle="ClubhouseGoUITests"):
    final = "Passed" if results[-1] == "Passed" else results[-1]
    return {"bundle": bundle, "suite": suite, "method": method, "result": final,
            "attempts": [{"result": r, "seconds": 10.0} for r in results], "seconds": 10.0 * len(results),
            "first_attempt_seconds": 10.0}


PLAN = {"shards": [{"index": 1, "name": "Nightly UI 01 of 01", "tests": ["AUITests"]}],
        "quarantine": {"ui": [], "other": ["ClubhouseGoTests/QTests/testQ"], "rejected_protected": []},
        "protected_ui": ["CompanionPermissionMenuUITests"]}
OK_NEEDS = {job: {"result": "success"} for job in collect.GATING_JOBS}
HOSTED = [outcome("hosted-iphone", "hosted-iphone", ["ClubhouseGoTests"], [case("HTests", "testH", "Passed", bundle="ClubhouseGoTests")]),
          outcome("hosted-ipad", "hosted-ipad", ["ClubhouseGoTests"], [case("HTests", "testH", "Passed", bundle="ClubhouseGoTests")])]


class Collect(unittest.TestCase):
    def test_green_when_everything_ran_and_passed(self):
        shard = outcome("ui:1", "ui", ["ClubhouseGoUITests/AUITests"], [case("AUITests", "testA", "Passed")])
        result = collect.collect(PLAN, [shard] + HOSTED, OK_NEEDS)
        self.assertEqual(result["verdict"], "green", result["problems"])

    def test_a_pass_on_retry_is_reported_but_not_red(self):
        shard = outcome("ui:1", "ui", ["ClubhouseGoUITests/AUITests"], [case("AUITests", "testA", "Failed", "Passed")])
        result = collect.collect(PLAN, [shard] + HOSTED, OK_NEEDS)
        self.assertEqual(result["verdict"], "green")
        self.assertEqual([f["status"] for f in result["failures"]], ["passed-on-retry"])

    def test_a_gating_failure_is_red(self):
        shard = outcome("ui:1", "ui", ["ClubhouseGoUITests/AUITests"], [case("AUITests", "testA", "Failed", "Failed", "Failed")])
        result = collect.collect(PLAN, [shard] + HOSTED, OK_NEEDS)
        self.assertEqual(result["verdict"], "red")
        self.assertTrue(result["failures"][0]["gating"])

    def test_quarantined_failures_are_reported_separately_and_never_decide(self):
        shard = outcome("ui:1", "ui", ["ClubhouseGoUITests/AUITests"], [case("AUITests", "testA", "Passed")])
        hosted = outcome("hosted-iphone", "hosted-iphone", ["ClubhouseGoTests"], [case("QTests", "testQ", "Failed", bundle="ClubhouseGoTests")])
        plan_q = dict(PLAN, quarantine=dict(PLAN["quarantine"], ui=["BUITests"]))
        quarantine = outcome("quarantine", "quarantine", ["ClubhouseGoUITests/BUITests"], [case("BUITests", "testB", "Failed", "Failed", "Failed")])
        result = collect.collect(plan_q, [shard, hosted, HOSTED[1], quarantine], OK_NEEDS)
        self.assertEqual(result["verdict"], "green", result["problems"])
        self.assertEqual(sorted(f["quarantined"] for f in result["failures"]), [True, True])

    def test_a_planned_selector_without_a_result_is_red(self):
        shard = outcome("ui:1", "ui", ["ClubhouseGoUITests/AUITests", "ClubhouseGoUITests/CUITests/testC"], [case("AUITests", "testA", "Passed")])
        result = collect.collect(PLAN, [shard] + HOSTED, OK_NEEDS)
        self.assertEqual(result["verdict"], "red")
        self.assertEqual(result["failures"][0]["status"], "missing-result")

    def test_a_shard_that_left_no_outcomes_is_red_and_lists_its_tests(self):
        result = collect.collect(PLAN, HOSTED, OK_NEEDS)
        self.assertEqual(result["verdict"], "red")
        self.assertIn("ClubhouseGoUITests/AUITests", [f["selector"] for f in result["failures"]])

    def test_a_failed_or_timed_out_gating_job_is_red(self):
        shard = outcome("ui:1", "ui", ["ClubhouseGoUITests/AUITests"], [case("AUITests", "testA", "Passed")])
        needs = dict(OK_NEEDS, **{"release-build": {"result": "failure"}})
        self.assertEqual(collect.collect(PLAN, [shard] + HOSTED, needs)["verdict"], "red")

    def test_protected_failures_are_marked(self):
        shard = outcome("ui:1", "ui", ["ClubhouseGoUITests/CompanionPermissionMenuUITests"],
                        [case("CompanionPermissionMenuUITests", "testX", "Failed", "Failed", "Failed")])
        plan_p = dict(PLAN, shards=[{"index": 1, "name": "n", "tests": ["CompanionPermissionMenuUITests"]}])
        result = collect.collect(plan_p, [shard] + HOSTED, OK_NEEDS)
        self.assertTrue(result["failures"][0]["protected"])

    def test_main_writes_every_artifact(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / "results/a").mkdir(parents=True)
            shard = outcome("ui:1", "ui", ["ClubhouseGoUITests/AUITests"], [case("AUITests", "testA", "Failed", "Failed", "Failed")])
            for i, o in enumerate([shard] + HOSTED):
                (tmp / f"results/a/nightly-outcomes-{i}.json").write_text(json.dumps(o))
            (tmp / "plan.json").write_text(json.dumps(PLAN))
            (tmp / "needs.json").write_text(json.dumps(OK_NEEDS))
            with contextlib.redirect_stdout(io.StringIO()):
                code = collect.main(["--plan", str(tmp / "plan.json"), "--results", str(tmp / "results"), "--needs",
                                     str(tmp / "needs.json"), "--out", str(tmp / "out"), "--run-url", "u", "--commit", "c",
                                     "--verdict"])
            self.assertEqual(code, 1)
            for name in ("nightly-results.json", "nightly-timings.json", "failures.json", "summary.md"):
                self.assertTrue((tmp / "out" / name).exists(), name)
            failures = json.loads((tmp / "out/failures.json").read_text())["failures"]
            self.assertEqual(failures[0]["selector"], "ClubhouseGoUITests/AUITests/testA")
            self.assertEqual(failures[0]["run_url"], "u")


if __name__ == "__main__":
    unittest.main()


import file_failures  # noqa: E402

INTERFACE = {"test_id", "bundle", "run_id", "job_id", "failure_excerpt", "classification", "consecutive_green",
             "quarantined", "protected", "dry_run", "evidence"}


class FakeHelper:
    """Stands in for #659's flake_filing module: records calls; implements nothing of its logic."""

    def __init__(self):
        self.calls = []
        test = self

        class GitHub:
            def __init__(self, repo):
                self.repo = repo
        self.GitHub = GitHub

        def file_test_issue(api, **kwargs):
            test.calls.append((api.repo, kwargs))
            return {"action": "would-update", "issue": None, "key": "k", "body": ""}
        self.file_test_issue = file_test_issue


def night(verdict, commit, **status):
    return {"verdict": verdict, "commit": commit, "run_url": f"run/{commit}",
            "tests": [{"selector": s.replace("__", "/"), "status": v} for s, v in status.items()]}


class Filing(unittest.TestCase):
    def setUp(self):
        self.tonight = {"run_url": "run/now", "commit": "c-now", "verdict": "red", "tests": [
            {"selector": "ClubhouseGoUITests/AUITests/testHard", "status": "failed", "job": "j",
             "attempts": [{"result": "Failed", "seconds": 1}] * 3, "failures": ["XCTAssertTrue failed"],
             "quarantined": False, "protected": True},
            {"selector": "ClubhouseGoUITests/AUITests/testFlaky", "status": "passed-on-retry", "job": "j",
             "attempts": [{"result": "Failed", "seconds": 1}, {"result": "Passed", "seconds": 1}], "failures": ["x"],
             "quarantined": True, "protected": False},
            {"selector": "ClubhouseGoUITests/AUITests/testSlow", "status": "failed", "job": "j", "attempts": [],
             "failures": ["Test exceeded execution time allowance of 2 minutes"], "quarantined": False, "protected": False},
            {"selector": "ClubhouseGoTests/HTests/testRecovered", "status": "passed", "job": "h", "attempts": [],
             "quarantined": False, "protected": False},
            {"selector": "ClubhouseGoTests/HTests/testAlwaysGreen", "status": "passed", "job": "h", "attempts": [],
             "quarantined": False, "protected": False}]}
        self.failures = {"failures": [{"selector": "ClubhouseGoUITests/BUITests", "status": "missing-result", "job": "s"}]}
        self.history = file_failures.load_history(None) + [
            {"commit": "c1", "run_url": "run/c1", "status": {"ClubhouseGoTests/HTests/testRecovered": "passed",
                                                              "ClubhouseGoUITests/AUITests/testHard": "passed"}},
            {"commit": "c2", "run_url": "run/c2", "status": {"ClubhouseGoTests/HTests/testRecovered": "failed"}}]

    def test_calls_use_exactly_the_shared_interface_and_stay_dry(self):
        helper = FakeHelper()
        output = file_failures.run(self.tonight, self.failures, self.history, "o/r", 42, helper)
        self.assertTrue(output["dry_run"])
        for repo, kwargs in helper.calls:
            self.assertEqual(repo, "o/r")
            self.assertEqual(set(kwargs), INTERFACE)
            self.assertIs(kwargs["dry_run"], True)
            self.assertEqual(kwargs["run_id"], 42)

    def test_classification_greens_and_flags(self):
        calls, _ = file_failures.requests(self.tonight, self.history, 1)
        by = {c["test_id"]: c for c in calls}
        self.assertEqual(by["AUITests/testHard"]["classification"], "hard-red")
        self.assertTrue(by["AUITests/testHard"]["protected"])
        self.assertIn("run/c1", by["AUITests/testHard"]["evidence"], "last green nightly is cited")
        self.assertEqual(by["AUITests/testFlaky"]["classification"], "flaky")
        self.assertTrue(by["AUITests/testFlaky"]["quarantined"])
        self.assertEqual(by["AUITests/testSlow"]["classification"], "slow-flaky")
        self.assertEqual(by["HTests/testRecovered"]["consecutive_green"], 2)
        self.assertEqual(by["HTests/testRecovered"]["classification"], "hard-red")
        self.assertNotIn("HTests/testAlwaysGreen", by, "a test that never failed is not looked up")

    def test_missing_results_are_kept_not_filed_and_nothing_is_dropped_without_the_helper(self):
        output = file_failures.run(self.tonight, self.failures, self.history, "o/r", 1, None)
        self.assertIsNone(output["helper"])
        self.assertEqual(len(output["queued"]), 4)
        self.assertEqual([r["selector"] for r in output["not_filed"]], ["ClubhouseGoUITests/BUITests"])
        self.assertIn("not filed per test", output["not_filed"][0]["reason"])

    def test_history_counts_only_complete_nights_most_recent_first(self):
        with tempfile.TemporaryDirectory() as tmp:
            for name, data in (("00-3", night("green", "n0", ClubhouseGoTests__HTests__testRecovered="passed")),
                               ("01-2", {"verdict": None, "tests": []}),
                               ("02-1", night("red", "n2", ClubhouseGoTests__HTests__testRecovered="failed"))):
                (Path(tmp) / name).mkdir()
                (Path(tmp) / name / "nightly-results.json").write_text(json.dumps(data))
            history = file_failures.load_history(tmp)
        self.assertEqual([n["commit"] for n in history], ["n0", "n2"])
        self.assertEqual(file_failures.consecutive_green("ClubhouseGoTests/HTests/testRecovered", "passed", history), 2)

    def test_the_shared_helper_is_absent_on_this_commit_until_676_lands(self):
        expected = (ROOT / "scripts/ci/flake_filing.py").exists()
        self.assertEqual(file_failures.load_helper(ROOT) is not None, expected)


class Proof(unittest.TestCase):
    def test_proof_is_narrow_exercises_every_job_and_keeps_protected_tests_out_of_quarantine(self):
        result = plan.proof(ROOT)
        self.assertTrue(result["proof"])
        self.assertEqual(len(result["shards"]), 2)
        self.assertEqual(sum(len(s["tests"]) for s in result["shards"]), 4)
        self.assertEqual(len(result["quarantine"]["ui"]), 1)
        self.assertFalse(plan.is_protected(result["quarantine"]["ui"][0], set(result["protected_ui"]), []))
        self.assertEqual(result["hosted"], f"ClubhouseGoTests/{plan.PROOF_HOSTED_CLASS}")
        self.assertTrue(any("PROOF RUN" in w for w in result["warnings"]))

    def test_the_nightly_plan_itself_is_never_narrowed(self):
        full = plan.plan(ROOT, quarantine_path=Path("/nonexistent/q.json"))
        self.assertFalse(full["proof"])
        self.assertEqual(full["hosted"], "ClubhouseGoTests")
        out = io.StringIO()
        plan.main(["--quarantine", "/nonexistent/q.json"], out, io.StringIO())
        lines = dict(line.split("=", 1) for line in out.getvalue().splitlines())
        self.assertEqual(lines["hosted-selection"], "-only-testing:ClubhouseGoTests")
        self.assertEqual(lines["proof"], "false")
