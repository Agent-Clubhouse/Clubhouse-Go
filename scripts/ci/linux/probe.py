#!/usr/bin/env python3
"""Collect honest Linux compatibility evidence without changing the product package."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import time


def checkout_sha():
    # Container ownership can differ from checkout's user. GitHub already supplies
    # the exact merge/tree SHA; a local fallback trusts only this command's cwd.
    if os.environ.get('GITHUB_SHA'):
        return os.environ['GITHUB_SHA']
    return subprocess.check_output(['git', '-c', f'safe.directory={Path.cwd()}',
                                    'rev-parse', 'HEAD'], text=True).strip()


def run(command, log):
    started = time.monotonic()
    with log.open('w') as output:
        result = subprocess.run(command, stdout=output, stderr=subprocess.STDOUT)
    text = log.read_text(errors='replace')
    errors = sorted(set(re.findall(r'^([^\n]*?\.swift:\d+:\d+: error: [^\n]+)', text, re.M)))
    summaries = re.findall(r'Test run with (\d+) tests in (\d+) suites (passed|failed)[^\n]*', text)
    return {'command': command, 'exit_code': result.returncode,
            'seconds': round(time.monotonic() - started, 3), 'log': str(log),
            'compiler_errors': errors, 'test_summaries': summaries,
            'tests_executed': int(summaries[-1][0]) if summaries else 0}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', default='linux-results')
    args = parser.parse_args()
    output = Path(args.output)
    output.mkdir(parents=True, exist_ok=True)
    report = {'kind': 'compatibility probe, not a product pass',
              'platform': subprocess.check_output(['uname', '-a'], text=True).strip(),
              'swift': subprocess.check_output(['swift', '--version'], text=True).strip(),
              'sha': checkout_sha(),
              'pr_head_sha': os.environ.get('PR_HEAD_SHA'),
              'results': []}
    commands = [
        ('root-build-cold', ['swift', 'build', '--build-tests', '-j', '4']),
        ('root-build-warm', ['swift', 'build', '--build-tests', '-j', '4']),
        ('root-tests', ['swift', 'test', '-j', '4']),
        ('framebriar-build', ['swift', 'build', '--build-tests', '-j', '4', '--package-path', 'Vendor/Framebriar']),
        ('framebriar-tests', ['swift', 'test', '-j', '4', '--package-path', 'Vendor/Framebriar']),
    ]
    for name, command in commands:
        row = run(command, output / (name + '.log'))
        row['name'] = name
        report['results'].append(row)
        (output / 'probe.json').write_text(json.dumps(report, indent=2) + '\n')
        print(f"{name}: exit={row['exit_code']} seconds={row['seconds']} executed={row['tests_executed']}", flush=True)
    lines = ['## Swift Linux compatibility probe (advisory)', '',
             'A compiler failure is not a test pass. Full Mac coverage is unchanged.', '',
             '| Command | Exit | Seconds | Tests executed |', '| --- | ---: | ---: | ---: |']
    lines += [f"| {r['name']} | {r['exit_code']} | {r['seconds']} | {r['tests_executed']} |" for r in report['results']]
    for row in report['results']:
        if row['compiler_errors']:
            lines += ['', '### ' + row['name'], '', '```text', *row['compiler_errors'][:40], '```']
    summary = '\n'.join(lines) + '\n'
    (output / 'summary.md').write_text(summary)
    if os.environ.get('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as stream:
            stream.write(summary)
    return int(any(r['exit_code'] for r in report['results']))


if __name__ == '__main__':
    raise SystemExit(main())
