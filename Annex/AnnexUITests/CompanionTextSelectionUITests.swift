import XCTest
import UIKit

/// Drive the native edit menu and paste inside the app (no cross-process pasteboard
/// prompts). Each expected string is strictly shorter than its enclosing message.
@MainActor final class CompanionTextSelectionUITests: ReliableUITestCase {
    private func dispatcher(_ flags: [String] = []) -> XCUIApplication {
        launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-dispatch"] + flags)
    }

    private func river(_ flags: [String]) -> XCUIApplication {
        let app = launchApp(["--companion-preview"] + flags)
        let river = element(app, "agent-preview-studio-river")
        XCTAssertTrue(scrollUntilExists(river, in: app) && scrollTo(river, in: app))
        waitAndTap(river, until: element(app, "companion-composer"))
        return app
    }

    private func select(_ point: XCUICoordinate, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        point.press(forDuration: 1)
        XCTAssertTrue(app.menuItems["Copy"].waitForExistence(timeout: 5), "Native Copy", file: file, line: line)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "Read-only selection must not raise a keyboard", file: file, line: line)
    }

    private func copyAndPaste(_ expected: String, in app: XCUIApplication, dismiss: XCUIElement? = nil,
                              file: StaticString = #filePath, line: UInt = #line) {
        let copy = app.menuItems["Copy"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5), file: file, line: line)
        copy.tap()
        if let dismiss { waitAndTap(dismiss, untilGone: dismiss) }
        let composer = element(app, "companion-composer")
        composer.tap()
        let paste = app.menuItems["Paste"]
        waitAndTap(composer, until: paste, timeout: 4)
        paste.tap()
        XCTAssertTrue(waitFor(composer, NSPredicate(format: "value == %@", expected), timeout: 5),
                      "Expected \(expected.debugDescription), pasted \(String(describing: composer.value))", file: file, line: line)
    }

    // Drag the actual knob. For vertical drags UIKit lifts the selection endpoint
    // above the finger so that the reader can see the line under the loupe.
    private func extend(from start: XCUICoordinate, after prefix: String,
                        to end: XCUICoordinate, through text: String, category: UIContentSizeCategory = .large) {
        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
        func width(_ value: String) -> CGFloat {
            (value as NSString).size(withAttributes: [.font: font]).width
        }
        let from = start.withOffset(CGVector(dx: width(prefix), dy: 17))
        let to = end.withOffset(CGVector(dx: width(text), dy: 56))
        from.press(forDuration: 0.2, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    func testDragHandleAndCopyOnlyTwoWordsFromLongDispatcherReply() {
        let app = dispatcher(["--companion-preview-long-reply", "--companion-preview-light"])
        let end = app.staticTexts["End of the long reply."]
        XCTAssertTrue(end.waitForExistence(timeout: 15))
        XCTAssertFalse(app.textViews.firstMatch.exists, "The accessibility tree must not duplicate the message bodies")
        select(end.coordinate(withNormalizedOffset: CGVector(dx: 0.61, dy: 0.5)), in: app)
        XCTAssertTrue(app.menuItems["Copy message"].exists)
        // Drag the trailing grab handle from the end of “long” through “reply”.
        let from = end.coordinate(withNormalizedOffset: CGVector(dx: 0.704, dy: 0.8))
        let to = end.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.8))
        from.press(forDuration: 0.2, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.2)
        copyAndPaste("long reply", in: app)
    }

    func testHandleCrossesTheLayoutCutInALongReply() {
        // The smaller type size keeps both line starts on screen together.
        let app = dispatcher(["--companion-preview-long-reply",
                              "-UIPreferredContentSizeCategoryName", UIContentSizeCategory.extraSmall.rawValue])
        // This pair straddles the final two 1,200-character layout slices (#188).
        let before = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Section 98 note 1'")).firstMatch
        let after = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Section 99 note 1'")).firstMatch
        XCTAssertTrue(before.waitForExistence(timeout: 15))
        let visible = clearTranscriptArea(in: app)
        if before.frame.minY < visible.minY + 10 {
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let from = origin.withOffset(CGVector(dx: visible.midX, dy: visible.midY - 66))
            let to = origin.withOffset(CGVector(dx: visible.midX, dy: visible.midY + 66))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .default, thenHoldForDuration: 0.25)
        }
        XCTAssertFalse(app.textViews.firstMatch.exists, "A pan must not leave duplicate accessibility fields")
        XCTAssertGreaterThan(before.frame.minY, visible.minY)
        XCTAssertLessThan(after.frame.minY + 56, visible.maxY)
        let expected = before.label + "\n\nSection"
        let origin = before.coordinate(withNormalizedOffset: .zero)
        select(origin.withOffset(CGVector(dx: 26, dy: 10)), in: app)
        extend(from: origin, after: "Section", to: after.coordinate(withNormalizedOffset: .zero),
               through: "Section", category: .extraSmall)
        copyAndPaste(expected, in: app)
    }

    func testDragToCopyOnlyPartOfAWord() {
        let app = dispatcher(["--companion-preview-long-reply"])
        let end = app.staticTexts["End of the long reply."]
        XCTAssertTrue(end.waitForExistence(timeout: 15))
        select(end.coordinate(withNormalizedOffset: CGVector(dx: 0.61, dy: 0.5)), in: app)
        let from = end.coordinate(withNormalizedOffset: CGVector(dx: 0.704, dy: 0.8))
        let to = end.coordinate(withNormalizedOffset: CGVector(dx: 0.60, dy: 0.8))
        from.press(forDuration: 0.2, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.2)
        copyAndPaste("lo", in: app)
    }

    func testDarkLargeTypeDispatcherSelection() {
        let app = dispatcher(["--companion-preview-long-reply", "--companion-preview-dark",
                              "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        let end = app.staticTexts["End of the long reply."]
        XCTAssertTrue(end.waitForExistence(timeout: 15))
        XCTAssertGreaterThan(end.frame.height, 40)
        select(end.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 35, dy: 20)), in: app)
        copyAndPaste("End", in: app)
    }

    func testCopyWordFromUserBubble() {
        let app = dispatcher()
        let user = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Get the reconnect'")).firstMatch
        XCTAssertTrue(user.waitForExistence(timeout: 15))
        select(user.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 91, dy: 10)), in: app)
        copyAndPaste("reconnect", in: app)
    }

    func testExtendAgentSelectionIntoFollowingParagraph() throws {
        let app = river(["--companion-preview-reading"])
        let visible = clearTranscriptArea(in: app)
        let markers = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Reading marker '"))
        let marker = try XCTUnwrap(markers.allElementsBoundByIndex.reversed().first { item in
            let frame = item.frame
            return visible.contains(frame) && frame.maxY + 70 < visible.maxY && item.isHittable
        })
        let origin = marker.coordinate(withNormalizedOffset: .zero)
        let expected = String(marker.label.dropFirst("Reading ".count)) + "\n\nA stable"
        select(origin.withOffset(CGVector(dx: 91, dy: 10)), in: app)
        let next = origin.withOffset(CGVector(dx: 0, dy: marker.frame.height + 12))
        extend(from: origin, after: "Reading marker", to: next, through: "A stable")
        copyAndPaste(expected, in: app)
    }

    func testCopyAcrossListItems() {
        let app = dispatcher(["--companion-preview-long-list-items"])
        let done = app.staticTexts["Done."]
        let second = app.staticTexts["Lock Screen calls."]
        XCTAssertTrue(done.waitForExistence(timeout: 15))
        XCTAssertTrue(bringTranscriptRowIntoView(done, in: app))
        select(done.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), in: app)
        extend(from: done.coordinate(withNormalizedOffset: .zero), after: "Done",
               to: second.coordinate(withNormalizedOffset: .zero), through: "Lock Screen")
        copyAndPaste("Done.\n• Lock Screen", in: app)
    }

    func testCopyWordFromRoutedMessage() {
        let app = river(["--companion-preview-helper-messages"])
        let part = element(app, "companion-routed-helper-report-0")
        XCTAssertTrue(part.waitForExistence(timeout: 10))
        select(part.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 82, dy: 40)), in: app)
        copyAndPaste("transcript", in: app)
    }

    func testCopyPartOfAgentInlineCode() {
        let app = river(["--companion-preview-keyboard-interactions"])
        let body = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Open Sources/'")).firstMatch
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        select(body.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 70, dy: 10)), in: app)
        copyAndPaste("Sources", in: app)
    }

    func testLongPressOnFileLinkSelectsItsDisplayedText() {
        let app = river(["--companion-preview-settled-interactions"])
        let link = app.links["Conversation.swift"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        XCTAssertTrue(bringTranscriptRowIntoView(link, in: app))
        select(link.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)), in: app)
        XCTAssertFalse(app.buttons["companion-preview-done"].exists)
        copyAndPaste("Conversation", in: app)
    }

    func testCopyWordInFullScreenCode() {
        let app = river([])
        let open = app.buttons["Open code"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        XCTAssertTrue(bringTranscriptRowIntoView(open, in: app))
        let code = app.staticTexts["companion-markdown-code"]
        waitAndTap(open, until: code)
        // The middle of the five lines reads “    project: clubhouse,”.
        select(code.coordinate(withNormalizedOffset: CGVector(dx: 0.52, dy: 0.5)), in: app)
        copyAndPaste("clubhouse", in: app, dismiss: app.buttons["companion-markdown-block-done"])
    }
}
