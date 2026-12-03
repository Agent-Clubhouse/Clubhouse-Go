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
    /// Also runs on the preceding product head with this sample-only fixture/test overlaid.
    func testSampleFilesBeforeAndAfter() {
        let app = launchFiles()
        for name in ["sample.swift", "sample.json", "sample.csv"] {
            open(name, app: app)
            let ready = name.hasSuffix("json") ? app.scrollViews["companion-json-tree"] : name.hasSuffix("csv") ? app.scrollViews["companion-csv-table"] : app.textViews["companion-file-source"]
            XCTAssertTrue(ready.waitForExistence(timeout: 10))
            capture(app, name: "Sample desktop file \(name)")
            app.buttons["companion-preview-done"].tap()
        }
    }
    func testCodeHasExactSourceWrapAndLineNavigation() {
        let app = launchFiles(); open("sample.swift", app: app)
        let source = app.textViews["companion-file-source"]
        XCTAssertTrue(source.waitForExistence(timeout: 10))
        XCTAssertEqual(source.value as? String, "// Sample only\r\nlet greeting = \"Café 🚀\"\r\n")
        app.segmentedControls["companion-file-mode"].buttons["Source"].tap()
        XCTAssertEqual(source.value as? String, "// Sample only\r\nlet greeting = \"Café 🚀\"\r\n")
        let wrap = app.switches["companion-source-wrap"]
        XCTAssertTrue(wrap.waitForExistence(timeout: 5))
        XCTAssertEqual(wrap.value as? String, "1")
        wrap.tap()
        XCTAssertEqual(wrap.value as? String, "0")
        let line = app.textFields["Source line number"]
        line.tap(); line.typeText("999")
        app.buttons["companion-source-go"].tap()
        XCTAssertTrue(app.staticTexts["That line is outside this received preview."].exists)
        capture(app, name: "Exact code Source with out-of-range line notice")
    }
    func testSyntaxDeadlineKeepsLargeFileReadableAsPlainSource() {
        let app = launchFiles(); open("budget.swift", app: app)
        let source = app.textViews["companion-file-source"]
        XCTAssertTrue(source.waitForExistence(timeout: 10))
        let text = source.value as? String
        XCTAssertEqual(text?.utf8.count, 512 * 1024)
        XCTAssertTrue(text?.hasPrefix("/* /* /* ") == true)
        XCTAssertFalse(app.buttons["Show Source"].exists, "A highlighting timeout must not become a preview error")
        XCTAssertTrue(app.buttons["companion-source-copy"].exists)
        capture(app, name: "Budget-limited code remains readable as plain text")
    }
    func testJSONTreeCollapsesAndPrettyViewKeepsExactSourceSeparate() {
        let app = launchFiles(); open("sample.json", app: app)
        let tree = app.scrollViews["companion-json-tree"]
        XCTAssertTrue(tree.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["name: \"Café\""].exists)
        let container = app.buttons.matching(identifier: "companion-json-container").firstMatch
        XCTAssertTrue(container.waitForExistence(timeout: 5))
        container.tap()
        XCTAssertFalse(app.staticTexts["name: \"Café\""].exists)
        container.tap()
        XCTAssertTrue(app.staticTexts["name: \"Café\""].exists)
        let pretty = app.switches["Pretty-printed text"].switches.firstMatch
        XCTAssertTrue(pretty.waitForExistence(timeout: 5))
        pretty.tap()
        XCTAssertEqual(pretty.value as? String, "1")
        let source = app.textViews["companion-file-source"]
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        XCTAssertTrue((source.value as? String ?? "").contains("\n"))
        app.segmentedControls["companion-file-mode"].buttons["Source"].tap()
        XCTAssertEqual(source.value as? String, "{\"name\":\"Café\",\"items\":[1,true,null,{\"nested\":\"value\"}]}")
        capture(app, name: "JSON exact Source")
    }
    func testCSVTableAndPartialJSONSourceFallback() {
        let app = launchFiles(); open("sample.csv", app: app)
        let table = app.scrollViews["companion-csv-table"]
        XCTAssertTrue(table.waitForExistence(timeout: 10))
        let firstCell = app.staticTexts["Row 1, column 1: name"]
        XCTAssertTrue(firstCell.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(firstCell.frame.minY - table.frame.minY, -1)
        XCTAssertLessThan(firstCell.frame.minY - table.frame.minY, 24, "Short tables must start at the top of the viewer")
        XCTAssertTrue(app.staticTexts["Row 2, column 2: hello, world"].exists)
        capture(app, name: "CSV literal table")
        app.segmentedControls["companion-file-mode"].buttons["Source"].tap()
        XCTAssertEqual(app.textViews["companion-file-source"].value as? String, "name,note\r\nCafé,\"hello, world\"\r\n")
        app.buttons["companion-preview-done"].tap()
        open("partial.json", app: app)
        XCTAssertTrue(app.segmentedControls["companion-file-mode"].buttons["Source"].isSelected)
        XCTAssertFalse(app.scrollViews["companion-json-tree"].exists)
        XCTAssertTrue(app.buttons["Copy partial source"].exists)
        XCTAssertEqual(app.textViews["companion-file-source"].value as? String, "{\"prefix\":true}")
        capture(app, name: "Partial JSON exact Source fallback")
    }
}
