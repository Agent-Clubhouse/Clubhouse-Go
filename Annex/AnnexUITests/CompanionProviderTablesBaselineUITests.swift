import XCTest

@MainActor final class CompanionProviderTablesBaselineUITests: ReliableUITestCase {
    func testCapturePlanLimitsBeforeProviderTables() {
        let app = launchApp(["--companion-preview", "--companion-preview-light", "--companion-preview-auto-quota"])
        let link = app.descendants(matching: .any).matching(identifier: "settings-plan-limits").firstMatch
        waitAndTap(app.buttons["Settings"], until: link)
        let claude = app.descendants(matching: .any).matching(identifier: "plan-limits-preview-studio-claude-code").firstMatch
        waitAndTap(link, until: claude)
        XCTAssertTrue(claude.exists)
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "Provider tables — before"; capture.lifetime = .keepAlways; add(capture)
    }
}
