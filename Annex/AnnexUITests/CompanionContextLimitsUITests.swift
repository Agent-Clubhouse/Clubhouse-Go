import XCTest

/// Synthetic preview inputs exercise the production sheet, quota renderer and settings navigation.
@MainActor final class CompanionContextLimitsUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }
    private func open(_ flags: [String] = [], unknown: Bool = false) -> XCUIApplication {
        let app = launchApp(["--companion-preview", "--companion-preview-header-fixture", "--companion-context-sheet-fixture"] + flags, attempts: 1)
        let context = app.buttons[unknown ? "companion-context-settings" : "companion-context-usage"]
        XCTAssertTrue(context.waitForExistence(timeout: 10))
        XCTAssertTrue(context.isHittable)
        waitAndTap(context, until: app.navigationBars["Context and limits"], attempts: 1)
        let close = app.buttons["companion-context-close"]
        XCTAssertTrue(close.waitForExistence(timeout: 3))
        XCTAssertTrue(waitFor(close, NSPredicate { _, _ in close.isHittable }, timeout: 3),
                      "The sheet presentation must expose its native Close")
        XCTAssertEqual(close.label, "Close")
        return app
    }
    private func dismiss(_ app: XCUIApplication, unknown: Bool = false) {
        let close = app.buttons["companion-context-close"]
        XCTAssertTrue(close.exists && close.isHittable)
        XCTAssertEqual(close.label, "Close")
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5), "Close dismisses the sheet")
        XCTAssertTrue(app.buttons[unknown ? "companion-context-settings" : "companion-context-usage"].waitForExistence(timeout: 5))
    }
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Context and limits — \(name)"; attachment.lifetime = .keepAlways; add(attachment)
    }
    private func reveal(_ id: String, in app: XCUIApplication) -> XCUIElement {
        let row = element(app, id)
        XCTAssertTrue(scrollUntilExists(row, in: app, maxSwipes: 5, wait: 1) && scrollTo(row, in: app))
        return row
    }

    func testContextAndOwnProviderWindowsAcrossAppearances() {
        let appearances: [(String, [String])] = [
            ("light", ["--companion-header-light"]), ("dark", []),
            ("latte", ["--companion-header-latte", "--companion-header-light"]),
            ("mocha", ["--companion-header-mocha"]),
            ("AX3", ["--companion-header-light", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        ]
        for (name, flags) in appearances {
            let app = open(flags)
            XCTAssertEqual(element(app, "companion-context-token-count").label, "84k of 200k tokens")
            XCTAssertTrue(element(app, "companion-context-reading-note").label.hasPrefix("Reported "))
            capture(app, "\(name) medium summary")
            let plan = reveal("plan-limits-preview-studio-claude-code", in: app)
            let weeklyBar = plan.descendants(matching: .any).matching(identifier: "quota-bar-weekly").firstMatch
            let fiveHourBar = plan.descendants(matching: .any).matching(identifier: "quota-bar-fiveHour").firstMatch
            XCTAssertTrue(weeklyBar.exists && weeklyBar.label.contains("Weekly"), weeklyBar.debugDescription)
            XCTAssertTrue((weeklyBar.value as? String)?.hasSuffix("% remaining") == true, String(describing: weeklyBar.value))
            XCTAssertTrue(fiveHourBar.exists && fiveHourBar.label.contains("5-hour"), fiveHourBar.debugDescription)
            XCTAssertTrue((fiveHourBar.value as? String)?.hasSuffix("% remaining") == true, String(describing: fiveHourBar.value))
            XCTAssertFalse(element(app, "plan-limits-preview-studio-codex-cli").exists)
            XCTAssertFalse(element(app, "plan-limits-preview-studio-copilot-cli").exists)
            XCTAssertFalse(element(app, "plan-limits-preview-work-claude-code").exists)
            capture(app, "\(name) own provider windows")
            let footer = reveal("companion-context-plan-limits-footer", in: app)
            XCTAssertEqual(footer.label, "Every computer and provider: Settings › Plan limits.")
            dismiss(app)
            app.terminate()
        }
    }

    func testUnknownContextAndUndatedReadingsRemainExplicit() {
        let app = open(["--companion-context-unknown"], unknown: true)
        XCTAssertTrue(app.staticTexts["Context usage unknown"].exists)
        XCTAssertEqual(element(app, "companion-context-reading-note").label, "Report time unknown")
        XCTAssertFalse(element(app, "companion-context-token-count").exists)
        _ = reveal("plan-limits-preview-studio-claude-code", in: app)
        capture(app, "unknown context with available own plan")
        dismiss(app, unknown: true)
        app.terminate()
        let undated = open(["--companion-context-undated"])
        XCTAssertEqual(element(undated, "companion-context-token-count").label, "84k of 200k tokens")
        XCTAssertEqual(element(undated, "companion-context-reading-note").label, "Report time unknown")
        capture(undated, "known counts without report time")
        dismiss(undated)
    }

    func testOfflineDesktopAndUnknownQuotaKeepTheirExistingStates() {
        let app = open(["--companion-header-offline"])
        XCTAssertTrue(element(app, "companion-context-offline-note").exists)
        let unavailable = reveal("plan-limits-unavailable-preview-studio", in: app)
        XCTAssertEqual(unavailable.label, "Studio Mac is offline")
        XCTAssertFalse(element(app, "plan-limits-preview-studio-claude-code").exists)
        capture(app, "offline desktop")
        dismiss(app)
        app.terminate()
        let unknown = open(["--companion-context-quota-unknown"])
        let plan = reveal("plan-limits-preview-studio-copilot-cli", in: unknown)
        XCTAssertTrue(plan.staticTexts["unknown"].exists || plan.label.lowercased().contains("unknown"), plan.debugDescription)
        XCTAssertFalse(element(unknown, "plan-limits-preview-studio-claude-code").exists)
        capture(unknown, "own provider unknown quota")
        dismiss(unknown)
    }

    func testContextSettingsRetainsTheExistingEditor() {
        let app = open()
        let settings = reveal("companion-context-settings-row", in: app)
        XCTAssertTrue(settings.isHittable)
        assertMinimumTarget(settings, "Context settings", width: 0)
        waitAndTap(settings, until: app.buttons["agent-settings-context-window"], attempts: 1)
        XCTAssertTrue(element(app, "companion-context-report").exists)
        XCTAssertTrue(app.buttons["agent-settings-context-window"].isHittable)
        XCTAssertTrue(app.buttons["companion-context-close"].isHittable)
        dismiss(app)
    }

}
