Synthetic --companion-preview desktop data on the owned iOS 26.5 simulator.

Before: 2ffc6c5f92952698d03dabb8ac76ddf6ba639d3d, capture-only harness over the pre-feature app; testUnadvertisedQuickStartControlsStayHidden passed in go-parity-759-main786-before4.xcresult. The relevant CompanionSpawnSheet source is identical to the current pre-feature baseline 803a7f6a8.

After and confirmations: exact feature head 9a11a07d17b2e1f25a2628631635ef9838cb6b4d, go-parity-759-main412-after1.xcresult; both QuickSpawn UI cases passed. V2 is advertised only through --companion-preview-quick-spawn-v2.

The newer main412-before1 attempt selected zero tests and produced no screenshot; it is not counted as baseline UI evidence. No live paired-desktop mutation is claimed.
