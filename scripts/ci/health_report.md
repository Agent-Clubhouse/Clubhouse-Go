# Daily CI health

`python3 scripts/ci/health_report.py` uses authenticated `gh api` GET requests
(actions, checks, contents and pull-requests read). Defaults: `ci.yml`, previous 7/30
complete UTC days. `--end 2026-12-01T00:00:00Z --days 9` selects the issue's
Nov 22–Dec 1 baseline; `--fixture FILE --output DIR` runs offline.

The daily Linux workflow publishes Markdown in its job summary and retains
`summary.md` and versioned `health.json` for 90 days. Download JSON from the run's
`ci-health-RUN_ID` artifact. `windows["30 days"].tests` is a planner-consumable map
keyed by bundle/class/method with first-attempt median/p75 seconds and retry cost.

Windows select CI runs by creation time, including all job attempts and their
full durations; merges are PRs merged to the default branch in that same window.
Mac minutes use macOS labels and require runner_name for every outcome, excluding
queued cancellations. Event contributions divide by the same merge count; no
merges produces null. Run green rates use latest conclusions; lane rates include
all job attempts, excluding skipped/neutral/incomplete observations. Main means
head_branch equals the default branch. Timeout counts require an assigned runner and use GitHub's timed_out
conclusion or check-run annotations containing `exceeded the maximum execution time`.
Timeout runner minutes are reclassified from cancelled to timed_out. Queue wait is created→started for assigned, completed Mac jobs.
Verdict time is run creation→last completed job of the latest attempt, grouped by
event/outcome. Percentiles use the plan tools' nearest ranked observation.

XCTest log records reuse the plan's parser format. Tests group by run, bundle and
method; ordered results include in-job retries and later workflow reruns. A
recovered test has a failure followed by a pass. Runs count test executions per
workflow run, not retry attempts. Failed-all means every observed attempt failed;
partial/missing logs cannot prove a final verdict. Retry minutes sum observed
attempts after the first. Logs absent due to expiry, BlobNotFound, permissions or
API errors are listed as missing, never inferred green. Escapes remain null until selection logging
exists. Changes to history, reruns, retention and in-progress runs can change a
past window's numbers; the historical issue baseline is not frozen in the API.

Run `python3 -m unittest discover -s scripts/ci/tests -p test_health_report.py`.

Merged-head gate evidence uses the latest GitHub Actions `CI result` check on the
PR's final head SHA **as of merged_at**, including all check attempts. It is green
only when that check completed successfully before merge. Other completed verdicts
are red; an unfinished or absent gate is unfinished. A missing head identity is
unknown. All shares use every merge in the UTC window as the denominator (null
with zero merges). Later reruns never retroactively turn a red-at-merge PR green;
checks on an older head, the squash commit or another app do not count. Details
retain PR/head/check IDs for audit. Expired check history appears as a missing
gate, so historical shares are limited by GitHub's retained evidence.

Rolling-run breakages already red on their causal PR are explicitly `n/a`, with
null counts/share, until #664 supplies rolling cycles and causal attribution.
Ordinary post-merge failures are not treated as causal evidence.
Log coverage is separate from test outcomes. `log_coverage` records expected,
fetched and missing jobs plus counts by category and final HTTP status. Each
`missing_logs` entry retains its job/run IDs, status, stage, error-body category,
and safe numeric rate-limit counters when returned. Categories distinguish
expired/not-found, forbidden, unauthorized, rate-limited, redirect/download,
timeout, decode, other HTTP/client errors and empty responses. HTTP status is null
when no response was received. Credentials, raw error bodies, signed storage URLs
and redirect headers are never retained. Each download has a 60-second deadline.

An empty test table is explicitly **unknown**, not a zero-flake result. Observed
tables with missing logs are **partial**. Counts only describe retained evidence.

For one read-only log fetch without collection:
`python3 scripts/ci/health_report.py --diagnostic-job JOB_ID` writes diagnostic.json
and summary.md. The existing workflow_dispatch supports `diagnostic_job` for this
mode, and `window_days=7` for a bounded full-collection proof. Its default remains
7/30-day reports. Neither mode broadens the existing read-only permissions.

Confirmed first-run cause: hosted gh 2.105.0 returned HTTP 200 from blob storage but
rejected every log with “the response contains terminal escape sequences”. The
same job succeeded with local gh 2.86.0 and with curl using the hosted read-only
token (200, 27,086 bytes). Diagnostic run: 46594996056. This was CLI output safety
behavior, not missing Actions permission or forwarded blob authorization.

The collector detects `--allow-escape-sequences` in `gh api --help` and uses it
only for log responses captured in memory. Older clients keep their original
invocation. Raw captured bytes are never printed: the API wrapper strips ANSI,
OSC (including hyperlink/title/clipboard payloads), C1 and other control bytes
before returning logs to any parser/filing consumer. Parsing and error reporting
sanitize again. The normal CLI protections for interactive output remain intact.
See [GitHub CLI's API options](https://cli.github.com/manual/gh_api).

Single-log diagnostics also record the gh version and curl HTTP/exit status and
byte count. Curl uses the same existing workflow token via stdin config, keeps it
off argv, drops auth on cross-host redirects, and deletes its temporary body file.
No signed URL, response headers, credential or raw log body enters the artifact.

Swift Testing package outcomes prefer `swift-package-test-receipts` XML artifacts.
A receipt belongs only to the package job whose start/completion bracket its
creation, so an earlier attempt cannot overwrite a later rerun. XML is read in
memory with size bounds; archive paths are never extracted. Older runs fall back
to their first Swift Testing invocation in the job log. Later constrained-pool
probes do not become retries of the full suite. XCTest records remain supported.

Package selectors use `test target/Suite/function`, dropping parameter values.
Free functions use the source file stem as Suite, resolved from `Tests/` declarations.
Ambiguous names and declarations absent from the collector's checkout remain
explicit gaps; they are never guessed. Any failing parameter case makes the
function fail for that job, preventing a passing sibling from creating a false
recovery. Failure excerpts are sanitized before JSON or filing consumption.

`swift_testing_coverage` reports receipt/log jobs, mapped function observations,
and gap counts; `swift_testing_gaps` retains per-job details. Missing summaries,
incomplete inventories, ambiguous names and malformed receipts make coverage
partial or unknown. An intact historical log can replace an expired/unavailable
receipt. Receipt parsing gaps remain visible even if fallback finds observations.
These package observations feed the existing per-run failure/recovery table and
filing adapter; protected security methods remain ineligible for quarantine.

Parser tests: `python3 -m unittest discover -s scripts/ci/tests -p test_swift_test_results.py`.
