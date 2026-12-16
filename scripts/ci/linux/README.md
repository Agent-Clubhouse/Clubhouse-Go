# Required Linux package tests and the Mac remainder

CI builds byte-identical whole files listed in `scope.json`: 77 Domain files,
30 Transport files and 24 Adapter files. UIKit-gated fixtures and Darwin-only
localized presentation methods provide no Linux runtime coverage. The selected
56 Domain and 18 Transport test/helper files contain 577 test declarations;
the receipt records actual discovery and execution, including parameterized cases.
The closure includes the real Store, projector, markdown, decoding and value logic.
The Foundation-only `CompanionStreamWork` counter and `CompanionStreamRevision` append witness are included for the selected Store, model and text-link sources.
It does not claim that the Darwin root package builds on Linux. Bonjour discovery
and its real NetService tests stay on Mac; Linux Foundation has no NetService.
Foundation Markdown inline intents are also Darwin-only, so the renderer, slicing
and their dependent tests stay on Mac. Portable bookmarks use the same shared
150-entry token without depending on rendering. Mixed hash tests remain on Mac.

Data declarations are separated from image ingestion and pinned transport. The
client-info cache uses the same OSAllocatedUnfairLock on Darwin and an NSLock on
Linux; both serialize the same computation. No SDK hash or image implementation
is substituted. Existing Markdown and OpenTelemetry dependency versions match
the root manifest; there is no new dependency.

`portable.py` copies the original production/tests without rewriting assertions,
checks every copied hash before and after execution, requires every declaration
to execute successfully, and retains complete build/discovery/test logs. Supporting fixtures, Info.plist
and release-script text are copied unchanged for the existing oracles. Independent
discovery and terminal-result counts also cover duplicate bare test names.
There are no platform substitutes or stubs.

The reusable `ci-linux.yml` job is required by `CI result`. The Mac package job
waits for Linux to pass before starting, preventing avoidable Mac package work
when these portable tests fail. All selected test files also keep running on Mac.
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
| Swift packages | 8.48 min | 20 | 20 (lowered to 12 in #941; restored to 20 in #1304) |

The hosted advisory runtime observation shrinks from six to two minutes; observed
successful probes finished in about 32 seconds. Job limits still include setup,
verification and upload reserves. UI's plan-time ceiling is 35 minutes beneath a
43-minute step; the existing full-run shard target remains 30 minutes, avoiding
extra Mac setups. These limits reduce failed-run waste, not the measured duration
of a successful job. Actual Mac minutes saved are reported from the PR/main run,
not inferred from timeout reductions.

Current successful-run Mac test-runtime savings: **0 minutes**, because native
coverage still requires the duplicate tests. The package timeout cap was lowered
from 20 to 12 minutes in #941 and later restored to 20 minutes in #1304 after
passing package jobs approached 12 minutes. The required Linux preflight can avoid starting the Mac package job on a
portable regression. The broader portable closure is proven independently before duplicate Mac tests
can be removed with a validated coverage union. No successful-run Mac speedup is
claimed merely because Linux now executes more tests.

## Adding package files

New Domain/Transport files referenced by Linux-scoped files must be added to
scope.json. Check the dependency closure when extracting types into a new file;
a successful Mac build does not prove the Linux projection builds.

Plan checks changed scoped callers against existing unscoped files and newly
added files against all scoped callers, across Domain, Transport and Adapters.
It flags uniquely named, unconditional top-level type references. Comments, strings, nested declarations,
conditional blocks and ambiguous names are excluded to avoid demanding Darwin
implementations on Linux. This is a bounded early check, not Swift type checking:
the required Linux build remains the definitive proof.
