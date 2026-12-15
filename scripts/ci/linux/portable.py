#!/usr/bin/env python3
"""Run a named whole-file portable slice without rewriting shipped code or tests."""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess

from probe import checkout_sha, run

SCRIPT = Path(__file__).resolve().parent
ROOT = SCRIPT.parents[2]


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def declarations(text):
    # Ignore examples/comments, preserving positions of real annotations.
    code = re.sub(r'"""[\s\S]*?"""|"(?:\\.|[^"\\\n])*"|//[^\n]*|/\*[\s\S]*?\*/',
                  lambda m: re.sub(r'[^\n]', ' ', m.group(0)), text)
    # Portable builds run in debug configuration, so `#if !DEBUG` blocks are not compiled.
    lines, skip_depth = [], 0
    for line in code.splitlines(keepends=True):
        stripped = line.lstrip()
        if skip_depth:
            if stripped.startswith('#if '):
                skip_depth += 1
            elif stripped.startswith('#endif'):
                skip_depth -= 1
            elif skip_depth == 1 and stripped.startswith('#else'):
                skip_depth = 0
            lines.append('\n' if line.endswith('\n') else '')
            continue
        if re.match(r'#if\s+!DEBUG\b', stripped):
            skip_depth = 1
            lines.append('\n' if line.endswith('\n') else '')
            continue
        lines.append(line)
    active = ''.join(lines)
    return [re.search(r'\bfunc\s+(\w+)\s*\(', active[m.end():]).group(1)
            for m in re.finditer(r'@Test\b', active)]


def prepare(root, output, scope, template):
    root, output = root.resolve(), output.resolve()
    if not output.is_relative_to(root / 'build') or output == root / 'build':
        raise ValueError('Projection output must be a private directory below build/')
    rows, expected = [], []
    cleaned, destination_names = set(), {}
    for key, prefix, destination in [
        ('sources', 'Annex/Annex/Companion/Domain', 'Sources/CompanionDomain'),
        ('adapters', 'Annex/Annex/Companion/Adapters', 'Sources/CompanionDomain'),
        ('transport_sources', 'Annex/Annex/Transport', 'Sources/ClubhouseTransport'),
        ('tests', 'Tests/CompanionDomainTests', 'Tests/CompanionDomainTests'),
        ('transport_tests', 'Tests/ClubhouseTransportTests', 'Tests/ClubhouseTransportTests'),
    ]:
        target = output / destination
        if not target.resolve().is_relative_to(output):
            raise ValueError('Generated source directory escapes the private projection')
        target.mkdir(parents=True, exist_ok=True)
        if destination not in cleaned:
            for stale in target.glob('*.swift'):
                stale.unlink()
            cleaned.add(destination)
        names = destination_names.setdefault(destination, set())
        for name in scope.get(key, []):
            path = root / name
            if path.is_symlink() or not path.resolve().is_relative_to(root / prefix) or path.suffix != '.swift':
                raise ValueError(f'Not a regular source in the owned source family: {name}')
            if path.name in names:
                raise ValueError(f'Duplicate destination filename: {path.name}')
            names.add(path.name)
            copied = target / path.name
            shutil.copyfile(path, copied)
            assert path.read_bytes() == copied.read_bytes()
            row = {'path': name, 'copy': str(copied.relative_to(root)), 'sha256': digest(path)}
            if key in ('tests', 'transport_tests'):
                row['declarations'] = declarations(path.read_text())
                expected += row['declarations']
            rows.append(row)
    for name in scope.get('support', []):
        path, copied = root / name, output / name
        if path.is_symlink() or not path.resolve().is_relative_to(root) or not copied.resolve().is_relative_to(output):
            raise ValueError('Support file escapes checkout/projection')
        copied.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, copied)
        rows.append({'path': name, 'copy': str(copied.relative_to(root)), 'sha256': digest(path), 'support': True})
    if not expected:
        raise ValueError('No test declarations selected')
    (output / 'Package.swift').write_text(template)
    selected = {r['path'] for r in rows}
    deferred = []
    for folder in ['Annex/Annex/Transport', 'Annex/Annex/Companion/Domain', 'Annex/Annex/Companion/Adapters',
                   'Tests/ClubhouseTransportTests', 'Tests/CompanionDomainTests']:
        for path in sorted((root / folder).glob('*.swift')):
            relative = str(path.relative_to(root))
            if relative not in selected:
                deferred.append({'path': relative, 'test_declarations': declarations(path.read_text(errors='replace'))
                                 if folder.startswith('Tests/') else [],
                                 'reason': 'Darwin service/trust/image or deferred test dependency; existing full Mac lane retained'})
    return {'selected': rows, 'expected_declarations': expected, 'deferred_files': deferred}


def test_verdict(row, listed, expected, executed):
    # Swift Testing prints bare names at runtime, but discovery lists qualified IDs.
    # Count declarations and independent terminal summaries: two equal bare names
    # require two discovered functions AND two passed summaries, not one reused pass.
    counts = Counter(expected)
    missing = [name for name, count in counts.items()
               if len(re.findall(r'\b' + re.escape(name) + r'\(', listed)) < count]
    runtime_missing = [name for name, count in counts.items()
                       if len(re.findall(r'^✔ Test ' + re.escape(name) + r'\([^\n]*\)(?: with \d+ test cases)? passed(?: after|$)', executed, re.M)) < count]
    summaries = row['test_summaries']
    passed = row['exit_code'] == 0 and bool(summaries) and summaries[-1][2] == 'passed' and int(summaries[-1][0]) > 0
    return {'passed': passed and not missing and not runtime_missing, 'missing_declarations': missing,
            'runtime_missing_declarations': runtime_missing,
            'test_run_passed': passed, 'expected_declarations': len(expected)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', default='build/ci-linux-portable')
    parser.add_argument('--results', default='linux-results')
    args = parser.parse_args()
    output = ROOT / args.output
    results = ROOT / args.results
    results.mkdir(parents=True, exist_ok=True)
    report = {'kind': 'Whole-file portable Store/projector/value targets; Darwin remainder stays on Mac',
              'checkout_sha': checkout_sha(), 'pr_head_sha': os.environ.get('PR_HEAD_SHA'),
              'swift': subprocess.check_output(['swift', '--version'], text=True).strip(), 'commands': []}

    def save():
        (results / 'portable.json').write_text(json.dumps(report, indent=2) + '\n')

    try:
        report['scope_sha256'] = digest(SCRIPT / 'scope.json')
        report.update(prepare(ROOT, output, json.loads((SCRIPT / 'scope.json').read_text()),
                              (SCRIPT / 'Package.swift.template').read_text()))
        save()
        jobs = os.environ.get('GO_SWIFT_PACKAGE_JOBS', '4')
        commands = [
            ('build-cold', ['swift', 'build', '--build-tests', '-j', jobs, '--package-path', str(output)]),
            ('discovery', ['swift', 'test', '--package-path', str(output), 'list', '--skip-build']),
            ('tests', ['swift', 'test', '--package-path', str(output), '--skip-build']),
        ]
        for name, command in commands:
            row = run(command, results / (name + '.log'))
            row['name'] = name
            report['commands'].append(row)
            save()
            if row['exit_code']:
                raise RuntimeError(f'{name} failed; see retained full log')
        listed = (results / 'discovery.log').read_text()
        row = next(r for r in report['commands'] if r['name'] == 'tests')
        report['verdict'] = test_verdict(row, listed, report['expected_declarations'], (results / 'tests.log').read_text())
        for file in report['selected']:
            if digest(ROOT / file['path']) != file['sha256'] or digest(ROOT / file['copy']) != file['sha256']:
                raise RuntimeError(f'Source/test copy changed during execution: {file["path"]}')
        if not report['verdict']['passed']:
            raise RuntimeError('Missing test discovery or nonpassing/empty test result')
    except Exception as error:
        report['error'] = str(error)
        report['verdict'] = {**report.get('verdict', {}), 'passed': False}
    save()
    summary = ['## Portable Swift packages', '',
               '**This is not the root package or Darwin acceptance.** Pinned TLS, Keychain, CryptoKit and image services remain in the full Mac package.',
               'All Mac package tests and their native coverage ratchet remain unchanged.', '',
               f"Verdict: {report['verdict']['passed']}; selected {len(report.get('selected', []))} whole files; "
               f"discovered declarations expected: {len(report.get('expected_declarations', []))}.", '',
               '| Command | Exit | Seconds | Tests executed |', '| --- | ---: | ---: | ---: |']
    summary += [f"| {r['name']} | {r['exit_code']} | {r['seconds']} | {r['tests_executed']} |" for r in report['commands']]
    summary += ['', 'All omitted files and static test declarations are listed in portable.json; they are deferred to the unchanged Mac lane, not passing/skipped Linux cases.']
    if report.get('error'):
        summary += ['', '**Error:** ' + report['error']]
    text = '\n'.join(summary) + '\n'
    (results / 'summary.md').write_text(text)
    if os.environ.get('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as stream:
            stream.write(text)
    print(text)
    return 0 if report['verdict']['passed'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
