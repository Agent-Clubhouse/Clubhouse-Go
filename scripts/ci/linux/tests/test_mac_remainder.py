import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import mac_remainder as remainder


class CoverageUnionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.file = self.root / 'Annex/Annex/Companion/Domain/Leaf.swift'
        self.file.parent.mkdir(parents=True)
        self.file.write_text('unchanged leaf\n')
        self.scope = self.root / 'scripts/ci/linux/scope.json'
        self.scope.parent.mkdir(parents=True)
        self.scope.write_text(json.dumps({'sources': [str(self.file.relative_to(self.root))]}))
        self.directory = self.root / 'results'
        self.directory.mkdir()
        self.report = {'verdict': {'passed': True}, 'checkout_sha': 'exact',
                       'scope_sha256': remainder.digest(self.scope),
                       'selected': [{'path': str(self.file.relative_to(self.root)),
                                     'copy': 'build/ci-linux-portable/Sources/CompanionDomain/Leaf.swift',
                                     'sha256': remainder.digest(self.file)}]}
        self.receipt = self.directory / 'portable.json'
        self.save()

    def save(self):
        self.receipt.write_text(json.dumps(self.report))

    def test_receipt_requires_exact_checkout_scope_files_and_bytes(self):
        self.assertEqual(remainder.validate(self.root, self.directory, 'exact'), self.report)
        for key, value in [('checkout_sha', 'stale'), ('verdict', {'passed': False}),
                           ('scope_sha256', 'stale'), ('selected', [])]:
            original = self.report[key]
            self.report[key] = value; self.save()
            with self.subTest(key=key), self.assertRaises(ValueError):
                remainder.validate(self.root, self.directory, 'exact')
            self.report[key] = original
        self.save(); self.file.write_text('changed bytes')
        with self.assertRaises(ValueError):
            remainder.validate(self.root, self.directory, 'exact')

    def test_copy_destination_must_match_the_current_scope(self):
        self.report['selected'][0]['copy'] = 'build/ci-linux-portable/Sources/CompanionDomain/Other.swift'
        self.save()
        with self.assertRaisesRegex(ValueError, 'destination'):
            remainder.validate(self.root, self.directory, 'exact')

    def test_union_counts_each_native_line_once_and_preserves_denominator(self):
        summary = {'data': [{'files': [{'filename': str(self.file), 'summary': {'lines': {'count': 3, 'covered': 1, 'percent': 100/3}}}]}]}
        native = {str(self.file): {1: False, 2: True, 3: False}}
        linux = {'/linux/repo/' + self.report['selected'][0]['copy']: {1: True, 2: True, 99: True}}
        result = remainder.merge(self.root, self.report, native, linux, summary)
        lines = result['data'][0]['files'][0]['summary']['lines']
        self.assertEqual((lines['covered'], lines['count']), (2, 3))
        self.assertAlmostEqual(lines['percent'], 200/3)
        self.assertEqual(result['line_coverage_union']['other_metrics'], 'native only; only line coverage is unioned')

    def test_native_export_disagreement_fails_closed(self):
        summary = {'data': [{'files': [{'filename': str(self.file), 'summary': {'lines': {'count': 2, 'covered': 0}}}]}]}
        linux = {'/linux/' + self.report['selected'][0]['copy']: {1: True}}
        with self.assertRaisesRegex(ValueError, 'disagree'):
            remainder.merge(self.root, self.report, {str(self.file): {1: True}}, linux, summary)

    def test_missing_native_file_or_empty_import_fails_closed(self):
        summary = {'data': [{'files': []}]}
        for linux in [{}, {'/linux/' + self.report['selected'][0]['copy']: {1: True}}]:
            with self.subTest(linux=linux), self.assertRaises(ValueError):
                remainder.merge(self.root, self.report, {}, linux, summary)

    def test_lcov_handles_repeated_file_records_without_double_counting(self):
        parsed = remainder.lcov('SF:a\nDA:1,0\nDA:2,1\nend_of_record\nSF:a\nDA:1,1\nend_of_record\n')
        self.assertEqual(parsed, {'a': {1: True, 2: True}})
        with self.assertRaises(ValueError):
            remainder.lcov('DA:1,1\n')


if __name__ == '__main__':
    unittest.main()
