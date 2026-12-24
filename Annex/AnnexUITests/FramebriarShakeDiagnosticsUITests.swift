import XCTest

/// Covers the shake states the original fixture did not: an unenrolled user and the
/// Companion layout (split view, searchable sidebar, focused composer). `fixture-responder`
/// reports which responder UIKit would hand a real shake to.
final class FramebriarShakeDiagnosticsUITests: ReliableUITestCase {
    @MainActor private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = launchApp(["--framebriar-shake-ui-testing"] + arguments)
        XCTAssertTrue(app.buttons["fixture-shake"].waitForExistence(timeout: 10))
        return app
    }

    /// The SDK window receiver routes unenrolled motion through Go's common presenter.
    @MainActor func testUnenrolledShakeExplainsEnrollmentInsteadOfDoingNothing() throws {
        let app = launch(["--framebriar-shake-unenrolled"])
        let shake = app.buttons["fixture-shake"]
        let prompt = app.alerts["Feedback enrollment required"]
        shake.tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 5), "Shake while unenrolled must not be silently dropped")
        XCTAssertFalse(app.navigationBars["Send feedback"].exists, "Unenrolled users cannot open the composer")
        prompt.buttons["Set up feedback"].tap()
        XCTAssertTrue(app.navigationBars["Feedback enrollment"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.secureTextFields["Invitation"].exists)
        app.buttons["Done"].tap()
        XCTAssertTrue(shake.waitForExistence(timeout: 5))

        // The window receiver remains eligible after the enrollment sheet closes.
        waitOutShakeDebounce()
        shake.tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        prompt.buttons["Not now"].tap()
        XCTAssertTrue(prompt.waitForNonExistence(timeout: 5))

        // Settings states the requirement next to the toggle.
        waitAndTap(app.buttons["Settings"], until: app.navigationBars["Fixture settings"], timeout: 5)
        XCTAssertTrue(scrollTo(app.staticTexts["shake-enrollment-required"], in: app, maxSwipes: 5))
        app.buttons["Close"].tap()
        XCTAssertTrue(shake.waitForExistence(timeout: 5))

        // Turning shake off from the prompt is honored.
        waitOutShakeDebounce()
        shake.tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        prompt.buttons["Turn off shake"].tap()
        XCTAssertTrue(shake.waitForExistence(timeout: 5))
        waitOutShakeDebounce() // Otherwise this shake is ignored even if the switch does nothing.
        shake.tap()
        XCTAssertFalse(prompt.waitForExistence(timeout: 2))
        let toggle = app.switches["Shake to open feedback"]
        waitAndTap(app.buttons["Settings"], until: app.navigationBars["Fixture settings"], timeout: 5)
        XCTAssertTrue(scrollTo(toggle, in: app, maxSwipes: 4))
        XCTAssertEqual(toggle.value as? String, "0")
        app.buttons["Close"].tap()
        XCTAssertTrue(app.staticTexts["fixture-counters"].label.contains("Queued: 0 · Network: 0"))
    }

    /// Enrolled shake keeps working across the Companion split view, navigation and keyboard;
    /// it is intentionally suppressed only while the composer holds first responder.
    @MainActor func testCompanionLayoutShakeAcrossNavigationAndComposerFocus() throws {
        let app = launch(["--framebriar-shake-companion-layout"])
        let composer = app.navigationBars["Send feedback"]
        waitOutShakeDebounce()
        app.buttons["fixture-shake"].tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()

        let shake = app.buttons["Simulate shake in conversation"]
        let responder = app.staticTexts["fixture-detail-responder"]
        waitAndTap(app.buttons["Fixture conversation"], until: shake, timeout: 5)
        waitOutShakeDebounce()
        shake.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5), "Shake after pushing a conversation; responder: \(responder.label)")
        XCTAssertTrue(app.descendants(matching: .any)["framebriar-attachment"].waitForExistence(timeout: 5), "The conversation screen is pre-attached for review")
        app.buttons["Cancel"].tap()

        waitOutShakeDebounce()
        app.textFields["Fixture composer"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        shake.tap()
        XCTAssertEqual(responder.label, "Responder: UITextField")
        XCTAssertFalse(composer.waitForExistence(timeout: 2), "Active text input is not displaced by design")

        app.buttons["Dismiss keyboard"].tap()
        waitOutShakeDebounce()
        shake.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5), "Shake after dismissing the keyboard; responder: \(responder.label)")
        app.buttons["Cancel"].tap()

        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["fixture-shake"].waitForExistence(timeout: 5))
        waitOutShakeDebounce()
        app.buttons["fixture-shake"].tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertFalse(app.alerts["Feedback enrollment required"].exists, "Enrolled users never see the enrollment prompt")
    }
}
