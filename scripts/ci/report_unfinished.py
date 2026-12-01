#!/usr/bin/env python3
"""After a test step ends without finishing (its deadline, or a crash), name what it was doing and what never ran.

Reads the xcodebuild log (written line by line through tee, so it survives the kill even when the result bundle
doesn't) and the step's selection flags. Reports, as annotations and in the job summary:
- the test that had started and not finished (the one the deadline caught);
- every planned test method that never started, from the selection and the test sources.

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


def classes(root, bundle):
    directory = root / verify_selection.SOURCES.get(bundle, "")
    found = set()
    for source in directory.glob("*.swift"):
        found.update(re.findall(r"\bclass\s+(\w+)\s*:", verify_selection.code_only(source.read_text(errors="replace"))))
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
    never = sorted(planned(selection, root) - started)
    lines = []
    if open_case:
        lines.append(f"::error::The test step ended while {open_case} was running")
    if never:
        lines.append(f"::error::{len(never)} planned test(s) never started: " + ", ".join(never[:SHOWN])
                     + (f" and {len(never) - SHOWN} more" if len(never) > SHOWN else ""))
    lines.append(f"Started {len(started)}, finished {len(finished)}, never started {len(never)}")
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
