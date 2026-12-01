#!/usr/bin/env python3
"""Open a revert PR for a deterministic rolling failure pinned to one commit (#664, section 3). Never merges.

Eligible: a culprit from bisect_plan.py where every key pinned to it is `pinned` (the head reproduced the failure, the
culprit's parent passed, every later probed commit failed), the culprit is a single-parent commit on main's first-parent
history, and `git revert` applies cleanly onto the run's head.

Writes are limited to:
  - pushing exactly `refs/heads/ci-rolling/revert-<12 hex>` (asserted here; never main, never a force push);
  - opening one PR from that branch to main, unless an open PR from it already exists (dedupe).
Dry-run is the default; the workflow passes --apply only when CI_ROLLING_APPLY is `true`.

GITHUB_TOKEN limitation (documented in README.md): a branch pushed and a PR opened with GITHUB_TOKEN start no
workflow, so the PR has no gate run until a person or agent with write access starts one (close and reopen the PR, or
push a commit to it). The PR body says so. If the repository doesn't allow Actions to create pull requests, the
branch is still pushed and the issue gets a compare link instead.

Usage: revert.py --repo R --bisect bisect.json --verdict verdict.json --run-url URL [--apply] --out reverts.json
"""
import argparse
from pathlib import Path
import re
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

BRANCH = re.compile(r"^ci-rolling/revert-[0-9a-f]{12}$")


def eligible(result):
    """{culprit sha: [keys]} where every key pinned to that commit is deterministic."""
    out = {}
    for sha, keys in (result.get("culprits") or {}).items():
        if common.SHA.match(sha) and keys and all(result["keys"].get(k, {}).get("class") == "pinned" for k in keys):
            out[sha] = sorted(keys)
    return out


def branch_for(sha):
    name = f"ci-rolling/revert-{sha[:12]}"
    if not BRANCH.match(name):
        raise SystemExit(f"Refusing branch name {name}")
    return name


def body(sha, keys, verdict, run_url, subject):
    return "\n".join([
        f"Reverts `{sha}` ({common.inline(subject, 150)}).", "",
        f"The rolling post-merge run at `{verdict['head']}` ({run_url}) found these failures, and its bisect pinned "
        "them to this commit: they failed on it and on every later commit probed, passed on its parent, and "
        "failed again when re-run on the head.", "",
        *[f"- `{k}`" for k in keys], "",
        "**This PR was opened automatically and is never merged automatically.** Merge it, or fix forward, through the "
        "normal gate.", "",
        "**No CI has run on this PR yet.** PRs opened with the workflow's GITHUB_TOKEN don't start other workflows. "
        "To run the gate, someone with write access closes and reopens this PR, or pushes a commit to its branch.", "",
        "_Opened by `.github/workflows/ci-rolling.yml` (#664)._",
    ])


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True)


def prepare(sha, head):
    """Revert `sha` on a local branch from `head`. Returns (branch, problem)."""
    parents = git("rev-list", "--parents", "-n", "1", sha).stdout.split()[1:]
    if len(parents) != 1:
        return None, "the commit is not a single-parent commit, so it isn't reverted automatically"
    if git("merge-base", "--is-ancestor", sha, head).returncode != 0:
        return None, "the commit is not in the head's history"
    branch = branch_for(sha)
    if git("checkout", "-q", "-B", branch, head).returncode != 0:
        return None, "could not create the local branch"
    done = git("revert", "--no-edit", sha)
    if done.returncode != 0:
        git("revert", "--abort")
        return None, "the revert does not apply cleanly on the head"
    return branch, None


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--repo", required=True)
    parser.add_argument("--bisect", required=True)
    parser.add_argument("--verdict", required=True)
    parser.add_argument("--run-url", required=True)
    parser.add_argument("--apply", action="store_true")
    parser.add_argument("--out", required=True)
    args = parser.parse_args(argv)
    github = common.GitHub(args.repo)
    verdict = common.load_json(args.verdict)
    head = common.require_sha(verdict["head"], "head")
    result = common.load_json(args.bisect) or {}
    outcome = {}
    for sha, keys in eligible(result).items():
        branch = branch_for(sha)
        owner = args.repo.split("/")[0]
        try:
            pulls = github.api(f"repos/{github.repo}/pulls?state=open&head={owner}:{branch}") or []
        except common.GitHubError:
            pulls = []
        if pulls:
            outcome[sha] = pulls[0]["html_url"]
            continue
        subject = git("log", "-1", "--format=%s", sha).stdout.strip()
        branch, problem = prepare(sha, head)
        if problem:
            outcome[sha] = f"not opened: {problem}"
            continue
        if not args.apply:
            outcome[sha] = f"dry run: would push {branch} and open a revert PR"
            continue
        push = git("push", "origin", f"HEAD:refs/heads/{branch}")
        if push.returncode != 0:
            outcome[sha] = "not opened: the push was refused"
            continue
        try:
            pr = github.api(f"repos/{github.repo}/pulls", "POST", {
                "title": f"Revert {sha[:12]}: {common.neutralize(subject, 150)}"[:200], "head": branch, "base": "main",
                "body": body(sha, keys, verdict, args.run_url, subject), "maintainer_can_modify": True})
            outcome[sha] = pr["html_url"]
        except common.GitHubError:
            outcome[sha] = (f"branch pushed, PR not opened (Actions may not create PRs here): "
                            f"https://github.com/{github.repo}/compare/main...{branch}")
    common.write_json(args.out, outcome)
    common.summary(["### Revert PRs" + ("" if args.apply else " (dry run)"), ""]
                   + ([f"- `{sha[:12]}`: {text}" for sha, text in outcome.items()] or ["- none eligible"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
