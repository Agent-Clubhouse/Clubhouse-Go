import XCTest

@MainActor final class CompanionExecutionPolicyUITests: ReliableUITestCase {
    private func open(_ flags: [String] = [], offered: Bool = true) -> XCUIApplication {
        let arguments = ["--companion-preview", "--companion-preview-light"] + (offered ? ["--companion-preview-execution-policy"] : []) + flags
        let app = launchApp(arguments, attempts: 1)
        let row = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-juniper").firstMatch
        let fold = app.descendants(matching: .any).matching(identifier: "fold-quiet-preview-studio-clubhouse").firstMatch
        scrollUntilExists(fold, in: app)
        expandFold(fold, revealing: row, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let settings = app.buttons["Agent settings"]
        longPressUntilMenu(row, shows: settings)
        waitAndTap(settings, until: app.descendants(matching: .any).matching(identifier: "agent-settings-summary").firstMatch, attempts: 1)
        XCTAssertTrue(scrollTo(app.buttons[offered ? "agent-settings-sandbox" : "agent-settings-model"], in: app, maxSwipes: 10))
        return app
    }
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    private func cancelPolicyConfirmation(_ app: XCUIApplication) {
        let cancel = app.buttons["Cancel"]
        if cancel.exists { cancel.tap() }
        else {
            // iOS can present confirmationDialog as a popover: outside tap is its cancel gesture.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.90)).tap()
        }
        XCTAssertTrue(app.buttons["Apply policy"].waitForNonExistence(timeout: 5))
    }
    func testMissingPolicyReadHidesBothControls() {
        let app = open(offered: false)
        XCTAssertFalse(app.buttons["agent-settings-sandbox"].exists)
        XCTAssertFalse(app.buttons["agent-settings-approval-policy"].exists)
        capture(app, "Execution policy — no offered policy read")
    }
    func testIndependentPoliciesAppearUnderAutoAndElevatedChoicesAskBeforeSending() {
        let app = open()
        let sandbox = app.buttons["agent-settings-sandbox"]
        XCTAssertTrue(sandbox.label.contains("Read only"))
        let approval = app.buttons["agent-settings-approval-policy"]
        XCTAssertTrue(approval.label.contains("Ask when needed"))
        capture(app, "Execution policy — explicit sandbox under Auto")
        sandbox.tap(); app.buttons["Full filesystem access"].tap()
        XCTAssertTrue(app.buttons["Apply policy"].waitForExistence(timeout: 5))
        capture(app, "Execution policy — filesystem confirmation")
        cancelPolicyConfirmation(app)
        XCTAssertTrue(sandbox.label.contains("Read only"))
        approval.tap(); app.buttons["Never ask"].tap()
        XCTAssertTrue(app.buttons["Apply policy"].waitForExistence(timeout: 5))
        cancelPolicyConfirmation(app)
        XCTAssertTrue(approval.label.contains("Ask when needed"))
    }
    func testStaleRefusalKeepsDesiredPolicyAndShowsTheCurrentDesktopValue() {
        let app = open(["--companion-preview-execution-policy-stale"])
        let sandbox = app.buttons["agent-settings-sandbox"]
        sandbox.tap(); app.buttons["Full filesystem access"].tap(); app.buttons["Apply policy"].tap()
        let current = app.descendants(matching: .any).matching(identifier: "agent-settings-policy-current").firstMatch
        XCTAssertTrue(scrollTo(current, in: app, maxSwipes: 5))
        XCTAssertTrue(current.label.contains("Workspace write"))
        XCTAssertTrue(sandbox.label.contains("Full filesystem access"))
        capture(app, "Execution policy — stale draft and current values")
    }
    func testLostReplyChecksTheOriginalRequestBeforeAnotherEdit() {
        let app = open(["--companion-preview-execution-policy-unknown"])
        app.buttons["agent-settings-sandbox"].tap(); app.buttons["Workspace write"].tap()
        capture(app, "Execution policy — after ambiguous reply")
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "Policy recovery accessibility hierarchy"; hierarchy.lifetime = .keepAlways; add(hierarchy)
        let check = app.buttons["Check previous policy request"]
        XCTAssertTrue(scrollTo(check, in: app, up: false, maxSwipes: 8), app.debugDescription)
        XCTAssertTrue(check.isEnabled, check.debugDescription)
        capture(app, "Execution policy — outcome unconfirmed")
        check.tap()
        XCTAssertTrue(check.waitForNonExistence(timeout: 10))
        let sandbox = app.buttons["agent-settings-sandbox"]
        XCTAssertTrue(scrollTo(sandbox, in: app, maxSwipes: 10))
        XCTAssertTrue(sandbox.label.contains("Workspace write"))
    }
}
