import importlib.util
import json
import os
import pathlib
import sys
import tempfile
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / 'scripts'))
from deinit_surface import fingerprint

spec = importlib.util.spec_from_file_location('check_deinits', ROOT / 'scripts/check-isolated-deinits.py')
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

BOX, TASK = {'properties': {'flag': 'Bool'}}, {'properties': {'view': 'UIView'}}
DEINIT = ['nonisolated deinit { Task { @ MainActor [ view ] in _ = view } }']
SITE = [{'expression': 'Store ( service : service )', 'producers': {'service': 'Live ( )'}}]


class PolicyTests(unittest.TestCase):
    def setUp(self):
        self.surfaces = {'A.swift': {'classes': {'Box': BOX, 'Deferred': TASK}, 'deinits': {'Deferred': DEINIT},
                                     'captureSites': {'constructor:Store': SITE}}}
        self.policy = {
            'classes': {
                'Box': {'policy': 'arc_only', 'source': 'A.swift', 'reason': 'One Bool.', 'surface': fingerprint(BOX)},
                'Deferred': {'policy': 'main_actor_task', 'source': 'A.swift', 'reason': 'Owns a view.',
                             'surface': fingerprint(TASK), 'deinit': fingerprint(DEINIT)},
                'Screen': {'policy': 'main_actor', 'source': 'A.swift', 'reason': 'UIView subclass.'},
            },
            'captureSites': {'A.swift': {'constructor:Store': fingerprint(SITE)}},
        }

    def errors(self, text='nonisolated deinit {}'):
        return check.source_errors(self.policy, self.surfaces, lambda _: text)

    def assertOneError(self, errors, *parts):
        self.assertEqual(len(errors), 1, errors)
        for part in parts:
            self.assertIn(part, errors[0])

    def test_a_reviewed_policy_passes(self):
        self.assertEqual(self.errors(), [])
        self.assertEqual(check.binary_errors(self.policy, {'Screen'}), [])

    def test_a_symbol_name_that_is_not_utf8_does_not_stop_the_check(self):
        with tempfile.TemporaryDirectory() as folder:
            tool = pathlib.Path(folder, 'xcrun')   # nm prints a raw byte, swift-demangle passes its input on
            tool.write_text("#!/bin/sh\n[ \"$1\" = nm ] && printf '__TtC\\220Once\\nClubhouseGo.Screen.__isolated_deallocating_deinit\\n' || cat\n")
            tool.chmod(0o755)
            with mock.patch.dict(os.environ, {'PATH': f'{folder}:{os.environ["PATH"]}'}):
                self.assertEqual(check.isolated_classes('app'), {'Screen'})

    def test_a_changed_property_fails_and_shows_what_to_review(self):
        now = {'properties': {'flag': 'Bool', 'layer': 'CALayer ?'}}
        self.surfaces['A.swift']['classes']['Box'] = now
        self.assertOneError(self.errors(), 'Box: what it owns changed', 'CALayer ?', fingerprint(now))

    def test_a_removed_class_and_a_missing_hash_fail(self):
        del self.policy['classes']['Box']['surface']
        self.assertOneError(self.errors(), 'Box: what it owns changed')
        del self.surfaces['A.swift']['classes']['Box']
        self.assertOneError(self.errors(), 'Box: not found in A.swift')

    def test_a_property_without_a_type_cannot_be_approved(self):
        now = {'properties': {'flag': '<requires explicit type>'}}
        self.surfaces['A.swift']['classes']['Box'] = now
        self.policy['classes']['Box']['surface'] = fingerprint(now)
        self.assertOneError(self.errors(), 'Box: give every stored property an explicit type')

    def test_a_deferred_class_needs_its_one_reviewed_deinit(self):
        for now in (['nonisolated deinit {}'], DEINIT * 2, []):
            with self.subTest(now=now):
                self.surfaces['A.swift']['deinits']['Deferred'] = now
                self.assertOneError(self.errors(), 'Deferred: its deinit changed')
        # Copying the hash in doesn't approve a second body.
        self.surfaces['A.swift']['deinits']['Deferred'] = DEINIT * 2
        self.policy['classes']['Deferred']['deinit'] = fingerprint(DEINIT * 2)
        self.assertOneError(self.errors(), 'Deferred: its deinit changed')

    def test_an_arc_only_class_needs_an_empty_deinit(self):
        self.assertOneError(self.errors(text='deinit {}'), 'Box: needs an empty nonisolated deinit')

    def test_changed_new_removed_and_unresolved_closures_fail(self):
        sites = self.surfaces['A.swift']['captureSites']
        sites['constructor:Store'] = [{'expression': 'Store ( view )', 'producers': {}}]
        self.assertOneError(self.errors(), 'constructor:Store changed', 'Store ( view )')
        sites['constructor:Store'] = SITE
        sites['callback:onRoutes'] = SITE
        self.assertOneError(self.errors(), 'callback:onRoutes changed')
        del sites['callback:onRoutes'], sites['constructor:Store']
        self.assertOneError(self.errors(), 'constructor:Store is gone')
        sites['constructor:Store'] = SITE
        sites['unresolved:contextual-init'] = SITE
        self.policy['captureSites']['A.swift']['unresolved:contextual-init'] = fingerprint(SITE)
        self.assertOneError(self.errors(), 'unresolved .init')

    def test_the_app_must_agree_with_the_policy(self):
        self.assertOneError(check.binary_errors(self.policy, {'Screen', 'New'}), 'New: has an isolated deinit but no entry')
        self.assertOneError(check.binary_errors(self.policy, {'Screen', 'Box'}), 'Box: arc_only needs an explicit nonisolated deinit')
        self.assertOneError(check.binary_errors(self.policy, set()), 'Screen: lost its isolated deinit')

    def test_missing_reasons_modes_and_order_fail(self):
        self.policy['classes']['Box']['reason'] = ''
        self.assertOneError(self.errors(), 'Box: needs a valid policy and a reason')
        self.policy['classes']['Box']['reason'] = 'One Bool.'
        self.policy['classes'] = dict(reversed(self.policy['classes'].items()))
        self.assertOneError(self.errors(), 'alphabetical order')

    def test_the_policy_keeps_one_short_line_per_class(self):
        path = ROOT / check.POLICY
        lines = path.read_text().splitlines()
        for name, entry in json.loads(path.read_text())['classes'].items():
            self.assertEqual(sum(line.startswith(f'    "{name}": {{') and line.rstrip(',').endswith('}') for line in lines), 1, name)
            self.assertLessEqual(len(entry['reason']), 260, name)


if __name__ == '__main__':
    unittest.main()
