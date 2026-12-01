#!/usr/bin/env python3
"""Bounded automatic bisect of a red rolling run (#664, section 3). Linux bookkeeping only; probes run on Mac.

Positions: 0 is the base (the last covered run's head), 1..N the range's first-parent commits, N the head.
Each probe re-runs only the failing keys on one commit and reports pass, fail or error per key.

Round 1 probes the head again (does the failure reproduce on the same commit?) plus two evenly spaced points.
Rounds 2 and 3 probe up to PROBES_PER_ROUND evenly spaced points inside each key's remaining segment; the base is a
candidate point until something is known to pass. So any culprit in a range of up to MAX_PINNED_RANGE = 47 commits
(or a failure already present on the base) is found within three rounds, at most 9 probe jobs; a longer range is
narrowed and says so (tested in tests/test_rolling.py).

Per key, the classification is honest about what was observed:
  flaky         did not fail again when re-run on the head: a non-reproducing failure, for #659's path
  infra         the head probe produced no result, so reproduction is unknown
  pre-existing  fails on the base too: not caused by this range
  inconsistent  a pass after a fail in commit order: flaky across commits, no single culprit
  pinned        fails on the culprit and every probed later commit, passes on its parent (deterministic)
  narrowed      bounds ran out: the culprit is somewhere in (lo, hi]
Only `pinned` keys with a reproduced head may get a revert PR (see revert.py); nothing merges automatically.

  bisect_plan.py next  --verdict verdict.json --probes DIR --round R      prints `matrix` and `more` for $GITHUB_OUTPUT
  bisect_plan.py final --verdict verdict.json --probes DIR --out bisect.json
"""
import argparse
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

ROUNDS = 3
PROBES_PER_ROUND = 3
MAX_PINNED_RANGE = 47
APP_KINDS = ("ui", "hosted")


def positions(verdict):
    """[base, c1, ..., head]; base may be None at the start of history."""
    return [verdict.get("base")] + list(verdict.get("commits", []))


def load_probes(directory):
    """{position: {key: pass|fail|error}} merged over every probe record found so far."""
    found = {}
    for path in sorted(Path(directory).rglob("probe-*.json")) if directory and Path(directory).exists() else []:
        record = common.load_json(path)
        if not isinstance(record, dict) or not isinstance(record.get("position"), int):
            continue
        results = {k: v for k, v in (record.get("results") or {}).items()
                   if common.valid_key(k) and v in ("pass", "fail", "error")}
        found.setdefault(record["position"], {}).update(results)
    return found


def observations(verdict, probes, key):
    """{position: result} for one key; the rolling run's own failure counts as a fail at the head."""
    head = len(positions(verdict)) - 1
    seen = {pos: results[key] for pos, results in probes.items() if key in results}
    observed = dict(seen)
    observed.setdefault(head, "fail")
    if head in seen and seen[head] != "fail":
        observed[head] = seen[head]
    return seen, observed


def state(verdict, probes, key):
    """(status, lo, hi) for a key: status is a final class or 'open'."""
    head = len(positions(verdict)) - 1
    seen, observed = observations(verdict, probes, key)
    if seen.get(head) == "pass":
        return "flaky", None, head
    if seen.get(head) == "error":
        return "infra", None, head
    fails = sorted(p for p, r in observed.items() if r == "fail")
    passes = sorted(p for p, r in observed.items() if r == "pass")
    hi = fails[0]
    if 0 in fails:
        return "pre-existing", None, 0
    if passes and passes[-1] > hi:
        return "inconsistent", None, hi
    lo = max((p for p in passes if p < hi), default=None)
    if head not in seen:
        return "open", lo, hi
    if lo is not None and hi == lo + 1:
        return "pinned", lo, hi
    return "open", lo, hi


def wanted(verdict, probes, key, budget):
    """Positions worth probing next for one key."""
    status, lo, hi = state(verdict, probes, key)
    if status != "open":
        return []
    head = len(positions(verdict)) - 1
    tried = {p for p, results in probes.items() if key in results}
    points = [head] if head not in tried else []
    # The last passing position is in [low, hi): the base counts as a candidate until it is known.
    low = lo + 1 if lo is not None else (0 if positions(verdict)[0] else 1)
    candidates = [p for p in range(low, hi) if p not in tried]
    room = budget - len(points)
    if len(candidates) <= room:
        points += candidates
    else:
        points += sorted({candidates[-(-j * len(candidates) // (room + 1)) - 1] for j in range(1, room + 1)})
    return points


def next_round(verdict, probes, round_number):
    """The next round's probe matrix: [{position, sha, keys, app, swift}]; empty when done or out of rounds."""
    if round_number > ROUNDS:
        return []
    keys = [k for k in verdict.get("bisect", []) if common.kind_of(k) in common.BISECTABLE]
    budget = PROBES_PER_ROUND
    per_key = {key: wanted(verdict, probes, key, budget) for key in keys}
    chosen, order = [], 0
    # Round-robin across keys so one key can't take every probe of the round.
    while len(chosen) < budget and any(per_key.values()):
        key = keys[order % len(keys)]
        order += 1
        if per_key[key]:
            point = per_key[key].pop(0)
            if point not in chosen:
                chosen.append(point)
    shas = positions(verdict)
    matrix = []
    for position in sorted(chosen):
        sha = shas[position]
        if not sha:
            continue
        run = [k for k in keys if state(verdict, probes, k)[0] == "open"]
        matrix.append({"position": position, "sha": common.require_sha(sha), "keys": " ".join(run),
                       "app": any(common.kind_of(k) in APP_KINDS or k in ("lane:build-for-testing", "lane:deinit-policy")
                                  for k in run),
                       "swift": any(common.kind_of(k) == "swift" or k.startswith("lane:") and k not in
                                    ("lane:build-for-testing", "lane:deinit-policy", "lane:release-build") for k in run),
                       "name": f"Bisect r{round_number} @{position} {sha[:10]}"})
    return matrix


def final(verdict, probes):
    shas = positions(verdict)
    out = {"head": verdict["head"], "base": verdict.get("base"), "keys": {}, "culprits": {}}
    for key in verdict.get("bisect", []):
        status, lo, hi = state(verdict, probes, key)
        if status == "open":
            status = "narrowed"
        entry = {"class": status, "observed": {shas[p][:12] if shas[p] else "root": r
                                                for p, r in sorted(observations(verdict, probes, key)[0].items())}}
        if status == "pinned":
            entry["culprit"] = shas[hi]
            out["culprits"].setdefault(shas[hi], []).append(key)
        elif status == "narrowed":
            entry["after"] = shas[lo] if lo is not None else shas[0]
            entry["through"] = shas[hi]
        out["keys"][key] = entry
    for key in verdict.get("not_bisected", []):
        out["keys"][key] = {"class": "not-bisected"}
    return out


def report(result):
    lines = ["## Rolling bisect", "", "| Key | Class | Detail |", "| --- | --- | --- |"]
    for key, entry in sorted(result["keys"].items()):
        detail = entry.get("culprit", "")[:12] or (f"{(entry.get('after') or '')[:12]}..{entry.get('through', '')[:12]}"
                                                   if entry["class"] == "narrowed" else "")
        lines.append(f"| `{key}` | {entry['class']} | {detail} |")
    return lines


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=("next", "final"))
    parser.add_argument("--verdict", required=True)
    parser.add_argument("--probes", default="")
    parser.add_argument("--round", type=int, default=1)
    parser.add_argument("--out", default="bisect.json")
    args = parser.parse_args(argv)
    verdict = common.load_json(args.verdict)
    if not verdict:
        raise SystemExit("No verdict")
    probes = load_probes(args.probes)
    if args.mode == "next":
        matrix = next_round(verdict, probes, args.round)
        common.set_output("matrix", {"include": matrix})
        common.set_output("more", "true" if matrix else "false")
        common.summary([f"Bisect round {args.round}: {len(matrix)} probe(s)"] + [f"- {m['name']}: {m['keys']}" for m in matrix])
    else:
        result = final(verdict, probes)
        common.write_json(args.out, result)
        common.summary(report(result))
        common.set_output("revert", "true" if result["culprits"] else "false")
    return 0


if __name__ == "__main__":
    sys.exit(main())
