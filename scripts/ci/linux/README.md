# Required Linux leaf tests and the Mac remainder

CI builds byte-identical whole files from `scope.json`: 15 Domain files, six
Transport files and three Adapters files. Two adapter fixtures are UIKit-gated
and provide no Linux runtime coverage. Seven complete existing test files contain
58 declarations; the receipt records discovery and the actual executed count.
This is a dependency-closed leaf slice, not a claim that the Darwin root package
builds on Linux. Larger portability seams are separate work.

`CompanionStreamWork` is a Foundation-only dependency of the selected
`CompanionTextLinks` source. The new `CompanionStreamingWorkTests.swift` remains
on Mac as a whole file: it also exercises `CompanionStore` and
`CompanionPreviewService`, whose dependency closure is outside this leaf slice.
Its assertions are retained unchanged.

`portable.py` copies the original production/tests without rewriting assertions,
checks every copied hash before and after execution, requires every declaration
to execute successfully, and retains complete build/discovery/test logs. Supporting Info.plist
and release-script text are copied unchanged for the existing BuildInfo oracle.
There are no platform substitutes or stubs.

The reusable `ci-linux.yml` job is required by `CI result`. The Mac package job
waits for Linux to pass before starting, preventing avoidable Mac package work
when these portable tests fail. All seven test files also keep running on Mac.
The native Mac coverage ratchet and its denominator are entirely unchanged.
Cross-platform coverage union and exclusion of duplicate Mac tests are deferred:
LLVM LCOV omits some explicit line records that its JSON summary includes. The
experimental union correctly failed closed on a real native profile, so it is
not used here. The WIP is retained separately for a follow-up with real-profile
validation. No coverage baseline is lowered.

`portable.json` records every deferred source/test file explicitly. Security,
CryptoKit, UIKit/ImageIO, platform services and their dependency closure remain
on Mac. #847 guard rails remain on the platform that executes their tests; no
assertion is removed or replaced by a count-only check.

## Timeout evidence

`timing-baseline.json` retains successful job IDs from 40 completed CI runs.
Nearest-rank p95 excludes queue time and failed/cancelled jobs. Recent successful
samples: UI n=9, hosted n=3, packages n=8; iPad has only one recent UI-smoke sample,
so its existing test-step limits and historical worst-case guards are retained.

| Lane | Measured p95 job / test step | Before job / step | After job / step |
| --- | ---: | ---: | ---: |
| UI | 41.90 / 35.53 min | 60 / 45 | 53 / 43 |
| Hosted | 23.95 / 18.43 min | 42 / 25 | 34 / 22 |
| iPad hosted | No recent successful sample | 38 / 25 | 35 / 25 |
| iPad smoke | 10.62 / 7.07 min | 25 / 12 | 22 / 12 |
| Swift packages | 8.48 min | 20 | 12 |

The hosted advisory runtime observation shrinks from six to two minutes; observed
successful probes finished in about 32 seconds. Job limits still include setup,
verification and upload reserves. UI's plan-time ceiling is 35 minutes beneath a
43-minute step; the existing full-run shard target remains 30 minutes, avoiding
extra Mac setups. These limits reduce failed-run waste, not the measured duration
of a successful job. Actual Mac minutes saved are reported from the PR/main run,
not inferred from timeout reductions.

Current successful-run Mac test-runtime savings: **0 minutes**, because native
coverage still requires the duplicate tests. The package timeout cap saves up to
eight minutes on a timed-out PR package job; this is not a steady-state runtime
claim. The required Linux preflight can avoid starting the Mac package job on a
portable regression. Broader offload and measured successful Mac savings follow
in the authorized portability/coverage work.
