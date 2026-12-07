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
    private func capture(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = "Quick start — \(name)"; image.lifetime = .keepAlways; add(image)
    }
    func testUnadvertisedQuickStartControlsStayHidden() {
        let app = open(declared: false)
        XCTAssertFalse(app.buttons["quick-agent-access"].exists)
        XCTAssertFalse(app.buttons["quick-agent-parent"].exists)
        capture(app, "without v2 declaration")
    }
    func testElevatedAccessRequiresConfirmationAndParentIsOptional() {
        let app = open(declared: true)
        let access = app.buttons["quick-agent-access"]
        XCTAssertTrue(scrollTo(access, in: app, maxSwipes: 5))
        XCTAssertTrue(app.buttons["quick-agent-parent"].exists)
        capture(app, "Access and parent")
        for level in ["Auto", "Full access"] {
            access.tap(); app.buttons[level].tap()
            let confirm = app.buttons["Use \(level)"]
            XCTAssertTrue(confirm.waitForExistence(timeout: 5))
            capture(app, "confirm \(level)")
            let cancel = app.buttons["Cancel"]
            if cancel.exists { cancel.tap() }
            else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.90)).tap() }
            XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
            XCTAssertTrue(access.label.contains("Computer default"))
        }
    }
}
