import XCTest

/// Rendered stills of the live call screen mid-stream (#1043, #1047), for before/after review. Each still is kept as
/// an attachment named `still-<variant>`. Run on a regular phone for portrait, landscape and AX XL, and on a small
/// phone for the compact still.
@MainActor
final class CompanionVoiceCallScreenStillsUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func still(_ variant: String, extra: [String] = [], landscape: Bool = false) {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-dispatch",
                             "--voice-mock", "--voice-mock-accepted", "--voice-mock-stream"] + extra, attempts: 1)
        XCTAssertTrue(element(app, "voice-mic").waitForExistence(timeout: 15))
        if landscape { XCUIDevice.shared.orientation = .landscapeRight }
        defer { XCUIDevice.shared.orientation = .portrait }
        element(app, "voice-mic").tap()
        let mid = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Line 4:")).firstMatch
        XCTAssertTrue(mid.waitForExistence(timeout: 30))
        // The screen's own capture: the app's screenshot draws a landscape app rotated into a portrait-width strip.
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "still-\(variant)"
        shot.lifetime = .keepAlways
        add(shot)
        element(app, "voice-end").tap()
    }

    func testStillPortrait() { still("portrait") }
    func testStillLandscape() { still("landscape", landscape: true) }
    func testStillAccessibilityXL() {
        still("ax-xl", extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])
    }
    /// Run on the small-phone simulator; the name records which device took it.
    func testStillCompact() { still("compact") }
}
