# Scroll diagnosis checkpoint

Work in progress, not a product fix. No root cause or successful reproduction has been established.

The added `PRIVATE_HTML_DIAGNOSIS` compile condition enables temporary numeric layout/load logging and loopback-only sample-service input for local Release diagnosis. It is absent from normal builds. No private page contents, screenshots or source paths are included here.

Completed observations on the preceding diagnostic head `5d2622205`:

- Native full file-route comparison: four page variants, one content read and one navigation/commit/finish each, zero termination callbacks, stable view/document generation. All 144 programmatic offset samples matched the requested position within 3 pt.
- One page initially reported 1709 pt native content height, then 14912 pt by the next sample. Removing backdrop filters did not remove that transition. Its cause remains unresolved.
- Safari comparison: one document GET per variant. Its sticky-header accessibility anchor did not establish exact outer scroll offsets.
- These simulator measurements do not rule out physical-device GPU, tile-memory or jetsam behavior.

The follow-up instrumentation captures early DOM/native geometry and immediate real touch flings, plus margin drags in Safari. Its first Release build failed because the sample history expression exceeded Swift's type-check budget. This checkpoint separates the expression into typed values, but that correction has **not been compiled or run**. The queued retry was stopped before admission for the workspace pause; no active build or test was interrupted. There are no follow-up touch/layout results yet.

Local-only scripts, logs and private inputs remain under `/tmp/go-previews-html-reset-proof/`. Resume with the existing `touch-chain.sh` through its go-slot stages only after the pause is lifted. Do not run another chain while one exists. Keep the user's candidate build first. The temporary checkout and patch should be compared to this checkpoint before resuming.

The synthetic UI harness also has outstanding failures (periodic-redraw accessibility timing and revealing the second file chip). The full `CompanionHTMLPreviewUITests` rerun has not completed. Do not report the UI proof green or open a fix PR on this evidence.
