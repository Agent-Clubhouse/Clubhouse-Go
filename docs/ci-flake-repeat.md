# Investigating a flaky test in CI

`CI repeat (flake investigation)` (`.github/workflows/ci-repeat.yml`) runs the tests you name N times on one macOS
job. Use it instead of labelling a pull request `ci:full`: that takes every lane and every UI shard to look at one
test.

## Run one class N times

```sh
gh workflow run ci-repeat.yml -R Agent-Clubhouse/Clubhouse-Go --ref main \
  -f tests=CompanionSettingsRegroupUITests -f iterations=20
```

Or in GitHub: Actions → CI repeat (flake investigation) → Run workflow.

`--ref` picks the branch to test. To test one commit (a bisect step, a release candidate) add `-f ref=<sha>`.

## Inputs

| Input | Default | Meaning |
| --- | --- | --- |
| `tests` | required | `Class` or `Class/testMethod`, separated by spaces or commas. These are UI tests; prefix `ClubhouseGoTests/` for hosted unit tests (XCTest classes or Swift Testing suites). |
| `iterations` | `10` | Runs of each test, 1–100. |
| `ref` | branch of the run | Commit, branch or tag to test. |
| `device` | `iphone` | `iphone` or `ipad`. |
| `until_failure` | `false` | Stop at the first failure. |
| `relaunch` | `true` | A new test process for every iteration. Turn off to look for state carried between runs. |

Several tests at once:

```sh
gh workflow run ci-repeat.yml -R Agent-Clubhouse/Clubhouse-Go --ref my-branch \
  -f tests='FeedbackTriggersUITests/testClearQueuedFeedbackIsReachableFromEnrollmentSheetAndSettings CompanionAgentTreeUITests' \
  -f iterations=15 -f device=ipad
```

## Read the result

The run summary has one row per test: runs, passed, failed, skipped. Nothing is retried, so one failed iteration
fails the run. It also fails if a selected test produced no result, or ran fewer times than asked. The
`repeat-results` artifact holds the result bundle and the full log for seven days.

A run cut off at the 90-minute test deadline usually leaves no complete result bundle, so there is no table: the report
says `No readable test details`. The iterations that did finish are in `xcodebuild-repeat.log`, and the first failure
of each test is annotated on the run. Ask for fewer iterations or tests and run it again.

A mistyped name fails the Linux plan job, before a macOS runner is used.

## Size

The job spends about 8 minutes building and booting, then the test time × iterations. The test step stops at 90
minutes, so size a long class accordingly (`scripts/ci/ui_timings.json` has each test's measured seconds). The macOS
pool is shared with the desktop repository: ask for the iterations the question needs.
