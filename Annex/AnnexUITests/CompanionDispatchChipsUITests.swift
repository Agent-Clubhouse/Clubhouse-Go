import XCTest
import UIKit

@MainActor final class CompanionDispatchChipsUITests: ReliableUITestCase {
    private func open(_ flags: [String] = []) -> XCUIApplication {
        launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-dispatch",
            "--companion-preview-multiple-dispatchers", "--companion-preview-named-dispatchers"] + flags, attempts: 1)
    }
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    private func appearance(_ flags: [String], _ name: String) {
        let app = open(flags)
        let navi = app.buttons["dispatcher-desktop-preview-studio"]
        let echo = app.buttons["dispatcher-desktop-preview-laptop"]
        XCTAssertTrue(navi.waitForExistence(timeout: 15) && echo.exists)
        XCTAssertEqual(navi.label, "Navi")
        XCTAssertEqual(echo.label, "Echo")
        XCTAssertTrue(navi.isHittable && navi.frame.height >= 44)
        XCTAssertTrue(echo.isHittable && echo.frame.height >= 44)
        XCTAssertFalse(app.buttons["dispatcher-desktop-switcher"].exists)
        // #529 reverses #444's no-gear rule: Settings stays reachable beside expanded chips.
        let settings = app.buttons["dispatcher-settings"]
        XCTAssertTrue(settings.exists)
        // The same system bar button as Home's Settings; the bar supplies its touch target.
        XCTAssertTrue(settings.isHittable, "\(settings.frame)")
        XCTAssertEqual(settings.label, "Settings")
        capture(app, "444 Dispatch chips - \(name)")
        navi.tap()
        XCTAssertTrue(app.navigationBars["Navi"].waitForExistence(timeout: 5))
        XCTAssertTrue(navi.isSelected)
    }
    /// #642: the header's photo-over-name chip hangs below the bar and must not cover the chip row, at the default
    /// size and the largest the name is allowed, in light and dark.
    private func assertPrincipalClearOfChips(_ flags: [String], _ name: String) {
        let app = open(flags)
        let navi = app.buttons["dispatcher-desktop-preview-studio"]
        let echo = app.buttons["dispatcher-desktop-preview-laptop"]
        XCTAssertTrue(navi.waitForExistence(timeout: 15) && echo.exists)
        let principal = app.buttons["companion-chat-header"]
        XCTAssertTrue(principal.waitForExistence(timeout: 5))
        for chip in [navi, echo] {
            print("PRINCIPAL_CHIP_GAP \(name) \(chip.label): \(chip.frame.minY - principal.frame.maxY)")
            // A visible gap, not just no contact: the chip hangs below the bar and the row starts under it.
            XCTAssertLessThanOrEqual(principal.frame.maxY + 8, chip.frame.minY,
                                     "\(name): principal \(principal.frame) crowds chip \(chip.label) \(chip.frame)")
            XCTAssertFalse(principal.frame.intersects(chip.frame), "\(name)")
        }
        capture(app, "642 Principal clear of chips - \(name)")
    }
    func testPrincipalChipDoesNotOverlapChipRow() {
        assertPrincipalClearOfChips(["--companion-preview-light"], "light")
        assertPrincipalClearOfChips(["--companion-preview-dark", "--companion-preview-theme-mocha"], "Mocha")
        assertPrincipalClearOfChips(["--companion-preview-light", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryExtraExtraLarge"], "XXL")
        assertPrincipalClearOfChips(["--companion-preview-light", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"], "AX XXXL")
    }
    func testLight() { appearance(["--companion-preview-light"], "light") }
    func testDark() { appearance(["--companion-preview-dark"], "dark") }
    func testLatte() { appearance(["--companion-preview-light", "--companion-preview-theme-latte"], "Catppuccin Latte") }
    func testMocha() { appearance(["--companion-preview-dark", "--companion-preview-theme-mocha"], "Catppuccin Mocha") }
    func testAccessibilityXXXL() {
        appearance(["--companion-preview-light", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"], "accessibility XXXL")
    }
    func testCachedReplyDotsAndChipsStayWhileStreamingWithReduceMotion() {
        let app = open(["--companion-preview-dispatch-reports", "--companion-preview-dispatch-reduce-motion"])
        let navi = app.buttons["dispatcher-desktop-preview-studio"]
        let echo = app.buttons["dispatcher-desktop-preview-laptop"]
        XCTAssertTrue(navi.waitForExistence(timeout: 15))
        navi.tap()
        XCTAssertTrue(app.navigationBars["Navi"].waitForExistence(timeout: 5))
        echo.tap()
        XCTAssertTrue(app.navigationBars["Echo"].waitForExistence(timeout: 5))
        XCTAssertFalse(navi.label.contains("New reply"), "Initial cached history is the baseline")
        app.buttons["dispatcher-preview-other-reply"].tap()
        XCTAssertTrue(waitFor(navi, NSPredicate(format: "label CONTAINS %@", "New reply"), timeout: 5))
        capture(app, "444 Cached new reply")
        navi.tap()
        XCTAssertTrue(app.navigationBars["Navi"].waitForExistence(timeout: 5))
        XCTAssertTrue(waitFor(navi, NSPredicate(format: "NOT (label CONTAINS %@)", "New reply"), timeout: 5))
        app.buttons["dispatcher-preview-start-reply"].tap()
        XCTAssertEqual(Set(chipStates(app)), ["chips/-"], "Streaming keeps the chip row")
        XCTAssertTrue(app.buttons["dispatcher-settings"].isHittable, "Streaming keeps the Settings gear")
        capture(app, "806 Streaming keeps chips - Reduce Motion")
        echo.tap()
        XCTAssertTrue(app.navigationBars["Echo"].waitForExistence(timeout: 5), "A chip switches while Navi streams")
    }
    func testLastDispatcherRestoresIndependentlyOfHomeSelection() {
        let args = ["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-dispatch",
            "--companion-preview-multiple-dispatchers", "--companion-preview-named-dispatchers"]
        let app = launchApp(args, attempts: 1)
        let navi = app.buttons["dispatcher-desktop-preview-studio"]
        XCTAssertTrue(navi.waitForExistence(timeout: 15)); navi.tap()
        XCTAssertTrue(app.navigationBars["Navi"].waitForExistence(timeout: 5))
        selectCompanionRootTab("Home", in: app)
        let otherAgent = app.buttons["agent-preview-laptop-river"]
        XCTAssertTrue(scrollTo(otherAgent, in: app, maxSwipes: 12))
        otherAgent.tap()
        XCTAssertTrue(app.navigationBars["River"].waitForExistence(timeout: 5))
        app.terminate()
        app.launchArguments = args + ["--companion-preview-keep-preferences", "--ui-testing-fast"]
        app.launch()
        XCTAssertTrue(app.navigationBars["Navi"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["dispatcher-desktop-preview-studio"].isSelected)
        capture(app, "444 Saved Dispatcher restored after Home selection")
        // A connected report with no Dispatchers is authoritative and clears the saved choice.
        app.terminate()
        // This existing fixture makes both computers connected, so neither has an unknown offline catalog.
        app.launchArguments = ["--companion-preview", "--companion-preview-needs-you-multiple-desktops",
            "--companion-preview-keep-preferences", "--ui-testing-fast"]
        app.launch()
        XCTAssertTrue(app.navigationBars["Clubhouse"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["companion-dispatcher-launch"].waitForNonExistence(timeout: 15))
        // Existing cold-launch mirroring may change the legacy host before that report arrives.
        // Set H after removal: cleared D gives Laptop/Echo, while stale Studio D would give Navi.
        XCTAssertTrue(scrollTo(otherAgent, in: app, maxSwipes: 12))
        otherAgent.tap()
        XCTAssertTrue(app.navigationBars["River"].waitForExistence(timeout: 5))
        app.terminate()
        app.launchArguments = args + ["--companion-preview-keep-preferences", "--ui-testing-fast"]
        app.launch()
        // A known-empty cache stays on Home; enter the newly available tab before checking its saved choice.
        let dispatch = app.buttons["companion-dispatcher-launch"]
        XCTAssertTrue(dispatch.waitForExistence(timeout: 15))
        XCTAssertTrue(dispatch.isHittable)
        dispatch.tap()
        XCTAssertTrue(app.navigationBars["Echo"].waitForExistence(timeout: 15), "A cleared choice uses the independent Home-host fallback")
        XCTAssertTrue(app.buttons["dispatcher-desktop-preview-laptop"].isSelected)
        capture(app, "444 Removed Dispatcher preference falls back safely")
    }

    // MARK: - #529 / #537

    private func chipStates(_ app: XCUIApplication, samples: Int = 10) -> [String] {
        (0..<samples).map { _ in
            defer { usleep(100_000) }
            return (app.scrollViews["dispatcher-chips"].exists ? "chips" : "-") + "/"
                + (app.buttons["dispatcher-desktop-switcher"].exists ? "stack" : "-")
        }
    }

    /// #529: reading back never changes the header. The chips stay, no bar item appears, and the transcript keeps its
    /// frame, so the reading position doesn't jump and the header doesn't flap near the latest message.
    func testScrollingBackKeepsChipsHeaderAndTranscriptStill() {
        let app = open(["--companion-preview-long-reply", "--companion-preview-dark"])
        let navi = app.buttons["dispatcher-desktop-preview-studio"]
        XCTAssertTrue(navi.waitForExistence(timeout: 15))
        navi.tap()
        XCTAssertTrue(app.navigationBars["Navi"].waitForExistence(timeout: 5))
        let chips = app.scrollViews["dispatcher-chips"]
        let transcript = app.scrollViews["companion-transcript"]
        let identity = app.buttons["companion-chat-header"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 5) && identity.exists)
        let restTranscript = transcript.frame, restIdentity = identity.frame, restChips = chips.frame
        for distance in [0.03, 0.05, 0.08] {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5 + distance)))
            XCTAssertEqual(Set(chipStates(app)), ["chips/-"], "Reading back \(distance) leaves the chips and bar alone")
            XCTAssertEqual(transcript.frame, restTranscript)
            XCTAssertEqual(identity.frame, restIdentity)
            XCTAssertEqual(chips.frame, restChips)
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)))
            XCTAssertEqual(Set(chipStates(app)), ["chips/-"], "Returning to the latest doesn't flap the header")
        }
        capture(app, "529 Reading back keeps the header")
    }

    private func openNaviWithReports(_ flags: [String] = ["--companion-preview-dark"]) -> XCUIApplication {
        let app = open(["--companion-preview-dispatch-reports"] + flags)
        let navi = app.buttons["dispatcher-desktop-preview-studio"]
        XCTAssertTrue(navi.waitForExistence(timeout: 15))
        navi.tap()
        XCTAssertTrue(app.navigationBars["Navi"].waitForExistence(timeout: 5))
        return app
    }

    /// #806: a turn never changes the header. Through a turn, a streamed reply, a permission, reconnect blips and an
    /// offline computer, the chip row and the Settings gear stay where they are, and the identity doesn't move.
    func testChipsAndSettingsStayStillThroughTurnStates() {
        let app = openNaviWithReports(["--companion-preview-light"])
        let chips = app.scrollViews["dispatcher-chips"]
        let settings = app.buttons["dispatcher-settings"]
        let identity = app.buttons["companion-chat-header"]
        XCTAssertTrue(chips.waitForExistence(timeout: 5) && settings.exists && identity.exists)
        let restChips = chips.frame, restSettings = settings.frame, restIdentity = identity.frame
        for step in ["start-turn", "start-reply", "ask-permission", "resume-turn", "reconnecting", "connecting",
                     "reconnect", "disconnect", "reconnect", "finish-reply", "finish-turn"] {
            app.buttons["dispatcher-preview-\(step)"].tap()
            XCTAssertEqual(Set(chipStates(app)), ["chips/-"], "\(step): the chip row stays")
            XCTAssertTrue(settings.isHittable, "\(step): Settings stays reachable")
            XCTAssertEqual(chips.frame, restChips, "\(step): the chips don't move")
            XCTAssertEqual(settings.frame, restSettings, "\(step): Settings doesn't move")
            // Connection steps may restate the identity's status; turn steps must leave it exactly in place.
            if !step.contains("connect") { XCTAssertEqual(identity.frame, restIdentity, "\(step): the identity doesn't move") }
            if step == "start-reply" { capture(app, "806 Working keeps chips and Settings") }
        }
    }

    /// #806: Settings opens from the same gear while the Dispatcher works.
    func testSettingsReachableWhileWorking() {
        let app = openNaviWithReports(["--companion-preview-light"])
        app.buttons["dispatcher-preview-start-turn"].tap()
        let settings = app.buttons["dispatcher-settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        XCTAssertEqual(settings.label, "Settings")
        waitAndTap(settings, until: app.navigationBars["Settings"], attempts: 1)
        waitAndTap(app.buttons["settings-close"], untilGone: app.navigationBars["Settings"], attempts: 1)
    }
}
