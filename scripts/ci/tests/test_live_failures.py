"""The early signal is advisory, escaped, immediate and preserves upstream failure."""
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / 'scripts/ci/report_test_failures.py'
spec = importlib.util.spec_from_file_location('live_failures', SCRIPT)
live = importlib.util.module_from_spec(spec)
spec.loader.exec_module(live)


class LiveFailureTests(unittest.TestCase):
    def reporter(self):
        self.now = 0
        self.output, self.events = io.StringIO(), io.StringIO()
        return live.Reporter(self.output, self.events, 'UI lane', clock=lambda: self.now)

    def test_failure_is_signalled_before_terminal_result_and_retry_does_not_erase_it(self):
        reporter = self.reporter()
        self.now = 720  # Delayed item start is NOT a claim of <10m workflow feedback.
        reporter.consume("Test Case '-[ClubhouseGoUITests.MenuTests testOpen]' started (Iteration 1 of 3).\n")
        self.now = 732
        original = '/repo/Annex/AnnexUITests/MenuTests.swift:74: error: -[ClubhouseGoUITests.MenuTests testOpen] : XCTAssertEqual failed: ("Permissions") is not equal to ("Auto-accept edits")\n'
        reporter.consume(original)
        self.assertIn(original, self.output.getvalue())
        self.assertEqual(self.output.getvalue().count('::warning '), 1)
        event = json.loads(self.events.getvalue())
        self.assertEqual(event['stream_elapsed_seconds'], 732)
        self.assertEqual(event['item_elapsed_seconds'], 12)
        self.assertEqual(event['attempt'], 1)
        self.assertEqual(event['file'], 'Annex/AnnexUITests/MenuTests.swift')
        self.assertFalse(event['final_verdict'])
        reporter.consume("Test Case '-[ClubhouseGoUITests.MenuTests testOpen]' failed (12 seconds).\n")
        reporter.consume("Test Case '-[ClubhouseGoUITests.MenuTests testOpen]' started (Iteration 2 of 3).\n")
        reporter.consume("Test Case '-[ClubhouseGoUITests.MenuTests testOpen]' passed (10 seconds).\n")
        self.assertEqual(len(self.events.getvalue().splitlines()), 1)

    def test_saved_hosted_first_failure_then_passing_retry(self):
        import datetime
        reporter = self.reporter()
        fixture = ROOT / 'scripts/ci/tests/fixtures/first-failure-then-pass.log'
        lines = fixture.read_text().splitlines(keepends=True)
        def timestamp(line):
            return datetime.datetime.fromisoformat(line.split()[0][:26] + '+00:00')
        origin = timestamp(lines[0])
        for line in lines:
            self.now = (timestamp(line) - origin).total_seconds()
            reporter.consume(line)
        events = [json.loads(line) for line in self.events.getvalue().splitlines()]
        self.assertEqual(len(events), 1)
        event = events[0]
        self.assertEqual(event['item'], 'ClubhouseGoUITests.CompanionImageAttachmentUITests/testPickRemoveAndSendImages')
        self.assertEqual(event['line'], 16)
        self.assertEqual(event['attempt'], 1)
        self.assertEqual(event['item_elapsed_seconds'], 160.835)
        self.assertIn('The preview desktop advertises attachments', event['assertion'])
        self.assertIn('passed (97.944 seconds)', self.output.getvalue())
        self.assertEqual(self.output.getvalue().count('::warning '), 1)

    def test_swift_testing_issue_and_absent_start_are_not_given_invented_timing(self):
        reporter = self.reporter()
        reporter.consume('✘ Test refusedNewChat() recorded an issue at RecoveryTests.swift:120:9: Expectation failed: fresh != old\n')
        event = json.loads(self.events.getvalue())
        self.assertEqual(event['item'], 'RecoveryTests.swift::refusedNewChat()')
        self.assertIsNone(event['item_elapsed_seconds'])
        self.assertEqual(event['line'], 120)
        self.assertEqual(event['assertion'], 'Expectation failed: fresh != old')

    def test_same_bare_swift_method_in_distinct_files_never_loses_an_issue_or_borrows_a_start(self):
        for overlapping in (False, True):
            with self.subTest(overlapping=overlapping):
                reporter = self.reporter()
                start = '◇ Test changesNeedAConnectedDesktop() started.\n'
                first = ('✘ Test changesNeedAConnectedDesktop() recorded an issue at '
                         'Annex/AnnexTests/CompanionFinishedSyncTests.swift:201:9: first assertion\n')
                second = ('✘ Test changesNeedAConnectedDesktop() recorded an issue at '
                          'Annex/AnnexTests/CompanionProjectPageTests.swift:231:9: second assertion\n')
                self.now = 1
                reporter.consume(start)
                if overlapping:
                    self.now = 10
                    reporter.consume(start)
                self.now = 12
                reporter.consume(first)
                if not overlapping:
                    self.now = 13
                    reporter.consume(start)
                self.now = 15
                reporter.consume(second)
                # Repeated assertions and a later retry of each same source item
                # cannot erase its first issue or create another first event.
                reporter.consume(first.replace(':201:9:', ':205:9:'))
                reporter.consume(start)
                reporter.consume(second)
                events = [json.loads(line) for line in self.events.getvalue().splitlines()]
                self.assertEqual(len(events), 2)
                self.assertEqual({e['file'] for e in events}, {
                    'Annex/AnnexTests/CompanionFinishedSyncTests.swift',
                    'Annex/AnnexTests/CompanionProjectPageTests.swift'})
                self.assertEqual(len({e['item'] for e in events}), 2)
                self.assertTrue(all(e['item_elapsed_seconds'] is None and e['attempt'] is None for e in events))
                self.assertEqual([e['assertion'] for e in events], ['first assertion', 'second assertion'])
                self.assertEqual(self.output.getvalue().count('::warning '), 2)
                self.assertIn(first, self.output.getvalue())
                self.assertIn(second, self.output.getvalue())

    def test_untrusted_command_properties_and_message_are_escaped(self):
        reporter = self.reporter()
        reporter.label = 'lane%,::error\r\ninjected'
        reporter.failure('suite/test', 'XCTAssertTrue %\r\n::error::untrusted', 'Tests/a,b:c%.swift', 5)
        annotation = self.output.getvalue()
        self.assertEqual(len(annotation.splitlines()), 1)
        self.assertIn('file=Tests/a%2Cb%3Ac%25.swift', annotation)
        self.assertIn('XCTAssertTrue %25%0D%0A::error::untrusted', annotation)

    def test_launch_or_timeout_failure_without_assertion_still_names_the_item(self):
        reporter = self.reporter()
        reporter.consume("Test Case '-[ClubhouseGoUITests.MenuTests testOpen]' started.\n")
        reporter.consume("Test Case '-[ClubhouseGoUITests.MenuTests testOpen]' failed (120 seconds).\n")
        self.assertEqual(json.loads(self.events.getvalue())['item'], 'ClubhouseGoUITests.MenuTests/testOpen')

    def test_nonfailure_output_is_identical_and_real_pipefail_status_is_retained(self):
        with tempfile.TemporaryDirectory() as directory:
            event = str(Path(directory) / 'events.jsonl')
            # This is a shell/stream test, not xcodebuild, Swift or a simulator.
            result = subprocess.run(['bash', '-o', 'pipefail', '-c',
                                     'printf "ordinary output\\n"; exit 17'], capture_output=True)
            filtered = subprocess.run([sys.executable, str(SCRIPT), '--label', 'lane', '--events', event],
                                      input=result.stdout, capture_output=True)
            self.assertEqual(filtered.returncode, 0)
            self.assertEqual(filtered.stdout, result.stdout)
            pipeline = subprocess.run(['bash', '-o', 'pipefail', '-c',
                                      '(printf "ordinary output\\n"; exit 17) | "$1" "$2" --label lane --events "$3"',
                                      '_', sys.executable, str(SCRIPT), event], capture_output=True)
            self.assertEqual(pipeline.returncode, 17)
            self.assertEqual(pipeline.stdout, b'ordinary output\n')


if __name__ == '__main__':
    unittest.main()


class UndecodableOutputTests(unittest.TestCase):
    def test_invalid_utf8_is_streamed_and_never_stops_the_filter(self):
        import subprocess
        script = Path(__file__).resolve().parents[1] / 'report_test_failures.py'
        with tempfile.TemporaryDirectory() as directory:
            data = b"before\n\xff\xfe broken bytes\nTest Case '-[A.B testC]' failed (1.0 seconds).\nafter\n"
            result = subprocess.run([sys.executable, str(script), '--label', 'lane', '--events', f'{directory}/e.jsonl'],
                                    input=data, capture_output=True, env={'PYTHONIOENCODING': 'utf-8', 'PATH': '/usr/bin:/bin'})
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(b'after', result.stdout)
            self.assertIn(b'::warning', result.stdout)



class ParseErrorTests(unittest.TestCase):
    def test_a_line_that_fails_to_parse_is_streamed_once_with_a_warning(self):
        from unittest import mock
        spec = importlib.util.spec_from_file_location('rtf', Path(__file__).resolve().parents[1] / 'report_test_failures.py')
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        out = io.StringIO()
        stdin = io.TextIOWrapper(io.BytesIO(b"Test Case '-[A.B testC]' failed (1.0 seconds).\nnext\n"))
        with tempfile.TemporaryDirectory() as directory, mock.patch.object(sys, 'stdin', stdin), \
                mock.patch.object(sys, 'stdout', out), \
                mock.patch.object(module.Reporter, 'failure', side_effect=RuntimeError('boom')):
            self.assertEqual(module.main(['--label', 'lane', '--events', f'{directory}/e.jsonl']), 0)
        self.assertEqual(out.getvalue().count("Test Case '-[A.B testC]' failed"), 1)
        self.assertIn('could not parse a log line: boom', out.getvalue())
        self.assertIn('next', out.getvalue())
