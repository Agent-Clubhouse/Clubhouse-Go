import XCTest

@MainActor final class CompanionAntigravityUITests: ReliableUITestCase {
    private func open(_ app: XCUIApplication) {
        let river = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-river").firstMatch
        XCTAssertTrue(river.waitForExistence(timeout: 15))
        XCTAssertTrue(scrollTo(river, in: app))
        river.tap()
    }
    func testACPChatKeepsTheConversationAndExplainsNativeHistory() {
        let app = launchApp(["--companion-preview", "--companion-preview-antigravity"], attempts: 1)
        open(app)
        XCTAssertTrue(app.scrollViews["companion-transcript"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "companion-composer").firstMatch.exists)
        app.navigationBars.buttons["Conversation actions"].tap()
        app.buttons["Conversation archive"].tap()
        XCTAssertTrue(app.staticTexts["native-history-unavailable"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["No saved sessions"].exists)
        let record = app.staticTexts["Saved Clubhouse chat record"]
        XCTAssertTrue(record.waitForExistence(timeout: 10))
        record.tap()
        XCTAssertTrue(app.staticTexts["Saved sample Antigravity chat."].waitForExistence(timeout: 10))
        capture(app, "ACP recorded chat remains separate from unavailable native history")
    }
    func testCLIShowsReadOnlyDesktopBuffer() {
        let app = launchApp(["--companion-preview", "--companion-preview-antigravity", "--companion-preview-antigravity-terminal"], attempts: 1)
        open(app)
        let output = app.staticTexts["agent-buffer-output"]
        XCTAssertTrue(output.waitForExistence(timeout: 10))
        XCTAssertTrue(output.label.contains("Sample Antigravity CLI output"))
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "terminal-key-interrupt").firstMatch.exists)
        XCTAssertTrue(app.buttons["agent-buffer-refresh"].exists)
        capture(app, "Antigravity CLI uses the read-only desktop buffer")
    }
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}
