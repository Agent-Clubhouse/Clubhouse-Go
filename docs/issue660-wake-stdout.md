# Prove Wake diagnostic producer independence

Refs #660 and #653.

The old blocked-stdout test measured the wall time of UIKit/window inspection and 70 diagnostic calls, then required less than250ms. A full stdout pipe was rescued after one second. On [main run45058926020/job137324291149](https://github.com/Agent-Clubhouse/Clubhouse-Go/actions/runs/45058926020/job/137324291149), producers took0.557383875s and failed the250ms assertion. That duration alone does not establish any stdout dependency.

The replacement preserves the filled blocking pipe and every actual Wake appearance/focus/keyboard producer call. The sole reader now waits for producer completion before draining. Passing requires that completion event to precede the first drain, so a producer that needs stdout capacity cannot pass. A five-second watchdog drains a broken implementation so the test reports failure instead of hanging; elapsed wall time is not the passing oracle. The sample cap64, no-PTY/no-stdout-fallback, dropped64 and written0 assertions remain unchanged. Production diagnostics, event inventory, metadata/privacy checks and other tests are unchanged.

Focused host POSIX controls extract the exact reader/gate source. A350ms independent producer passes the new ordering oracle while the old250ms classification rejects it. An actual write to the full pipe blocks until watchdog rescue and is rejected. Moving the drain before the completion wait makes that negative control falsely pass and therefore fails the control suite. These controls use real Darwin pipes and the exact gate, with a synthetic producer; they are not UIKit/hosted execution proof. Fresh-simulator repeated hosted results belong in the PR and private author packet.

This is separate from the Full access smoke input setup. It changes no CI files, scripts/ci, transport fixtures or Mini #647-owned files. The parent reviews, reads CI and merges. No screenshots are published.
