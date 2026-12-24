import XCTest

@MainActor final class CompanionQuickSpawnV2UITests: ReliableUITestCase {
    private func open(declared: Bool) -> XCUIApplication {
        var flags = ["--companion-preview", "--companion-preview-light"]
        if declared { flags.append("--companion-preview-quick-spawn-v2") }
        let app = launchApp(flags, attempts: 1)
        XCTAssertTrue(app.navigationBars.buttons["New agent"].waitForExistence(timeout: 15))
        app.navigationBars.buttons["New agent"].tap()
        XCTAssertTrue(app.segmentedControls["new-agent-kind"].waitForExistence(timeout: 10))
        app.segmentedControls["new-agent-kind"].buttons["Quick"].tap()
        let options = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Runs on and model,")).firstMatch
        XCTAssertTrue(options.waitForExistence(timeout: 5)); options.tap()
        app.swipeUp()
        return app
    }
    private func captureState(_ app: XCUIApplication, _ name: String) { capture(app, "Quick start — \(name)") }
    func testUnadvertisedQuickStartControlsStayHidden() {
        let app = open(declared: false)
        XCTAssertFalse(app.buttons["quick-agent-access"].exists)
        XCTAssertFalse(app.buttons["quick-agent-parent"].exists)
        captureState(app, "without v2 declaration")
    }
    func testElevatedAccessRequiresConfirmationAndParentIsOptional() {
        let app = open(declared: true)
        let access = app.buttons["quick-agent-access"]
        XCTAssertTrue(scrollTo(access, in: app, maxSwipes: 5))
        XCTAssertTrue(app.buttons["quick-agent-parent"].exists)
        captureState(app, "Access and parent")
        for level in ["Auto", "Full access"] {
            access.tap(); app.buttons[level].tap()
            let confirm = app.buttons["Use \(level)"]
            XCTAssertTrue(confirm.waitForExistence(timeout: 5))
            captureState(app, "confirm \(level)")
            let cancel = app.buttons["Cancel"]
            if cancel.exists { cancel.tap() }
            else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.90)).tap() }
            XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
            XCTAssertTrue(access.label.contains("Computer default"))
        }
        access.tap(); app.buttons["Full access"].tap()
        let confirmFull = app.buttons["Use Full access"]
        XCTAssertTrue(confirmFull.waitForExistence(timeout: 5))
        waitAndTap(confirmFull, untilGone: confirmFull, attempts: 1)
        XCTAssertTrue(access.label.contains("Full access"), "Confirming raises Access to the level that was asked about: \(access.label)")
    }
}
