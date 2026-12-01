#!/usr/bin/env python3
"""Reduce one nightly job's `xcresulttool get test-results tests` document to per-test outcomes (issue #665).

Runs on the Mac job after xcodebuild, before the existing checks, so a job that fails its checks (or whose checks are
skipped) still leaves its outcomes for the collector. The input is test output and is treated as data only: names are
kept as strings, nothing is evaluated or interpolated.

Output: {"job": ..., "kind": ..., "planned": [...], "cases": [{"bundle", "suite", "method", "result", "attempts":
[{"result", "seconds"}], "seconds", "first_attempt_seconds"}]}. `result` is the case's final result as Xcode reports it
(Passed, Failed, Skipped, Expected Failure); `attempts` lists every repetition, or the case itself when it ran once.

Usage: shard_results.py TESTS_JSON --job NAME --kind ui|quarantine|hosted-iphone|hosted-ipad --key KEY --selection "FLAGS"
       --out FILE      (KEY: ui:<shard index>, quarantine, hosted-iphone or hosted-ipad)
"""
import json
from pathlib import Path
import sys

KINDS = ("ui", "quarantine", "hosted-iphone", "hosted-ipad")


def cases(node, bundle=None, suite=None):
    kind = node.get("nodeType")
    if kind in ("Unit test bundle", "UI test bundle"):
        bundle = node.get("name")
    elif kind == "Test Suite":
        suite = node.get("name")
    elif kind == "Test Case":
        yield bundle, suite, node
        return
    for child in node.get("children", []):
        yield from cases(child, bundle, suite)


def messages(node, limit=3, length=400):
    """Up to `limit` failure messages under a case or attempt, truncated. Test output: data only."""
    found = []
    for child in node.get("children", []):
        if child.get("nodeType") == "Failure Message":
            found.append(str(child.get("name", ""))[:length])
        elif child.get("nodeType") == "Repetition":
            found += messages(child, limit, length)
    return found[:limit]


def outcome(bundle, suite, node):
    seconds = float(node.get("durationInSeconds") or 0)
    repetitions = [c for c in node.get("children", []) if c.get("nodeType") == "Repetition"]
    attempts = [{"result": r.get("result"), "seconds": round(float(r.get("durationInSeconds") or 0), 3)} for r in repetitions]
    if not attempts:
        attempts = [{"result": node.get("result"), "seconds": round(seconds, 3)}]
    return {
        "bundle": bundle,
        "suite": suite,
        "method": (node.get("name") or node.get("nodeIdentifier", "").split("/")[-1]).removesuffix("()"),
        "result": node.get("result"),
        "attempts": attempts,
        "seconds": round(sum(a["seconds"] for a in attempts), 3),
        "first_attempt_seconds": attempts[0]["seconds"],
        "failures": messages(node),
    }


def reduce(tests, job, kind, selection, key=None):
    if kind not in KINDS:
        raise SystemExit(f"unknown job kind {kind!r}")
    found = [outcome(b, s, n) for root in tests.get("testNodes", []) for b, s, n in cases(root)]
    planned = [flag.split(":", 1)[1] for flag in selection.split() if flag.startswith("-only-testing:")]
    return {"job": job, "kind": kind, "key": key or kind, "planned": planned, "cases": found}


def main(argv):
    value = lambda name: argv[argv.index(name) + 1] if name in argv else None
    source = Path(argv[0])
    try:
        tests = json.loads(source.read_text())
    except (OSError, ValueError):
        tests = {}   # no result bundle (the run failed before testing); the collector reports every planned selector
    result = reduce(tests, value("--job") or "", value("--kind") or "", value("--selection") or "", value("--key"))
    Path(value("--out")).write_text(json.dumps(result, indent=1))
    print(f"{result['job']}: {len(result['cases'])} test case result(s) recorded for the nightly collector")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
