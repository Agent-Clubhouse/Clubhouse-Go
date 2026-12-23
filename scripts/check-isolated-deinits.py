#!/usr/bin/env python3
"""Check the reviewed deinit policy against the source and a Debug app's deinit symbols.

usage: check-isolated-deinits.py [ClubhouseGo.debug.dylib]

Without a binary, only the source checks run. The policy keeps a hash of what each class
owns, so changing a stored property, a base class or a reviewed closure fails here until
someone has looked at it again. Never copy a new hash in just to pass: review what the
class owns first and explain it in the PR. See docs/isolated-deinit.md.
"""
import json
import pathlib
import re
import subprocess
import sys

from deinit_surface import app_sources, extract, fingerprint

POLICY = 'scripts/isolated-deinit-policy.json'
MODES = ('arc_only', 'main_actor_task', 'main_actor', 'generated')


def changed(label, actual, advice):
    return (f'{label}\n    {advice}\n    now: {json.dumps(actual, sort_keys=True)}\n'
            f'    hash once reviewed: {fingerprint(actual)}')


def source_errors(policy, surfaces, read):
    errors = []
    classes = policy['classes']
    if list(classes) != sorted(classes, key=str.lower):
        errors.append(f'{POLICY}: keep the classes in alphabetical order, one per line, so separate changes merge cleanly')
    for name, entry in classes.items():
        mode, source = entry['policy'], entry['source']
        if mode not in MODES or not entry['reason']:
            errors.append(f'{name}: needs a valid policy and a reason')
        if mode != 'generated' and not source:
            errors.append(f'{name}: needs the path of the reviewed source')
        if mode not in ('arc_only', 'main_actor_task') or not source:
            continue
        found = surfaces.get(source, {})
        actual = found.get('classes', {}).get(name)
        if actual is None:
            errors.append(f'{name}: not found in {source}')
        elif entry.get('surface') != fingerprint(actual):
            errors.append(changed(f'{name}: what it owns changed', actual, 'Check that it can still be released on any thread.'))
        if '<requires explicit type>' in json.dumps(actual):
            errors.append(f'{name}: give every stored property an explicit type, so the review does not depend on method bodies')
        if mode == 'main_actor_task':
            deinits = found.get('deinits', {}).get(name) or []
            if len(deinits) != 1 or entry.get('deinit') != fingerprint(deinits):
                errors.append(changed(f'{name}: its deinit changed', deinits,
                                      'It needs exactly one deinit, and that must hand every UI owner to a MainActor task.'))
        elif 'nonisolated deinit {}' not in read(source):
            errors.append(f'{name}: needs an empty nonisolated deinit')
    actual_sites = {path: data['captureSites'] for path, data in surfaces.items() if data['captureSites']}
    for path in sorted(actual_sites.keys() | policy['captureSites'].keys()):
        actual, expected = actual_sites.get(path, {}), policy['captureSites'].get(path, {})
        for site in sorted(actual.keys() | expected.keys()):
            if site == 'unresolved:contextual-init':
                errors.append(f'{path}: an unresolved .init could construct a reviewed owner. Spell out its type instead of approving it')
            elif site not in actual:
                errors.append(f'{path}: {site} is gone, so remove it from the policy')
            elif fingerprint(actual[site]) != expected.get(site):
                errors.append(changed(f'{path}: {site} changed', actual[site], 'Check what the closure captures and who made it.'))
    return errors


def isolated_classes(binary):
    # A few symbol names hold raw bytes that aren't UTF-8 (#1088). No deinit name does.
    symbols = subprocess.check_output(['xcrun', 'nm', '-j', str(binary)], text=True, errors='replace')
    demangled = subprocess.check_output(['xcrun', 'swift-demangle'], input=symbols, text=True)
    isolated = set()
    for line in demangled.splitlines():
        if line.startswith('ClubhouseGo.') and line.endswith('.__isolated_deallocating_deinit'):
            name = line.removeprefix('ClubhouseGo.').removesuffix('.__isolated_deallocating_deinit')
            isolated.add(re.sub(r'\((\w+) in _[0-9A-F]+\)', r'\1', name))
    return isolated


def binary_errors(policy, isolated):
    errors = [f'{name}: has an isolated deinit but no entry in {POLICY}. Use arc_only, with an empty nonisolated deinit, only if '
              'everything it owns can be released on any thread. Otherwise use main_actor, or main_actor_task.'
              for name in sorted(isolated - policy['classes'].keys())]
    for name, entry in policy['classes'].items():
        if entry['policy'] in ('arc_only', 'main_actor_task') and name in isolated:
            errors.append(f'{name}: {entry["policy"]} needs an explicit nonisolated deinit')
        if entry['policy'] in ('main_actor', 'generated') and name not in isolated:
            errors.append(f'{name}: lost its isolated deinit, so its UI state could be released off the main thread')
    return errors


def main(arguments):
    root = pathlib.Path(__file__).resolve().parent.parent
    policy = json.loads((root / POLICY).read_text())
    errors = source_errors(policy, extract(root, app_sources(root)), lambda path: (root / path).read_text())
    checked = 'source only; pass the built app to check its deinits too'
    if arguments:
        isolated = isolated_classes(pathlib.Path(arguments[0]))
        errors += binary_errors(policy, isolated)
        checked = f'{len(isolated)} isolated deinits in the app'
    if errors:
        print('\n'.join(errors), file=sys.stderr)
        print('How to review: docs/isolated-deinit.md', file=sys.stderr)
        return 1
    modes = [entry['policy'] for entry in policy['classes'].values()]
    print(f'Deinit policy: {modes.count("arc_only")} ARC-only and {modes.count("main_actor_task")} deferred classes match ({checked}).')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
