# Behavior Specs (Mirrored from Desktop)

Verbatim mirror of the 13 Go-applicable behavior specification domains (`11 Shared` + `2 Go`) from Clubhouse Desktop.

- **Desktop source repository:** `Clubhouse` (read-only mirror source)
- **Desktop source commit (`origin/main`):** `feb854667145a50719967bf480204c711662ee94`
- **Artifact comments and ordering:** copied from the later Desktop commit `cb9062b783b354fc4800284be5fd67203c5402a2` (PR #6807), which added them
- **Grant approval digests:** copied from the later Desktop commit `d2a03989123e6bff9c62473e1cb6f4f08e531190` (PR #6828), which added them
- **Mirrored files:** **31 `.feature` files** and **15 `specs/fixtures/*.json` files** (byte-for-byte verbatim copies)

## How SwiftPM Binds These Specs

No regex step definitions and no third-party Cucumber/Gherkin runner are used.

- Shared loader: [`Tests/ClubhouseTransportTests/Support/BehaviorSpecFixtures.swift`](../Tests/ClubhouseTransportTests/Support/BehaviorSpecFixtures.swift) (part of `AnnexTestSupport`), resolving `specs/` and `specs/fixtures/` relative to `#filePath` without modifying `Package.swift`. The `BehaviorSpec` suite executes on the full **macOS SwiftPM lane** (`CompanionDomainTests` / `ClubhouseTransportTests`). Linux portable CI (`scripts/ci/linux/portable.py`) runs its separate curated allowlist in `scripts/ci/linux/scope.json` and does not copy `specs/`.
- Integrity check: [`Tests/ClubhouseTransportTests/BehaviorSpecManifestTests.swift`](../Tests/ClubhouseTransportTests/BehaviorSpecManifestTests.swift) verifies every mirrored `.feature` file exists and starts with `Feature:`, every mirrored `.json` fixture parses cleanly (version `1`: `schemaVersion` on the 13 Shared fixtures, `version` on the 2 Go fixtures), and no unmanifested files appear in `specs/` or `specs/fixtures/`.
- Executable bindings: native Swift Testing (`@Suite` / `@Test`) files named `BehaviorSpec*.swift` load the JSON fixtures and exercise the `CompanionDomain` and `ClubhouseTransport` code that SwiftPM compiles. They cover the Go domain and transport contracts behind each fixture, not every step of every scenario: SwiftUI views, the `ShareViewController` glue in the share extension and Desktop-host-only clauses are not exercised.

## Mirrored Domains & Binding Status

All **13 of 13** Go-applicable domains are bound.

| Domain | Scope | Feature Files | Fixture | Wave | SwiftPM Binding Status |
| --- | --- | --- | --- | --- | --- |
| 05 · Helper presets & Auto rules | Shared | `helper-presets-and-requests.feature`, `helper-auto-rules.feature` | `helper-presets-and-auto-rules.json` | Wave 1 | Bound (`BehaviorSpec05HelperPresetsTests.swift`) |
| 06 · Smart routing & quota pacing | Shared | `smart-routing-selection.feature`, `quota-pacing-and-reserves.feature` | `smart-routing-and-quota-pacing.json` | Wave 1 | Bound (`BehaviorSpec06SmartRoutingQuotaTests.swift`) |
| 07 · Chat streaming & recovery | Shared | `chat-streaming-and-queuing.feature`, `chat-reconnect-recovery.feature` | `chat-streaming-and-recovery.json` | Wave 2 | Bound (`BehaviorSpec07ChatStreamingRecoveryTests.swift`) — tracks known `session_ended` drift |
| 08 · Chat attachments & limits | Shared | `chat-attachments-desktop.feature`, `chat-attachments-paired-uploads.feature` | `chat-attachments-and-limits.json` | Wave 1 | Bound (`BehaviorSpec08ChatAttachmentsTests.swift`, `BehaviorSpec08ChatAttachmentsDomainTests.swift`) |
| 09 · File, gallery & HTML previews | Shared | `file-and-gallery-previews.feature`, `html-preview-sandbox-and-source.feature`, `artifact-preview-isolation.feature` | `files-galleries-and-html-previews.json` | Wave 2 | Bound (`BehaviorSpec09FilesGalleriesHTMLTests.swift`) |
| 09 · Artifact comments & ordering | Shared | `artifact-comments-and-ordering.feature` | `artifact-comments-and-ordering.json` | Wave 2 | Bound (`BehaviorSpec09ArtifactCommentsTests.swift`) — the phone's side only: Desktop parses, routes and wakes, so those clauses are checked through the replies its routes send |
| 10 · Approvals & permission gating | Shared | `approvals-and-policy-checks.feature`, `cross-device-approval-reconciliation.feature` | `approvals-and-permission-gating.json` | Wave 1 | Bound (`BehaviorSpec10ApprovalsTests.swift`) |
| 10 · Grant approval digests | Shared | `grant-approval-digest-parity.feature` | `grant-approval-digest-parity.json` | Wave 1 | Bound (`BehaviorSpec10GrantDigestParityTests.swift`) — the phone's side only: Desktop checks the digest and settles the request |
| 15 · Annex pairing & sync | Shared | `annex-pairing-and-trust.feature`, `annex-sync-and-reconnect.feature` | `annex-pairing-and-sync.json` | Wave 1 | Bound (`BehaviorSpec15AnnexPairingSyncTests.swift`) — tracks known `needs_pairing` drift |
| 16 · Paired remote control | Shared | `paired-remote-commands.feature`, `paired-command-receipts-and-reconciliation.feature` | `paired-remote-control.json` | Wave 1 | Bound (`BehaviorSpec16PairedRemoteControlTests.swift`, `BehaviorSpec16QueueRemovalDomainTests.swift`) |
| 17 · Go navigation & drafts | Go | `go-navigation-and-drafts.feature`, `go-needs-you-triage.feature` | `go-navigation-and-conversations.json` | Wave 2 | Bound (`BehaviorSpec17GoNavigationConversationsTests.swift`) |
| 18 · Go Share Extension & outbox | Go | `go-share-extension-intake.feature`, `go-share-offline-outbox.feature` | `go-share-extension-and-outbox.json` | Wave 2 | Bound (`BehaviorSpec18GoShareOutboxTests.swift`) |
| 19 · Voice calls | Shared | `voice-call-availability-and-consent.feature`, `voice-call-session-and-after-call.feature` | `voice-calls.json` | Wave 2 | Bound (`BehaviorSpec19VoiceCallsTests.swift`) |
| 20 · Group projects & federation | Shared | `group-project-board-and-authority.feature`, `group-project-membership-and-identity.feature`, `federated-dispatchers.feature` | `group-projects-and-federation.json` | Wave 1 | Bound (`BehaviorSpec20GroupProjectsFederationTests.swift`) |
| 22 · Updates, diagnostics & telemetry | Shared | `app-updates-and-approvals.feature`, `usage-attribution-and-diagnostics.feature`, `telemetry-opt-in-and-export.feature` | `updates-diagnostics-and-telemetry.json` | Wave 2 | Bound (`BehaviorSpec22UpdatesDiagnosticsTelemetryTests.swift`) |

## Known Wave 1 Contract Drift

- **Domain 15 (`olderPairing`):** `AnnexHTTPValidation.error(_:)` in `Annex/Annex/Transport/AnnexHTTPValidation.swift` only preserves `"peer_not_paired"` on HTTP 401 and collapses `"needs_pairing"` to `.unauthorized`; `AnnexIO.swift` likewise only matches close reason `"peer_not_paired"` on WebSocket close `4401`; `CompanionLiveService.swift` only invokes `onNetworkRefusal` for `.rejected(status: 401, code: "peer_not_paired", message: _)`. Go still treats `.unauthorized` as a non-retryable pairing failure (`"Pair this computer again to restore access."`), while `BehaviorSpec15AnnexPairingSyncTests.swift` keeps the exact `"needs_pairing"` code assertion wrapped in `withKnownIssue` until production code is updated.

## Known Wave 2 Contract Drift

- **Domain 07 (`session_ended`):** Desktop `src/shared/chat/session-folds.ts` clears pending permissions and questions when a session ends; Go's `CompanionChatProjector.endSession` leaves those question and approval rows `.pending`. Nothing is sent for them in the tested state, but they still read as waiting. `BehaviorSpec07ChatStreamingRecoveryTests.swift` keeps both exact assertions wrapped in `withKnownIssue` until production code is updated.

## Limits of the Wave 2 Bindings

SwiftPM does not compile the app's views or the share extension's sheet, so the search predicate in `CompanionSearchView` and `ShareViewController` are not exercised here. Desktop-host-only clauses (for example usage de-duplication, pausing a telemetry destination and answering a local installer prompt) are noted inline in the binding files.
