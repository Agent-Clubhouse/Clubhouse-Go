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
        XCTAssertTrue(chip.waitForExistence(timeout: 10)); XCTAssertTrue(scrollIntoClearArea(chip, in: app))
        waitAndTap(chip, until: app.navigationBars[name])
    }
    private func capture(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    func testZIPNamesStayLiteralAndCannotOpenAndPartialListingIsExplicit() {
        let app = launchFiles()
        let samples: [(String, [String], Bool)] = [
            ("sample.zip", ["docs/", "docs/readme.md"], false),
            ("paths.zip", ["../outside.txt", "/absolute.txt", #"C:\not-a-destination.txt"#], false),
            ("limited.zip", ["entry-0000.txt"], true)
        ]
        for (file, names, partial) in samples {
            open(file, app: app)
            XCTAssertTrue(app.scrollViews["companion-zip-listing"].waitForExistence(timeout: 10))
            for name in names {
                let row = app.descendants(matching: .any).matching(identifier: "companion-zip-entry").matching(NSPredicate(format: "label == %@", name)).firstMatch
                XCTAssertTrue(row.waitForExistence(timeout: 5), name)
                XCTAssertTrue((row.value as? String ?? "").hasPrefix("Listing only; cannot be opened."), name)
                XCTAssertFalse(app.links[name].exists)
                XCTAssertFalse(app.buttons[name].exists)
                XCTAssertEqual(row.links.count, 0); XCTAssertEqual(row.buttons.count, 0)
                row.tap()
                XCTAssertTrue(app.navigationBars[file].exists)
                XCTAssertTrue(app.scrollViews["companion-zip-listing"].exists)
            }
            XCTAssertEqual(app.staticTexts["companion-zip-truncated"].exists, partial)
            capture(app, name: "\(file) literal desktop listing")
            app.segmentedControls["companion-zip-sort"].buttons["Size"].tap()
            capture(app, name: "\(file) sorted by size")
            app.buttons["companion-preview-done"].tap()
        }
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
            XCTAssertFalse(app.staticTexts["This format cannot be previewed on this device. Open it on your computer."].exists)
            capture(app, name: "\(name) explicit playback refusal")
            waitAndTap(app.buttons["companion-preview-done"], untilGone: app.navigationBars[name])
        }
    }
}
