# Terminal links and the login round trip

A person runs `claude` → `/login` in a phone-spawned shell, opens the address, authorizes, and pastes the code back
into the same shell. Backgrounding Go disconnects it, and the desktop then ends every shell the phone spawned, so the
page must be opened without leaving the app.

- **Detection** starts with the newest logical line. `CompanionTerminalScreen.logicalLinesNewestFirst()` visits the
  alternate screen first when it is active, then the main screen and its scrollback. `links()` in
  `CompanionTerminalLinks.swift` stops once it has the requested number of distinct addresses (eight by default).
  The last cell of a row carries `wrapsToNextRow` when autowrap moved output onto the next row. The scanner joins
  these rows so an address survives a soft wrap, even at the scrollback boundary. A hard newline always starts a
  new line. A resize does not reflow existing lines. Inserting, deleting or scrolling rows clears the wrap mark where
  the rows stop following one another. Addresses end at whitespace, quotes, brackets, box-drawing characters or
  invisible format characters. The scanner trims sentence punctuation, unmatched closing brackets and surrounding
  Markdown emphasis marks.
- **OSC 8 hyperlinks** appear under their full HTTP or HTTPS target. An invisible format character anywhere in
  the target causes the scanner to reject the entire target. A screen keeps up to 1,024 distinct targets and
  discards OSC strings longer than 2,048 bytes. Other OSC sequences are unchanged.
- **UI**: a Links button appears in the terminal's toolbar when links exist (`terminal-links`). The sheet lists the newest
  links (`terminal-link-open-N`, `terminal-link-copy-N`). Open shows the address in `SFSafariViewController`, presented
  over full screen with UIKit so the terminal never leaves the hierarchy; the scene stays active, so the connection and the
  shell stay up. Copy puts the exact text on the pasteboard. Dismissing Safari restores the keyboard if it was up.
  The page is presented `.overFullScreen`, which does not take the terminal's view off screen (verified on the iOS 26.0
  simulator: closing on every `onDisappear` still passes the round trip), so `onDisappear` closes the shell only when the
  terminal itself goes. If every presentation is cleared from outside (the Message Dispatcher App Intent), the page leaves
  with it without calling its delegate: the shell is closed, and the next Open notices the stale browser (its weakly held
  controller has no presenter) and works.
- **New shell**: after a dropped connection the notice says the desktop ended the previous shell and its programs. A shell
  is never replaced silently.
- Preview shell: the `links` command prints a synthetic Claude-like login prompt for the UI test.

Not handled: a program that wraps long text itself with hard newlines and no OSC 8 hyperlink (a hard newline is never
joined), and the Links action on a terminal-mode agent's PTY inside its chat (full-screen terminals only).

## Shell reattach (consumer of desktop Clubhouse#3843, proposed wire)

When the desktop advertises top-level `shellReattach: {version, graceSeconds}` and the phone knows that version
(`supportsShellReattach`: terminals usable, `version == 1`, `graceSeconds > 0`; an unknown higher version is the legacy path),
a dropped connection no longer costs the shell:

- After the connection returns, a shell that had been acked sends `pty:reattach-shell {sessionId, cols, rows}` under the
  **same** id instead of a spawn. The ack's `buffer` is applied like an attach snapshot (output that raced ahead is buffered
  and cut by `outputSeq`), the shell is resized to the phone's size, and no new-shell notice is printed.
- A refused reattach (`code ?? message`) is shown, never turned into a spawn: `session_expired`, `session_exited` (exit code),
  `terminal_unavailable` (retriable: Try again re-sends the reattach under the same id), `session_not_found`,
  `invalid_session_id`, `session_in_use`, `authorization_revoked`, `too_many_shells`, `internal_error`, and unknown codes.
- A New shell after an exit or any failure other than `terminal_unavailable` uses a **new** session id.
- Without the capability the legacy path stays: a spawn under the same id and the ended-shell notice.
- A spawn that was sent but never acked before the drop may have made a detached shell on the desktop (only the ack was
  lost), and a same-id spawn would replace it. With the capability the phone reattaches instead; an ack resumes the same id.
  Every refusal is shown and nothing spawns: `session_not_found` / `invalid_session_id` here read "This shell didn't start
  before the connection dropped." Only the person's New shell spawns, once, under a **new** id. Without the capability it
  respawns under the same id as before.
