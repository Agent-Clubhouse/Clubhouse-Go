"""The shared xcresult readers: every script that reads tests.json walks it the same way."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import xcresult  # noqa: E402


def node(kind, name, *children, **fields):
    return {"nodeType": kind, "name": name, "children": list(children), **fields}


DOCUMENT = {"testNodes": [node("Test Plan", "Plan",
    node("UI test bundle", "ClubhouseGoUITests",
         node("Test Suite", "SearchUITests",
              node("Test Case", "testFind()", node("Repetition", "Run 1", result="Failed"),
                   node("Repetition", "Run 2", result="Passed"), node("Failure Message", "boom"), result="Passed"),
              node("Test Case", "", nodeIdentifier="SearchUITests/testOpen()", result="Skipped"))),
    node("Unit test bundle", "ClubhouseGoTests",
         node("Test Suite", "Outer", node("Test Suite", "Inner", node("Test Case", "unit()", result="Passed")))))]}


class XcresultTests(unittest.TestCase):
    def test_cases_carry_their_bundle_and_innermost_suite_in_document_order(self):
        found = [(bundle, suite, xcresult.method(case)) for bundle, suite, case in xcresult.test_cases(DOCUMENT)]
        self.assertEqual(found, [("ClubhouseGoUITests", "SearchUITests", "testFind"),
                                 ("ClubhouseGoUITests", "SearchUITests", "testOpen"),
                                 ("ClubhouseGoTests", "Inner", "unit")])

    def test_a_document_without_results_or_bundles_is_read_not_refused(self):
        self.assertEqual(list(xcresult.test_cases({})), [])
        bare = {"testNodes": [node("Test Suite", "S", node("Test Case", "t()"))]}
        self.assertEqual([(b, s) for b, s, _ in xcresult.test_cases(bare)], [(None, "S")])

    def test_name_falls_back_to_the_identifier_and_keeps_parameters(self):
        first, second, _ = [case for _, _, case in xcresult.test_cases(DOCUMENT)]
        self.assertEqual(xcresult.case_name(first), "testFind()")
        self.assertEqual(xcresult.case_name(second), "testOpen()")
        self.assertEqual(xcresult.method({"name": "sums(a:b:)"}), "sums(a:b:)")

    def test_repetitions_are_only_the_attempt_nodes(self):
        first, second, _ = [case for _, _, case in xcresult.test_cases(DOCUMENT)]
        self.assertEqual([run["result"] for run in xcresult.repetitions(first)], ["Failed", "Passed"])
        self.assertEqual(xcresult.repetitions(second), [])

    def test_selectors_split_only_and_skip_flags(self):
        flags = "-only-testing:A -skip-testing:A/B -only-testing:C/D/e -parallel-testing-enabled NO"
        self.assertEqual(xcresult.selectors(flags), ["A", "C/D/e"])
        self.assertEqual(xcresult.selectors(flags, "skip"), ["A/B"])
        self.assertEqual(xcresult.selectors(""), [])


if __name__ == "__main__":
    unittest.main()
