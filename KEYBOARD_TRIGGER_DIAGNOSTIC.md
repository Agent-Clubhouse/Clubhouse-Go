Diagnostic branch only; not a product fix or an acceptance pass. Refs #1288, #1307.

Based on exact PR head 3190c7f1d, which remains unchanged. All original focus, geometry and body-count assertions stay intact (AX preview ceiling 2, normal preview 0, conversation/timeline 0).

Read-only monotonic receipts pair Self._printChanges with individual root, timeline, preview, footer and pending body entries. Additional receipts cover native notifications with queue:nil, keyboard-owner commits, narrow layout publications, footer inputs, header callbacks before/after commits and store apply/conversation sync. These probes add no new State reads in a View body; numeric body values are immutable inputs.

Five hosted cases, one iteration: default AX first; no-input AX; observed-header-settled AX using #1300's real selected header sampler; normal; cold mount-during-show last. Cold retains its original ten-second expectation and separately records five more seconds before hiding the keyboard, to distinguish late delivery. No extra main build is included; local fixture checks total about 55 seconds, leaving ample room for hosted overhead within the existing repeat-job cap.

Local forced-late-header negative control is excluded from hosted selection to avoid an intentional failure before later cases. It holds only settled span-floor acceptance during initial mount, then releases it and requests real samples 200 ms into first show. This produces conversation 1 / preview 1 / pending 2 / timeline 0: root _headerSpan then preview @self/_openExternalURL; pending _colorScheme also changes. That differs from failed acceptance's conversation 0 and matching timeline/preview/pending 1–3. Baseline, no-input, observed-header, normal and cold diagnostics passed locally.
