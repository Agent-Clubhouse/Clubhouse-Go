#!/usr/bin/env python3
"""Adapt #654's raw API/log measurement records to flake_filing observations v1."""
import argparse
import collections
import datetime as dt
import json
import subprocess
import tempfile
from pathlib import Path


def from_health(data):
    runs = {r['id']: r for r in data['runs']}
    jobs = {j['id']: j for j in data['jobs']}
    missing = {r['run'] for r in data['missing_logs']}
    missing.update(r['run'] for r in data.get('swift_testing', []) if r.get('gaps'))
    groups = collections.defaultdict(list)
    for a in data['attempts']:
        groups[(a['run'], a['bundle'] + '/' + a['test'], jobs[a['job']].get('name', 'unknown'))].append(a)
    observations = []
    for (run_id, selector, lane), attempts in groups.items():
        run = runs[run_id]
        attempts.sort(key=lambda a: (jobs[a['job']].get('run_attempt', 1), jobs[a['job']]['started_at']))
        attempts = [a for a in attempts if a['outcome'] != 'skipped']
        if not attempts:
            continue
        observations.append({'selector': selector, 'lane': lane, 'run_id': run_id, 'run_attempt': run.get('run_attempt', 1),
            'job_id': attempts[-1]['job'], 'head_sha': run['head_sha'], 'branch': ('pull_request/' if run['event'] == 'pull_request' else '') + run['head_branch'], 'event': run['event'],
            'created_at': run['created_at'], 'outcomes': [a['outcome'] for a in attempts],
            'workflow_rerun_recovered': any(a['outcome'] == 'passed' and any(
                b['outcome'] == 'failed' and jobs[b['job']].get('run_attempt', 1) < jobs[a['job']].get('run_attempt', 1)
                for b in attempts[:index]) for index, a in enumerate(attempts)),
            'complete': run['status'] == 'completed' and run_id not in missing,
            'url': run['html_url'], 'source': 'health-report-xctest-logs',
            'failing_output': next((a.get('failure_excerpt') for a in reversed(attempts) if a.get('failure_excerpt')), None)})
    return observations


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', required=True)
    parser.add_argument('--days', type=int, default=7)
    parser.add_argument('--run-id', type=int, help='Collect one completed CI run and merge prior observation artifact')
    parser.add_argument('--output', type=Path, default=Path('flake-observations.json'))
    args = parser.parse_args()
    # Same read-only measurement logic as the daily health report. The adapter
    # deliberately does not infer per-test timeouts or bisect evidence from job deadlines.
    from health_report import API, collect, sanitize_log_text
    end = dt.datetime.now(dt.timezone.utc)
    class CaptureAPI(API):
        def __init__(self, repo):
            super().__init__(repo)
            self.failure_excerpts = {}

        def log(self, job_id):
            log = super().log(job_id)
            if log:
                log = sanitize_log_text(log)
                from health_report import CASE
                lines = log.splitlines()
                for index, line in enumerate(lines):
                    match = CASE.search(line)
                    if match and match[4] == 'failed':
                        selector = match[1] + '/' + match[2] + '/' + match[3]
                        self.failure_excerpts[(job_id, selector)] = '\n'.join(lines[max(0, index-8):index+1])
            return log

    api = CaptureAPI(args.repo)
    baseline = []
    if args.run_id:
        # Only a trusted main-branch filing run can supply persisted observations.
        for artifact in api.get('/actions/artifacts?name=flake-observations&per_page=100', 'artifacts'):
            if artifact['expired']:
                continue
            prior = api.get(f"/actions/runs/{artifact['workflow_run']['id']}")
            if prior['head_branch'] != 'main' or prior['event'] == 'pull_request' or prior['path'] != '.github/workflows/ci-flakes.yml':
                continue
            with tempfile.TemporaryDirectory() as directory:
                subprocess.run(['gh', 'run', 'download', str(prior['id']), '--repo', args.repo,
                                '--name', 'flake-observations', '--dir', directory], check=True)
                baseline = json.loads((Path(directory)/'flake-observations.json').read_text())['observations']
            break
    if args.run_id and baseline:
        run = api.get(f'/actions/runs/{args.run_id}')
        jobs = api.get(f'/actions/runs/{args.run_id}/jobs?filter=all&per_page=100', 'jobs')
        data = {'runs': [run], 'jobs': jobs, 'attempts': [], 'missing_logs': []}
        from health_report import parse_log
        for job in jobs:
            if not job.get('runner_name') or job['status'] != 'completed':
                continue
            log = api.log(job['id'])
            if log is None:
                data['missing_logs'].append({'run': run['id'], 'job': job['id']})
            else:
                data['attempts'].extend(parse_log(log, job))
    else:
        data = collect(api, (end-dt.timedelta(days=args.days)).replace(hour=0, minute=0, second=0, microsecond=0), end, 'ci.yml')
    for attempt in data['attempts']:
        attempt['failure_excerpt'] = attempt.get('failure_excerpt') or api.failure_excerpts.get((attempt['job'], attempt['bundle'] + '/' + attempt['test']))
    current = from_health(data)
    # A rerun supersedes the previous record, rather than counting it twice.
    refreshed_runs = {r['id'] for r in data['runs']}
    combined = {(o['selector'], o['run_id'], o.get('lane')): o for o in baseline if o['run_id'] not in refreshed_runs}
    combined.update(((o['selector'], o['run_id'], o.get('lane')), o) for o in current)
    grouped = collections.defaultdict(list)
    for row in combined.values():
        grouped[(row['selector'], row['branch'])].append(row)
    retained = [row for rows in grouped.values() for row in sorted(rows, key=lambda r: (r['created_at'], r['run_id']))[-20:]]
    args.output.write_text(json.dumps({'schema_version': 1, 'observations': retained}, indent=2) + '\n')



if __name__ == '__main__':
    main()
