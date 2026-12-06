#!/usr/bin/env python3
"""Verify identical Linux coverage before omitting whole portable tests on Mac."""
import argparse
import hashlib
import json
from pathlib import Path
import sys

from probe import checkout_sha

ROOT = Path(__file__).resolve().parents[3]


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def validate(root, directory, sha):
    report = json.loads((directory / 'portable.json').read_text())
    scope_path = root / 'scripts/ci/linux/scope.json'
    scope = json.loads(scope_path.read_text())
    expected = set().union(*(set(scope.get(key, [])) for key in ['sources', 'adapters', 'transport_sources', 'tests', 'support']))
    if not report.get('verdict', {}).get('passed') or report.get('checkout_sha') != sha:
        raise ValueError('Linux test verdict or exact checkout does not match')
    if report.get('scope_sha256') != digest(scope_path):
        raise ValueError('Linux scope does not match')
    destinations = {'sources': 'Sources/CompanionDomain', 'adapters': 'Sources/CompanionDomain',
                    'transport_sources': 'Sources/ClubhouseTransport', 'tests': 'Tests/CompanionDomainTests'}
    copies = {path: 'build/ci-linux-portable/' + destination + '/' + Path(path).name
              for key, destination in destinations.items() for path in scope.get(key, [])}
    copies.update({path: 'build/ci-linux-portable/' + path for path in scope.get('support', [])})
    selected = report.get('selected', [])
    if {row['path'] for row in selected} != expected or len(selected) != len(expected):
        raise ValueError('Linux file inventory does not match')
    for row in selected:
        path = root / row['path']
        if row.get('copy') != copies[row['path']]:
            raise ValueError('Linux copy destination does not match: ' + row['path'])
        if path.is_symlink() or not path.resolve().is_relative_to(root.resolve()) or digest(path) != row['sha256']:
            raise ValueError('Linux source/test bytes do not match: ' + row['path'])
    return report


def lcov(text):
    files, name, lines = {}, None, {}
    for line in text.splitlines():
        if line.startswith('SF:'):
            name, lines = line[3:], {}
        elif line.startswith('DA:'):
            if name is None:
                raise ValueError('LCOV count without file')
            number, count, *_ = line[3:].split(',')
            lines[int(number)] = int(count) > 0
        elif line == 'end_of_record':
            if name is not None:
                target = files.setdefault(name, {})
                for number, covered in lines.items():
                    target[number] = target.get(number, False) or covered
            name, lines = None, {}
    return files


def merge(root, report, native, linux, summary):
    native = {str(Path(name).resolve()): lines for name, lines in native.items()}
    originals = {row['copy']: row['path'] for row in report['selected']
                 if row['path'].startswith('Annex/Annex/') and row['path'].endswith('.swift')}
    imported = {}
    for filename, lines in linux.items():
        matches = [original for copied, original in originals.items() if filename.endswith('/' + copied)]
        if matches:
            if len(matches) != 1:
                raise ValueError('Ambiguous Linux source path')
            imported[str((root / matches[0]).resolve())] = lines
    combined = []
    indexed = {str(Path(file['filename']).resolve()): file for file in summary['data'][0]['files']}
    for name, linux_lines in imported.items():
        if not linux_lines:
            continue  # A platform-guarded file supplies no Linux coverage.
        if name not in indexed or name not in native:
            raise ValueError('Portable source absent from native coverage: ' + name)
        file = indexed[name]
        mac_lines = native[name]
        counts = file['summary']['lines']
        if counts['count'] != len(mac_lines) or counts['covered'] != sum(mac_lines.values()):
            raise ValueError('Native LCOV and native JSON disagree: ' + name)
        counts['covered'] = sum(covered or linux_lines.get(number, False) for number, covered in mac_lines.items())
        counts['percent'] = 100 * counts['covered'] / counts['count'] if counts['count'] else 100
        combined.append(str(Path(name).relative_to(root.resolve())))
    if not combined:
        raise ValueError('No identical portable source coverage imported')
    summary['line_coverage_union'] = {'platforms': ['macOS', 'Linux'], 'files': combined,
                                      'other_metrics': 'native only; only line coverage is unioned'}
    return summary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=['validate', 'merge'])
    parser.add_argument('linux', type=Path)
    parser.add_argument('--native-lcov', type=Path)
    parser.add_argument('--summary', type=Path)
    args = parser.parse_args()
    report = validate(ROOT, args.linux, checkout_sha())
    if args.mode == 'merge':
        result = merge(ROOT, report, lcov(args.native_lcov.read_text()),
                       lcov((args.linux / 'coverage.lcov').read_text()), json.loads(args.summary.read_text()))
        args.summary.write_text(json.dumps(result) + '\n')
        print('Union line coverage from', len(result['line_coverage_union']['files']), 'identical Linux source files')
    else:
        print('Linux exact-head whole-file tests verified; Mac may exclude only scope.json tests')


if __name__ == '__main__':
    main()
