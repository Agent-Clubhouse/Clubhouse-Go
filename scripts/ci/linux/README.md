# Advisory Linux logic slice (#673)

The unchanged root package does **not** currently build on Linux. Probe run
46578301280, job 142406225985 (Swift 6.2.4, official `swift:6.2-noble`) failed
on `AnnexClientIdentity.swift` importing Security. Root cold/warm builds took
20.007/2.326 seconds; `swift test` failed in 2.344 seconds, executing zero tests.
Framebriar build/test failed on CryptoKit in 4.606/1.397 seconds, also zero tests.
The complete job assigned interval was 84 seconds. These are failures, not Linux
coverage. `probe.py` preserves a repeatable diagnostic without modifying product
code or Git configuration.

`portable.py` builds a deliberately partial target from the whole files named in
`scope.json`: seven self-contained production files and six complete existing
test files. Copies must remain byte-identical before and after execution; there
are no replacement types, test-body rewrites or assertion filters. The generated
package retains the CompanionDomain module name and records all omitted files
and their static test declarations. It tests return-key/selection logic, jump
matching, feedback triggers, state lifetime and terminal-link/screen logic. It
does not test capture/rendering, transport, Store, platform adapters or the entire
Domain target. It makes no 90-percent or root-package portability claim.

The new workflow runs on pull requests and main pushes using a free hosted Linux
runner. It is advisory/non-required. Every existing Mac package/native/hosted,
coverage, vendor, Release and inventory check stays unchanged. The projection
must build, discover every selected declaration and execute a nonempty passing
Swift Testing run; missing discovery, build errors and empty tests fail. Full
logs, source hashes, exact scope, omitted scope, cold/warm timings and results
are retained in `linux-portable-logic`. Expanding the scope requires real
production dependencies, whole tests, and another actual Linux run.
