# HTML preview validation and limits

The HTML slice implements the desktop policy's accepted iOS platform mapping. Policy and the 18 shared fixture files come from `Agent-Clubhouse/Clubhouse` at **b515840c2690c2ab655f6e391ae2834b1d9582a9**; file hashes and source paths are in `Tests/Fixtures/HTMLPreview/SOURCE.json`.

This follow-up enables sandboxed active HTML in Release, without Debug launch flags, following the user’s option 1 decision. Debug preview acceptance still uses its existing launch gates. Remote content remains compile-time **OFF** with no runtime override; requested remote mode still uses the blocked configuration. The only remote-resource fallback is the explicitly labelled **Open in browser (leaves the sandbox)** action. No CDN-enabled sandbox pass is claimed. The PR links exact-head native, package, UI, process, cleanup and ownership evidence, plus matching sample-desktop chat before/after captures.

Independent iOS security review passed exact head **f620b9fbdaa7131c7e3779c25ab80e33216d94bd**, with no required fixes, for the accepted mapping with remote content hard OFF. The earlier staging rebase retained the security implementation unchanged. Release enablement, its benign sample-demo data and the explicit browser label are a separate follow-up requiring new Release-build proof and an independent exact-head security review. The prior Debug verdict does not cover that enabled Release path.

Native tests cover actual rule-list compilation and fail-closed compiler errors, opaque document and native frame origins, fresh ephemeral stores, native cookie refusal, inline execution, navigation and retirement guards, all-frame RTC hardening, the 5 s watchdog, synthetic process-loss handling, native permission/dialog denial, and bounded controlled HTTP/WebSocket/UDP traps with positive controls. Quiet loopback traps do **not** establish zero DNS or every OS transport. DOM markers are rendering checks, not isolation proof.

The required residual risks remain explicit:

- WebKit may share its OS-sandboxed WebContent process. No dedicated per-preview process or CPU/RSS quota is claimed. Retiring a preview does not force-kill WebContent.
- All-frame, immutable WebRTC/media-capture hardening is best effort; it is not a browser-engine guarantee covering every transport.
- A responsive memory allocator does not trigger the hang watchdog. The bounded visible memory fixture was manually retired; no automatic desktop-style memory retirement is claimed. Simulator host RSS is not a device physical-footprint or JavaScript-heap measurement.
- Explicit Safari full view leaves the preview sandbox. It serves an owned temporary snapshot, may load author resources under browser behavior, and cleans up verified owned copies. Source remains available on return. Raw author layouts can overflow horizontally there.
- Public WebKit delegates cannot individually suppress every native date, color or select control. File upload, media/motion permissions, script dialogs, popups and open/share context actions are denied; trusted Lockdown Mode warnings remain intact. No blanket suppression of all private native UI is claimed.

Physical-device acceptance, exhaustive DNS/OS transport coverage and real OS process-loss behavior remain unverified; process-loss callback handling is tested synthetically.

For the final a–d samples, default mode deliberately shows the CDN-chart blocked shell and font/image fallbacks; the inline report calculates Total 80 and the agent dashboard filters three tasks to two. Remote-enabled mode is unavailable. Remembered grants cannot bypass the hard OFF. Only opaque file/project identifiers and the choice may be stored, visible and revocable in Settings.

The slice excludes later Markdown parity and received-artifact inbox work. Received-artifact scripted rendering can stay disabled through its trusted-origin flag. The user has chosen no remote button and enabled sandboxed Release rendering. Landing remains held for the new independent iOS security review and the orchestrator; this document does not grant merge permission.
