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

    def test_duplicate_bare_names_require_distinct_discovery_and_terminal_results(self):
        second = self.test.with_name('Other.swift')
        second.write_text('@Test func actual() {}\n')
        self.scope['tests'].append(str(second.relative_to(self.root)))
        receipt = self.prepare()
        self.assertEqual(receipt['expected_declarations'], ['actual', 'actual'])
        good = {'exit_code': 0, 'test_summaries': [('2', '2', 'passed')]}
        listing = 'First/actual()\nSecond/actual()'
        one = '✔ Test actual() passed after 0.001 seconds.\n'
        self.assertFalse(portable.test_verdict(good, listing, ['actual', 'actual'], one)['passed'])
        self.assertFalse(portable.test_verdict(good, 'First/actual()', ['actual', 'actual'], one * 2)['passed'])
        self.assertTrue(portable.test_verdict(good, listing, ['actual', 'actual'], one * 2)['passed'])

    def test_comments_not_declared_and_real_parameterized_names_are(self):
        self.assertEqual(portable.declarations('// @Test func fake() {}\n@Test(arguments: [1,2])\nfunc real(_ a: Int) {}'), ['real'])

    def test_release_only_if_not_debug_declarations_are_excluded_from_debug_discovery(self):
        source = (
            '#if !DEBUG\n@Test func releaseOnly() {}\n#else\n@Test func debugBranch() {}\n#endif\n'
            '#if !DEBUG\n#if os(Linux)\n@Test func nestedReleaseOnly() {}\n#endif\n#endif\n'
            '#if DEBUG\n@Test func debugOnly() {}\n#endif\n'
        )
        self.assertEqual(portable.declarations(source), ['debugBranch', 'debugOnly'])

    def test_nonempty_passing_discovered_run_required(self):
        good = {'exit_code': 0, 'test_summaries': [('1', '1', 'passed')]}
        self.assertTrue(portable.test_verdict(good, 'Suite/actual()', ['actual'], '✔ Test actual() passed after 0.001 seconds.')['passed'])
        for row, listing in [({'exit_code': 1, 'test_summaries': good['test_summaries']}, 'actual()'),
                             ({'exit_code': 0, 'test_summaries': []}, 'actual()'),
                             ({'exit_code': 0, 'test_summaries': [('0', '0', 'passed')]}, 'actual()'),
                             (good, 'Suite/someOtherTest()')]:
            with self.subTest(row=row, listing=listing):
                self.assertFalse(portable.test_verdict(row, listing, ['actual'], '✔ Test actual() passed after 0.001 seconds.')['passed'])

    def test_discovered_but_disabled_or_unfinished_is_not_passing(self):
        good = {'exit_code': 0, 'test_summaries': [('2', '1', 'passed')]}
        self.assertTrue(portable.test_verdict(good, 'Suite/actual()', ['actual'], '✔ Test actual(cols:) with 2 test cases passed after 0.001 seconds.')['passed'])
        for log in ['◇ Test actual() skipped.', '◇ Test actual() started.', '✔ Test other() passed after 0.001 seconds.']:
            self.assertFalse(portable.test_verdict(good, 'Suite/actual()', ['actual'], log)['passed'])

    def test_late_integrity_error_remains_red_after_passing_verdict(self):
        results = self.root / 'results'
        scope = {'selected': [{'path': 'source.swift', 'copy': 'copy.swift', 'sha256': 'original'}], 'expected_declarations': ['actual']}
        def fake_run(command, log):
            log.write_text('actual()\n✔ Test actual() passed after 0.001 seconds.\n')
            return {'name': 'fake', 'exit_code': 0, 'seconds': 0, 'tests_executed': 1, 'test_summaries': [('1','1','passed')]}
        with patch.object(portable, 'ROOT', self.root), patch.object(portable, 'prepare', return_value=scope), patch.object(portable, 'run', side_effect=fake_run), patch.object(portable, 'digest', return_value='changed'), patch.object(portable, 'checkout_sha', return_value='exact'), patch.object(portable.subprocess, 'check_output', return_value='Swift'), patch.object(sys, 'argv', ['portable.py', '--results', 'results']), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(portable.main(), 1)
        report = json.loads((results/'portable.json').read_text())
        self.assertFalse(report['verdict']['passed'])
        self.assertIn('changed during execution', report['error'])


if __name__ == '__main__':
    unittest.main()
