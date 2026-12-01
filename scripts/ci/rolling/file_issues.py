#!/usr/bin/env python3
"""File and update rolling-run breakage issues, and hand non-reproducing failures to #659's flake path.

Dry-run is the default: the planned writes are printed and saved, nothing is written. `--apply` writes; the workflow
passes it only when the repository variable CI_ROLLING_APPLY is `true` (unset today, see README.md).

Breakage issues (this file's own): one issue per breakage, deduped by key. Each key appears in the issue body as
`<!-- ci-break:KEY -->`, a marker namespace distinct from #659's `<!-- ci-flake:SHA256 -->`, and untrusted text
can't forge either (common.neutralize breaks every `<!--` it carries). Open issues created by github-actions[bot]
are read once per run.
  verdict mode, after a red run (target: red-to-issue under 10 minutes, before any bisect):
    - new failing keys with no open issue: ONE new issue for this breakage listing them all;
    - a key that already has an open issue: one comment there (not a new issue);
    - still-failing keys with an open issue: nothing (no hourly noise); without one (an earlier write was skipped
      or cancelled), they are filed, so nothing is silently dropped;
    - keys passing again: one comment on their issue; it is left open for a person to close;
    - infra: an `infra:<job kind>` issue only after the same kind of job was unusable in consecutive runs.
  bisect mode, after the bisect: one comment per issue with each key's class, the first bad commit, its PR and author
  (in code spans, so nobody is notified), and the revert PR when one is opened. An issue whose keys were all
  non-reproducing is closed as not planned, saying so; the flake goes to #659's path.

#659 seam (thin adapter, flake_receipts): a non-reproducing UI or hosted failure becomes one receipt with the keyword
arguments of `file_test_issue` (classification `flaky`). If scripts/ci/flake_filing.py exists in the checkout, its CLI
is called per receipt (`--apply` only when this run applies); otherwise the receipts are kept in the
`rolling-flake-receipts` artifact. `swift:` keys map to #659's Swift Testing form, bundle = the target and test_id =
target/Suite/function (swift_selector); one that can't be resolved uniquely stays queued. Nothing is dropped.

Usage: file_issues.py verdict --repo R --verdict verdict.json --run-url URL [--apply] --out actions.json
       file_issues.py bisect  --repo R --verdict verdict.json --bisect bisect.json --run-url URL
                              [--reverts reverts.json] [--apply] --out actions.json
"""
import argparse
import importlib.util
from pathlib import Path
import re
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

BOT = "github-actions[bot]"
TITLE_PREFIX = "Rolling CI:"
FLAKE_FILER = common.CI_DIR / "flake_filing.py"


def open_issues(github):
    """{key: issue number} from open issues the workflow filed."""
    issues = github.api(f"repos/{github.repo}/issues?state=open&creator={BOT.replace('[', '%5B').replace(']', '%5D')}"
                        f"&per_page=100", paginate=True) or []
    found = {}
    for issue in issues:
        if issue.get("pull_request"):
            continue
        for key in common.MARKER_RE.findall(issue.get("body") or ""):
            if common.valid_key(key):
                found.setdefault(key, issue["number"])
    return found


def short(sha):
    return (sha or "")[:12]


def range_lines(verdict, limit=30):
    commits = verdict.get("commits", [])
    lines = [f"- Range: `{short(verdict.get('base'))}..{short(verdict['head'])}` ({len(commits)} commit(s))"]
    if verdict.get("last_green"):
        lines.append(f"- Last green rolling run on: `{short(verdict['last_green'])}`")
    return lines


def new_issue(keys, verdict, run_url):
    title = (f"{TITLE_PREFIX} {keys[0]} fails on main" if len(keys) == 1
             else f"{TITLE_PREFIX} {len(keys)} failures on main at {short(verdict['head'])}")
    body = [f"The rolling post-merge run found a breakage on `main` at `{verdict['head']}`.", "",
            f"- Run: {run_url}", *range_lines(verdict), "",
            "A bisect over the range starts now; this issue is updated with the first bad commit, its PR and author, "
            "and whether the failure reproduced. A revert PR may be opened for a deterministic failure pinned to one "
            "commit; it is never merged automatically.", ""]
    for key in keys:
        body += [f"### `{key}`", "", common.MARKER.format(key)]
        message = verdict.get("failed", {}).get(key)
        if message:
            body += ["", common.code_block(message)]
        body.append("")
    body.append("_Filed by `.github/workflows/ci-rolling.yml` (#664). Keys are deduped across runs._")
    return {"title": title[:200], "body": "\n".join(body)}


def infra_issue(key, verdict, run_url):
    detail = next((i for i in verdict.get("incomplete", []) if i["key"] == key), {})
    body = [f"Rolling runs produced no usable result for `{key.split(':', 1)[1]}` jobs in "
            f"{verdict.get('infra_streak', {}).get(key, 0)} consecutive runs.", "",
            f"- Latest run: {run_url}", f"- Reason: {common.neutralize(detail.get('reason', 'unknown'), 300)}",
            "- The work of those jobs is carried to the next run; it isn't counted as a pass.", "",
            common.MARKER.format(key)]
    return {"title": f"{TITLE_PREFIX} {key} produced no result in consecutive runs", "body": "\n".join(body)}


def verdict_actions(verdict, existing, run_url):
    actions = []
    to_file = [k for k in verdict.get("new", []) if k not in existing]
    to_file += [k for k in verdict.get("still_failing", []) if k not in existing]
    for key in verdict.get("new", []):
        if key in existing:
            actions.append({"op": "comment", "issue": existing[key],
                            "body": f"Failed again in the rolling run at `{verdict['head']}`: {run_url}\n\n"
                                    + common.code_block(verdict.get("failed", {}).get(key, ""))})
    if to_file:
        actions.append({"op": "create", **new_issue(sorted(to_file), verdict, run_url), "keys": sorted(to_file)})
    for key in verdict.get("recovered", []):
        if key in existing:
            actions.append({"op": "comment", "issue": existing[key],
                            "body": f"`{key}` passed in the complete rolling run at `{verdict['head']}`: {run_url}. "
                                    "Left open for a person to confirm and close."})
    for key in verdict.get("file_infra", []):
        if key not in existing:
            actions.append({"op": "create", **infra_issue(key, verdict, run_url), "keys": [key]})
    return merge_comments(actions)


def merge_comments(actions):
    """At most one comment per issue per run."""
    merged, seen = [], {}
    for action in actions:
        if action["op"] == "comment" and action["issue"] in seen:
            seen[action["issue"]]["body"] += "\n\n" + action["body"]
            continue
        merged.append(action)
        if action["op"] == "comment":
            seen[action["issue"]] = action
    return merged


CLASS_TEXT = {
    "flaky": "did not fail again when re-run on the same commit: a non-reproducing failure, handed to #659's flake path",
    "infra": "the re-run on the head produced no result, so reproduction is unknown (infra)",
    "pre-existing": "fails on the base commit too, so this range did not cause it",
    "inconsistent": "passed on a later commit after failing on an earlier one: flaky across commits, no single culprit",
    "pinned": "deterministic: fails on the commit below and on every later commit probed, passes on its parent",
    "narrowed": "the bisect bounds ran out before one commit was isolated",
    "not-bisected": "not bisected (iPad lane, infra, or over the per-run key bound)",
}


def culprit_details(github, sha):
    """(PR number or None, author login or None) for a commit on main, from the API (data, not text to run)."""
    try:
        pulls = github.api(f"repos/{github.repo}/commits/{sha}/pulls") or []
        commit = github.api(f"repos/{github.repo}/commits/{sha}") or {}
    except common.GitHubError:
        return None, None
    number = next((p["number"] for p in pulls if p.get("merged_at")), None)
    login = (commit.get("author") or {}).get("login")
    return number, login if login and re.match(r"^[A-Za-z0-9-]+(\[bot\])?$", login) else None


def bisect_actions(result, verdict, existing, run_url, details, reverts):
    by_issue = {}
    for key, entry in sorted(result.get("keys", {}).items()):
        issue = existing.get(key)
        if issue is None:
            continue
        line = f"- `{key}`: **{entry['class']}**, {CLASS_TEXT[entry['class']]}"
        if entry.get("culprit"):
            number, login = details.get(entry["culprit"], (None, None))
            line += f". First bad commit `{entry['culprit']}`"
            line += f" (PR #{number}" if number else " (PR unknown"
            line += f", author `{login}`)" if login else ")"
            if reverts.get(entry["culprit"]):
                line += f"; revert: {reverts[entry['culprit']]}"
        elif entry["class"] == "narrowed":
            line += f": somewhere in `{short(entry.get('after'))}..{short(entry.get('through'))}`"
        by_issue.setdefault(issue, []).append((key, entry["class"], line))
    actions = []
    for issue, rows in sorted(by_issue.items()):
        body = [f"Bisect of the rolling run at `{verdict['head']}` ({run_url}):", ""] + [r[2] for r in rows]
        observed = {k: result["keys"][k].get("observed") for k, _, _ in rows}
        body += ["", "<details><summary>Probe results by commit</summary>", "",
                 *[f"- `{k}`: {', '.join(f'{c} {r}' for c, r in (o or {}).items()) or 'none'}" for k, o in observed.items()],
                 "", "</details>"]
        actions.append({"op": "comment", "issue": issue, "body": "\n".join(body)})
        if all(cls == "flaky" for _, cls, _ in rows) and all(key in [r[0] for r in rows] for key, n in existing.items() if n == issue):
            actions.append({"op": "close", "issue": issue, "reason": "not_planned"})
    return actions


TYPE_HEADER = re.compile(r"\b(?:struct|class|actor|enum|extension)\s+([A-Za-z_][A-Za-z0-9_]*)[^{;]*$")
SWIFT_FILE = re.compile(r"([A-Za-z0-9_+]+)\.swift:\d+")


def enclosing_type(code, offset):
    """The innermost type (or extension) whose braces contain `offset` in blanked Swift code, or None at file scope."""
    stack, header_start = [], 0
    for index, char in enumerate(code[:offset]):
        if char == "{":
            match = TYPE_HEADER.search(code[header_start:index])
            stack.append(match[1] if match else None)
            header_start = index + 1
        elif char == "}":
            if stack:
                stack.pop()
            header_start = index + 1
        elif char == ";":
            header_start = index + 1
    return next((name for name in reversed(stack) if name), None)


def swift_selector(key, message, root=common.ROOT):
    """(bundle, test_id) in #659's Swift Testing form, target/Suite/function, or None if it can't be resolved uniquely.

    Parameters are dropped and parameterized cases collapse into their function (the key already holds only the
    name). A free function uses its file stem as the Suite. XCTest keys (`swift:Module.Class/method`) map directly.
    The function is found in the package sources under Tests/<target>/, preferring the file named in the failure.
    """
    name = key.partition(":")[2]
    xctest = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)\.([A-Za-z_][A-Za-z0-9_]*)/([A-Za-z_][A-Za-z0-9_]*)$", name)
    if xctest:
        return xctest[1], f"{xctest[1]}/{xctest[2]}/{xctest[3]}"
    if not re.match(r"^[A-Za-z_][A-Za-z0-9_]*$", name):
        return None
    tests = Path(root) / "Tests"
    stems = list(dict.fromkeys(SWIFT_FILE.findall(message or "")))
    files = [f for stem in stems for f in sorted(tests.glob(f"*/**/{stem}.swift"))] or sorted(tests.glob("*/**/*.swift"))
    verify = importlib.util.spec_from_file_location("verify_selection", common.CI_DIR / "verify_selection.py")
    module = importlib.util.module_from_spec(verify)
    verify.loader.exec_module(module)
    found = []
    for path in files:
        code = module.code_only(path.read_text(errors="replace"))
        for match in re.finditer(rf"\bfunc\s+{re.escape(name)}\s*[(<]", code):
            target = path.relative_to(tests).parts[0]
            found.append((target, enclosing_type(code, match.start()) or path.stem))
    found = list(dict.fromkeys(found))
    if len(found) != 1:
        return None
    target, suite = found[0]
    return target, f"{target}/{suite}/{name}"


def flake_receipts(result, verdict, run_id, protected, root=common.ROOT):
    receipts = []
    for key, entry in sorted(result.get("keys", {}).items()):
        if entry["class"] != "flaky":
            continue
        kind, _, name = key.partition(":")
        message = verdict.get("failed", {}).get(key, "")
        bundle = {"ui": common.UI_TARGET, "hosted": common.UNIT_TARGET}.get(kind)
        test_id = name
        if kind == "swift":
            resolved = swift_selector(key, message, root)
            bundle, test_id = resolved if resolved else (None, name)
        receipts.append({"key": key, "routable": bundle is not None, "kwargs": {
            "test_id": test_id, "bundle": bundle or "unresolved", "run_id": int(run_id or 0), "job_id": None,
            "failure_excerpt": common.neutralize(message, 1000),
            "classification": "flaky", "consecutive_green": 0, "quarantined": False,
            "protected": name in protected or name.split("/")[0] in protected,
            "evidence": f"Rolling run failed on `{verdict['head']}`; the re-run on the same commit passed "
                        f"({entry.get('observed')}).",
        }})
    return receipts


def route_flakes(receipts, github, apply, workdir):
    """Call #659's CLI per routable receipt when it exists; otherwise keep them queued."""
    outcomes = []
    for index, receipt in enumerate(receipts):
        if not receipt["routable"] or not FLAKE_FILER.is_file():
            outcomes.append({"key": receipt["key"], "action": "queued",
                             "why": "no unique target/Suite/function for this Swift test" if not receipt["routable"]
                             else "scripts/ci/flake_filing.py is not on main yet (#676)"})
            continue
        path = Path(workdir) / f"flake-receipt-{index}.json"
        common.write_json(path, receipt["kwargs"])
        args = ["python3", str(FLAKE_FILER), "--repo", github.repo, "--input", str(path)] + (["--apply"] if apply else [])
        done = subprocess.run(args, capture_output=True, text=True)
        outcomes.append({"key": receipt["key"], "action": "filed" if done.returncode == 0 else "queued",
                         "why": common.neutralize(done.stdout[-500:] if done.returncode == 0 else done.stderr[-500:], 500)})
    return outcomes


def apply_actions(github, actions):
    done = []
    for action in actions:
        if action["op"] == "create":
            issue = github.api(f"repos/{github.repo}/issues", "POST", {"title": action["title"], "body": action["body"]})
            done.append({"op": "create", "issue": issue["number"], "keys": action["keys"]})
        elif action["op"] == "comment":
            github.api(f"repos/{github.repo}/issues/{int(action['issue'])}/comments", "POST", {"body": action["body"]})
            done.append({"op": "comment", "issue": action["issue"]})
        elif action["op"] == "close":
            github.api(f"repos/{github.repo}/issues/{int(action['issue'])}", "PATCH",
                       {"state": "closed", "state_reason": action["reason"]})
            done.append({"op": "close", "issue": action["issue"]})
    return done


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=("verdict", "bisect"))
    parser.add_argument("--repo", required=True)
    parser.add_argument("--verdict", required=True)
    parser.add_argument("--bisect", default="")
    parser.add_argument("--reverts", default="")
    parser.add_argument("--run-url", required=True)
    parser.add_argument("--run-id", type=int, default=0)
    parser.add_argument("--apply", action="store_true")
    parser.add_argument("--out", required=True)
    args = parser.parse_args(argv)
    if not re.match(r"^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/actions/runs/\d+(/attempts/\d+)?$", args.run_url):
        raise SystemExit("Unexpected run URL")
    github = common.GitHub(args.repo)
    verdict = common.load_json(args.verdict)
    existing = open_issues(github)
    record = {"apply": args.apply, "mode": args.mode}
    if args.mode == "verdict":
        actions = verdict_actions(verdict, existing, args.run_url)
    else:
        result = common.load_json(args.bisect) or {"keys": {}}
        reverts = common.load_json(args.reverts, {}) if args.reverts else {}
        details = {sha: culprit_details(github, sha) for sha in result.get("culprits", {})}
        actions = bisect_actions(result, verdict, existing, args.run_url, details, reverts)
        sys.path.insert(0, str(common.CI_DIR))
        import importlib.util
        spec = importlib.util.spec_from_file_location("ui_scope", common.CI_DIR / "ui_scope.py")
        scope = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(scope)
        protected = {s for name in ("privacy", "security", "destructive", "data") for s in scope.JOURNEYS[name][1]}
        receipts = flake_receipts(result, verdict, args.run_id, protected)
        record["flake_receipts"] = receipts
        record["flakes"] = route_flakes(receipts, github, args.apply, Path(args.out).parent)
    record["planned"] = actions
    record["done"] = apply_actions(github, actions) if args.apply else []
    common.write_json(args.out, record)
    common.summary([f"### Issue filing ({'applied' if args.apply else 'dry run: nothing written'})", ""]
                   + [f"- {a['op']} {a.get('issue') or a.get('title')}" for a in actions]
                   + [f"- flake {f['key']}: {f['action']} ({f['why']})" for f in record.get("flakes", [])])
    return 0


if __name__ == "__main__":
    sys.exit(main())
