# Framebriar integration handoff

The Companion interface uses the complete native SDK from `masra91/framebriar`, commit **`b8f479f3617ffc0cc36124a31b18e1c3ad4e623a`** (framebriar PR #121, on `main` after `v0.10.0`; unreleased, so there is no tag or release manifest), subdirectory `adapters/swift` (tree `d81a90e6bc1b28481429d423f11f088258215f2e`). The manifest, sources, README and MIT `LICENSE` are vendored unchanged; the SDK's own `Tests` and `Harness` are left out. `Vendor/Framebriar/SOURCE.json` records the immutable commit, what was left out and every kept file’s SHA-256. There are no local SDK patches. The package stays local because the monorepo root is not a Swift package. [The verification receipt](docs/framebriar/sdk-b8f479f-verification.json) covers the original copy of all 49 files, before those two folders were left out.

`scripts/verify-framebriar-vendor.sh` checks every vendored file against SOURCE.json and reports changed, missing and added files; CI's Swift packages lane runs it on any change under `Vendor/Framebriar`. To update, refresh from a tag or full commit SHA, which runs the SDK's own tests first: `scripts/verify-framebriar-vendor.sh --refresh <tag-or-commit>` (add `--from <framebriar checkout>` to use a local clone).

## What changed

- `Vendor/Framebriar`: pinned, independent local Swift Package with `Framebriar` core and optional `FramebriarUI`; see its README for wire/storage/privacy details.
- `Companion/Views/CompanionFeedback.swift`: composition adapter and Settings rows. It has no reference to prompts, agent history, transport credentials, trust registry, or logs.
- `Companion/Views/CompanionAppRoot.swift`: owns one feedback model and one telemetry bridge for the app lifetime, drives foreground-only delivery, and shows expiry/access/offline notices outside Settings. Settings exposes invitation redemption, enrollment clear, queue count/capacity, retry/clear, and explicit feedback review.
- `Companion/Views/CompanionTelemetry.swift`: enrollment-gated Framebriar telemetry (below).
- `Annex.xcodeproj`: links the two local package products. Signing and network configuration are unchanged.
- `FramebriarIntegrationTests`: checks the registered mobile scope and verifies, using memory stores and mock transport, that foreground activation does not enroll or send requests before explicit enrollment. `CompanionTelemetryTests` does the same for telemetry (nothing before enrollment or after disconnect, one session ID, the `feedback.submitted` marker), against a mock service.

`--companion-preview` and nonpersistent test runtime do not start feedback.

## Registered mobile configuration and explicit enrollment

`Annex/Info.plist`, used by both Debug and Release, supplies the non-secret `FramebriarGameID` **`clubhouse-annex`**. The existing Framebriar registry at revision 19 was verified read-only on 2026-10-24: this enabled scope maps to `Agent-Clubhouse/Clubhouse-Go`. Desktop uses the separate `clubhouse` scope. The mobile ID is supported by that registry mapping, not inferred from the similarly named Bonjour service. The SDK's fixed service base is `https://framebriar-masra91-poc.azurewebsites.net/api`.

Configuration enables Invitation & enrollment in Settings; it does not grant access or enroll automatically. Missing configuration or unavailable protected storage still fails closed. Do not add an invitation, access token, refresh token, owner/master token or connection string to the repository or build configuration.

When the user chooses to enroll:

1. Open Desktops & settings → Invitation & enrollment and enter an owner-issued v2 invitation for the mobile scope. The secure field is cleared immediately.
2. Open Send feedback, type notes and optionally choose an image with the system photo picker, review the image and optional incident references, then Submit reviewed feedback. The SDK captures the screen only on a shake (see below), never in the background. Submission confirms a protected local save; only a matching service receipt confirms delivery.
3. Incident-bearing reports remain queued until a current access response advertises `feedbackCorrelationVersion: 1`; an older service cannot cause their metadata to be dropped or sent without that capability. Ordinary reports retain their existing delivery behavior.

Live enrollment/delivery and any service deployment remain separate validation. This consumer update does not issue invitations, register an app, modify credentials or deploy the service.

`FramebriarBuildSHA` in Info.plist expands the `FRAMEBRIAR_BUILD_SHA` build setting. `scripts/testflight.sh` sets it to the archived commit, so TestFlight reports and telemetry carry `buildSha`; local and CI builds leave it empty and send none. `CompanionBuildInfo.buildSHA` accepts only 7–40 hex digits, so an empty or unexpanded value never makes the configuration invalid.

## Telemetry

Framebriar's rule is that enrolling enables telemetry, and Settings says so next to Developer feedback: "Enrolling in developer feedback also sends usage and diagnostic telemetry to the developer…". The SDK's `EnrollmentView` shows its own disclosure as well, because the model has telemetry.

`CompanionTelemetry` follows the README's Clubhouse Go recipe:

- One `Telemetry`, built next to the `Client` with the same configuration, `appVersion`/`appBuild` from Info.plist and the common `app.telemetry.schema_version`/`app.platform` attributes, passed to `FeedbackModel(client:telemetry:incidentProvider:)`. None in test mode.
- Nothing is recorded or sent before enrollment; clearing enrollment stops it and forgets the in-memory queue.
- The diagnostics instance ID is adopted as `FramebriarSession.id`: one UUID for the report `sessionId`, telemetry `session.id` and incident `phoneInstanceId`.
- `AnnexTelemetry` spans are captured while enrolled and exported with their events, mapped onto `app.*`; pings are counted, not recorded one by one. `feedback.submitted` follows each saved report. MetricKit crash and hang diagnostics start at launch. The SDK flushes on entering the background.

Mapping, privacy and limits: [docs/opentelemetry.md](docs/opentelemetry.md#framebriar-telemetry-enrolled-users). The App privacy declarations: [docs/testflight.md](docs/testflight.md#app-privacy).

Owner side: the registry entry for `clubhouse-annex` must have telemetry on (Mason's go-ahead); until then the gateway answers 403 and the emitter stops until the next enrollment.

Runtime initialization fails closed on storage/Keychain errors. A protected-data lock may require recreating the runtime after device unlock/app relaunch; it never falls back to plaintext or empties the queue. Default file storage is single-client/process only; do not also initialize it from an extension. No cross-platform migration is attempted.

## Validation

```sh
scripts/verify-framebriar-vendor.sh
swift test
```

`FramebriarIntegrationTests` (app unit tests) `FramebriarShakeUITests` and `FramebriarShakeDiagnosticsUITests` (app UI tests) run in CI with the rest of the app suites; see `docs/testing.md`. Photo picker/accessibility flows, actual device Keychain/file protection and live enrollment remain device acceptance gates.

## Shake shortcut

The optional shortcut opens the same composer as Settings → Send feedback on a recognized shake. It does not send, enroll, or start telemetry. The user reviews the exact notes and image and explicitly taps Submit reviewed feedback.

### Shake screenshot

With “Attach a screenshot when you shake” on (`CompanionFeedback.shakeScreenshotPreferenceKey`, default on), the SDK captures the key window on the device before the composer appears. It uses `drawHierarchy(afterScreenUpdates: false)`, so the composer itself isn't in the image, and encodes a PNG within 8 MiB / 20 MP, downscaled if needed. The screenshot is pre-attached for review:

- The user can tap **Remove attachment** or replace it from Photos.
- It is held in memory only; Cancel discards it.
- It is saved and sent only if the user taps **Submit reviewed feedback**.
- No capture is taken while a secure text field is first responder.

Turning the toggle off (it is disabled while shake itself is off) opens an empty composer. `CompanionAppRoot` passes the preference as `shakeToOpenFeedback(..., captureScreen:)`. The Settings privacy copy states this. Screens can show private text, such as conversation content, which is why the image is always shown for review and never sent without Submit.

`CompanionFeedback.shakePreferenceKey` is a local `AppStorage` preference, default on for eligible enrolled users. The Settings toggle “Shake to open feedback” disables the shortcut; Settings → Send feedback remains available. The root `shakeToOpenFeedback` modifier is eligible only for an active scene and `canSubmit == true`. Host flags and UIKit presentation checks suppress sheets/alerts/pickers, active text input is not displaced, and repeated motion/presentation boundaries are debounced for two seconds.

The DEBUG-only `--framebriar-shake-ui-testing` fixture (`FramebriarShakePreview`) has in-memory storage and a transport that always throws without opening a socket; it never restores a paired desktop. `--framebriar-shake-unenrolled` starts it unenrolled and `--framebriar-shake-companion-layout` wraps it in a Companion-like split view. `FramebriarShakeUITests` injects UIKit `motionEnded(.motionShake)` into the first responder and drives the actual composer/Settings presentation. It verifies:

- a shake pre-attaches a removable screenshot;
- reviewing and cancelling queues nothing, and only Submit queues a report;
- with the screenshot toggle off, a shake attaches nothing;
- the fixture transport never opens a socket (zero network calls on every path that doesn't submit). Physical sensor detection remains a device acceptance check.

## Shake while unenrolled

Field report: “shake for feedback doesn't work.” Root cause: the SDK receiver is eligible only when `canSubmit == true`. While the user was unenrolled, nothing held first responder, so UIKit delivered the shake to no handler and nothing happened. Meanwhile the Settings toggle showed On. `FramebriarShakeDiagnosticsUITests` reports which responder receives the shake: `none` while unenrolled. It also shows the enrolled shortcut working in a Companion-like split view across push, pop and keyboard dismissal. The shortcut is suppressed only while the composer TextField is first responder, which is intentional.

The fix is app-only and Vendor/Framebriar is unchanged. `shakeToExplainFeedbackEnrollment` installs an app-owned receiver that is eligible only while status is loaded and unenrolled, so it is never eligible at the same time as the SDK receiver. A shake shows “Feedback enrollment required” with Set up feedback (opens `EnrollmentView`), Turn off shake, and Not now. It never enrolls, captures or sends anything. Settings also states the requirement next to the toggle. Detecting a physical shake remains a device acceptance check.

## SDK v0.10 adoption proof

Read upstream `docs/sdk-0.10-adoption.md` at `v0.10.0`. The complete local package is pinned above. The app's existing held-report Clear flow already passes the status's current `clearToken`; there is no legacy Clear fallback. The upgrade changes only the SDK's telemetry implementation, telemetry limit constants and its regression tests relative to the previously adopted `7b7de7d` tree. Enrollment, queue, model and wire source files are byte-identical.

`Tests/FramebriarAdoption` is a consumer-only local package using `Vendor/Framebriar`. Its injected transport never opens a socket. It covers old enrollment/queue bytes, silent refresh without redemption, offline persistence followed by single receipt-backed delivery, stale Clear refusal and positive telemetry retry deadlines. `FRAMEBRIAR_ADOPTION_SDK` selects an immutable old SDK copy for the failing-first run; `FRAMEBRIAR_ADOPTION_STORE` and `FRAMEBRIAR_ADOPTION_PHASE=seed|restore` split the cross-version storage check across two processes. The old process exits before the new SDK opens the same scope. Ordinary local runs retire the first Client before creating the second. Synthetic enrollment storage reproduces the SDK record codec; real device Keychain/file-protection acceptance remains separate.

Production keeps one Client per scope: `ClubhouseGoApp` owns the one `CompanionStateLifetime<CompanionRuntime>`, and `CompanionRuntime` creates feedback once. The built manifest disables multiple scenes; the existing scene-ownership CI tests assert one runtime/client even when a second scene is requested. No second Client, extension, storage owner or production factory is added here (upstream #67's single-Client boundary remains required).

## Feedback bar actions (b8f479f)

Since `v0.10.0`, the only SDK source changes are in `FeedbackView.swift` and `FeedbackScreenshotEditor.swift`: Cancel, Undo, Done and Send are plain system bar buttons in the system label color, with one size, weight and disabled dimming. Undo sits beside Done, and the editor's dark canvas no longer runs under its navigation bar. These buttons no longer take a host's tint or foreground style. The rest of the vendored difference is the upstream harness, README, an SPDX line and the license.

`FramebriarUndoContrastUITests` uses Go's actual composer and editor in light and dark, and compares the rendered pixels of OCR-identified words: Undo, Done and Send against Cancel for color, size, weight, surface and target height, and disabled Undo against disabled Send. The fixture sets the appearance on its window (`--framebriar-appearance-light`/`-dark`). XCTest cannot change Increase Contrast; run the class after `xcrun simctl ui <udid> increase_contrast enabled` to cover it (CI runs standard contrast). Screenshots are retained by CI. Physical-device, VoiceOver and real-host light/dark/Increase Contrast acceptance remains open.
