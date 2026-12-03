import XCTest
import CryptoKit

@MainActor final class CompanionHTMLPreviewUITests: ReliableUITestCase {
    private func launchGallery() -> XCUIApplication {
        launchApp(["--companion-preview", "--companion-preview-html-sandbox", "--companion-preview-html-gallery"], attempts: 1)
    }
    private func open(_ name: String, app: XCUIApplication) {
        let link = app.buttons[name]
        XCTAssertTrue(link.waitForExistence(timeout: 10)); XCTAssertTrue(scrollTo(link, in: app))
        waitAndTap(link, until: app.segmentedControls["companion-html-mode"])
    }
    private func capture(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    func testFileInputNeverOpensTheNativeFileChooser() {
        let app = launchGallery(); open("file-input-probe.html", app: app)
        let file = app.webViews.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Choose file for probe")).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 10)); file.tap()
        let unavailable = app.staticTexts["companion-html-unavailable"]
        XCTAssertTrue(unavailable.waitForExistence(timeout: 5))
        XCTAssertTrue(unavailable.label.contains("File selection is unavailable"))
        app.segmentedControls["companion-html-mode"].buttons["Source"].tap()
        XCTAssertTrue(app.textViews["companion-file-source"].waitForExistence(timeout: 5))
        capture(app, name: "Native file chooser denied with Source retained")
    }
    func testLinkLongPressOffersNoOpenOrShareMenu() {
        let app = launchGallery(); open("interaction-probe.html", app: app)
        let link = app.webViews.links["Blocked preview link"]
        XCTAssertTrue(link.waitForExistence(timeout: 10)); link.press(forDuration: 1.2)
        XCTAssertFalse(app.menuItems["Share"].exists); XCTAssertFalse(app.buttons["Share"].exists)
        XCTAssertFalse(app.menuItems["Open Link"].exists); XCTAssertFalse(app.buttons["Open Link"].exists)
        XCTAssertFalse(app.buttons["Close"].exists)
        XCTAssertTrue(app.segmentedControls["companion-html-mode"].exists)
        capture(app, name: "Native link preview and context menu suppressed")
    }
    func testExplicitFullViewShowsInlineReportAndReturnsToSource() {
        let app = launchGallery(); open("c-inline-report.html", app: app)
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["Total: 80"].waitForExistence(timeout: 10))
        let notice = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Full view leaves the preview sandbox")).firstMatch
        XCTAssertTrue(notice.exists)
        app.buttons["companion-html-full-view"].tap()
        let done = app.buttons["Close"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 15))
        let browser = app.webViews.firstMatch
        XCTAssertTrue(browser.staticTexts["Self-contained report"].waitForExistence(timeout: 15))
        XCTAssertTrue(browser.staticTexts["Total: 80"].waitForExistence(timeout: 10))
        capture(app, name: "Explicit full view outside the preview sandbox")
        done.tap()
        XCTAssertTrue(browser.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.textViews["companion-file-source"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "companion-html-remote").firstMatch.exists)
    }
    func testSharedAcceptancePagesWithRemoteLoadingUnavailable() {
        let app = launchGallery()
        for (name, heading) in [("a-cdn-chart.html", "Quarterly chart"), ("b-web-font-image.html", "A page with a web font and an image"),
                                ("c-inline-report.html", "Self-contained report"), ("d-agent-dashboard.html", "Operations dashboard")] {
            open(name, app: app)
            XCTAssertTrue(app.webViews.firstMatch.staticTexts[heading].waitForExistence(timeout: 10), name)
            if name == "a-cdn-chart.html" { XCTAssertTrue(app.webViews.firstMatch.staticTexts["Chart library blocked until remote content is allowed."].exists) }
            if name == "b-web-font-image.html" { XCTAssertTrue(app.webViews.firstMatch.staticTexts["Web font blocked"].waitForExistence(timeout: 10)) }
            if name == "c-inline-report.html" { XCTAssertTrue(app.webViews.firstMatch.staticTexts["Total: 80"].waitForExistence(timeout: 10)) }
            if name == "d-agent-dashboard.html" {
                XCTAssertTrue(app.webViews.firstMatch.staticTexts["3 example tasks"].waitForExistence(timeout: 10))
                app.webViews.firstMatch.buttons["Show active only"].tap()
                XCTAssertTrue(app.webViews.firstMatch.staticTexts["2 example tasks"].waitForExistence(timeout: 5))
            }
            capture(app, name: "Shared fixture \(name) default")
            XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "companion-html-remote").firstMatch.exists)
            XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "companion-html-remember").firstMatch.exists)
            XCTAssertTrue(app.staticTexts["companion-html-remote-disabled"].exists)
            XCTAssertTrue(app.buttons["Open in browser / full view"].exists)
            capture(app, name: "Shared fixture \(name) remote unavailable by policy")
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
    }
    func testRemoteStaysUnavailableSourceIsExactAndBusyLoopKeepsNativeControlsResponsive() {
        let app = launchGallery(); open("c-inline-report.html", app: app)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "companion-html-remote").firstMatch.exists)
        app.segmentedControls["companion-html-mode"].buttons["Source"].tap()
        let source = app.textViews["companion-file-source"]
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        let exactSource = source.value as? String ?? ""
        XCTAssertEqual(SHA256.hash(data: Data(exactSource.utf8)).map { String(format: "%02x", $0) }.joined(), "c295632f70320b1dd4db54421035a30acbce72aaf692a31f5323e29ffc550795")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        open("c-inline-report.html", app: app)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "companion-html-remote").firstMatch.exists)
        XCTAssertTrue(app.staticTexts["companion-html-remote-disabled"].exists)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        open("busy-loop.html", app: app)
        let stopped = app.staticTexts["companion-html-unavailable"]
        XCTAssertTrue(stopped.waitForExistence(timeout: 9))
        XCTAssertTrue(stopped.label.contains("5 seconds"))
        app.segmentedControls["companion-html-mode"].buttons["Source"].tap()
        XCTAssertTrue(app.textViews["companion-file-source"].waitForExistence(timeout: 5))
        capture(app, name: "Busy-loop native watchdog stopped page with Source available")
    }
}
