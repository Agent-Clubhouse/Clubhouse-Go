# Fast Mac advisory experiment (#661)

This new workflow is additive. It never edits or replaces `ci.yml`, its planner,
package coverage, native/hosted/iPad inventory, Release, or any required check.
The proposed rolling replacement in #664 does not exist yet and is not assumed.
It is opt-in: it runs only for a non-draft PR carrying the `ci:fast-mac` label
(on labelling, `ready_for_review`, or opened/reopened/synchronize). Unlabelled PRs
never start it, so it cannot queue ahead of required lanes or desktop release
jobs on the shared hosted macOS capacity (#851). Auto-merge state has no role. One standard macos-26 runner is used; no extra
capacity, larger runners, protection changes or spending is requested.

The planner reuses the existing fixed eleven-method smoke **including #660**.
Edited UI/hosted suites are whole and mandatory. Touched privacy, security,
destructive and data-integrity areas retain their whole proof classes (including
expanding the destructive method to its entire class), plus matching hosted
classes, even over budget. Hub line hunks are matched to brace-bounded enclosing declaration names in both
current source and the old source (including deletion-only edits). This is a
structural name map, not Swift semantic dependency analysis. Parameter-default
closures do not terminate a function header. Each before/after hunk records its
own mapping, so a mapped hunk cannot hide a separate unplaced hunk; unplaceable
owners remain explicit deferrals. Failure to read an existing old source fails
the plan rather than losing a deleted line's owner. Unplaced files and every omitted method
are explicit manifest entries. No
ordinary broad-tier expansion is added to this advisory experiment. Ordinary
area hosted suites are ordered by p75 cost and use at most 180 discretionary
seconds. Edited/protected scopes are never cut to meet that budget. Package-only
tests still belong to unchanged CI, not this simulator bundle.

`scripts/ci/ui_timings.json` preserves Cracked's Dec 1 per-UI-method data and derives hosted
first-attempt p50/p75 from its `attempts.jsonl.gz` since Nov 22. Unknown methods
reserve 60s each. Both pass/fail historical costs are observations, not upper
bounds. Fixed smoke is 332.5s summed p75; adding a 420s build/setup envelope gives
752.5s (12m32.5s), a model only. Selected protected scopes can exceed 15 minutes
and are reported honestly; the job's 45-minute cap is not a success waiver.
This first run cannot establish p50/p90 or throughput across five slots.

One job builds for testing while bootstatus waits on a **fresh owned** iPhone
simulator. Keyboard preferences are written only after successful readiness;
build and boot must both pass. Deinit policy and its controls still execute.
Tests run without additional retries. Strict xcresult verdict and every selected
method's terminal inventory are checked separately, even when the verdict is
red. Swift Testing structs require their original qualified nodeIdentifier.
A complete passing bundle may tolerate only xcodebuild 65, not arbitrary errors.
The artifact retains raw logs, xcresult, actual commands/timestamps, selected and
deferred inventories, unknown estimates and all failure dispositions. Cleanup
targets only this job's UUID, never a shared/default simulator.

Sixteen local controls exercise budget/ownership/protected/hub/deferred behavior and nine
real runner-tail scenarios with fake SDK commands but the real verifier and
inventory (passing/65, assertion-red, missing, empty, export/tool/build/readiness
errors). They do not establish SDK/native runtime acceptance. The PR's ordinary
hosted advisory run supplies that evidence; no separate dispatch is needed.
