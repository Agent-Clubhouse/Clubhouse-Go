import XCTest

@MainActor final class CompanionDispatcherForgetUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }
    private func screenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    private func settings(withConfirmation: Bool) -> XCUIApplication {
        var arguments = ["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-home"]
        arguments.append(withConfirmation ? "--companion-preview-dispatcher-settings" : "--companion-preview-app-update")
        let app = launchApp(arguments, attempts: 1)
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 10))
        app.buttons["Settings"].tap()
        let toggle = app.switches.matching(NSPredicate(format: "identifier BEGINSWITH %@", "dispatcher-enabled-")).firstMatch
        XCTAssertTrue(scrollUntilExists(toggle, in: app) && scrollTo(toggle, in: app))
        XCTAssertEqual(toggle.value as? String, "1")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        XCTAssertTrue(waitFor(toggle, NSPredicate(format: "value == %@", "0"), timeout: 10))
        return app
    }
    func testOffDispatcherForgetRequiresNativeConfirmationAndKeepsWhatTheDialogSays() {
        let app = settings(withConfirmation: true)
        let forget = app.buttons["dispatcher-forget-everything"]
        XCTAssertTrue(scrollUntilExists(forget, in: app) && scrollTo(forget, in: app))
        XCTAssertGreaterThanOrEqual(forget.frame.height, 44)
        XCTAssertFalse(app.buttons["dispatcher-clear-chat"].exists, "Off offers only Forget")
        let alert = app.alerts["Forget everything?"]
        waitAndTap(forget, until: alert)
        let message = alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "forgets its notes on your agents and your work")).firstMatch
        XCTAssertTrue(message.exists)
        XCTAssertTrue(message.label.contains("timeline") && message.label.contains("news waiting for the next check-in"))
        XCTAssertTrue(message.label.contains("can’t be undone") && message.label.contains("Your agents, connections, Actions and its chat stay."))
        screenshot(app, "Off Dispatcher human confirmation")
        waitAndTap(alert.buttons["Cancel"], untilGone: alert)
        XCTAssertFalse(app.staticTexts["dispatcher-reset-notice"].exists, "Cancel performs no reset")
        waitAndTap(forget, until: alert)
        waitAndTap(alert.buttons["Forget everything"], untilGone: alert)
        let notice = app.staticTexts["dispatcher-reset-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10))
        XCTAssertTrue(notice.label.contains("Its memory was cleared."))
        XCTAssertTrue(app.staticTexts["dispatcher-off-status"].exists, "Forgetting doesn't turn it on")
    }
    func testForgetIsAbsentWithoutTheDeclaredSettingsConfirmation() {
        let app = settings(withConfirmation: false)
        let nextSection = element(app, "settings-idle-projects")
        XCTAssertTrue(scrollUntilExists(nextSection, in: app) && scrollTo(nextSection, in: app), "Materialize the Agents rows before checking absence")
        XCTAssertFalse(app.buttons["dispatcher-forget-everything"].exists)
        XCTAssertFalse(app.alerts["Forget everything?"].exists)
    }
}
