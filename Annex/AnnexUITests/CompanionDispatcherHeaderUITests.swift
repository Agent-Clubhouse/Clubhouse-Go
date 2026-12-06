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
        composer.tap()
        requireVisibleKeyboard(app, for: composer)
        let draft = "Keep this agent draft 123"
        composer.typeText(draft)
        XCTAssertTrue(waitFor(composer, NSPredicate(format: "value == %@", draft), timeout: 5))
        let button = requireHeaderButton(app)
        capture(app, "Agent header before opening Dispatcher")
        waitAndTap(button, until: app.buttons["companion-dispatcher-close"])
        XCTAssertTrue(app.navigationBars["Dispatcher"].waitForExistence(timeout: 5))
        XCTAssertTrue(composer.isHittable, "The Dispatcher composer is reachable after one tap")
        XCTAssertNotEqual(composer.value as? String, draft, "The agent draft must not become a Dispatcher draft")
        XCTAssertFalse(app.buttons["companion-chat-dispatcher"].exists, "The Dispatcher does not link to itself")
        capture(app, "Dispatcher after the header action")
        waitAndTap(app.buttons["companion-dispatcher-close"], until: app.buttons["companion-chat-dispatcher"])
        XCTAssertTrue(waitFor(composer, NSPredicate(format: "value == %@", draft), timeout: 5))
        XCTAssertFalse(app.staticTexts[draft].exists, "Navigation must not send the retained draft")
    }

    func testHeaderDispatcherKeepsItsTargetAtAccessibilityXXXL() {
        let app = openAgent(["--companion-preview-dispatcher", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        let button = requireHeaderButton(app)
        capture(app, "Agent header Dispatcher target at AX XXXL")
        waitAndTap(button, until: app.buttons["companion-dispatcher-close"])
        XCTAssertTrue(element(app, "companion-composer").isHittable)
    }

    func testHeaderUsesTheAgentsDesktopInsteadOfThePreviouslySelectedDispatcher() {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-multiple-dispatchers", "--companion-preview-named-dispatchers", "--companion-preview-start-dispatch"], attempts: 1)
        let studio = app.buttons["dispatcher-desktop-preview-studio"]
        XCTAssertTrue(studio.waitForExistence(timeout: 10))
        studio.tap()
        XCTAssertTrue(studio.wait(for: \.isSelected, toEqual: true, timeout: 5))
        selectCompanionRootTab("Home", in: app)
        let laptopAgent = element(app, "agent-preview-laptop-river")
        XCTAssertTrue(scrollUntilExists(laptopAgent, in: app) && scrollTo(laptopAgent, in: app))
        waitAndTap(laptopAgent, until: app.buttons["companion-chat-dispatcher"])
        waitAndTap(requireHeaderButton(app), until: app.buttons["companion-dispatcher-close"])
        let laptop = app.buttons["dispatcher-desktop-preview-laptop"]
        XCTAssertTrue(laptop.waitForExistence(timeout: 5))
        XCTAssertTrue(laptop.wait(for: \.isSelected, toEqual: true, timeout: 5))
        XCTAssertTrue(app.navigationBars["Echo"].exists)
        capture(app, "Laptop agent opens Laptop Dispatcher")
    }

    private func pushedAgentReturnsToDispatcher(_ extra: [String], context: String) {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-dispatch"] + extra, attempts: 1)
        XCTAssertTrue(app.buttons["companion-dispatcher-close"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.navigationBars["Dispatcher"].waitForExistence(timeout: 5))
        // The real cross-agent needs-you banner pushes its chat on the Dispatcher's navigation stack.
        waitAndTap(app.buttons["View River"], until: app.buttons["companion-chat-dispatcher"])
        XCTAssertTrue(app.buttons["companion-chat-header"].label.contains(context))
        waitAndTap(requireHeaderButton(app), until: app.navigationBars["Dispatcher"])
        XCTAssertFalse(app.buttons["companion-chat-dispatcher"].exists, "The stale pushed chat must be removed")
        XCTAssertTrue(app.buttons["companion-dispatcher-close"].isHittable)
        XCTAssertTrue(element(app, "companion-composer").isHittable)
        capture(app, "Header returns from pushed " + context + " chat")
    }

    func testHeaderClearsAPushedAgentOnTheDispatcherStack() {
        pushedAgentReturnsToDispatcher([], context: "Clubhouse")
    }

    func testHeaderFallbackClearsAPushedAgentWhoseDesktopHasNoDispatcher() {
        pushedAgentReturnsToDispatcher(["--companion-preview-laptop-needs-you"], context: "Field notes")
    }

    func testHeaderHasNoDispatcherActionWithoutADesktopDispatcher() {
        let app = openAgent([])
        XCTAssertFalse(app.buttons["companion-chat-dispatcher"].exists)
        XCTAssertTrue(app.buttons["companion-chat-header"].isHittable)
        XCTAssertTrue(app.buttons["conversation-actions-menu"].isHittable)
        capture(app, "Agent header without a Dispatcher")
    }
}
