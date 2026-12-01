#!/usr/bin/env python3
"""Turn a nightly run's outcomes into calls to #659's shared filer, scripts/ci/flake_filing.py (thin adapter, #665).

The shared helper (lane B, not this lane) owns issue keying, titles, labels, dedupe, reopen and close. This adapter
owns only what the interface leaves to its caller: classification, counting consecutive complete green nights, the
protected and quarantined flags, the failure excerpt and the evidence. It never copies or edits the helper, and it
imports the helper only when the tested commit has it.

DRY RUN ONLY: every call passes dry_run=True, so it reads issues and returns the planned change but never writes, and
its job takes no concurrency group. Applying, when enabled, follows #659's serialisation contract: the job takes the
helper's FILING_CONCURRENCY_GROUP ("ci-flake-filing") with `cancel-in-progress: false` and `queue: max`, and the calls
below already run one at a time. With or without the helper, every record, filed or not, is
kept in the output (an artifact), so no failure evidence is dropped.

Which tests it passes to the helper:
- tonight's `failed` and `passed-on-retry` tests: classification `slow-flaky` when an attempt exceeded the execution
  time allowance, `flaky` when it passed on a retry, otherwise `hard-red`;
- tonight's passing tests that failed on any night in the history window, with their consecutive complete green nights
  (the helper closes an unquarantined issue at 3 and writes nothing for 1 or 2).
`missing-result` records (a shard that timed out or crashed) are job-level, not one test's failure: they are kept in
the output with the reason, not filed per test.

Usage: file_failures.py --results NIGHTLY_RESULTS --history DIR --repo OWNER/REPO --run-id ID --out FILE
       (DIR holds earlier nights as NN-*/nightly-results.json, NN = 00 for the most recent)
"""
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[3]
ALLOWANCE = "execution time allowance"


def load_history(directory):
    """Earlier nights' {selector: status}, most recent first. Only complete nights (with a verdict) count."""
    nights = []
    for path in sorted(Path(directory).glob("*/nightly-results.json")) if directory else []:
        try:
            data = json.loads(path.read_text())
        except ValueError:
            continue
        if data.get("verdict") in ("green", "red"):
            nights.append({"commit": data.get("commit"), "run_url": data.get("run_url"),
                           "status": {row["selector"]: row["status"] for row in data.get("tests", [])}})
    return nights


def classification(row):
    if any(ALLOWANCE in message for message in row.get("failures", [])):
        return "slow-flaky"
    return "flaky" if row["status"] == "passed-on-retry" else "hard-red"


def consecutive_green(selector, tonight, history):
    if tonight != "passed":
        return 0
    count = 1
    for night in history:
        if night["status"].get(selector) != "passed":
            break
        count += 1
    return count


def last_green(selector, history):
    return next((night for night in history if night["status"].get(selector) == "passed"), None)


def evidence(row, run_url, commit, history):
    green = last_green(row["selector"], history)
    attempts = ", ".join(f"{a.get('result')} ({a.get('seconds')} s)" for a in row.get("attempts", [])) or "none"
    lines = [f"- Nightly run: {run_url} (commit `{commit}`)", f"- Job: {row.get('job')}", f"- Attempts: {attempts}",
             f"- Last green nightly: {green['run_url']} (commit `{green['commit']}`)" if green else
             f"- Last green nightly: none in the last {len(history)} night(s)"]
    return "\n".join(lines)


def requests(results, history, run_id):
    """(calls, not_filed): keyword arguments for file_test_issue, and records kept but not filed, with reasons."""
    run_url, commit = results.get("run_url", ""), results.get("commit", "")
    recently_failed = {s for night in history for s, status in night["status"].items()
                       if status in ("failed", "passed-on-retry")}
    calls, not_filed = [], []
    for row in results.get("tests", []):
        bundle, test_id = row["selector"].split("/", 1)
        common = {"test_id": test_id, "bundle": bundle, "run_id": run_id, "job_id": None,
                  "quarantined": bool(row.get("quarantined")), "protected": bool(row.get("protected")), "dry_run": True}
        if row["status"] in ("failed", "passed-on-retry"):
            calls.append(dict(common, failure_excerpt="\n".join(row.get("failures", []))[:2000],
                              classification=classification(row), consecutive_green=0,
                              evidence=evidence(row, run_url, commit, history)))
        elif row["status"] == "passed" and row["selector"] in recently_failed:
            earlier = next(night["status"][row["selector"]] for night in history
                           if night["status"].get(row["selector"]) in ("failed", "passed-on-retry"))
            calls.append(dict(common, failure_excerpt="", consecutive_green=consecutive_green(row["selector"], "passed", history),
                              classification="flaky" if earlier == "passed-on-retry" else "hard-red",
                              evidence=evidence(row, run_url, commit, history)))
    return calls, not_filed


def missing(failures):
    return [dict(f, reason="no result: the job timed out, crashed or was cancelled; reported at job level, not filed per test")
            for f in failures.get("failures", []) if f.get("status") == "missing-result"]


def load_helper(root=ROOT):
    """#659's shared helper from the tested commit, or None when it has not landed there."""
    path = root / "scripts/ci/flake_filing.py"
    if not path.exists():
        return None
    sys.path.insert(0, str(path.parent))
    import flake_filing  # noqa: E402  (lane B's module; read and called, never edited)
    return flake_filing


def run(results, failures, history, repo, run_id, helper):
    calls, not_filed = requests(results, history, run_id)
    not_filed += missing(failures)
    planned = []
    if helper is not None:
        api = helper.GitHub(repo)
        for call in calls:
            try:
                planned.append({"input": call, "planned": helper.file_test_issue(api, **call)})
            except Exception as error:  # a read failure must not lose the record
                planned.append({"input": call, "error": f"{type(error).__name__}: {error}"})
    else:
        planned = [{"input": call, "planned": None} for call in calls]
    return {"dry_run": True, "helper": "scripts/ci/flake_filing.py" if helper else None,
            "concurrency_group": getattr(helper, "FILING_CONCURRENCY_GROUP", None) if helper else None,
            "queued": planned, "not_filed": not_filed}


def summary(output):
    lines = ["## Nightly issue filing (dry run)", "",
             f"Helper: {'#659 shared filer, dry run' if output['helper'] else 'not on this commit (#676 not landed); calls queued below'}.",
             f"Calls: {len(output['queued'])}; records kept but not filed: {len(output['not_filed'])}.", ""]
    for item in output["queued"][:100]:
        call = item["input"]
        action = (item.get("planned") or {}).get("action", "queued") if not item.get("error") else f"error: {item['error']}"
        lines.append(f"- `{call['bundle']}/{call['test_id']}` {call['classification']}, green {call['consecutive_green']}"
                     f"{', quarantined' if call['quarantined'] else ''}{', PROTECTED' if call['protected'] else ''}: {action}")
    return "\n".join(lines) + "\n"


def main(argv):
    value = lambda name: argv[argv.index(name) + 1] if name in argv else None
    results_dir = Path(value("--results"))
    results = json.loads((results_dir / "nightly-results.json").read_text())
    failures = json.loads((results_dir / "failures.json").read_text())
    output = run(results, failures, load_history(value("--history")), value("--repo"), int(value("--run-id") or 0), load_helper())
    Path(value("--out")).write_text(json.dumps(output, indent=1))
    if value("--summary"):
        with open(value("--summary"), "a") as handle:
            handle.write(summary(output))
    print(f"dry run: {len(output['queued'])} filing call(s), {len(output['not_filed'])} record(s) kept but not filed")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
