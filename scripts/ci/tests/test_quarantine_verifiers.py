"""Quarantine can soften only named failures, never erase execution evidence."""
import copy
import importlib.util
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from contextlib import redirect_stdout
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]


def module(name, file):
    spec = importlib.util.spec_from_file_location(name, ROOT/file)
    loaded = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(loaded)
    return loaded


verdict = module('quarantined_xcresult', 'scripts/verify-xcresult.py')
selection = module('quarantined_inventory', 'scripts/ci/verify_selection.py')
FIXTURE = json.loads((Path(__file__).parent/'fixtures/quarantine-verdict.json').read_text())


class QuarantineVerifierTests(unittest.TestCase):
    def setUp(self):
        self.data = copy.deepcopy(FIXTURE)
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.registry = self.root/'quarantine.json'
        self.output = self.root/'tests.json'
        self.summary = self.root/'summary.md'

    def tearDown(self):
        self.directory.cleanup()

    def call(self, strict=()):
        self.registry.write_text(json.dumps(self.data['registry']))
        def fetch(kind, path):
            result = self.data['summary' if kind == 'summary' else 'details']
            if isinstance(result, Exception):
                raise result
            return result
        with mock.patch.object(verdict, 'xcresult', side_effect=fetch), \
                mock.patch.dict(os.environ, {'GITHUB_STEP_SUMMARY': str(self.summary)}), redirect_stdout(io.StringIO()) as captured:
            verdict.main('original.xcresult', 'lane', strict, self.output, self.registry)
        return captured.getvalue()

    def test_named_failure_is_advisory_and_original_inventory_is_exported(self):
        text = self.call()
        self.assertIn('Quarantined test', text)
        self.assertIn('still selected and executed', text)
        self.assertEqual(json.loads(self.output.read_text()), self.data['details'])
        self.assertIn('Failed', self.summary.read_text())
        self.assertIn('issue #5', self.summary.read_text())

    def test_only_quarantined_failures_with_zero_passes_still_fail(self):
        self.data['summary'] = self.data['zero_pass_summary']
        cases = self.data['details']['testNodes'][0]['children'][0]['children']
        cases.pop(0)
        with self.assertRaises(SystemExit):
            self.call()
        self.assertEqual(json.loads(self.output.read_text()), self.data['details'])

    def test_unlisted_failure_and_unattributed_summary_failures_still_fail(self):
        self.data['details']['testNodes'][0]['children'][0]['children'][1]['name'] = 'testOther()'
        with self.assertRaises(SystemExit):
            self.call()
        self.data = copy.deepcopy(FIXTURE)
        self.data['summary']['failedTests'] = 2
        with self.assertRaises(SystemExit):
            self.call()
        self.assertTrue(self.output.exists(), 'A red verdict must still export fresh inventory')

    def test_infrastructure_failure_and_missing_details_cannot_be_quarantined(self):
        self.data['summary']['failedTests'] = 0
        with self.assertRaises(SystemExit):
            self.call()
        self.data = copy.deepcopy(FIXTURE)
        self.data['details'] = ValueError('missing fresh details')
        with self.assertRaises(SystemExit):
            self.call()
        self.assertFalse(self.output.exists())

    def test_quarantined_retry_remains_reported_and_other_strict_retries_fail(self):
        self.data['summary'] = {'result': 'Passed', 'passedTests': 2, 'failedTests': 0}
        case = self.data['details']['testNodes'][0]['children'][0]['children'][1]
        case.update(result='Passed', children=[{'nodeType': 'Repetition', 'result': r} for r in ('Failed', 'Passed')])
        self.assertIn('passed only after', self.call(['ClubhouseGoUITests']))
        healthy = self.data['details']['testNodes'][0]['children'][0]['children'][0]
        healthy['children'] = case['children']
        with self.assertRaises(SystemExit):
            self.call(['ClubhouseGoUITests'])

    def test_protected_registry_is_rejected_even_on_a_green_result(self):
        self.data['registry']['tests'][0]['selector'] = 'ClubhouseGoUITests/CompanionGrantRequestUITests/testProof'
        self.data['summary'] = {'result': 'Passed', 'passedTests': 1, 'failedTests': 0}
        with self.assertRaisesRegex(SystemExit, 'Protected test'):
            self.call()
        self.assertTrue(self.output.exists())

    def test_selection_still_requires_quarantined_tests_to_execute(self):
        source = self.root/'Annex/AnnexUITests/ExampleTests.swift'
        source.parent.mkdir(parents=True)
        source.write_text('final class ExampleTests: XCTestCase { func testHealthy() {} func testFlake() {} }')
        flag = '-only-testing:ClubhouseGoUITests/ExampleTests'
        check = lambda: selection.problems(flag, self.data['details'], self.root, self.data['registry'])
        self.assertEqual(check(), [], 'A reported failure is execution, regardless of quarantine')
        cases = self.data['details']['testNodes'][0]['children'][0]['children']
        cases[1]['result'] = 'Skipped'
        self.assertIn('without a documented skip guard', check()[0])
        cases.pop()
        self.assertIn('produced no result', check()[0])

    def test_selection_rejects_a_protected_registry(self):
        self.data['registry']['tests'][0]['selector'] = 'ClubhouseGoUITests/CompanionPermissionMenuUITests/testProof'
        with self.assertRaisesRegex(ValueError, 'Protected test'):
            selection.problems('', self.data['details'], self.root, self.data['registry'])


if __name__ == '__main__':
    unittest.main()
