# HTML validation work in progress

No engine, hostile-fixture or screenshot pass is claimed. Active HTML is disabled in release builds. The independent iOS security review and the complete acceptance evidence are outstanding.

Policy: desktop `docs/html-preview-policy.md`, **3c2d3142ea59420947ba1c2328c733a3563aed3d**, Platform mappings. Fixtures: desktop `test/html-preview/`, **659eb45026d37b8f9d9d15ef557a11cc877f2ecb**; vendored hashes are in `Tests/Fixtures/HTMLPreview/SOURCE.json`.

The authored native tests separately exercise:

- WebKit configuration, opaque origin, inline scripts, a fresh non-persistent store, all-frame immutable realtime hardening and no app message bridge;
- native navigation state for the ten published non-budget hostile pages, in both modes;
- the published infinite-loop fixture and native watchdog, plus the process-termination callback's cleanup path;
- bounded loopback TCP and UDP traps with native positive controls; WebKit HTTP/XHR/image/font/WebSocket positive controls; the production rule lists with a deliberately permissive **test-only** CSP to isolate the host rule layer; and the combined production policy in both modes.

The local trap serves synthetic bytes, binds only loopback, limits concurrent connections and header sizes, and is closed after each test. Accepted TCP connections count before header parsing, so a preconnect without an HTTP request is observable too. Refused WebSocket upgrade attempts still count as traffic. Its WebKit positive control must reach every HTTP/WS path; otherwise the corresponding denial test fails as inconclusive. A native UDP positive control only validates the packet listener. It does not establish that WebKit could originate WebRTC from an opaque origin without the hardener.

Outstanding measurements before an HTML PR:

- Compile and execute these tests through `/tmp/go-slot` after the desktop build pause; fix failures on an exact head.
- Run the original hostile matrix plus controlled-endpoint variants; record native URL/delegate, HTTP/WS/UDP, process-loss and watchdog observations. DOM markers may diagnose a rendering failure but are not security proof.
- Obtain native DNS/speculative-network observations. **Zero HTTP hits do not prove zero DNS**, and the public iOS navigation delegate is not a general subresource or content-rule action delegate. Do not claim a complete no-network proof from the loopback tests.
- Exercise the capped memory fixture under the accepted iOS mapping. A responsive allocation loop may stay alive: iOS supplies a watchdog/process-loss response rather than the desktop CPU/RSS caps. Record the actual outcome and host memory; do not invent a 256 MiB iOS limit.
- Capture and visually inspect pages a–d in default and remote modes. Remote chart/font/image cases require real CDN connectivity. Record “doesn't look right” if the network is unavailable.
- Verify remembered grant Settings revocation, full-view cleanup and scene lifecycle on the phone.
- Independent iOS security review, including rule coverage, opaque origin, the **shared WebContent process** and **best-effort WebRTC denial** residual risks. A new process pool does not prove dedicated process isolation. Literal private-host blocking alone does not establish public-IP/DNS-rebinding enforcement after remote consent.

This isolated development branch contains the HTML slice on top of ZIP/media only; Markdown parity and received-artifact UI/decoders are excluded to preserve the shipping order. The trusted origin flag is reserved so received-artifact v1 can keep scripted HTML disabled when that later slice is integrated. Release rendering remains off. No validation result is implied by reorganizing the branch.

Early pure-unit result: `0800cf5e1` passed 9 tests in 3 suites (HTML policy, shared-fixture provenance and pairing-scope identity). This is parser/configuration/ownership evidence, not a WebKit engine or hostile-matrix pass. Later native-test edits add both watchdog modes, actual cookie-store separation, and controlled transport variants of the shared DNS/WebRTC/nested-frame pages. Those native edits remain uncompiled/unrun.
