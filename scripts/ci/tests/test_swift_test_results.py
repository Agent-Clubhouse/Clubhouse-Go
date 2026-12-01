import io
import json
from pathlib import Path
import subprocess
import sys
import unittest
from unittest import mock
import zipfile

CI = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(CI))
import swift_test_results as swift
import health_report as health
from flake_observations import from_health

JOB = {'id': 1, 'run_id': 2, 'run_attempt': 1, 'started_at': '2026-11-29T00:00:00Z'}
FIXTURES = CI/'tests/fixtures'


class SwiftResultsTests(unittest.TestCase):
    def index(self):
        index = swift.SourceIndex.__new__(swift.SourceIndex)
        from collections import defaultdict
        index.methods = defaultdict(set)
        index.functions = defaultdict(set)
        index.add('ClubhouseTransportTests', 'TransportFailureModeTests.swift', '''
            // @Test func fakeComment() {}
            @Test func aSameSocketSnapshotCancelsSnapshotFailureGrace() {}
            struct ExampleSuite {
                @Test(arguments: [1, 2]) func parameterized(value: Int) {}
                @Test func clean() {}
            }
        ''')
        return index

    def test_source_mapping_free_suite_nested_and_ambiguous_cases(self):
        index = self.index()
        self.assertEqual(index.resolve('aSameSocketSnapshotCancelsSnapshotFailureGrace'),
                         'ClubhouseTransportTests/TransportFailureModeTests/aSameSocketSnapshotCancelsSnapshotFailureGrace')
        self.assertEqual(index.resolve('parameterized'), 'ClubhouseTransportTests/ExampleSuite/parameterized')
        self.assertIsNone(index.resolve('fakeComment'))
        index.add('CompanionDomainTests', 'Elsewhere.swift', '@Test func parameterized() {}')
        self.assertIsNone(index.resolve('parameterized'))
        self.assertEqual(index.resolve('parameterized', 'ClubhouseTransportTests'), 'ClubhouseTransportTests/ExampleSuite/parameterized')

    def test_real_shaped_xml_has_function_identity_and_any_failed_case_wins(self):
        rows, gaps = swift.xml_results([(FIXTURES/'ci-health-swift-results.xml').read_bytes()], JOB, self.index())
        self.assertEqual(gaps, [])
        by = {r['test']: r for r in rows}
        self.assertEqual(len(by), 3)
        self.assertEqual(by['ExampleSuite/parameterized']['outcome'], 'failed')
        self.assertEqual(by['ExampleSuite/parameterized']['seconds'], 5)
        self.assertIn('ScheduledConditionTimeout', by['TransportFailureModeTests/aSameSocketSnapshotCancelsSnapshotFailureGrace']['failure_excerpt'])
        table = health.test_table(rows, {1: JOB})
        self.assertEqual(table['ClubhouseTransportTests/ExampleSuite/parameterized']['failed_all'], 1)
        self.assertEqual(table['ClubhouseTransportTests/ExampleSuite/parameterized']['passed_after_failure'], 0)

    def test_historical_log_keeps_root_outcome_and_ignores_later_probe(self):
        log = json.loads((FIXTURES/'ci-health-swift-log.json').read_text())['log']
        rows, gaps = swift.log_results(log, JOB, self.index())
        self.assertEqual(gaps, [])
        self.assertEqual(len(rows), 2)
        self.assertTrue(all(r['outcome'] == 'failed' for r in rows))
        self.assertIn('ScheduledConditionTimeout', rows[1]['failure_excerpt'])
        self.assertNotIn('NEVER_', json.dumps(rows))
        self.assertNotIn('\\u001b', json.dumps(rows))

    def test_skipped_cases_and_truncated_inventory_do_not_look_healthy(self):
        log = '◇ Test run started.\n➜ Test clean() skipped.\n✔ Test run with 1 test passed after 0.0 seconds.'
        rows, gaps = swift.log_results(log, JOB, self.index())
        self.assertEqual(rows[0]['outcome'], 'skipped')
        self.assertEqual(gaps, [])
        _, gaps = swift.log_results(log.replace('1 test', '3 tests'), JOB, self.index())
        self.assertIn('incomplete_log_inventory', {g['category'] for g in gaps})

    def test_unresolved_unfinished_and_empty_data_remain_explicit_gaps(self):
        rows, gaps = swift.log_results('◇ Test run started.\n◇ Test clean() started.\n✔ Test missing() passed after 1.0 seconds.', JOB, self.index())
        self.assertEqual(rows, [])
        self.assertEqual({g['category'] for g in gaps}, {'unmapped_log_case', 'unfinished_log_case', 'missing_swift_summary'})
        rows, gaps = swift.xml_results([b'<testsuite tests="2"><testcase classname="ClubhouseTransportTests" name="unknown()" time="1"/></testsuite>'], JOB, self.index())
        self.assertEqual(rows, [])
        self.assertIn('incomplete_xml_inventory', {g['category'] for g in gaps})
        with self.assertRaises(ValueError):
            swift.xml_results([b'<broken'], JOB, self.index())

    def test_invalid_xml_duration_and_terminal_payload_are_not_published(self):
        for duration in ('NaN', '-1', 'Infinity'):
            xml = f'<testsuite tests="1"><testcase classname="ClubhouseTransportTests.ExampleSuite" name="clean()" time="{duration}"/></testsuite>'
            rows, gaps = swift.xml_results([xml], JOB, self.index())
            self.assertEqual(rows, [])
            self.assertEqual(gaps[0]['category'], 'unmapped_xml_case')
        xml = '<testsuite tests="1"><testcase classname="ClubhouseTransportTests.ExampleSuite" name="clean()"><failure>before&#155;31merror&#157;52;c;NEVER_PAYLOAD&#156;after</failure></testcase></testsuite>'
        rows, gaps = swift.xml_results([xml], JOB, self.index())
        self.assertEqual(gaps, [])
        self.assertEqual(rows[0]['failure_excerpt'], 'beforeerrorafter')

    def test_receipt_does_not_duplicate_log_and_bad_receipt_has_fallback(self):
        log = json.loads((FIXTURES/'ci-health-swift-log.json').read_text())['log']
        rows, gaps = health.package_rows(log, [(FIXTURES/'ci-health-swift-results.xml').read_bytes()], JOB, self.index())
        self.assertEqual(len(rows), 3)
        self.assertTrue(all(r['source'] == 'package-xml' for r in rows))
        rows, gaps = health.package_rows(log, [b'<broken'], JOB, self.index())
        self.assertEqual(len(rows), 2)
        self.assertIn('malformed_xml_receipt', {g['category'] for g in gaps})

    def test_missing_package_cases_make_otherwise_green_coverage_partial(self):
        data = json.loads((FIXTURES/'ci-health.json').read_text())
        data['missing_logs'] = []
        data['jobs'][0]['name'] = 'Swift packages'
        report = health.compute(data, health.ts('2026-11-29T00:00:00Z'), health.ts('2026-11-30T00:00:00Z'))
        self.assertEqual(report['swift_testing_coverage']['status'], 'unknown')
        self.assertEqual(report['test_observation_status'], 'partial')
        self.assertIn('not_collected', report['swift_testing_coverage']['gaps_by_category'])

    def test_partial_package_inventory_is_incomplete_for_filing(self):
        data = json.loads((FIXTURES/'ci-health.json').read_text())
        data['missing_logs'] = []
        for run in data['runs']:
            run.update(head_sha='fixture', html_url='https://example.test/run', status='completed')
        run_id = data['attempts'][0]['run']
        data['swift_testing'] = [{'run': run_id, 'gaps': [{'category': 'unmapped_log_case'}]}]
        observations = [r for r in from_health(data) if r['run_id'] == run_id]
        self.assertTrue(observations)
        self.assertTrue(all(not r['complete'] for r in observations))
        data['swift_testing'][0]['gaps'] = []
        self.assertTrue(all(r['complete'] for r in from_health(data) if r['run_id'] == run_id))

    def test_collection_receipt_is_bound_to_its_own_attempt(self):
        first = dict(JOB, name='Swift packages', status='completed', conclusion='failure',
                     completed_at='2026-11-29T00:30:00Z', runner_name='runner', labels=['macos'],
                     check_run_url='https://api.github.com/check-runs/1')
        second = dict(first, id=3, run_attempt=2, conclusion='success',
                      started_at='2026-11-29T01:00:00Z', completed_at='2026-11-29T01:30:00Z')
        run = {'id': 2, 'created_at': '2026-11-29T00:00:00Z', 'head_branch': 'main', 'event': 'push', 'conclusion': 'success', 'run_attempt': 2}
        artifact = {'id': 9, 'name': 'swift-package-test-receipts', 'created_at': '2026-11-29T00:29:00Z', 'workflow_run': {'id': 2}}
        failed = json.loads((FIXTURES/'ci-health-swift-log.json').read_text())['log']
        passed = '◇ Test run started.\n✔ Test aSameSocketSnapshotCancelsSnapshotFailureGrace() passed after 1.0 seconds.\n✔ Test parameterized(value:) with 2 test cases passed after 2.0 seconds.\n✔ Test clean() passed after 1.0 seconds.\n✔ Test run with 3 tests passed after 2.0 seconds.'
        class API:
            log_results = {}
            receipt_calls = []
            def get(self, path, key=None, array=False):
                if path == '': return {'default_branch': 'main'}
                if path.startswith('/actions/workflows/'): return [run]
                if path.startswith('/pulls?'): return []
                if '/jobs?' in path: return [first, second]
                if '/annotations?' in path: return []
                if path.startswith('/actions/artifacts?'): return [artifact]
                raise AssertionError(path)
            def log(self, job): return failed if job == 1 else passed
            def receipt(self, value):
                self.receipt_calls.append(value['id'])
                return [(FIXTURES/'ci-health-swift-results.xml').read_bytes()], None
        api = API()
        with mock.patch.object(health, 'SourceIndex', return_value=self.index()):
            data = health.collect(api, health.ts('2026-11-29T00:00:00Z'), health.ts('2026-11-30T00:00:00Z'), 'ci.yml')
        self.assertEqual(api.receipt_calls, [9])
        self.assertEqual([r['source'] for r in data['swift_testing']], ['receipt', 'log'])
        table = health.test_table(data['attempts'], {1: first, 3: second})
        self.assertEqual(table['ClubhouseTransportTests/TransportFailureModeTests/aSameSocketSnapshotCancelsSnapshotFailureGrace']['passed_after_failure'], 1)

    def test_zip_receipt_is_read_in_memory_without_extracting_paths(self):
        archive = io.BytesIO()
        with zipfile.ZipFile(archive, 'w') as z:
            z.writestr('../../swift-package-results-swift-testing.xml', '<testsuite/>')
            z.writestr('do-not-read.log', 'not XML')
        response = b'HTTP/1.1 200 OK\r\n\r\n'+archive.getvalue()
        with mock.patch.object(health.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, response, b'')):
            api = health.API('owner/repo')
            documents, error = api.receipt({'id': 9, 'expired': False, 'size_in_bytes': len(response)})
        self.assertIsNone(error)
        self.assertEqual(documents, [b'<testsuite/>'])
        self.assertEqual(api.receipt({'id': 9, 'expired': True})[1]['category'], 'expired_receipt')
        self.assertEqual(api.receipt({'id': 9, 'size_in_bytes': 33*1024*1024})[1]['category'], 'oversized_receipt')


if __name__ == '__main__':
    unittest.main()
