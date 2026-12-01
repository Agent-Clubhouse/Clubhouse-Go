#!/usr/bin/env python3
"""Read-only CI health collector. See health_report.md for metric definitions."""
import argparse
import collections
import concurrent.futures
import datetime as dt
import json
import os
from pathlib import Path
import re
import statistics
import subprocess


def ts(value):
    return dt.datetime.fromisoformat(value.replace('Z', '+00:00'))


def pct(values, p):
    values = sorted(values)
    return values[round(p * (len(values) - 1))] if values else None


def distribution(values):
    return {'samples': len(values), 'p50': pct(values, .5), 'p90': pct(values, .9)}


def rate(rows):
    completed = [r for r in rows if r.get('conclusion') not in (None, 'skipped', 'neutral')]
    green = sum(r['conclusion'] == 'success' for r in completed)
    return {'green': green, 'completed': len(completed),
            'rate': green / len(completed) if completed else None}


# Same XCTest records and attempt grouping as the plan's parse_logs.py/test_stats.py.
CASE = re.compile(r"Test Case '-\[(\w+)\.(\w+) (\w+)\]' (passed|failed|skipped) \(([\d.]+) seconds\)\.")


def parse_log(log, job):
    rows = []
    for line in log.splitlines():
        match = CASE.search(line)
        if match:
            bundle, cls, method, outcome, seconds = match.groups()
            rows.append({'job': job['id'], 'run': job['run_id'], 'bundle': bundle,
                         'test': cls + '/' + method, 'outcome': outcome, 'seconds': float(seconds)})
    return rows


def test_table(attempts, jobs):
    groups = collections.defaultdict(list)
    for a in attempts:
        groups[(a['run'], a['bundle'], a['test'])].append(a)
    table = {}
    for (_, bundle, test), rows in groups.items():
        # Log order within each job, chronological job attempts across workflow reruns.
        rows.sort(key=lambda a: (jobs[a['job']].get('run_attempt', 1), jobs[a['job']]['started_at']))
        rows = [a for a in rows if a['outcome'] != 'skipped']
        if not rows:
            continue
        s = table.setdefault(bundle + '/' + test, {'runs': 0, 'first_failures': 0,
            'failed_all': 0, 'passed_after_failure': 0, 'retry_minutes': 0, '_seconds': []})
        s['runs'] += 1
        s['_seconds'].append(rows[0]['seconds'])
        first_failed = rows[0]['outcome'] == 'failed'
        s['first_failures'] += first_failed
        s['failed_all'] += all(a['outcome'] == 'failed' for a in rows)
        s['passed_after_failure'] += any(a['outcome'] == 'passed' and any(
            b['outcome'] == 'failed' for b in rows[:i]) for i, a in enumerate(rows))
        s['retry_minutes'] += sum(a['seconds'] for a in rows[1:]) / 60
    for s in table.values():
        seconds = s.pop('_seconds')
        s['median_seconds'] = statistics.median(seconds)
        s['p75_seconds'] = pct(seconds, .75)
    return table


def timed_out(job):
    return bool(job.get('runner_name')) and (job.get('conclusion') == 'timed_out' or any(
        'exceeded the maximum execution time' in a.get('message', '').lower()
        for a in job.get('annotations', [])))


def merged_gate(merges):
    """Latest GitHub Actions CI result on the PR head, as of its merge time.

    Query all check attempts: a later rerun must not turn a red-at-merge PR green.
    Missing gate results are unfinished; missing head identity is unknown.
    """
    counts = dict.fromkeys(('green', 'red', 'unfinished', 'unknown'), 0)
    details = []
    for pull in merges:
        head = pull.get('head', {}).get('sha')
        at = ts(pull['merged_at'])
        checks = [c for c in pull.get('gate_checks', []) if c.get('name') == 'CI result' and
                  c.get('app', {}).get('slug') == 'github-actions' and c.get('head_sha') == head and
                  c.get('started_at') and ts(c['started_at']) <= at]
        latest = max(checks, key=lambda c: (ts(c['started_at']), c['id']), default=None)
        state = 'unknown' if not head else 'unfinished'
        if head and latest and latest.get('completed_at') and ts(latest['completed_at']) <= at:
            state = 'green' if latest.get('conclusion') == 'success' else 'red'
        counts[state] += 1
        details.append({'pr': pull.get('number'), 'head_sha': head, 'merged_at': pull['merged_at'],
                        'state': state, 'check_id': latest['id'] if latest else None})
    return {'merges': len(merges), **counts,
            'shares': {k: v / len(merges) if merges else None for k, v in counts.items()}, 'details': details}


def rolling_pr_red():
    # #664 will supply rolling cycles and causal PR attribution. A post-merge
    # failure alone cannot establish which PR caused it or its prior gate state.
    return {'status': 'n/a', 'reason': 'Awaiting #664 rolling-run and causal PR attribution',
            'breakages': None, 'already_red_on_pr': None, 'share': None}


def compute(data, start, end):
    runs = {r['id']: r for r in data['runs'] if start <= ts(r['created_at']) < end}
    jobs = [j for j in data['jobs'] if j['run_id'] in runs]
    assigned = [j for j in jobs if j.get('runner_name') and j.get('started_at') and j.get('completed_at')]
    mac = [j for j in assigned if any('macos' in label.lower() for label in j.get('labels', []))]
    minutes = lambda j: max(0, (ts(j['completed_at']) - ts(j['started_at'])).total_seconds() / 60)
    merged = [p for p in data['merges'] if start <= ts(p['merged_at']) < end]
    merges = len(merged)
    by_event, outcomes = collections.Counter(), collections.Counter()
    for j in mac:
        by_event[runs[j['run_id']]['event']] += minutes(j)
        outcomes['timed_out' if timed_out(j) else j['conclusion']] += minutes(j)
    green = {}
    lanes = {}
    for scope in ('overall', 'main'):
        selected = [r for r in runs.values() if scope == 'overall' or r['head_branch'] == data['default_branch']]
        ids = {r['id'] for r in selected}
        green[scope] = {'all': rate(selected)}
        for event in sorted({r['event'] for r in selected}):
            green[scope][event] = rate([r for r in selected if r['event'] == event])
        lanes[scope] = {name: rate([j for j in jobs if j['name'] == name and j['run_id'] in ids])
                        for name in sorted({j['name'] for j in jobs if j['run_id'] in ids})}
    wall = collections.defaultdict(list)
    for r in runs.values():
        ends = [ts(j['completed_at']) for j in jobs if j['run_id'] == r['id'] and
                j.get('run_attempt', 1) == r.get('run_attempt', 1) and j.get('completed_at')]
        if r.get('conclusion') and ends:
            wall[r['event'] + '/' + r['conclusion']].append((max(ends) - ts(r['created_at'])).total_seconds() / 60)
    total = sum(by_event.values())
    return {'start': start.isoformat(), 'end_exclusive': end.isoformat(), 'runs': len(runs), 'merges': merges,
        'merged_head_gate': merged_gate(merged), 'rolling_breakages_already_red_on_pr': rolling_pr_red(),
        'mac_runner_minutes': total, 'mac_minutes_per_merge': total / merges if merges else None,
        'mac_minutes_by_event': dict(by_event),
        'mac_minutes_per_merge_by_event': {k: v / merges if merges else None for k, v in by_event.items()},
        'mac_minutes_by_outcome': dict(outcomes),
        'mac_minutes_share_by_outcome': {k: v / total if total else None for k, v in outcomes.items()},
        'green': green, 'lanes': lanes,
        'timeouts_by_lane': dict(collections.Counter(j['name'] for j in jobs if timed_out(j))),
        'mac_queue_minutes': distribution([max(0, (ts(j['started_at']) - ts(j['created_at'])).total_seconds()/60) for j in mac]),
        'push_to_verdict_minutes': {k: distribution(v) for k, v in wall.items()},
        'tests': test_table([a for a in data['attempts'] if a['run'] in runs], {j['id']: j for j in jobs}),
        'missing_logs': [x for x in data['missing_logs'] if x['run'] in runs],
        'escapes_per_week': None}


class API:
    def __init__(self, repo):
        self.base = 'repos/' + repo

    def get(self, path, key=None, array=False):
        result = subprocess.run(['gh', 'api', *(['--paginate', '--slurp'] if key or array else []), self.base + path],
                                capture_output=True, text=True, check=True)
        pages = json.loads(result.stdout)
        return ([row for page in pages for row in page[key]] if key else
                [row for page in pages for row in page] if array else pages)

    def log(self, job_id):
        result = subprocess.run(['gh', 'api', self.base + f'/actions/jobs/{job_id}/logs'],
                                capture_output=True, text=True)
        if result.returncode or 'BlobNotFound' in result.stdout:
            return None
        return result.stdout


def collect(api, start, end, workflow):
    repo = api.get('')
    runs_by_id = {}
    day = start
    while day < end:
        query = f'?per_page=100&created={day.date()}'
        daily = api.get('/actions/workflows/' + workflow + '/runs' + query, 'workflow_runs')
        if len(daily) >= 1000:
            raise RuntimeError('GitHub run search cap reached; use a smaller query interval')
        runs_by_id.update((r['id'], r) for r in daily)
        day += dt.timedelta(days=1)
    runs = list(runs_by_id.values())
    # Pulls endpoint avoids the search API's 1000-result cap; stop at old updated_at.
    merges = []
    page = 1
    while True:
        pulls = api.get(f'/pulls?state=closed&sort=updated&direction=desc&per_page=100&page={page}')
        merges.extend(p for p in pulls if p.get('merged_at') and p['base']['ref'] == repo['default_branch'])
        if not pulls or ts(pulls[-1]['updated_at']) < start:
            break
        page += 1
    head_checks = {}
    for pull in merges:
        if start <= ts(pull['merged_at']) < end:
            head = pull['head']['sha']
            if head not in head_checks:
                head_checks[head] = api.get(f'/commits/{head}/check-runs?check_name=CI%20result&filter=all&per_page=100', 'check_runs')
            pull['gate_checks'] = head_checks[head]
    data = {'runs': runs, 'jobs': [], 'attempts': [], 'merges': merges,
            'default_branch': repo['default_branch'], 'missing_logs': []}
    for r in runs:
        if not start <= ts(r['created_at']) < end:
            continue
        jobs = api.get(f"/actions/runs/{r['id']}/jobs?per_page=100&filter=all", 'jobs')
        for j in jobs:
            if j.get('runner_name') and j.get('conclusion') in ('cancelled', 'failure', 'timed_out'):
                # Actions reports job deadlines as cancelled. Check annotations carry the cause.
                check_id = j['check_run_url'].rsplit('/', 1)[-1]
                j['annotations'] = api.get(f'/check-runs/{check_id}/annotations?per_page=100', array=True)
        data['jobs'].extend(jobs)
    eligible = [j for j in data['jobs'] if j.get('runner_name') and j['status'] == 'completed']
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        for j, log in zip(eligible, pool.map(lambda j: api.log(j['id']), eligible)):
            if log is None:
                data['missing_logs'].append({'job': j['id'], 'run': j['run_id']})
            else:
                data['attempts'].extend(parse_log(log, j))
    return data


def markdown(reports):
    lines = ['# Daily CI health', '', 'Mac runner time counts only assigned runners; all attempts cost time.',
             'Green rates include completed cancellations/timeouts; skipped/neutral excluded.',
             'Test observations use available XCTest logs; missing logs can hide flakes. Escapes await selection logging.', '']
    for name, r in reports.items():
        lines += [f'## {name}', f"{r['start']} ≤ run creation < {r['end_exclusive']}", '',
            '| Runs | Merges | Mac minutes | Mac min/merge | Green overall | Green main | Timeouts | Missing logs |',
            '| --- | --- | --- | --- | --- | --- | --- | --- |',
            f"| {r['runs']} | {r['merges']} | {r['mac_runner_minutes']:.1f} | {r['mac_minutes_per_merge']} | {r['green']['overall']['all']} | {r['green']['main']['all']} | {sum(r['timeouts_by_lane'].values())} | {len(r['missing_logs'])} |", '',
            '### Gate evidence at merge', '',
            f"Green merged head: {r['merged_head_gate']['green']}/{r['merges']} "
            f"(share: {r['merged_head_gate']['shares']['green']}); "
            f"red: {r['merged_head_gate']['red']}; unfinished/missing gate: {r['merged_head_gate']['unfinished']}; "
            f"unknown head: {r['merged_head_gate']['unknown']}.", '',
            'Rolling breakages already red on the causal PR: **n/a** (awaiting #664).', '',
            '### Flakes (failed then passed, including reruns)', '',
            '| Test | Runs | First failures | Failed all | Recovered | Median s | p75 s | Retry min |',
            '| --- | --- | --- | --- | --- | --- | --- | --- |']
        for test, s in sorted(r['tests'].items(), key=lambda x: -x[1]['passed_after_failure']):
            if s['passed_after_failure']:
                lines.append(f"| {test} | {s['runs']} | {s['first_failures']} | {s['failed_all']} | {s['passed_after_failure']} | {s['median_seconds']:.1f} | {s['p75_seconds']:.1f} | {s['retry_minutes']:.1f} |")
        lines += ['', '<details><summary>Event, lane, queue and verdict details</summary>', '',
                  '```json', json.dumps({k: v for k, v in r.items() if k not in ('tests', 'missing_logs')}, indent=2), '```', '</details>', '']
    return '\n'.join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', default=os.environ.get('GITHUB_REPOSITORY', 'Agent-Clubhouse/Clubhouse-Go'))
    parser.add_argument('--workflow', default='ci.yml')
    parser.add_argument('--end', help='Exclusive UTC end (default: today at midnight)')
    parser.add_argument('--days', type=int, nargs='+', default=[7, 30])
    parser.add_argument('--fixture', type=Path)
    parser.add_argument('--output', type=Path, default=Path('ci-health'))
    args = parser.parse_args()
    end = ts(args.end) if args.end else dt.datetime.now(dt.timezone.utc).replace(hour=0, minute=0, second=0, microsecond=0)
    data = json.loads(args.fixture.read_text()) if args.fixture else collect(API(args.repo), end-dt.timedelta(days=max(args.days)), end, args.workflow)
    reports = {f'{days} days': compute(data, end-dt.timedelta(days=days), end) for days in args.days}
    args.output.mkdir(parents=True, exist_ok=True)
    (args.output/'health.json').write_text(json.dumps({'schema_version': 1, 'windows': reports}, indent=2, allow_nan=False)+'\n')
    summary = markdown(reports)
    (args.output/'summary.md').write_text(summary+'\n')
    print(summary)


if __name__ == '__main__':
    main()
