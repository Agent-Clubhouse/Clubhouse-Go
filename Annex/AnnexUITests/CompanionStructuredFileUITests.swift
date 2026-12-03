import XCTest

@MainActor final class CompanionStructuredFileUITests: ReliableUITestCase {
    private func launchFiles() -> XCUIApplication {
        let app = launchApp(["--companion-preview", "--companion-preview-content-acceptance", "--companion-preview-structured-files"], attempts: 1)
        let river = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-river").firstMatch
        XCTAssertTrue(river.waitForExistence(timeout: 15))
        XCTAssertTrue(scrollTo(river, in: app))
        waitAndTap(river, until: app.descendants(matching: .any).matching(identifier: "companion-composer").firstMatch)
        return app
    }
    private func open(_ name: String, app: XCUIApplication) {
        let chip = app.buttons.matching(identifier: "companion-content-link").matching(NSPredicate(format: "label == %@", name)).firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 10)); XCTAssertTrue(scrollTo(chip, in: app))
        waitAndTap(chip, until: app.navigationBars[name])
    }
    private func capture(_ app: XCUIApplication, name: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name; screenshot.lifetime = .keepAlways; add(screenshot)
    }
    /// Main product baseline with only the candidate synthetic fixture and this capture test overlaid.
    func testSampleFilesBeforeAndAfter() {
        let app = launchFiles()
        for name in ["sample.swift", "sample.json", "sample.csv"] {
            open(name, app: app)
            let ready = app.textViews["companion-markdown-file-source"]
            XCTAssertTrue(ready.waitForExistence(timeout: 10))
            capture(app, name: "Sample desktop file \(name)")
            app.buttons["companion-preview-done"].tap()
        }
    }
}
