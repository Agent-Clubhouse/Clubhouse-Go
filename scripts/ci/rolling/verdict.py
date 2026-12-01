#!/usr/bin/env python3
"""Decide a rolling run from its plan and the outcome records of its Mac jobs (Linux, after every job).

  green       every planned job produced a complete result and nothing failed
  red         at least one test or deterministic lane failed (keys in `failed`)
  incomplete  nothing failed, but at least one job produced no usable result (timeout, runner or simulator loss)
  docs-only   the range changed only files no build reads

The run *covers* its range only when every planned job was complete (red or green). A run that doesn't cover is
re-planned from the same base by the next run, so its work is never dropped. A job blocked by a failed build is not
infra; it is red through `lane:build-for-testing`.

Writes verdict.json (the next run's state) and the keys to bisect: new failures that a probe can re-run, at most
MAX_BISECT_KEYS, longest-known failures first. Keys that already failed in the last covered run are "still failing",
not new breakages, and are not bisected again.

Usage: verdict.py --plan rolling-plan.json --outcomes DIR --needs JSON --out verdict.json
"""
import argparse
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

MAX_BISECT_KEYS = 6
INFRA_FILE_STREAK = 2  # file an infra issue only when the same kind of job is unusable in consecutive runs


def expected_jobs(plan):
    """[(slug, outcome file stem, needs-job, matrix entry or None)] for every Mac job the plan asked for."""
    lanes = plan.get("lanes", {})
    jobs = []
    if lanes.get("swift"):
        jobs.append(("swift", "outcome-swift", "swift-packages", None))
    if lanes.get("build"):
        jobs.append(("build", "outcome-build", "build", None))
    if lanes.get("release"):
        jobs.append(("release", "outcome-release", "release-build", None))
    for entry in plan.get("matrix", {}).get("include", []):
        jobs.append((entry["kind"], f"outcome-tests-{entry['index']}", "tests", entry))
    return jobs


def selectors_of(entry):
    prefix = f"-only-testing:{common.UI_TARGET}/"
    return [flag[len(prefix):] for flag in entry["selection"].split() if flag.startswith(prefix)]


def decide(plan, records, needs):
    """The verdict as data. `records` maps outcome stem -> record (missing when the job never wrote one)."""
    previous = plan.get("previous") or {}
    failed, incomplete, retried, notes = {}, [], set(), []
    build_failed = False
    for slug, stem, need, entry in expected_jobs(plan):
        record = records.get(stem)
        if slug == "build" and record and "lane:build-for-testing" in record.get("failed", {}):
            build_failed = True
        if record is None or not record.get("complete"):
            if entry is not None and build_failed:
                notes.append(f"{entry['name']}: not run, the build failed")
                continue
            if record:
                failed.update({k: v for k, v in record.get("failed", {}).items() if common.valid_key(k)})
            reason = "; ".join(record.get("notes", [])) if record else f"no result (job {needs.get(need, {}).get('result', 'unknown')})"
            incomplete.append({"key": f"infra:{slug}", "job": entry["name"] if entry else need, "reason": reason[:300],
                               "carry": selectors_of(entry) if entry and entry["kind"] == "ui" else []})
            continue
        for key, message in record.get("failed", {}).items():
            if common.valid_key(key):
                failed[key] = message
        for key in record.get("no_result", []):
            if common.valid_key(key):
                failed.setdefault(key, "Selected but produced no result.")
        retried |= {k for k in record.get("retried", []) if common.valid_key(k)}
    blocked = build_failed and any(entry is not None for _, _, _, entry in expected_jobs(plan))
    complete = not incomplete and not blocked
    result = "red" if failed else ("incomplete" if not complete else "green")
    known = set(previous.get("outstanding", []))
    new = sorted(k for k in failed if k not in known)
    still = sorted(k for k in failed if k in known)
    recovered = sorted(k for k in known if k not in failed and complete)
    streak_before = plan.get("infra_streak") or {}
    streak = {}
    for item in incomplete:
        streak[item["key"]] = streak_before.get(item["key"], 0) + 1
    bisect = [k for k in new if common.kind_of(k) in common.BISECTABLE][:MAX_BISECT_KEYS]
    verdict = {
        "run_id": plan.get("run_id"), "started_at": plan.get("started_at"), "head": plan["head"], "base": plan.get("base"),
        "commits": plan.get("commits", []), "result": result, "covered": complete,
        "last_green": plan["head"] if result == "green" else plan.get("last_green"),
        "failed": dict(sorted(failed.items())), "new": new, "still_failing": still, "recovered": recovered,
        "retried": sorted(retried), "incomplete": incomplete, "notes": notes,
        "outstanding": sorted(failed),
        "carried": {"ui": sorted(set(plan.get("carry", {}).get("ui", []))
                                 | {s for item in incomplete for s in item["carry"]}),
                    "release": any(item["key"] == "infra:release" for item in incomplete), "ipad": False},
        "infra_streak": streak,
        "file_infra": sorted(k for k, n in streak.items() if n >= INFRA_FILE_STREAK),
        "bisect": bisect,
        "not_bisected": sorted(set(new) - set(bisect)),
    }
    if not verdict["last_green"]:
        verdict.pop("last_green")
    return verdict


def report(verdict):
    lines = ["## Rolling run verdict", "", f"**{verdict['result']}** at `{verdict['head'][:12]}` "
             f"({len(verdict['commits'])} commit(s); {'covers' if verdict['covered'] else 'does not cover'} the range)", ""]
    if verdict["new"]:
        lines += ["New failures:", ""] + [f"- `{k}`" for k in verdict["new"]] + [""]
    if verdict["still_failing"]:
        lines += ["Still failing from the last covered run:", ""] + [f"- `{k}`" for k in verdict["still_failing"]] + [""]
    if verdict["recovered"]:
        lines += ["Passing again:", ""] + [f"- `{k}`" for k in verdict["recovered"]] + [""]
    if verdict["incomplete"]:
        lines += ["No usable result (infra; work carried to the next run):", ""]
        lines += [f"- {item['job']}: {common.neutralize(item['reason'], 300)}" for item in verdict["incomplete"]] + [""]
    if verdict["retried"]:
        lines += [f"Passed only on a retry (flake candidates for #659): {', '.join(f'`{k}`' for k in verdict['retried'])}", ""]
    if verdict["bisect"]:
        lines += [f"Bisecting: {', '.join(f'`{k}`' for k in verdict['bisect'])}"]
    if verdict["not_bisected"]:
        lines += [f"Not bisected (iPad, infra, or over the {MAX_BISECT_KEYS}-key bound): "
                  f"{', '.join(f'`{k}`' for k in verdict['not_bisected'])}"]
    return lines


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--plan", required=True)
    parser.add_argument("--outcomes", required=True)
    parser.add_argument("--needs", default="{}")
    parser.add_argument("--out", required=True)
    args = parser.parse_args(argv)
    plan = common.load_json(args.plan)
    if not plan or not common.SHA.match(plan.get("head", "")):
        raise SystemExit("No usable rolling plan")
    records = {}
    for path in Path(args.outcomes).rglob("outcome-*.json"):
        record = common.load_json(path)
        if isinstance(record, dict):
            records[path.stem] = record
    needs = common.load_json(args.needs) if Path(args.needs).is_file() else {}
    verdict = decide(plan, records, needs or {})
    common.write_json(args.out, verdict)
    common.summary(report(verdict))
    common.set_output("result", verdict["result"])
    common.set_output("file", "true" if verdict["new"] or verdict["still_failing"] or verdict["recovered"]
                      or verdict["file_infra"] else "false")
    common.set_output("bisect", "true" if verdict["bisect"] else "false")
    return 0


if __name__ == "__main__":
    sys.exit(main())
