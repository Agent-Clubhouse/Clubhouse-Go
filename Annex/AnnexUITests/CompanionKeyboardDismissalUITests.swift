import XCTest
import UIKit

@MainActor final class CompanionKeyboardDismissalUITests: ReliableUITestCase {
    private func tab(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch
    }
    private func screenshot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "\(name) hierarchy"; hierarchy.lifetime = .keepAlways; add(hierarchy)
    }
    private func focus(_ composer: XCUIElement, in app: XCUIApplication) {
        composer.tap()
        let keyboard = app.keyboards.firstMatch
        // iPad can focus the field with only its compact input palette.
        if !keyboard.waitForExistence(timeout: 2), app.buttons["Keyboard"].exists {
            app.buttons["Keyboard"].tap()
            let show = app.buttons["Show Keyboard"]
            XCTAssertTrue(show.waitForExistence(timeout: 3)); show.tap()
        }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars.buttons["companion-dismiss-keyboard"].exists,
                       "Keyboard dismissal does not add a navigation-bar control")
    }
    private func transcriptViewport(_ app: XCUIApplication) -> CGRect {
        // The ScrollView's AX frame extends beneath the bars; its container exports the visible viewport.
        let transcript = element(app, "companion-transcript").frame.intersection(app.frame)
        let top = max(transcript.minY, element(app, "companion-chat-header").frame.maxY)
        var bottom = min(transcript.maxY, element(app, "companion-composer-region").frame.minY)
        let activity = app.staticTexts["companion-chat-activity"]
        if activity.exists { bottom = min(bottom, activity.frame.minY) }
        return CGRect(x: transcript.minX, y: top, width: transcript.width, height: max(0, bottom - top))
    }

    private func revealWhileEditing(_ target: XCUIElement, composer: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<4 {
            let viewport = transcriptViewport(app)
            XCTAssertGreaterThanOrEqual(viewport.height, 44)
            if target.isHittable && pixelContains(viewport, target.frame) { return }
            // Scroll the real timeline, not a screen fraction that could land on the keyboard.
            let down = target.frame.minY < viewport.minY
            let start = CGPoint(x: viewport.minX + 8, y: viewport.minY + viewport.height * (down ? 0.25 : 0.75))
            let end = CGPoint(x: start.x, y: viewport.minY + viewport.height * (down ? 0.75 : 0.25))
            let origin = app.coordinate(withNormalizedOffset: .zero)
            origin.withOffset(CGVector(dx: start.x, dy: start.y)).press(forDuration: 0.05,
                thenDragTo: origin.withOffset(CGVector(dx: end.x, dy: end.y)))
            if !app.keyboards.firstMatch.exists { focus(composer, in: app) }
        }
        XCTAssertTrue(target.isHittable && pixelContains(transcriptViewport(app), target.frame),
                      "The target must be fully visible while editing: \(target.frame)")
    }
    private func transcriptPoint(_ app: XCUIApplication) -> XCUICoordinate {
        let frame = app.scrollViews["companion-transcript"].frame.intersection(app.frame)
        // Just above the bottom bar, in the timeline's leading padding: clear of the glass header and its banners,
        // message content and the trailing reading navigation.
        var bottom = min(frame.maxY, element(app, "companion-composer-region").frame.minY)
        let activity = app.staticTexts["companion-chat-activity"]
        if activity.exists { bottom = min(bottom, activity.frame.minY) }
        let top = max(frame.minY, app.navigationBars.firstMatch.frame.maxY)
        XCTAssertGreaterThan(bottom - top, 60)
        let point = CGPoint(x: frame.minX + 8, y: bottom - 30)
        XCTAssertTrue(frame.contains(point))
        XCTAssertFalse(app.keyboards.firstMatch.frame.contains(point))
        return app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y))
    }
    private func assertDismissed(_ app: XCUIApplication, draft: String) {
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(waitFor(element(app, "companion-composer"), NSPredicate(format: "value == %@", draft), timeout: 5))
        XCTAssertFalse(element(app, "companion-composer").debugDescription.contains("Keyboard Focused"),
                       "Focus, not just the software keyboard, ends")
        XCTAssertFalse(app.buttons["companion-dismiss-keyboard"].exists,
                       "The assistive control is scoped to editing")
    }
    private func dispatcher(_ flags: [String]) {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-dispatch"] + flags, allowance: 360)
        XCTAssertTrue(app.navigationBars["Dispatcher"].waitForExistence(timeout: 15))
        let composer = element(app, "companion-composer")
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        focus(composer, in: app)
        composer.typeText("Keep my Dispatcher draft")
        if app.tabBars.firstMatch.exists {
            XCTAssertFalse(tab(app, "Home").isHittable, "The software keyboard covers iPhone's bottom tabs")
        }
        XCTAssertFalse(app.buttons["companion-dismiss-keyboard"].exists, "Sighted editing has no extra control")
        screenshot(app, "Dispatcher keyboard with transcript exit")
        // A single real tap in blank transcript space, with no rescue tap.
        transcriptPoint(app).tap()
        assertDismissed(app, draft: "Keep my Dispatcher draft")
        XCTAssertTrue(app.buttons["companion-dispatcher-close"].isHittable)
        selectCompanionRootTab("Home", in: app)
        XCTAssertTrue(app.navigationBars["Clubhouse"].waitForExistence(timeout: 5))
        selectCompanionRootTab("Dispatcher", in: app)
        XCTAssertTrue(app.navigationBars["Dispatcher"].waitForExistence(timeout: 5))
        assertDismissed(app, draft: "Keep my Dispatcher draft")

        focus(composer, in: app)
        // Also cover the other end of the full-height blank hit area, just above the composer.
        let transcript = app.scrollViews["companion-transcript"].frame.intersection(app.frame)
        let composerRegion = element(app, "companion-composer-region")
        XCTAssertTrue(composerRegion.exists)
        // The text field's AX frame excludes its outer padding; use the entire bottom bar's bounds.
        let bottom = min(transcript.maxY, composerRegion.frame.minY) - 12
        let point = CGPoint(x: transcript.minX + 8, y: bottom)
        XCTAssertGreaterThan(bottom, element(app, "companion-chat-header").frame.maxY)
        XCTAssertFalse(app.keyboards.firstMatch.frame.contains(point))
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
        assertDismissed(app, draft: "Keep my Dispatcher draft")
        // Native interactive dismissal is a user drag, never a streamed scrollTo.
        focus(composer, in: app)
        let start = transcriptPoint(app)
        start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)))
        assertDismissed(app, draft: "Keep my Dispatcher draft")
        XCTAssertTrue(app.buttons["companion-dispatcher-close"].isHittable)
        screenshot(app, "Dispatcher draft kept and Close reachable")
    }
    func testEmptyDispatcherCanDismissAndReturnHome() { dispatcher(["--companion-preview-empty-chat"]) }
    func testShortDispatcherCanDismissAndReturnHome() { dispatcher([]) }
    func testLongDispatcherCanDismissAndReturnHome() { dispatcher(["--companion-preview-long-reply"]) }

    func testRotationWithKeyboardUpKeepsDraftAndComposerReachable() {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher",
                             "--companion-preview-start-dispatch", "--companion-preview-long-reply"])
        let composer = element(app, "companion-composer")
        XCTAssertTrue(composer.waitForExistence(timeout: 15))
        focus(composer, in: app)
        composer.typeText("Keep my rotating draft")
        defer { XCUIDevice.shared.orientation = .portrait }
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            XCUIDevice.shared.orientation = orientation
            let landscape = orientation.isLandscape
            XCTAssertTrue(waitFor(app, NSPredicate { _, _ in
                (app.frame.width > app.frame.height) == landscape
            }, timeout: 10), "The window completes its rotation")
            XCTAssertTrue(waitFor(composer, NSPredicate(format: "hittable == true"), timeout: 10))
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
            XCTAssertEqual(composer.value as? String, "Keep my rotating draft")
            XCTAssertTrue(composer.debugDescription.contains("Keyboard Focused"))
            XCTAssertLessThanOrEqual(composer.frame.maxY, app.keyboards.firstMatch.frame.minY + 1,
                                     "The editor remains above the keyboard after rotation")
        }
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        XCTAssertEqual(composer.value as? String, "Keep my rotating draft", "Background/return keeps the draft")
        if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { focus(composer, in: app) }
        XCTAssertLessThanOrEqual(composer.frame.maxY, app.keyboards.firstMatch.frame.minY + 1)
        transcriptPoint(app).tap()
        assertDismissed(app, draft: "Keep my rotating draft")
    }

    func testStreamingInAnOrdinaryChatKeepsEditingUntilTheUserDismisses() throws {
        let app = launchApp(["--companion-preview", "--companion-preview-reading", "--companion-preview-stream", "--companion-preview-long-reply", "--companion-preview-follow-trace"])
        let river = element(app, "agent-preview-studio-river")
        XCTAssertTrue(scrollUntilExists(river, in: app) && scrollTo(river, in: app))
        waitAndTap(river, until: element(app, "companion-composer"))
        let replies = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Streaming preview reply."))
        XCTAssertTrue(replies.firstMatch.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(replies.count, 1, "The live fixture must exercise more than one text slice")
        let composer = element(app, "companion-composer")
        let followAudit = app.scrollViews["companion-transcript"]
        let beforeKeyboard = followAudit.value as? String
        XCTAssertTrue(beforeKeyboard?.hasPrefix("Following: 1; pauses: ") == true,
                      "The opt-in follow audit must start while following")
        focus(composer, in: app); composer.typeText("Keep editing while streaming")
        let before = replies.allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(waitFor(replies.firstMatch, NSPredicate { _, _ in
            replies.allElementsBoundByIndex.map(\.label) != before
        }, timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        XCTAssertEqual(followAudit.value as? String, beforeKeyboard,
                       "Following must never pause across keyboard presentation, even if it recovers before this snapshot")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "Programmatic following must never dismiss the keyboard")
        XCTAssertEqual(composer.value as? String, "Keep editing while streaming")
        // Tap real selectable text, rather than the blank gutter used above.
        let transcript = app.scrollViews["companion-transcript"].frame.intersection(app.frame)
        let viewport = transcriptViewport(app)
        // The final slice, not merely an older visible fragment, must keep a full line readable at Latest.
        func newestNode(in node: XCUIElementSnapshot, matching predicate: (XCUIElementSnapshot) -> Bool) -> XCUIElementSnapshot? {
            for child in node.children.reversed() {
                if let match = newestNode(in: child, matching: predicate) { return match }
            }
            return predicate(node) ? node : nil
        }
        func newestTextFrame(in node: XCUIElementSnapshot) -> CGRect? {
            newestNode(in: node) { $0.elementType == .staticText && $0.label.contains("Streaming preview reply.") }?.frame
        }
        // A stream can create another rich-text slice between queries. Measure the latest text, tool and controls atomically.
        let snapshot = try app.snapshot()
        let live = newestTextFrame(in: snapshot)
        XCTContext.runActivity(named: "Streaming viewport \(viewport), keyboard \(app.keyboards.firstMatch.frame), transcript \(transcript)") { _ in }
        if live == nil { screenshot(app, "Stream viewport missing live text") }
        XCTAssertNotNil(live, "A streamed text fragment must be visible while typing")
        guard let live else { return }
        screenshot(app, "Streaming text while editing")
        let lineHeight = ceil(UIFont.preferredFont(forTextStyle: .body).lineHeight)
        let liveFrame = live
        let lastLine = CGRect(x: liveFrame.minX, y: liveFrame.maxY - lineHeight, width: liveFrame.width, height: lineHeight)
        XCTAssertTrue(pixelContains(viewport, lastLine), "The newest streamed line stays fully visible while following: \(lastLine) in \(viewport)")
        let newestItem = newestNode(in: snapshot) { $0.elementType == .button && $0.identifier.hasPrefix("companion-activity-tool:live-") }
        XCTAssertNotNil(newestItem, "The live fixture must also exercise a trailing tool card")
        if let newestItem {
            XCTAssertTrue(pixelContains(viewport, newestItem.frame), "The newest tool item stays visible above the composer")
            let disclosure = newestNode(in: newestItem) {
                $0.elementType == .image && ($0.identifier == "chevron.down" || $0.label == "chevron.down")
            }
            XCTAssertNotNil(disclosure)
            for id in ["companion-previous-message", "companion-next-message", "companion-latest"] {
                let jump = newestNode(in: snapshot) { $0.identifier == id }
                // #447 removes both arrows and hides Latest while following. Absence
                // guarantees that no floating hit target can cover the newest card.
                XCTAssertNil(jump, "Following has no transcript overlay controls")
                if let jump {
                    XCTAssertFalse(jump.frame.intersects(newestItem.frame), "Jump buttons must not cover the newest card's interactive target")
                    if let disclosure {
                        XCTAssertFalse(jump.frame.intersects(disclosure.frame), "The newest card's disclosure stays clear of jump buttons")
                    }
                }
            }
        }
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        XCTAssertEqual(composer.value as? String, "Keep editing while streaming")
        // Streaming can append a new slice between queries, making the earlier element index stale.
        guard let tapText = newestTextFrame(in: try app.snapshot()) else {
            XCTFail("The latest streamed text must still exist before tapping"); return
        }
        let tapLine = CGRect(x: tapText.minX, y: tapText.maxY - lineHeight, width: tapText.width, height: lineHeight)
        XCTAssertTrue(pixelContains(viewport, tapLine), "The current newest line stays fully visible before tapping")
        let point = CGPoint(x: tapLine.minX + min(12, tapLine.width / 2), y: tapLine.midY)
        XCTAssertTrue(viewport.contains(point) && tapText.contains(point))
        XCTAssertFalse(app.keyboards.firstMatch.frame.contains(point))
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
        assertDismissed(app, draft: "Keep editing while streaming")
        focus(composer, in: app); transcriptPoint(app).tap()
        assertDismissed(app, draft: "Keep editing while streaming")
        XCTAssertEqual(followAudit.value as? String, beforeKeyboard,
                       "Repeated keyboard presentation and dismissal must not add a transient follow pause")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(river.waitForExistence(timeout: 5))
        waitAndTap(river, until: composer)
        assertDismissed(app, draft: "Keep editing while streaming")
    }
    func testAssistiveDismissControlFitsTheComposerAndKeepsTheSlashWordClosed() {
        // This flag exercises the same button as VoiceOver/Switch Control without changing simulator settings.
        let app = launchApp(["--companion-preview", "--companion-preview-assistive-keyboard"])
        let river = element(app, "agent-preview-studio-river")
        XCTAssertTrue(scrollUntilExists(river, in: app) && scrollTo(river, in: app))
        let composer = element(app, "companion-composer")
        waitAndTap(river, until: composer)
        XCTAssertFalse(app.buttons["companion-dismiss-keyboard"].exists)
        focus(composer, in: app)
        composer.typeText("/r")
        let menu = element(app, "companion-slash-menu")
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        let dismiss = app.buttons["companion-dismiss-keyboard"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 5))
        XCTAssertEqual(dismiss.label, "Dismiss Keyboard")
        let interrupt = app.buttons["companion-interrupt"]
        XCTAssertEqual(interrupt.label, "Interrupt")
        let controls = app.buttons["companion-level-menu"]
        let attach = app.buttons["companion-attach"]
        let send = app.buttons["companion-send"]
        // The whole composer, slash menu included, fits between the navigation bar and the keyboard.
        let top = app.navigationBars.firstMatch.frame.maxY
        var bottom = app.keyboards.firstMatch.frame.minY
        let assistant = element(app, "SystemInputAssistantView")
        if assistant.exists { bottom = min(bottom, assistant.frame.minY) }
        let viewport = CGRect(x: app.frame.minX, y: top, width: app.frame.width, height: bottom - top)
        XCTAssertTrue(pixelContains(viewport, element(app, "companion-composer-region").frame), "The composer fits above the keyboard")
        for control in [controls, interrupt, attach, send, dismiss] {
            XCTAssertTrue(control.isHittable, "Every composer control remains reachable: \(control.label)")
            XCTAssertTrue(pixelContains(viewport, control.frame), "\(control.identifier): \(control.frame)")
            assertMinimumTarget(control, control.identifier)
            XCTAssertLessThanOrEqual(pixelAligned(composer.frame.maxY), pixelAligned(control.frame.minY), "The editor sits above its action row")
        }
        XCTAssertGreaterThanOrEqual(composer.frame.width, app.frame.width * 0.7,
                                    "The draft keeps the full text row with every control visible")
        XCTAssertLessThanOrEqual(pixelAligned(interrupt.frame.maxX), pixelAligned(send.frame.minX))
        XCTAssertLessThanOrEqual(pixelAligned(send.frame.minX - interrupt.frame.maxX), 16, "Interrupt sits beside Send")
        XCTAssertLessThanOrEqual(pixelAligned(send.frame.maxX), pixelAligned(dismiss.frame.minX))
        screenshot(app, "Assistive composer row with slash menu")
        dismiss.tap()
        assertDismissed(app, draft: "/r")
        XCTAssertTrue(menu.waitForNonExistence(timeout: 5))
        focus(composer, in: app)
        composer.typeText("e")
        XCTAssertFalse(menu.waitForExistence(timeout: 1), "Refocusing keeps the dismissed slash word closed")
        composer.typeText(" /")
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "A new slash word opens the menu")
    }

    func testInlineFileLinkOpensOnFirstTapWhileEditing() {
        let app = launchApp(["--companion-preview", "--companion-preview-settled-interactions"])
        let river = element(app, "agent-preview-studio-river")
        XCTAssertTrue(scrollUntilExists(river, in: app) && scrollTo(river, in: app))
        let composer = element(app, "companion-composer")
        waitAndTap(river, until: composer)
        let link = app.links["Conversation.swift"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        focus(composer, in: app)
        composer.typeText("Draft beside inline text")
        revealWhileEditing(link, composer: composer, in: app)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        link.tap()
        XCTAssertTrue(app.navigationBars["Conversation.swift"].waitForExistence(timeout: 10))
        let done = app.buttons["companion-preview-done"]
        waitAndTap(done, untilGone: done)
        XCTAssertTrue(waitFor(composer, NSPredicate(format: "value == %@", "Draft beside inline text"), timeout: 5))
    }

    func testTranscriptCardContentLinkAndCopyStillWorkWhileEditing() {
        let app = launchApp(["--companion-preview", "--companion-preview-keyboard-interactions"])
        let river = element(app, "agent-preview-studio-river")
        XCTAssertTrue(scrollUntilExists(river, in: app) && scrollTo(river, in: app))
        let composer = element(app, "companion-composer")
        waitAndTap(river, until: composer)
        let group = app.buttons["companion-activity-tool:keyboard-tool"]
        focus(composer, in: app); composer.typeText("Draft beside a file link")
        screenshot(app, "Transcript interactions while editing")
        revealWhileEditing(group, composer: composer, in: app)
        XCTAssertTrue(group.isHittable)
        group.tap()
        XCTAssertTrue(waitFor(group, NSPredicate(format: "value == %@", "Expanded"), timeout: 5), "Ending editing must not swallow a card's toggle")
        group.tap()
        XCTAssertTrue(waitFor(group, NSPredicate(format: "value == %@", "Collapsed"), timeout: 5))
        focus(composer, in: app)
        let link = app.buttons.matching(identifier: "companion-content-link")
            .matching(NSPredicate(format: "label == %@", "Sources/Companion/Conversation.swift")).firstMatch
        revealWhileEditing(link, composer: composer, in: app)
        XCTAssertTrue(link.isHittable)
        XCTAssertGreaterThan(link.frame.minY, element(app, "companion-chat-header").frame.maxY)
        XCTAssertLessThan(link.frame.maxY, composer.frame.minY)
        link.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let done = app.buttons["companion-preview-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5), "Ending editing must not swallow the content link")
        done.tap()
        XCTAssertTrue(waitFor(composer, NSPredicate(format: "value == %@", "Draft beside a file link"), timeout: 5))
        // A long press still belongs to the message's selection/context menu.
        focus(composer, in: app)
        // Copy the final message, which remains above the composer on a phone
        // after the keyboard reduces the viewport.
        let message = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Open ")).firstMatch
        revealWhileEditing(message, composer: composer, in: app)
        XCTAssertTrue(message.isHittable)
        message.press(forDuration: 1.2)
        let copy = app.menuItems["Copy message"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5)); copy.tap()
        XCTAssertTrue(waitFor(composer, NSPredicate(format: "value == %@", "Draft beside a file link"), timeout: 5))
    }
}
