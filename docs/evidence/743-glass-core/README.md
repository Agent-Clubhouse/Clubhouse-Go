# Glass core review (#743)

Work in progress: after captures and final validation are deferred until the shared Go CPU slot is available.

All images come from the built-in sample desktop (`CompanionPreviewService`), with DEBUG-only, socket-free header-fixture states. No paired desktop or personal content was used.

Before: `27a532a9e` (#739) plus the same sample-state fixture and capture tests. After: the implementation in this PR. Device: one iPhone 17 Pro simulator, iOS 26.5 (23F73).

Display copies are 603-pixel-wide JPEGs. Contrast checks use the original full-resolution screenshots in the XCTest result, before resizing or JPEG encoding.

The working state has the keyboard open and Interrupt beside Send. Every state includes the other-agent banner. The ready state also shows the sleeping card with a fresh-session Wake action. The terminal state disables the sample desktop's phone terminal attachment so the terminal notice is visible.

The material changes intentionally replace nested glass controls with filled/plain controls, use one 24pt continuous card radius, and apply the composer's palette-owned regular-glass recipe to the surrounding floating surfaces. The native header-pill treatment from #739 is preserved. No existing UI oracle was relaxed.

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

