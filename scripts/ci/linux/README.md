# Required Linux leaf tests and the Mac remainder

CI builds byte-identical whole files from `scope.json`: 14 Domain files, six
Transport files and three Adapters files. Two adapter fixtures are UIKit-gated
and provide no Linux runtime coverage. Seven complete existing test files contain
58 declarations; the receipt records discovery and the actual executed count.
This is a dependency-closed leaf slice, not a claim that the Darwin root package
builds on Linux. Larger portability seams are separate work.

`portable.py` copies the original production/tests without rewriting assertions,
checks every copied hash before and after execution, requires every declaration
to execute successfully, and exports LLVM line coverage. Supporting Info.plist
and release-script text are copied unchanged for the existing BuildInfo oracle.
There are no platform substitutes or stubs.

The reusable `ci-linux.yml` job is required by `CI result`. The Mac package job
waits for its same-run artifact. `mac_remainder.py validate` checks the exact
checkout SHA, scope hash, complete inventory and original source/test hashes.
Only then does `GO_CI_MAC_REMAINDER=1` exclude those whole test files in the root
manifest. Normal local package runs still execute every test.

The ratchet stays on Mac. `scripts/coverage.sh` retains native instrumentation as
the line denominator and unions Linux covered line numbers only for hash-verified
identical source files. Linux-only executable lines cannot enlarge or shrink the
native denominator. Native LCOV must agree exactly with native JSON counts;
missing files, empty imports and mismatched receipts fail closed. Other LLVM
metrics remain native-only and are labelled accordingly. No coverage baseline is
lowered, and portable tests are still required to pass before their coverage is
accepted. `coverage-native.json` preserves the original Mac result.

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
