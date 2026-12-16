import importlib.util
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

ROOT=Path(__file__).resolve().parents[3]
spec=importlib.util.spec_from_file_location('artifact_audit', ROOT/'scripts/audit-test-artifacts.py')
audit=importlib.util.module_from_spec(spec); spec.loader.exec_module(audit)


class ArtifactAuditTests(unittest.TestCase):
    def test_comments_metadata_indexes_and_command_names_do_not_count_as_fixture_loads(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); tests=root/'Tests/CompanionDomainTests'; tests.mkdir(parents=True)
            fixtures=root/'Tests/Fixtures/AnnexContract'; fixtures.mkdir(parents=True)
            (fixtures/'kept.json').write_text('{}'); (fixtures/'unused.json').write_text('{}')
            (fixtures/'index.json').write_text(json.dumps({'files':['kept.json','unused.json']}))
            (tests/'ExampleTests.swift').write_text('let a = fixture("kept.json")\n// fixture("unused.json")\nlet command = "unused"\n')
            report=audit.inspect(root)
            self.assertIn('Tests/Fixtures/AnnexContract/unused.json', report['unloaded_fixtures'])
            self.assertNotIn('Tests/Fixtures/AnnexContract/kept.json', report['unloaded_fixtures'])

    def test_ci_parser_fixture_files_are_included_without_counting_comments(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); tests=root/'scripts/ci/tests'; tests.mkdir(parents=True)
            fixtures=tests/'fixtures'; fixtures.mkdir()
            (fixtures/'loaded.json').write_text('{}'); (fixtures/'unused.json').write_text('{}')
            (tests/'test_example.py').write_text('read("loaded.json")\n# read("unused.json")\n')
            self.assertEqual(audit.inspect(root)['unloaded_fixtures'], ['scripts/ci/tests/fixtures/unused.json'])
            workflows=root/'.github/workflows'; workflows.mkdir(parents=True)
            (workflows/'test.yml').write_text('run: command --input scripts/ci/tests/fixtures/unused.json\n')
            self.assertEqual(audit.inspect(root)['unloaded_fixtures'], [])

    def test_manifest_loaded_pinned_files_count_but_missing_or_mismatched_pins_do_not(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); tests=root/'Tests/CompanionDomainTests'; tests.mkdir(parents=True)
            fixtures=root/'Tests/Fixtures/Shared'; fixtures.mkdir(parents=True)
            (fixtures/'manifest.json').write_text('{}')
            source=fixtures/'SOURCE.json'
            source.write_text(json.dumps({'files':[{'path':'desktop/manifest.json', 'sha256':hashlib.sha256(b'{}').hexdigest()}]}))
            self.assertIn('Tests/Fixtures/Shared/manifest.json', audit.inspect(root)['unloaded_fixtures'])
            (tests/'SharedTests.swift').write_text('let provenance = load("SOURCE.json")')
            self.assertEqual(audit.inspect(root)['unloaded_fixtures'], [])
            (fixtures/'manifest.json').write_text('{"changed":true}')
            self.assertEqual(audit.inspect(root)['unloaded_fixtures'], ['Tests/Fixtures/Shared/manifest.json'])

    def test_bundle_stems_are_references_but_new_test_trees_and_unset_opt_in_flags_are_reported(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); tests=root/'Tests/ClubhouseTransportTests'; tests.mkdir(parents=True)
            data=root/'Tests/ClubhouseTransportTests/Fixtures'; data.mkdir()
            (data/'sample.json').write_text('{}')
            (tests/'ExampleTests.swift').write_text('let value = bundle.url(forResource: "sample", withExtension: "json")')
            dead=root/'Tests/NotInATarget'; dead.mkdir(); (dead/'DeadTests.swift').write_text('func testNeverRuns() {}')
            ui=root/'Annex/AnnexUITests'; ui.mkdir(parents=True)
            (ui/'OptInTests.swift').write_text('try XCTSkipUnless(env["CLUBHOUSE_RUN_EXAMPLE"] == "1")')
            report=audit.inspect(root)
            self.assertEqual(report['unloaded_fixtures'], [])
            self.assertEqual(report['unowned_tests'], ['Tests/NotInATarget/DeadTests.swift'])
            self.assertEqual(report['unset_opt_in_flags'], ['CLUBHOUSE_RUN_EXAMPLE'])
            workflows=root/'.github/workflows'; workflows.mkdir(parents=True)
            (workflows/'test.yml').write_text('TEST_RUNNER_CLUBHOUSE_RUN_EXAMPLE: 1')
            self.assertEqual(audit.inspect(root)['unset_opt_in_flags'], [])

    def test_hosted_opt_in_flags_require_a_real_script_or_workflow_caller(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); hosted=root/'Annex/AnnexTests'; hosted.mkdir(parents=True)
            (hosted/'OptInTests.swift').write_text('try XCTSkipUnless(env["CLUBHOUSE_RUN_HOSTED_EXAMPLE"] == "1")')
            self.assertEqual(audit.inspect(root)['unset_opt_in_flags'], ['CLUBHOUSE_RUN_HOSTED_EXAMPLE'])
            scripts=root/'scripts'; scripts.mkdir()
            (scripts/'prepare_example.py').write_text('env["CLUBHOUSE_RUN_HOSTED_EXAMPLE"] = "1"')
            self.assertEqual(audit.inspect(root)['unset_opt_in_flags'], [])
