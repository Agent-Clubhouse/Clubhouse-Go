#!/usr/bin/env python3
"""Collect a nightly run's per-test outcomes, publish them as data, and decide its verdict (issue #665).

Runs on Linux after every Mac job, whatever their results. Inputs are the plan (plan.py --plan), the per-job outcome
files (shard_results.py, one per job, downloaded as artifacts) and the jobs' results (`toJSON(needs)`). Everything read
from results is data: never interpolated into a shell or evaluated.

Writes, as artifacts only (no committed file is edited):
- nightly-results.json: every test's outcome and attempts, with job, run and commit (input for the health report, #654);
- nightly-timings.json: measured all-attempt seconds per UI method in scripts/ci/ui_timings.json's shape, plus
  first-attempt seconds (input for the timing table, #657, and for tomorrow's plan.py --timings-overlay);
- failures.json: one entry per failing, passed-on-retry or missing test, keyed by selector (input for #659's filer);
- summary.md: the job summary.

Verdict (--verdict): red if a gating job did not succeed, a planned job left no outcomes, a planned selector produced no
result, or a gating test failed. Quarantined tests (the quarantine job, and hosted selectors the plan lists as
quarantined) are reported separately and never decide the verdict. A UI pass on retry is reported, not red, as in ci.yml.

Usage: collect.py --plan PLAN --results DIR --needs NEEDS_JSON --out DIR [--run-url URL --commit SHA --event NAME]
       [--verdict]
"""
import json
from pathlib import Path
import sys

GATING_JOBS = ("build", "release-build", "ui-shards", "hosted-iphone", "hosted-ipad")


def selector(case):
    return f"{case['bundle']}/{case['suite']}/{case['method']}"


def classify(case):
    attempts = [a.get("result") for a in case.get("attempts", [])]
    result = case.get("result")
    if result == "Passed":
        return "passed-on-retry" if any(a == "Failed" for a in attempts) else "passed"
    if result == "Failed":
        return "failed"
    if result == "Skipped":
        return "skipped"
    if result == "Expected Failure":
        return "expected-failure"
    return f"other:{result}"


def covers(planned, case):
    """Whether an `-only-testing` value (bundle, bundle/Class or bundle/Class/method) selects this case."""
    parts = planned.split("/")
    if parts[0] != case["bundle"]:
        return False
    return len(parts) == 1 or (parts[1] == case["suite"] and (len(parts) == 2 or parts[2] == case["method"]))


def expected_jobs(plan):
    jobs = {f"ui:{s['index']}": s["name"] for s in plan["shards"]}
    jobs["hosted-iphone"] = "Hosted bundle (iPhone)"
    jobs["hosted-ipad"] = "Hosted bundle + iPad UI (iPad)"
    if plan["quarantine"]["ui"]:
        jobs["quarantine"] = "Quarantined UI tests"
    return jobs


def load_outcomes(results_dir):
    outcomes = []
    for path in sorted(Path(results_dir).rglob("nightly-outcomes-*.json")):
        try:
            outcomes.append(json.loads(path.read_text()))
        except ValueError:
            continue
    return outcomes


def job_key(outcome):
    return outcome.get("key") or outcome.get("kind")


def collect(plan, outcomes, needs, run_url="", commit="", event=""):
    quarantined_other = set(plan["quarantine"]["other"])
    protected = set(plan.get("protected_ui", []))
    rows, failures, problems = [], [], []
    seen_jobs = set()
    for outcome in outcomes:
        key = job_key(outcome)
        seen_jobs.add(key)
        non_gating_job = outcome.get("kind") == "quarantine"
        for case in outcome.get("cases", []):
            status = classify(case)
            name = selector(case)
            short = f"{case['suite']}/{case['method']}"
            quarantined = non_gating_job or name in quarantined_other or f"{case['bundle']}/{case['suite']}" in quarantined_other
            is_protected = case["bundle"] == "ClubhouseGoUITests" and (short in protected or case["suite"] in protected)
            row = {"selector": name, "job": outcome.get("job"), "kind": outcome.get("kind"), "status": status,
                   "attempts": case.get("attempts", []), "seconds": case.get("seconds"),
                   "first_attempt_seconds": case.get("first_attempt_seconds"), "failures": case.get("failures", []),
                   "quarantined": quarantined,
                   "protected": is_protected}
            rows.append(row)
            if status in ("failed", "passed-on-retry") or status.startswith("other:"):
                gating = status != "passed-on-retry" and not quarantined
                failures.append(dict(row, gating=gating))
        for planned in outcome.get("planned", []):
            if not any(covers(planned, case) for case in outcome.get("cases", [])):
                failures.append({"selector": planned, "job": outcome.get("job"), "kind": outcome.get("kind"),
                                 "status": "missing-result", "attempts": [], "quarantined": non_gating_job,
                                 "protected": False, "gating": not non_gating_job})
    for key, name in expected_jobs(plan).items():
        if key not in seen_jobs:
            problems.append(f"{name} left no test outcomes (failed before testing, timed out or was cancelled)")
            if key.startswith("ui:"):
                shard = next(s for s in plan["shards"] if f"ui:{s['index']}" == key)
                for test in shard["tests"]:
                    failures.append({"selector": f"ClubhouseGoUITests/{test}", "job": name, "kind": "ui",
                                     "status": "missing-result", "attempts": [], "quarantined": False,
                                     "protected": False, "gating": True})
    for job in GATING_JOBS:
        result = (needs.get(job) or {}).get("result")
        if result != "success":
            problems.append(f"job {job} finished {result or 'without a result'}")
    for failure in failures:
        failure.update({"run_url": run_url, "commit": commit, "event": event})
    gating = [f for f in failures if f["gating"]]
    verdict = "green" if not gating and not problems else "red"
    return {"verdict": verdict, "problems": problems, "rows": rows, "failures": failures,
            "counts": {status: sum(1 for r in rows if r["status"] == status) for status in sorted({r["status"] for r in rows})}}


def timings(rows, run_url, commit):
    """One night's UI timings in #657's row shape, [cost, n, p50, p75, p90, retry] in seconds: n=1, the first attempt
    as every percentile, retry the seconds spent on later attempts, cost = first attempt + retry."""
    methods = {}
    for row in rows:
        bundle, suite, method = row["selector"].split("/", 2)
        if bundle != "ClubhouseGoUITests" or row["status"] == "skipped":
            continue
        first = round(row.get("first_attempt_seconds") or 0, 1)
        retry = round(max(0.0, (row.get("seconds") or 0) - first), 1)
        methods.setdefault(suite, {})[method] = [round(first + retry, 1), 1, first, first, first, retry]
    return {"source": f"one nightly run ({run_url}, commit {commit}): first attempt and retry seconds per UI method; "
                      "rows are [cost, n, p50, p75, p90, retry] as in scripts/ci/ui_timings.json (#657)",
            "refolded": 0, "methods": methods}


def summary(plan, result):
    lines = [f"## Nightly result: {result['verdict'].upper()}", ""]
    lines.append("Outcomes: " + ", ".join(f"{k} {v}" for k, v in result["counts"].items()) + ".")
    lines += [f"- {p}" for p in result["problems"]]
    gating = [f for f in result["failures"] if f["gating"]]
    quarantined = [f for f in result["failures"] if f["quarantined"]]
    retried = [f for f in result["failures"] if f["status"] == "passed-on-retry" and not f["quarantined"]]
    for title, items in (("Gating failures", gating), ("Quarantined (reported separately, not gating)", quarantined),
                         ("Passed only on retry (reported, not gating)", retried)):
        lines += ["", f"### {title}: {len(items)}"]
        lines += [f"- `{f['selector']}` ({f['status']}; {f['job']}; attempts "
                  f"{', '.join(str(a.get('result')) for a in f['attempts']) or 'none'})"
                  + (" PROTECTED" if f.get("protected") else "") for f in items[:200]]
    return "\n".join(lines) + "\n"


def main(argv):
    value = lambda name: argv[argv.index(name) + 1] if name in argv else None
    plan = json.loads(Path(value("--plan")).read_text())
    needs = json.loads(Path(value("--needs")).read_text()) if value("--needs") else {}
    run_url, commit, event = value("--run-url") or "", value("--commit") or "", value("--event") or ""
    result = collect(plan, load_outcomes(value("--results")), needs, run_url, commit, event)
    out = Path(value("--out"))
    out.mkdir(parents=True, exist_ok=True)
    meta = {"run_url": run_url, "commit": commit, "event": event, "verdict": result["verdict"]}
    (out / "nightly-results.json").write_text(json.dumps(dict(meta, problems=result["problems"], counts=result["counts"],
                                                              tests=result["rows"]), indent=1))
    (out / "nightly-timings.json").write_text(json.dumps(timings(result["rows"], run_url, commit), indent=1))
    (out / "failures.json").write_text(json.dumps(dict(meta, failures=result["failures"]), indent=1))
    (out / "summary.md").write_text(summary(plan, result))
    print(f"nightly verdict: {result['verdict']}; {len(result['failures'])} failure record(s); problems: {result['problems'] or 'none'}")
    if "--verdict" in argv and result["verdict"] != "green":
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
