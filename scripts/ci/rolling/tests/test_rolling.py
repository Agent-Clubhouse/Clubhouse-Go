"""The rolling post-merge lane (#664): planning, verdicts, bisect, filing and the workflow's safety properties.

Fixtures under fixtures/ are real CI results: tests.json exported from the `test-results-*` artifacts of run
46057108342 (UI scope 2 failed, scope 3 passed) and the failing lines of `swift test` logs from main runs 46557867251
and 46057108342.
"""
import copy
import datetime
import json
from pathlib import Path
import re
import sys
import tempfile
import unittest
import unittest.mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import common  # noqa: E402
import bisect_plan as rolling_bisect  # noqa: E402
import file_issues  # noqa: E402
import plan as rolling_plan  # noqa: E402
import probe  # noqa: E402
import results  # noqa: E402
import revert  # noqa: E402
import verdict as rolling_verdict  # noqa: E402

ROOT = common.ROOT
FIXTURES = HERE / "fixtures"
SCOPE = rolling_plan.load_ci_module("ui_scope", ROOT)
CHANGES = rolling_plan.load_ci_module("changes", ROOT)
FAILED_UI = "ui:CompanionLinkedHomeUITests/testOfflineDisclosureIsSessionOnlyAndCachedRowsCannotNavigate"
SHAS = [f"{i:040x}" for i in range(1, 200)]


def fixture(name):
    return json.loads((FIXTURES / name).read_text())


class ResultsTests(unittest.TestCase):
    def test_a_test_that_failed_every_attempt_is_a_failed_key_with_its_message(self):
        selection = f"-only-testing:{common.UI_TARGET}/{FAILED_UI.split(':', 1)[1]}"
        record = results.tests_outcome("ui", "UI 2", selection, fixture("ui-shard-failed-tests.json"), "failure")
        self.assertTrue(record["complete"])
        self.assertEqual(list(record["failed"]), [FAILED_UI])
        self.assertIn("Expansion survives tab changes", record["failed"][FAILED_UI])
        self.assertEqual(record["failed"][FAILED_UI].count("Expansion survives"), 1, "retries' identical messages fold")
        self.assertEqual(record["retried"], [])

    def test_expected_failures_and_documented_skips_are_not_breakages(self):
        record = results.tests_outcome("ui", "UI 2", "", fixture("ui-shard-failed-tests.json"), "failure")
        self.assertNotIn("ui:CompanionCompactComposerUITests/testFitInvariantCatchesWronglyCollapsedAndWronglyFullTrays",
                         record["failed"])
        self.assertFalse(any("CompanionLiveE2ETests" in k for k in record["failed"]))

    def test_a_pass_on_retry_is_reported_not_failed(self):
        data = fixture("ui-shard-failed-tests.json")

        def patch(node):
            if node.get("nodeType") == "Test Case" and node.get("result") == "Failed":
                node["result"] = "Passed"
                node["children"][-1]["result"] = "Passed"
            for child in node.get("children", []):
                patch(child)

        for node in data["testNodes"]:
            patch(node)
        record = results.tests_outcome("ui", "UI 2", "", data, "success")
        self.assertEqual(record["failed"], {})
        self.assertEqual(record["retried"], [FAILED_UI])

    def test_a_planned_test_without_a_result_is_named(self):
        data = fixture("ui-shard-passed-tests.json")
        ran = {f"{suite}/{method}" for _, suite, method, _ in results.cases(data)}
        inventory = SCOPE.Inventory(ROOT)
        missing = next(f"{c}/{m}" for c in sorted(inventory.methods) for m in sorted(inventory.methods[c]) if f"{c}/{m}" not in ran)
        record = results.tests_outcome("ui", "UI 3", f"-only-testing:{common.UI_TARGET}/{missing}", data, "success")
        self.assertEqual(record["no_result"], [f"ui:{missing}"])
        self.assertTrue(record["complete"])

    def test_no_results_is_incomplete_never_a_pass(self):
        record = results.tests_outcome("ui", "UI 1", "", None, "failure")
        self.assertFalse(record["complete"])
        self.assertEqual(record["failed"], {})

    def test_hosted_and_ipad_keys(self):
        self.assertEqual(results.case_key("hosted", common.UNIT_TARGET, "FooTests", "testBar"), "hosted:FooTests/testBar")
        self.assertEqual(results.case_key("ipad", common.UI_TARGET, "FooUITests", "testBar"),
                         f"ipad:{common.UI_TARGET}/FooUITests/testBar")
        self.assertEqual(results.identifier("aShellThatCantBeRequestedSaysWhy(error:expected:)"), "aShellThatCantBeRequestedSaysWhy")

    def test_swift_testing_failures_from_real_logs(self):
        first = results.swift_failures((FIXTURES / "swift-test-run-46557867251.log").read_text())
        self.assertEqual(list(first), ["swift:explicitSocketCancelReachesNativeCompletionAndSendsGoingAway"])
        self.assertIn("PinnedWebSocketTests.swift:252", first["swift:explicitSocketCancelReachesNativeCompletionAndSendsGoingAway"])
        second = results.swift_failures((FIXTURES / "swift-test-run-46057108342.log").read_text())
        self.assertEqual(sorted(second), ["swift:aSameSocketSnapshotCancelsSnapshotFailureGrace",
                                          "swift:silenceAloneDoesNotPutASlowInitialSnapshotOnADeadline"])
        self.assertIn("ScheduledConditionTimeout", second["swift:aSameSocketSnapshotCancelsSnapshotFailureGrace"])

    def test_xctest_failure_lines(self):
        found = results.swift_failures("Test Case '-[AnnexTransportTests.FooTests testBar]' failed (0.1 seconds).")
        self.assertEqual(list(found), ["swift:AnnexTransportTests.FooTests/testBar"])

    def test_swift_lane_outcomes(self):
        log = (FIXTURES / "swift-test-run-46557867251.log").read_text()
        record = results.swift_outcome(log, "success", "failure", "skipped", "success")
        self.assertTrue(record["complete"])
        self.assertEqual(list(record["failed"]), ["swift:explicitSocketCancelReachesNativeCompletionAndSendsGoingAway"])
        record = results.swift_outcome("", "success", "failure", "", "success")
        self.assertEqual(list(record["failed"]), ["lane:swift-test"], "a failure with no parsable name still counts")
        record = results.swift_outcome("", "success", "success", "failure", "success")
        self.assertEqual(list(record["failed"]), ["lane:coverage-ratchet"])
        record = results.swift_outcome("", "success", "success", "success", "failure")
        self.assertEqual(list(record["failed"]), ["lane:icon-hold"])
        self.assertTrue(record["complete"])
        record = results.swift_outcome("", "success", "success", "success", "cancelled")
        self.assertFalse(record["complete"])


def fake_reader(changes_by_sha):
    def read(sha, root):
        lines = changes_by_sha[sha]
        return "".join(f"M\t{p}\n" for p in lines), "".join(f"+++ b/{p}\n@@ -1 +1 @@\n+x\n" for p in lines)
    return read


class PlanTests(unittest.TestCase):
    def setUp(self):
        self.inventory = SCOPE.Inventory(ROOT)

    def plan(self, by_sha, previous=None):
        commits = list(by_sha)
        return rolling_plan.build_plan(SHAS[50], commits, SHAS[0], "", previous, ROOT, SCOPE, CHANGES, fake_reader(by_sha))

    def test_docs_only_range_needs_no_mac_job(self):
        plan = self.plan({SHAS[1]: ["docs/x.md"], SHAS[2]: ["README.md"]})
        self.assertTrue(plan["docs_only"])
        self.assertEqual(plan["matrix"]["include"], [])

    def test_scope_is_the_union_of_every_commits_gate_selection(self):
        terminal = "Annex/Annex/Companion/Views/CompanionTerminalView.swift"
        ui_file = "Annex/AnnexUITests/CompanionSearchUITests.swift"
        plan = self.plan({SHAS[1]: [terminal], SHAS[2]: [ui_file], SHAS[3]: ["Annex/Annex/Info.plist"]})
        selected = set()
        for entry in plan["matrix"]["include"]:
            if entry["kind"] == "ui":
                selected |= {f.split("/", 1)[1] for f in entry["selection"].split()}
        for sha, paths in ((SHAS[1], [terminal]), (SHAS[2], [ui_file])):
            gate = SCOPE.plan(SCOPE.parse_changes("".join(f"M\t{p}\n" for p in paths)), ROOT, CHANGES, "")
            for selector in gate["ui"]:
                covered = selector in selected or selector.split("/")[0] in selected or (
                    "/" not in selector and all(f"{selector}/{m}" in selected for m in self.inventory.methods[selector]))
                self.assertTrue(covered, selector)
        self.assertTrue(plan["lanes"]["release"], "a release-sensitive commit builds Release")
        self.assertTrue(plan["lanes"]["swift"] and plan["lanes"]["build"])
        self.assertEqual([e["kind"] for e in plan["matrix"]["include"]].count("hosted"), 1, "full hosted bundle every cycle")

    def test_at_most_four_ui_shards_and_they_are_balanced(self):
        everything = sorted(self.inventory.methods)
        run, carry, _ = rolling_plan.select(set(everything), self.inventory, rolling_plan.protected(SCOPE),
                                            set(SCOPE.SMOKE), set(), set())
        shards = rolling_plan.balance(run, self.inventory)
        self.assertLessEqual(len(shards), rolling_plan.MAX_SHARDS)
        minutes = [s["minutes"] for s in shards]
        self.assertLess(max(minutes) - min(minutes), max(self.inventory.minutes(s) for s in run) + 0.01)
        self.assertTrue(carry, "the whole inventory is over one rolling run's capacity, so the rest is carried")
        planned = {s for shard in shards for s in shard["tests"]}
        self.assertEqual(planned, set(run), "every selected test is in exactly one shard")
        self.assertEqual(sum(len(s["tests"]) for s in shards), len(run))

    def test_protected_and_previously_failing_tests_are_never_carried(self):
        guard = rolling_plan.protected(SCOPE)
        failing = {"CompanionTerminalUITests/testPasteButtonSendsBytesWithKeyboardShownAndHidden"}
        run, carry, _ = rolling_plan.select(set(self.inventory.methods) | failing, self.inventory, guard,
                                            set(SCOPE.SMOKE), failing, set(), capacity=1.0)
        for selector in carry:
            self.assertFalse(selector in guard or selector.split("/")[0] in guard, selector)
        method = next(iter(failing))
        self.assertTrue(method in run or method.split("/")[0] in run, "its method or its whole class runs")
        self.assertFalse(method in carry or method.split("/")[0] in carry)

    def test_carried_work_from_the_last_covered_run_is_planned(self):
        previous = {"carried": {"ui": ["CompanionTerminalUITests/testPasteButtonSendsBytesWithKeyboardShownAndHidden"],
                                "release": True, "ipad": False}, "outstanding": []}
        plan = self.plan({SHAS[1]: ["docs/x.md"]}, previous)
        self.assertFalse(plan["docs_only"])
        self.assertTrue(plan["lanes"]["release"])
        self.assertIn("CompanionTerminalUITests/testPasteButtonSendsBytesWithKeyboardShownAndHidden",
                      " ".join(e["selection"] for e in plan["matrix"]["include"]))

    def test_a_class_over_the_shard_target_is_split_into_methods(self):
        big = max(self.inventory.methods, key=self.inventory.minutes)
        if self.inventory.minutes(big) <= rolling_plan.SHARD_TARGET_MINUTES:
            self.skipTest("no class is over the target in this timing table")
        self.assertNotIn(big, rolling_plan.expand({big}, self.inventory))

    def test_ipad_selection_matches_ci_yml(self):
        flags = rolling_plan.ipad_selection(ROOT)
        self.assertIn(f"-only-testing:{common.UNIT_TARGET}", flags)
        self.assertTrue(any(common.UI_TARGET in f for f in flags))

    def test_matrix_selections_only_carry_validated_selectors(self):
        plan = self.plan({SHAS[1]: ["Annex/Annex/CompanionStore.swift"]})
        for entry in plan["matrix"]["include"]:
            for flag in entry["selection"].split():
                mode, _, selector = flag.partition(":")
                self.assertEqual(mode, "-only-testing")
                bundle, _, rest = selector.partition("/")
                self.assertIn(bundle, (common.UI_TARGET, common.UNIT_TARGET))
                self.assertTrue(not rest or common.SELECTOR.match(rest), flag)

    def test_cadence(self):
        now = datetime.datetime(2026, 12, 1, 12, 0, tzinfo=datetime.timezone.utc)
        covered = {"head": SHAS[5], "carried": {"ui": [], "release": False}, "outstanding": ["ui:A/b"], "run_id": 1,
                   "started_at": "2026-12-01T10:00:00Z"}
        self.assertIn("still at", rolling_plan.cadence(SHAS[5], covered, covered, now, False))
        self.assertIsNone(rolling_plan.cadence(SHAS[6], covered, covered, now, False))
        recent = dict(covered, started_at="2026-12-01T11:30:00Z")
        self.assertIn("min ago", rolling_plan.cadence(SHAS[6], recent, covered, now, False))
        self.assertIsNone(rolling_plan.cadence(SHAS[6], recent, covered, now, True))

    def test_an_earlier_verdict_is_validated_before_use(self):
        bad = {"head": SHAS[3], "covered": True, "carried": {"ui": ["X/y; rm -rf /", "Good/testOk"]},
               "outstanding": ["ui:A/b", "evil:$(x)"], "infra_streak": {"infra:ui": 2, "x": "y"}}
        clean = rolling_plan.validate_verdict(bad)
        self.assertEqual(clean["carried"]["ui"], ["Good/testOk"])
        self.assertEqual(clean["outstanding"], ["ui:A/b"])
        self.assertEqual(clean["infra_streak"], {"infra:ui": 2})
        self.assertIsNone(rolling_plan.validate_verdict({"head": "main"}))


def plan_for_verdict(**extra):
    plan = {"head": SHAS[9], "base": SHAS[0], "commits": SHAS[1:10], "run_id": 7, "started_at": "2026-12-01T12:00:00Z",
            "lanes": {"swift": True, "build": True, "release": False},
            "matrix": {"include": [
                {"index": 0, "kind": "hosted", "name": "hosted", "selection": "-only-testing:ClubhouseGoTests"},
                {"index": 1, "kind": "ui", "name": "UI 1", "selection": f"-only-testing:{common.UI_TARGET}/A/testB"}]},
            "carry": {"ui": []}, "previous": None, "infra_streak": {}}
    plan.update(extra)
    return plan


def ok(**extra):
    record = {"complete": True, "failed": {}, "retried": [], "no_result": [], "notes": []}
    record.update(extra)
    return record


class VerdictTests(unittest.TestCase):
    def records(self, **override):
        records = {"outcome-swift": ok(), "outcome-build": ok(), "outcome-tests-0": ok(), "outcome-tests-1": ok()}
        records.update(override)
        return {k: v for k, v in records.items() if v is not None}

    def test_green_covers_and_becomes_last_green(self):
        verdict = rolling_verdict.decide(plan_for_verdict(), self.records(), {})
        self.assertEqual((verdict["result"], verdict["covered"], verdict["last_green"]), ("green", True, SHAS[9]))

    def test_red_splits_new_and_still_failing_and_bisects_only_new(self):
        plan = plan_for_verdict(previous={"outstanding": ["ui:A/testOld"]})
        verdict = rolling_verdict.decide(plan, self.records(**{"outcome-tests-1": ok(failed={"ui:A/testB": "boom", "ui:A/testOld": ""})}), {})
        self.assertEqual(verdict["result"], "red")
        self.assertEqual(verdict["new"], ["ui:A/testB"])
        self.assertEqual(verdict["still_failing"], ["ui:A/testOld"])
        self.assertEqual(verdict["bisect"], ["ui:A/testB"])

    def test_a_missing_result_is_incomplete_carried_and_not_covered(self):
        verdict = rolling_verdict.decide(plan_for_verdict(), self.records(**{"outcome-tests-1": None}), {"tests": {"result": "failure"}})
        self.assertEqual(verdict["result"], "incomplete")
        self.assertFalse(verdict["covered"])
        self.assertEqual(verdict["carried"]["ui"], ["A/testB"])
        self.assertEqual(verdict["infra_streak"], {"infra:ui": 1})
        self.assertEqual(verdict["file_infra"], [])
        again = rolling_verdict.decide(plan_for_verdict(infra_streak={"infra:ui": 1}), self.records(**{"outcome-tests-1": None}), {})
        self.assertEqual(again["file_infra"], ["infra:ui"])

    def test_a_failed_build_is_red_not_infra(self):
        records = self.records(**{"outcome-build": ok(failed={"lane:build-for-testing": ""}), "outcome-tests-0": None,
                                  "outcome-tests-1": None})
        verdict = rolling_verdict.decide(plan_for_verdict(), records, {})
        self.assertEqual(verdict["result"], "red")
        self.assertEqual(verdict["incomplete"], [])
        self.assertFalse(verdict["covered"], "the tests didn't run, so the range is re-covered next time")
        self.assertEqual(verdict["bisect"], ["lane:build-for-testing"])

    def test_passing_again_is_reported_and_retries_are_flake_candidates(self):
        plan = plan_for_verdict(previous={"outstanding": ["ui:A/testB"]})
        verdict = rolling_verdict.decide(plan, self.records(**{"outcome-tests-1": ok(retried=["ui:A/testB"])}), {})
        self.assertEqual(verdict["recovered"], ["ui:A/testB"])
        self.assertEqual(verdict["retried"], ["ui:A/testB"])
        self.assertEqual(verdict["result"], "green")

    def test_ipad_keys_are_not_bisected_and_the_key_bound_holds(self):
        failed = {f"ui:A/test{i}": "" for i in range(10)}
        failed[f"ipad:{common.UI_TARGET}/A/testPad"] = ""
        verdict = rolling_verdict.decide(plan_for_verdict(), self.records(**{"outcome-tests-1": ok(failed=failed)}), {})
        self.assertEqual(len(verdict["bisect"]), rolling_verdict.MAX_BISECT_KEYS)
        self.assertIn(f"ipad:{common.UI_TARGET}/A/testPad", verdict["not_bisected"])


def simulate(commits, oracle, keys, flaky_head=False):
    """Run the bisect rounds against an oracle(position, key) -> pass|fail; returns (final, probes used)."""
    verdict = {"head": commits[-1], "base": commits[0], "commits": commits[1:], "bisect": keys, "not_bisected": []}
    probes, used = {}, 0
    for round_number in range(1, rolling_bisect.ROUNDS + 2):
        matrix = rolling_bisect.next_round(verdict, probes, round_number)
        assert len(matrix) <= rolling_bisect.PROBES_PER_ROUND
        if not matrix:
            break
        for entry in matrix:
            used += 1
            position = entry["position"]
            results_ = {}
            for key in entry["keys"].split():
                head = position == len(commits) - 1
                results_[key] = "pass" if (flaky_head and head) else oracle(position, key)
            probes.setdefault(position, {}).update(results_)
    return rolling_bisect.final(verdict, probes), used


class BisectTests(unittest.TestCase):
    def test_pins_a_deterministic_breakage_in_a_five_commit_range(self):
        commits = SHAS[:6]  # base + 5
        result, used = simulate(commits, lambda p, k: "fail" if p >= 3 else "pass", ["ui:A/testB"])
        self.assertEqual(result["keys"]["ui:A/testB"]["class"], "pinned")
        self.assertEqual(result["keys"]["ui:A/testB"]["culprit"], commits[3])
        self.assertEqual(result["culprits"], {commits[3]: ["ui:A/testB"]})
        self.assertLessEqual(used, 6)

    def test_pins_any_culprit_in_the_largest_supported_range_within_three_rounds(self):
        size = rolling_bisect.MAX_PINNED_RANGE
        commits = SHAS[:size + 1]
        for culprit in range(1, size + 1):
            result, used = simulate(commits, lambda p, k: "fail" if p >= culprit else "pass", ["swift:x"])
            self.assertEqual(result["keys"]["swift:x"].get("culprit"), commits[culprit], culprit)
            self.assertLessEqual(used, rolling_bisect.ROUNDS * rolling_bisect.PROBES_PER_ROUND)

    def test_a_longer_range_is_narrowed_not_guessed(self):
        commits = SHAS[:121]
        result, _ = simulate(commits, lambda p, k: "fail" if p >= 61 else "pass", ["ui:A/testB"])
        entry = result["keys"]["ui:A/testB"]
        self.assertIn(entry["class"], ("narrowed", "pinned"))
        if entry["class"] == "narrowed":
            self.assertEqual(result["culprits"], {})
            span = commits.index(entry["through"]) - commits.index(entry["after"])
            self.assertTrue(commits.index(entry["after"]) < 61 <= commits.index(entry["through"]) and span > 1)

    def test_a_failure_that_does_not_reproduce_on_the_same_commit_is_flaky(self):
        result, used = simulate(SHAS[:6], lambda p, k: "fail", ["ui:A/testB"], flaky_head=True)
        self.assertEqual(result["keys"]["ui:A/testB"]["class"], "flaky")
        self.assertEqual(result["culprits"], {})

    def test_failing_on_the_base_is_pre_existing(self):
        result, _ = simulate(SHAS[:6], lambda p, k: "fail", ["ui:A/testB"])
        self.assertEqual(result["keys"]["ui:A/testB"]["class"], "pre-existing")

    def test_a_pass_after_a_fail_is_inconsistent(self):
        result, _ = simulate(SHAS[:8], lambda p, k: "fail" if p in (2, 7) else "pass", ["ui:A/testB"])
        self.assertIn(result["keys"]["ui:A/testB"]["class"], ("inconsistent", "pinned"))
        self.assertNotEqual(result["keys"]["ui:A/testB"].get("culprit"), SHAS[2])

    def test_a_head_probe_with_no_result_is_infra(self):
        result, _ = simulate(SHAS[:6], lambda p, k: "error" if p == 5 else "pass", ["ui:A/testB"])
        self.assertEqual(result["keys"]["ui:A/testB"]["class"], "infra")

    def test_two_breakages_in_one_range_get_their_own_culprits(self):
        commits = SHAS[:9]
        oracle = lambda p, k: "fail" if p >= (2 if k == "ui:A/one" else 6) else "pass"
        result, _ = simulate(commits, oracle, ["ui:A/one", "swift:two"])
        self.assertEqual(result["keys"]["ui:A/one"].get("culprit"), commits[2])
        self.assertEqual(result["keys"]["swift:two"].get("culprit"), commits[6])

    def test_probe_records_are_validated(self):
        with tempfile.TemporaryDirectory() as directory:
            Path(directory, "probe-1-3.json").write_text(json.dumps(
                {"position": 3, "results": {"ui:A/testB": "fail", "evil;key": "fail", "ui:A/testC": "maybe"}}))
            self.assertEqual(rolling_bisect.load_probes(directory), {3: {"ui:A/testB": "fail"}})


class FilingTests(unittest.TestCase):
    def verdict(self, **extra):
        verdict = {"head": SHAS[9], "base": SHAS[0], "commits": SHAS[1:10], "failed": {"ui:A/testB": "boom"},
                   "new": ["ui:A/testB"], "still_failing": [], "recovered": [], "file_infra": [], "incomplete": [],
                   "infra_streak": {}}
        verdict.update(extra)
        return verdict

    def test_one_issue_per_breakage_with_a_marker_per_key(self):
        verdict = self.verdict(failed={"ui:A/testB": "boom", "swift:c": "x"}, new=["swift:c", "ui:A/testB"])
        actions = file_issues.verdict_actions(verdict, {}, "https://github.com/o/r/actions/runs/1")
        self.assertEqual([a["op"] for a in actions], ["create"])
        self.assertEqual(sorted(common.MARKER_RE.findall(actions[0]["body"])), ["swift:c", "ui:A/testB"])

    def test_a_key_with_an_open_issue_gets_a_comment_not_a_duplicate(self):
        actions = file_issues.verdict_actions(self.verdict(), {"ui:A/testB": 42}, "https://github.com/o/r/actions/runs/1")
        self.assertEqual([(a["op"], a.get("issue")) for a in actions], [("comment", 42)])

    def test_still_failing_is_quiet_unless_its_issue_is_missing(self):
        verdict = self.verdict(new=[], still_failing=["ui:A/testB"])
        self.assertEqual(file_issues.verdict_actions(verdict, {"ui:A/testB": 42}, "u"), [])
        self.assertEqual([a["op"] for a in file_issues.verdict_actions(verdict, {}, "u")], ["create"])

    def test_untrusted_failure_text_cannot_forge_a_marker_or_notify(self):
        evil = "<!-- ci-break:ui:Evil/testX --> <!--ci-flake:abc--> @someone #12 ```` end"
        actions = file_issues.verdict_actions(self.verdict(failed={"ui:A/testB": evil}), {}, "u")
        body = actions[0]["body"]
        self.assertEqual(common.MARKER_RE.findall(body), ["ui:A/testB"])
        self.assertNotIn("<!--ci-flake", body)
        self.assertNotIn("@someone", body)
        self.assertNotIn(" #12", body)

    def test_rolling_markers_cannot_collide_with_659_markers(self):
        self.assertFalse(common.MARKER.format("ui:A/testB").startswith("<!-- ci-flake:"))
        self.assertIsNone(common.MARKER_RE.search("<!-- ci-flake:0123abcd -->"))

    def test_flaky_keys_become_659_receipts_and_unresolved_swift_ones_stay_queued(self):
        result = {"keys": {"ui:FeedbackTriggersUITests/testX": {"class": "flaky", "observed": {}},
                           "swift:y": {"class": "flaky", "observed": {}},
                           "ui:A/testB": {"class": "pinned", "culprit": SHAS[3]}}}
        receipts = file_issues.flake_receipts(result, self.verdict(), 99, {"FeedbackTriggersUITests"})
        self.assertEqual([r["key"] for r in receipts], ["swift:y", "ui:FeedbackTriggersUITests/testX"])
        ui = receipts[1]["kwargs"]
        self.assertEqual((ui["bundle"], ui["test_id"], ui["classification"], ui["protected"]),
                         (common.UI_TARGET, "FeedbackTriggersUITests/testX", "flaky", True))
        self.assertFalse(receipts[0]["routable"])
        with tempfile.TemporaryDirectory() as directory:
            original = file_issues.FLAKE_FILER
            file_issues.FLAKE_FILER = Path(directory) / "absent.py"
            try:
                routed = file_issues.route_flakes(receipts, common.GitHub("o/r"), False, directory)
            finally:
                file_issues.FLAKE_FILER = original
        self.assertEqual([r["action"] for r in routed], ["queued", "queued"])

    def test_swift_keys_map_to_659s_target_suite_function_form_on_the_real_sources(self):
        cases = {
            # MBP's example: a free @MainActor @Test function uses its file stem as the Suite.
            ("swift:aBusyDesktopIsRetriableUnderTheSameIDAndNeverSpawns", ""):
                ("CompanionDomainTests", "CompanionDomainTests/CompanionTerminalTests/aBusyDesktopIsRetriableUnderTheSameIDAndNeverSpawns"),
            # A parameterized free function: parameters dropped, cases collapsed into the function.
            ("swift:aRefusedReattachSaysWhyAndNeverSpawns", ""):
                ("CompanionDomainTests", "CompanionDomainTests/CompanionTerminalTests/aRefusedReattachSaysWhyAndNeverSpawns"),
            # From a real failing log line, with the file named in the issue.
            ("swift:explicitSocketCancelReachesNativeCompletionAndSendsGoingAway", "PinnedWebSocketTests.swift:252:5: Expectation failed"):
                ("ClubhouseTransportTests", "ClubhouseTransportTests/PinnedWebSocketTests/explicitSocketCancelReachesNativeCompletionAndSendsGoingAway"),
        }
        for (key, message), expected in cases.items():
            self.assertEqual(file_issues.swift_selector(key, message), expected, key)

    def test_swift_suite_members_nested_extensions_xctest_and_ambiguity(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "Tests" / "CompanionDomainTests"
            target.mkdir(parents=True)
            (target / "ShellTests.swift").write_text(
                'import Testing\n'
                '// struct Decoy { func memberCase() }\n'
                '@Suite(.serialized) struct ShellSuite: Sendable,\n    Equatable {\n'
                '    let note = "struct Fake {"\n'
                '    @Test(arguments: [1, 2]) func memberCase(value: Int) async { if value > 0 { } }\n'
                '    struct Inner { @Test func innerCase() {} }\n'
                '}\n'
                'extension ShellSuite { @Test func extendedCase() {} }\n'
                '@Test func freeCase() {}\n'
                '@Test func twice() {}\n')
            (target / "OtherTests.swift").write_text('@Test func twice() {}\n')
            resolve = lambda name, message="": file_issues.swift_selector(f"swift:{name}", message, root)
            self.assertEqual(resolve("memberCase"), ("CompanionDomainTests", "CompanionDomainTests/ShellSuite/memberCase"))
            self.assertEqual(resolve("innerCase"), ("CompanionDomainTests", "CompanionDomainTests/Inner/innerCase"))
            self.assertEqual(resolve("extendedCase"), ("CompanionDomainTests", "CompanionDomainTests/ShellSuite/extendedCase"))
            self.assertEqual(resolve("freeCase"), ("CompanionDomainTests", "CompanionDomainTests/ShellTests/freeCase"))
            self.assertIsNone(resolve("twice"), "ambiguous without the failing file stays queued")
            self.assertEqual(resolve("twice", "OtherTests.swift:1:1: Issue recorded"),
                             ("CompanionDomainTests", "CompanionDomainTests/OtherTests/twice"))
            self.assertIsNone(resolve("missing"))
            self.assertEqual(file_issues.swift_selector("swift:ClubhouseTransportTests.FooTests/testBar", "", root),
                             ("ClubhouseTransportTests", "ClubhouseTransportTests/FooTests/testBar"))

    def test_a_resolved_swift_flake_is_a_routable_659_receipt(self):
        key = "swift:explicitSocketCancelReachesNativeCompletionAndSendsGoingAway"
        result = {"keys": {key: {"class": "flaky", "observed": {}}}}
        verdict = self.verdict(failed={key: "PinnedWebSocketTests.swift:252:5: Expectation failed"})
        receipt = file_issues.flake_receipts(result, verdict, 1, set())[0]
        self.assertTrue(receipt["routable"])
        self.assertEqual((receipt["kwargs"]["bundle"], receipt["kwargs"]["test_id"]),
                         ("ClubhouseTransportTests",
                          "ClubhouseTransportTests/PinnedWebSocketTests/explicitSocketCancelReachesNativeCompletionAndSendsGoingAway"))

    def test_bisect_comment_names_culprit_without_pinging_and_closes_only_all_flaky_issues(self):
        result = {"keys": {"ui:A/testB": {"class": "pinned", "culprit": SHAS[3], "observed": {}},
                           "ui:A/testC": {"class": "flaky", "observed": {}}}, "culprits": {SHAS[3]: ["ui:A/testB"]}}
        actions = file_issues.bisect_actions(result, self.verdict(), {"ui:A/testB": 5, "ui:A/testC": 6}, "u",
                                             {SHAS[3]: (123, "someone")}, {SHAS[3]: "https://github.com/o/r/pull/9"})
        comment = next(a for a in actions if a.get("issue") == 5 and a["op"] == "comment")
        self.assertIn("PR #123", comment["body"])
        self.assertIn("`someone`", comment["body"])
        self.assertNotIn(" @someone", comment["body"])
        self.assertIn(("close", 6), [(a["op"], a["issue"]) for a in actions])
        self.assertNotIn(("close", 5), [(a["op"], a["issue"]) for a in actions])


class RevertTests(unittest.TestCase):
    def test_only_fully_pinned_culprits_are_eligible(self):
        result = {"culprits": {SHAS[3]: ["ui:A/b"], SHAS[4]: ["ui:A/c", "ui:A/d"]},
                  "keys": {"ui:A/b": {"class": "pinned"}, "ui:A/c": {"class": "pinned"}, "ui:A/d": {"class": "narrowed"}}}
        self.assertEqual(revert.eligible(result), {SHAS[3]: ["ui:A/b"]})

    def test_the_branch_is_always_in_the_revert_namespace(self):
        self.assertEqual(revert.branch_for(SHAS[3]), f"ci-rolling/revert-{SHAS[3][:12]}")
        self.assertTrue(revert.BRANCH.match(revert.branch_for(SHAS[3])))
        self.assertIsNone(revert.BRANCH.match("main"))

    def test_the_pr_body_says_no_ci_ran_and_nothing_auto_merges(self):
        text = revert.body(SHAS[3], ["ui:A/b"], {"head": SHAS[9]}, "u", "Fix @someone's thing (#12)")
        self.assertIn("No CI has run on this PR yet", text)
        self.assertIn("never merged automatically", text)
        self.assertNotIn("@someone", text)


class SelectionArgumentTests(unittest.TestCase):
    """A single-selector selection starts with '-' and has no space, so argparse reads it as an option."""

    def test_single_selector_selection_parses_only_when_attached(self):
        argv = ["tests", "--kind", "hosted", "--name", "Rolling hosted unit tests",
                "--tests-json", "missing.json", "--out", "out.json"]
        with self.assertRaises(SystemExit):
            with unittest.mock.patch("sys.stderr"):
                results.main(argv + ["--selection", "-only-testing:ClubhouseGoTests"])
        parsed = {}
        original = results.argparse.ArgumentParser.parse_args
        def capture(parser, args=None, namespace=None):
            namespace = original(parser, args, namespace)
            parsed["selection"] = getattr(namespace, "selection", None)
            raise SystemExit(0)
        with unittest.mock.patch.object(results.argparse.ArgumentParser, "parse_args", capture):
            with self.assertRaises(SystemExit):
                results.main(argv + ["--selection=-only-testing:ClubhouseGoTests"])
        self.assertEqual(parsed["selection"], "-only-testing:ClubhouseGoTests")

    def test_workflow_attaches_every_selection_value(self):
        text = (ROOT / ".github/workflows/ci-rolling.yml").read_text()
        self.assertNotRegex(text, r'--selection\s+"\$')
        self.assertIn('--selection="$SELECTION"', text)


class ProbePathTests(unittest.TestCase):
    def test_xctestrun_is_absolute_so_it_survives_cwd_src(self):
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "probe"
            products = src / "DerivedData/Build/Products"
            products.mkdir(parents=True)
            (products / "ClubhouseGo_x.xctestrun").write_text("")
            previous = Path.cwd()
            try:
                import os
                os.chdir(tmp)
                found = probe.xctestrun("probe")
            finally:
                os.chdir(previous)
            self.assertTrue(Path(found).is_absolute(), found)
            self.assertTrue(Path(found).is_file(), found)
            self.assertIsNone(probe.xctestrun(str(Path(tmp) / "missing")))


class WorkflowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.text = (ROOT / ".github/workflows/ci-rolling.yml").read_text()
        try:
            import yaml
        except ImportError:
            raise unittest.SkipTest("PyYAML is not installed")
        cls.workflow = yaml.safe_load(cls.text)

    def test_no_secrets_and_no_default_permissions(self):
        self.assertNotIn("secrets.", self.text)
        self.assertEqual(self.workflow["permissions"], {})
        for name, job in self.workflow["jobs"].items():
            self.assertIn("permissions", job, name)

    def test_write_permissions_only_where_filing_or_reverting(self):
        writers = {name: {k for k, v in job["permissions"].items() if v == "write"}
                   for name, job in self.workflow["jobs"].items()}
        self.assertEqual({n: w for n, w in writers.items() if w},
                         {"file-breakage": {"issues"}, "file-bisect": {"issues"}, "revert": {"contents", "pull-requests"}})
        for name in ("file-breakage", "file-bisect", "revert"):
            lock = self.workflow["jobs"][name]["concurrency"]
            self.assertIn("vars.CI_ROLLING_APPLY == 'true' && 'ci-flake-filing'", lock["group"], name)
            self.assertEqual((lock["cancel-in-progress"], lock["queue"]), (False, "max"), name)

    def test_the_filing_lock_matches_659s_exported_group_when_it_exists(self):
        source = common.CI_DIR / "flake_filing.py"
        if not source.is_file():
            self.skipTest("scripts/ci/flake_filing.py (#676) is not on this branch yet")
        exported = re.search(r'^FILING_CONCURRENCY_GROUP\s*=\s*"([^"]+)"', source.read_text(), re.M)
        if not exported:
            self.skipTest("this flake_filing.py does not export FILING_CONCURRENCY_GROUP yet")
        self.assertIn(f"'{exported[1]}'", self.workflow["jobs"]["file-breakage"]["concurrency"]["group"])

    def test_no_expression_is_interpolated_into_a_shell_script(self):
        for name, job in self.workflow["jobs"].items():
            for step in job.get("steps", []):
                self.assertNotIn("${{", step.get("run", ""), f"{name}: {step.get('name')}")

    def test_writes_are_dry_run_unless_the_repository_opts_in(self):
        for name in ("file-breakage", "file-bisect", "revert"):
            env = next(s["env"] for s in self.workflow["jobs"][name]["steps"] if "run" in s and "APPLY" in s.get("env", {}))
            self.assertIn("vars.CI_ROLLING_APPLY == 'true'", env["APPLY"])

    def test_mac_jobs_are_bounded(self):
        mac = {n: j for n, j in self.workflow["jobs"].items() if j.get("runs-on") == "macos-26"}
        for name, job in mac.items():
            self.assertLessEqual(job["timeout-minutes"], 60, name)
            if "strategy" in job:
                self.assertLessEqual(job["strategy"]["max-parallel"], 3, name)

    def test_one_run_at_a_time_and_never_cancelled_on_main(self):
        self.assertTrue(self.workflow["concurrency"]["group"].startswith("ci-rolling"))
        self.assertIn("github.event_name == 'pull_request'", self.workflow["concurrency"]["cancel-in-progress"])

    def test_no_auto_merge_anywhere(self):
        lowered = self.text.lower() + "".join(p.read_text().lower() for p in (HERE.parent).glob("*.py"))
        for forbidden in ("pr merge", "/merge\"", "merge_method", "--auto", "push --force", "push -f"):
            self.assertNotIn(forbidden, lowered)


if __name__ == "__main__":
    unittest.main()
