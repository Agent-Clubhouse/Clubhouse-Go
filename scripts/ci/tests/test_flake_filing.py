import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location('flake_filing', Path(__file__).resolve().parents[1] / 'flake_filing.py')
f = importlib.util.module_from_spec(spec)
spec.loader.exec_module(f)


class API:
    repo = 'owner/repo'

    def __init__(self):
        self.issues = []
        self.calls = []

    def all(self, path):
        return self.issues

    def request(self, path, method, body):
        self.calls.append((path, method, body))
        if path == '/issues':
            issue = dict(body, number=1, state='open')
            issue['labels'] = [{'name': name} for name in body['labels']]
            self.issues.append(issue)
        else:
            issue = self.issues[0]
            issue.update(body)
            if 'labels' in body:
                issue['labels'] = [{'name': name} for name in body['labels']]
        return issue


class FilingTests(unittest.TestCase):
    def setUp(self):
        self.api = API()
        self.args = {'test_id': 'ExampleTests/testExample', 'bundle': 'Tests', 'run_id': 42,
                     'job_id': 43, 'failure_excerpt': 'assertion failed', 'classification': 'flaky'}

    def file(self, **extra):
        return f.file_test_issue(self.api, **dict(self.args, **extra))

    def test_dry_run_never_writes(self):
        self.assertEqual(self.file()['action'], 'open')
        self.assertEqual(self.api.calls, [])

    def test_open_then_update_same_selector_preserves_human_text(self):
        self.file(dry_run=False)
        self.api.issues[0]['body'] = 'Human prefix\n' + self.api.issues[0]['body'] + '\nHuman suffix'
        self.args['run_id'] = 44
        result = self.file(dry_run=False)
        self.assertEqual(result['action'], 'update')
        self.assertEqual(len(self.api.issues), 1)
        body = result['body']
        self.assertTrue(body.startswith('Human prefix'))
        self.assertTrue(body.endswith('Human suffix'))
        self.assertIn('/runs/44/job/43', body)
        self.assertIn('assertion failed', body)

    def test_classification_updates_managed_title_but_preserves_custom_title(self):
        self.file(classification='hard-red', dry_run=False)
        self.file(classification='recovered/pending', dry_run=False)
        self.assertIn('CI recovered/pending:', self.api.issues[0]['title'])
        self.assertIn('Classification: **recovered/pending**', self.api.issues[0]['body'])
        self.api.issues[0]['title'] = 'Human diagnosis and context'
        self.file(classification='flaky', dry_run=False)
        self.assertEqual(self.api.issues[0]['title'], 'Human diagnosis and context')

    def test_closed_issue_reopens_and_labels_survive(self):
        self.file(dry_run=False)
        self.api.issues[0].update(state='closed', labels=[{'name': 'human-label'}])
        self.file(dry_run=False)
        self.assertEqual(self.api.issues[0]['state'], 'open')
        self.assertIn({'name': 'human-label'}, self.api.issues[0]['labels'])

    def test_close_after_three_green_and_dry_close(self):
        self.file(dry_run=False)
        self.assertEqual(self.file(consecutive_green=2, dry_run=False)['action'], 'none')
        self.assertEqual(self.file(consecutive_green=3)['action'], 'close')
        self.assertEqual(self.api.issues[0]['state'], 'open')
        self.file(consecutive_green=3, dry_run=False)
        self.assertEqual(self.api.issues[0]['state'], 'closed')

    def test_quarantined_issue_stays_open(self):
        self.file(dry_run=False)
        self.assertEqual(self.file(consecutive_green=20, quarantined=True, dry_run=False)['action'], 'none')
        self.assertEqual(self.api.issues[0]['state'], 'open')

    def test_issue_excerpt_removes_terminal_controls_without_touching_human_text(self):
        self.file(dry_run=False)
        self.api.issues[0]['body'] = 'Human prefix\n' + self.api.issues[0]['body'] + '\nHuman suffix'
        result = self.file(failure_excerpt='\x1b[31massertion failed\x1b[0m\x1b]52;c;NEVER_CLIPBOARD\x07', dry_run=False)
        self.assertIn('assertion failed', result['body'])
        self.assertNotIn('\x1b', result['body'])
        self.assertNotIn('NEVER_CLIPBOARD', result['body'])
        self.assertTrue(result['body'].startswith('Human prefix'))
        self.assertTrue(result['body'].endswith('Human suffix'))

    def test_key_includes_bundle_and_protected_priority(self):
        self.assertNotEqual(f.issue_key('A', 'C/m'), f.issue_key('B', 'C/m'))
        self.file(protected=True, classification='hard-red', dry_run=False)
        self.assertIn('[protected]', self.api.issues[0]['title'])
        self.assertIn('priority fix', self.api.issues[0]['body'])
        self.assertEqual(self.api.issues[0]['labels'], [{'name': 'bug'}, {'name': 'help wanted'}])


if __name__ == '__main__':
    unittest.main()
