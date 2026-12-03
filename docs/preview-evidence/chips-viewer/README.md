# #766 sample desktop before / after

Review head: `23127cb2e5ef250d3071fe33cd886e792d84b8c1`. UI product head: `4796e9807539989ad90bb4d9550e11f246bee2b5`. Both have identical app and UI-test Git trees; the only later change migrates the new package metadata tests to Swift Testing. See [proof.json](proof.json). The baseline is `27a532a9ebe99c9c82fd8b6fba52c8a449612dfb`.

Baseline 2/2 and changed-viewer 7/7 UI tests passed on the owned iOS 26.5 simulator. All data is synthetic. These screenshots are visual evidence, not a memory/streaming performance claim.

| Surface | Before | After |
| --- | --- | --- |
| Chat chips | [Before](before-chips.png) | [After explicit details load](after-chips.png) |
| Same PDF | [Before](before-pdf.png) | [After](after-pdf.png) |
| Same scratch Source | [Before](before-source.png) | [After](after-source.png) |

The chip screenshots use two built-in sample scenarios (scratch/PDF before; PNG/PDF after). The PDF and Source pairs use the same files. [Exact Markdown Source](after-markdown-source.png) also passed its Preview/Source/copy regression.
