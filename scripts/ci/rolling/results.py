#!/usr/bin/env python3
"""Turn one rolling (or probe) job's raw results into a small outcome record the Linux jobs can trust in shape.

Runs on the Mac job, at the end, whatever happened. The record holds keys (see common.py), bounded failure messages,
and whether the job produced a usable result at all. Only this record crosses to the triage and filing jobs; the
raw xcresult and logs stay in the same artifacts ci.yml already uploads.

  results.py tests --kind ui|hosted|ipad --name NAME --selection "FLAGS" --tests-json PATH --run-outcome OUTCOME --out PATH
  results.py swift --log PATH --vendor O --swift-test O --ratchet O --icon-hold O --framebriar O --out PATH
  results.py lanes --name NAME --lane KEY=OUTCOME [--lane ...] --out PATH

An OUTCOME is a step's `steps.<id>.outcome`: success, failure, cancelled or skipped (empty when it never ran).
A record is "complete" only when every step that decides the verdict ran to success or failure. An incomplete record
is never read as a pass or as a breakage: its work is carried to the next run and the job is reported as infra.
"""
import argparse
import importlib.util
import json
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

DECIDED = ("success", "failure")
MESSAGE_LIMIT = 1500


def identifier(name):
    """An XCTest or Swift Testing case name reduced to an identifier: `testFoo()` -> testFoo, `a(b:c:)` -> a."""
    name = (name or "").split("(")[0].strip()
    return re.sub(r"[^A-Za-z0-9_]", "_", name) or "unnamed"


def messages(node):
    found = []

    def walk(item):
        if item.get("nodeType") == "Failure Message":
            found.append(item.get("name", ""))
        for child in item.get("children", []):
            walk(child)

    walk(node)
    # The same message per retry is noise; keep the distinct ones in order.
    return "\n".join(dict.fromkeys(found))[:MESSAGE_LIMIT]


def cases(tests_json):
    """(bundle, suite, method, case node) for every test case in an xcresulttool `tests` document."""
    out = []

    def walk(node, bundle=None, suite=None):
        kind = node.get("nodeType")
        if kind in ("Unit test bundle", "UI test bundle"):
            bundle = node.get("name")
        elif kind == "Test Suite":
            suite = node.get("name")
        elif kind == "Test Case":
            out.append((bundle, suite, identifier(node.get("name") or node.get("nodeIdentifier", "").split("/")[-1]), node))
            return
        for child in node.get("children", []):
            walk(child, bundle, suite)

    for node in tests_json.get("testNodes", []):
        walk(node)
    return out


def case_key(kind, bundle, suite, method):
    selector = f"{identifier(suite)}/{method}"
    if kind == "ipad":
        return f"ipad:{bundle}/{selector}"
    if kind == "hosted" or bundle == common.UNIT_TARGET:
        return f"hosted:{selector}"
    return f"ui:{selector}"


def load_verify_selection():
    spec = importlib.util.spec_from_file_location("verify_selection", common.CI_DIR / "verify_selection.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


NO_RESULT = re.compile(r"^(\w+)/(\w+)/(\w+) was selected but produced no result$")


def tests_outcome(kind, name, selection, tests_json, run_outcome, root=common.ROOT):
    record = {"job": name, "kind": kind, "complete": False, "failed": {}, "retried": [], "no_result": [], "notes": []}
    if tests_json is None:
        record["notes"].append(f"no test results (run step: {run_outcome or 'did not run'})")
        return record
    failed_cases = 0
    for bundle, suite, method, node in cases(tests_json):
        key = case_key(kind, bundle, suite, method)
        if not common.valid_key(key):
            record["notes"].append("a test name could not be reduced to a key")
            continue
        repetitions = [c.get("result") for c in node.get("children", []) if c.get("nodeType") == "Repetition"]
        if node.get("result") == "Failed":
            failed_cases += 1
            record["failed"][key] = messages(node)
        elif node.get("result") == "Passed" and "Failed" in repetitions:
            record["retried"].append(key)
    for issue in load_verify_selection().problems(selection, tests_json, root):
        match = NO_RESULT.match(issue)
        if match:
            bundle = match[1]
            key = case_key(kind, bundle, match[2], match[3])
            if common.valid_key(key):
                record["no_result"].append(key)
        else:
            record["notes"].append(common.neutralize(issue, 300))
    plan_result = next((n.get("result") for n in tests_json.get("testNodes", [])), None)
    if plan_result == "Failed" and not failed_cases and not record["no_result"]:
        # The run failed with no test to blame (a crash before any case, a lost simulator): not a breakage verdict.
        record["notes"].append("the run failed without a failing test case")
        return record
    record["complete"] = run_outcome in DECIDED or bool(failed_cases)
    record["retried"].sort()
    record["no_result"].sort()
    return record


SWIFT_TESTING = re.compile(r"✘ Test (?!run with )(.+?) failed after [0-9.]+ seconds")
SWIFT_ISSUE = re.compile(r"✘ Test (.+?) recorded an issue at (.*)$")
XCTEST = re.compile(r"Test Case '-\[([A-Za-z0-9_.]+) ([A-Za-z0-9_]+)\]' failed")
TIMESTAMP = re.compile(r"^\d{4}-\d\d-\d\dT[0-9:.]+Z ")


def swift_failures(log_text):
    """{key: message} for failing tests in a `swift test` log (Swift Testing and XCTest lines)."""
    failed, notes = {}, {}
    for raw in log_text.splitlines():
        line = TIMESTAMP.sub("", raw)
        issue = SWIFT_ISSUE.search(line)
        if issue:
            notes.setdefault(identifier(issue[1]), []).append(issue[2])
            continue
        match = SWIFT_TESTING.search(line)
        if match:
            failed[f"swift:{identifier(match[1])}"] = identifier(match[1])
            continue
        match = XCTEST.search(line)
        if match:
            failed[f"swift:{match[1]}/{match[2]}"] = match[2]
    return {key: "\n".join(dict.fromkeys(notes.get(name, [])))[:MESSAGE_LIMIT]
            for key, name in failed.items() if common.valid_key(key)}


def swift_outcome(log_text, vendor, swift_test, ratchet, icon_hold, framebriar):
    record = {"job": "Rolling Swift packages", "kind": "swift", "complete": True, "failed": {}, "retried": [],
              "no_result": [], "notes": []}
    if vendor == "failure":
        record["failed"]["lane:vendor-check"] = ""
    if swift_test == "failure":
        tests = swift_failures(log_text or "")
        record["failed"].update(tests or {"lane:swift-test": ""})
    if ratchet == "failure":
        record["failed"]["lane:coverage-ratchet"] = ""
    elif swift_test == "success" and ratchet not in DECIDED:
        record["complete"] = False
        record["notes"].append(f"coverage ratchet did not run ({ratchet or 'never started'})")
    for key, outcome in (("lane:icon-hold", icon_hold), ("lane:framebriar-tests", framebriar)):
        if outcome == "failure":
            record["failed"][key] = ""
        elif outcome not in DECIDED:
            record["complete"] = False
            record["notes"].append(f"{key} did not run ({outcome or 'never started'})")
    if swift_test not in DECIDED or vendor not in DECIDED:
        record["complete"] = False
        record["notes"].append(f"swift test: {swift_test or 'never started'}; vendor check: {vendor or 'never started'}")
    return record


def lanes_outcome(name, lanes):
    record = {"job": name, "kind": "lanes", "complete": True, "failed": {}, "retried": [], "no_result": [], "notes": []}
    for key, outcome in lanes:
        if not common.valid_key(key):
            raise SystemExit(f"Unknown lane key {key}")
        if outcome == "failure":
            record["failed"][key] = ""
        elif outcome != "success":
            record["complete"] = False
            record["notes"].append(f"{key}: {outcome or 'never started'}")
    return record


def main(argv=None):
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="mode", required=True)
    tests = sub.add_parser("tests")
    tests.add_argument("--kind", choices=("ui", "hosted", "ipad"), required=True)
    tests.add_argument("--name", required=True)
    tests.add_argument("--selection", required=True)
    tests.add_argument("--tests-json", required=True)
    tests.add_argument("--run-outcome", default="")
    tests.add_argument("--out", required=True)
    swift = sub.add_parser("swift")
    swift.add_argument("--log", required=True)
    for step in ("vendor", "swift-test", "ratchet", "icon-hold", "framebriar"):
        swift.add_argument(f"--{step}", default="")
    swift.add_argument("--out", required=True)
    lanes = sub.add_parser("lanes")
    lanes.add_argument("--name", required=True)
    lanes.add_argument("--lane", action="append", default=[])
    lanes.add_argument("--out", required=True)
    args = parser.parse_args(argv)
    if args.mode == "tests":
        record = tests_outcome(args.kind, args.name, args.selection, common.load_json(args.tests_json), args.run_outcome)
    elif args.mode == "swift":
        log = Path(args.log).read_text(errors="replace") if Path(args.log).is_file() else ""
        record = swift_outcome(log, args.vendor, args.swift_test, args.ratchet, args.icon_hold, args.framebriar)
    else:
        record = lanes_outcome(args.name, [tuple(item.split("=", 1)) if "=" in item else (item, "") for item in args.lane])
    common.write_json(args.out, record)
    print(f"{record['job']}: complete={record['complete']}, failed={sorted(record['failed'])}, "
          f"retried={record['retried']}, no result={record['no_result']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
