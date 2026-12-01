#!/usr/bin/env python3
"""Read-only CI health collector. See health_report.md for metric definitions."""
import argparse
import collections
import io
import concurrent.futures
import datetime as dt
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import tempfile
import zipfile

import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))
from swift_test_results import SourceIndex, log_results as swift_log_results, xml_results as swift_xml_results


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


def sanitize_log_text(text):
    """Remove terminal commands and controls before any parsing or reporting."""
    # OSC title/hyperlink/clipboard commands, including C1 forms; never retain
    # their payload. Bound unterminated sequences to the current log line.
    text = re.sub(r'(?:\x1b\]|\x9d)[^\r\n]*?(?:\x07|\x1b\\|\x9c|(?=\r?$))', '', text, flags=re.MULTILINE)
    text = re.sub(r'(?:\x1b\[|\x9b)[0-?]*[ -/]*[@-~]', '', text)
    text = re.sub(r'\x1b[ -/]*[0-~]', '', text)
    return re.sub(r'[\x00-\x08\x0b-\x1f\x7f-\x9f]', '', text)


def parse_log(log, job):
    rows = []
    for line in sanitize_log_text(log).splitlines():
        match = CASE.search(line)
        if match:
            bundle, cls, method, outcome, seconds = match.groups()
            rows.append({'job': job['id'], 'run': job['run_id'], 'bundle': bundle,
                         'test': cls + '/' + method, 'outcome': outcome, 'seconds': float(seconds)})
    return rows


def test_table(attempts, jobs):
    groups = collections.defaultdict(list)
    for a in attempts:
        groups[(a['run'], sanitize_log_text(a['bundle']), sanitize_log_text(a['test']))].append(a)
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
    missing_logs = [x for x in data['missing_logs'] if x['run'] in runs]
    expected_logs = sum(bool(j.get('runner_name')) and j.get('status') == 'completed' for j in jobs)
    fetched_logs = max(0, expected_logs-len(missing_logs))
    gaps = collections.Counter((x.get('category', 'unknown'), x.get('http_status')) for x in missing_logs)
    tests = test_table([a for a in data['attempts'] if a['run'] in runs], {j['id']: j for j in jobs})
    package = [r for r in data.get('swift_testing', []) if r['run'] in runs]
    package_ids = {r['job'] for r in package}
    package += [{'job': j['id'], 'run': j['run_id'], 'cases': 0, 'source': 'unknown',
                 'gaps': [{'category': 'not_collected'}]} for j in jobs if package_job(j) and
                j.get('runner_name') and j.get('status') == 'completed' and j['id'] not in package_ids]
    swift_gaps = [dict(gap, job=r['job'], run=r['run']) for r in package for gap in r['gaps']]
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
        'tests': tests,
        'test_observation_status': 'unknown' if not tests else 'partial' if missing_logs or swift_gaps else 'observed',
        'log_coverage': {'expected': expected_logs, 'fetched': fetched_logs, 'missing': len(missing_logs),
                         'failures': [{'category': category, 'http_status': status, 'count': count}
                                      for (category, status), count in sorted(gaps.items(), key=lambda item: str(item[0]))]},
        'swift_testing_coverage': {'jobs': len(package), 'receipt_jobs': sum(r['source'] in ('receipt', 'mixed') for r in package),
            'log_jobs': sum(r['source'] in ('log', 'mixed') for r in package), 'mapped_cases': sum(r['cases'] for r in package),
            'status': 'not_applicable' if not package else 'unknown' if not any(r['cases'] for r in package) else 'partial' if swift_gaps else 'observed',
            'gaps_by_category': dict(collections.Counter(g['category'] for g in swift_gaps))},
        'swift_testing_gaps': swift_gaps,
        'missing_logs': missing_logs,
        'escapes_per_week': None}


def safe_log_error(stderr):
    """Keep actionable CLI errors while removing credentials and signed URLs."""
    text = sanitize_log_text(stderr.decode('utf-8', errors='replace'))
    text = re.sub(r'https?://[^\s<>\"\']+', '[redacted URL]', text)
    text = re.sub(r'(?i)authorization:[^\r\n]*', 'Authorization: [redacted]', text)
    text = re.sub(r'(?:gh[pousr]_[A-Za-z0-9_]+|github_pat_[A-Za-z0-9_]+)', '[redacted token]', text)
    return text.strip()[:1200]


def response_parts(stdout):
    """Split gh's final status/headers/body; never publish raw headers."""
    status = None
    headers = {}
    body = stdout
    if stdout.startswith(b'HTTP/'):
        separator = b'\r\n\r\n' if b'\r\n\r\n' in stdout else b'\n\n'
        block, found, body = stdout.partition(separator)
        match = re.match(rb'HTTP/\S+ (\d{3})', block)
        status = int(match[1]) if match else None
        for line in block.splitlines()[1:]:
            key, colon, value = line.partition(b':')
            if colon:
                headers[key.decode('ascii', errors='ignore').lower()] = value.strip().decode('ascii', errors='ignore')
        if not found:
            body = b''
    return status, headers, body


def log_response(returncode, stdout, stderr=b''):
    """Decode gh --include output without retaining credentials or signed URLs."""
    status, headers, body = response_parts(stdout)
    info = {'http_status': status, 'category': None, 'error_body_category': None, 'client_exit_code': returncode, 'bytes_received': len(body)}
    for key in ('x-ratelimit-limit', 'x-ratelimit-remaining', 'x-ratelimit-reset', 'retry-after'):
        if headers.get(key, '').isdigit():
            info[key] = int(headers[key])
    download = 'x-ms-request-id' in headers or 'azure' in headers.get('server', '').lower()
    info['stage'] = 'download' if download else 'api_or_transport'
    try:
        text = body.decode('utf-8')
    except UnicodeDecodeError:
        return None, dict(info, category='decode', error_body_category='non_utf8')
    blob_error = text.lstrip('\ufeff \r\n').startswith(('<?xml', '<Error>')) and '<Code>BlobNotFound</Code>' in text
    if returncode == 0 and status == 200 and text.strip() and not blob_error:
        return text, info
    error = (text + '\n' + stderr.decode('utf-8', errors='replace')).lower()
    body_kind = next((kind for pattern, kind in (
        ('terminal escape sequences', 'terminal_escape_sequences'), ('blobnotfound', 'blob_not_found'), ('rate limit', 'rate_limit'),
        ('resource not accessible by integration', 'integration_forbidden'),
        ('accessdenied', 'access_denied'), ('authenticationfailed', 'authentication_failed'),
        ('expired', 'expired'), ('not found', 'not_found')) if pattern in error), 'other')
    if status is None:
        match = re.search(r'HTTP (\d{3})', error, re.IGNORECASE)
        status = int(match[1]) if match else None
        info['http_status'] = status
    category = None
    if blob_error or status in (404, 410):
        category = 'expired'
    elif body_kind == 'rate_limit' or status == 429:
        category = 'rate_limited'
    elif body_kind == 'terminal_escape_sequences':
        category = 'client_escape_sequences'
    elif download and (returncode or status != 200):
        category = 'redirect_download'
    elif status == 403:
        category = 'forbidden'
    elif status == 401:
        category = 'unauthorized'
    elif status is not None and 300 <= status < 400:
        category = 'redirect_download'
    elif status is not None and status != 200:
        category = 'http_error'
    elif returncode:
        category = 'redirect_download' if any(x in error for x in ('redirect', 'dial tcp', 'tls', 'connection', 'no such host')) else 'cli_error'
    elif not text.strip():
        category = 'empty_log'
    if category:
        return None, dict(info, category=category, error_body_category=body_kind, error_detail=safe_log_error(stderr))
    return text, info


class API:
    def __init__(self, repo):
        self.base = 'repos/' + repo
        self.log_results = {}
        # New gh releases reject ANSI in piped responses. Opt in only for log
        # bytes captured in memory, then sanitize before returning to callers.
        try:
            help_result = subprocess.run(['gh', 'api', '--help'], capture_output=True, timeout=10)
            self.log_flags = ['--allow-escape-sequences'] if b'--allow-escape-sequences' in help_result.stdout else []
        except (subprocess.TimeoutExpired, OSError):
            self.log_flags = []

    def get(self, path, key=None, array=False):
        result = subprocess.run(['gh', 'api', *(['--paginate', '--slurp'] if key or array else []), self.base + path],
                                capture_output=True, text=True, check=True)
        pages = json.loads(result.stdout)
        return ([row for page in pages for row in page[key]] if key else
                [row for page in pages for row in page] if array else pages)

    def log(self, job_id):
        try:
            result = subprocess.run(['gh', 'api', '--include', *self.log_flags, self.base + f'/actions/jobs/{job_id}/logs'],
                                    capture_output=True, timeout=60)
        except subprocess.TimeoutExpired as error:
            _, info = log_response(1, error.stdout or b'')
            self.log_results[job_id] = dict(info, category='timeout', error_body_category='timeout')
            return None
        except OSError:
            self.log_results[job_id] = {'http_status': None, 'category': 'cli_error',
                                        'error_body_category': 'client_launch', 'stage': 'client'}
            return None
        log, info = log_response(result.returncode, result.stdout, result.stderr)
        self.log_results[job_id] = info
        return sanitize_log_text(log) if log is not None else None

    def receipt(self, artifact):
        """Read only the small XML entries; never extract an archive to disk."""
        if artifact.get('expired'):
            return None, {'category': 'expired_receipt'}
        if artifact.get('size_in_bytes', 0) > 32 * 1024 * 1024:
            return None, {'category': 'oversized_receipt'}
        try:
            response = subprocess.run(['gh', 'api', '--include', *self.log_flags,
                self.base + f"/actions/artifacts/{artifact['id']}/zip"], capture_output=True, timeout=60)
            status, _, body = response_parts(response.stdout)
            if response.returncode or status != 200:
                _, error = log_response(response.returncode, response.stdout, response.stderr)
                return None, {'category': 'receipt_download', 'http_status': status,
                              'detail': error.get('category'), 'error_detail': error.get('error_detail', '')}
            documents, total = [], 0
            with zipfile.ZipFile(io.BytesIO(body)) as archive:
                for entry in archive.infolist():
                    name = Path(entry.filename).name
                    if not name.startswith('swift-package-results') or not name.endswith('.xml'):
                        continue
                    with archive.open(entry) as stream:
                        xml = stream.read(16*1024*1024+1)
                    total += len(xml)
                    if total > 16*1024*1024:
                        return None, {'category': 'oversized_xml'}
                    documents.append(xml)
            return (documents, None) if documents else (None, {'category': 'missing_xml_receipt'})
        except subprocess.TimeoutExpired:
            return None, {'category': 'receipt_timeout'}
        except (zipfile.BadZipFile, OSError, RuntimeError):
            return None, {'category': 'invalid_receipt'}


def package_job(job):
    return job.get('name', '').startswith('Swift packages')


def package_rows(log, documents, job, index):
    """Receipts win per selector; older runs retain their log evidence."""
    rows, gaps = [], []
    if documents is not None:
        try:
            rows, gaps = swift_xml_results(documents, job, index)
        except (ValueError, TypeError):
            gaps = [{'category': 'malformed_xml_receipt'}]
    if documents is None or gaps:
        fallback, log_gaps = swift_log_results(log, job, index) if log is not None else ([], [{'category': 'missing_package_log'}])
        covered = {(r['bundle'], r['test']) for r in rows}
        rows += [r for r in fallback if (r['bundle'], r['test']) not in covered]
        gaps += log_gaps
    return rows, gaps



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
            'default_branch': repo['default_branch'], 'missing_logs': [], 'swift_testing': []}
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
    index = SourceIndex(Path(__file__).resolve().parents[2])
    receipts = {}
    # Attribute each receipt to the job attempt that uploaded it; never reuse an
    # old attempt's XML as a later rerun's passing result.
    package_runs = {j['run_id'] for j in data['jobs'] if package_job(j) and j.get('runner_name') and j.get('status') == 'completed'}
    artifacts = api.get('/actions/artifacts?name=swift-package-test-receipts&per_page=100', 'artifacts') if package_runs else []
    for artifact in artifacts:
        run = artifact.get('workflow_run', {}).get('id')
        if artifact['name'] != 'swift-package-test-receipts' or run not in package_runs:
            continue
        candidates = [j for j in data['jobs'] if j['run_id'] == run and package_job(j) and j.get('runner_name') and
                      j.get('started_at') and j.get('completed_at') and
                      ts(j['started_at']) <= ts(artifact['created_at']) <= ts(j['completed_at'])]
        if len(candidates) == 1:
            job_id = candidates[0]['id']
            prior = receipts.get(job_id)
            if prior is None or (artifact['created_at'], artifact['id']) > (prior['created_at'], prior['id']):
                receipts[job_id] = artifact
    eligible = [j for j in data['jobs'] if j.get('runner_name') and j['status'] == 'completed']
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        for j, log in zip(eligible, pool.map(lambda j: api.log(j['id']), eligible)):
            if log is None:
                data['missing_logs'].append({'job': j['id'], 'run': j['run_id'], **api.log_results[j['id']]})
            xctest = parse_log(log, j) if log is not None else []
            if package_job(j):
                documents, receipt_error = api.receipt(receipts[j['id']]) if j['id'] in receipts else (None, None)
                package, gaps = package_rows(log, documents, j, index)
                if receipt_error and not package:
                    gaps.append(receipt_error)
                covered = {(r['bundle'], r['test']) for r in package}
                xctest = [r for r in xctest if (r['bundle'], r['test']) not in covered]
                data['attempts'].extend(package)
                data['swift_testing'].append({'job': j['id'], 'run': j['run_id'], 'cases': len(package),
                    'source': 'mixed' if {r['source'] for r in package} == {'package-xml', 'swift-testing-log'} else 'receipt' if any(r['source'] == 'package-xml' for r in package) else 'log', 'gaps': gaps})
            data['attempts'].extend(xctest)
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
            ]
        if r['test_observation_status'] == 'unknown':
            lines += ['', '**Unknown**: no test observations are available; this is not evidence of zero flakes.', '']
        elif r['test_observation_status'] == 'partial':
            lines += ['', '**Partial**: missing logs can hide failures and recoveries; counts below are observations only.', '']
        lines += [f"Log coverage: {r['log_coverage']['fetched']}/{r['log_coverage']['expected']} fetched.", '',
                  '| Missing-log category | HTTP status | Count |', '| --- | --- | --- |']
        for gap in r['log_coverage']['failures']:
            lines.append(f"| {gap['category']} | {gap['http_status'] if gap['http_status'] is not None else 'unknown'} | {gap['count']} |")
        coverage = r['swift_testing_coverage']
        lines += ['', f"Swift Testing packages: **{coverage['status']}**; {coverage['mapped_cases']} mapped observations "
                  f"from {coverage['receipt_jobs']} receipt jobs and {coverage['log_jobs']} historical-log jobs; "
                  f"gaps: {coverage['gaps_by_category']}."]
        lines += ['', 'Observed flaky tests:', '',
                  '| Test | Runs | First failures | Failed all | Recovered | Median s | p75 s | Retry min |',
                  '| --- | --- | --- | --- | --- | --- | --- | --- |']
        for test, s in sorted(r['tests'].items(), key=lambda x: -x[1]['passed_after_failure']):
            if s['passed_after_failure']:
                lines.append(f"| {test} | {s['runs']} | {s['first_failures']} | {s['failed_all']} | {s['passed_after_failure']} | {s['median_seconds']:.1f} | {s['p75_seconds']:.1f} | {s['retry_minutes']:.1f} |")
        lines += ['', '<details><summary>Event, lane, queue and verdict details</summary>', '',
                  '```json', json.dumps({k: v for k, v in r.items() if k not in ('tests', 'missing_logs', 'swift_testing_gaps')}, indent=2), '```', '</details>', '']
    return '\n'.join(lines)


def compare_log_client(repo, job_id):
    """Diagnostic only: curl uses the same workflow token, kept off argv/disk."""
    token = os.environ.get('GH_TOKEN') or os.environ.get('GITHUB_TOKEN')
    if not token:
        return {'http_status': None, 'exit_status': None, 'bytes': 0}
    with tempfile.TemporaryDirectory() as directory:
        output = Path(directory)/'log'
        # curl strips Authorization on a cross-host redirect. Never use
        # --location-trusted or retain the signed redirect URL/response headers.
        config = 'header = "Authorization: Bearer ' + token.replace('\\', '\\\\').replace('"', '\\"') + '"\n'
        try:
            result = subprocess.run(['curl', '--config', '-', '--location', '--fail', '--silent', '--show-error',
                '--max-time', '60', '--output', str(output), '--write-out', '%{http_code}',
                f'https://api.github.com/repos/{repo}/actions/jobs/{job_id}/logs'],
                input=config.encode(), capture_output=True, timeout=65)
            status = result.stdout.decode('ascii', errors='ignore').strip()
            return {'http_status': int(status) if status.isdigit() and int(status) else None,
                    'exit_status': result.returncode, 'bytes': output.stat().st_size if output.exists() else 0}
        except subprocess.TimeoutExpired:
            return {'http_status': None, 'exit_status': 28, 'bytes': output.stat().st_size if output.exists() else 0}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', default=os.environ.get('GITHUB_REPOSITORY', 'Agent-Clubhouse/Clubhouse-Go'))
    parser.add_argument('--workflow', default='ci.yml')
    parser.add_argument('--end', help='Exclusive UTC end (default: today at midnight)')
    parser.add_argument('--days', type=int, nargs='+', default=[7, 30])
    parser.add_argument('--diagnostic-job', type=int, help='Fetch exactly one log; skip all collection')
    parser.add_argument('--fixture', type=Path)
    parser.add_argument('--output', type=Path, default=Path('ci-health'))
    args = parser.parse_args()
    if args.diagnostic_job is not None:
        api = API(args.repo)
        log = api.log(args.diagnostic_job)
        version = subprocess.run(['gh', '--version'], capture_output=True, text=True, check=True).stdout.splitlines()[0]
        comparison = compare_log_client(args.repo, args.diagnostic_job)
        diagnostic = {'gh_version': version, 'curl': comparison, 'mode': 'single_log_diagnostic', 'job': args.diagnostic_job,
                      'fetched': log is not None, 'bytes': api.log_results[args.diagnostic_job].get('bytes_received', 0) if log is not None else 0,
                      **api.log_results[args.diagnostic_job]}
        args.output.mkdir(parents=True, exist_ok=True)
        (args.output/'diagnostic.json').write_text(json.dumps(diagnostic, indent=2)+'\n')
        summary = '# CI log diagnostic\n\n```json\n' + json.dumps(diagnostic, indent=2) + '\n```\n'
        (args.output/'summary.md').write_text(summary)
        print(summary)
        return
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
