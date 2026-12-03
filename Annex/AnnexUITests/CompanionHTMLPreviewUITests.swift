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
    func testSharedAcceptancePagesInDefaultAndRemoteModes() {
        let app = launchGallery()
        for (name, heading) in [("a-cdn-chart.html", "Quarterly chart"), ("b-web-font-image.html", "A page with a web font and an image"),
                                ("c-inline-report.html", "Self-contained report"), ("d-agent-dashboard.html", "Operations dashboard")] {
            open(name, app: app)
            XCTAssertTrue(app.webViews.firstMatch.staticTexts[heading].waitForExistence(timeout: 10), name)
            if name == "a-cdn-chart.html" { XCTAssertTrue(app.webViews.firstMatch.staticTexts["Chart library blocked until remote content is allowed."].exists) }
            if name == "b-web-font-image.html" { XCTAssertTrue(app.webViews.firstMatch.staticTexts["Web font blocked"].waitForExistence(timeout: 10)) }
            if name == "c-inline-report.html" { XCTAssertTrue(app.webViews.firstMatch.staticTexts["Total: 80"].waitForExistence(timeout: 10)) }
            capture(app, name: "Shared fixture \(name) default")
            app.buttons["companion-html-remote"].tap()
            if name == "a-cdn-chart.html" {
                XCTAssertTrue(app.webViews.firstMatch.staticTexts["Chart loaded"].waitForExistence(timeout: 30), "CDN reachability/rendering is required; failure is not a pass")
            }
            if name == "b-web-font-image.html" {
                XCTAssertTrue(app.webViews.firstMatch.staticTexts["Web font loaded"].waitForExistence(timeout: 30))
                XCTAssertTrue(app.webViews.firstMatch.images["Rocket image (remote content)"].exists)
            }
            if name == "c-inline-report.html" { XCTAssertTrue(app.webViews.firstMatch.staticTexts["Total: 80"].waitForExistence(timeout: 10)) }
            if name == "d-agent-dashboard.html" {
                XCTAssertTrue(app.webViews.firstMatch.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Remote metadata loaded:")).firstMatch.waitForExistence(timeout: 30))
                app.webViews.firstMatch.buttons["Show active only"].tap()
                XCTAssertTrue(app.webViews.firstMatch.staticTexts["2 example tasks"].exists)
            }
            capture(app, name: "Shared fixture \(name) remote")
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
    }
    func testConsentResetsSourceIsExactAndBusyLoopKeepsNativeControlsResponsive() {
        let app = launchGallery(); open("c-inline-report.html", app: app)
        app.buttons["companion-html-remote"].tap()
        app.segmentedControls["companion-html-mode"].buttons["Source"].tap()
        let source = app.textViews["companion-file-source"]
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        let exactSource = source.value as? String ?? ""
        XCTAssertEqual(SHA256.hash(data: Data(exactSource.utf8)).map { String(format: "%02x", $0) }.joined(), "c295632f70320b1dd4db54421035a30acbce72aaf692a31f5323e29ffc550795")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        open("c-inline-report.html", app: app)
        XCTAssertEqual(app.buttons["companion-html-remote"].label, "Load remote content")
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
