import XCTest

@MainActor final class CompanionProviderTablesUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }
    private func capture(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = "Provider tables — \(name)"; image.lifetime = .keepAlways; add(image)
    }
    func testPlanLimitsShowsFlagsBudgetAndReadOnlyScheduledPreferences() {
        let app = launchApp(["--companion-preview", "--companion-preview-light", "--companion-preview-auto-quota", "--companion-preview-provider-tables"])
        let link = element(app, "settings-plan-limits")
        waitAndTap(app.buttons["Settings"], until: link)
        let claude = element(app, "plan-limits-preview-studio-claude-code")
        waitAndTap(link, until: claude)
        XCTAssertTrue(claude.label.contains("Enabled: Yes") && claude.label.contains("Available: Yes"), claude.label)
        capture(app, "provider flags")
        let budget = element(app, "helper-auto-budget")
        XCTAssertTrue(scrollTo(budget, in: app, maxSwipes: 8))
        XCTAssertTrue(app.staticTexts["20% retained"].exists)
        capture(app, "Auto budget")
        let rule = element(app, "helper-auto-rule-preview-active")
        XCTAssertTrue(scrollTo(rule, in: app, maxSwipes: 8))
        XCTAssertTrue(rule.staticTexts["Active"].exists || rule.label.contains("Active"))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "America/Los_Angeles")).firstMatch.exists)
        XCTAssertFalse(app.buttons["Edit Auto budget"].exists)
        capture(app, "scheduled preferences in rule zone")
    }
    func testHelperBudgetEditorRequiresAnExplicitChange() {
        let app = launchApp(["--companion-preview", "--companion-preview-light", "--companion-preview-auto-quota", "--companion-preview-provider-tables"])
        let link = element(app, "helper-presets-preview-studio")
        waitAndTap(app.buttons["Settings"], until: link)
        waitAndTap(link, until: element(app, "helper-auto-effective"))
        let edit = element(app, "helper-budget-edit")
        XCTAssertTrue(scrollTo(edit, in: app, maxSwipes: 10)); edit.tap()
        XCTAssertTrue(app.buttons["helper-budget-save"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["helper-budget-save"].isEnabled)
        XCTAssertEqual(app.textFields["helper-budget-reserve-claude-code"].value as? String, "20")
        capture(app, "explicit budget editor")
    }
}
