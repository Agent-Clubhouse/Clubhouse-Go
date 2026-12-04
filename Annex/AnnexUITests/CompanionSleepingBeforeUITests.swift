import XCTest

@MainActor final class CompanionSleepingBeforeUITests: ReliableUITestCase {
    func testCaptureSleepingComposerBeforeSessionChoice() {
        let app = launchApp(["--companion-preview", "--companion-preview-light"], attempts: 1)
        let row = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-juniper").firstMatch
        let fold = app.descendants(matching: .any).matching(identifier: "fold-quiet-preview-studio-clubhouse").firstMatch
        scrollUntilExists(fold, in: app); expandFold(fold, revealing: row, in: app)
        let composer = app.textFields["companion-composer"]
        waitAndTap(row, until: composer)
        XCTAssertFalse(app.segmentedControls["wake-first-message-session"].exists)
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "Sleeping first message — before"; capture.lifetime = .keepAlways; add(capture)
    }
}
