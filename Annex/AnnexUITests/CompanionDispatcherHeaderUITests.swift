import XCTest

/// #805 A: the real sample-desktop header navigates without sending or replacing either chat's draft.
@MainActor final class CompanionDispatcherHeaderUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func openAgent(_ flags: [String]) -> XCUIApplication {
        let app = launchApp(["--companion-preview", "--companion-preview-start-home"] + flags, attempts: 1)
        let river = element(app, "agent-preview-studio-river")
        XCTAssertTrue(scrollUntilExists(river, in: app) && scrollTo(river, in: app))
        waitAndTap(river, until: element(app, "companion-composer"))
        return app
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name; shot.lifetime = .keepAlways; add(shot)
    }

    private func requireHeaderButton(_ app: XCUIApplication) -> XCUIElement {
        let button = app.buttons["companion-chat-dispatcher"]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        XCTAssertTrue(button.isHittable && button.isEnabled)
        XCTAssertEqual(button.label, "Dispatcher")
        assertMinimumTarget(button, "Dispatcher header button")
        XCTAssertEqual(button.frame.width, button.frame.height, accuracy: 1, "The icon has a square target, not a text pill")
        let identity = app.buttons["companion-chat-header"]
        XCTAssertLessThanOrEqual(button.frame.maxX, identity.frame.minX + 1, "The button must not cover the principal")
        XCTAssertTrue(app.buttons["conversation-actions-menu"].isHittable)
        return button
    }

    func testHeaderDispatcherOpensInOneTapAndKeepsTheAgentDraft() {
        let app = openAgent(["--companion-preview-dispatcher"])
        let composer = element(app, "companion-composer")
        focus(composer, in: app)
        let draft = "Keep this agent draft 123"
        composer.typeText(draft)
        XCTAssertTrue(waitFor(composer, NSPredicate(format: "value == %@", draft), timeout: 5))
        let button = requireHeaderButton(app)
        capture(app, "Agent header before opening Dispatcher")
        waitAndTap(button, until: app.buttons["dispatcher-desktop-preview-studio"])
        XCTAssertTrue(composer.isHittable, "The Dispatcher composer is reachable after one tap")
        XCTAssertNotEqual(composer.value as? String, draft, "The agent draft must not become a Dispatcher draft")
        XCTAssertFalse(app.buttons["companion-chat-dispatcher"].exists, "The Dispatcher does not link to itself")
        capture(app, "Dispatcher after the header action")
        waitAndTap(app.tabBars.buttons["Home"], until: app.buttons["companion-chat-dispatcher"])
        XCTAssertTrue(waitFor(composer, NSPredicate(format: "value == %@", draft), timeout: 5))
        XCTAssertFalse(app.staticTexts[draft].exists, "Navigation must not send the retained draft")
    }

    func testHeaderDispatcherKeepsItsTargetAtAccessibilityXXXL() {
        let app = openAgent(["--companion-preview-dispatcher", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        let button = requireHeaderButton(app)
        capture(app, "Agent header Dispatcher target at AX XXXL")
        waitAndTap(button, until: app.buttons["dispatcher-desktop-preview-studio"])
        XCTAssertTrue(element(app, "companion-composer").isHittable)
    }

    func testHeaderHasNoDispatcherActionWithoutADesktopDispatcher() {
        let app = openAgent([])
        XCTAssertFalse(app.buttons["companion-chat-dispatcher"].exists)
        XCTAssertTrue(app.buttons["companion-chat-header"].isHittable)
        XCTAssertTrue(app.buttons["conversation-actions-menu"].isHittable)
        capture(app, "Agent header without a Dispatcher")
    }
}
