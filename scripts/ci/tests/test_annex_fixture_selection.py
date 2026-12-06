import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location('fixture_selection', ROOT/'scripts/fixtures/select-annex-contract.py')
selection = importlib.util.module_from_spec(spec)
spec.loader.exec_module(selection)


class FixtureSelectionTests(unittest.TestCase):
    def source(self, root):
        source = root/'desktop'
        (source/'commands').mkdir(parents=True)
        (source/'keep.json').write_bytes(b'{"message":"\\u00e9"}\n')
        (source/'commands/deferred.json').write_text('{"unimplemented":true}\n')
        (source/'index.json').write_text(json.dumps({'version': 1, 'files': ['keep.json', 'commands/deferred.json']}))
        return source

    def test_selected_bytes_and_index_stay_in_sync_without_the_deferred_fixture(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp); source = self.source(root); out = root/'selected'
            skipped = selection.select(source, out, {'commands/deferred.json': 'Unimplemented phone command (#743).'})
            self.assertEqual(skipped, ['commands/deferred.json'])
            self.assertEqual((out/'keep.json').read_bytes(), (source/'keep.json').read_bytes())
            self.assertEqual(json.loads((out/'index.json').read_text()), {'version': 1, 'files': ['keep.json']})
            self.assertFalse((out/'commands/deferred.json').exists())
            self.assertTrue((source/'commands/deferred.json').exists(), 'Selection never edits the desktop checkout')
            selection.select(source, root/'checked', {'commands/deferred.json': 'Unimplemented phone command (#743).'})
            self.assertEqual((out/'index.json').read_bytes(), (root/'checked/index.json').read_bytes())

    def test_unknown_new_fixture_is_kept_for_the_usage_guard_to_require_a_test(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); source=self.source(root)
            selection.select(source, root/'out', {'not-in-this-desktop.json': 'Already retired.'})
            self.assertTrue((root/'out/commands/deferred.json').exists())

    def test_missing_unindexed_or_unsafe_data_refuses_the_sync(self):
        for damage in ['missing', 'extra', 'unsafe', 'duplicate']:
            with self.subTest(damage=damage), tempfile.TemporaryDirectory() as tmp:
                root=Path(tmp); source=self.source(root)
                if damage=='missing': (source/'keep.json').unlink()
                if damage=='extra': (source/'unindexed.json').write_text('{}')
                if damage in ['unsafe','duplicate']:
                    files=['../outside.json'] if damage=='unsafe' else ['keep.json','keep.json']
                    (source/'index.json').write_text(json.dumps({'files':files}))
                with self.assertRaises(ValueError): selection.select(source, root/'out', {})
