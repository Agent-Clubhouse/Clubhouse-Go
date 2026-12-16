"""The hosted bundle splits into two balanced shards with every test class and Swift Testing suite in exactly one (#975)."""
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts/ci"))
spec = importlib.util.spec_from_file_location("hosted_shards", ROOT / "scripts/ci/hosted_shards.py")
shards = importlib.util.module_from_spec(spec)
spec.loader.exec_module(shards)


class RepositoryShardTests(unittest.TestCase):
    def test_every_hosted_test_class_and_swift_testing_suite_is_in_exactly_one_shard(self):
        self.assertEqual(shards.problems(), [])

    def test_the_timing_file_measures_every_class_and_nothing_stale(self):
        seconds, swift = shards.timings()
        classes = set(shards.xctest_classes(shards.ROOT))
        self.assertEqual(sorted(classes - set(seconds)), [], "measure new classes with hosted_shards.py measure")
        self.assertEqual(sorted(set(seconds) - classes), [], "drop classes that no longer exist")
        self.assertGreater(swift, 0)

    def test_shards_are_balanced_and_each_fits_its_step_with_a_reserve(self):
        _, loads = shards.plan()
        self.assertLess(abs(loads[0] - loads[1]), 120, loads)
        # Launch (up to ~3 minutes on a slow runner) and the result bundle (~1) come on top of the test minutes.
        self.assertTrue(all(load / 60 + 4 <= 24 - 5 for load in loads), loads)

    def test_keyboard_avoidance_classes_are_isolated_from_poisoners(self):
        (first, second), _ = shards.plan()
        first_set, second_set = set(first), set(second)
        for name in shards.KEYBOARD_AVOIDANCE_CLASSES:
            self.assertIn(name, first_set, f"{name} must stay off the poisoner shard (#1144)")
        for name in shards.KEYBOARD_AVOIDANCE_POISONERS:
            self.assertIn(name, second_set, f"{name} must stay off the keyboard-avoidance shard (#1144)")
        self.assertTrue(first_set.isdisjoint(shards.KEYBOARD_AVOIDANCE_POISONERS))
        self.assertTrue(second_set.isdisjoint(shards.KEYBOARD_AVOIDANCE_CLASSES))


class FixtureShardTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        tests = self.root / "Annex/AnnexTests"
        tests.mkdir(parents=True)
        (tests / "Heavy.swift").write_text(textwrap.dedent("""
            final class HeavyTests: XCTestCase { func testA() {} }
            final class HeavyService: CompanionService { func send() {} }
            """))
        (tests / "Light.swift").write_text("final class LightTests: XCTestCase { func testB() {} }\n"
                                           "final class NewTests: XCTestCase { func testC() {} }\n")
        (tests / "Release.swift").write_text("#if !DEBUG\nfinal class ReleaseTests: XCTestCase { func testR() {} }\n#endif\n")
        (tests / "Swift.swift").write_text(textwrap.dedent("""
            @Suite struct PasteTests {
                @Test func pastes() {}
            }
            struct Helper { func help() {} }
            """))
        self.timing = self.root / "timings.json"
        self.timing.write_text(json.dumps({"swift_testing_seconds": 100,
                                           "xctest_seconds": {"HeavyTests": 300, "LightTests": 50}}))

    def tearDown(self):
        self.directory.cleanup()

    def test_discovery_ignores_fixtures_helpers_and_release_only_suites(self):
        self.assertEqual(shards.xctest_classes(self.root), ("HeavyTests", "LightTests", "NewTests"))
        self.assertEqual(shards.swift_testing_suites(self.root), ["PasteTests"])

    def test_longest_first_onto_the_lighter_shard_with_swift_testing_preloaded_on_shard_two(self):
        (first, second), loads = shards.plan(self.root, self.timing)
        self.assertEqual(first, ["HeavyTests"])
        self.assertEqual(second, ["LightTests", "NewTests"])  # NewTests is unsampled: UNSAMPLED_SECONDS
        self.assertEqual(loads, [300.0, 100 + 50 + shards.UNSAMPLED_SECONDS])
        self.assertEqual(shards.selection(1, self.root, self.timing), "-only-testing:ClubhouseGoTests/HeavyTests")
        self.assertEqual(shards.selection(2, self.root, self.timing),
                         "-only-testing:ClubhouseGoTests -skip-testing:ClubhouseGoTests/HeavyTests")
        self.assertEqual(shards.problems(self.root, self.timing), [])

    def test_a_suite_in_neither_or_both_shards_fails_the_check(self):
        universe = {"HeavyTests", "LightTests", "PasteTests"}
        self.assertEqual(shards.selected("-only-testing:ClubhouseGoTests/HeavyTests", universe), {"HeavyTests"})
        both = [shards.selected(f, universe) for f in ("-only-testing:ClubhouseGoTests/HeavyTests",
                                                        "-only-testing:ClubhouseGoTests")]
        self.assertEqual(sum("HeavyTests" in run for run in both), 2)
        original = shards.selection
        try:
            shards.selection = lambda shard, root, path: ("-only-testing:ClubhouseGoTests/HeavyTests" if shard == 1
                                                          else "-only-testing:ClubhouseGoTests/LightTests")
            issues = shards.problems(self.root, self.timing)
        finally:
            shards.selection = original
        self.assertIn("ClubhouseGoTests/NewTests is in 0 hosted shards, not exactly one", issues)
        self.assertIn("ClubhouseGoTests/PasteTests is in 0 hosted shards, not exactly one", issues)

    def test_measure_takes_the_median_class_total_and_swift_testing_run(self):
        log = ("Test Case '-[ClubhouseGoTests.HeavyTests testA]' passed (2.5 seconds).\n"
               "Test Case '-[ClubhouseGoTests.HeavyTests testB]' failed (1.5 seconds).\n"
               "✘ Test run with 91 tests in 14 suites failed after 139.4 seconds with 2 issues.\n")
        measured = shards.measure([log, log.replace("2.5", "4.5")])
        self.assertEqual(measured["xctest_seconds"], {"HeavyTests": 5.0})
        self.assertEqual(measured["swift_testing_seconds"], 139.4)


if __name__ == "__main__":
    unittest.main()
