#!/usr/bin/env python3
"""Detect test noise and reconcile selector-keyed issues and quarantine PRs.

Public API: classify(observations, default_branch='main'),
plan(observations, registry, today, default_branch='main'),
reconcile(observations, registry, api, today, default_branch='main').
See flake_filing.md for the observation schema and conservative evidence rules.
"""
import argparse
import base64
import collections
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import subprocess

from quarantine import protected, validate
from flake_filing import GitHub as IssueGitHub, file_test_issue


def classify(observations, default_branch='main'):
    recent = sorted((o for o in observations if o['branch'] == default_branch), key=lambda o: (o['created_at'], o['run_id'], o.get('run_attempt', 1)))[-20:]
    rows = [o for o in recent if o.get('complete') and o.get('outcomes')]
    green_streak = 0
    executions = collections.OrderedDict()
    for row in recent:
        executions.setdefault(row['run_id'], []).append(row)
    for group in reversed(list(executions.values())):
        if any(not row.get('complete') or not row.get('outcomes') or
               any(x != 'passed' for x in row['outcomes']) for row in group):
            break
        green_streak += 1
    recovered = sum('failed' in o['outcomes'] and o['outcomes'][-1] == 'passed' for o in rows)
    by_commit = collections.defaultdict(list)
    for o in rows:
        by_commit[(o['head_sha'], o.get('lane'))].append(o)
    rerun = any(o.get('workflow_rerun_recovered', False) for o in rows) or any(any('failed' in o['outcomes'] for o in group[:i]) and o['outcomes'][-1] == 'passed'
                for group in by_commit.values() for i, o in enumerate(group))
    broken = (len(recent) >= 3 and len({o['run_id'] for o in recent[-3:]}) == 3 and
              all(o.get('complete') and o.get('outcomes') and all(x == 'failed' for x in o['outcomes']) for o in recent[-3:]))
    slow = sum(o.get('test_timed_out', False) for o in rows) >= 2
    kind = 'flaky' if recovered >= 2 or rerun else 'slow-flaky' if slow else 'broken' if broken else None
    # Broken tests require explicit bisect evidence; absence of #664 is not proof.
    eligible = kind in ('flaky', 'slow-flaky') or (kind == 'broken' and rows[-1].get('bisect_no_revert') is True)
    return {'kind': kind, 'eligible': eligible, 'executions': len(rows), 'recoveries': recovered,
            'same_commit_recovery': rerun, 'green_streak': green_streak, 'passes20': green_streak >= 20,
            'last_green_commit': next((o['head_sha'] for o in reversed(rows) if o['outcomes'][-1] == 'passed'), None),
            'observations': rows}


def plan(observations, registry, today, default_branch='main'):
    validate(registry)
    grouped = collections.defaultdict(list)
    for o in observations:
        protected(o['selector'])  # validate exact selector shape, even for unlisted tests
        grouped[o['selector']].append(o)
    existing = {e['selector']: e for e in registry['tests']}
    actions = []
    for selector in sorted(set(grouped) | set(existing)):
        signal = classify(grouped[selector], default_branch)
        entry = existing.get(selector)
        pr_only = False
        authoritative_main = any(o['branch'] == default_branch and o.get('complete') and o.get('outcomes')
                                 for o in grouped[selector])
        if not signal['kind'] and not entry and not authoritative_main:
            for branch in sorted({o['branch'] for o in grouped[selector] if o['branch'] != default_branch}):
                pr_signal = classify(grouped[selector], branch)
                if pr_signal['kind'] and pr_signal['kind'] != 'broken':
                    signal = pr_signal
                    pr_only = True
                    break
        action = None
        if not entry and signal['green_streak'] >= 3:
            action = 'resolve'
        elif not entry and signal['green_streak'] in (1, 2) and authoritative_main:
            action = 'pending'
        elif entry and signal['passes20']:
            action = 'remove'
        elif signal['kind']:
            action = 'report-protected' if protected(selector) else 'add' if signal['eligible'] and not entry and not pr_only else 'report'
        if entry and (today - dt.date.fromisoformat(entry['date'])).days >= 14 and not signal['passes20']:
            action = 'reflag'
        if action:
            actions.append({'selector': selector, 'action': action, 'signal': signal, 'entry': entry})
    return actions


def marker(selector):
    from flake_filing import issue_key
    bundle, test_id = selector.split('/', 1)
    return issue_key(bundle, test_id)


def issue_body(action):
    signal = action['signal']
    lines = [marker(action['selector']), f"Test: `{action['selector']}`", '',
             f"Classification: **{signal['kind']}**; last {signal['executions']} complete executions in the observed branch; "
             f"{signal['recoveries']} failed-first/pass-on-retry executions.",
             f"Last observed passing commit: `{signal['last_green_commit']}`.",
             'Protected tests remain gating.' if protected(action['selector']) else
             'Quarantine changes are proposed separately; tests remain selected and execute.',
             'Age flag: still quarantined at least 14 days.' if action['action'] == 'reflag' else '', '',
             '| Run | Commit | Outcomes |', '| --- | --- | --- |']
    for o in signal['observations']:
        lines.append(f"| [run {o['run_id']}]({o['url']}) | `{o['head_sha']}` | {', '.join(o['outcomes'])} |")
    output = next((o.get('failing_output') for o in reversed(signal['observations']) if o.get('failing_output')), None)
    lines += ['', 'Failing output:', '```text', (output or 'No detailed failing output retained; see linked run logs.')[:8000].replace('```', "'''"), '```',
              '<!-- /ci-flake -->']
    return '\n'.join(lines)


class GitHub(IssueGitHub):
    def find_issue(self, selector):
        tag = marker(selector)
        if not hasattr(self, '_resolution_issues'):
            self._resolution_issues = self.all('/issues?state=all')
        return next((i for i in self._resolution_issues if tag in (i.get('body') or '') and 'pull_request' not in i), None)

    def ensure_issue(self, action):
        rows = action['signal']['observations']
        last = rows[-1] if rows else {}
        selector = action['selector']
        bundle, test_id = selector.split('/', 1)
        result = file_test_issue(self, test_id=test_id, bundle=bundle,
            run_id=last.get('run_id', 0), job_id=last.get('job_id'),
            failure_excerpt=last.get('failing_output') or '',
            classification='hard-red' if action['signal']['kind'] == 'broken' else action['signal']['kind'] or 'flaky',
            protected=protected(selector), quarantined=bool(action.get('entry')),
            evidence=issue_body(action).replace(marker(selector), '').replace('<!-- /ci-flake -->', ''),
            dry_run=False)
        return result['issue']

    def pending_issue(self, action):
        issue = self.find_issue(action['selector'])
        if not issue or issue['state'] != 'open':
            return None
        # Never create a new issue for a healthy test or overwrite an unrelated classification.
        body = issue.get('body') or ''
        if 'Classification: **hard-red**' not in body and 'Classification: **recovered/pending**' not in body:
            return None
        bundle, test_id = action['selector'].split('/', 1)
        last = action['signal']['observations'][-1]
        return file_test_issue(self, test_id=test_id, bundle=bundle, run_id=last['run_id'],
            classification='recovered/pending', protected=protected(action['selector']),
            evidence=f"{action['signal']['green_streak']} consecutive complete first-pass main runs; waiting for 3 before closing.",
            dry_run=False)['issue']

    def close_issue(self, number):
        return self.request(f'/issues/{number}', 'PATCH', {'state': 'closed', 'state_reason': 'completed'})

    def issue_open(self, number):
        return self.request(f'/issues/{number}')['state'] == 'open'

    def quarantine_pr(self, registry, default_branch):
        content = json.dumps(registry, indent=2) + '\n'
        digest = hashlib.sha256(content.encode()).hexdigest()[:16]
        branch = 'automation/quarantine-' + digest
        existing = self.all('/pulls?state=open&head=' + self.repo.split('/')[0] + ':' + branch)
        if existing:
            return existing[0]
        head = self.request('/git/ref/heads/' + default_branch)['object']['sha']
        try:
            self.request('/git/refs', 'POST', {'ref': 'refs/heads/' + branch, 'sha': head})
        except subprocess.CalledProcessError:
            # A prior run may have created the branch then failed before opening its PR.
            self.request('/git/ref/heads/' + branch)
        path = '/contents/scripts/ci/quarantine.json'
        original = self.request(path + '?ref=' + branch)
        if base64.b64decode(original['content']).decode() != content:
            self.request(path, 'PUT', {'message': 'Update test quarantine from observed CI evidence',
                     'content': base64.b64encode(content.encode()).decode(), 'sha': original['sha'], 'branch': branch})
        return self.request('/pulls', 'POST', {'title': 'CI: update test quarantine from observed results',
            'head': branch, 'base': default_branch, 'body': 'Refs #659\n\nAutomated evidence is in each linked test issue. Protected selectors are rejected. Tests remain selected and run. Removal requires 20 consecutive complete passing main observations.\n\nNo automatic merge is requested.'})


def reconcile(observations, registry, api, today, default_branch='main'):
    """Write idempotent selector-keyed issues and propose a registry PR; never merge."""
    validate(registry, api.issue_open)
    actions = plan(observations, registry, today, default_branch)
    entries = {e['selector']: dict(e) for e in registry['tests']}
    for action in actions:
        if action['action'] == 'resolve':
            issue = api.find_issue(action['selector'])
            if issue and issue['state'] == 'open':
                api.close_issue(issue['number'])
            continue
        if action['action'] == 'pending':
            api.pending_issue(action)
            continue
        issue = api.ensure_issue(action)
        selector = action['selector']
        if action['action'] == 'add':
            entries[selector] = {'selector': selector, 'issue': issue['number'], 'date': today.isoformat(),
                                 'reason': action['signal']['kind']}
        elif action['action'] == 'remove':
            del entries[selector]
            # Close only after removal lands: closing before the PR merges invalidates
            # the registry's open-issue invariant. A later reconciliation handles it.
    proposed = {'schema_version': 1, 'tests': sorted(entries.values(), key=lambda e: e['selector'])}
    validate(proposed, api.issue_open)
    pr = api.quarantine_pr(proposed, default_branch) if proposed != registry else None
    return {'actions': actions, 'quarantine_pr': pr}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--observations', type=Path)
    parser.add_argument('--validate-registry', action='store_true', help='Read-only check that every quarantine issue is open')
    parser.add_argument('--registry', type=Path, default=Path(__file__).with_name('quarantine.json'))
    parser.add_argument('--repo', default=os.environ.get('GITHUB_REPOSITORY', 'Agent-Clubhouse/Clubhouse-Go'))
    parser.add_argument('--default-branch', default='main')
    parser.add_argument('--apply', action='store_true')
    parser.add_argument('--output', type=Path, default=Path('flake-actions.json'))
    args = parser.parse_args()
    registry = json.loads(args.registry.read_text())
    if args.validate_registry:
        validate(registry, GitHub(args.repo).issue_open)
        print(f"Validated {len(registry['tests'])} quarantine issue links")
        return
    if args.observations is None:
        parser.error('--observations is required unless --validate-registry is used')
    observations = json.loads(args.observations.read_text())['observations']
    today = dt.datetime.now(dt.timezone.utc).date()
    result = reconcile(observations, registry, GitHub(args.repo), today, args.default_branch) if args.apply else {
        'actions': plan(observations, registry, today, args.default_branch)}
    args.output.write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
