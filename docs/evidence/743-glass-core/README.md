# Glass core review (#743)

All images come from the built-in sample desktop (`CompanionPreviewService`), with DEBUG-only, socket-free header-fixture states. No paired desktop or personal content was used.

Before: `27a532a9e` (#739) plus the same sample-state fixture and capture tests. After: the implementation in this PR. Device: one iPhone 17 Pro simulator, iOS 26.5 (23F73).

Display copies are 603-pixel-wide JPEGs. Contrast checks use the original full-resolution screenshots in the XCTest result, before resizing or JPEG encoding.

The working state has the keyboard open and Interrupt beside Send. Every state includes the other-agent banner. The ready state also shows the sleeping card with a fresh-session Wake action. The terminal state disables the sample desktop's phone terminal attachment so the terminal notice is visible.

The material changes intentionally replace nested glass controls with filled/plain controls, use one 24pt continuous card radius, and apply one palette-owned, tinted regular-glass recipe to the surrounding floating surfaces. The native header-pill treatment from #739 is preserved. No existing UI oracle was relaxed.

## Light — Catppuccin Latte

| State | Before | After |
| --- | --- | --- |
| Idle | ![Before idle](latte-idle-before.jpg) | ![After idle](latte-idle-after.jpg) |
| Working | ![Before working](latte-working-before.jpg) | ![After working](latte-working-after.jpg) |
| Slash | ![Before slash](latte-slash-before.jpg) | ![After slash](latte-slash-after.jpg) |
| Pending | ![Before pending](latte-pending-before.jpg) | ![After pending](latte-pending-after.jpg) |
| Sleeping | ![Before sleeping](latte-sleeping-before.jpg) | ![After sleeping](latte-sleeping-after.jpg) |
| Ready | ![Before ready](latte-ready-before.jpg) | ![After ready](latte-ready-after.jpg) |
| Terminal | ![Before terminal](latte-terminal-before.jpg) | ![After terminal](latte-terminal-after.jpg) |

## Dark — Catppuccin Mocha

| State | Before | After |
| --- | --- | --- |
| Idle | ![Before idle](mocha-idle-before.jpg) | ![After idle](mocha-idle-after.jpg) |
| Working | ![Before working](mocha-working-before.jpg) | ![After working](mocha-working-after.jpg) |
| Slash | ![Before slash](mocha-slash-before.jpg) | ![After slash](mocha-slash-after.jpg) |
| Pending | ![Before pending](mocha-pending-before.jpg) | ![After pending](mocha-pending-after.jpg) |
| Sleeping | ![Before sleeping](mocha-sleeping-before.jpg) | ![After sleeping](mocha-sleeping-after.jpg) |
| Ready | ![Before ready](mocha-ready-before.jpg) | ![After ready](mocha-ready-after.jpg) |
| Terminal | ![Before terminal](mocha-terminal-before.jpg) | ![After terminal](mocha-terminal-after.jpg) |

## High contrast — Terminal

| State | Before | After |
| --- | --- | --- |
| Idle | ![Before idle](terminal-idle-before.jpg) | ![After idle](terminal-idle-after.jpg) |
| Working | ![Before working](terminal-working-before.jpg) | ![After working](terminal-working-after.jpg) |
| Slash | ![Before slash](terminal-slash-before.jpg) | ![After slash](terminal-slash-after.jpg) |
| Pending | ![Before pending](terminal-pending-before.jpg) | ![After pending](terminal-pending-after.jpg) |
| Sleeping | ![Before sleeping](terminal-sleeping-before.jpg) | ![After sleeping](terminal-sleeping-after.jpg) |
| Ready | ![Before ready](terminal-ready-before.jpg) | ![After ready](terminal-ready-after.jpg) |
| Terminal | ![Before terminal](terminal-terminal-before.jpg) | ![After terminal](terminal-terminal-after.jpg) |


## Focused preflight

The four contrast/keyboard/Dispatcher-clearance probes passed on source commit `c0428eb58`. The three capture tests passed (21 after images). Dark bright-wash rendered label contrast was 15.52:1 for the slash command, 13.67:1 for the other-agent banner, and 7.67:1 for the terminal notice (minimum 4.5:1).

Grouping stays local to each SwiftUI bar host. An exploratory container spanning the conversation's native bar hosts hid foreground labels; the rendered contrast probe caught it before final validation. The shared modifier now applies native tinted glass directly to each floating surface, preserving the theme's own color scheme.

The existing `CompanionGlassSchemeUITests` oracles are unchanged; its pixel sampler is shared with the new floating-surface checks. Final three-pass validation is reported in the PR. The unrelated standalone feedback-capture and app-restoration glass effects remain outside this lane.

## Final menu and footer captures

The after images were refreshed from source `2e5eb967d` after fixing the compact menu order and moving the single conversation ground behind both bar hosts. The three originally failing methods passed with their existing layout/pixel/dismissal assertions. The footer focus setup additionally requires an on-screen keyboard; if a cold Simulator leaves its keyboard below the window, a native space/delete edit restores the exact draft before any geometry or pixel proof.

Seven further capture/keyboard methods passed. The default compact menu follows Access → Model → Effort; Context remains the separate #756 addition between Model and Effort. The background is painted once within the conversation and the shared background modifier and sheet styling are unchanged.

| Capture | Light | Dark |
| --- | --- | --- |
| Default controls menu | ![Light menu](menu-light-after.jpg) | ![Dark menu](menu-dark-after.jpg) |
| Footer, keyboard down | ![Light footer down](footer-light-keyboard-down-after.jpg) | ![Dark footer down](footer-dark-keyboard-down-after.jpg) |
| Footer, keyboard up | ![Light footer up](footer-light-keyboard-up-after.jpg) | ![Dark footer up](footer-dark-keyboard-up-after.jpg) |

The full seven-class, three-pass validation is reported in the PR on the evidence commit; these artifacts add no further source or test changes.

## Queue-drain checkpoint

The first full run at `a6c8e2fa9` executed 57 methods: 54 passed, two existing forced-layout oracle self-tests reported their controlled expected failures, and one unexpected failure remained in `testOrdinaryWorkingOneThroughEightLinesKeepFullWidthAndFit`. Passes 2–3 did not run.

The failing test's saved hierarchies show the keyboard below the window at y=952 with expanded approval controls, and on screen at y=583 with the bounded Review row. The exact label comparison crossed those different editing viewports after closing the approval sheet. The setup correction shares a fully on-screen keyboard requirement between the footer and composer tests, restores editing when a sheet leaves only an offscreen keyboard, and waits for the bounded approval row before recording the Options baseline. The exact pinned-request comparison, draft checks, fit checks, and pixel thresholds remain unchanged.

That checkpoint was saved before the test-only correction could be compiled. The resumed proof below supersedes its deferred status; the app design source was unchanged by the keyboard setup correction.

## Resumed proof on the merged base

The feature branch was rebased onto `e23583cfb`. Four focused methods passed on rebased source `534b93058`, including the post-review eight-line case, XXXL menu, light footer flow, and overflow footer in both themes. Nine additional capture/contrast/keyboard methods passed. All 27 after captures above were refreshed from this build; before captures remain from `27a532a9e` plus the same socket-free sample fixture.

Composer and footer proof now share a fully on-screen keyboard precondition. After approval review, the existing refocus fallback checks keyboard geometry and waits for the bounded approval row before recording the Options baseline. The exact pinned-request comparison and all layout, draft, fit, dismissal, and contrast assertions remain intact.

This evidence commit adds no further application or test changes. The full seven-class ×3 results and final-binary deinit gate are recorded in the PR. The two existing forced-layout oracle methods are controlled expected failures and are checked by name; no unexpected failures or skipped methods are accepted.
