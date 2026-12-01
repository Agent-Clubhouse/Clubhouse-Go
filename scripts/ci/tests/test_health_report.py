import copy
import importlib.util
import json
from pathlib import Path
import unittest
from unittest import mock
import subprocess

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
    def test_log_failure_categories_from_fixtures(self):
        fixtures = json.loads((Path(__file__).parent/'fixtures/ci-health-log-failures.json').read_text())
        for fixture in fixtures:
            with self.subTest(fixture=fixture['name']):
                if fixture.get('timeout'):
                    api = h.API('owner/repo')
                    with mock.patch.object(h.subprocess, 'run', side_effect=subprocess.TimeoutExpired('gh', 60)):
                        self.assertIsNone(api.log(42))
                    info = api.log_results[42]
                else:
                    stdout = fixture['stdout'].encode()+bytes.fromhex(fixture.get('suffix_hex', ''))
                    log, info = h.log_response(fixture['exit'], stdout, fixture.get('stderr', '').encode())
                    self.assertIsNone(log)
                self.assertEqual(info['http_status'], fixture['status'])
                self.assertEqual(info['category'], fixture['category'])
                self.assertEqual(info['error_body_category'], fixture['body'])
                self.assertNotIn('NEVER_PERSIST', json.dumps(info))

    def test_successful_log_is_body_only_even_with_error_words(self):
        body = 'fixture mentions rate limit and BlobNotFound inside a valid log\n'
        log, info = h.log_response(0, ('HTTP/1.1 200 OK\r\nLocation: secret\r\n\r\n'+body).encode())
        self.assertEqual(log, body)
        self.assertEqual(info['http_status'], 200)
        self.assertIsNone(info['category'])
        self.assertNotIn('secret', json.dumps(info))

    def test_old_and_new_gh_capture_logs_and_strip_terminal_sequences(self):
        fixture = json.loads((Path(__file__).parent/'fixtures/ci-health-log-escapes.json').read_text())
        response = b'HTTP/1.1 200 OK\r\nX-Ms-Request-Id: fixture\r\n\r\n'+fixture['log'].encode()
        for help_text, expected_flag in ((b'old api help', False), (b'--allow-escape-sequences', True)):
            with self.subTest(new_cli=expected_flag):
                def run(args, **kwargs):
                    if args[-1] == '--help':
                        return subprocess.CompletedProcess(args, 0, help_text, b'')
                    self.assertEqual('--allow-escape-sequences' in args, expected_flag)
                    self.assertTrue(kwargs['capture_output'])
                    self.assertEqual(kwargs['timeout'], 60)
                    return subprocess.CompletedProcess(args, 0, response, b'')
                with mock.patch.object(h.subprocess, 'run', side_effect=run):
                    api = h.API('owner/repo')
                    log = api.log(10)
                self.assertNotIn('\x1b', log)
                self.assertNotIn('NEVER_', log)
                attempts = h.parse_log(log, self.data['jobs'][0])
                self.assertEqual(attempts[0]['test'], fixture['expected_test'])
                self.data['attempts'] = attempts
                report = self.report()
                output = h.markdown({'fixture': report}) + json.dumps(report)
                self.assertNotIn('\x1b', output)
                self.assertNotIn('NEVER_', output)
        detail = h.safe_log_error(fixture['stderr'].encode())
        self.assertIn('download failed', detail)
        self.assertNotIn('\x1b', detail)
        self.assertNotIn('NEVER_', detail)

    def test_client_error_preserves_cause_and_redacts_signed_urls_and_tokens(self):
        stderr = b'gh: failed to write response: resource temporarily unavailable https://blob.invalid/log?sig=SECRET\nAuthorization: token ghp_NEVERKEEP\ngithub_pat_NEVERKEEP'
        log, info = h.log_response(1, b'HTTP/1.1 200 OK\r\nX-Ms-Request-Id: fixture\r\n\r\npartial log', stderr)
        self.assertIsNone(log)
        self.assertIn('resource temporarily unavailable', info['error_detail'])
        self.assertNotIn('SECRET', info['error_detail'])
        self.assertNotIn('NEVERKEEP', info['error_detail'])
        self.assertEqual(info['client_exit_code'], 1)
        self.assertEqual(info['category'], 'redirect_download')

    def test_comparison_client_keeps_token_off_argv_and_out_of_results(self):
        def run(args, **kwargs):
            self.assertNotIn('NEVER_TOKEN', ' '.join(args))
            self.assertNotIn('--location-trusted', args)
            self.assertIn(b'Authorization: Bearer NEVER_TOKEN', kwargs['input'])
            Path(args[args.index('--output')+1]).write_bytes(b'log\n')
            return subprocess.CompletedProcess(args, 0, b'200', b'')
        with mock.patch.dict(h.os.environ, {'GH_TOKEN': 'NEVER_TOKEN'}):
            with mock.patch.object(h.subprocess, 'run', side_effect=run):
                result = h.compare_log_client('owner/repo', 42)
        self.assertEqual(result, {'http_status': 200, 'exit_status': 0, 'bytes': 4})
        self.assertNotIn('NEVER_TOKEN', json.dumps(result))

    def test_missing_logs_report_unknown_instead_of_zero_flakes(self):
        self.data['attempts'] = []
        self.data['missing_logs'] = [{'run': 1, 'job': job, 'category': 'forbidden', 'http_status': 403}
                                     for job in (10, 12)]
        report = self.report()
        self.assertEqual(report['test_observation_status'], 'unknown')
        self.assertEqual(report['log_coverage'], {'expected': 2, 'fetched': 0, 'missing': 2,
            'failures': [{'category': 'forbidden', 'http_status': 403, 'count': 2}]})
        summary = h.markdown({'fixture': report})
        self.assertIn('**Unknown**', summary)
        self.assertIn('| forbidden | 403 | 2 |', summary)

    def test_green_denominator(self):
        self.data['runs'] += [dict(self.data['runs'][0], id=2, conclusion='success'), dict(self.data['runs'][0], id=3, conclusion=None)]
        self.assertEqual(self.report()['green']['main']['all'], {'green': 1, 'completed': 2, 'rate': .5})


if __name__ == '__main__':
    unittest.main()
