import XCTest

@MainActor final class CompanionFileStatUITests: ReliableUITestCase {
    func testPendingTextBecomesOnlyTheConfirmedSampleFileChip() {
        let app = launchApp(["--companion-preview", "--companion-preview-content-acceptance", "--companion-preview-file-stat"], attempts: 1)
        let agent = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-river").firstMatch
        XCTAssertTrue(agent.waitForExistence(timeout: 15))
        XCTAssertTrue(scrollTo(agent, in: app))
        waitAndTap(agent, until: app.descendants(matching: .any).matching(identifier: "companion-composer").firstMatch)
        let text = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Sample files:")).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 10), "Pending stat must preserve the message text")
        let release = app.buttons["fixture-release-file-stat"]
        XCTAssertTrue(release.waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "companion-content-link").count, 0)
        capture(app, "Before stat: sample paths remain text")
        release.tap()
        let chip = app.buttons.matching(identifier: "companion-content-link").matching(NSPredicate(format: "label == %@", "sample.md")).firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "companion-content-link").count, 1)
        XCTAssertFalse(app.buttons["missing.md"].exists)
        XCTAssertFalse(app.buttons["v0.43.0-beta.10"].exists)
        capture(app, "After stat: only the existing sample file is a chip")
    }
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}
