# Release HTML acceptance evidence

Release renders HTML with inline scripts and styles in the accepted iOS sandbox. Remote content is compile-time **OFF**, without a button, launch override or remembered-grant bypass. The explicit **Open in browser (leaves the sandbox)** fallback uses Safari outside that sandbox. Desktop policy and the 18 shared fixture files are pinned to `Agent-Clubhouse/Clubhouse` at `b515840c2690c2ab655f6e391ae2834b1d9582a9`.

These captures and receipts are pinned to the development heads below. The shipping PR also requires one validation chain on its exact final head after rebasing; its PR body records that final head and results. Earlier receipts do not replace that final proof.

| Evidence head | Observed proof |
| --- | --- |
| `896d4739d997fd90f9229fc28ca4e73ad5672ae5` | Actual optimized Release UI **3/3**, no skips or expected failures. No preview launch arguments. Exact Source survives native Safari Close, swipe-dismiss, and reopening/Close. Three native loopback listeners stop and owned copies are removed while their owning apps remain alive. [Receipt](proof/release-ui.json) |
| `0ae5872b69f2dbdc0bca0b656be8d0a9c2eee9ca` | Full Debug hosted AnnexTests **336 passed, three existing runtime skips, zero failures**; ten memory-first native control repeats; 20 deinit-tool cases and unchanged rebuilt Debug gate passed. This staging head changes tests only. [Receipt](proof/staging-positive-control.json) |
| `c648e766b821b0ab429fd107a93da48650555641` | Earlier actual Release native denial/budget **3/3** and control/policy **14/14**, including 28 native fixture/storage observation windows, bounded visible memory fixture and watchdog. [Windows](proof/earlier-release-windows.json); [method and limits](measurement.md) |

All compilation, simulator boot and tests ran through `/tmp/go-slot`; compilation used two Xcode jobs and a two-worker Swift driver with the simulator shut down. Release hosted internals used `ENABLE_TESTABILITY=YES`; no signing settings or signing overrides changed. Focused Release test-source selection excludes unrelated Debug-only test files, never app product sources. The complete hosted Debug target is additional same-head coverage, not a claim that all unrelated test files compile in Release.

## Synthetic sample desktop captures

The before baseline is pre-HTML ZIP `079796efc` with a sample/test-only overlay, head `d6a87a10169f3457b5739df976890a96cc7faee8`. After captures use the normal Release welcome demo, **Studio Mac • River**, with empty launch arguments. All four returned Source hashes match the final desktop fixture bytes. [Capture provenance and hashes](proof/captures.json).

| Shared page | Before | Actual Release after | Result with remote OFF |
| --- | --- | --- | --- |
| a: pinned CDN chart | [Source](before/a-cdn-chart-before.png) | [Blocked shell](after/a-cdn-chart-chat.png) | The chart itself does not render; the expected blocked-library shell and browser fallback appear. |
| b: web font and remote image | [Source](before/b-web-font-image-before.png) | [Readable fallback](after/b-web-font-image-chat.png) | Remote font/image are absent as intended; readable fallback text remains. |
| c: self-contained report | [Source](before/c-inline-report-before.png) | [Rendered report](after/c-inline-report-chat.png) | Looks right: inline script calculates Total 80, with styled bars and table. |
| d: agent dashboard | [Source](before/d-agent-dashboard-before.png) | [Interactive dashboard](after/d-agent-dashboard-chat.png) | Looks right: inline interaction filters three example tasks to two. |

Remote-enabled sandbox acceptance is unavailable, not passed. [Explicit Safari](after/explicit-safari.png) leaves the sandbox. [Exact Source after native swipe-dismiss](after/source-after-swipe.png) remains in the original file sheet. Raw author canvas layouts can overflow horizontally in Safari.

## Browser ownership diagnosis

A nested SwiftUI sheet initially lost the enclosing file sheet when Safari closed. A 27-minute bounded native diagnosis established that file/button identities and selection remained stable through the Source switch; there was no reload, capability invalidation or file Done action before dismissal. Safari was embedded as a child of a second presentation host. Its native finish callback cleared the SwiftUI item binding, followed by dismissal of both presentation hosts. The installed SDK also documents Safari's automatic modal dismissal on finish.

The targeted fix gives UIKit direct ownership from the anchor's own window and topmost presented controller. Native Done and adaptive dismissal call one guarded cleanup path. Teardown after a native finish sends no second dismiss. Only an abandoned, still-presented owned Safari can be dismissed explicitly; the presenting file sheet is never dismissed by that cleanup. No sandbox, loopback-serving or temporary-copy implementation changed. Close, swipe and reopening all passed without a known-failure exception. Diagnostic instrumentation stays on its separate WIP branch and is absent from the product.

## Required residuals and unverified acceptance

- WebKit may share its OS-sandboxed WebContent process. No dedicated process or memory cap is claimed; the earlier simulator WebContent host RSS peak was about **526 MiB**.
- All-frame immutable RTC/media suppression is best effort, not an engine-level guarantee over every transport.
- Retirement does **not** force-kill WebContent. A responsive allocator is not automatically retired; the bounded memory fixture was manually torn down. Host RSS is not device physical footprint or JavaScript heap size.
- Safari full view runs outside the preview sandbox, as disclosed, and may load author resources. Owned listener shutdown and temporary-copy cleanup are required.
- Public WebKit delegates do not individually suppress all native date/color/select controls. File upload, media/motion, script dialogs, popups and open/share context actions are denied; trusted OS warnings remain intact.

Physical-device behavior, exhaustive DNS/OS transport denial and real OS process loss remain **unverified**. Process-loss callback handling is exercised synthetically. The prior Debug security verdict does not cover Release enablement. The independent Release review passed `7ab35970a` with no required fixes; the final rebase and UIKit ownership delta still require its exact-final-head delta check. Landing belongs to the orchestrator after that check and green CI.
