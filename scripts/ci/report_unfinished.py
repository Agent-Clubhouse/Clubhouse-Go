#!/usr/bin/env python3
"""After a test step ends without finishing (its deadline, or a crash), name what it was doing and what never ran.

Reads the xcodebuild log (written line by line through tee, so it survives the kill even when the result bundle
doesn't) and the step's selection flags. Reports, as annotations and in the job summary:
- the test that had started and not finished (the one the deadline caught), XCTest or Swift Testing;
- every planned XCTest method that never started, from the selection and the test sources;
- how far the Swift Testing run (which follows XCTest in the same bundle) got. Its tests are not XCTest methods, so
  they are counted from its own events rather than listed as never started (#975).

Usage: report_unfinished.py "<selection flags>" <xcodebuild log> [<source root>]
Exit status is 0: the test step has already failed; this only adds the evidence.
"""
import os
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import verify_selection  # noqa: E402

EVENT = re.compile(r"Test Case '-\[(\w+)\.(\w+) (\w+)\]' (started|passed|failed|skipped)")
SWIFT_EVENT = re.compile(r"(?:◇ Suite (\w+) started)|(?:[◇✔✘] Test (\w+)\([^)\n]*\) (started|passed after|failed after|skipped))")
SWIFT_RUN = re.compile(r"◇ Test run started|Test run with \d+ tests?")
SHOWN = 40


def progress(log_text):
    """(started, finished) sets of bundle/Class/method, and the last test that started without finishing."""
    started, finished, open_case = set(), set(), None
    for bundle, cls, method, event in EVENT.findall(log_text):
        test = f"{bundle}/{cls}/{method}"
        if event == "started":
            started.add(test); open_case = test
        else:
            finished.add(test)
            if open_case == test:
                open_case = None
    return started, finished, open_case


def swift_progress(log_text):
    """(run started, run finished, started, finished, Suite/test() in flight) for the Swift Testing run in the log."""
    suite, started, finished, open_case = None, 0, 0, None
    for match in SWIFT_EVENT.finditer(log_text):
        if match.group(1):
            suite = match.group(1)
            continue
        name = f"{suite}/{match.group(2)}()" if suite else f"{match.group(2)}()"
        if match.group(3) == "started":
            started += 1; open_case = name
        else:
            finished += 1
            if open_case == name:
                open_case = None
    markers = SWIFT_RUN.findall(log_text)
    run_started = any(marker.startswith("◇") for marker in markers)
    run_finished = any(marker.startswith("Test run with") for marker in markers)
    return run_started, run_finished, started, finished, open_case


def classes(root, bundle):
    directory = root / verify_selection.SOURCES.get(bundle, "")
    found = set()
    for source in directory.glob("*.swift"):
        text = verify_selection.code_only(source.read_text(errors="replace"))
        if text.lstrip().startswith("#if !DEBUG"):
            continue  # Release-only suites: the Debug test products that the hosted lanes run don't contain them.
        found.update(re.findall(r"\bclass\s+(\w+)\s*:", text))
    return found


def planned(selection, root):
    """Every bundle/Class/method the selection asks for, as far as the sources declare them."""
    only = [flag.split(":", 1)[1] for flag in selection.split() if flag.startswith("-only-testing:")]
    skip = {flag.split(":", 1)[1] for flag in selection.split() if flag.startswith("-skip-testing:")}
    tests = set()
    for selector in only:
        bundle, _, rest = selector.partition("/")
        suite, _, method = rest.partition("/")
        for cls in ([suite] if suite else sorted(classes(root, bundle))):
            declared = verify_selection.declared(root, bundle, cls) or {}
            for name in ([method] if method else sorted(declared)):
                tests.add(f"{bundle}/{cls}/{name}")
    return {t for t in tests if not any(t == s or t.startswith(s + "/") for s in skip)}


def report(selection, log_text, root):
    started, finished, open_case = progress(log_text)
    # A finished case started even when app output interleaved with, and so garbled, its "started" line.
    never = sorted(planned(selection, root) - started - finished)
    lines = []
    if open_case:
        lines.append(f"::error::The test step ended while {open_case} was running")
    swift_started, swift_finished, swift_count, swift_done, swift_open = swift_progress(log_text)
    if swift_open and not swift_finished:
        lines.append(f"::error::The test step ended while Swift Testing {swift_open} was running")
        open_case = open_case or f"Swift Testing {swift_open}"
    if never:
        lines.append(f"::error::{len(never)} planned XCTest method(s) never started: " + ", ".join(never[:SHOWN])
                     + (f" and {len(never) - SHOWN} more" if len(never) > SHOWN else ""))
    lines.append(f"XCTest: started {len(started)}, finished {len(finished)}, never started {len(never)}")
    if swift_started:
        state = "finished" if swift_finished else "cut short"
        lines.append(f"Swift Testing run {state}: started {swift_count}, finished {swift_done}")
    return lines, open_case, never


def main(argv):
    root = Path(argv[2]) if len(argv) > 2 else Path(__file__).resolve().parents[2]
    log = Path(argv[1])
    lines, open_case, never = report(argv[0], log.read_text(errors="replace") if log.exists() else "", root)
    for line in lines:
        print(line)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a") as out:
            out.write("### Unfinished test step\n\n")
            out.write(f"- In flight: `{open_case or 'none'}`\n- Never started: {len(never)}\n")
            out.writelines(f"  - `{test}`\n" for test in never[:SHOWN])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
