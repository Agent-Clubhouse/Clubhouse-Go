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
- `nightly-timings`: `nightly-timings.json`, measured all-attempt seconds per UI method in `ui_timings.json`'s shape,
  plus first-attempt seconds. Input for the timing table (#657); tomorrow's plan reads it as `--timings-overlay`.
- `nightly-plan`: the exact plan, with predicted minutes, cost sources and the runner-minute estimate.

## Filing (#659 lane B)

This lane does not file issues. `failures.json` is the input for `scripts/ci/flake_filing.py` once it lands. Each
entry: `selector` (`Bundle/Class/method`), `status` (`failed`, `passed-on-retry`, `missing-result`), `gating`,
`quarantined`, `protected`, `job`, `attempts` (result and seconds each), `run_url`, `commit`, `event`.

## Tests

`python3 -m unittest discover -s scripts/ci/nightly/tests`. The plan runs on the real tree; result handling uses trimmed
`xcresulttool` output from real CI runs (`tests/fixtures`).
