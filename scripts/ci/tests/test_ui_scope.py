"""The pre-merge UI scope stays small by design and widens only where a change's risk calls for it."""
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location("ui_scope", ROOT / "scripts/ci/ui_scope.py")
scope = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scope)
changes = scope.load_changes(ROOT)
SMOKE = set(scope.SMOKE)


def plan(lines, diff=""):
    return scope.plan(scope.parse_changes(lines), ROOT, changes, diff)


class PreMergeScopeTests(unittest.TestCase):
    def test_every_configured_test_exists(self):
        inventory = scope.Inventory(ROOT)
        self.assertEqual([s for s in scope.configured_selectors() if not inventory.exists(s)], [])

    def test_docs_and_package_changes_run_no_ui(self):
        decision = plan("M\tdocs/testing.md\nM\tTests/X/YTests.swift\n")
        self.assertEqual(decision["ui"], [])
        self.assertFalse(decision["release"] or decision["unit"] or decision["ipad"])

    def test_a_ui_class_change_runs_smoke_and_that_class_without_release(self):
        decision = plan("M\tAnnex/AnnexUITests/CompanionTerminalUITests.swift\n")
        self.assertEqual(set(decision["ui"]) - SMOKE, {"CompanionTerminalUITests"})
        self.assertFalse(decision["release"] or decision["unit"])

    def test_hosted_tests_run_smoke_and_the_bundle_with_ipad_left_to_the_daily_run(self):
        decision = plan("M\tAnnex/AnnexTests/CompanionDeinitTests.swift\n")
        self.assertEqual(set(decision["ui"]), SMOKE)
        self.assertTrue(decision["unit"])
        self.assertFalse(decision["ipad"])

    def test_a_mapped_product_file_runs_smoke_its_journeys_and_hosted_without_release(self):
        decision = plan("M\tAnnex/Annex/Companion/Views/CompanionTerminalView.swift\n",
                        "+++ b/Annex/Annex/Companion/Views/CompanionTerminalView.swift\n+    let x = 1 // #if in a comment\n")
        self.assertEqual(set(decision["ui"]) - SMOKE, set(scope.JOURNEYS["terminal"][1]))
        self.assertTrue(decision["unit"])
        self.assertFalse(decision["broad"] or decision["release"])

    def test_conditional_compilation_and_build_inputs_get_the_release_build(self):
        view = "M\tAnnex/Annex/Companion/Views/CompanionTerminalView.swift\n"
        for diff in ("+++ b/Annex/Annex/Companion/Views/CompanionTerminalView.swift\n+#if DEBUG\n",
                     "+++ b/Annex/Annex/Companion/Views/CompanionTerminalView.swift\n-    #endif\n"):
            self.assertTrue(plan(view, diff)["release"], diff)
        self.assertFalse(plan(view, "+++ b/docs/x.swift.md\n+#if\n")["release"])
        self.assertTrue(scope.plan(scope.parse_changes(view), ROOT, changes)["release"], "no line diff fails safe")
        for lines in ("M\tAnnex/Annex/Info.plist\n", "M\tAnnex/Annex/Annex.entitlements\n",
                      "M\tAnnex/Annex.xcodeproj/project.pbxproj\n", "M\tAnnex/Annex/AnnexApp.swift\n"):
            self.assertTrue(plan(lines)["release"], lines)

    def test_release_sees_deleted_spaced_quoted_and_in_region_swift_changes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "A.swift").write_text("let a = 1\n#if DEBUG\nlet b = 2\n#else\nlet c = 3\n#endif\nlet d = 4\n")
            self.assertEqual(scope.conditional_compilation("--- a/A.swift\n+++ b/A.swift\n@@ -5 +5 @@\n-let c = 0\n+let c = 3\n", root),
                             ["A.swift"])
            self.assertEqual(scope.conditional_compilation("--- a/A.swift\n+++ b/A.swift\n@@ -7 +7 @@\n-let d = 0\n+let d = 4\n", root), [])
            self.assertEqual(scope.conditional_compilation("--- a/Gone.swift\n+++ /dev/null\n@@ -1,3 +0,0 @@\n-#if DEBUG\n-x\n-#endif\n", root),
                             ["Gone.swift"])
            self.assertEqual(scope.conditional_compilation("--- a/My File.swift\t\n+++ b/My File.swift\t\n@@ -0,0 +1 @@\n+#if os(iOS)\n", root),
                             ["My File.swift"])
            self.assertEqual(scope.conditional_compilation('--- "a/\\303\\251.swift"\n+++ "b/\\303\\251.swift"\n@@ -0,0 +1 @@\n+#endif\n', root),
                             ["\u00e9.swift"])

    def test_packing_balances_to_the_target_within_15_percent_and_places_every_test_once(self):
        inventory = scope.Inventory(ROOT)
        everything = sorted(inventory.methods)  # whole classes; ones over the target split into methods
        for target in (scope.PR_SHARD_TARGET_MINUTES, scope.FULL_SHARD_TARGET_MINUTES):
            include = scope.pack(everything, inventory, target)["include"]
            minutes = [entry["minutes"] for entry in include]
            largest = max(inventory.minutes(f"{c}/{m}") for c, ms in inventory.methods.items() for m in ms)
            # Within 15% of each other, except where one indivisible method is itself over the target.
            self.assertLessEqual(max(minutes), max(min(minutes) * 1.15, largest + 0.1), (target, minutes))
            self.assertLessEqual(max(minutes), scope.SHARD_TEST_MINUTES)
            placed = [f.split("/", 1)[1] for e in include for f in e["selection"].split()]
            self.assertEqual(len(placed), len(set(placed)))
            covered = {p if "/" in p else None for p in placed} - {None}
            covered |= {f"{c}/{m}" for p in placed if "/" not in p for c in [p] for m in inventory.methods[c]}
            self.assertEqual(covered, {f"{c}/{m}" for c, ms in inventory.methods.items() for m in ms})

    def test_the_plan_refuses_a_shard_over_the_step_budget(self):
        class Huge(scope.Inventory):
            def minutes(self, selector):
                return 60.0
        inventory = Huge(ROOT)
        with self.assertRaises(SystemExit):
            scope.pack([scope.SMOKE[0]], inventory)

    def test_unsampled_methods_cost_their_class_median(self):
        inventory = scope.Inventory(ROOT)
        cls = next(c for c in inventory.timings if len(inventory.timings[c]) >= 3)
        costs = sorted(v[0] for v in inventory.timings[cls].values())
        self.assertEqual(inventory.seconds(cls, "testNotMeasuredYet"), costs[len(costs) // 2])
        self.assertEqual(inventory.seconds("NoSuchClassUITests", "testX"), scope.UNSAMPLED_SECONDS)

    def test_single_advisory_samples_do_not_change_required_ui_costs_or_class_median(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "scripts/ci").mkdir(parents=True)
            (root / "scripts/ci/ui_timings.json").write_text(json.dumps({"methods": {"ExampleUITests": {
                "testSingle": [1, 1, 1, 1, 1, 0], "testMeasured": [40, 2, 20, 30, 35, 10]
            }}}))
            inventory = scope.Inventory(root)
            self.assertEqual(inventory.seconds("ExampleUITests", "testSingle"), 40)
            self.assertEqual(inventory.seconds("ExampleUITests", "testMeasured"), 40)
            self.assertEqual(inventory.seconds("ExampleUITests", "testUnknown"), 40)

    def test_the_planner_and_the_selection_check_read_the_same_methods(self):
        inventory = scope.Inventory(ROOT)
        for cls, methods in inventory.methods.items():
            self.assertEqual(set(scope.verify_selection.declared(ROOT, scope.UI_TARGET, cls)), methods, cls)
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / scope.UI_DIR / "CommentedUITests.swift"
            source.parent.mkdir(parents=True)
            source.write_text("final class CommentedUITests: ReliableUITestCase {\n    func testLive() {}\n"
                              "    // func testRetired() {}\n}\n")
            self.assertEqual(scope.Inventory(Path(directory)).methods, {"CommentedUITests": {"testLive"}})

    def test_the_inventory_finds_every_ui_test_method(self):
        import re
        declared = sum(len(re.findall(r"\bfunc\s+test\w+\s*\(\s*\)", p.read_text(errors="replace")))
                       for p in (ROOT / scope.UI_DIR).rglob("*.swift"))
        self.assertEqual(sum(len(m) for m in scope.Inventory(ROOT).methods.values()), declared)

    def test_broad_representatives_stay_cheap_and_do_not_repeat_smoke(self):
        inventory = scope.Inventory(ROOT)
        reps = [rep for _, (_, _, _, rep) in scope.JOURNEYS.items() if rep]
        self.assertFalse(set(reps) & SMOKE)
        self.assertLess(sum(inventory.minutes(rep) for rep in reps), 4.0)

    def test_critical_areas_run_their_whole_proof_classes(self):
        privacy = plan("M\tAnnex/Annex/Companion/Views/CompanionFeedbackPresenter.swift\n")
        self.assertTrue({"FeedbackDiagnosticsWireUITests", "FramebriarShakeUITests"} <= set(privacy["ui"]))
        self.assertTrue(privacy["ipad"])
        security = plan("M\tAnnex/Annex/Companion/Views/CompanionConversationGrantRequests.swift\n")
        self.assertTrue({"CompanionPermissionMenuUITests", "CompanionGrantRequestUITests"} <= set(security["ui"]))

    def test_hubs_unmapped_removed_and_build_inputs_escalate_to_the_broad_tier(self):
        for lines in ("M\tAnnex/Annex/Companion/Domain/CompanionStore.swift\n",
                      "M\tAnnex/Annex/Companion/Domain/CompanionOrchestration.swift\n",
                      "D\tAnnex/Annex/Companion/Views/CompanionTerminalView.swift\n",
                      "M\tAnnex/Annex.xcodeproj/project.pbxproj\n",
                      "M\tAnnex/AnnexUITests/UITestSupport.swift\n"):
            decision = plan(lines)
            self.assertTrue(decision["broad"], lines)
            selected = set(decision["ui"])
            for rep in (rep for _, (_, _, _, rep) in scope.JOURNEYS.items() if rep):
                self.assertTrue(rep in selected or rep.split("/")[0] in selected, f"{lines}: {rep}")

    def test_a_hub_gets_the_broad_tier_without_release_but_unknown_build_inputs_get_both(self):
        self.assertFalse(plan("M\tAnnex/Annex/Companion/Domain/CompanionStore.swift\n")["release"])
        self.assertTrue(plan("M\tAnnex/AnnexUITests/UITestSupport.swift\n")["broad"])
        self.assertTrue(plan("M\t.github/workflows/ci.yml\n")["release"])

    def test_a_lanes_own_job_definition_runs_that_lane(self):
        workflow = (ROOT / ".github/workflows/ci.yml").read_text().splitlines()
        line = lambda job: next(n for n, text in enumerate(workflow, 1) if text == f"  {job}:") + 2
        hunk = lambda n: f"--- a/.github/workflows/ci.yml\n+++ b/.github/workflows/ci.yml\n@@ -{n} +{n} @@\n-x\n+y\n"
        entry = "M\t.github/workflows/ci.yml\n"
        ipad = plan(entry, hunk(line("ipad-tests")))
        self.assertTrue(ipad["ipad"]); self.assertFalse(ipad["unit"])
        hosted = plan(entry, hunk(line("hosted-tests")))
        self.assertTrue(hosted["unit"]); self.assertFalse(hosted["ipad"])
        other = plan(entry, hunk(line("release-build")))
        self.assertFalse(other["ipad"] or other["unit"])
        self.assertTrue(other["broad"] and other["release"])
        comment = next(n for n, text in enumerate(workflow, 1) if text == "  ipad-tests:") - 1
        self.assertTrue(workflow[comment - 1].lstrip().startswith("#"))
        leading = plan(entry, hunk(comment))
        self.assertTrue(leading["ipad"]); self.assertFalse(leading["unit"], "a job's leading comment is its own")
        unknown = scope.plan(scope.parse_changes(entry), ROOT, changes)
        self.assertTrue(unknown["ipad"] and unknown["unit"], "no line diff: run both")

    def test_transport_runs_smoke_with_hosted(self):
        decision = plan("M\tAnnex/Annex/Transport/AnnexWire.swift\n")
        self.assertEqual(set(decision["ui"]), SMOKE)
        self.assertTrue(decision["unit"])
        self.assertFalse(decision["release"])

    def test_shards_stay_under_the_budget_and_never_carry_the_hosted_bundle(self):
        decision = plan("M\tAnnex/Annex/Companion/Views/CompanionFeedbackPresenter.swift\n"
                        "M\tAnnex/Annex/Companion/Views/CompanionConversationComposer.swift\n")
        self.assertTrue(decision["unit"])
        matrix = scope.pack(decision["ui"], scope.Inventory(ROOT))
        self.assertTrue(all(entry["minutes"] <= scope.SHARD_TEST_MINUTES for entry in matrix["include"]))
        self.assertFalse([e for e in matrix["include"] if "ClubhouseGoTests" in e["selection"]])
        inventory = scope.Inventory(ROOT)
        expand = lambda s: {s} if "/" in s else {f"{s}/{m}" for m in inventory.methods[s]}
        planned = set().union(*(expand(s.split("/", 1)[1]) for e in matrix["include"] for s in e["selection"].split()))
        self.assertEqual(planned, set().union(*(expand(s) for s in decision["ui"])))

    def test_main_output_contract_and_placeholder(self):
        with tempfile.TemporaryDirectory() as directory:
            changed = Path(directory) / "changed.txt"
            changed.write_text("M\tdocs/testing.md\n")
            out = io.StringIO()
            daily = {"include": [{"name": "UI tests (other)", "selection": "-only-testing:ClubhouseGoUITests", "unit": False}]}
            scope.main([str(changed)], stdin=io.StringIO("ui-shards=" + json.dumps(daily)), stdout=out, stderr=io.StringIO())
            result = dict(line.split("=", 1) for line in out.getvalue().splitlines())
            self.assertEqual(result["ui"], "false")
            self.assertEqual(len(json.loads(result["ui-shards"])["include"]), 1)

    def test_every_test_steps_deadline_leaves_a_reserve_and_its_job_outlasts_it(self):
        import re
        workflow = (ROOT / ".github/workflows/ci.yml").read_text()

        def limits(job):
            block = re.search(rf"\n  {job}:\n(.*?)(?=\n  [\w-]+:\n)", workflow, re.S).group(1)
            job_limit = float(re.search(r"^    timeout-minutes: (\d+)", block, re.M).group(1))
            step = re.search(r"\n      - name: Run [^\n]*tests\n        id: run-tests\n        timeout-minutes: (\d+)", block)
            self.assertIsNotNone(step, f"{job}: the test step needs its own deadline")
            self.assertRegex(block, r"if: \$\{\{ !cancelled\(\) && steps.run-tests.outcome != 'skipped' \}\}")
            return job_limit, float(step.group(1))

        predicted = {"ui-tests": (scope.SHARD_TEST_MINUTES, scope.JOB_RESERVE_MINUTES),
                     "hosted-tests": (scope.HOSTED_MINUTES, scope.HOSTED_RESERVE_MINUTES)}
        for job, (minutes, reserve) in predicted.items():
            job_limit, step_limit = limits(job)
            self.assertLessEqual(minutes, step_limit - reserve, job)
            after = scope.UPLOAD_MINUTES + (2 if job == "hosted-tests" else 0)  # the hosted job's runtime observation
            self.assertGreaterEqual(job_limit, scope.JOB_SETUP_MINUTES + step_limit + after, job)
        self.assertIn("if: needs.changes.outputs.unit == 'true'", workflow)
        self.assertIn("unit: ${{ steps.plan.outputs.unit }}", workflow)

    def test_the_workflow_plans_with_this_script(self):
        workflow = (ROOT / ".github/workflows/ci.yml").read_text()
        self.assertIn("python3 scripts/ci/ui_scope.py changed-files.txt --diff changes.diff", workflow)
        self.assertIn('git diff -U0 -M "$DIFF_BASE" HEAD > changes.diff', workflow)


if __name__ == "__main__":
    unittest.main()
