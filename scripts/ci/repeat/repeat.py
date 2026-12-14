#!/usr/bin/env python3
"""Plan and report a flake-investigation run (.github/workflows/ci-repeat.yml, docs/ci-flake-repeat.md, #1096).

Usage:
  repeat.py plan --tests "<names>" --iterations N [--root DIR]
      Names are separated by spaces, commas or newlines: `Class` or `Class/testMethod` (UI tests), or either one
      prefixed `ClubhouseGoTests/` (hosted unit tests). Prints `selection=<-only-testing flags>` and `iterations=N`
      for $GITHUB_OUTPUT. A name the sources don't declare fails here, on Linux, before any macOS runner starts.
  repeat.py report <tests.json> --selection "<flags>" --iterations N [--until-failure] [--root DIR]
      Prints one row per test (runs, passed, failed, skipped) and fails if any run failed, a selected test has no
      result, or (without --until-failure) a test ran fewer than N times.
"""
import argparse
import json
import os
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import verify_selection  # noqa: E402

UI = "ClubhouseGoUITests"
UNIT = "ClubhouseGoTests"
MAX_ITERATIONS = 100
NAME = re.compile(r"^[A-Za-z_]\w*$")


class PlanError(Exception):
    pass


def declares_type(root, bundle, name):
    """Whether the bundle declares this type at all (a Swift Testing suite has no `test…` methods to list)."""
    header = re.compile(rf"\b(?:struct|class|enum|actor)\s+{re.escape(name)}\b")
    directory = root / verify_selection.SOURCES[bundle]
    return any(header.search(verify_selection.code_only(path.read_text(errors="replace")))
               for path in directory.glob("*.swift"))


def selector(name, root):
    """`Class[/method]`, optionally bundle-prefixed, as a checked `-only-testing:` flag."""
    parts = name.strip().removesuffix("()").split("/")
    bundle = UI
    if parts[0] in (UI, UNIT):
        bundle, parts = parts[0], parts[1:]
    if not 1 <= len(parts) <= 2 or not all(NAME.match(part) for part in parts):
        raise PlanError(f"`{name}` is not `Class` or `Class/testMethod`")
    suite, method = parts[0], parts[1] if len(parts) == 2 else None
    methods = verify_selection.declared(root, bundle, suite)
    if not methods:
        if bundle == UNIT and declares_type(root, bundle, suite):
            return f"-only-testing:{'/'.join([bundle, *parts])}"  # Swift Testing: xcodebuild checks the method
        raise PlanError(f"{bundle} declares no test class `{suite}`")
    if method and method not in methods:
        raise PlanError(f"{bundle}/{suite} declares no `{method}`")
    return f"-only-testing:{'/'.join([bundle, *parts])}"


def plan(tests, iterations, root):
    names = [name for name in re.split(r"[\s,]+", tests) if name]
    if not names:
        raise PlanError("no tests were given")
    if not re.fullmatch(r"\d+", iterations.strip()) or not 1 <= int(iterations) <= MAX_ITERATIONS:
        raise PlanError(f"iterations must be a whole number from 1 to {MAX_ITERATIONS}, not `{iterations}`")
    flags = list(dict.fromkeys(selector(name, root) for name in names))
    return " ".join(flags), int(iterations)


def outcomes(tests_json):
    """{(bundle, suite, method): [result of each run]}."""
    found = {}

    def walk(node, bundle=None, suite=None):
        kind = node.get("nodeType", "")
        if kind.endswith("test bundle"):
            bundle = node.get("name")
        elif kind == "Test Suite":
            suite = node.get("name")
        elif kind == "Test Case":
            method = (node.get("name") or node.get("nodeIdentifier", "").split("/")[-1]).removesuffix("()")
            runs = [c.get("result") for c in node.get("children", []) if c.get("nodeType") == "Repetition"]
            found.setdefault((bundle, suite, method), []).extend(runs or [node.get("result")])
            return
        for child in node.get("children", []):
            walk(child, bundle, suite)

    for node in tests_json.get("testNodes", []):
        walk(node)
    return found


def expected(selection, root):
    """The selected XCTest methods, and the whole classes whose methods can't be listed from source."""
    methods, suites = [], []
    for flag in selection.split():
        parts = flag.split(":", 1)[1].split("/")
        bundle, suite = parts[0], parts[1]
        declared = verify_selection.declared(root, bundle, suite)
        if len(parts) == 3:
            methods.append((bundle, suite, parts[2]))
        elif declared:
            methods += [(bundle, suite, name) for name in sorted(declared)]
        else:
            suites.append((bundle, suite))
    return list(dict.fromkeys(methods)), suites


def report(tests_json, selection, iterations, until_failure, root):
    """(markdown lines, problems)."""
    found = outcomes(tests_json)
    methods, suites = expected(selection, root)
    problems = []
    for bundle, suite, method in methods:
        if (bundle, suite, method) not in found:
            problems.append(f"{bundle}/{suite}/{method} was selected but produced no result")
    for bundle, suite in suites:
        if not any(key[:2] == (bundle, suite) for key in found):
            problems.append(f"{bundle}/{suite} was selected but produced no result")
    any_failed = any("Failed" in runs for runs in found.values())
    lines = ["| Test | Runs | Passed | Failed | Skipped |", "| --- | ---: | ---: | ---: | ---: |"]
    for (bundle, suite, method), runs in sorted(found.items()):
        name = f"{bundle}/{suite}/{method}"
        passed = sum(result in ("Passed", "Expected Failure") for result in runs)
        failed, skipped = runs.count("Failed"), runs.count("Skipped")
        lines.append(f"| `{name}` | {len(runs)} | {passed} | {failed} | {skipped} |")
        if failed:
            problems.append(f"{name} failed {failed} of {len(runs)} runs")
        elif passed + skipped != len(runs):
            problems.append(f"{name} has a run with no pass, failure or skip")
        # A skipped test runs once; run-until-failure stops early only after a failure.
        elif len(runs) < iterations and not skipped and not (until_failure and any_failed):
            problems.append(f"{name} ran {len(runs)} of {iterations} times")
    if not found:
        problems.append("the result bundle holds no test result")
    return lines, problems


def main(argv):
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    planning = commands.add_parser("plan")
    planning.add_argument("--tests", required=True)
    planning.add_argument("--iterations", required=True)
    reporting = commands.add_parser("report")
    reporting.add_argument("tests_json")
    reporting.add_argument("--selection", required=True)
    reporting.add_argument("--iterations", type=int, required=True)
    reporting.add_argument("--until-failure", action="store_true")
    for sub in (planning, reporting):
        sub.add_argument("--root", default=str(Path(__file__).resolve().parents[3]))
    args = parser.parse_args(argv)
    root = Path(args.root).resolve()

    if args.command == "plan":
        try:
            selection, iterations = plan(args.tests, args.iterations, root)
        except PlanError as error:
            print(f"::error::{error}", file=sys.stderr)
            return 1
        print(f"selection={selection}")
        print(f"iterations={iterations}")
        return 0

    try:
        tests_json = json.loads(Path(args.tests_json).read_text())
    except (OSError, ValueError) as error:
        print(f"::error::No readable test details ({error}); see the xcodebuild log")
        return 1
    lines, problems = report(tests_json, args.selection, args.iterations, args.until_failure, root)
    print("\n".join(lines))
    for problem in problems:
        print(f"::error::{problem}")
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as output:
            output.write("\n".join([f"### Repeat results ({args.iterations} iterations)", "", *lines, ""]
                                   + [f"- {problem}" for problem in problems]) + "\n")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
