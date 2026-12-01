import copy
import importlib.util
import json
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location('health_report', Path(__file__).resolve().parents[1] / 'health_report.py')
h = importlib.util.module_from_spec(spec)
spec.loader.exec_module(h)


class HealthTests(unittest.TestCase):
    def setUp(self):
        self.data = json.loads((Path(__file__).parent / 'fixtures/ci-health.json').read_text())

    def report(self):
        return h.compute(self.data, h.ts('2026-11-29T00:00:00Z'), h.ts('2026-11-30T00:00:00Z'))

    def test_runner_assignment_and_timeout(self):
        r = self.report()
        self.assertEqual(r['mac_runner_minutes'], 20)
        self.assertEqual(r['mac_minutes_per_merge'], 20)
        self.assertEqual(r['timeouts_by_lane'], {'UI scope 1': 1})
        self.assertEqual(r['mac_queue_minutes']['p90'], 2)
        self.assertEqual(len(r['missing_logs']), 1)

    def test_cancel_cause_and_runner_guard(self):
        cancelled = dict(self.data['jobs'][2])
        self.assertTrue(h.timed_out(cancelled))
        cancelled['runner_name'] = ''
        self.assertFalse(h.timed_out(cancelled))
        cancelled['runner_name'] = 'Mac-1'
        cancelled['annotations'] = [{'message': 'The operation was canceled.'}]
        self.assertFalse(h.timed_out(cancelled))
        self.assertEqual(self.report()['mac_minutes_by_outcome']['timed_out'], 10)

    def test_retry_parser_and_table(self):
        self.assertEqual(h.parse_log(self.data['fixture_log'], self.data['jobs'][0]), self.data['attempts'])
        s = self.report()['tests']['ClubhouseGoUITests/Example/testA']
        self.assertEqual((s['runs'], s['first_failures'], s['failed_all'], s['passed_after_failure']), (1, 1, 0, 1))
        self.assertEqual(s['retry_minutes'], .05)

    def test_workflow_rerun_recovery(self):
        j = dict(self.data['jobs'][0], id=13, run_attempt=2)
        self.data['jobs'].append(j)
        self.data['attempts'][1]['job'] = 13
        self.assertEqual(self.report()['tests']['ClubhouseGoUITests/Example/testA']['passed_after_failure'], 1)

    def test_empty_window_and_zero_merges(self):
        self.data['merges'] = []
        self.assertIsNone(self.report()['mac_minutes_per_merge'])
        r = h.compute(self.data, h.ts('2026-11-30T00:00:00Z'), h.ts('2026-12-01T00:00:00Z'))
        self.assertEqual(r['runs'], 0)
        self.assertIsNone(r['green']['overall']['all']['rate'])
        json.dumps(r, allow_nan=False)

    def test_merged_head_green_share_at_merge_time(self):
        self.data['merges'] = json.loads((Path(__file__).parent / 'fixtures/ci-health-gates.json').read_text())['merges']
        gates = self.report()['merged_head_gate']
        self.assertEqual((gates['merges'], gates['green'], gates['red'], gates['unfinished']), (4, 1, 1, 2))
        self.assertEqual(gates['shares']['green'], .25)
        self.assertEqual(gates['shares']['red'], .25)
        self.assertEqual(gates['shares']['unfinished'], .5)
        self.assertEqual([row['state'] for row in gates['details']], ['green', 'red', 'unfinished', 'unfinished'])
        self.data['merges'] = []
        self.assertIsNone(self.report()['merged_head_gate']['shares']['green'])

    def test_rolling_pr_red_is_unavailable_without_causal_attribution(self):
        metric = self.report()['rolling_breakages_already_red_on_pr']
        self.assertEqual(metric['status'], 'n/a')
        self.assertIsNone(metric['share'])
        self.assertIsNone(metric['breakages'])
        self.assertIn('#664', metric['reason'])
        self.assertIn('**n/a**', h.markdown({'fixture': self.report()}))

    def test_green_denominator(self):
        self.data['runs'] += [dict(self.data['runs'][0], id=2, conclusion='success'), dict(self.data['runs'][0], id=3, conclusion=None)]
        self.assertEqual(self.report()['green']['main']['all'], {'green': 1, 'completed': 2, 'rate': .5})


if __name__ == '__main__':
    unittest.main()
