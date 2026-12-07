#!/usr/bin/env python3
"""Build scripts/ci/ui_timings.json, the measured cost of each UI test method, from CI results.

Each entry is [cost, n, p50, p75, p90, retry] in seconds: n first attempts sampled, their percentiles, and the
retry share (seconds spent on retries per first attempt). Required UI planning uses p75 + retry share; the advisory fast lane uses p75.

  ui_timings.py fold <table> <tests.json or directory> ...   print the table with every method that has at least
      MIN_SAMPLES new first attempts re-measured; other entries carry over. Directories are searched for tests.json.

The tests.json files are `xcresulttool get test-results tests` output, as each UI shard uploads in its
test-results artifact. Only ClubhouseGoUITests cases count; skipped cases don't.
"""
import collections
import datetime
import json
from pathlib import Path
import sys

UI_TARGET = "ClubhouseGoUITests"
MIN_SAMPLES = 2


def percentile(values, fraction):
    values = sorted(values)
    return values[min(len(values) - 1, int(round(fraction * (len(values) - 1))))]


def entry(first, retry_seconds):
    """[cost, n, p50, p75, p90, retry] from first-attempt seconds and total retry seconds."""
    retry = retry_seconds / len(first)
    p50, p75, p90 = (round(percentile(first, f), 1) for f in (0.5, 0.75, 0.9))
    return [round(p75 + retry, 1), len(first), p50, p75, p90, round(retry, 1)]


def samples(tests):
    """(class, method, first-attempt seconds, retry seconds) for each UI case in one tests.json document."""
    def walk(node, bundle=None, suite=None):
        kind = node.get("nodeType", "")
        if kind.endswith("test bundle"):
            bundle = node.get("name")
        elif kind == "Test Suite":
            suite = node.get("name")
        elif kind == "Test Case":
            if bundle == UI_TARGET and suite and node.get("result") != "Skipped":
                runs = [c for c in node.get("children", []) if c.get("nodeType") == "Repetition"]
                seconds = [r.get("durationInSeconds") or 0.0 for r in runs] or [node.get("durationInSeconds") or 0.0]
                yield suite, node.get("name", "").removesuffix("()"), seconds[0], sum(seconds[1:])
            return
        for child in node.get("children", []):
            yield from walk(child, bundle, suite)

    for node in tests.get("testNodes", []):
        yield from walk(node)


def fold(table, documents, today=None):
    first, retry = collections.defaultdict(list), collections.defaultdict(float)
    for document in documents:
        for cls, method, seconds, retried in samples(document):
            first[(cls, method)].append(seconds); retry[(cls, method)] += retried
    methods = {cls: dict(entries) for cls, entries in table.get("methods", {}).items()}
    updated = 0
    for (cls, method), seconds in first.items():
        if len(seconds) >= MIN_SAMPLES:
            methods.setdefault(cls, {})[method] = entry(seconds, retry[(cls, method)]); updated += 1
    result = dict(table) # Shared hosted measurements/provenance survive a UI-only refold.
    result.update(source=table.get("source", ""), updated=(today or datetime.date.today()).isoformat(),
                  refolded=updated, methods={cls: dict(sorted(m.items())) for cls, m in sorted(methods.items())})
    return result


def formatted(table):
    """One line per measured method, for both required UI and advisory hosted planners."""
    lines = ["{"]
    keys = list(table)
    for index, key in enumerate(keys):
        value, comma = table[key], "," if index + 1 < len(keys) else ""
        if key == "methods":
            lines.append(" " + json.dumps(key) + ": {")
            classes = sorted(value)
            for ci, cls in enumerate(classes):
                lines.append("  " + json.dumps(cls) + ": {")
                rows = sorted(value[cls])
                for mi, method in enumerate(rows):
                    lines.append("   " + json.dumps(method) + ": " + json.dumps(value[cls][method]) + ("," if mi + 1 < len(rows) else ""))
                lines.append("  }" + ("," if ci + 1 < len(classes) else ""))
            lines.append(" }" + comma)
        elif key == "hosted":
            lines.append(" " + json.dumps(key) + ": {")
            rows = sorted(value)
            for mi, method in enumerate(rows):
                lines.append("  " + json.dumps(method) + ": " + json.dumps(value[method], sort_keys=True) + ("," if mi + 1 < len(rows) else ""))
            lines.append(" }" + comma)
        else:
            lines.append(" " + json.dumps(key) + ": " + json.dumps(value) + comma)
    return "\n".join(lines + ["}"]) + "\n"


def main(argv, stdout=sys.stdout):
    if len(argv) < 2 or argv[0] != "fold":
        raise SystemExit(__doc__)
    table = json.loads(Path(argv[1]).read_text())
    paths = [found for arg in map(Path, argv[2:]) for found in (sorted(arg.rglob("tests.json")) if arg.is_dir() else [arg])]
    documents = [json.loads(path.read_text()) for path in paths]
    stdout.write(formatted(fold(table, documents)))


if __name__ == "__main__":
    main(sys.argv[1:])
