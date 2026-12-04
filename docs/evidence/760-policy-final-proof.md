# Execution policy final proof

Source: a0d1e99dd672fe8a60b95500e8c85582e6a95e15.

Synthetic --companion-preview data, owned iOS 26.5 simulator. Final captures: independent policy controls, elevated-choice confirmation, uncertain receipt recovery, and offered cancellation. The apply-count row appears only under the DEBUG policy-cancel-proof launch flag. The before image is from pre-feature 2efc540a36b09100adac3f8c5ce9385e1e4070c2.

Full package: 2,031 tests / 235 suites passed. Native policy suite: six cases, zero unexpected failures; hardware Escape dismissal alone is a strict expected failure tracked in #789. Outside-tap dismissal, unchanged policy and zero-submit assertions pass outside the expected-failure block; the positive Apply probe reaches one. No explicit keyboardShortcut ships.

Deinit unit suite: 20 passed. Built debug binary: 43 ARC-only protections, two deferred main-actor protections, 26 reviewed isolated paths retained.

The historical 760-policy-* files without `final` remain the earlier #789 evidence and have not been replaced.
