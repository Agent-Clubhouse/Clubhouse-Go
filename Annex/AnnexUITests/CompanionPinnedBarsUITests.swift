import XCTest

/// Socket-free sample acceptance for the real bar hosts; captures stay private.
@MainActor final class CompanionPinnedBarsUITests: ReliableUITestCase {
    func testFullReviewStillRequiresReachingTheEnd() {
        let app = launchApp(["--companion-preview", "--companion-preview-pinned-full-review"], attempts: 1)
        let notice = app.staticTexts["Scroll to the end to confirm"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10))
        let reviewed = app.buttons["Reviewed"]
        XCTAssertFalse(reviewed.isEnabled)
        let end = app.staticTexts["End of full event"]
        let scroll = app.scrollViews.firstMatch
        for _ in 0..<16 {
            if end.exists && end.isHittable { break }
            scroll.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(end.exists && end.isHittable)
        XCTAssertTrue(waitFor(reviewed, NSPredicate(format: "enabled == true"), timeout: 5))
        XCTAssertFalse(notice.exists)
    }

    func testNeedsYouSwipeActionUndoRemainsAvailable() {
        let app = launchApp(["--companion-preview"], attempts: 1)
        waitAndTap(app.tabBars.buttons["Needs you"], until: app.staticTexts["Run xcodebuild"], timeout: 15, attempts: 1)
        let action = app.staticTexts["attention-action-agent:preview-studio:clubhouse:river"]
        XCTAssertTrue(action.exists)
        // Reveal and activate the native trailing action. XCTest's standard
        // swipe reveals it without necessarily crossing the full-swipe threshold.
        // The card's own Deny button sends directly and must not be used here.
        let row = app.cells.containing(.staticText, identifier: action.identifier).firstMatch
        XCTAssertTrue(row.exists)
        row.swipeLeft(velocity: .slow)
        let swipeDeny = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier == %@", "Deny", "xmark")).firstMatch
        XCTAssertTrue(swipeDeny.exists && swipeDeny.isHittable)
        swipeDeny.tap()
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 2))
        undo.tap()
        XCTAssertTrue(undo.waitForNonExistence(timeout: 2))
        XCTAssertTrue(app.staticTexts["Run xcodebuild"].exists)
    }
}
