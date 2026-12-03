# Source format viewer evidence

All content is synthetic, from the same sample desktop (Studio Mac / River). Captured on the owned iPhone 17 Pro simulator, iOS 26.5 (23F73).

Before: main `dc4bceb8c` with only the identical synthetic fixture and capture test overlaid, pinned at `dde28a60b0e8782f0288153c6662f8a790478fd8`. Viewer code is unchanged.

After: exact head `30926c0f35bc1324b78f9a223287f4b6c12559ba`.

Validation: **20/20 package tests in 3 suites; 5/5 UI tests; 1/1 baseline capture test**. The five UI cases cover the screenshot loop, exact code Source/wrap/line limits, JSON collapse/pretty text/exact Source, CSV top alignment/exact Source/partial JSON fallback, and scratch-file regression. [Machine-readable proof](proof.json).

| Sample | Before | After |
| --- | --- | --- |
| Swift | [Plain text](before-swift.png) | [Syntax colors and line gutter](after-swift.png) |
| JSON | [Plain text](before-json.png) | [Collapsible tree](after-json.png) |
| CSV | [Plain text](before-csv.png) | [Literal table, top aligned](after-csv.png) |

Additional captures: [exact JSON Source](json-source.png), [partial JSON Source fallback](partial-json-source.png), [code line-limit notice](code-line-notice.png).

Source and Copy preserve the exact received string, including Unicode and CRLF. Partial JSON opens Source even when the prefix happens to parse as valid JSON. Table cells show up to eight lines and state that Source preserves every received character.
