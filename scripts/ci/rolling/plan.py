#!/usr/bin/env python3
"""Plan one rolling post-merge run on main (#664, section 2).

Range: the first-parent commits after the last *covered* rolling run (one whose verdict was green or red; an
incomplete run doesn't advance it) up to the head of main. The first run, or a base that is no longer an ancestor of
main, covers the last BOOTSTRAP_COMMITS commits and says so.

Scope, per the rules in #653 and #664 (nothing is narrowed):
- the union of the pre-merge impact selection (scripts/ci/ui_scope.py, unchanged) for every commit in the range;
- everything the last covered run carried forward: selectors over this run's capacity, selectors whose shard produced
  no result, and the keys it found failing (re-run until green);
- every cycle that changes anything but docs: the full hosted bundle, the full Mac `swift test` with the coverage
  ratchet, the vendor and icon-hold checks, and the Debug build;
- the Release build when any commit in the range was release-sensitive (or carried a pending Release);
- the iPad lane when any commit needed it.
A docs-only range is covered without a Mac job.

UI selectors are balanced over at most MAX_SHARDS shards (longest first onto the lightest shard), costed from the timing
table through ui_scope.Inventory.minutes, so #657's regenerated table is used as soon as it lands. Above capacity,
protected proof classes, smoke and previously failing tests still run; the remainder is carried to the next run, in
order, and listed in the summary. Nothing is dropped.

Cadence: a run that finds main unchanged, or that starts within MIN_INTERVAL_MINUTES of the last covered run, is a
no-op (the hourly schedule plus this guard means at most one cycle an hour). `--force` skips the interval guard only.

Usage: plan.py --repo OWNER/NAME --head SHA --run-id N [--event E] [--force] [--base SHA] [--dry-run]
               [--state-dir DIR] [--manifest PATH]
"""
import argparse
import datetime
import importlib.util
import json
import math
from pathlib import Path
import re
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

WORKFLOW_FILE = "ci-rolling.yml"
VERDICT_ARTIFACT = "rolling-verdict"
MAX_SHARDS = 4
SHARD_TARGET_MINUTES = 25.0   # planned test-minutes per UI shard before adding one (#657 suggests 25 for long runs)
SHARD_CAP_MINUTES = 30.0      # the most one shard may plan; with retries and ~7 min setup it stays under its 60-min limit
MIN_INTERVAL_MINUTES = 55
BOOTSTRAP_COMMITS = 10
LOOKBACK_RUNS = 30
# Mac runner-minutes per job beyond its planned test time, measured in #653: build 5.3, setup ~7 per test job.
COST = {"build": 9, "swift": 12, "hosted": 24, "release": 12, "ipad": 22, "ui_setup": 7, "ui_factor": 1.15}


def load_ci_module(name, root):
    spec = importlib.util.spec_from_file_location(name, root / "scripts" / "ci" / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# ---------------------------------------------------------------------------------------------------------- state


def previous_state(github, current_run_id, workdir):
    """(latest verdict, latest covered verdict) from earlier runs' `rolling-verdict` artifacts, newest first."""
    try:
        runs = github.api(f"repos/{github.repo}/actions/workflows/{WORKFLOW_FILE}/runs?branch=main&per_page={LOOKBACK_RUNS}")
    except common.GitHubError as error:
        # Only "this workflow isn't on main yet" means no history; any other failure stops the plan rather than
        # silently restarting from a bootstrap range.
        if "HTTP 404" not in error.detail:
            raise
        runs = None
    latest = covered = None
    for run in (runs or {}).get("workflow_runs", []):
        if run.get("id") == current_run_id or run.get("status") != "completed" or run.get("event") == "pull_request":
            continue
        artifacts = github.api(f"repos/{github.repo}/actions/runs/{int(run['id'])}/artifacts?name={VERDICT_ARTIFACT}")
        if not any(not a.get("expired") for a in (artifacts or {}).get("artifacts", [])):
            continue
        target = Path(workdir) / str(int(run["id"]))
        try:
            github.download_artifact(run["id"], VERDICT_ARTIFACT, target)
        except Exception as error:  # an unreadable verdict is skipped, not trusted
            print(f"::warning::Could not read the verdict of run {run['id']}: {error}", file=sys.stderr)
            continue
        verdict = validate_verdict(common.load_json(target / "verdict.json"))
        if verdict is None:
            continue
        latest = latest or verdict
        if verdict.get("covered"):
            covered = verdict
            break
    return latest, covered


def validate_verdict(verdict):
    """Keep only well-formed fields of an earlier verdict; anything else is ignored."""
    if not isinstance(verdict, dict) or not common.SHA.match(str(verdict.get("head", ""))):
        return None
    clean = {"head": verdict["head"], "covered": bool(verdict.get("covered")),
             "result": verdict.get("result") if verdict.get("result") in ("green", "red", "incomplete", "docs-only") else "incomplete",
             "started_at": str(verdict.get("started_at", ""))[:40], "run_id": int(verdict.get("run_id") or 0)}
    for field in ("base", "last_green"):
        if common.SHA.match(str(verdict.get(field, ""))):
            clean[field] = verdict[field]
    carried = verdict.get("carried") or {}
    clean["carried"] = {
        "ui": [s for s in carried.get("ui", []) if isinstance(s, str) and common.SELECTOR.match(s)],
        "release": bool(carried.get("release")), "ipad": bool(carried.get("ipad")),
    }
    clean["outstanding"] = [k for k in verdict.get("outstanding", []) if isinstance(k, str) and common.valid_key(k)]
    clean["infra_streak"] = {k: int(v) for k, v in (verdict.get("infra_streak") or {}).items()
                             if isinstance(k, str) and common.valid_key(k) and isinstance(v, int)}
    return clean


def parse_time(text):
    try:
        return datetime.datetime.strptime(text, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
    except (TypeError, ValueError):
        return None


def cadence(head, latest, covered, now, force, min_interval=MIN_INTERVAL_MINUTES):
    """None to run, or the reason this run is a no-op."""
    # Keys that failed are re-run when main next moves (a fix lands), not every hour on the same commit.
    if covered and covered["head"] == head and not covered["carried"]["ui"] and not covered["carried"]["release"]:
        return f"main is still at {head[:12]}, covered by run {covered.get('run_id')}"
    last = parse_time((latest or {}).get("started_at"))
    if not force and last and now - last < datetime.timedelta(minutes=min_interval):
        return f"the last rolling run started {int((now - last).total_seconds() // 60)} min ago (at most one every {min_interval} min)"
    return None


# ---------------------------------------------------------------------------------------------------------- range


def commit_range(head, base, root=common.ROOT):
    """(base, [first-parent commits after base up to head, oldest first], note)."""
    note = ""
    if base:
        try:
            common.git("merge-base", "--is-ancestor", base, head, cwd=root)
        except Exception:
            note = f"base {base[:12]} is not an ancestor of {head[:12]}; "
            base = None
    if not base:
        listed = common.git("rev-list", "--first-parent", f"--max-count={BOOTSTRAP_COMMITS + 1}", head, cwd=root).split()
        base = listed[-1] if len(listed) > BOOTSTRAP_COMMITS else None
        note += f"no earlier covered run: covering the last {min(len(listed), BOOTSTRAP_COMMITS)} commits"
    spec = f"{base}..{head}" if base else head
    commits = common.git("rev-list", "--first-parent", "--reverse", spec, cwd=root).split()
    return base, commits, note


def commit_changes(sha, root=common.ROOT):
    """(name-status text, -U0 diff text) of a commit against its first parent."""
    parents = common.git("rev-list", "--parents", "-n", "1", sha, cwd=root).split()[1:]
    if not parents:
        return "", ""
    return (common.git("diff", "--name-status", "-M", parents[0], sha, cwd=root),
            common.git("diff", "-U0", "-M", parents[0], sha, cwd=root))


def impact(commits, root, scope, changes, read=commit_changes):
    """The union of each commit's pre-merge selection, with the commit that asked for each part."""
    union = {"ui": set(), "swift": False, "app": False, "release": False, "ipad": False, "broad": [], "per_commit": []}
    for sha in commits:
        status, diff = read(sha, root)
        entries = scope.parse_changes(status)
        paths = [p for _, path, previous in entries for p in (path, previous) if p]
        lanes = changes.lanes(paths)
        decision = scope.plan(entries, root, changes, diff)
        union["ui"] |= set(decision["ui"])
        union["swift"] |= "swift" in lanes
        union["app"] |= "app" in lanes or decision.get("build", False)
        union["release"] |= decision["release"]
        union["ipad"] |= decision["ipad"]
        if decision.get("broad"):
            union["broad"].append(sha)
        union["per_commit"].append({"sha": sha, "ui": len(decision["ui"]), "lanes": sorted(lanes),
                                    "release": decision["release"], "ipad": decision["ipad"],
                                    "broad": bool(decision.get("broad")), "reasons": decision["reasons"][:20]})
    return union


# ---------------------------------------------------------------------------------------------------------- scope


def protected(scope):
    """Selectors in the security, privacy and data-loss proof classes: always run, never carried, never deferred."""
    names = ("privacy", "security", "destructive", "data")
    return {s for name in names for s in scope.JOURNEYS[name][1]}


def priority(selector, guard, smoke, failing, carried):
    covered_by = lambda group: selector in group or selector.split("/")[0] in group
    if covered_by(guard):
        return 0
    if selector in failing or any(f.startswith(selector + "/") for f in failing):
        return 1
    if selector in smoke:
        return 2
    if selector in carried:
        return 3
    return 4


def expand(selectors, inventory, target=SHARD_TARGET_MINUTES):
    """Whole classes stay whole unless one alone is over a shard's target; those split into their methods."""
    out = set()
    for selector in selectors:
        if "/" not in selector and inventory.minutes(selector) > target:
            out |= {f"{selector}/{m}" for m in inventory.methods.get(selector, ())}
        else:
            out.add(selector)
    # A whole class subsumes its methods.
    whole = {s for s in out if "/" not in s}
    return {s for s in out if "/" not in s or s.split("/")[0] not in whole}


def select(wanted, inventory, guard, smoke, failing, carried, capacity=MAX_SHARDS * SHARD_CAP_MINUTES):
    """(run now, carry to the next run, removed from source). Must-run selectors are never carried."""
    present = {s for s in wanted if inventory.exists(s)}
    removed = sorted(set(wanted) - present)
    ordered = sorted(expand(present, inventory),
                     key=lambda s: (priority(s, guard, smoke, failing, carried), -inventory.minutes(s), s))
    run, carry, total = [], [], 0.0
    for selector in ordered:
        cost = inventory.minutes(selector)
        if priority(selector, guard, smoke, failing, carried) <= 1 or total + cost <= capacity:
            run.append(selector)
            total += cost
        else:
            carry.append(selector)
    return run, carry, removed


def balance(selectors, inventory, target=SHARD_TARGET_MINUTES, max_shards=MAX_SHARDS):
    """Longest first onto the lightest of K = ceil(total / target) shards, K <= max_shards."""
    if not selectors:
        return []
    total = sum(inventory.minutes(s) for s in selectors)
    count = max(1, min(max_shards, math.ceil(total / target), len(selectors)))
    shards = [{"tests": [], "minutes": 0.0} for _ in range(count)]
    for selector in sorted(selectors, key=lambda s: (-inventory.minutes(s), s)):
        lightest = min(shards, key=lambda shard: shard["minutes"])
        lightest["tests"].append(selector)
        lightest["minutes"] += inventory.minutes(selector)
    return shards


def ipad_selection(root=common.ROOT):
    """The iPad lane's `-only-testing:` flags, read from ci.yml so the two never drift apart."""
    workflow = (root / ".github/workflows/ci.yml").read_text()
    start, end = workflow.find("\n  ipad-tests:"), workflow.find("\n  ci-result:")
    flags = re.findall(r"-only-testing:([A-Za-z0-9_/]+)", workflow[start:end] if start >= 0 else "")
    for flag in flags:
        bundle, _, selector = flag.partition("/")
        if bundle not in (common.UI_TARGET, common.UNIT_TARGET) or (selector and not common.SELECTOR.match(selector)):
            raise SystemExit(f"Unexpected iPad selection in ci.yml: {flag}")
    if not flags:
        raise SystemExit("Could not read the iPad lane's selection from ci.yml")
    return [f"-only-testing:{flag}" for flag in flags]


def build_plan(head, commits, base, note, previous, root, scope, changes, read=commit_changes):
    """The whole decision as data: lanes, matrix, carried work, estimate."""
    union = impact(commits, root, scope, changes, read)
    carried = previous["carried"] if previous else {"ui": [], "release": False, "ipad": False}
    outstanding = previous["outstanding"] if previous else []
    failing_ui = {k.split(":", 1)[1] for k in outstanding if common.kind_of(k) == "ui"}
    # With no new commit (only carried work on the same head) the baseline lanes already passed or failed here.
    fresh = bool(commits)
    needs_mac = union["swift"] or union["app"] or bool(carried["ui"]) or (fresh and bool(outstanding)) or carried["release"]
    plan = {"head": head, "base": base, "commits": commits, "note": note, "docs_only": not needs_mac,
            "per_commit": union["per_commit"], "broad_commits": union["broad"], "outstanding": outstanding}
    if not needs_mac:
        plan.update(lanes={"swift": False, "build": False, "release": False, "ipad": False, "ui": False},
                    matrix={"include": []}, carry={"ui": [], "release": False, "ipad": False}, removed=[],
                    estimate={"mac_minutes": 0})
        return plan
    inventory = scope.Inventory(root)
    smoke = set(scope.SMOKE)
    run, carry, removed = select(union["ui"] | set(carried["ui"]) | failing_ui, inventory, protected(scope), smoke,
                                 failing_ui, set(carried["ui"]))
    shards = balance(run, inventory)
    release = union["release"] or carried["release"]
    ipad = union["ipad"] or carried["ipad"]
    include = [{"name": "Rolling hosted unit tests", "kind": "hosted", "selection": f"-only-testing:{common.UNIT_TARGET}",
                "minutes": 17.0}] if fresh else []
    for index, shard in enumerate(shards):
        include.append({"name": f"Rolling UI {index + 1} of {len(shards)}", "kind": "ui",
                        "selection": " ".join(f"-only-testing:{common.UI_TARGET}/{s}" for s in sorted(shard["tests"])),
                        "minutes": round(shard["minutes"], 1)})
    if ipad:
        include.append({"name": "Rolling iPad hosted + UI smoke", "kind": "ipad",
                        "selection": " ".join(ipad_selection(root)), "minutes": 15.0})
    for index, entry in enumerate(include):
        entry["index"] = index
    ui_minutes = sum(COST["ui_setup"] + shard["minutes"] * COST["ui_factor"] for shard in shards)
    estimate = COST["build"] + (COST["swift"] + COST["hosted"] if fresh else 0) + ui_minutes + (COST["release"] if release else 0) \
        + (COST["ipad"] if ipad else 0)
    plan.update(lanes={"swift": fresh, "build": True, "release": release, "ipad": ipad, "ui": bool(shards)},
                matrix={"include": include}, carry={"ui": sorted(carry), "release": False, "ipad": False},
                removed=removed, estimate={"mac_minutes": round(estimate), "ui_test_minutes": round(sum(s["minutes"] for s in shards), 1),
                                           "ui_shards": len(shards)})
    return plan


def report(plan, reason=None):
    lines = ["## Rolling run plan", ""]
    if reason:
        return lines + [f"No-op: {reason}."]
    lines.append(f"Range `{(plan['base'] or 'root')[:12]}..{plan['head'][:12]}`: {len(plan['commits'])} commit(s). {plan['note']}")
    if plan["docs_only"]:
        return lines + ["", "Docs-only range: covered with no Mac job."]
    lanes = plan["lanes"]
    baseline = "yes" if lanes["swift"] else "no (no new commit; already run on this head)"
    lines += ["", f"- Mac `swift test` + coverage ratchet, full hosted bundle: {baseline}; Debug build: yes",
              f"- Release build: {'yes' if lanes['release'] else 'no (no release-sensitive commit)'}; iPad lane: {'yes' if lanes['ipad'] else 'no'}",
              f"- UI: {plan['estimate'].get('ui_test_minutes', 0)} planned test-min over {plan['estimate'].get('ui_shards', 0)} shard(s)",
              f"- Estimated cost: about {plan['estimate']['mac_minutes']} Mac runner-minutes",
              f"- Re-running {len(plan['outstanding'])} key(s) that failed last cycle"]
    if plan["carry"]["ui"]:
        lines.append(f"- **Over capacity: {len(plan['carry']['ui'])} selector(s) carried to the next run** (listed in the manifest)")
    if plan["removed"]:
        lines.append(f"- No longer in the source, not run: {', '.join(f'`{s}`' for s in plan['removed'][:20])}")
    if plan["broad_commits"]:
        lines.append(f"- Commits that escalated to the broad tier: {', '.join(s[:12] for s in plan['broad_commits'])}")
    lines += ["", "| Job | Planned test-min |", "| --- | ---: |"]
    lines += [f"| {e['name']} | {e['minutes']} |" for e in plan["matrix"]["include"]]
    return lines


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--repo", required=True)
    parser.add_argument("--head", required=True)
    parser.add_argument("--run-id", type=int, default=0)
    parser.add_argument("--event", default="schedule")
    parser.add_argument("--force", action="store_true")
    parser.add_argument("--base", default="")
    parser.add_argument("--dry-run", action="store_true", help="plan only; no Mac job runs")
    parser.add_argument("--manifest", default="rolling-plan.json")
    args = parser.parse_args(argv)
    head = common.require_sha(args.head, "head")
    github = common.GitHub(args.repo)
    now = datetime.datetime.now(datetime.timezone.utc)
    with tempfile.TemporaryDirectory() as workdir:
        latest, covered = previous_state(github, args.run_id, workdir)
    base = common.require_sha(args.base, "base") if args.base else (covered or {}).get("head")
    reason = None if args.base else cadence(head, latest, covered, now, args.force)
    scope, changes = load_ci_module("ui_scope", common.ROOT), load_ci_module("changes", common.ROOT)
    plan = {"head": head, "run_id": args.run_id, "started_at": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "previous": covered, "latest": latest}
    if reason is None:
        base, commits, note = commit_range(head, base)
        plan.update(build_plan(head, commits, base, note, covered, common.ROOT, scope, changes))
        plan["last_green"] = (covered or {}).get("head") if (covered or {}).get("result") == "green" else (covered or {}).get("last_green")
        plan["infra_streak"] = (latest or {}).get("infra_streak", {})
    plan["noop"] = reason
    common.write_json(args.manifest, plan)
    common.summary(report(plan, reason))
    cycle = reason is None
    mac = cycle and not plan.get("docs_only") and not args.dry_run
    lanes = plan.get("lanes", {})
    common.set_output("cycle", "true" if cycle and not args.dry_run else "false")
    common.set_output("mac", "true" if mac else "false")
    common.set_output("release", "true" if mac and lanes.get("release") else "false")
    common.set_output("swift", "true" if mac and lanes.get("swift") else "false")
    common.set_output("matrix", plan.get("matrix", {"include": []}) if mac else {"include": []})
    return 0


if __name__ == "__main__":
    sys.exit(main())
