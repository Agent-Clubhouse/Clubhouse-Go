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
import xml.etree.ElementTree as ET

from probe import checkout_sha, run

SCRIPT = Path(__file__).resolve().parent
ROOT = SCRIPT.parents[2]


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def declarations(text):
    # Ignore examples/comments, preserving positions of real annotations.
    code = re.sub(r'"""[\s\S]*?"""|"(?:\\.|[^"\\\n])*"|//[^\n]*|/\*[\s\S]*?\*/',
                  lambda m: re.sub(r'[^\n]', ' ', m.group(0)), text)
    return [re.search(r'\bfunc\s+(\w+)\s*\(', code[m.end():]).group(1)
            for m in re.finditer(r'@Test\b', code)]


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


def xunit_candidates(results):
    # SwiftPM writes `<stem>-swift-testing.xml` for Swift Testing alongside `<stem>.xml` for XCTest.
    return [results / 'xunit-swift-testing.xml', results / 'xunit.xml']


def _local_tag(tag):
    return tag.rsplit('}', 1)[-1].lower()


def parse_discovery(listed):
    """Extract canonical dotted qualified test IDs (matching xUnit `classname.name`) from `swift test list`."""
    discovered = []
    seen = set()
    for line in listed.splitlines():
        entry = line.strip()
        if not re.match(r'^[\w.]+(?:/[\w.]+)*\([^\n]*\)$', entry):
            continue
        qualified = entry.replace('/', '.')
        if qualified not in seen:
            seen.add(qualified)
            discovered.append(qualified)
    return discovered


def _bare_name(qualified):
    match = re.search(r'(?:^|\.)(\w+)\s*\(', qualified)
    return match.group(1) if match else None


def parse_xunit(documents):
    """Parse structured xUnit XML documents written by Swift Testing / SwiftPM."""
    result = {
        'valid': False,
        'suite_count': 0,
        'suite_tests': 0,
        'suite_failures': 0,
        'suite_errors': 0,
        'suite_skipped': 0,
        'passed_cases': [],
        'passed_names': [],
        'failed_cases': [],
        'skipped_cases': [],
        'duplicate_cases': [],
        'unparsed_cases': [],
    }
    if not documents:
        result['error'] = 'No structured xUnit XML file produced'
        return result

    seen_cases = set()
    for doc in documents:
        if not doc or not doc.strip():
            result['error'] = 'Empty xUnit XML file'
            return result
        try:
            root = ET.fromstring(doc)
        except ET.ParseError as exc:
            result['error'] = f'Malformed xUnit XML: {exc}'
            return result

        root_tag = _local_tag(root.tag)
        if root_tag == 'testsuites':
            suites = [child for child in root if _local_tag(child.tag) == 'testsuite']
        elif root_tag == 'testsuite':
            suites = [root]
        else:
            result['error'] = f'Unexpected xUnit root element: {root.tag}'
            return result

        for suite in suites:
            try:
                tests = int(suite.attrib['tests'])
                failures = int(suite.attrib['failures'])
                errors = int(suite.attrib['errors'])
                skipped = int(suite.attrib.get('skipped', '0'))
            except (KeyError, ValueError) as exc:
                result['error'] = f'Missing or invalid testsuite counts: {exc}'
                return result
            result['suite_count'] += 1
            result['suite_tests'] += tests
            result['suite_failures'] += failures
            result['suite_errors'] += errors
            result['suite_skipped'] += skipped

            for case in suite:
                if _local_tag(case.tag) != 'testcase':
                    continue
                raw_name = case.attrib.get('name', '')
                classname = case.attrib.get('classname', '')
                qualified = f'{classname}.{raw_name}' if classname else raw_name
                match = re.match(r'^(\w+)\s*\(', raw_name)
                if not match:
                    result['unparsed_cases'].append(qualified)
                    continue
                if qualified in seen_cases:
                    result['duplicate_cases'].append(qualified)
                    continue
                seen_cases.add(qualified)
                child_tags = {_local_tag(child.tag) for child in case}
                if 'failure' in child_tags or 'error' in child_tags:
                    result['failed_cases'].append(qualified)
                elif 'skipped' in child_tags:
                    result['skipped_cases'].append(qualified)
                else:
                    result['passed_cases'].append(qualified)
                    result['passed_names'].append(match.group(1))

    executed_cases = len(result['passed_cases']) + len(result['failed_cases'])
    if result['suite_count'] == 0:
        result['error'] = 'xUnit XML contained no testsuite elements'
        return result
    if result['unparsed_cases']:
        result['error'] = f"Unparseable xUnit testcase names: {', '.join(result['unparsed_cases'][:5])}"
        return result
    if result['duplicate_cases']:
        result['error'] = f"Duplicate xUnit testcase records: {', '.join(result['duplicate_cases'][:5])}"
        return result
    if result['suite_skipped'] == 0 and not result['skipped_cases'] and result['suite_tests'] != executed_cases:
        result['error'] = f"xUnit testsuite tests count ({result['suite_tests']}) != testcase elements ({executed_cases})"
        return result
    result['valid'] = True
    return result


def test_verdict(row, listed, expected, xunit_documents):
    # Base runtime completion on Swift Testing's structured xUnit XML instead of scraping console text,
    # which can drop lines under concurrent output on Linux. Match every discovered qualified ID
    # (`classname.name`) to a distinct passing testcase record so duplicate records or another suite's
    # same-named test can never stand in for a missing test.
    counts = Counter(expected)
    discovered = parse_discovery(listed)
    discovered_counts = Counter(name for q in discovered if (name := _bare_name(q)))
    missing = [name for name, count in counts.items() if discovered_counts[name] < count]
    xunit = parse_xunit(xunit_documents)
    passed_qualified = set(xunit['passed_cases'])
    passed_counts = Counter(xunit['passed_names'])
    runtime_missing_qualified = [q for q in discovered if q not in passed_qualified]
    runtime_missing = [name for name, count in counts.items() if passed_counts[name] < count]
    passed = (
        row['exit_code'] == 0
        and xunit['valid']
        and xunit['suite_tests'] > 0
        and xunit['suite_failures'] == 0
        and xunit['suite_errors'] == 0
        and xunit['suite_skipped'] == 0
        and not xunit['failed_cases']
        and not xunit['skipped_cases']
        and not xunit['duplicate_cases']
        and len(xunit['passed_cases']) >= len(expected)
    )
    verdict = {
        'passed': passed and not missing and not runtime_missing and not runtime_missing_qualified,
        'missing_declarations': missing,
        'runtime_missing_declarations': runtime_missing,
        'runtime_missing_qualified': runtime_missing_qualified,
        'test_run_passed': passed,
        'expected_declarations': len(expected),
        'discovered_declarations': len(discovered),
        'xunit_valid': xunit['valid'],
        'xunit_tests': xunit['suite_tests'],
        'xunit_passed': len(xunit['passed_cases']),
        'xunit_failed': len(xunit['failed_cases']),
        'xunit_skipped': len(xunit['skipped_cases']),
        'xunit_errors': xunit['suite_errors'],
    }
    if xunit.get('error'):
        verdict['xunit_error'] = xunit['error']
    return verdict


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
        for stale in xunit_candidates(results):
            if stale.exists():
                stale.unlink()
        jobs = os.environ.get('GO_SWIFT_PACKAGE_JOBS', '4')
        xunit_target = results / 'xunit.xml'
        commands = [
            ('build-cold', ['swift', 'build', '--build-tests', '-j', jobs, '--package-path', str(output)]),
            ('discovery', ['swift', 'test', '--package-path', str(output), 'list', '--skip-build']),
            ('tests', ['swift', 'test', '--package-path', str(output), '--skip-build',
                       '--xunit-output', str(xunit_target)]),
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
        xunit_files = [path for path in xunit_candidates(results) if path.exists()]
        report['xunit_files'] = [path.name for path in xunit_files]
        xunit_documents = [path.read_text(errors='replace') for path in xunit_files]
        report['verdict'] = test_verdict(row, listed, report['expected_declarations'], xunit_documents)
        if report['verdict']['xunit_valid'] and row['tests_executed'] == 0:
            row['tests_executed'] = report['verdict']['xunit_tests']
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
