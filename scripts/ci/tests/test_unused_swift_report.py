import importlib.util
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location('unused_swift', ROOT/'scripts/report-unused-swift.py')
reporter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reporter)


class UnusedSwiftReportTests(unittest.TestCase):
    def test_only_product_references_count_and_comments_and_string_contents_do_not(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); product=root/'Annex/Annex'; product.mkdir(parents=True)
            (product/'Owners.swift').write_text('struct Used {}\nstruct Unused {}\nfunc helper() {}\nfunc witness() {}\n')
            (product/'Caller.swift').write_text('let owner = Used()\n// Unused()\nlet text = "helper()"\n')
            tests=root/'Tests'; tests.mkdir(); (tests/'Example.swift').write_text('Unused(); helper()')
            self.assertEqual({row['symbol'] for row in reporter.report(root)['candidates']}, {'Unused','helper','witness'})

    def test_overloaded_names_and_framework_witnesses_are_conservatively_reported_without_a_verdict(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); product=root/'Annex/Annex'; product.mkdir(parents=True)
            (product/'Adapter.swift').write_text('func onStart() {}\nfunc value() {}\nfunc value(x: Int) {}\n')
            report=reporter.report(root)
            self.assertTrue(report['advisory'])
            self.assertIn('protocol', report['limitations'])
            self.assertEqual([row['symbol'] for row in report['candidates']], ['onStart'])
