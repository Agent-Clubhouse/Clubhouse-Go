import importlib.util
from pathlib import Path
import plistlib
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location('prepare_measurements', ROOT/'scripts/prepare-deep-performance-measurements.py')
prepare = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prepare)


class PrepareMeasurementsTests(unittest.TestCase):
    def fixture(self):
        return {'__xctestrun_metadata__': {'FormatVersion': 2}, 'TestConfigurations': [{'TestTargets': [
            {'BlueprintName': 'ClubhouseGoTests', 'TestHostPath': '__TESTROOT__/Debug/App.app/App',
             'EnvironmentVariables': {'KEEP': 'yes'}, 'TestingEnvironmentVariables': {'OTHER': 'kept'}},
            {'BlueprintName': 'ClubhouseGoUITests', 'EnvironmentVariables': {'UI': 'unchanged'}}]}]}

    def test_sets_real_host_environments_without_touching_source_or_other_targets(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp); source = root/'original.xctestrun'; output_dir = root/'results'; output_dir.mkdir()
            output = output_dir/'opted.xctestrun'
            original = plistlib.dumps(self.fixture()); source.write_bytes(original)
            self.assertEqual(prepare.prepare(source, output), 1)
            self.assertEqual(source.read_bytes(), original)
            targets = plistlib.loads(output.read_bytes())['TestConfigurations'][0]['TestTargets']
            self.assertEqual(targets[0]['EnvironmentVariables'], {'KEEP': 'yes', prepare.FLAG: '1'})
            self.assertEqual(targets[0]['TestingEnvironmentVariables'], {'OTHER': 'kept', prepare.FLAG: '1'})
            self.assertEqual(targets[0]['TestHostPath'], str(root.resolve()/'Debug/App.app/App'))
            self.assertEqual(targets[1], self.fixture()['TestConfigurations'][0]['TestTargets'][1])

    def test_refuses_to_overwrite_input_or_existing_measurement_configuration(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp); source = root/'original.xctestrun'; output = root/'opted.xctestrun'
            original = plistlib.dumps(self.fixture()); source.write_bytes(original); output.write_bytes(b'preserved')
            with self.assertRaises(FileExistsError): prepare.prepare(source, source)
            with self.assertRaises(FileExistsError): prepare.prepare(source, output)
            self.assertEqual(source.read_bytes(), original)
            self.assertEqual(output.read_bytes(), b'preserved')

    def test_rejects_unsupported_or_missing_targets_before_creating_output(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp); source = root/'original.xctestrun'; output = root/'opted.xctestrun'
            for value in ({'__xctestrun_metadata__': {'FormatVersion': 1}},
                          {'__xctestrun_metadata__': {'FormatVersion': 2}, 'TestConfigurations': []}):
                source.write_bytes(plistlib.dumps(value))
                with self.assertRaises(ValueError): prepare.prepare(source, output)
                self.assertFalse(output.exists())
