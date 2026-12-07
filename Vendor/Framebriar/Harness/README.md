# Simulator harness

A small app and tests for what `swift test` can't reach: real UIKit windows, sheets and the composer. It uses in-memory stores and a fake transport, so it opens no socket and uses no real invitation. It isn't part of the package and isn't in CI.

```sh
cd adapters/swift/Harness
xcodebuild test -project FramebriarHarness.xcodeproj -scheme FramebriarHarness \
  -destination 'platform=iOS Simulator,name=iPhone 16' -derivedDataPath "$(mktemp -d)"
```

- `UITests/` post the Darwin notification `com.apple.UIKit.SimulatorShake`, and the event goes through UIKit's own motion delivery.
- `UnitTests/` run hosted in the app and call `motionEnded` directly, to test the hook and routing with real windows.
- `ComposerUITests` also runs the report diagnostics modes through the real `FeedbackView`, including the override dropped after an enrollment change.
- `ScreenshotEditorUITests` runs zoom, the pen, redaction, Undo, Cancel, Done, Send and a shake through the real `FeedbackScreenshotEditor`, and compares the bytes the fake service received with the capture. Synthetic drags and pinches say nothing about how drawing feels on a device.
- `LargeTextUITests` runs the composer and every editor tool at Accessibility XXXL. Run it on a 375 pt simulator such as iPhone SE (3rd generation) to test the smallest supported width. It also taps the attached image's whole frame, and calls `accessibilityActivate` and the named action through the app's own accessibility tree. That doesn't run VoiceOver or Switch Control. It also covers a short landscape window, and reads what the image's row exposes in each state.
- `ShakeMultiSceneUITests` needs an iPad simulator, and skips itself when two scenes aren't on screen.

**Simulator-only.** That notification skips the device's sensors and anything iOS does before UIKit delivers the event, so these results say nothing about hardware or the Shake to Undo setting there.

In the shake tests, `count-chain` means the event reached `UIApplication`, past every window, which separates "the hook received it and the chain continued" from "the composer opened" (`count-perform` and the composer's navigation bar).

`ScreenshotEditorUITests/testBarActionContrastWithBlackHostTint` injects a black host tint and checks, from
the screenshot's pixels, that every bar action in the editor and composer is readable: light/dark × standard/
increased contrast. Increase Contrast uses the window's UIKit trait override, and applies to the editor run.

`testUndoCancelDoneAndSendMatch` checks that Cancel, Undo, Done and the composer's Cancel and Send have the
same text color, size and weight, with the same surface and height within each screen, and that disabled Undo
and Send are dimmed but readable. It runs light and dark, each standard, increased and under a themed host
(`--host-theme`, made-up colors). It retains the editor and composer screenshots.

Both open generated images, and need an iPhone in portrait. Run `LargeTextUITests` on an iPhone SE: its short
landscape test needs a window under 400 points tall.
