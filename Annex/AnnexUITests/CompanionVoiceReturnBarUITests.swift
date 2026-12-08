import XCTest

@MainActor final class CompanionVoiceReturnBarUITests: ReliableUITestCase {
    private func item(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }
    private func clear(_ app: XCUIApplication, _ control: XCUIElement, _ name: String) {
        let pill = item(app, "voice-return-pill")
        XCTAssertTrue(pill.waitForExistence(timeout: 5))
        XCTAssertFalse(pill.frame.intersects(control.frame), "Return pill must not cover \(name): pill=\(pill.frame), control=\(control.frame)")
        XCTAssertTrue(control.isHittable, "\(name) remains tappable")
        if let bar = app.tabBars.allElementsBoundByIndex.first(where: { $0.isHittable }) {
            XCTAssertFalse(pill.frame.intersects(bar.frame), "Tab bar remains unobstructed")
            XCTAssertLessThanOrEqual(pill.frame.maxY, bar.frame.minY + 0.5, "Pill stays above the tab bar")
        }
        for nav in app.navigationBars.allElementsBoundByIndex where nav.isHittable {
            XCTAssertFalse(pill.frame.intersects(nav.frame), "Pill stays out of navigation chrome")
        }
    }
    private func exercise(largeLandscape: Bool) {
        XCUIDevice.shared.orientation = largeLandscape ? .landscapeLeft : .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let flags = largeLandscape ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"] : []
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-dispatch", "--companion-preview-pinned-decisions", "--voice-mock", "--voice-mock-accepted"] + flags, attempts: 1)
        let mic = item(app, "voice-mic")
        XCTAssertTrue(mic.waitForExistence(timeout: 15)); mic.tap()
        XCTAssertTrue(waitFor(item(app, "voice-call-status"), NSPredicate(format: "label CONTAINS 'Live'"), timeout: 10))
        let session = item(app, "voice-debug-session").label
        let mute = item(app, "voice-mute").value as? String
        XCTAssertFalse(session.isEmpty)
        item(app, "voice-minimize").tap()
        let close = item(app, "companion-dispatcher-close")
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        clear(app, close, "Close Dispatcher"); close.tap()
        let home = app.tabBars.buttons["Home"]
        XCTAssertTrue(home.waitForExistence(timeout: 10)); home.tap()
        let river = item(app, "agent-preview-studio-river")
        XCTAssertTrue(scrollUntilExists(river, in: app) && scrollTo(river, in: app)); river.tap()
        let composer = item(app, "companion-composer")
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        let back = app.navigationBars.buttons.firstMatch
        clear(app, back, "Back"); back.tap()
        XCTAssertTrue(composer.waitForNonExistence(timeout: 10), "Back actually leaves the chat")
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5)); clear(app, settings, "Settings"); settings.tap()
        let dismiss = item(app, "settings-close")
        XCTAssertTrue(dismiss.waitForExistence(timeout: 10)); XCTAssertTrue(dismiss.isHittable); dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 10), "Sheet Dismiss actually works")
        let needs = app.tabBars.buttons["Needs you"]
        clear(app, needs, "Needs you tab"); needs.tap()
        XCTAssertTrue(app.navigationBars["Needs you"].waitForExistence(timeout: 10))
        let allow = app.buttons["attention-allow-agent:preview-studio:clubhouse:river"]
        XCTAssertTrue(app.staticTexts["Run xcodebuild"].waitForExistence(timeout: 10))
        XCTAssertTrue(scrollUntilExists(allow, in: app) && scrollTo(allow, in: app))
        clear(app, allow, "approval Allow"); allow.tap()
        XCTAssertTrue(app.staticTexts["Run xcodebuild"].waitForNonExistence(timeout: 10), "Allow resolves the first fake-host request")
        let deny = app.buttons["attention-deny-agent:preview-studio:clubhouse:river"]
        XCTAssertTrue(app.staticTexts["Edit Docs/Companion.md"].waitForExistence(timeout: 10))
        XCTAssertTrue(scrollTo(deny, in: app)); clear(app, deny, "approval Deny"); deny.tap()
        XCTAssertTrue(app.staticTexts["Edit Docs/Companion.md"].waitForNonExistence(timeout: 10), "Deny resolves the second request")
        expandCollapsedTabBarIfNeeded(in: app)
        app.tabBars.buttons["Home"].tap()
        XCTAssertTrue(scrollUntilExists(river, in: app) && scrollTo(river, in: app)); river.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        for receipt in ["Synthetic decision: approval-1 / allow-once", "Synthetic decision: approval-2 / reject-once-2"] {
            let received = app.staticTexts[receipt]
            XCTAssertTrue(scrollUntilExists(received, in: app), "Exact fake-host decision receipt: \(receipt)")
        }
        let returning = item(app, "voice-return")
        XCTAssertTrue(returning.waitForExistence(timeout: 5)); returning.tap()
        XCTAssertTrue(waitFor(item(app, "voice-call-status"), NSPredicate(format: "label CONTAINS 'Live'"), timeout: 10))
        XCTAssertEqual(item(app, "voice-debug-session").label, session, "Same call/session after all navigation and decisions")
        XCTAssertEqual(item(app, "voice-mute").value as? String, mute, "Navigation does not mute or end the call")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Return to same call"; shot.lifetime = .keepAlways; add(shot)
        item(app, "voice-minimize").tap()
        XCTAssertTrue(item(app, "voice-return-end").waitForExistence(timeout: 5))
        item(app, "voice-return-end").tap()
    }
    func testMinimizedCallDoesNotBlockNavigationSheetsOrNeedsYou() { exercise(largeLandscape: false) }
    func testLargeLandscapeMinimizedCallDoesNotBlockNavigation() { exercise(largeLandscape: true) }
}
