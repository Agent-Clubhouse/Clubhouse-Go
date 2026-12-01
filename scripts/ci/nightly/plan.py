#!/usr/bin/env python3
"""Plan the nightly whole-inventory run (.github/workflows/ci-nightly.yml, issue #665).

Every UI test method in the checked-out source runs every night, exactly once, in time-balanced shards:
- Inventory: scripts/ci/ui_scope.py's source scan of Annex/AnnexUITests (read, not edited). A file that declares test
  methods must declare exactly one test class, or the plan fails rather than mis-attribute (and so skip) a method.
- Cost per method, best source first: the previous nightly's measured all-attempt seconds (`--timings-overlay`, this
  workflow's own `nightly-timings` artifact); scripts/ci/ui_timings.json scaled by CALIBRATION and RETRY_SHARE; the
  median of the class's sampled methods; the inventory median. Never a flat 60 seconds.
- Packing: whole classes up to SPLIT_CLASS_MINUTES, single methods of larger classes; longest first into the lightest
  of K shards, K = ceil(total / TARGET_SHARD_MINUTES), raised until the predicted longest job (tests plus
  JOB_OVERHEAD_MINUTES) leaves GUARD_RESERVE_MINUTES under JOB_LIMIT_MINUTES.
- Quarantine: UI selectors listed in scripts/ci/quarantine.json (issue #659; optional) leave the gating shards for a
  separate, non-gating quarantine job, so they still run. Protected classes (the privacy, security, destructive and
  data proof areas of ui_scope.JOURNEYS, plus any `protected` patterns in the file) are never quarantined: such an
  entry is ignored and the test stays gating. Other quarantined selectors (hosted bundle) are passed to the collector,
  which reports their failures separately; they still run in the hosted jobs.
- iPad: the whole hosted bundle plus the iPad UI regressions that ci.yml's iPad job names (read from ci.yml).

Output for $GITHUB_OUTPUT: `ui-shards`, `shards`, `quarantine`, `quarantine-selection`, `ipad-selection`,
`hosted-selection`, `proof`.
`--plan` writes the full plan (every selector, predicted minutes, cost sources, waves and runner-minute estimate) for
the collector and as an artifact.

Usage: plan.py [--root DIR] [--timings-overlay FILE] [--quarantine FILE] [--plan FILE] [--summary FILE] [--proof]
       --proof: the narrow end-to-end exercise for a pull request labelled `ci:nightly-proof` (see proof())
"""
import fnmatch
import json
import math
from pathlib import Path
import re
import statistics
import sys

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import ui_scope  # noqa: E402  (read only: inventory, timing table, protected journeys)

UI_TARGET, UNIT_TARGET = ui_scope.UI_TARGET, ui_scope.UNIT_TARGET

TARGET_SHARD_MINUTES = getattr(ui_scope, "FULL_SHARD_TARGET_MINUTES", 25.0)   # #657: 30 once its measured table lands
JOB_OVERHEAD_MINUTES = 7.0    # download, simulator boot, start-up and upload before the first result (#653)
JOB_LIMIT_MINUTES = 40.0      # #665 acceptance: no nightly job over 40 minutes
GUARD_RESERVE_MINUTES = 3.0   # plan-time guard (#657): predicted longest job must leave this much under the limit
SPLIT_CLASS_MINUTES = 8.0     # classes costing more are split into methods so shards can balance
CALIBRATION = 1.11            # measured over planned UI time per job, p50 (#657), for table-derived costs
RETRY_SHARE = 0.074           # retries' share of UI test time (#653), for table-derived costs
MAX_PARALLEL = 5              # the workflow's matrix max-parallel: the five Mac slots
PROTECTED_AREAS = ("privacy", "security", "destructive", "data")
SELECTOR = re.compile(r"^\w+(/\w+)?$")


def protected_ui():
    """Selectors (classes or Class/method) of the proof areas #659 says are never quarantined."""
    found = set()
    for area in PROTECTED_AREAS:
        _, tests, _, _ = ui_scope.JOURNEYS[area]
        found.update(tests)
    return found


def is_protected(selector, protected, patterns):
    """A protected selector, a method of a protected class, or a whole class that contains a protected method."""
    cls = selector.split("/")[0]
    whole_class = "/" not in selector
    return (selector in protected or cls in protected
            or (whole_class and any(p.startswith(cls + "/") for p in protected))
            or any(fnmatch.fnmatchcase(selector, p) or fnmatch.fnmatchcase(f"{UI_TARGET}/{selector}", p) for p in patterns))


def check_inventory(root):
    """Fail if a UI test file declares test methods but not exactly one test class (methods would be mis-attributed)."""
    bad = []
    for path in sorted((root / ui_scope.UI_DIR).glob("*.swift")):
        text = path.read_text(errors="replace")
        if re.search(r"\bfunc\s+test\w+\s*\(\s*\)", text) and len(ui_scope.TEST_CLASS.findall(text)) != 1:
            bad.append(str(path.relative_to(root)))
    if bad:
        raise SystemExit(f"nightly plan: these UI test files don't declare exactly one test class, so their methods "
                         f"can't be attributed safely: {bad}")


def load_quarantine(path):
    """(entries, warnings). Tolerant of the file's shape until #659 fixes it: a list, or a dict holding a list under
    tests/entries/quarantine/quarantined; each entry a selector string or a dict with `selector`. `protected` (a list of
    fnmatch patterns) is honoured when present. A missing file is an empty quarantine; an unreadable one quarantines
    nothing (everything stays gating) and warns."""
    if path is None or not path.exists():
        return [], [], []
    try:
        data = json.loads(path.read_text())
    except (OSError, ValueError) as error:
        return [], [], [f"{path.name} is unreadable ({error}); nothing is quarantined tonight"]
    patterns = data.get("protected", []) if isinstance(data, dict) else []
    items = data
    if isinstance(data, dict):
        items = next((data[k] for k in ("tests", "entries", "quarantine", "quarantined") if isinstance(data.get(k), list)), None)
    if not isinstance(items, list):
        return [], [], [f"{path.name} has no list of entries this planner recognises; nothing is quarantined tonight"]
    entries, warnings = [], []
    for item in items:
        selector = item if isinstance(item, str) else item.get("selector") if isinstance(item, dict) else None
        if not isinstance(selector, str) or not selector.strip():
            warnings.append(f"quarantine entry without a selector ignored: {str(item)[:120]}")
            continue
        entries.append({"selector": selector.strip(), "issue": item.get("issue") if isinstance(item, dict) else None})
    return entries, [p for p in patterns if isinstance(p, str)], warnings


def split_target(selector):
    """(bundle, Class/method) for a quarantine selector given with or without its bundle prefix."""
    parts = selector.split("/")
    if parts[0] in (UI_TARGET, UNIT_TARGET):
        return parts[0], "/".join(parts[1:])
    return None, selector


def row_minutes(row, calibrate):
    """Minutes for one timing row. #657's format [cost, n, p50, p75, p90, retry] is measured cost (p75 plus retry
    seconds) and is used as is; today's [median all-attempt seconds, n] is scaled by CALIBRATION and RETRY_SHARE."""
    if len(row) >= 6:
        return row[0] / 60
    return row[0] * (CALIBRATION * (1 + RETRY_SHARE) if calibrate else 1) / 60


class Costs:
    """Minutes per UI method: this lane's previous measurements, then the committed table (through
    ui_scope.Inventory.seconds once #657 provides it, which applies its own fallbacks), then class and inventory
    medians."""

    def __init__(self, inventory, overlay=None):
        self.inventory = inventory
        self.overlay = (overlay or {}).get("methods", {})
        self.table = inventory.timings
        self.api = callable(getattr(inventory, "seconds", None))
        self.sources = {"overlay": 0, "table": 0, "table-api": 0, "class-median": 0, "inventory-median": 0}
        known = [self._known(c, m) for c, ms in inventory.methods.items() for m in ms]
        values = [v for v, _ in filter(None, known)]
        self.global_median = statistics.median(values) if values else 60.0 / 60

    def _known(self, cls, method):
        if method in self.overlay.get(cls, {}):
            return row_minutes(self.overlay[cls][method], calibrate=False), "overlay"
        if method in self.table.get(cls, {}):
            return row_minutes(self.table[cls][method], calibrate=True), "table"
        return None

    def method(self, cls, method):
        if method in self.overlay.get(cls, {}):
            self.sources["overlay"] += 1
            return row_minutes(self.overlay[cls][method], calibrate=False)
        if self.api:
            self.sources["table-api"] += 1
            return self.inventory.seconds(cls, method) / 60
        known = self._known(cls, method)
        if known:
            self.sources[known[1]] += 1
            return known[0]
        siblings = [k[0] for k in (self._known(cls, m) for m in self.inventory.methods[cls]) if k]
        if siblings:
            self.sources["class-median"] += 1
            return statistics.median(siblings)
        self.sources["inventory-median"] += 1
        return self.global_median


def items_for(inventory, costs, exclude):
    """[(selector, minutes)]: whole classes up to SPLIT_CLASS_MINUTES, else their methods; excluded methods left out."""
    items = []
    for cls in sorted(inventory.methods):
        methods = sorted(m for m in inventory.methods[cls] if f"{cls}/{m}" not in exclude and cls not in exclude)
        if not methods:
            continue
        minutes = {m: costs.method(cls, m) for m in methods}
        whole = len(methods) == len(inventory.methods[cls])
        if whole and sum(minutes.values()) <= SPLIT_CLASS_MINUTES:
            items.append((cls, sum(minutes.values())))
        else:
            items += [(f"{cls}/{m}", minutes[m]) for m in methods]
    return items


def balance(items, shards):
    """Longest first into the lightest shard (LPT); ties go to the lower index, so the plan is deterministic."""
    bins = [{"tests": [], "minutes": 0.0} for _ in range(shards)]
    for selector, minutes in sorted(items, key=lambda item: (-item[1], item[0])):
        lightest = min(range(shards), key=lambda i: (bins[i]["minutes"], i))
        bins[lightest]["tests"].append(selector)
        bins[lightest]["minutes"] += minutes
    return bins


def pack(items):
    total = sum(minutes for _, minutes in items)
    ceiling = JOB_LIMIT_MINUTES - JOB_OVERHEAD_MINUTES - GUARD_RESERVE_MINUTES
    biggest = max((minutes for _, minutes in items), default=0)
    if biggest > ceiling:
        raise SystemExit(f"nightly plan: one item is predicted at {biggest:.1f} test-minutes, over the {ceiling:.0f}-minute "
                         f"per-shard guard; it cannot be placed in any shard")
    shards = max(1, math.ceil(total / TARGET_SHARD_MINUTES))
    while True:
        bins = balance(items, shards)
        if max(b["minutes"] for b in bins) <= ceiling:
            return [b for b in bins if b["tests"]]
        shards += 1


def flags(selectors, target=UI_TARGET):
    for selector in selectors:
        if not SELECTOR.match(selector):
            raise SystemExit(f"nightly plan: refusing selector {selector!r}")
    return " ".join(f"-only-testing:{target}/{s}" for s in sorted(selectors))


def ipad_ui_selectors(root):
    """The UI methods ci.yml's iPad job runs (read, not edited), so the nightly iPad job keeps them in sync."""
    workflow = (root / ".github/workflows/ci.yml").read_text()
    start, end = workflow.find("\n  ipad-tests:"), workflow.find("\n  ci-result:")
    block = workflow[start:end] if start >= 0 else ""
    return sorted(set(re.findall(rf"-only-testing:{UI_TARGET}/(\w+(?:/\w+)?)", block)))


def plan(root=ROOT, overlay=None, quarantine_path=None):
    check_inventory(root)
    inventory = ui_scope.Inventory(root)
    costs = Costs(inventory, overlay)
    entries, patterns, warnings = load_quarantine(quarantine_path)
    protected = protected_ui()
    ui_quarantine, other_quarantine, rejected = [], [], []
    for entry in entries:
        bundle, selector = split_target(entry["selector"])
        if bundle in (None, UI_TARGET) and inventory.exists(selector):
            if is_protected(selector, protected, patterns):
                rejected.append(entry["selector"])
                warnings.append(f"{entry['selector']} is a protected proof test and is never quarantined; it stays gating")
            else:
                ui_quarantine.append(selector)
        elif bundle == UNIT_TARGET:
            if any(fnmatch.fnmatchcase(entry["selector"], p) for p in patterns):
                rejected.append(entry["selector"])
                warnings.append(f"{entry['selector']} matches a protected pattern and is never quarantined; it stays gating")
            else:
                other_quarantine.append(entry["selector"])
        else:
            warnings.append(f"quarantine entry {entry['selector']} names no UI test in this tree; ignored")
    excluded = set(ui_quarantine)
    shards = pack(items_for(inventory, costs, excluded))
    every = {f"{c}/{m}" for c, ms in inventory.methods.items() for m in ms}
    covered = set()
    for shard in shards:
        for selector in shard["tests"]:
            names = [selector] if "/" in selector else [f"{selector}/{m}" for m in inventory.methods[selector]]
            for name in names:
                if name in covered:
                    raise SystemExit(f"nightly plan: {name} would run twice")
                covered.add(name)
    quarantined_methods = set()
    for selector in ui_quarantine:
        quarantined_methods.update([selector] if "/" in selector else [f"{selector}/{m}" for m in inventory.methods[selector]])
    missing = every - covered - quarantined_methods
    if missing or covered & quarantined_methods:
        raise SystemExit(f"nightly plan: inventory not covered exactly once (missing {sorted(missing)[:10]}, "
                         f"both gating and quarantined {sorted(covered & quarantined_methods)[:10]})")
    count = len(shards)
    include = [{"name": f"Nightly UI {i + 1:02d} of {count:02d}", "index": i + 1, "selection": flags(s["tests"]),
                "minutes": round(s["minutes"], 1)} for i, s in enumerate(shards)]
    longest = max(s["minutes"] for s in shards)
    ui_minutes = sum(s["minutes"] + JOB_OVERHEAD_MINUTES for s in shards)
    return {
        "inventory": {"classes": len(inventory.methods), "methods": len(every)},
        "cost_sources": costs.sources,
        "shards": [dict(entry, tests=sorted(s["tests"])) for entry, s in zip(include, shards)],
        "quarantine": {"ui": sorted(ui_quarantine), "other": sorted(other_quarantine), "rejected_protected": sorted(rejected),
                       "selection": flags(ui_quarantine) if ui_quarantine else ""},
        "ipad_ui": ipad_ui_selectors(root),
        "hosted": UNIT_TARGET,
        "proof": False,
        "protected_ui": sorted(protected),
        "protected_patterns": patterns,
        "warnings": warnings,
        "estimate": {
            "ui_test_minutes": round(sum(s["minutes"] for s in shards), 1),
            "longest_shard_test_minutes": round(longest, 1),
            "shortest_shard_test_minutes": round(min(s["minutes"] for s in shards), 1),
            "longest_job_minutes": round(longest + JOB_OVERHEAD_MINUTES, 1),
            "ui_runner_minutes": round(ui_minutes),
            "waves": math.ceil(count / MAX_PARALLEL),
            "ui_wall_minutes": round(math.ceil(count / MAX_PARALLEL) * (longest + JOB_OVERHEAD_MINUTES)),
        },
    }


PROOF_HOSTED_CLASS = "CompanionIconDecoderTests"   # three short hosted tests, one with a documented skip guard


def proof(root=ROOT):
    """A tiny end-to-end exercise of every job for a pull request labelled `ci:nightly-proof`: two UI shards of two
    cheap unprotected methods each, one method through the quarantine job, one small hosted class on iPhone and iPad and
    one of ci.yml's iPad UI methods. Never used by the schedule or a manual run; the nightly itself is never narrowed."""
    full = plan(root, quarantine_path=None)
    inventory = ui_scope.Inventory(root)
    costs = Costs(inventory)
    protected = set(full["protected_ui"])
    cheap = sorted((costs.method(c, m), f"{c}/{m}") for c, ms in inventory.methods.items() for m in ms
                   if not is_protected(f"{c}/{m}", protected, []))
    picked, classes = [], set()
    for _, selector in cheap:
        if selector.split("/")[0] not in classes:
            picked.append(selector)
            classes.add(selector.split("/")[0])
        if len(picked) == 5:
            break
    shards = [picked[0:2], picked[2:4]]
    if not (root / ui_scope.HOSTED_DIR / f"{PROOF_HOSTED_CLASS}.swift").exists():
        raise SystemExit(f"nightly proof: {PROOF_HOSTED_CLASS} is not in this tree")
    result = dict(full)
    result["shards"] = [{"name": f"Nightly UI {i + 1:02d} of 02 (proof)", "index": i + 1, "selection": flags(tests),
                         "minutes": round(sum(costs.method(*t.split("/")) for t in tests), 1), "tests": tests}
                        for i, tests in enumerate(shards)]
    result["quarantine"] = dict(full["quarantine"], ui=[picked[4]], selection=flags([picked[4]]))
    result["ipad_ui"] = full["ipad_ui"][:1]
    result["hosted"] = f"{UNIT_TARGET}/{PROOF_HOSTED_CLASS}"
    result["proof"] = True
    result["warnings"] = full["warnings"] + ["PROOF RUN: a deliberately narrow selection to exercise every job; "
                                             "not a nightly verdict and not the nightly's coverage"]
    return result


def summary(result):
    e, q = result["estimate"], result["quarantine"]
    lines = [
        "## Nightly plan",
        f"- Inventory: {result['inventory']['methods']} UI methods in {result['inventory']['classes']} classes, every one "
        f"planned exactly once (gating shards or the quarantine job).",
        f"- {len(result['shards'])} UI shards, {MAX_PARALLEL} at a time ({e['waves']} waves): predicted test minutes "
        f"{e['shortest_shard_test_minutes']}–{e['longest_shard_test_minutes']} per shard, longest job about "
        f"{e['longest_job_minutes']} min against the {JOB_LIMIT_MINUTES:.0f}-minute target.",
        f"- UI runner-minutes about {e['ui_runner_minutes']}; UI wall about {e['ui_wall_minutes']} min.",
        f"- Cost sources (methods): {', '.join(f'{k} {v}' for k, v in result['cost_sources'].items())}.",
        f"- Quarantine: {len(q['ui'])} UI selector(s) in the non-gating job, {len(q['other'])} hosted selector(s) "
        f"reported separately, {len(q['rejected_protected'])} protected entr(ies) refused.",
        f"- iPad: whole hosted bundle plus {len(result['ipad_ui'])} UI regression(s) from ci.yml.",
    ]
    lines += [f"- Warning: {w}" for w in result["warnings"]]
    lines += ["", "| Shard | Predicted test minutes | Selectors |", "| --- | ---: | ---: |"]
    lines += [f"| {s['name']} | {s['minutes']} | {len(s['tests'])} |" for s in result["shards"]]
    return "\n".join(lines) + "\n"


def main(argv, stdout=sys.stdout, stderr=sys.stderr):
    value = lambda name: argv[argv.index(name) + 1] if name in argv else None
    root = Path(value("--root")).resolve() if value("--root") else ROOT
    overlay_path = value("--timings-overlay")
    overlay = None
    if overlay_path and Path(overlay_path).exists():
        try:
            overlay = json.loads(Path(overlay_path).read_text())
        except ValueError as error:
            print(f"::warning::previous nightly timings unreadable ({error}); planning from the committed table", file=stderr)
    quarantine = Path(value("--quarantine")) if value("--quarantine") else root / "scripts/ci/quarantine.json"
    result = proof(root) if "--proof" in argv else plan(root, overlay, quarantine)
    for warning in result["warnings"]:
        print(f"::warning::{warning}", file=stderr)
    if value("--plan"):
        Path(value("--plan")).write_text(json.dumps(result, indent=1))
    if value("--summary"):
        with open(value("--summary"), "a") as handle:
            handle.write(summary(result))
    matrix = {"include": [{k: s[k] for k in ("name", "index", "selection")} for s in result["shards"]]}
    print(f"ui-shards={json.dumps(matrix, separators=(',', ':'))}", file=stdout)
    print(f"shards={len(result['shards'])}", file=stdout)
    print(f"quarantine={'true' if result['quarantine']['ui'] else 'false'}", file=stdout)
    print(f"quarantine-selection={result['quarantine']['selection']}", file=stdout)
    ipad = [f"-only-testing:{result['hosted']}"] + [f"-only-testing:{UI_TARGET}/{s}" for s in result["ipad_ui"]]
    print(f"ipad-selection={' '.join(ipad)}", file=stdout)
    print(f"hosted-selection=-only-testing:{result['hosted']}", file=stdout)
    print(f"proof={'true' if result['proof'] else 'false'}", file=stdout)
    print(summary(result), file=stderr)


if __name__ == "__main__":
    main(sys.argv[1:])
