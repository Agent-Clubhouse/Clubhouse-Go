import copy
import datetime as dt
import importlib.util
import json
from pathlib import Path
import sys
import unittest

CI = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(CI))
import flake_quarantine as f
import flake_observations as o
import quarantine as q

TODAY = dt.date(2026, 12, 1)
SELECTOR = 'ClubhouseGoUITests/ExampleUITests/testExample'
EMPTY = {'schema_version': 1, 'tests': []}


def observation(index, outcomes=None, **extra):
    row = {'selector': SELECTOR, 'run_id': index, 'head_sha': f'commit{index}', 'branch': 'main',
           'created_at': f'2026-11-{index+1:02}T00:00:00Z', 'url': f'https://example.test/runs/{index}',
           'complete': True, 'outcomes': outcomes or ['passed']}
    return dict(row, **extra)


def entry(selector=SELECTOR):
    return {'selector': selector, 'issue': 5, 'date': '2026-11-30', 'reason': 'flaky'}


class FakeAPI:
    def __init__(self):
        self.issue = None
        self.prs = []
        self.closed = []

    def issue_open(self, number):
        return number not in self.closed

    def ensure_issue(self, action):
        self.issue = {'number': 5, 'state': 'open', 'body': f.issue_body(action)}
        return self.issue

    def find_issue(self, selector):
        return self.issue

    def close_issue(self, number):
        self.closed.append(number)

    def quarantine_pr(self, registry, branch):
        self.prs.append(registry)
        return {'number': 9}


class FlakeTests(unittest.TestCase):
    def test_threshold_and_same_commit_recovery(self):
        self.assertIsNone(f.classify([observation(1, ['failed', 'passed'])])['kind'])
        self.assertEqual(f.classify([observation(i, ['failed', 'passed']) for i in (1, 2)])['kind'], 'flaky')
        self.assertTrue(f.classify([observation(1, ['failed']), observation(2, head_sha='commit1')])['same_commit_recovery'])

    def test_single_workflow_rerun_recovery_qualifies(self):
        row = observation(1, ['failed', 'passed'], workflow_rerun_recovered=True)
        self.assertTrue(f.classify([row])['eligible'])
        self.assertEqual(f.classify([row])['kind'], 'flaky')

    def test_cross_device_results_are_not_rerun_recovery(self):
        rows = [observation(1, ['failed'], lane='iPad'), observation(2, head_sha='commit1', lane='iPhone')]
        self.assertFalse(f.classify(rows)['same_commit_recovery'])
        rows[1]['lane'] = 'iPad'
        self.assertTrue(f.classify(rows)['same_commit_recovery'])

    def test_main_complete_last20_only(self):
        self.assertIsNone(f.classify([observation(i, ['failed', 'passed'], branch='feature') for i in (1, 2)])['kind'])
        self.assertIsNone(f.classify([observation(i, ['failed', 'passed'], complete=False) for i in (1, 2)])['kind'])
        rows = [observation(0, ['failed', 'passed'])] + [observation(i) for i in range(1, 21)]
        self.assertTrue(f.classify(rows)['passes20'])
        self.assertIsNone(f.classify(rows)['kind'])

    def test_broken_requires_bisect_and_slow_requires_test_evidence(self):
        rows = [observation(i, ['failed']) for i in (1, 2, 3)]
        self.assertEqual(f.classify(rows)['kind'], 'broken')
        self.assertFalse(f.classify(rows)['eligible'])
        rows[-1]['bisect_no_revert'] = True
        self.assertTrue(f.classify(rows)['eligible'])
        self.assertEqual(f.classify([observation(i, test_timed_out=True) for i in (1, 2)])['kind'], 'slow-flaky')

    def test_protected_ui_hosted_package_and_exact_selectors(self):
        classes = ['FeedbackTriggersUITests', 'FeedbackDiagnosticsWireUITests', 'FeedbackMenuAttachmentUITests',
            'FramebriarShakeUITests', 'FramebriarShakeDiagnosticsUITests', 'CompanionPermissionMenuUITests',
            'CompanionPermissionStatusUITests', 'CompanionGrantRequestUITests', 'QA368GrantLayoutUITests',
            'CompanionAppLifetimeUITests', 'CompanionRecoveryIntegrationUITests', 'CompanionUnicodeFocusUITests',
            'CompanionComposerPasteUITests', 'DiagnosticPrivacyTests', 'PinnedIOTests', 'KeychainTests',
            'CertificateTests', 'CompanionLocalStorageTests']
        selectors = ['Bundle/' + c + '/testProof' for c in classes] + [
            'ClubhouseGoUITests/CompanionDispatcherUITests/testBehaviorClearChatAndForgetEverything']
        for selector in selectors:
            with self.subTest(selector=selector):
                self.assertTrue(q.protected(selector))
                with self.assertRaises(ValueError):
                    q.validate({'schema_version': 1, 'tests': [entry(selector)]})
                rows = [observation(i, ['failed', 'passed'], selector=selector) for i in (1, 2)]
                self.assertEqual(f.plan(rows, EMPTY, TODAY)[0]['action'], 'report-protected')
        for selector in ['Bundle/Class', 'Bundle/Class/*', 'Bundle//method']:
            with self.assertRaises(ValueError):
                q.validate({'schema_version': 1, 'tests': [entry(selector)]})

    def test_old_pr_red_cannot_override_new_main_green(self):
        old = [observation(i, ['failed'], branch='pull_request/old') for i in (1, 2, 3)]
        for count in (1, 2):
            actions = f.plan(old + [observation(i) for i in range(4, 4+count)], EMPTY, TODAY)
            self.assertEqual([a['action'] for a in actions], ['pending'])
            self.assertIsNone(actions[0]['signal']['kind'])
        self.assertEqual(f.plan(old, EMPTY, TODAY), [])  # PR-only hard-red is not active main evidence

    def test_latest_main_red_is_required_for_hard_red(self):
        red = [observation(i, ['failed']) for i in (1, 2, 3)]
        self.assertEqual(f.plan(red, EMPTY, TODAY)[0]['signal']['kind'], 'broken')
        self.assertEqual(f.plan(red + [observation(4)], EMPTY, TODAY)[0]['action'], 'pending')
        self.assertEqual(f.plan(red + [observation(4, complete=False)], EMPTY, TODAY), [])

    def test_unknown_breaks_first_pass_streak_and_duplicate_lanes_count_once(self):
        rows = [observation(1), observation(2, complete=False), observation(3)]
        self.assertEqual(f.classify(rows)['green_streak'], 1)
        rows = [observation(1), observation(2), observation(2, lane='other')]
        self.assertEqual(f.classify(rows)['green_streak'], 2)
        rows.append(observation(3, ['failed', 'passed']))
        self.assertEqual(f.classify(rows)['green_streak'], 0)

    def test_three_green_main_resolves_stale_pr_red_and_keeps_quarantine_gate(self):
        rows = [observation(i, ['failed'], branch='old') for i in (1, 2, 3)]
        rows += [observation(i) for i in (4, 5, 6)]
        self.assertEqual(f.plan(rows, EMPTY, TODAY)[0]['action'], 'resolve')
        api = FakeAPI()
        api.issue = {'number': 5, 'state': 'open'}
        f.reconcile(rows, EMPTY, api, TODAY)
        self.assertEqual(api.closed, [5])
        registered = {'schema_version': 1, 'tests': [entry()]}
        f.reconcile(rows, registered, FakeAPI(), TODAY)
        self.assertEqual(f.plan(rows, registered, TODAY), [])

    def test_pending_only_updates_existing_open_hard_red(self):
        from unittest import mock
        action = f.plan([observation(1)], EMPTY, TODAY)[0]
        api = f.GitHub('owner/repo')
        for issue in (None, {'state': 'closed'}, {'state': 'open', 'body': 'Classification: **flaky**.'}):
            with mock.patch.object(api, 'find_issue', return_value=issue), mock.patch.object(f, 'file_test_issue') as file:
                self.assertIsNone(api.pending_issue(action))
                file.assert_not_called()
        with mock.patch.object(api, 'find_issue', return_value={'state': 'open', 'body': 'Classification: **hard-red**.'}), mock.patch.object(f, 'file_test_issue', return_value={'issue': {'number': 5}}) as file:
            self.assertEqual(api.pending_issue(action), {'number': 5})
            self.assertEqual(file.call_args.kwargs['classification'], 'recovered/pending')

    def test_pr_flakes_file_but_do_not_quarantine(self):
        rows = [observation(i, ['failed', 'passed'], branch='feature') for i in (1, 2)]
        self.assertEqual(f.plan(rows, EMPTY, TODAY)[0]['action'], 'report')

    def test_unknown_execution_breaks_removal_streak(self):
        rows = [observation(i) for i in range(20)]
        rows[10]['complete'] = False
        self.assertFalse(f.classify(rows)['passes20'])

    def test_planner_protected_journeys_cannot_be_quarantined(self):
        import ui_scope
        for area in ('privacy', 'security', 'destructive', 'data'):
            _, selectors, _, representative = ui_scope.JOURNEYS[area]
            for selector in selectors + ([representative] if representative else []):
                if '/' not in selector:
                    selector += '/testFutureProof'
                self.assertTrue(q.protected('ClubhouseGoUITests/' + selector), selector)

    def test_swift_testing_identifier_mapping(self):
        from flake_filing import swift_testing_selector
        canonical = 'ClubhouseTransportTests/SocketTests/closeSocket'
        self.assertEqual(swift_testing_selector('ClubhouseTransportTests', 'closeSocket(code:reason:)', suite='SocketTests'), canonical)
        self.assertEqual(swift_testing_selector('ClubhouseTransportTests', 'closeSocket(code: 1001, reason: "bye") [case 2]', suite='ClubhouseTransportTests.SocketTests'), canonical)
        free = swift_testing_selector('ClubhouseTransportTests', 'explicitSocketCancelReachesNativeCompletionAndSendsGoingAway()', source_file='Tests/ClubhouseTransportTests/PinnedWebSocketTests.swift')
        self.assertEqual(free, 'ClubhouseTransportTests/PinnedWebSocketTests/explicitSocketCancelReachesNativeCompletionAndSendsGoingAway')
        self.assertTrue(q.protected(free))
        with self.assertRaises(ValueError):
            swift_testing_selector('Target', 'function()')
        with self.assertRaises(ValueError):
            swift_testing_selector('Target', 'Suite/function()', suite='Suite')

    def test_known_main_socket_flake_remains_protected(self):
        evidence = json.loads((CI/'flake_evidence.json').read_text())['tests'][0]
        self.assertEqual(evidence['observed_failures'][0]['branch'], 'main')
        self.assertTrue(q.protected(evidence['selector']))
        self.assertTrue(q.protected('ClubhouseTransportTests/GenericSwiftTestingSuite/explicitSocketCancelReachesNativeCompletionAndSendsGoingAway'))
        with self.assertRaises(ValueError):
            q.validate({'schema_version': 1, 'tests': [entry(evidence['selector'])]})

    def test_mixed_transport_file_security_proofs_never_enter_quarantine(self):
        proofs = [
            'capabilityDowngradesAreRefusedAndNeverEnableCommands',
            'aRefusedCapabilityReReadWithdrawsTheEarlierAuthority',
            'aCapabilityReadLostInTransitKeepsTheConfirmedAuthority',
            'commandsWithoutCredentialFailBeforeDispatch',
            'receiptsThatDoNotProveTheOutcomeAreUnknownAndNeverResent',
            'commandsOlderThanTheDesktopsRetentionAreUnknownAndNeverSent',
            'failedReceiptOn5xxIsDefinitive',
            'tlsClassURLErrorsStopWithTrustRequired',
            'snapshotFromAnotherEpochFailsClosed',
            'invalidTelemetryAcksAreIgnoredUntilAValidOneBinds',
            'failedTelemetryHelloSendReconnectsAndRecordsFailure',
            'anUnansweredTelemetryHelloTimesOutAfterFiveSeconds',
            'nonJSONReadBodyIsMalformed',
            'malformedFrameFailsClosedWithoutReconnecting',
        ]
        source = (CI.parents[1]/'Tests/ClubhouseTransportTests/TransportFailureModeTests.swift').read_text()
        for method in proofs:
            selector = 'ClubhouseTransportTests/TransportFailureModeTests/'+method
            with self.subTest(method=method):
                self.assertIn('func '+method+'(', source)
                with self.assertRaisesRegex(ValueError, 'Protected test'):
                    q.validate({'schema_version': 1, 'tests': [entry(selector)]})
        for method in ('silenceAloneDoesNotPutASlowInitialSnapshotOnADeadline',
                       'aSameSocketSnapshotCancelsSnapshotFailureGrace',
                       'snapshotFailureKeepsCommandsUsableDuringGraceThenRecoversThroughBackoff'):
            selector = 'ClubhouseTransportTests/TransportFailureModeTests/'+method
            self.assertFalse(q.protected(selector))
            rows = [observation(i, ['failed', 'passed'], selector=selector) for i in (1, 2)]
            self.assertEqual(f.plan(rows, EMPTY, TODAY)[0]['action'], 'add')

    def test_open_issue_required(self):
        with self.assertRaises(ValueError):
            q.validate({'schema_version': 1, 'tests': [entry()]}, lambda number: False)

    def test_add_remove_and_close_after_removal_lands(self):
        api = FakeAPI()
        rows = [observation(i, ['failed', 'passed']) for i in (1, 2)]
        result = f.reconcile(rows, EMPTY, api, TODAY)
        self.assertEqual(result['quarantine_pr']['number'], 9)
        registry = api.prs[-1]
        self.assertEqual(registry['tests'][0]['issue'], 5)
        passes = [observation(i) for i in range(20)]
        f.reconcile(passes, registry, api, TODAY)
        self.assertEqual(api.prs[-1], EMPTY)
        self.assertEqual(api.closed, [])
        f.reconcile(passes, EMPTY, api, TODAY)
        self.assertEqual(api.closed, [5])

    def test_age_reflag(self):
        old = dict(entry(), date='2026-11-01')
        self.assertEqual(f.plan([], {'schema_version': 1, 'tests': [old]}, TODAY)[0]['action'], 'reflag')

    def test_health_adapter_preserves_retries_and_missing_coverage(self):
        data = {'runs': [{'id': 1, 'head_sha': 'sha', 'head_branch': 'main', 'event': 'push',
            'created_at': '2026-11-01T00:00:00Z', 'status': 'completed', 'html_url': 'https://example.test'}],
            'jobs': [{'id': 5, 'started_at': '2026-11-01T00:00:00Z'}], 'missing_logs': [],
            'attempts': [{'run': 1, 'job': 5, 'bundle': 'Bundle', 'test': 'Class/method', 'outcome': result}
                         for result in ['failed', 'passed']]}
        rows = o.from_health(data)
        self.assertEqual(rows[0]['outcomes'], ['failed', 'passed'])
        self.assertTrue(rows[0]['complete'])
        data['jobs'].append({'id': 6, 'run_attempt': 2, 'started_at': '2026-11-02T00:00:00Z'})
        data['attempts'][1]['job'] = 6
        self.assertTrue(o.from_health(data)[0]['workflow_rerun_recovered'])
        data['runs'][0]['event'] = 'pull_request'
        self.assertEqual(o.from_health(data)[0]['branch'], 'pull_request/main')
        self.assertIsNone(f.classify(o.from_health(data))['kind'])
        data['missing_logs'] = [{'run': 1}]
        self.assertFalse(o.from_health(data)[0]['complete'])

    def test_apply_workflow_uses_shared_job_lock(self):
        from flake_filing import FILING_CONCURRENCY_GROUP
        self.assertEqual(FILING_CONCURRENCY_GROUP, 'ci-flake-filing')
        workflow = (CI.parents[1]/'.github/workflows/ci-flakes.yml').read_text()
        file_job = workflow.split('  file:\n', 1)[1]
        self.assertIn('    concurrency:\n      group: ci-flake-filing\n      cancel-in-progress: false\n      queue: max', file_job)

    def test_resolving_many_green_tests_reads_issue_list_once(self):
        api = f.GitHub('owner/repo')
        from unittest import mock
        with mock.patch.object(api, 'all', return_value=[]) as query:
            for index in range(100):
                self.assertIsNone(api.find_issue(f'Bundle/Class/test{index}'))
        self.assertEqual(query.call_count, 1)

    def test_marker_stable_and_selector_specific(self):
        self.assertEqual(f.marker(SELECTOR), f.marker(SELECTOR))
        self.assertNotEqual(f.marker(SELECTOR), f.marker(SELECTOR+'2'))


if __name__ == '__main__':
    unittest.main()
