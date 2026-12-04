# Debug-only HTML staging evidence

Final exact head **87e8717507c82d7877e610cd53da604ecf7cbe3b**, based on main `5f459828c` after ZIP/media #779. **Release remains Source-only.** Active HTML requires the Debug preview/sandbox launch flags; remote content is hard OFF with no override. This stage references #764 and does not complete production HTML parity.

Independent iOS security review passed `f620b9fbdaa7131c7e3779c25ab80e33216d94bd` with no required fixes for this Debug mapping with remote hard OFF. All eight HTML/registry security blobs remain identical; [proof and blob identities](proof.json). The rebase retained both Gallery and HTML ownership records. The only added implementation-side fixture change supplies matching synthetic chat inputs. Release enablement is separate and is not covered by this verdict.

Exact-head validation: **11/11 package cases (3 suites: 9 HTML + 2 authenticated pairing-scope cases), 12/12 native cases, 6/6 UI cases, 1/1 visible memory observation, 20/20 deinit-tool tests, and rebuilt Debug dylib ownership PASS**. All compiles/tests used `/tmp/go-slot`; simulator shut down during compile, then test-without-building, then shut down. Owned iPhone 17 Pro, iOS 26.5 (23F73). Explicit Safari dismissal left zero owned snapshot files.

Synthetic desktop **Studio Mac • River**. Before head `d6a87a10169f3457b5739df976890a96cc7faee8` = pre-HTML ZIP `079796efc` with sample/test-only overlay. Both phases verify exact full-source hashes from final desktop `test/html-preview` at `b515840c2690c2ab655f6e391ae2834b1d9582a9`. No real desktop files, photo library or agent data are used.

| Sample | Before chat | After chat | Default rendering actual |
| --- | --- | --- | --- |
| a CDN chart | [Source](before/a-cdn-chart-before.png) | [Blocked shell](after/a-cdn-chart-chat.png) | Correct blocked-library shell; CDN chart unavailable |
| b web font/image | [Source](before/b-web-font-image-before.png) | [Fallbacks](after/b-web-font-image-chat.png) | Readable fallback; font and remote image absent |
| c inline report | [Source](before/c-inline-report-before.png) | [Rendered](after/c-inline-report-chat.png) | Looks right; inline JS Total 80, bars and table |
| d dashboard | [Source](before/d-agent-dashboard-before.png) | [Rendered](after/d-agent-dashboard-chat.png) | Looks right; gallery interaction filters 3 tasks to 2 |

Remote-enabled acceptance is **unavailable**, not passed. The [a](after/a-cdn-chart-remote-unavailable.png), [b](after/b-web-font-image-remote-unavailable.png), [c](after/c-inline-report-remote-unavailable.png), [d](after/d-agent-dashboard-remote-unavailable.png) remote-unavailable screenshots still use the default blocked policy. Gallery default captures also accompany the matching chat captures. Native tests exercise remote requests as true/false while effective remote remains false.

Other acceptance: [explicit Safari](after/explicit-safari.png), [file upload denied with Source retained](after/file-chooser-denied.png), [no open/share context actions](after/context-menu-suppressed.png), [busy-loop watchdog with Source](after/watchdog-source.png). Native long-press visual feedback may remain even though open/share actions are suppressed. Safari's raw author canvas may overflow horizontally; full-view mobile layout parity is not claimed.

Native proof uses actual WebKit rule compilation and compiler failure, native document/frame origin, cookie store, delegate callbacks, process-loss callback handling, 5 s watchdog, native permission/dialog denial and controlled TCP/HTTP/WebSocket/UDP traps with positive controls. Page markers only verify rendering. Quiet loopback traps do not prove zero DNS or every alternate transport; the process-loss callback is invoked synthetically, not an OS kill-latency guarantee.

Required residual risks:

- WebKit may share its OS-sandboxed WebContent process; no dedicated process or CPU/RSS quota.
- All-frame immutable RTC/media hardening is best effort, not an engine-level transport guarantee.
- The responsive memory fixture was not automatically retired. Final measured WebContent simulator host RSS peaked at 527.40625 MiB (app 283.9375 MiB). Native heartbeat observations are in proof.json; test teardown manually retired the page. No device memory-footprint or desktop RSS-retirement acceptance is claimed.
- Explicit Safari full view leaves the sandbox and may load author resources. Owned private snapshot cleanup is verified; Source remains on return.
- Native date/color/select affordances cannot all be individually hooked. File upload, media/motion, script dialogs, popups and open/share actions are denied; trusted Lockdown Mode UI remains intact. No blanket suppression of private OS UI is claimed.

Landing and any Release enablement remain held for the user's remote-content decision. The later Release flip requires its own Release proof and independent security review. This staging evidence grants neither enablement nor merge permission.
