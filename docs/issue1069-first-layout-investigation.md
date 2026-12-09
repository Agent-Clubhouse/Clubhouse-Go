# Dispatcher first layout investigation

The two failures in [issue 1069](https://github.com/Agent-Clubhouse/Clubhouse-Go/issues/1069) remain unproven locally. Both target tests passed 20 slowed and 20 normal iterations on source head `31446c3bed34216316043536990900daa34b73d4`. These results do not establish whether the hosted failures originate in the fixture or product.

## Completed local baseline

The simulator-signed Debug build-for-testing passed without a signing override. The compiled deinit policy check reported 53 ARC-only protections, 3 deferred main-actor protections, and 33 reviewed isolated paths.

| Mode | Class executions | Failures | Existing skips | Elapsed seconds |
| --- | ---: | ---: | ---: | ---: |
| Background QoS, 20 iterations | 261 | 0 | 1 | 425.471 |
| Normal QoS, 20 iterations | 261 | 0 | 1 | 116.917 |

Each target test completed 20 times in each mode. The skip is the existing iPad-only sidebar test on iPhone. No test was changed or newly skipped. No fix or after-change validation is claimed.

The host compiler is Apple Swift 6.2 (`swiftlang-6.2.0.19.9`), with the Xcode 26.0 simulator SDK. Tests ran on an owned iPhone 17 Pro simulator using iOS 26.5. All builds, simulator boots, and test runs used `/tmp/go-slot`, `GO_SLOT_KIND=ui`, isolated derived data, two Xcode jobs, and these package flags:

```text
-clonedSourcePackagesDirPath /tmp/go-voice-dd/SourcePackages
-disableAutomaticPackageResolution
-onlyUsePackageVersionsFromResolvedFile
-skipPackageUpdates
```

The class selection was `-only-testing:ClubhouseGoTests/CompanionDispatcherFirstLayoutTests -test-iterations 20 -parallel-testing-enabled NO`. During the slowed run, a loop applied `taskpolicy -b -p <pid>` every 0.5 seconds to ClubhouseGo processes whose executable path contained the owned simulator UUID. The loop stopped before normal validation.

One slowed cached-badge iteration took 113.425 seconds. A process sample during that delay showed MainActor inside `CompanionDispatcherPresentationOwner.prepareCachedContent()` and synchronous SwiftUI layout. This was a different test from the reported suspend/resume hang.

## Original hosted evidence

[Run 48250091422](https://github.com/Agent-Clubhouse/Clubhouse-Go/actions/runs/48250091422) used Xcode 26.5, build 17F42, for both failing hosted jobs. That compiler is not installed on the local host.

The iPhone session log records the suspend/resume test starting at 07:28:54.708 UTC and timing out at 07:30:54.867 UTC on December 9, 2026. Its 6,395,232-byte spindump attachment shows ClubhouseGo using 0.016 seconds of CPU across 320 samples, with MainActor waiting in XCTest's run loop. This supports a suspended async wait rather than continuous layout work during the sample. The stack does not identify the suspended Swift await.

The iPad session log records the live-idle expectation timing out after 3.049 seconds. The test finished after 4.310 seconds, with only the expectation timeout reported. The log does not identify whether scheduling or native layout delayed the marker callback.

Both uploaded result bundles were left incomplete by their lane deadlines. The iPhone spindump was recovered by decompressing its zstd payload from the result bundle's Data directory; the normal result reader could not open the bundle without root metadata.

## Open hypotheses

The manual-clock fixture polls for a sleeper at most 100 times, then advances the clock regardless of readiness and awaits the warmup task. A background task that starts its relative sleep after that advance can remain suspended without another advance. The source permits this ordering, but it has not been captured in a failing local iteration.

The live-idle test gives a background task a three-second expectation deadline while the product requires at least 1.8 seconds of sampled quiet time. Late task admission or timer delivery can consume that margin. The original iPad log does not prove this was its cause.

Focused slowed iPhone and iPad runs with the existing `--dispatcher-warmup-readiness` diagnostics are the next local evidence step. Product and fixture acceptance remain deferred until a cause is established; the local compiler difference must remain part of that assessment.
