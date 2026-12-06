import copy
from dataclasses import replace
import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import region_coverage as coverage


class RegionCoverageTests(unittest.TestCase):
    def fixture(self):
        return json.loads((Path(__file__).parent / 'fixtures/closure-lines.json').read_text())

    def test_real_llvm_closures_keep_34_weighted_lines_not_23_physical_lines(self):
        functions, files = coverage.validated_document(self.fixture())
        totals = coverage.summaries(functions)
        self.assertEqual(list(totals.values()), [[34, 34]])
        physical = set().union(*(f.mapped for f in functions))
        self.assertEqual(len(physical), 23)
        self.assertEqual(next(iter(files.values()))['summary']['lines']['count'], 34)

    def test_zero_linux_coverage_cannot_erase_native_or_change_denominator(self):
        native, _ = coverage.validated_document(self.fixture())
        linux = [replace(f, covered=frozenset()) for f in native]
        combined, receipt = coverage.combine_functions(native, linux)
        self.assertEqual(coverage.summaries(combined), coverage.summaries(native))
        self.assertGreater(receipt['matched_functions'], 0)

    def test_independent_closures_on_one_line_recover_their_own_weight(self):
        linux, _ = coverage.validated_document(self.fixture())
        native = [replace(f, covered=frozenset()) for f in linux]
        combined, _ = coverage.combine_functions(native, linux)
        self.assertEqual(list(coverage.summaries(combined).values()), [[34, 34]])

    def test_different_geometry_gets_no_credit(self):
        original, _ = coverage.validated_document(self.fixture())
        native = [replace(f, covered=frozenset()) for f in original]
        linux = [replace(f, geometry=f.geometry + ((999, 1, 999, 2, 0),)) for f in original]
        combined, receipt = coverage.combine_functions(native, linux)
        self.assertEqual(receipt['matched_functions'], 0)
        self.assertEqual(list(coverage.summaries(combined).values()), [[0, 34]])

    def test_generic_instantiations_keep_llvm_maxima_instead_of_summing(self):
        f = coverage.FunctionLines('same.swift', 'generic<Int>', (1, 1), ((1, 1, 3, 2, 0),),
                                   frozenset([1, 2, 3]), frozenset([1]))
        g = replace(f, name='generic<String>', covered=frozenset([1, 2]))
        self.assertEqual(coverage.summaries([f, g]), {'same.swift': [2, 3]})
        combined, _ = coverage.combine_functions([f, g], [replace(f, covered=f.mapped)])
        self.assertEqual(coverage.summaries(combined), {'same.swift': [3, 3]})

    def test_corrupt_summary_empty_profile_and_unknown_format_fail_closed(self):
        for mutation in ['summary', 'empty', 'format']:
            doc = self.fixture()
            if mutation == 'summary': doc['data'][0]['files'][0]['summary']['lines']['count'] = 23
            elif mutation == 'empty': doc['data'][0]['functions'] = []
            else: doc['version'] = '3.0.0'
            with self.subTest(mutation=mutation), self.assertRaises(coverage.CoverageError):
                coverage.validated_document(doc)

    def test_unsupported_region_shapes_kinds_and_counts_fail_closed(self):
        for row in [[1, 1, 1, 1, 0, 0, 0, 0], [1, 1, 2, 1, 0, 0, 0, 8],
                    [1, 1, 2, 1, True, 0, 0, 0], [2, 1, 1, 1, 0, 0, 0, 0]]:
            with self.subTest(row=row), self.assertRaises(coverage.CoverageError):
                coverage.region_lines([row])

    def test_ambiguous_function_identity_fails_closed(self):
        functions, _ = coverage.validated_document(self.fixture())
        with self.assertRaises(coverage.CoverageError):
            coverage.combine_functions(functions + functions[:1], functions)
