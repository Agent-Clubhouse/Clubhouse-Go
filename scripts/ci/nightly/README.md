# Nightly whole-inventory lane (issue #665)

`.github/workflows/ci-nightly.yml` runs at 02:41 UTC, and by hand (`workflow_dispatch`, `ref`) on a release candidate.
It is not a required check. It uses the existing macOS runners, five shards at a time, and free Linux.

| Job | Runner | What |
| --- | --- | --- |
| Nightly plan | Linux | `plan.py`: every UI method exactly once, balanced shards, quarantine split, iPad selection |
| Build for testing, Release build | Mac | as in `ci.yml` |
| Nightly UI NN of K | Mac, `max-parallel: 5` | the shard's selectors; `ci.yml`'s retry and allowance policy; `verify-xcresult.py` and `verify_selection.py` |
| Hosted bundle (iPhone) | Mac | whole `ClubhouseGoTests`, no retries |
| Hosted bundle + iPad UI (iPad) | Mac | whole `ClubhouseGoTests` plus `ci.yml`'s iPad UI regressions, no retries |
| Quarantined UI tests | Mac | `scripts/ci/quarantine.json`'s UI selectors, when there are any; never gating |
| Nightly result | Linux | `collect.py`: outcomes as data, one verdict |

## Data it publishes (artifacts only; no committed file is edited)

- `nightly-results`: `nightly-results.json` (every test: status, attempts, seconds, job, quarantined, protected),
  `failures.json`, `summary.md`. Input for the health report (#654).
- `nightly-timings`: `nightly-timings.json`, one night's `[cost, n, p50, p75, p90, retry]` seconds per UI method in
  #657's row shape. Input for the timing table (#657); tomorrow's plan reads it as `--timings-overlay`.
- `nightly-plan`: the exact plan, with predicted minutes, cost sources and the runner-minute estimate.

## Timings (#657)

Costs come from this lane's previous `nightly-timings` first, then `scripts/ci/ui_timings.json`, read through
`ui_scope.Inventory.seconds` once #657 lands (its fallbacks apply). Before then the planner reads today's
`[seconds, n]` rows, scaled by the measured planning error and retry share, and #657's `[cost, n, p50, p75, p90, retry]`
rows as they are. `nightly-timings.json` uses #657's row shape. Each job also uploads `TestResults/tests.json`, which
`ui_timings.py fold` reads directly.

## Filing (#659 lane B)

`file_failures.py` is a thin adapter over the shared `scripts/ci/flake_filing.py` (`file_test_issue`, PR #676). It
supplies only what the interface leaves to its caller: classification (`slow-flaky` on an exceeded allowance, `flaky`
on a pass after retry, else `hard-red`), consecutive complete green nights from earlier `nightly-results`, the
quarantined and protected flags, the failure excerpt and evidence (attempts, run, last green nightly). It imports the
helper only when the tested commit has it, and is **dry run only** (`dry_run=True` on every call) until the
cross-lane apply contract is agreed. Every record is kept in the `nightly-filing` artifact, filed or not; a shard's
missing results are reported at job level, not filed per test. As a dry run, the `file-issues` job takes no
concurrency group. When applying is enabled it takes #659's canonical lock, the helper's `FILING_CONCURRENCY_GROUP`
(`ci-flake-filing`) with `cancel-in-progress: false` and `queue: max`. GitHub keeps up to 100 pending jobs there and
cancels overflow. A cancelled filing job reports itself in the summary and the `nightly-filing` artifact. The failures
themselves stay in `nightly-results`, so a cancelled filing can be re-filed from that artifact:
`file_failures.py --results <downloaded nightly-results> --history <earlier nights> ...`. The next night also
re-reports any test that is still failing.

## Proof run

A pull request that edits this lane runs only the plan job. Labelled `ci:nightly-proof` (then push or re-run), it runs
every job end to end on a deliberately narrow selection (`plan.py --proof`: two UI shards of two methods, one
quarantined method, one small hosted class on iPhone and iPad, one iPad UI method), about 60 Mac runner-minutes. The
schedule and manual runs never use it.

## Tests

`python3 -m unittest discover -s scripts/ci/nightly/tests`. The plan runs on the real tree; result handling uses trimmed
`xcresulttool` output from real CI runs (`tests/fixtures`).
