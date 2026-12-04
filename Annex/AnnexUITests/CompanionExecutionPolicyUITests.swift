import XCTest

@MainActor final class CompanionExecutionPolicyUITests: ReliableUITestCase {
    private func open(_ flags: [String] = [], offered: Bool = true) -> XCUIApplication {
        let arguments = ["--companion-preview", "--companion-preview-light", "--companion-preview-policy-cancel-proof"] + (offered ? ["--companion-preview-execution-policy"] : []) + flags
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
    private func assertApplyCount(_ count: Int, in app: XCUIApplication) {
        let value = app.staticTexts["Policy apply count: \(count)"]
        XCTAssertTrue(scrollTo(value, in: app, up: false, maxSwipes: 8), app.debugDescription)
        XCTAssertTrue(value.exists, app.debugDescription)
    }
    private func recordCancellation(_ app: XCUIApplication, method: String, dismissed: Bool, policy: String) {
        let count = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Policy apply count:")).firstMatch
        let evidence = XCTAttachment(string: "\(method): dialog dismissed=\(dismissed); \(count.exists ? count.label : "apply counter not visible"); policy=\(policy).")
        evidence.name = "Policy cancellation actual outcome"; evidence.lifetime = .keepAlways; add(evidence)
    }
    func testHardwareEscapeDismissesWithoutApplyingOrChangingPolicy() {
        let app = open()
        let sandbox = app.buttons["agent-settings-sandbox"]
        let original = sandbox.label
        assertApplyCount(0, in: app)
        sandbox.tap(); app.buttons["Full filesystem access"].tap()
        let apply = app.buttons["Apply policy"]
        XCTAssertTrue(apply.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        let dismissed = apply.waitForNonExistence(timeout: 5)
        recordCancellation(app, method: "Hardware Escape", dismissed: dismissed, policy: sandbox.exists ? sandbox.label : "not currently exposed")
        // Strict expected failure: a fixed popover must report unexpected success.
        let expected = XCTExpectedFailure.Options()
        expected.isStrict = true
        do {
            let previous = continueAfterFailure
            continueAfterFailure = true
            defer { continueAfterFailure = previous }
            XCTExpectFailure("Native iOS policy popover ignores hardware Escape; https://github.com/Agent-Clubhouse/Clubhouse-Go/issues/789", options: expected) {
                XCTAssertTrue(dismissed)
            }
        }
        // Clean up through the offered cancellation path; these safety checks stay required.
        if !dismissed { cancelPolicyConfirmation(app) }
        XCTAssertEqual(sandbox.label, original)
        assertApplyCount(0, in: app)
        capture(app, "Execution policy — hardware Escape gap retains policy")
    }
    func testOfferedCancelPathDismissesWithoutApplyingOrChangingPolicy() {
        let app = open()
        let sandbox = app.buttons["agent-settings-sandbox"]
        let original = sandbox.label
        assertApplyCount(0, in: app)
        sandbox.tap(); app.buttons["Full filesystem access"].tap()
        let apply = app.buttons["Apply policy"]
        XCTAssertTrue(apply.waitForExistence(timeout: 5))
        let cancel = app.buttons["Cancel"]
        let method: String
        if cancel.exists {
            cancel.tap(); method = "Visible Cancel button"
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.90)).tap(); method = "Outside popover tap"
        }
        let dismissed = apply.waitForNonExistence(timeout: 5)
        recordCancellation(app, method: method, dismissed: dismissed, policy: sandbox.exists ? sandbox.label : "not currently exposed")
        XCTAssertTrue(dismissed)
        XCTAssertEqual(sandbox.label, original)
        assertApplyCount(0, in: app)
        capture(app, "Execution policy — offered cancellation applies nothing")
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
        assertApplyCount(0, in: app)
        approval.tap(); app.buttons["Never ask"].tap()
        XCTAssertTrue(app.buttons["Apply policy"].waitForExistence(timeout: 5))
        cancelPolicyConfirmation(app)
        XCTAssertTrue(approval.label.contains("Ask when needed"))
        assertApplyCount(0, in: app)
    }
    func testStaleRefusalKeepsDesiredPolicyAndShowsTheCurrentDesktopValue() {
        let app = open(["--companion-preview-execution-policy-stale"])
        let sandbox = app.buttons["agent-settings-sandbox"]
        sandbox.tap(); app.buttons["Full filesystem access"].tap(); app.buttons["Apply policy"].tap()
        let current = app.descendants(matching: .any).matching(identifier: "agent-settings-policy-current").firstMatch
        XCTAssertTrue(scrollTo(current, in: app, maxSwipes: 5))
        XCTAssertTrue(current.label.contains("Workspace write"))
        XCTAssertTrue(sandbox.label.contains("Full filesystem access"))
        assertApplyCount(1, in: app)
        capture(app, "Execution policy — stale draft and current values")
    }
    func testChangingTheOtherAxisAfterARefusalRequiresReviewAgain() {
        let app = open(["--companion-preview-execution-policy-stale"])
        let sandbox = app.buttons["agent-settings-sandbox"]
        sandbox.tap(); app.buttons["Full filesystem access"].tap(); app.buttons["Apply policy"].tap()
        let current = app.descendants(matching: .any).matching(identifier: "agent-settings-policy-current").firstMatch
        XCTAssertTrue(scrollTo(current, in: app, maxSwipes: 5))
        XCTAssertTrue(current.label.contains("Workspace write"))
        let approval = app.buttons["agent-settings-approval-policy"]
        XCTAssertTrue(scrollTo(approval, in: app, up: true, maxSwipes: 5))
        approval.tap(); app.buttons["Ask before commands"].tap()
        XCTAssertTrue(app.buttons["Apply policy"].waitForExistence(timeout: 5), "A retained refused field cannot be silently sent with another choice")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Sandbox: Full filesystem access")).firstMatch.exists)
        cancelPolicyConfirmation(app)
        assertApplyCount(1, in: app)
        XCTAssertTrue(sandbox.label.contains("Full filesystem access"))
        capture(app, "Execution policy — refused draft needs another explicit Apply")
    }
    func testResetWarningExplainsPotentiallyBroaderDesktopDefaults() {
        let app = open()
        app.buttons["agent-settings-sandbox"].tap(); app.buttons["Default"].tap()
        XCTAssertTrue(app.buttons["Apply policy"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "broader than the current value, up to full access")).firstMatch.exists)
        capture(app, "Execution policy — reset warns about broader desktop defaults")
        cancelPolicyConfirmation(app)
        assertApplyCount(0, in: app)
    }
    func testLostReplyChecksTheOriginalRequestBeforeAnotherEdit() {
        let app = open(["--companion-preview-execution-policy-unknown"])
        app.buttons["agent-settings-sandbox"].tap(); app.buttons["Workspace write"].tap()
        capture(app, "Execution policy — after ambiguous reply")
        let check = app.buttons["Check previous policy request"]
        XCTAssertTrue(scrollTo(check, in: app, up: false, maxSwipes: 8), app.debugDescription)
        XCTAssertTrue(check.isEnabled, check.debugDescription)
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "Policy recovery accessibility hierarchy"; hierarchy.lifetime = .keepAlways; add(hierarchy)
        capture(app, "Execution policy — outcome unconfirmed")
        check.tap()
        XCTAssertTrue(check.waitForNonExistence(timeout: 10))
        let sandbox = app.buttons["agent-settings-sandbox"]
        XCTAssertTrue(scrollTo(sandbox, in: app, maxSwipes: 10))
        XCTAssertTrue(sandbox.label.contains("Workspace write"))
    }
}
