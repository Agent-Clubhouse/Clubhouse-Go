import XCTest

@MainActor final class CompanionReceivedArtifactUITests: ReliableUITestCase {
    func testPublishedInboxShowsTypeSizeAndDesktopOnlyStagingWithoutPrepareButton() {
        let app = launchApp(["--companion-preview", "--companion-preview-received-artifacts"], attempts: 1)
        XCTAssertTrue(app.navigationBars["Received files"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["large.zip"].exists)
        XCTAssertTrue(app.staticTexts["Too large to preview"].exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Prepare")).firstMatch.exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Published received-file inbox metadata and staging cap"; screenshot.lifetime = .keepAlways; add(screenshot)
        app.buttons.containing(.staticText, identifier: "bundle.zip").firstMatch.tap()
        XCTAssertTrue(app.scrollViews["companion-zip-listing"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["docs/readme.md"].exists)
    }
    func testAbsentCapabilityDoesNotLoadInbox() {
        let app = launchApp(["--companion-preview", "--companion-preview-received-artifacts", "--companion-preview-received-off"], attempts: 1)
        XCTAssertTrue(app.staticTexts["Received-file previews aren't available from this desktop."].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["bundle.zip"].exists)
    }
}
