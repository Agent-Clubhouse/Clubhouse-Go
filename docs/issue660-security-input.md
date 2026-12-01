# Deterministic Full access smoke setup

Refs #660 and #653. Security proof tests remain gated; nothing is quarantined.

The nine recent first-attempt failures listed by the throughput analysis all stop in `CompanionPermissionMenuUITests.openMenu`, immediately after `typeText("Permission menu draft")`. The reported value is a prefix (`Pe`, `Permission `, `Permission menu dr`, and similar), before the menu or confirmation is opened. This is an input-setup race, not evidence that the Full access consequence oracle fails. The logs do not distinguish delayed accessibility observation from a missing final key event.

Representative original evidence:

- Main f242adfca: [run 45714012229, job 139559330482](https://github.com/Agent-Clubhouse/Clubhouse-Go/actions/runs/45714012229/job/139559330482), first attempt: `Permission menu ` at the draft assertion.
- [Run 46563457248, job 142358189039](https://github.com/Agent-Clubhouse/Clubhouse-Go/actions/runs/46563457248/job/142358189039), first attempt: `Permission menu dr` at the same assertion.

The smoke now enters the **same literal draft** through the real composer's system Paste action, as one native edit. It checks the initially empty isolated field, the native Paste action's existence and hittability, and exact complete value before opening controls. The pasteboard item is local-only. Setup completion has a five-second monotonic admission budget; a synchronous AX request may return later, but a late result cannot pass. The original exact draft assertion remains after setup.

This choice changes setup, not the security proof. Every consequence string, permission label, selected state, explicit Full access confirmation, action receipt and subsequent draft-preservation assertion is retained. All existing waits and the test's execution allowance are unchanged. There are no input replays, sleeps, new permission-action retries, product changes, or shared test-helper changes. Other permission tests retain their original typing route; this change is opt-in only for the fixed Full access smoke.

## Two other protected signatures

`testLandscapeEveryLevelIsReachableAndFullAccessStillConfirms` originally failed with `Permissions != Auto-accept edits`, including [main run 44946215071/job 136975303733](https://github.com/Agent-Clubhouse/Clubhouse-Go/actions/runs/44946215071/job/136975303733). Main already carries #612's independent loaded-section geometry classification. It retains complete meaning/driver labels, all levels, whole-pane/hittability checks and explicit Full access confirmation. Its current typing route and assertions are unchanged here.

`testDispatcherGrantOpenChatSwitchesTabsAndShowsTheRequest` originally failed after answering, trying to return to Needs you, including [main run 44946215071/job 136975303697](https://github.com/Agent-Clubhouse/Clubhouse-Go/actions/runs/44946215071/job/136975303697). Main already carries #622's `returnToNeedsYouAfterAnswer`: if necessary it expands the actual selected, hittable, collapsed Dispatch tab before a real Needs you tap and destination check. This PR does not change that file or its restart-mode/receipt/cleared-request assertions.

## Proof boundary

The original smoke passed 5/5 in an instrumented, current-main-product local baseline with eight CPU-load workers. No local failure was reproduced; its diagnostics run only after an original failure and were removed from the final source. The new native paste route passed its first execution on a freshly created iPhone 17 Pro/iOS 26.0 simulator. The repeated proof runs all three methods 20 times, without retry-on-failure, under parallel native and CPU load; exact outcomes belong in the PR and private author packet.

Original hosted failures use iOS 26.5, which is unavailable locally. Local 26.0 stability does not establish 26.5 stability; the PR's own hosted run supplies that platform comparison. The parent owns CI review and merging. Private logs/xcresults are retained; no screenshots are published. CI configuration and scripts/ci are outside this change.
