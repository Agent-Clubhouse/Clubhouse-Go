import importlib.util
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import json
import contextlib
import io

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import portable


class PortableControls(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.source = self.root / 'Annex/Annex/Companion/Domain/Real.swift'
        self.test = self.root / 'Tests/CompanionDomainTests/RealTests.swift'
        self.source.parent.mkdir(parents=True)
        self.test.parent.mkdir(parents=True)
        self.source.write_text('struct Real {}\n')
        self.test.write_text('@Test func actual() { #expect(true) }\n')
        self.scope = {'sources': [str(self.source.relative_to(self.root))],
                      'tests': [str(self.test.relative_to(self.root))]}
        self.output = self.root / 'build/portable'

    def prepare(self):
        return portable.prepare(self.root, self.output, self.scope, 'template\n')

    def test_whole_files_unchanged_and_stale_not_included(self):
        stale = self.output / 'Sources/CompanionDomain/Stale.swift'
        stale.parent.mkdir(parents=True)
        stale.write_text('not selected')
        omitted = self.test.with_name('Omitted.swift')
        omitted.write_text('@Test func deferred() {}\n')
        receipt = self.prepare()
        self.assertFalse(stale.exists())
        for row in receipt['selected']:
            self.assertEqual((self.root / row['path']).read_bytes(), (self.root / row['copy']).read_bytes())
            self.assertEqual(portable.digest(self.root / row['copy']), row['sha256'])
        self.assertEqual(receipt['expected_declarations'], ['actual'])
        self.assertEqual(receipt['deferred_files'][0]['test_declarations'], ['deferred'])

    def test_multiple_source_families_share_module_without_erasing_prior_files(self):
        adapter = self.root / 'Annex/Annex/Companion/Adapters/Adapter.swift'
        transport = self.root / 'Annex/Annex/Transport/Wire.swift'
        support = self.root / 'Annex/Info.plist'
        for path in [adapter, transport, support]:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text('unchanged')
        self.scope.update(adapters=[str(adapter.relative_to(self.root))],
                          transport_sources=[str(transport.relative_to(self.root))],
                          support=[str(support.relative_to(self.root))])
        receipt = self.prepare()
        self.assertTrue((self.output / 'Sources/CompanionDomain/Real.swift').exists())
        self.assertTrue((self.output / 'Sources/CompanionDomain/Adapter.swift').exists())
        self.assertTrue((self.output / 'Sources/ClubhouseTransport/Wire.swift').exists())
        self.assertEqual((self.output / 'Annex/Info.plist').read_bytes(), support.read_bytes())
        self.assertEqual(len(receipt['selected']), 5)

    def test_transport_tests_and_unmodified_fixture_bytes_are_projected(self):
        test = self.root / 'Tests/ClubhouseTransportTests/WireTests.swift'
        helper = test.with_name('Values.swift')
        fixture = test.parent / 'Fixtures/response.json'
        for path, value in [(test, '@Test func actualWire() {}'), (helper, 'enum Values {}'),
                            (fixture, '{"status":200}')]:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(value)
        self.scope.update(transport_tests=[str(test.relative_to(self.root)), str(helper.relative_to(self.root))],
                          support=[str(fixture.relative_to(self.root))])
        receipt = self.prepare()
        self.assertEqual(receipt['expected_declarations'], ['actual', 'actualWire'])
        for path in [test, helper, fixture]:
            self.assertEqual(path.read_bytes(), (self.output / path.relative_to(self.root)).read_bytes())

    def test_rejects_escape_symlink_and_empty_tests(self):
        for name in ['../../else.swift', 'Tests/CompanionDomainTests/RealTests.swift']:
            with self.subTest(name=name):
                self.scope['sources'] = [name]
                with self.assertRaises(ValueError):
                    self.prepare()
        link = self.source.with_name('Link.swift')
        link.symlink_to(self.source)
        self.scope['sources'] = [str(link.relative_to(self.root))]
        with self.assertRaises(ValueError):
            self.prepare()
        self.scope['sources'] = [str(self.source.relative_to(self.root))]
        self.scope['tests'] = []
        with self.assertRaisesRegex(ValueError, 'No test declarations'):
            self.prepare()
        with self.assertRaises(ValueError):
            portable.prepare(self.root, self.root / 'outside', self.scope, '')

    def test_generated_directory_cannot_link_outside_projection(self):
        self.output.mkdir(parents=True)
        (self.output / 'Sources').symlink_to(self.source.parent.parent)
        with self.assertRaisesRegex(ValueError, 'escapes'):
            self.prepare()
        self.assertTrue(self.source.exists())

    @staticmethod
    def xunit(*cases, tests=None, failures=0, errors=0, skipped=0):
        count = len(cases) if tests is None else tests
        body = '\n    '.join(cases)
        return (
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            '<testsuites>\n'
            f'  <testsuite name="TestResults" errors="{errors}" tests="{count}" '
            f'failures="{failures}" skipped="{skipped}" time="0.01">\n'
            f'    {body}\n'
            '  </testsuite>\n'
            '</testsuites>\n'
        )

    def test_duplicate_bare_names_require_distinct_discovery_and_terminal_results(self):
        second = self.test.with_name('Other.swift')
        second.write_text('@Test func actual() {}\n')
        self.scope['tests'].append(str(second.relative_to(self.root)))
        receipt = self.prepare()
        self.assertEqual(receipt['expected_declarations'], ['actual', 'actual'])
        good = {'exit_code': 0, 'test_summaries': []}
        listing = 'Mod.First/actual()\nMod.Second/actual()'
        one = self.xunit('<testcase classname="Mod.First" name="actual()" time="0.001" />')
        duplicate_first = self.xunit(
            '<testcase classname="Mod.First" name="actual()" time="0.001" />',
            '<testcase classname="Mod.First" name="actual()" time="0.001" />',
        )
        wrong_second_suite = self.xunit(
            '<testcase classname="Mod.First" name="actual()" time="0.001" />',
            '<testcase classname="Mod.Other" name="actual()" time="0.001" />',
        )
        two = self.xunit(
            '<testcase classname="Mod.First" name="actual()" time="0.001" />',
            '<testcase classname="Mod.Second" name="actual()" time="0.001" />',
        )
        self.assertFalse(portable.test_verdict(good, listing, ['actual', 'actual'], [one])['passed'])
        dup_verdict = portable.test_verdict(good, listing, ['actual', 'actual'], [duplicate_first])
        self.assertFalse(dup_verdict['passed'], dup_verdict)
        self.assertFalse(dup_verdict['xunit_valid'])
        self.assertIn('Mod.Second.actual()', dup_verdict['runtime_missing_qualified'])
        wrong_verdict = portable.test_verdict(good, listing, ['actual', 'actual'], [wrong_second_suite])
        self.assertFalse(wrong_verdict['passed'], wrong_verdict)
        self.assertIn('Mod.Second.actual()', wrong_verdict['runtime_missing_qualified'])
        self.assertFalse(portable.test_verdict(good, 'Mod.First/actual()', ['actual', 'actual'], [two])['passed'])
        self.assertTrue(portable.test_verdict(good, listing, ['actual', 'actual'], [two])['passed'])

    def test_comments_not_declared_and_real_parameterized_names_are(self):
        self.assertEqual(portable.declarations('// @Test func fake() {}\n@Test(arguments: [1,2])\nfunc real(_ a: Int) {}'), ['real'])

    def test_nonempty_passing_discovered_run_required(self):
        good = {'exit_code': 0, 'test_summaries': []}
        ok_xml = self.xunit('<testcase classname="Mod.Suite" name="actual()" time="0.001" />')
        self.assertTrue(portable.test_verdict(good, 'Mod.Suite/actual()', ['actual'], [ok_xml])['passed'])
        for row, listing, docs in [
            ({'exit_code': 1, 'test_summaries': []}, 'Mod.Suite/actual()', [ok_xml]),
            (good, 'Mod.Suite/actual()', []),
            (good, 'Mod.Suite/actual()', ['']),
            (good, 'Mod.Suite/actual()', ['<broken']),
            (good, 'Mod.Suite/actual()', [self.xunit(tests=0)]),
            (good, 'Mod.Suite/actual()', [self.xunit('<testcase classname="Mod.Suite" name="actual()" time="0.001" />', tests=2)]),
            (good, 'Mod.Suite/someOtherTest()', [ok_xml]),
        ]:
            with self.subTest(row=row, listing=listing, docs=docs):
                self.assertFalse(portable.test_verdict(row, listing, ['actual'], docs)['passed'])

    def test_discovered_but_disabled_failed_or_missing_in_xunit_is_not_passing(self):
        good = {'exit_code': 0, 'test_summaries': []}
        param_xml = self.xunit('<testcase classname="Mod.Suite" name="actual(cols:)" time="0.001" />')
        self.assertTrue(portable.test_verdict(good, 'Mod.Suite/actual(cols:)', ['actual'], [param_xml])['passed'])
        for xml in [
            self.xunit('<testcase classname="Mod.Suite" name="actual()"><skipped>disabled</skipped></testcase>', tests=0, skipped=1),
            self.xunit('<testcase classname="Mod.Suite" name="actual()"><failure message="boom" /></testcase>', failures=1),
            self.xunit('<testcase classname="Mod.Suite" name="actual()"><error message="crash" /></testcase>', errors=1),
            self.xunit('<testcase classname="Mod.Suite" name="other()" time="0.001" />'),
            self.xunit(
                '<testcase classname="Mod.Suite" name="actual()" time="0.001" />',
                '<testcase classname="Mod.Suite" name="extra()"><failure message="extra failed" /></testcase>',
                failures=1,
            ),
        ]:
            with self.subTest(xml=xml):
                self.assertFalse(portable.test_verdict(good, 'Mod.Suite/actual()', ['actual'], [xml])['passed'])

    def test_console_log_loss_does_not_fail_when_structured_xunit_and_empty_xctest_companion_pass(self):
        # Mirrors merge-queue run 49601291907 where console output missed passed lines while Swift Testing passed all tests.
        empty_xctest = self.xunit(tests=0)
        st_xml = self.xunit(
            '<testcase classname="ClubhouseTransportTests" name="first()" time="0.001" />',
            '<testcase classname="ClubhouseTransportTests.SuiteA" name="second(x:)" time="0.001" />',
        )
        verdict = portable.test_verdict(
            {'exit_code': 0, 'test_summaries': []},
            '[0/1] Planning build\nClubhouseTransportTests.first()\nClubhouseTransportTests.SuiteA/second(x:)',
            ['first', 'second'],
            [st_xml, empty_xctest],
        )
        self.assertTrue(verdict['passed'], verdict)
        self.assertEqual(verdict['xunit_passed'], 2)
        self.assertEqual(verdict['runtime_missing_declarations'], [])
        self.assertEqual(verdict['runtime_missing_qualified'], [])

    def test_stale_xunit_is_removed_before_running_tests(self):
        results = self.root / 'results'
        results.mkdir(parents=True)
        stale = results / 'xunit-swift-testing.xml'
        stale.write_text(self.xunit('<testcase classname="Mod" name="actual()" time="0.001" />'))
        scope = {'selected': [{'path': 'source.swift', 'copy': 'copy.swift', 'sha256': 'same'}], 'expected_declarations': ['actual']}
        def fake_run(command, log):
            log.write_text('Suite/actual()\n')
            return {'name': 'fake', 'exit_code': 0, 'seconds': 0, 'tests_executed': 0, 'test_summaries': []}
        with patch.object(portable, 'ROOT', self.root), patch.object(portable, 'prepare', return_value=scope), \
             patch.object(portable, 'run', side_effect=fake_run), patch.object(portable, 'digest', return_value='same'), \
             patch.object(portable, 'checkout_sha', return_value='exact'), \
             patch.object(portable.subprocess, 'check_output', return_value='Swift'), \
             patch.object(sys, 'argv', ['portable.py', '--results', 'results']), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(portable.main(), 1)
        self.assertFalse(stale.exists())
        report = json.loads((results / 'portable.json').read_text())
        self.assertFalse(report['verdict']['passed'])

    def test_late_integrity_error_remains_red_after_passing_verdict(self):
        results = self.root / 'results'
        scope = {'selected': [{'path': 'source.swift', 'copy': 'copy.swift', 'sha256': 'original'}], 'expected_declarations': ['actual']}
        ok_xml = self.xunit('<testcase classname="Mod" name="actual()" time="0.001" />')
        def fake_run(command, log):
            log.write_text('Mod.actual()\n')
            if '--xunit-output' in command:
                (results / 'xunit-swift-testing.xml').write_text(ok_xml)
            return {'name': 'fake', 'exit_code': 0, 'seconds': 0, 'tests_executed': 1, 'test_summaries': [('1', '1', 'passed')]}
        with patch.object(portable, 'ROOT', self.root), patch.object(portable, 'prepare', return_value=scope), patch.object(portable, 'run', side_effect=fake_run), patch.object(portable, 'digest', return_value='changed'), patch.object(portable, 'checkout_sha', return_value='exact'), patch.object(portable.subprocess, 'check_output', return_value='Swift'), patch.object(sys, 'argv', ['portable.py', '--results', 'results']), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(portable.main(), 1)
        report = json.loads((results/'portable.json').read_text())
        self.assertFalse(report['verdict']['passed'])
        self.assertIn('changed during execution', report['error'])


if __name__ == '__main__':
    unittest.main()
