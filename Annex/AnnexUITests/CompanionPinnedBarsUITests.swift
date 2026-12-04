import XCTest

/// Socket-free sample acceptance for the real bar hosts; captures stay private.
@MainActor final class CompanionPinnedBarsUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "PRIVATE pinned bars " + name; attachment.lifetime = .keepAlways; add(attachment)
    }

    func testChangesDiffScrollsUnderItsPinnedSummary() {
        let app = launchApp(["--companion-preview", "--companion-preview-pinned-diff"], attempts: 1)
        let file = element(app, "changed-file-Sources/Companion/Conversation.swift")
        waitAndTap(file, until: element(app, "diff-summary"), attempts: 1)
        let scroll = app.scrollViews["diff-lines"]
        XCTAssertTrue(scroll.waitForExistence(timeout: 5))
        let summary = element(app, "diff-summary")
        XCTAssertTrue(summary.label.contains("Sources/Companion/Conversation.swift"))
        let before = summary.frame
        capture(app, "Changes before scroll")
        scroll.swipeUp(velocity: .slow)
        XCTAssertEqual(summary.frame.minY, before.minY, accuracy: 1)
        XCTAssertEqual(summary.frame.height, before.height, accuracy: 1)
        XCTAssertTrue(summary.isHittable)
        capture(app, "Changes content fading under summary")
    }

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
