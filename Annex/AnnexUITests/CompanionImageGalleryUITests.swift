import XCTest

@MainActor final class CompanionImageGalleryUITests: ReliableUITestCase {
    private func gallery(_ fixture: String, largeText: Bool = false) -> XCUIApplication {
        let size = largeText ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : []
        let app = launchApp(["--companion-preview", "--companion-preview-content-acceptance",
                             "--companion-preview-gallery-\(fixture)"] + size, attempts: 1)
        let agent = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-river").firstMatch
        XCTAssertTrue(scrollUntilExists(agent, in: app))
        XCTAssertTrue(scrollTo(agent, in: app))
        waitAndTap(agent, until: app.descendants(matching: .any).matching(identifier: "companion-composer").firstMatch)
        return app
    }

    private func tapChip(_ name: String, in app: XCUIApplication) {
        let chip = app.buttons.matching(identifier: "companion-content-link").matching(NSPredicate(format: "label == %@", name)).firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 10))
        XCTAssertTrue(scrollTo(chip, in: app, up: false))
        chip.tap()
    }

    private func assertPage(_ index: Int, _ title: String, in app: XCUIApplication, of count: Int = 4,
                            file: StaticString = #filePath, line: UInt = #line) {
        let counter = app.staticTexts["companion-gallery-position"]
        XCTAssertTrue(counter.wait(for: \.label, toEqual: "Image \(index) of \(count)", timeout: 6), file: file, line: line)
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 6), file: file, line: line)
        XCTAssertTrue(app.buttons["companion-image-backdrop-toggle"].waitForExistence(timeout: 5), file: file, line: line)
    }

    func testAttachmentSwipeDoubleTapPanResetPinchAndDismiss() {
        let app = gallery("attachments")
        let tile = app.buttons.matching(identifier: "companion-message-image").element(boundBy: 1)
        XCTAssertTrue(tile.waitForExistence(timeout: 10))
        tile.tap()
        assertPage(2, "Tile 2.png", in: app)
        let image = app.scrollViews["Image you sent"]
        let reset = app.buttons["companion-image-zoom-reset"]
        image.swipeRight()
        assertPage(1, "Tile 1.png", in: app)
        image.swipeLeft()
        assertPage(2, "Tile 2.png", in: app)
        image.swipeLeft()
        assertPage(3, "Tile 3.png", in: app)
        image.swipeRight()
        assertPage(2, "Tile 2.png", in: app)
        image.doubleTap()
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        let pixels = image.images["Image you sent"]
        let centered = pixels.frame
        XCTAssertGreaterThan(centered.width, image.frame.width)
        XCTAssertFalse(app.buttons["companion-gallery-next"].isEnabled)
        image.swipeLeft()
        XCTAssertLessThan(pixels.frame.minX, centered.minX - 10, "A drag should move the zoomed image")
        image.swipeLeft()
        let beforeDown = pixels.frame.minY
        image.swipeDown()
        XCTAssertGreaterThan(pixels.frame.minY, beforeDown + 10, "A vertical pan should move the zoomed image")
        assertPage(2, "Tile 2.png", in: app)
        XCTAssertTrue(reset.isHittable)
        reset.tap()
        XCTAssertTrue(reset.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["companion-gallery-next"].isEnabled)
        image.swipeLeft()
        assertPage(3, "Tile 3.png", in: app)
        image.pinch(withScale: 2.5, velocity: 2)
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        image.swipeRight()
        image.swipeDown()
        assertPage(3, "Tile 3.png", in: app)
        image.pinch(withScale: 0.25, velocity: -2)
        XCTAssertTrue(reset.waitForNonExistence(timeout: 5))
        image.swipeRight()
        assertPage(2, "Tile 2.png", in: app)
        image.swipeDown(velocity: .fast)
        XCTAssertTrue(app.buttons["companion-preview-done"].waitForNonExistence(timeout: 5))
    }

    func testChipAndInlineLinkOpenSameOrderedGalleryWithPageSpecificActions() {
        let app = gallery("links")
        tapChip("blue.png", in: app)
        assertPage(2, "blue.png", in: app)
        let image = app.scrollViews["Chat image from your computer"]
        XCTAssertTrue(app.buttons["companion-save-to-photos"].isHittable)
        XCTAssertTrue(app.buttons["Share"].isHittable)
        XCTAssertTrue(app.buttons["Save to Files"].isHittable)
        let toggle = app.buttons["companion-image-backdrop-toggle"]
        let original = toggle.label
        toggle.tap()
        XCTAssertNotEqual(toggle.label, original)
        image.swipeLeft()
        assertPage(3, "arch.svg", in: app)
        XCTAssertFalse(app.buttons["companion-save-to-photos"].exists)
        let svg = app.scrollViews["SVG image preview"]
        svg.doubleTap()
        let reset = app.buttons["companion-image-zoom-reset"]
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        svg.swipeRight()
        assertPage(3, "arch.svg", in: app)
        svg.doubleTap()
        XCTAssertTrue(reset.waitForNonExistence(timeout: 5))
        svg.swipeLeft()
        assertPage(4, "delta.png", in: app)
        XCTAssertEqual(toggle.label, original)
        XCTAssertTrue(app.buttons["companion-save-to-photos"].isHittable)
        checkFourthPageActions(in: app)
        let done = app.buttons["companion-preview-done"]
        waitAndTap(done, untilGone: done)
        let link = app.links["First"].firstMatch
        XCTAssertTrue(scrollTo(link, in: app, up: false))
        link.tap()
        assertPage(1, "zen.png", in: app)
        app.buttons["companion-gallery-next"].tap()
        assertPage(2, "blue.png", in: app)
        waitAndTap(done, untilGone: done)
        tapChip("sample.md", in: app)
        XCTAssertTrue(app.navigationBars["sample.md"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["companion-gallery-position"].exists)
    }

    private func checkFourthPageActions(in app: XCUIApplication) {
        app.buttons["Quick Look"].tap()
        let quickLook = app.navigationBars["delta.png"].buttons["sheet-dismiss"]
        XCTAssertTrue(quickLook.waitForExistence(timeout: 8))
        waitAndTap(quickLook, untilGone: quickLook)
        assertPage(4, "delta.png", in: app)
        app.buttons["Save to Files"].tap()
        let picker = app.otherElements["Browse View (Picker)"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        let filename = picker.textFields.firstMatch
        XCTAssertTrue(filename.waitForExistence(timeout: 5))
        XCTAssertTrue(["delta", "delta.png"].contains(filename.value as? String ?? ""))
        if app.buttons["Cancel"].exists {
            app.buttons["Cancel"].tap()
        } else {
            picker.navigationBars.firstMatch.swipeDown(velocity: .fast)
        }
        XCTAssertTrue(picker.waitForNonExistence(timeout: 10))
        assertPage(4, "delta.png", in: app)
        app.buttons["Share"].tap()
        let close = app.buttons.matching(NSPredicate(format: "label == 'Close' AND identifier != 'companion-preview-done'")).element
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))
        assertPage(4, "delta.png", in: app)
    }

    func testFailedPagesKeepPagingAndNeverOfferThePreviousImage() {
        let app = gallery("errors")
        tapChip("zen.png", in: app)
        assertPage(1, "zen.png", in: app, of: 5)
        for page in [2, 3] {
            app.swipeLeft()
            XCTAssertTrue(app.staticTexts["companion-gallery-position"].wait(for: \.label, toEqual: "Image \(page) of 5", timeout: 5))
            XCTAssertTrue(app.buttons["Try again"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["Share"].exists)
        }
        app.swipeLeft()
        XCTAssertTrue(app.staticTexts["companion-gallery-position"].wait(for: \.label, toEqual: "Image 4 of 5", timeout: 5))
        XCTAssertTrue(app.staticTexts["Not found on Studio Mac"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Share"].exists)
        app.swipeLeft()
        assertPage(5, "delta.png", in: app, of: 5)
    }

    func testAccessibleNavigationAndActionsAtAX5() {
        let app = gallery("attachments", largeText: true)
        let tile = app.buttons.matching(identifier: "companion-message-image").element(boundBy: 3)
        XCTAssertTrue(tile.waitForExistence(timeout: 10))
        tile.tap()
        assertPage(4, "Tile 4.png", in: app)
        let previous = app.buttons["companion-gallery-previous"]
        XCTAssertEqual(previous.label, "Previous image")
        previous.tap()
        assertPage(3, "Tile 3.png", in: app)
        XCTAssertGreaterThanOrEqual(app.buttons["companion-image-backdrop-toggle"].frame.minY, previous.frame.maxY)
        for id in ["companion-gallery-next", "companion-save-to-photos", "Copy image", "Quick Look", "Share", "Save to Files"] {
            let button = app.buttons[id]
            XCTAssertTrue(button.isHittable, id)
            XCTAssertTrue(app.frame.contains(button.frame), id)
        }
        XCTAssertTrue(app.scrollViews["Image you sent"].images.firstMatch.isHittable)
        let info = app.buttons["companion-gallery-info"]
        XCTAssertEqual(info.label, "Show image details")
        info.tap()
        let details = app.scrollViews["companion-gallery-details"]
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        XCTAssertTrue(details.staticTexts["companion-content-metadata"].label.contains("600 × 400"))
        XCTAssertEqual(details.staticTexts["companion-content-origin"].label, "Studio Mac • River")
        details.swipeUp()
        XCTAssertTrue(details.staticTexts["This is the processed image you sent. The original photo isn't available here."].isHittable)
        info.tap()
        XCTAssertTrue(details.waitForNonExistence(timeout: 5))
        app.scrollViews["Image you sent"].doubleTap()
        let reset = app.buttons["companion-image-zoom-reset"]
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        XCTAssertTrue(reset.isHittable)
        XCTAssertFalse(reset.frame.intersects(info.frame))
        XCTAssertFalse(reset.frame.intersects(app.buttons["companion-image-backdrop-toggle"].frame))
        reset.tap()
        XCTAssertTrue(reset.waitForNonExistence(timeout: 5))
    }
}
