# Source format viewer evidence

All content is synthetic, from the same sample desktop (Studio Mac / River). Captured on the owned iPhone 17 Pro simulator, iOS 26.5 (23F73).

Before: main `dc4bceb8c` with only the identical synthetic fixture and capture test overlaid, pinned at `dde28a60b0e8782f0288153c6662f8a790478fd8`. Viewer code is unchanged.

After: exact head `4bbe2e4fdf2d418eb956b370ecd7cb389bdbe1ad`.

Validation: **22/22 package tests in 3 suites; 5/5 UI tests; 1/1 baseline capture test**. The five UI cases cover the screenshot loop, exact code Source/wrap/line limits, JSON collapse/pretty text/exact Source, CSV top alignment/exact Source/partial JSON fallback, and deadline fallback for a 512 KiB hostile file. [Machine-readable proof](proof.json).

| Sample | Before | After |
| --- | --- | --- |
| Swift | [Plain text](before-swift.png) | [Syntax colors and line gutter](after-swift.png) |
| JSON | [Plain text](before-json.png) | [Collapsible tree](after-json.png) |
| CSV | [Plain text](before-csv.png) | [Literal table, top aligned](after-csv.png) |

Additional captures: [exact JSON Source](json-source.png), [partial JSON Source fallback](partial-json-source.png), [code line-limit notice](code-line-notice.png), [deadline fallback](budget-plain-text.png).

Source and Copy preserve the exact received string, including Unicode and CRLF. Partial JSON opens Source even when the prefix happens to parse as valid JSON. Table cells show up to eight lines and state that Source preserves every received character. Syntax tokenization has a 1.5-second wall-clock deadline; expiration discards colors and leaves plain text without an error. The 512 KiB timing tests use a six-second ceiling for slower hosted runners. Both JSON tree and pretty text sort object keys; Source keeps file order.

The deinit checker’s 20 unit tests and its policy check against this head’s rebuilt Debug dylib passed. CompanionGutterTextView retains MainActor teardown for its UIKit superclass. Native teardown affinity is preserved.
