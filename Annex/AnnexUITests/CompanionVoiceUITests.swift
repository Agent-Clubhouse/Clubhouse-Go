import XCTest

/// Voice prototype (#1024) against the DEBUG fake broker and peer (`--voice-mock`): no computer, key or audio.
/// The preview Dispatcher's composer offers the mic; the scripted call talks back, then raises an approval for River.
@MainActor
final class CompanionVoiceUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-dispatch", "--voice-mock"] + extra, attempts: 1)
        XCTAssertTrue(element(app, "voice-mic").waitForExistence(timeout: 15), "The Dispatcher composer offers the mic with the setting on")
        return app
    }

    private func requireTarget(_ button: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThanOrEqual(button.frame.height, 44, file: file, line: line)
        XCTAssertGreaterThanOrEqual(button.frame.width, 44, file: file, line: line)
    }

    func testCallFlowStaysLiveThroughATapApprovalAndANetworkSwitch() {
        let app = launch()
        element(app, "voice-mic").tap()

        // One-time disclosure first; nothing has started.
        let start = element(app, "voice-disclosure-continue")
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()

        let status = element(app, "voice-call-status")
        XCTAssertTrue(waitFor(status, NSPredicate(format: "label CONTAINS 'Live'"), timeout: 10))
        XCTAssertTrue(element(app, "voice-avatar").exists)
        XCTAssertTrue(app.staticTexts["The build agent is on step 3 of 5. Tests are next."].waitForExistence(timeout: 5))
        for id in ["voice-mute", "voice-route", "voice-end"] { requireTarget(element(app, id)) }

        // Mid-call approval: a tap-only card by the avatar; the call is not paused or ended.
        let allow = element(app, "voice-approval-allow")
        XCTAssertTrue(allow.waitForExistence(timeout: 10))
        requireTarget(allow)
        XCTAssertTrue(element(app, "voice-approval-deny").exists)
        XCTAssertTrue(status.label.contains("Live"))
        allow.tap()
        XCTAssertTrue(element(app, "voice-approval-card").waitForNonExistence(timeout: 10), "The answered card goes away")
        XCTAssertTrue(status.label.contains("Live"), "Answering doesn't touch the call")
        XCTAssertTrue(element(app, "voice-end").isHittable)

        // Network switch: Reconnecting…, then live again on the same screen.
        element(app, "voice-switch-network").tap()
        XCTAssertTrue(waitFor(status, NSPredicate(format: "label CONTAINS 'Live'"), timeout: 10))

        // Mute toggles; End clears the transcript.
        element(app, "voice-mute").tap()
        XCTAssertTrue(waitFor(status, NSPredicate(format: "label CONTAINS 'Muted'"), timeout: 5))
        element(app, "voice-mute").tap()
        element(app, "voice-end").tap()
        XCTAssertTrue(waitFor(element(app, "voice-finished-message"), NSPredicate(format: "label CONTAINS 'Call ended'"), timeout: 5))
        XCTAssertFalse(app.staticTexts["The build agent is on step 3 of 5. Tests are next."].exists, "No transcript after the call")
        element(app, "voice-close").tap()
        XCTAssertTrue(element(app, "voice-mic").waitForExistence(timeout: 5))
    }

    func testHideKeepsTheCallAndTheReturnBarBringsItBack() {
        let app = launch(["--voice-mock-accepted"])
        element(app, "voice-mic").tap()
        XCTAssertTrue(waitFor(element(app, "voice-call-status"), NSPredicate(format: "label CONTAINS 'Live'"), timeout: 10))
        element(app, "voice-minimize").tap()
        let back = element(app, "voice-return")
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        requireTarget(back)
        back.tap()
        XCTAssertTrue(waitFor(element(app, "voice-call-status"), NSPredicate(format: "label CONTAINS 'Live'"), timeout: 5))
        element(app, "voice-end").tap()
    }

    func testBrokerErrorsAreReadable() {
        for (code, text) in [("voice_off", "Voice is off on your computer"), ("404", "Update Clubhouse on your computer"),
                             ("rate_limited", "Too many calls")] {
            let app = launch(["--voice-mock-accepted", "--voice-mock-error=\(code)"])
            element(app, "voice-mic").tap()
            let message = element(app, "voice-finished-message")
            XCTAssertTrue(waitFor(message, NSPredicate(format: "label CONTAINS %@", text), timeout: 10), code)
            element(app, "voice-close").tap()
            app.terminate()
        }
    }
}
