# Shared test-issue filing API (#659 / #665)

Import `scripts/ci/flake_filing.py` and call:

```python
file_test_issue(api, test_id="Class/method", bundle="ClubhouseGoUITests",
                run_id=123, job_id=456, failure_excerpt="assertion ...",
                classification="flaky", consecutive_green=0,
                quarantined=False, protected=False, dry_run=True,
                evidence=None)
```

`classification` is `flaky`, `hard-red`, or `slow-flaky`. `job_id` is optional.
`evidence` is optional Markdown with counts, last-green commit, and run links.
The caller owns classification, counting complete consecutive green runs, and the
protected-test policy. This module never changes test selection or quarantine.
`api` is `GitHub("owner/repo")`, or an adapter with `repo`, `all(path)`, and
`request(path, method, body)`. Returns `{action, issue, key, body}`.

The dedupe key is an HTML marker `<!-- ci-flake:SHA256 -->` derived from the full
`bundle/Class/method` selector. It searches open and closed issues and reopens the
same issue when the test fails again. Titles are `CI flaky: Bundle/Class/method`
(or `hard-red` / `slow-flaky`); protected proofs get a `[protected]` prefix and
priority text. Labels are existing repository labels `bug` and `help wanted`.
Updates preserve other labels and human text outside the managed marker block.

Three supplied consecutive complete green executions close an unquarantined test
issue. Quarantined issues stay open until their removal lands; quarantine policy
requires 20 consecutive passes, independently of this filing lifecycle. A later
failure reopens the same selector-keyed issue. Supplying one or two green
executions performs no write. A green test with no existing issue creates none.

Dry-run is the default: reads issues and returns the planned change, never writes.
CLI: `python3 scripts/ci/flake_filing.py --repo owner/repo --input receipt.json`
where the JSON object contains the keyword arguments above. Add `--apply` to
write. CLI always controls dry-run; an input JSON field cannot override it.
Writes require `issues: write`; reads require issue access. No contents/PR writes
or merge permissions are needed by this shared helper. Callers must serialize
filing runs for a repository to prevent simultaneous first-create races.

All jobs performing apply calls must use job-level concurrency:

```yaml
concurrency:
  group: ci-flake-filing
  cancel-in-progress: false
  queue: max
```

The module exports `FILING_CONCURRENCY_GROUP = "ci-flake-filing"`. Inside a job,
apply calls run sequentially. The same lock is shared with #664 rolling-breakage
filing, which uses its own `ci-break:` marker namespace, distinct from this
module's `ci-flake:` namespace. A queued filing waits and never cancels another.

`queue: max` is needed to keep multiple pending jobs: without it GitHub replaces
the previous pending job even with `cancel-in-progress: false`. GitHub queues up
to 100 pending jobs; overflow is canceled by the platform. See
[concurrency documentation](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency).

Swift Testing identifier seam (#659/#665):

```python
swift_testing_selector(test_target, function_name, *, suite=None, source_file=None)
```

Returns `<SwiftPM test target>/<Suite type name>/<function name>`. Parameters and
parameterized case suffixes are removed, so all cases share one function issue.
A module-qualified suite drops the test target's module prefix. Free functions
require `source_file` and use its file stem as Suite; a generic XML suite must not
replace that identity. Missing source identity fails explicitly. Example:
`swift_testing_selector("ClubhouseTransportTests", "closeSocket(code:)",
suite="SocketTests")` yields `ClubhouseTransportTests/SocketTests/closeSocket`.
This helper is included in the #659 integration PR, leaving #676's accepted head
unchanged.
