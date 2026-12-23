#!/usr/bin/env python3
"""Samples the hosted app while a test stalls, so a slow or failed run says what the app was doing.

usage: sample_stalls.py <xcodebuild log> <output folder>    (runs until terminated)

Most hosted runs hold one or two tests that take 10 to 100 seconds more than usual while the tests around them keep
their normal pace, and the log cannot tell a busy main thread from one that waits. When a running test has logged
nothing for QUIET seconds, this writes one sample of the app and the busiest processes to the output folder. It only
observes: it never fails the job, and it touches the app only during a stall.
"""

from __future__ import annotations

import re
import subprocess
import sys
import time
from pathlib import Path

QUIET = 10.0         # seconds without output before a running test counts as stalled; tests that time 5 s waits stay clear
PER_TEST = 3         # samples per test, QUIET seconds apart
PER_RUN = 24         # samples per job; one is about 1 MB at most
APP = "/ClubhouseGo.app/ClubhouseGo"
CASE = re.compile(r"Test Case '-\[\w+\.(\w+ \w+)\]' (started|passed|failed|skipped)")


def running_test(text: str) -> str | None:
    """The XCTest case that has started and not finished at the end of the log, as "Class method"."""
    last = None
    for match in CASE.finditer(text):
        last = match
    return last[1] if last and last[2] == "started" else None


def output_of(*command: str) -> str:
    try:
        return subprocess.run(command, capture_output=True, text=True, timeout=20).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


def app_process(processes: list[str]) -> str | None:
    """The simulator app's pid: the process whose own executable is the app, whatever its arguments."""
    for line in processes:
        fields = line.split()
        if len(fields) > 3 and fields[3].endswith(APP):
            return fields[0]
    return None


def stacks_of(app: str) -> str:
    """One second of the app's stacks, or why there are none. The stacks are taken at once, but on a busy runner naming
    them can take minutes. `-mayDie` would name them first, and so show whatever runs a minute later."""
    try:
        done = subprocess.run(("sample", app, "1", "-file", "/dev/stdout"), capture_output=True, timeout=180)
    except (OSError, subprocess.TimeoutExpired) as error:
        return f"No stacks.\n{error}"
    if b"Call graph" in done.stdout:
        return done.stdout.decode(errors="replace")
    return f"No stacks.\nexit {done.returncode}: {done.stderr.decode(errors='replace').strip()}"


def test_at_end_of(log: Path) -> str | None:
    with log.open("rb") as file:
        file.seek(max(0, log.stat().st_size - 200_000))
        return running_test(file.read().decode(errors="replace"))


def record(test: str, quiet: float, log: Path, destination: Path) -> None:
    began = time.strftime("%H:%M:%S", time.gmtime())
    processes = output_of("ps", "-Awwro", "pid=,%cpu=,time=,command=").splitlines()
    app = app_process(processes)
    busiest = "\n".join(line[:160] for line in processes[:12])
    stacks = stacks_of(app) if app else "The app was not running."
    # The stacks have their own time below. If another test runs by now, compare it with the log before trusting them.
    destination.write_text(f"{test}\nquiet for {quiet:.0f} s at {began}Z\n"
                           f"running when the report was done: {test_at_end_of(log)}\n\n"
                           f"pid, %cpu, cpu time, command\n{busiest}\n\n{stacks}\n")


def watch(log: Path, folder: Path) -> None:
    folder.mkdir(parents=True, exist_ok=True)
    taken: dict[str, int] = {}
    size, changed = -1, time.monotonic()
    while sum(taken.values()) < PER_RUN:
        time.sleep(0.5)
        try:
            now_size = log.stat().st_size
        except OSError:
            continue
        if now_size != size:
            size, changed = now_size, time.monotonic()
            continue
        quiet = time.monotonic() - changed
        if quiet < QUIET:
            continue
        test = test_at_end_of(log)
        count = taken.get(test or "", 0)
        if test is None or count >= PER_TEST or quiet < QUIET * (count + 1):
            continue
        taken[test] = count + 1
        record(test, quiet, log, folder / f"{test.replace(' ', '.')}-{count + 1}.txt")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    watch(Path(sys.argv[1]), Path(sys.argv[2]))
