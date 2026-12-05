"""The timing table is re-measured from CI results: first attempts, percentiles and the retry share."""
import datetime
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location("ui_timings", ROOT / "scripts/ci/ui_timings.py")
timings = importlib.util.module_from_spec(spec)
spec.loader.exec_module(timings)


def document(*cases, bundle="ClubhouseGoUITests"):
    return {"testNodes": [{"nodeType": "Test Plan", "children": [{"nodeType": "UI test bundle", "name": bundle, "children": [
        {"nodeType": "Test Suite", "name": "SearchUITests", "children": list(cases)}]}]}]}


def case(name, seconds, retries=(), result="Passed"):
    node = {"nodeType": "Test Case", "name": f"{name}()", "result": result, "durationInSeconds": sum((seconds, *retries))}
    if retries:
        node["children"] = [{"nodeType": "Repetition", "durationInSeconds": s} for s in (seconds, *retries)]
    return node


class TimingFoldTests(unittest.TestCase):
    def test_first_attempts_percentiles_and_retry_share(self):
        docs = [document(case("testFind", 10)), document(case("testFind", 20, retries=(30,))),
                document(case("testFind", 40)), document(case("testFind", 30))]
        table = timings.fold({"source": "s", "methods": {}}, docs, datetime.date(2026, 12, 1))
        # first attempts 10, 20, 40, 30: p50 30 (nearest rank), p75 30, p90 40; retry 30 s over 4 attempts = 7.5
        self.assertEqual(table["methods"]["SearchUITests"]["testFind"], [37.5, 4, 30, 30, 40, 7.5])
        self.assertEqual(table["updated"], "2026-12-01")

    def test_skipped_hosted_and_single_samples_do_not_replace_the_table(self):
        old = {"methods": {"SearchUITests": {"testFind": [99.0, 7, 90, 99, 120, 0]}}}
        docs = [document(case("testFind", 5)), document(case("testFind", 6, result="Skipped")),
                document(case("testFind", 7), bundle="ClubhouseGoTests")]
        self.assertEqual(timings.fold(old, docs)["methods"]["SearchUITests"]["testFind"], [99.0, 7, 90, 99, 120, 0])

    def test_cli_prints_the_folded_table(self):
        with tempfile.TemporaryDirectory() as directory:
            table, a, b = (Path(directory) / n for n in ("t.json", "a.json", "b.json"))
            table.write_text('{"methods": {}}')
            a.write_text(json.dumps(document(case("testFind", 10))))
            b.write_text(json.dumps(document(case("testFind", 12))))
            out = io.StringIO()
            timings.main(["fold", str(table), str(a), str(b)], stdout=out)
            self.assertEqual(json.loads(out.getvalue())["methods"]["SearchUITests"]["testFind"][1], 2)
            nested = Path(directory) / "results/123/test-results-0/TestResults"
            nested.mkdir(parents=True)
            (nested / "tests.json").write_text(a.read_text())
            out = io.StringIO()
            timings.main(["fold", str(table), str(b), str(Path(directory) / "results")], stdout=out)
            self.assertEqual(json.loads(out.getvalue())["methods"]["SearchUITests"]["testFind"][1], 2)

    def test_shared_hosted_data_survives_ui_refolding_and_rows_stay_compact(self):
        old = {"source": "fixture", "hosted_source": "hosted fixture", "hosted": {"Owner/testDrain": {"n": 3, "p75": 0.3}}, "methods": {}}
        result = timings.fold(old, [document(case("testFind", 10)), document(case("testFind", 12))])
        self.assertEqual(result["hosted"], old["hosted"])
        self.assertEqual(result["hosted_source"], "hosted fixture")
        rendered = timings.formatted(result)
        self.assertEqual(json.loads(rendered), result)
        self.assertIn('"testFind": [', rendered)
        self.assertEqual(len([line for line in rendered.splitlines() if '"testFind"' in line]), 1)
        self.assertIn('"Owner/testDrain": {', rendered)

    def test_the_committed_table_is_well_formed(self):
        table = json.loads((ROOT / "scripts/ci/ui_timings.json").read_text())
        datetime.date.fromisoformat(table["updated"])
        for cls, methods in table["methods"].items():
            for method, value in methods.items():
                self.assertEqual(len(value), 6, f"{cls}/{method}")
                self.assertAlmostEqual(value[0], value[3] + value[5], delta=0.11, msg=f"{cls}/{method}")


if __name__ == "__main__":
    unittest.main()
