# Rolling post-merge runs on main (#664)

`.github/workflows/ci-rolling.yml` and the scripts here. **Not a required check. No ruleset, branch-protection or
settings change. No secrets. Never merges anything.**

## What a cycle does

| Step | Where | Script |
| --- | --- | --- |
| Find the range: from the last *covered* rolling run's head to main's head (first-parent) | Linux | `plan.py` |
| Scope: union of the gate's impact selection (`ui_scope.plan`, unchanged) for every commit, plus carried work, plus the full hosted bundle, full Mac `swift test` + coverage ratchet (+ vendor, icon hold, Framebriar), Release when release-sensitive, iPad when needed | Linux | `plan.py` |
| Balance UI selectors over ≤ 4 shards (longest first onto the lightest; classes over the target split into methods) | Linux | `plan.py` |
| Run with the gate's own oracles: UI retries ×3 with retries reported, hosted/iPad no retries, `verify-xcresult.py`, `verify_selection.py` | Mac | workflow |
| Reduce each job to an outcome record (keys, bounded messages, complete or not) | Mac | `results.py` |
| Verdict: green / red / incomplete / docs-only; covered or not | Linux | `verdict.py` |
| File one issue per breakage (dry-run by default) | Linux | `file_issues.py verdict` |
| Bisect only the failing keys over the range, ≤ 3 rounds × ≤ 3 probes | Linux + Mac | `bisect_plan.py`, `probe.py` |
| Revert PR for a deterministic failure pinned to one commit (dry-run by default; never merged) | Linux | `revert.py` |
| Comment the bisect result; route non-reproducing failures to #659 | Linux | `file_issues.py bisect` |

Nothing is narrowed. Over capacity (4 shards × 30 planned minutes), protected security/privacy/data-loss proof
classes and last cycle's failing tests still run; smoke next; the remainder is **carried** to the next run in the
verdict and listed in the summary. A job with no usable result makes the run *not covered*, so the next run re-plans
the same range. Tests removed from the source are listed, not silently dropped.

## Cadence and concurrency

- Hourly cron. `plan.py` makes the run a no-op if main hasn't moved since the last covered run, or if the last run
  started < 55 minutes ago (`workflow_dispatch` with `force` skips only the interval guard). Failing keys are re-run
  when main next moves (a fix lands), not every hour on the same commit.
- One run at a time: workflow concurrency group `ci-rolling`, `cancel-in-progress: false`. A second scheduled run
  waits; GitHub keeps one pending run in that group, so further cron ticks replace each other. That's harmless (the
  next run takes the whole range).
- `pull_request` that edits this lane: Linux plan-only dry run (tests + plan); no Mac job, no verdict, no writes.

## Mac budget (5 runners shared with PR gates)

- Swift lane and build in parallel (2), then up to 3 test jobs (`max-parallel: 3`) plus the Release build (after the
  Swift lane): **at most 4 of 5 Mac runners**, one always left for gates. Bisect probes: `max-parallel: 3`.
- Cost per cycle, from #653's measured overheads (`plan.COST`): baseline about **45 Mac runner-minutes**
  (build 9, Swift 12, hosted 24), plus **7 + 1.15 × planned minutes per UI shard**, plus Release 12 and iPad 22 when
  needed. Dry run on main's last 10 commits: **about 84**. Worst case (4 full shards, Release, iPad): **about 245**.
  #664's target is about 90 a cycle; the hourly cadence with typical ranges sits near that.
- Bisect, only on a red run: each probe is build + only the failing tests, about 12–20 Mac minutes. Typical range of
  5 commits: 2 rounds, 3–5 probes (about 45–100). Hard bound: 9 probes.

## Bisect bounds and classes

- Keys: `ui:Class/method`, `hosted:Class/method`, `swift:name`, `lane:<name>` are bisected; `ipad:` and `infra:` are
  not. At most 6 new keys per run (`verdict.MAX_BISECT_KEYS`); the rest are filed and listed as not bisected.
- Round 1 re-runs the head (reproduction on the **same commit**) plus 2 points; rounds 2–3 probe 3 points each.
  Any culprit in a range of up to **47 commits** is pinned (tested exhaustively); longer ranges are **narrowed**.
- Classes, reported as observed: `flaky` (did not reproduce on the same commit → #659's path), `infra` (head probe
  produced no result), `pre-existing` (fails on the base), `inconsistent` (a pass after a fail), `pinned`,
  `narrowed`, `not-bisected`. Only `pinned` with a reproduced head is eligible for a revert PR.
- UI probes use the gate's retries; a UI "fail" means every attempt failed. A probe of an old commit is built from
  that commit and read with the head's scripts.

## Writes, permissions and the dry-run switch

- Every job has its own minimal `permissions:`; the workflow default is `{}`. Writers: `file-breakage` and
  `file-bisect` (`issues: write`), `revert` (`contents: write`, `pull-requests: write`). Everything else is read-only.
- **Dry-run until coordinated.** Writers apply only when the repository variable `CI_ROLLING_APPLY` is `true`. It is
  unset; nobody needs to create it until the owner decides. Dry runs record the planned writes in artifacts
  (`rolling-filing-*`, `rolling-reverts`) and the run summary.
- Applying writers take #659's shared lock: job-level `concurrency: {group: ci-flake-filing, cancel-in-progress:
  false, queue: max}` (lane B exports `FILING_CONCURRENCY_GROUP`; a test checks the two match once #676 lands).
  Dry-run jobs take no shared group: a job-level `concurrency` can't be omitted by an expression, so a dry run gets
  `ci-rolling-dry-run-<run id>-<job>`, unique to that one job, which never contends with anything and so behaves as
  no group. Consequently **while dry-run, the apply serialization (the shared lock and its queue) is not exercised**.
- GitHub keeps up to 100 pending jobs per group and cancels overflow; nothing here promises a writer is never
  cancelled. "Filing status" reads `needs.<job>.result`, so it reports a writer that was cancelled or failed, even
  one cancelled while still pending, which never started and so wrote no in-job record or artifact of its own. The
  recovery source is the `rolling-verdict` and `rolling-bisect` artifacts (90 days); the next run re-files any
  still-failing key without an open issue.
- **Write scopes in dry run.** The writer jobs' GITHUB_TOKEN carries the same write scopes (`issues`, or `contents` +
  `pull-requests`) whether or not they apply; job permissions can't depend on a variable. What keeps a dry run from
  writing is the code: without `--apply` the scripts only read and record planned writes, and the revert checkout
  keeps no credentials (`persist-credentials` is false unless applying). Apply stays off until the user chooses the
  token (GITHUB_TOKEN or an App token).
- The revert job pushes exactly `refs/heads/ci-rolling/revert-<12 hex>` (asserted), never main, never forced, and
  opens a PR. Its checkout keeps credentials only when applying.

## Issue identity

- Breakage issues carry `<!-- ci-break:KEY -->` per key (distinct from #659's `<!-- ci-flake:SHA256 -->`). Open issues
  by `github-actions[bot]` are read each run: one new issue per breakage; a key with an open issue gets one comment;
  still-failing keys are quiet; keys passing again get one comment (a person closes it).
- An issue whose keys all turned out non-reproducing is closed as not planned, saying why; the flake goes to #659.
- Authors appear in code spans and failure text is neutralised (no `@` or `#` notifications, no forged markers,
  fences can't be closed early, length bounded).

## #659 seam (non-reproducing failures)

`file_issues.flake_receipts` turns each `flaky` key into the keyword arguments of #659's `file_test_issue`
(`classification="flaky"`, `protected` from `ui_scope.JOURNEYS`). UI and hosted keys use `bundle/Class/method`.
`swift:` keys use #659's Swift Testing form (`file_issues.swift_selector`): bundle = the SwiftPM test target and
test_id = `target/Suite/function`, parameters dropped and parameterized cases collapsed into the function, a free
function's Suite being its file stem (e.g. `CompanionDomainTests/CompanionTerminalTests/aBusyDesktopIsRetriableUnderTheSameIDAndNeverSpawns`).
The function is located under `Tests/<target>/`, preferring the file named in the failure; one that can't be resolved
uniquely stays queued. If `scripts/ci/flake_filing.py` exists on main (#676), its CLI is called per receipt, with
`--apply` only when this run applies. Until then receipts are kept in the `rolling-flake-receipts` artifact
(90 days). Nothing is copied from or written to `flake_filing.py`.

## #657 seam (timing table)

Costs come from `ui_scope.Inventory.minutes`, so #657's table (`cost = p75 + retry`, class-median fallback) is used
as soon as it lands, with no change here. Shards upload `TestResults/tests.json` in `rolling-test-results-*`, which
#657's `fold` reads. `ui_scope.pack` is lane A's; when its balanced form lands, `plan.balance` can defer to it. Until
then this lane balances with the same algorithm and a 4-shard cap.

## Known limits (honest)

- **GITHUB_TOKEN can't trigger workflows.** Issues and PRs it creates start no run, so a revert PR has **no gate run**
  until someone with write access closes and reopens it or pushes to its branch. The PR body says so. Dispatching
  ci.yml automatically would run its manual (every lane) mode, far over budget, so it isn't done. No PAT is used.
- If the repository doesn't allow Actions to create PRs, the branch is pushed and the issue gets a compare link.
- **No hosted Mac proving run yet.** `workflow_dispatch` and `schedule` only work once this file is on main; before
  that, the only hosted proof is the Linux plan-only PR dry run (the planner and its tests ran hosted; no Mac job did).
- `ci.yml` still runs on every push to main (#664 asks for no tests on push); lane A removes that once this lane is
  proven on main. `changes.py` treats `scripts/ci/rolling/**` and this workflow as unknown, so PRs editing them take the broad
  tier in ci.yml (#662 seam).
- iPad failures are filed but not bisected. Bisect probes match Swift Testing tests by function name (`swift test --filter`).
- "Post the breakage to the Dispatcher" (#664) isn't possible from Actions; the auto-filed issue is the signal.

## Tests

`python3 -m unittest discover -s scripts/ci/rolling/tests` (also run by the Plan job). Fixtures are real CI results
(see the test module's docstring).
