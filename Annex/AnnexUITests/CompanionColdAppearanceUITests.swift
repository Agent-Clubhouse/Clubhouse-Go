import XCTest

@MainActor final class CompanionColdAppearanceUITests: ReliableUITestCase {
    func testCachedLightThemeAndIconAppearBeforeDesktopAndRefresh() { check(theme: "latte") }
    func testCachedDarkThemeAndIconAppearBeforeDesktopAndRefresh() { check(theme: "mocha") }
    private func check(theme: String) {
        let app = launchApp(["--companion-cold-appearance-fixture", "--companion-preview-theme-\(theme)"], attempts: 1)
        let pending = app.descendants(matching: .any).matching(identifier: "dispatcher-cached-loading").firstMatch
        XCTAssertTrue(pending.waitForExistence(timeout: 15))
        let state = app.staticTexts["cold-appearance-state"]
        XCTAssertTrue(state.waitForExistence(timeout: 5))
        XCTAssertEqual(state.label, "cached;theme=sample-cached;icon=true")
        XCTAssertFalse(app.staticTexts["Fresh sample conversation."].exists)
        capture(app, "Cold \(theme): persisted chrome, no desktop report")
        app.buttons["cold-appearance-connect"].tap()
        XCTAssertTrue(app.staticTexts["Fresh sample conversation."].waitForExistence(timeout: 15))
        XCTAssertEqual(state.label, "live;theme=sample-fresh;icon=true")
        XCTAssertFalse(pending.exists)
        capture(app, "Connected \(theme): fresh desktop chrome and conversation")
    }
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}
