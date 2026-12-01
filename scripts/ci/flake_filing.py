#!/usr/bin/env python3
"""Shared, read/write GitHub test-issue filing API; dry-run by default.

Call file_test_issue(api, test_id=..., bundle=..., run_id=..., job_id=...,
failure_excerpt=..., classification='flaky'|'hard-red'|'slow-flaky'|'recovered/pending',
consecutive_green=0, quarantined=False, protected=False, dry_run=True).
No test selection or quarantine changes are performed by this module.
"""
import argparse
import hashlib
import json
import os
import re
from pathlib import Path
import subprocess


FILING_CONCURRENCY_GROUP = "ci-flake-filing"


def swift_testing_selector(test_target, function_name, *, suite=None, source_file=None):
    """Canonical Swift Testing target/Suite/function; collapse parameterized cases.

    Supply the SwiftPM test target, suite type (if any), raw function identifier,
    and source file for free functions. Suite-less functions never use a generic
    XML suite: their source file stem supplies the stable identity.
    """
    function = function_name.split('(', 1)[0].split('[', 1)[0].strip().strip('`')
    if not re.fullmatch(r'[^\W\d]\w*', function):
        raise ValueError('Expected a Swift function name, optionally with parameters')
    if suite:
        suite = suite.removeprefix(test_target + '.')
    elif source_file:
        suite = Path(str(source_file).replace('\\', '/')).stem
    else:
        raise ValueError('Free Swift Testing functions require their source file')
    selector = test_target + '/' + suite + '/' + function
    issue_key(test_target, suite + '/' + function)  # reuse the public selector shape check
    return selector


def safe_issue_text(text):
    """Normalize untrusted test excerpts before writing managed issue content."""
    text = re.sub(r'(?:\x1b\]|\x9d)[^\r\n]*?(?:\x07|\x1b\\|\x9c|(?=\r?$))', '', text, flags=re.MULTILINE)
    text = re.sub(r'(?:\x1b\[|\x9b)[0-?]*[ -/]*[@-~]', '', text)
    text = re.sub(r'\x1b[ -/]*[0-~]', '', text)
    return re.sub(r'[\x00-\x08\x0b-\x1f\x7f-\x9f]', '', text)


def issue_key(bundle, test_id):
    selector = bundle + '/' + test_id
    if any(ord(c) < 32 or 127 <= ord(c) <= 159 for c in selector):
        raise ValueError('Control characters are not valid in test selectors')
    if len(selector.split('/')) != 3 or any(not p for p in selector.split('/')):
        raise ValueError('Expected bundle and Class/method test_id')
    return '<!-- ci-flake:' + hashlib.sha256(selector.encode()).hexdigest() + ' -->'


class GitHub:
    def __init__(self, repo):
        self.repo = repo

    def request(self, path, method='GET', body=None):
        args = ['gh', 'api', 'repos/' + self.repo + path, '--method', method]
        if body is not None:
            args += ['--input', '-']
        result = subprocess.run(args, input=json.dumps(body) if body is not None else None,
                                text=True, capture_output=True, check=True)
        return json.loads(result.stdout) if result.stdout else None

    def all(self, path):
        rows, page = [], 1
        while True:
            batch = self.request(path + ('&' if '?' in path else '?') + f'per_page=100&page={page}')
            rows.extend(batch)
            if len(batch) < 100:
                return rows
            page += 1


def file_test_issue(api, *, test_id, bundle, run_id, job_id=None, failure_excerpt='',
                    classification='flaky', consecutive_green=0, quarantined=False,
                    protected=False, dry_run=True, evidence=None):
    """Upsert one issue per bundle/Class/method; close after 3 supplied green runs.

    The caller owns counting consecutive complete green executions. Quarantined
    issues remain open until quarantine removal lands (20 passes are required by
    the quarantine policy). Dry-run performs reads but no writes and returns the
    intended action/body. `api` needs repo, all(path), request(path, method, body).
    Return {action, issue, key, body}. Issue is the API issue object, or None when
    a dry-run would create it. Existing human text outside our marker is kept.
    """
    if classification not in ('flaky', 'hard-red', 'slow-flaky', 'recovered/pending'):
        raise ValueError('Unsupported test classification: ' + classification)
    if consecutive_green < 0:
        raise ValueError('consecutive_green must be nonnegative')
    key = issue_key(bundle, test_id)
    issue = next((i for i in api.all('/issues?state=all') if 'pull_request' not in i and key in (i.get('body') or '')), None)
    if consecutive_green >= 3 and not quarantined:
        action = 'close' if issue and issue['state'] == 'open' else 'none'
        if action == 'close' and not dry_run:
            issue = api.request(f"/issues/{issue['number']}", 'PATCH', {'state': 'closed', 'state_reason': 'completed'})
        return {'action': action, 'issue': issue, 'key': key, 'body': None}
    if consecutive_green:
        return {'action': 'none', 'issue': issue, 'key': key, 'body': None}
    selector = bundle + '/' + test_id
    link = f'https://github.com/{api.repo}/actions/runs/{run_id}'
    if job_id is not None:
        link += f'/job/{job_id}'
    block = '\n'.join([key, f'Test: `{selector}`', '', f'Classification: **{classification}**.',
        '**Protected proof: keep gating; priority fix.**' if protected else 'Test issue tracked by CI.',
        f'[Observed run/job]({link})', '', 'Failure excerpt:', '```text',
        (failure_excerpt or 'No excerpt retained; see run logs.')[:8000].replace('```', "'''"), '```',
        '', evidence or '', '<!-- /ci-flake -->'])
    block = safe_issue_text(block)
    body = block
    if issue:
        old = issue.get('body') or ''
        start = old.index(key)
        end = old.find('<!-- /ci-flake -->', start)
        # Never discard human text if a historical block lacks an end marker.
        body = old[:start] + block + (old[end+len('<!-- /ci-flake -->'):] if end >= 0 else '\n\n' + old[start+len(key):])
    action = 'update' if issue else 'open'
    title = ('[protected] ' if protected else '') + f'CI {classification}: {selector}'
    if not dry_run:
        labels = ['bug', 'help wanted']
        if issue:
            labels = sorted(set(labels + [label['name'] for label in issue.get('labels', [])]))
            patch = {'body': body, 'state': 'open', 'labels': labels}
            managed = {(prefix + f'CI {kind}: {selector}')[:256] for prefix in ('', '[protected] ')
                       for kind in ('flaky', 'hard-red', 'slow-flaky', 'recovered/pending')}
            if issue.get('title') in managed:
                patch['title'] = title[:256]
            issue = api.request(f"/issues/{issue['number']}", 'PATCH', patch)
        else:
            issue = api.request('/issues', 'POST', {'title': title[:256], 'body': body, 'labels': labels})
    return {'action': action, 'issue': issue, 'key': key, 'body': body}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--input', type=Path, required=True, help='JSON object with file_test_issue keyword arguments')
    parser.add_argument('--repo', default=os.environ.get('GITHUB_REPOSITORY', 'Agent-Clubhouse/Clubhouse-Go'))
    parser.add_argument('--apply', action='store_true', help='Write issues; default is read-only dry-run')
    args = parser.parse_args()
    payload = json.loads(args.input.read_text())
    payload.pop('dry_run', None)
    print(json.dumps(file_test_issue(GitHub(args.repo), **payload, dry_run=not args.apply), indent=2))


if __name__ == '__main__':
    main()
