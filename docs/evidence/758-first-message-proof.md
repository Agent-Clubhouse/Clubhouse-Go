# Sleeping first-message proof

Final source: 2b94accc94343835ccbd28af7788c11c5f9d2d28. Before baseline: 3d2244b369eeb0c3e3e9b7a0fee43650e91c9efd (main 69d97681c plus only the capture harness).

The owned iOS 26.5 simulator uses synthetic --companion-preview data. Native Resume / New session choices sit in the existing composer surface and Wake-with-a-message form. The refused-new-session capture follows a synthetic send refusal; both session choice and submitted draft remain. No live desktop mutation is claimed.

At the final source head, package: 2,005 tests / 230 suites passed; UI: all three first-message/Wake-sheet cases passed; hosted normal/slow presentation focus: one case passed. Deinit units: 20 passed; built debug binary: 43 ARC-only, two deferred main-actor, 26 isolated paths retained. All compiles and simulator proof ran through /tmp/go-slot. The old pre-correction UI run is not counted as green.

Wake-on-refusal, selected-session resume and next-wake runtime remain desktop-contract dependencies, tracked on Agent-Clubhouse/Clubhouse#4301. No authority is derived from transcript prose.
