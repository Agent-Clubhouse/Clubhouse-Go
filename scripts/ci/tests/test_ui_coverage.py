"""The generated full matrix must partition the complete UI method inventory, with a catch-all for future classes."""
import collections
import importlib.util
from pathlib import Path
import re
import sys
import unittest

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts/ci"))
spec = importlib.util.spec_from_file_location("ui_shards", ROOT / "scripts/ci/ui_shards.py")
shards = importlib.util.module_from_spec(spec)
spec.loader.exec_module(shards)


def ui_methods():
    """{class: {method}} for every XCTest class with zero-argument test methods in the UI sources."""
    found = {}
    for source in (ROOT / "Annex/AnnexUITests").glob("*.swift"):
        text = source.read_text()
        methods = set(re.findall(r"\bfunc\s+(test\w+)\s*\(\s*\)", text))
        for cls in re.findall(r"\bclass\s+(\w+)\s*:\s*(?:ReliableUITestCase|XCTestCase)\b", text):
            if methods:
                found.setdefault(cls, set()).update(methods)
    return found


def selected(entry, inventory):
    """bundle-relative Class/method names the entry's flags select from the inventory."""
    every = {f"{c}/{m}" for c, ms in inventory.items() for m in ms}
    only, skipped = set(), set()
    for flag in entry["selection"].split():
        mode, selector = flag.split(":", 1)
        target, _, rest = selector.partition("/")
        if target != shards.UI_TARGET:
            continue
        cls, _, method = rest.partition("/")
        if cls and cls not in inventory or method and method not in inventory[cls]:
            raise AssertionError("Unknown UI test selector: " + selector)
        chosen = every if not cls else ({rest} if method else {f"{cls}/{m}" for m in inventory[cls]})
        (only if mode == "-only-testing" else skipped).update(chosen)
    return only - skipped


class UIMethodCoverageTests(unittest.TestCase):
    def assert_partition(self, inventory, entries=None):
        counts = collections.Counter()
        for entry in entries if entries is not None else shards.matrix()["include"]:
            counts.update(selected(entry, inventory))
        every = {f"{c}/{m}" for c, ms in inventory.items() for m in ms}
        self.assertEqual(set(counts), every, "No source UI test may be dropped")
        self.assertEqual(dict(counts), dict.fromkeys(every, 1), "No UI test may run in two shards")

    def test_union_is_every_source_ui_method_without_duplicates(self):
        inventory = ui_methods()
        self.assertTrue(inventory, "An empty discovery must never satisfy the coverage check")
        self.assert_partition(inventory)

    def test_future_classes_are_covered_once_by_the_catchall(self):
        self.assert_partition(dict(ui_methods(), FutureUIRegressionTests={"testSomething"}))

    def test_one_catchall_and_no_hosted_passenger(self):
        entries = shards.matrix()["include"]
        catchalls = [e for e in entries if e["selection"].startswith(f"-only-testing:{shards.UI_TARGET} ")]
        self.assertEqual(len(catchalls), 1)
        self.assertFalse([e for e in entries if shards.UNIT_TARGET in e["selection"]])

    def test_unknown_or_stale_selectors_fail(self):
        inventory = {"CurrentTests": {"testNow"}}
        with self.assertRaises(AssertionError):
            self.assert_partition(inventory, [{"name": "stale", "selection": "-only-testing:ClubhouseGoUITests/RenamedTests"}])
        with self.assertRaises(AssertionError):
            selected({"selection": "-only-testing:ClubhouseGoUITests/CurrentTests/testOldName"}, inventory)

    def test_missing_and_duplicated_tests_fail(self):
        current = {"name": "current", "selection": "-only-testing:ClubhouseGoUITests/CurrentTests"}
        with self.assertRaises(AssertionError):
            self.assert_partition({"CurrentTests": {"testNow"}, "MissingTests": {"testGone"}}, [current])
        with self.assertRaises(AssertionError):
            self.assert_partition({"CurrentTests": {"testNow"}}, [current, current])


if __name__ == "__main__":
    unittest.main()
