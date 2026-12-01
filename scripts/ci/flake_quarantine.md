# Advisory flake detection and quarantine (#659)

`flake_filing.py` is the stable shared issue API for nightly consumers (#665).
`flake_quarantine.py` adds registry decisions; it does not select or skip tests.
`quarantine.py` validates exact bundle/class/method entries and rejects protected
security, privacy and data-loss proof classes/methods. The checked-in registry
starts empty. Entries contain `selector`, positive issue number, ISO `date`, and
`reason`; applying changes requires every referenced issue to be open.

Observation JSON is `{schema_version: 1, observations: [...]}`. Each record has
`selector`, `run_id`, optional `job_id`/`run_attempt`, `head_sha`, `branch`,
`created_at`, `url`, `complete`, and ordered `outcomes` (`failed`/`passed`). Optional
`failing_output` retains an excerpt. Optional `test_timed_out` is per-test evidence,
never inferred from job timeout. Optional `bisect_no_revert: true` must come from
#664's bisect result, never from missing evidence.

`plan(observations, registry, today, default_branch='main')` returns actions without
network writes. `reconcile(..., api, ...)` opens/updates test issues and proposes a
quarantine PR, never merges it. CLI is dry-run unless `--apply` is supplied:

```sh
python3 scripts/ci/flake_quarantine.py --observations flake-observations.json
```

Thresholds examine the last 20 main observations: two failed-first/retry recoveries
or a failed-then-passing rerun on the same commit classify flaky; three consecutive
all-failed executions classify broken, with quarantine withheld until explicit
bisect evidence rules out a revert; two explicit test timeouts classify slow-flaky.
Protected selectors only file priority issues. PR-only signals only file issues.
Twenty consecutive complete all-pass main observations propose removal. Incomplete
observations break the passing streak. The issue stays open while removal is a PR,
and closes on a subsequent run after removal lands. Quarantines are reflagged at
14 days. No seed failures are asserted from historical prose.

`flake_observations.py` reuses the daily health API/log measurement logic, including
all attempts. It reads only trusted main-branch observation artifacts from the
filing workflow, replaces rerun records, and retains the last 20 observations per
selector/branch. Bootstrap and weekly refresh fetch seven days; CI completion
updates only that run. Missing logs make its observations incomplete. XCTest logs
provide retry ordering, failing context and run/job links; Swift Testing formats
without XCTest records remain unavailable until their receipts are integrated.

The separate Linux workflow is advisory, serialized, and uses a write token only
on default-branch runs. PR execution tests inert fixtures with read-only contents
access and uploads explicitly named fixture decisions. No `ci:full` is requested.
GitHub must allow Actions to create PRs; denied writes fail the advisory job and
leave its observations/actions artifacts for diagnosis. Registry PRs opened with `GITHUB_TOKEN` need a human to approve their CI runs
([GitHub token behavior](https://docs.github.com/en/actions/concepts/security/github_token)).
They then run existing checks and follow the project's existing landing process.
An App token for unattended CI starts is a later user decision; this change makes
no token/settings changes and forces no workflow dispatches. They are not
auto-merged by this helper.

Verifier integration preserves #656’s atomic fresh details export. The verdict
exempts only exact listed failures with detail counts matching the SDK summary;
at least one passing test remains mandatory; infrastructure failures, unreadable/missing details and all protected tests stay
gating. Strict retry checks still apply to unlisted tests, while all retry and
quarantine observations remain reported. The selection verifier validates the
registry and retains every execution requirement. Selection remains unchanged: quarantined tests run and report, with only their
individual failures excluded from the verdict. Missing or unexplained skipped
results must remain failures, including for quarantined tests.

`flake_evidence.json` keeps explicitly verified historical flake evidence separate
from measured threshold observations. The protected PinnedWebSocket close-code
flake is recorded with main/PR run IDs and matching excerpts; it cannot enter the
quarantine registry. Historical failure-only evidence does not invent a recovery.

The filing workflow checks that every registry issue is open with read-only issue
access, including on registry PRs. Its applying job remains advisory, and neither
required checks nor repository settings are changed. Managed issue excerpts strip
terminal sequences/controls while preserving human text outside the managed block.

The observation collector imports `health_report.API` and its sanitizer at runtime,
so it reuses #688's capability-detected escape flag and safe log text. Land #688
before this automation runs. No second raw `gh api` log downloader is maintained.
Applying changes writes issues and `automation/quarantine-*` proposal branches;
main is read only as the PR base. It never writes main content/refs or merges PRs.
