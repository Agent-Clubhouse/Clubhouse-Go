# Desktop parity drain checkpoint — 2026-12-03 17:06 UTC

Go validation is paused by the user. No new slot runs or PRs until the user resumes. Existing queued processes remain alive; do not kill or replace them during the drain.

## Source branches saved

| Issue | Branch | Head | Evidence |
|---|---|---|---|
| #760 | go-parity/760-execution-policy | 61247bafb91028f845019f87268b51bdb1fa0e32 | App/source c16a29521d12b8bafa858dcdd0b7ed66b188b9c2 passed focused 34/7 and full package 2006/231; test-only f3ab2d044de463bf61c8bb901e8b5faf2259cbcc passed four UI cases. New Escape proof at612 remains queued, not green. |
| #759 | go-parity/759-quick-start-v2 | 9f4c842c0f6b37e383952ca656a323aead84b1dc | App/source161c1791de3c67047e6c3c822d2bf9fc82e147fa passed focused6/3, full2012/234. Current test-only head adapts native popover cancellation; before/after UI pending. |
| #762 | go-parity/762-provider-rules | 2dab4926cd975a1dcda35e0d8bc2cac04e361a08 | Full2018/237 passed; focused20/5 passed at preceding test-only headc264c3512f7c50fcab0ae68a3ec9f28f10e40b57. Has UI changes and shared transport files; hold PR until760 lands and before/after proof. |
| #758 | go-parity/758-wake-first-message | 1739b66bd3d80366d8e4180c5a7c46a3e22145c6 | Focused66/3, full2022/238 passed. Hold for rebase after glass lands, then UI/affinity proof. |

#771 (#757) merged as e23583cfbffe958797117ee35a3fa5dda41f3949. A read-only merge-tree check of that main against612 reports conflicts in CompanionAgentSettingsDecoding.swift, CompanionStore.swift and scripts/isolated-deinit-policy.json. No rebase has started. Rebase760 after resume, preserve current-main behavior, review only affected ownership entries, and rerun the package suite on its new exact head. The queued old-head Escape proof cannot substitute for proof of later integration changes. No760 PR is open.

## Queued processes (observed alive, 17:06 UTC)

- PID43441, PPID1: `/tmp/go-parity-ui-proof.sh 760-ui4 ...`, with go-slot child43447. Expected head612. `/tmp/go-parity-760-ui4.{out,log,status}`. Its body builds while the owned simulator is shut down, runs deinit unit/binary checks, then four policy UI cases plus the hosted public accessibility Escape action test. No literal VoiceOver Z gesture is claimed.
- PID45123, PPID1: `/tmp/go-parity-759-ui-chain.sh`. Waits for760-ui4 success, then759 before and after UI runs, each through go-slot. It remains queued. No759 UI result exists yet.
- All own package chains finished; no own package waiter remains alive.

Owned simulator:8FFF1D22-07E7-437E-BA27-909F5AACCE8B. No photos/media are seeded. Keep it during the drain. At eventual completion, delete this owned simulator. Every build/test/boot remains subject to the shared go-slot gate; Xcode uses GO_XCODE_JOBS and GO_SWIFT_FLAGS, package runs use GO_SLOT_KIND=pkg and jobs2. Do not remove the pause file without the user's resume.

## Other saved evidence

- This evidence branch contains760 before/after/confirmation/unconfirmed PNGs and provenance; original image commit e27cac13055759fb747a254fe8f49f2610928893.
- go-parity/759-before-evidence: f1b5048944fca60a591667f66fd0b4c70c8bc8b9, prefeature app plus test-only screenshot harness.
- go-parity/762-before-evidence: 5f3657eada3ead611759380ab7be3a1d18d932b5, prefeature app plus test-only Plan limits capture.
- Local run logs/results: /tmp/go-parity-760-{green2,full2,ui3}.*, /tmp/go-parity-759-{green2,full1}.*, /tmp/go-parity-762-{red,green2,full2}.*, /tmp/go-parity-758-{red,green1,full1}.*. API red baselines762/758 failed to compile on absent APIs; do not call them behavioral red runs.
- Local PR drafts: /tmp/go-parity-{760,762,758}-pr-body.md. These still need exact-head proof/UI counts before publication. Checkpoint/proof notes: /tmp/go-parity-proof-matrix-current.md.

Only untracked build-cache symlinks (`.build`) and the760 Spotlight marker (`.metadata_never_index`) remain in source worktrees. They are local artifacts, not source changes. Preserve them. No source edits are uncommitted.

## Deferred scope

758 must retain glass's `CompanionWakeButtons(...onGlass:true)` and `.companionFloatingSurface()` with a plain native selector. Wake-on-refusal still requires a desktop structured refusal/recipient slice and fixture; never derive authority from prose. Selected-session and next-wake runtime endpoints remain deferred until declared for phones. Held756 pill shape,761 and763 remain unbuilt.
