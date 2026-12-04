# Native policy popover Escape evidence

Synthetic desktop data only, iOS 26.5 simulator, 402×874. App/source and test head: 273e4cf82af090090c496136fcee51bb94585148. The policy confirmation contains the existing Cancel role plus `.keyboardShortcut(.cancelAction)`; no duplicate Cancel is added.

Hardware event excerpt from the UI test:

```text
Type '⎋' key (XCUIKeyboardKeyEscape) with no modifiers
Synthesize event
Waiting 5.0s for "Apply policy" Button to not exist
```

The button remained present throughout the five seconds. The exact outcome attachment reports:

```text
Hardware Escape: dialog dismissed=false; Policy apply count: 0; policy=Sandbox, Read only.
```

The separate offered-cancellation test reports:

```text
Outside popover tap: dialog dismissed=true; Policy apply count: 0; policy=Sandbox, Read only.
```

Five of six UI cases passed. The only failure was hardware Escape dismissal. Outside cancellation, unchanged policy and zero submissions passed; the positive Apply control incremented the DEBUG probe to one. Full package: 2,031 tests /235 suites passed. Deinit units:20 passed. Binary policy:43 ARC-only,2 deferred main-actor and26 isolated paths retained.

The confirmation screenshot comes from the independent policy test at the same head and shows the same native popover. The after/cancel/unconfirmed images come from passing cases. The apply-count row is a DEBUG-only, opt-in test probe, not normal product UI. Before remains the pre-feature sample capture at source2efc540a3 (see760-policy-evidence.md).

This reproduces hardware Escape only. VoiceOver gestures were not automated. Losing a Cancel keyboard binding during popover adaptation is a hypothesis, not a demonstrated UIKit root cause.
