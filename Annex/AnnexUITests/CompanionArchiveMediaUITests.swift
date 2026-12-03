import XCTest

@MainActor final class CompanionArchiveMediaUITests: ReliableUITestCase {
    private func launchFiles() -> XCUIApplication {
        let app = launchApp(["--companion-preview", "--companion-preview-content-acceptance", "--companion-preview-archive-media"], attempts: 1)
        let river = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-river").firstMatch
        XCTAssertTrue(river.waitForExistence(timeout: 15)); XCTAssertTrue(scrollTo(river, in: app))
        waitAndTap(river, until: app.descendants(matching: .any).matching(identifier: "companion-composer").firstMatch)
        return app
    }
    private func open(_ name: String, app: XCUIApplication) {
        let chip = app.buttons.matching(identifier: "companion-content-link").matching(NSPredicate(format: "label == %@", name)).firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 10)); XCTAssertTrue(scrollTo(chip, in: app))
        waitAndTap(chip, until: app.navigationBars[name])
    }
    private func capture(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    func testZIPNamesStayLiteralAndCannotOpenAndPartialListingIsExplicit() {
        let app = launchFiles(); open("sample.zip", app: app)
        XCTAssertTrue(app.scrollViews["companion-zip-listing"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["../never-open.txt"].exists)
        XCTAssertFalse(app.links["../never-open.txt"].exists)
        XCTAssertFalse(app.buttons["../never-open.txt"].exists)
        XCTAssertTrue(app.staticTexts["companion-zip-truncated"].exists)
        capture(app, name: "ZIP literal nested paths and partial listing")
        app.segmentedControls["Sort entries"].buttons["Size"].tap()
        XCTAssertTrue(app.staticTexts["reports/summary.txt"].exists)
        app.buttons["companion-preview-done"].tap()
    }
    func testAudioAndVideoOpenWithoutAutoplayAndCanReopen() {
        let app = launchFiles()
        for name in ["sample.wav", "sample.mp4", "sample.wav"] {
            open(name, app: app)
            let player = app.descendants(matching: .any).matching(identifier: "companion-media-player").firstMatch
            XCTAssertTrue(player.waitForExistence(timeout: 15), name)
            XCTAssertTrue(app.staticTexts["Playback starts only when you press Play."].exists)
            capture(app, name: "\(name) deliberate AVKit playback")
            app.buttons["companion-preview-done"].tap()
            XCTAssertTrue(player.waitForNonExistence(timeout: 5))
        }
    }
    func testPartialAndInvalidAudioDoNotPublishPlayer() {
        let app = launchFiles()
        for name in ["partial.wav", "invalid.wav"] {
            open(name, app: app)
            XCTAssertTrue(app.staticTexts["Preview unavailable"].waitForExistence(timeout: 10))
            XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "companion-media-player").firstMatch.exists)
            capture(app, name: "\(name) explicit playback refusal")
            app.buttons["companion-preview-done"].tap()
        }
    }
}
