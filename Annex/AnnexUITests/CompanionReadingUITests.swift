import XCTest
import UIKit

@MainActor final class CompanionReadingUITests: ReliableUITestCase {
    private func openRiver(_ app: XCUIApplication) {
        let home = app.buttons.matching(NSPredicate(format: "label == %@", "Home")).firstMatch
        if home.exists && !home.isSelected { home.tap() }
        let river = element(app, "agent-preview-studio-river")
        XCTAssertTrue(scrollUntilExists(river, in: app) && scrollTo(river, in: app))
        waitAndTap(river, until: element(app, "companion-composer"))
    }
    private func marker(_ app: XCUIApplication, _ number: Int) -> XCUIElement { app.staticTexts["Reading marker \(number)."] }

    private func transcriptViewport(_ app: XCUIApplication) -> CGRect {
        // The scroll view's AX bounds can stay unchanged as the landscape keyboard
        // moves its content. Measure the unobscured window between the real bars.
        let top = app.navigationBars.firstMatch.frame.maxY
        let bottom = element(app, "companion-composer-region").frame.minY
        let window = app.frame
        return CGRect(x: window.minX, y: top, width: window.width, height: max(0, bottom - top))
    }

    private struct ReadingRestoreFrames {
        let anchor: CGRect
        let viewport: CGRect
        let keyboard: CGRect?

        func isClose(to other: Self) -> Bool {
            func close(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
                abs(lhs.minX - rhs.minX) <= 0.5 && abs(lhs.minY - rhs.minY) <= 0.5
                    && abs(lhs.width - rhs.width) <= 0.5 && abs(lhs.height - rhs.height) <= 0.5
            }
            guard close(anchor, other.anchor), close(viewport, other.viewport) else { return false }
            switch (keyboard, other.keyboard) {
            case (nil, nil): return true
            case let (lhs?, rhs?): return close(lhs, rhs)
            default: return false
            }
        }
    }

    func testReadingRestorationFramesIgnoreNoiseButDetectMovement() {
        let anchor = CGRect(x: 20, y: 209.6666666666582, width: 200, height: 22)
        let viewport = CGRect(x: 0, y: 120, width: 393, height: 400)
        let keyboard = CGRect(x: 0, y: 520, width: 393, height: 280)
        let reference = ReadingRestoreFrames(anchor: anchor, viewport: viewport, keyboard: keyboard)
        var noisyAnchor = anchor
        noisyAnchor.origin.y = 209.66666666666183
        XCTAssertTrue(reference.isClose(to: .init(anchor: noisyAnchor, viewport: viewport, keyboard: keyboard)))
        XCTAssertTrue(reference.isClose(to: .init(anchor: anchor.offsetBy(dx: 0.5, dy: -0.5),
                                                  viewport: viewport, keyboard: keyboard)))
        for delta in [
            CGRect(x: 0.51, y: 0, width: 0, height: 0),
            CGRect(x: 0, y: 0.51, width: 0, height: 0),
            CGRect(x: 0, y: 0, width: 0.51, height: 0),
            CGRect(x: 0, y: 0, width: 0, height: 0.51),
        ] {
            let moved = CGRect(x: anchor.minX + delta.minX, y: anchor.minY + delta.minY,
                               width: anchor.width + delta.width, height: anchor.height + delta.height)
            XCTAssertFalse(reference.isClose(to: .init(anchor: moved, viewport: viewport, keyboard: keyboard)))
        }
        XCTAssertFalse(reference.isClose(to: .init(anchor: anchor, viewport: viewport.offsetBy(dx: 0, dy: 1), keyboard: keyboard)))
        XCTAssertFalse(reference.isClose(to: .init(anchor: anchor, viewport: viewport, keyboard: keyboard.offsetBy(dx: 0, dy: 1))))
        XCTAssertFalse(reference.isClose(to: .init(anchor: anchor, viewport: viewport, keyboard: nil)))
        let hiddenKeyboard = ReadingRestoreFrames(anchor: anchor, viewport: viewport, keyboard: nil)
        XCTAssertTrue(hiddenKeyboard.isClose(to: hiddenKeyboard))
        XCTAssertFalse(hiddenKeyboard.isClose(to: reference))
    }

    /// Existence precedes the asynchronous bookmark restore. Observe public frames for
    /// longer than its two-second budget; never wait for the expected bookmark itself.
    /// A settled wrong position must still fail the unchanged six-point assertion.
    private func waitForReadingRestoration(_ anchor: XCUIElement, in app: XCUIApplication, context: String,
                                           file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let start = ProcessInfo.processInfo.systemUptime
        let timeout: TimeInterval = 8
        let stableInterval: TimeInterval = 2.25
        var stableSince: TimeInterval?
        var stableFrames: ReadingRestoreFrames?
        var samples: [String] = []
        defer {
            let trace = XCTAttachment(string: samples.joined(separator: "\n"))
            trace.name = "\(context) restoration frame timeline"
            trace.lifetime = .keepAlways
            add(trace)
            capture(app, "\(context) restoration readiness")
        }
        while ProcessInfo.processInfo.systemUptime - start < timeout {
            checkTimeLeft("waiting for \(context) reading restoration", file: file, line: line)
            let exists = anchor.exists
            let frame = exists ? anchor.frame : .zero
            let viewport = transcriptViewport(app)
            let keyboard = app.keyboards.firstMatch
            let keyboardFrame = keyboard.exists ? keyboard.frame : nil
            let now = ProcessInfo.processInfo.systemUptime
            let current = ReadingRestoreFrames(anchor: frame, viewport: viewport, keyboard: keyboardFrame)
            let ready = exists && !frame.isEmpty && !viewport.isEmpty
            // Compare against the window's reference so small real steps cannot accumulate as stable.
            let matches = stableFrames.map { current.isClose(to: $0) } ?? false
            if !ready || !matches {
                stableSince = ready ? now : nil
                stableFrames = ready ? current : nil
            }
            samples.append("t=\(now - start) exists=\(exists) anchor=\(frame) viewport=\(viewport) keyboard=\(String(describing: keyboardFrame)) stableFor=\(stableSince.map { now - $0 } ?? 0)")
            if now - start < timeout, let stableSince, now - stableSince >= stableInterval {
                samples.append("settled t=\(now - start)")
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        samples.append("timed out without stable public frames")
        XCTFail("\(context): reading entry, viewport and keyboard must settle within \(timeout)s", file: file, line: line)
        return false
    }

    /// Real transcript gestures replace setup through the arrows removed by #447.
    private func dragTranscript(_ app: XCUIApplication, by distance: CGFloat) {
        let viewport = gestureViewport(app)
        let distance = min(abs(distance), viewport.height * 0.8) * (distance < 0 ? -1 : 1)
        let from = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: viewport.midX, dy: viewport.midY - distance / 2))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: distance)),
                   withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    private func gestureViewport(_ app: XCUIApplication) -> CGRect {
        var viewport = transcriptViewport(app)
        // The pinned request tray precedes the composer inside this footer. Starting
        // a gesture there does not scroll the transcript. Existing assertion bounds
        // remain unchanged; only setup gestures use this measured hit region.
        let footer = element(app, "companion-grant-footer-scroll")
        if footer.exists { viewport.size.height = max(0, min(viewport.maxY, footer.frame.minY) - viewport.minY) }
        XCTAssertGreaterThan(viewport.height, 44)
        return viewport
    }

    private func revealInTranscript(_ target: XCUIElement, in app: XCUIApplication, towardEarlier: Bool) {
        for _ in 0..<40 {
            checkTimeLeft("revealing the reading entry")
            let viewport = gestureViewport(app)
            if target.exists && target.isHittable && target.frame.minY >= viewport.minY && target.frame.minY < viewport.maxY - 40 { return }
            dragTranscript(app, by: viewport.height * (towardEarlier ? 0.65 : -0.65))
        }
        capture(app, "Reading setup did not reveal the entry")
        XCTFail("The reading entry must be reachable through transcript gestures")
    }

    private func assertFollowing(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue((app.scrollViews["companion-transcript"].value as? String)?.hasPrefix("Following: 1; pauses: ") == true,
                      "The true bottom must keep following", file: file, line: line)
        XCTAssertFalse(app.pausedChatNavigation.exists, file: file, line: line)
    }

    private func assertNewestLineVisible(_ app: XCUIApplication, state: String) {
        let end = app.staticTexts["End of the long reply."]
        let viewport = transcriptViewport(app)
        capture(app, state)
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "\(state) hierarchy"; hierarchy.lifetime = .keepAlways; add(hierarchy)
        XCTAssertTrue(end.exists)
        XCTAssertTrue(pixelContains(viewport, end.frame), "\(state): newest line \(end.frame) must fit in viewport \(viewport)")
        XCTAssertFalse(app.pausedChatNavigation.exists, "A viewport resize must not pause following")
    }

    func testRotationKeepsNewestLineInsideViewportWhileFollowing() {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-dispatch", "--companion-preview-dispatcher-controls",
                             "--companion-preview-context-window", "--companion-preview-long-reply", "--companion-preview-follow-trace"], attempts: 1)
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        let composer = element(app, "companion-composer")
        XCTAssertTrue(composer.waitForExistence(timeout: 15))
        assertNewestLineVisible(app, state: "Portrait tail")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width > app.frame.height }, timeout: 5))
        assertNewestLineVisible(app, state: "Rotated landscape tail")
        openSoftwareKeyboard(composer, in: app)
        composer.typeText("Rotation draft")
        assertNewestLineVisible(app, state: "Rotated landscape editing tail")
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.height > app.frame.width }, timeout: 5))
        assertNewestLineVisible(app, state: "Rotated portrait editing tail")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width > app.frame.height }, timeout: 5))
        assertNewestLineVisible(app, state: "Rotated landscape with keyboard already open")
        XCTAssertEqual(composer.value as? String, "Rotation draft")
    }

    func testRotationPreservesAScrolledUpReader() {
        let app = launchApp(["--companion-preview", "--companion-preview-reading", "--companion-preview-follow-trace"], attempts: 1)
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        openRiver(app)
        let viewport = transcriptViewport(app)
        let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: viewport.minX + 8, dy: viewport.minY + 40))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: viewport.height / 2)),
                    withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertTrue(app.pausedChatNavigation.waitForExistence(timeout: 5))
        let markers = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Reading marker '")).allElementsBoundByIndex
        guard let candidate = markers.first(where: { pixelContains(transcriptViewport(app), $0.frame) }) else {
            XCTFail("The scrolled-up reader needs a visible marker"); return
        }
        let anchor = app.staticTexts[candidate.label]
        // Align the selected entry with a real drag so reflow in a preceding paragraph
        // cannot change the bookmark's within-entry offset across rotation.
        dragTranscript(app, by: transcriptViewport(app).minY - anchor.frame.minY)
        let distance = anchor.frame.minY - transcriptViewport(app).minY
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width > app.frame.height }, timeout: 5))
        capture(app, "Scrolled-up reader after landscape rotation")
        XCTAssertTrue(anchor.exists && pixelContains(transcriptViewport(app), anchor.frame))
        XCTAssertEqual(anchor.frame.minY - transcriptViewport(app).minY, distance, accuracy: 4)
        XCTAssertTrue(app.pausedChatNavigation.exists, "Rotation cannot reclaim a reader's viewport")
    }

    private func openSoftwareKeyboard(_ composer: XCUIElement, in app: XCUIApplication) {
        composer.tap()
        let keyboard = app.keyboards.firstMatch
        // An iPad can focus the field with only the compact input palette.
        // This geometry test needs the software keyboard's actual height.
        if !keyboard.waitForExistence(timeout: 2), app.buttons["Keyboard"].exists {
            app.buttons["Keyboard"].tap()
            let show = app.buttons["Show Keyboard"]
            XCTAssertTrue(show.waitForExistence(timeout: 3))
            show.tap()
        }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    }


    func testPointerWheelScrollPausesFollowingWhileStreaming() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Pointer events require iPadOS")
        let app = launchApp(["--companion-preview", "--companion-preview-reading", "--companion-preview-stream",
                             "--companion-preview-follow-trace"], attempts: 1)
        openRiver(app)
        let audit = app.scrollViews["companion-transcript"]
        XCTAssertTrue((audit.value as? String)?.hasPrefix("Following: 1; pauses: ") == true)
        audit.scroll(byDeltaX: 0, deltaY: -300)
        XCTAssertTrue(waitFor(audit, NSPredicate { _, _ in
            (audit.value as? String)?.hasPrefix("Following: 0; pauses: ") == true
        }, timeout: 5), "An indirect pointer scroll must pause following without a touch pan")
        let replies = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Streaming preview reply."))
        let before = replies.allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(waitFor(audit, NSPredicate { _, _ in
            replies.allElementsBoundByIndex.map(\.label) != before
        }, timeout: 5))
        XCTAssertTrue((audit.value as? String)?.hasPrefix("Following: 0; pauses: ") == true,
                      "Later chunks cannot reclaim a pointer reader's position")
    }

    func testMomentumAfterAShortUpwardPanKeepsFollowingPaused() {
        let app = launchApp(["--companion-preview", "--companion-preview-reading", "--companion-preview-stream",
                             "--companion-preview-follow-trace"], attempts: 1)
        openRiver(app)
        let audit = app.scrollViews["companion-transcript"]
        XCTAssertTrue((audit.value as? String)?.hasPrefix("Following: 1; pauses: ") == true)
        let viewport = transcriptViewport(app)
        let start = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: viewport.minX + 8, dy: viewport.midY))
        start.press(forDuration: 0.01, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 40)),
                    withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(waitFor(audit, NSPredicate { _, _ in
            (audit.value as? String)?.contains("decelerated: 1") == true
        }, timeout: 5), "The gesture must actually enter deceleration, not merely perform a held drag")
        XCTAssertTrue((audit.value as? String)?.hasPrefix("Following: 0; pauses: ") == true)
        let replies = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Streaming preview reply."))
        let before = replies.allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(waitFor(audit, NSPredicate { _, _ in
            replies.allElementsBoundByIndex.map(\.label) != before
        }, timeout: 5))
        XCTAssertTrue((audit.value as? String)?.hasPrefix("Following: 0; pauses: ") == true,
                      "Streaming after momentum cannot resume following")
    }

    func testNativeScrollToTopSticksWithAndWithoutStreaming() {
        for streaming in [false, true] {
            let app = launchApp(["--companion-preview", "--companion-preview-reading", "--companion-preview-follow-trace"] + (streaming ? ["--companion-preview-stream"] : []))
            openRiver(app)
            let earlier = app.buttons["companion-show-earlier"], latest = app.pausedChatNavigation
            XCTAssertTrue(earlier.waitForExistence(timeout: 5))
            XCTAssertFalse(latest.exists)
            let live = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Streaming preview reply.")).firstMatch
            if streaming { XCTAssertTrue(live.waitForExistence(timeout: 5)) }
            let before = streaming ? live.label : ""
            // Exactly one native tap: no drag or second tap can rescue a failed jump.
            tapChatStatusBar(in: app)
            XCTAssertTrue(earlier.wait(for: \.isHittable, toEqual: true, timeout: 5), "Native top must finish (streaming: \(streaming))")
            XCTAssertTrue(latest.waitForExistence(timeout: 5))
            let y = earlier.frame.minY
            if streaming {
                XCTAssertTrue(waitFor(live, NSPredicate(format: "label != %@", before), timeout: 5), "The stream must continue while reading")
            }
            RunLoop.current.run(until: Date().addingTimeInterval(2))
            XCTAssertTrue(earlier.isHittable, "Later chunks must not pull the reader back down")
            XCTAssertEqual(earlier.frame.minY, y, accuracy: 1)
            XCTAssertTrue(latest.exists)
            capture(app, "Native top remains with streaming \(streaming)")
        }
    }

    func testStreamingKeepsFollowingWhenNobodyScrolls() {
        let app = launchApp(["--companion-preview", "--companion-preview-reading", "--companion-preview-follow-trace", "--companion-preview-stream"])
        // Streaming begins before navigation. Cross the first four-second tool
        // run deliberately: history replacement can discard live-0 on a slow launch.
        RunLoop.current.run(until: Date().addingTimeInterval(4.2))
        openRiver(app)
        let live = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Streaming preview reply.")).firstMatch
        XCTAssertTrue(live.waitForExistence(timeout: 5))
        let activities = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "companion-activity-tool:live-"))
        XCTAssertTrue(activities.firstMatch.waitForExistence(timeout: 5))
        guard let lastActivity = activities.allElementsBoundByIndex.last else {
            XCTFail("The stream must supply a final activity row"); return
        }
        // Keep this identity while its count changes; a bound-by-index query
        // could switch rows when another tool run is appended.
        let activity = app.buttons[lastActivity.identifier]
        let initialHeight = live.frame.height, initialActivity = activity.label
        // The reply must gain height while routine tools update their collapsed
        // summary. No gesture or Latest tap may keep the final row in view.
        XCTAssertTrue(waitFor(live, NSPredicate { _, _ in live.frame.height > initialHeight }, timeout: 15))
        XCTAssertTrue(waitFor(activity, NSPredicate(format: "label != %@", initialActivity), timeout: 5))
        XCTAssertTrue(activity.isHittable)
        XCTAssertGreaterThanOrEqual(activity.frame.minY, element(app, "companion-chat-header").frame.maxY)
        XCTAssertLessThanOrEqual(activity.frame.maxY, element(app, "companion-composer").frame.minY)
        XCTAssertFalse(app.pausedChatNavigation.exists, "Growth without scrolling must keep following")
        capture(app, "Streaming continues following with no scroll")
    }

    func testUserPositionedReplyStaysWhileStreaming() {
        let app = launchApp(["--companion-preview", "--companion-preview-reading", "--companion-preview-stream", "--companion-preview-long-reply", "--companion-preview-follow-trace"])
        openRiver(app)
        let replies = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Streaming preview reply."))
        XCTAssertTrue(replies.firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.pausedChatNavigation.exists)
        let before = replies.allElementsBoundByIndex.map(\.label)
        let first = replies.firstMatch
        revealInTranscript(first, in: app, towardEarlier: true)
        XCTAssertTrue(app.pausedChatNavigation.waitForExistence(timeout: 5))
        XCTAssertTrue(first.isHittable, "The reader puts the reply's first text slice on screen")
        let y = first.frame.minY
        XCTAssertTrue(waitFor(first, NSPredicate { _, _ in replies.allElementsBoundByIndex.map(\.label) != before }, timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        XCTAssertTrue(first.isHittable)
        XCTAssertEqual(first.frame.minY, y, accuracy: 1, "Later chunks cannot undo the reader's position")
        XCTAssertTrue(app.pausedChatNavigation.exists)
        capture(app, "User-positioned reply stays under streaming")
    }

    func testHistoryPrependStreamingKeyboardAndReturnKeepTheReadingEntry() {
        let app = launchApp(["--companion-preview", "--companion-preview-reading", "--companion-preview-follow-trace", "--companion-preview-stream"], allowance: 360)
        openRiver(app)
        let latest = app.pausedChatNavigation
        XCTAssertTrue(waitFor(latest, NSPredicate(format: "exists == false"), timeout: 5), "Opening at the latest hides the indicator")
        XCTAssertLessThan(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Reading marker '")).count, 40, "The reading fixture uses a small window")
        let earlier = app.buttons["companion-show-earlier"]
        XCTAssertTrue(earlier.waitForExistence(timeout: 10))
        let composer = element(app, "companion-composer")
        let header = element(app, "companion-chat-header")
        // This test prepares a reading position by dragging. Native status-bar
        // scrolling has its own on/off regression above.
        for _ in 0..<8 {
            checkTimeLeft("moving to the earlier-history control")
            if earlier.isHittable && earlier.frame.minY >= header.frame.maxY && earlier.frame.maxY <= composer.frame.minY { break }
            let top = header.frame.maxY + 20
            let bottom = composer.frame.minY - 40
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: top + 20))
            let distance = min(420, bottom - top - 40)
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)), withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        XCTAssertTrue(earlier.isHittable)
        XCTAssertGreaterThanOrEqual(earlier.frame.minY, header.frame.maxY)
        XCTAssertLessThanOrEqual(earlier.frame.maxY, composer.frame.minY)
        let visibleMarkers = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Reading marker '")).allElementsBoundByIndex
        guard let candidate = visibleMarkers.first(where: { $0.frame.minY > 150 && $0.frame.maxY < 500 }) else {
            XCTFail("A reading entry must intersect the viewport"); return
        }
        // A bound-by-index query changes identity when history is prepended. Re-query the same marker by label.
        let anchor = app.staticTexts[candidate.label]
        let before = anchor.frame.minY
        earlier.tap()
        XCTAssertTrue(waitFor(anchor, NSPredicate(format: "exists == true"), timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        XCTAssertEqual(anchor.frame.minY, before, accuracy: 4, "Prepending history preserves the visible entry's pixel offset")
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        XCTAssertEqual(anchor.frame.minY, before, accuracy: 4, "Streaming later content must not pull the reader down")

        openSoftwareKeyboard(composer, in: app)
        XCTAssertEqual(anchor.frame.minY, before, accuracy: 6, "Opening the keyboard keeps the reading anchor")
        let returned = anchor.frame.minY
        // This base hides the tab bar inside a chat; #211 supplies direct tab switching separately.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        // iPad exposes these as top buttons outside a UITabBar.
        app.buttons.matching(NSPredicate(format: "label == %@", "Search")).firstMatch.tap()
        app.buttons.matching(NSPredicate(format: "label == %@", "Home")).firstMatch.tap()
        openRiver(app)
        guard waitForReadingRestoration(anchor, in: app, context: "Tab return") else { return }
        XCTAssertEqual(anchor.frame.minY, returned, accuracy: 6, "Tab return preserves the reader's place")

        app.navigationBars.buttons.element(boundBy: 0).tap()
        openRiver(app)
        guard waitForReadingRestoration(anchor, in: app, context: "Chat reopen") else { return }
        XCTAssertEqual(anchor.frame.minY, returned, accuracy: 6, "Leaving and reopening restores the entry bookmark")
        navigateToChatEnd(app)
        XCTAssertFalse(latest.exists, "Returning to the true bottom resumes following")
        openSoftwareKeyboard(composer, in: app)
        XCTAssertFalse(latest.exists, "Keyboard and safe area changes at the bottom cannot leave a stale indicator")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Reading controls above the composer"; shot.lifetime = .keepAlways; add(shot)
    }

    /// Older messages come a page at a time as you scroll up, past the page the chat opened with.
    func testScrollingUpLoadsEarlierPagesInline() {
        let app = launchApp(["--companion-preview", "--companion-preview-reading", "--companion-preview-earlier-pages", "--companion-preview-follow-trace"], allowance: 360)
        openRiver(app)
        let composer = element(app, "companion-composer"), header = element(app, "companion-chat-header")
        XCTAssertTrue(app.staticTexts["Paged marker 60."].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Paged marker 45."].exists, "The chat opens on its latest page")
        func drag(_ distance: CGFloat) {
            let top = header.frame.maxY + 40
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: top))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: min(distance, composer.frame.minY - top - 40))),
                        withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        let oldest = app.staticTexts["Paged marker 1."]
        for _ in 0..<40 {
            checkTimeLeft("scrolling up through the earlier pages")
            if oldest.exists && oldest.isHittable { break }
            drag(420)
        }
        XCTAssertTrue(oldest.isHittable, "Scrolling alone reaches the first message")
        XCTAssertTrue(app.pausedChatNavigation.exists, "Loading earlier pages never returns to the latest message")
        XCTAssertFalse(app.buttons["companion-show-earlier"].exists)
        XCTAssertFalse(app.buttons["companion-load-earlier"].exists, "Nothing is before the first message")
        XCTAssertFalse(app.buttons["Read earlier messages in archive"].exists)
        let y = oldest.frame.minY
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(oldest.frame.minY, y, accuracy: 1)
        capture(app, "First message reached by scrolling")
    }

    func testLatestClearsAfterTinyUpScrollBounceAndKeyboardLayout() {
        let app = launchApp(["--companion-preview", "--companion-preview-reading", "--companion-preview-follow-trace"])
        openRiver(app)
        let latest = app.pausedChatNavigation
        XCTAssertTrue(waitFor(latest, NSPredicate(format: "exists == false"), timeout: 5))
        let point = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        point.press(forDuration: 0.05, thenDragTo: point.withOffset(CGVector(dx: 0, dy: 24)), withVelocity: XCUIGestureVelocity(rawValue: 40), thenHoldForDuration: 0.1)
        XCTAssertTrue(latest.waitForExistence(timeout: 5), "A real tiny upscroll pauses following, even near the bottom")
        capture(app, "Latest offered after a slow tiny upscroll")
        // A paused reader may remain inside the 16pt near-bottom band. A downward return/bounce must clear it.
        point.press(forDuration: 0.05, thenDragTo: point.withOffset(CGVector(dx: 0, dy: -40)), withVelocity: .slow, thenHoldForDuration: 0.1)
        XCTAssertTrue(waitFor(latest, NSPredicate(format: "exists == false"), timeout: 5), "Returning to bottom clears Latest")
        openSoftwareKeyboard(element(app, "companion-composer"), in: app)
        XCTAssertTrue(waitFor(latest, NSPredicate(format: "exists == false"), timeout: 5), "Keyboard resizing at bottom cannot latch Latest")
        capture(app, "Latest hidden at the actual bottom with keyboard open")
    }

    func testFailedOutputFoldsButErrorStatusStaysVisible() {
        let app = launchApp(["--companion-preview", "--companion-preview-reading", "--companion-preview-follow-trace"])
        openRiver(app)
        let status = element(app, "companion-tool-status-reading-failure")
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        XCTAssertEqual(status.label, "Failed (exit 2)")
        XCTAssertTrue(element(app, "companion-subagent-reading-helper").label.contains("Helper activity"), "Streamed helper text has its own identity")
        let output = element(app, "companion-tool-output-reading-failure")
        XCTAssertFalse(output.exists, "A huge failed output starts folded")
        XCTAssertTrue(element(app, "companion-tool-preview-reading-failure").label.contains("Preview error: build failed"))
        let toggle = app.buttons["companion-tool-toggle-reading-failure"]
        XCTAssertTrue(bringTranscriptRowIntoView(toggle, in: app))
        toggle.tap()
        XCTAssertTrue(output.exists)
        toggle.tap()
        XCTAssertFalse(output.exists)
        XCTAssertTrue(status.exists && status.label.contains("Failed"), "The failure remains outside the output fold")
        capture(app, "Failed tool status remains visible with folded output")
    }

    func testHelperRepliesAreInlineWhileToolsStayFoldedAndStatusesStayCompact() {
        let app = launchApp(["--companion-preview", "--companion-preview-helper-messages"])
        openRiver(app)
        let part = element(app, "companion-routed-helper-report-0")
        XCTAssertTrue(part.waitForExistence(timeout: 10))
        XCTAssertEqual(part.label, "Cedar: The transcript fix is ready for review.")
        XCTAssertFalse(app.buttons["companion-activity-routed:helper-report:0"].exists)
        XCTAssertFalse(app.buttons["companion-routed-helper-report-0"].exists, "A short reply needs no expansion control")
        for id in ["helper-read", "helper-check"] {
            let tools = app.buttons["companion-activity-tool:\(id)"]
            XCTAssertTrue(tools.exists)
            XCTAssertEqual(tools.value as? String, "Collapsed")
            XCTAssertTrue(tools.label.contains("1 tool call"))
            XCTAssertFalse(tools.label.contains("message"))
        }
        let status = element(app, "companion-routed-helper-status-0")
        XCTAssertEqual(status.label, "Clubhouse: A helper has started its task.")
        XCTAssertTrue((status.value as? String ?? "").contains("Steered into the running turn"), "Delivery metadata remains accessible")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Steered into the running turn")).firstMatch.exists, "Clubhouse status has no delivery caption clutter")
        let lifecycle = element(app, "companion-notice-notice:subagent-preview")
        XCTAssertTrue(lifecycle.exists)
        XCTAssertLessThan(status.frame.height, 80, "Status text uses a compact caption, without a message bubble")
        XCTAssertLessThan(lifecycle.frame.height, 30)
        XCTAssertFalse(app.buttons["companion-previous-message"].exists)
        XCTAssertFalse(app.buttons["companion-next-message"].exists)
        XCTAssertFalse(app.pausedChatNavigation.exists, "The replacement is hidden at the actual bottom")
        capture(app, "Inline helper reply with compact Clubhouse statuses")
    }

    func testLatestIsAbsentAtActualBottomWithoutPausingFollowing() {
        let app = launchApp(["--companion-preview", "--companion-preview-header-fixture", "--companion-preview-follow-trace"], attempts: 1)
        let down = app.pausedChatNavigation
        let final = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Reading marker 18.")).firstMatch
        XCTAssertTrue(waitFor(final, NSPredicate { _, _ in
            final.exists && self.pixelContains(self.transcriptViewport(app), final.frame)
        }, timeout: 10))
        XCTAssertFalse(down.exists, "#447 shows Latest only away from the bottom")
        assertFollowing(app)
        let y = final.frame.minY
        capture(app, "At actual bottom without a floating control")
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        assertFollowing(app)
        XCTAssertEqual(final.frame.minY, y, accuracy: 1)
        capture(app, "At actual bottom remains stationary and following")
    }

    func testLatestArrivesGeometricallyWithoutAnIncomingUpdate() {
        let app = launchApp(["--companion-preview", "--companion-preview-header-fixture",
                             "--companion-header-held-tail", "--companion-preview-follow-trace"], attempts: 1)
        let down = app.pausedChatNavigation
        let final = app.staticTexts["Held final row."]
        XCTAssertTrue(final.waitForExistence(timeout: 10))
        let point = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: app.frame.midX, dy: transcriptViewport(app).midY))
        point.press(forDuration: 0.05, thenDragTo: point.withOffset(CGVector(dx: 0, dy: 250)),
                    withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertTrue(app.pausedChatNavigation.waitForExistence(timeout: 5))
        XCTAssertTrue(waitFor(down, NSPredicate(format: "label == %@", "Latest"), timeout: 5))
        XCTAssertFalse(pixelContains(transcriptViewport(app), final.frame))
        capture(app, "Latest before stationary tap")
        down.tap()
        XCTAssertTrue(waitFor(final, NSPredicate { _, _ in
            final.exists && self.pixelContains(self.transcriptViewport(app), final.frame)
        }, timeout: 5), "The tap must bring the entire final row into view before any incoming update")
        assertFollowing(app)
        capture(app, "Latest immediate stationary arrival")
        waitAndTap(app.buttons["header-fixture-menu"], until: app.buttons["header-fixture-append"], attempts: 1)
        app.buttons["header-fixture-append"].tap()
        let incoming = app.staticTexts["Held incoming tail."]
        XCTAssertTrue(waitFor(incoming, NSPredicate { _, _ in
            incoming.exists && self.pixelContains(self.transcriptViewport(app), incoming.frame)
        }, timeout: 5))
        assertFollowing(app)
        capture(app, "Latest follows explicitly released update")
    }

    func testLastReplyLabelMatchesTheActualStationaryAction() {
        let app = launchApp(["--companion-preview", "--companion-preview-long-reply",
                             "--companion-preview-follow-trace"], attempts: 1)
        openRiver(app)
        let down = app.pausedChatNavigation
        tapChatStatusBar(in: app)
        XCTAssertTrue(app.pausedChatNavigation.waitForExistence(timeout: 5))
        let start = app.staticTexts["Start of the long reply."]
        revealInTranscript(start, in: app, towardEarlier: false)
        XCTAssertTrue(start.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let final = app.staticTexts["Edit Docs/Companion.md"]
        XCTAssertFalse(pixelContains(transcriptViewport(app), final.frame))
        XCTAssertTrue(waitFor(down, NSPredicate(format: "label == %@", "Latest"), timeout: 5),
                      "VoiceOver must announce the same end destination that the tap activates")
        capture(app, "Last reply announces Latest before tap")
        down.tap()
        XCTAssertTrue(waitFor(final, NSPredicate { _, _ in
            final.exists && self.pixelContains(self.transcriptViewport(app), final.frame)
        }, timeout: 5))
        capture(app, "Last reply Latest action arrives")
    }

    func testLatestIsOneCenteredActionAndReachesStreamingTail() {
        let app = launchApp(["--companion-preview", "--companion-preview-reading", "--companion-preview-stream", "--companion-preview-long-reply",
                             "--companion-preview-follow-trace"], attempts: 1)
        openRiver(app)
        let replies = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Streaming preview reply."))
        let live = replies.firstMatch
        XCTAssertTrue(live.waitForExistence(timeout: 5))
        let latest = app.pausedChatNavigation
        let down = app.pausedChatNavigation
        dragTranscript(app, by: transcriptViewport(app).height * 0.65)
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
        XCTAssertEqual(down.label, "Latest")
        capture(app, "Streaming reader has one centered Latest pill")
        XCTAssertEqual(app.buttons.matching(identifier: "companion-latest").count, 1)
        XCTAssertFalse(app.buttons["companion-previous-message"].exists)
        XCTAssertFalse(app.buttons["companion-next-message"].exists)
        assertMinimumTarget(latest, "Latest")
        XCTAssertEqual(latest.frame.midX, app.frame.midX, accuracy: 1)
        let viewport = CGRect(x: app.frame.minX, y: app.navigationBars.firstMatch.frame.maxY, width: app.frame.width,
                              height: element(app, "companion-composer-region").frame.minY - app.navigationBars.firstMatch.frame.maxY)
        XCTAssertTrue(pixelContains(viewport, latest.frame))
        XCTAssertFalse(latest.frame.intersects(element(app, "companion-composer-region").frame), "The pill cannot cover composer targets")
        // Exactly one tap crosses all remaining replies, including unrealised rows.
        down.tap()
        XCTAssertTrue(latest.waitForNonExistence(timeout: 5), "Latest reaches the true bottom and resumes following")
        let before = replies.allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(waitFor(live, NSPredicate { _, _ in replies.allElementsBoundByIndex.map(\.label) != before }, timeout: 5))
        let activities = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "companion-activity-tool:live-"))
        guard let last = activities.allElementsBoundByIndex.last else { return XCTFail("Streaming needs a final activity row") }
        XCTAssertTrue(pixelContains(viewport, last.frame), "The complete last row stays above the composer while streaming")
        XCTAssertFalse(latest.exists)
        capture(app, "Latest follows the streaming tail")
    }

    func testLongPressOnSettledMessageSelectsAndCopiesWhileStreaming() {
        let app = launchApp(["--companion-preview", "--companion-preview-reading", "--companion-preview-stream"], attempts: 1)
        openRiver(app)
        let viewport = transcriptViewport(app)
        let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: viewport.minX + 8, dy: viewport.minY + 40))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: viewport.height * 0.55)),
                    withVelocity: .slow, thenHoldForDuration: 0.2)
        let markers = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Reading marker '")).allElementsBoundByIndex
        guard let settledMarker = markers.first(where: { pixelContains(transcriptViewport(app), $0.frame) && $0.isHittable }) else {
            return XCTFail("Expected a visible hittable settled Reading marker while streaming")
        }
        let expectedPrefix = String(settledMarker.label.prefix(20))
        UIPasteboard.general.string = "SENTINEL_BEFORE_COPY"
        let copyAction = app.menuItems["Copy message"]
        var appeared = false
        var attemptsUsed = 0
        for attempt in 1...3 {
            attemptsUsed = attempt
            settledMarker.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.9)
            if copyAction.waitForExistence(timeout: 3) {
                appeared = true
                break
            }
        }
        XCTContext.runActivity(named: "Copy message menu appeared=\(appeared) after \(attemptsUsed) long-press attempt(s)") { _ in }
        NSLog("SETTLED_COPY_LONG_PRESS appeared=%d attempts=%d", appeared ? 1 : 0, attemptsUsed)
        XCTAssertTrue(appeared, "Long-pressing a settled message while a reply streams must present the Copy message edit menu")
        copyAction.tap()
        XCTAssertTrue(copyAction.waitForNonExistence(timeout: 3), "Copy message edit menu must dismiss after tapping")
        // Verify pasteboard contents by pasting inside the same app (avoids the cross-process iOS paste prompt).
        let composer = element(app, "companion-composer")
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        openSoftwareKeyboard(composer, in: app)
        let pasteItem = app.menuItems["Paste"]
        _ = pasteItem.waitForExistence(timeout: 1)
        waitAndTap(composer, until: pasteItem, timeout: 3, "The composer offers Paste after Copy message")
        pasteItem.tap()
        XCTAssertTrue(waitFor(composer, NSPredicate(format: "value CONTAINS %@", expectedPrefix), timeout: 5),
                      "Tapping Copy message on a settled row while streaming must copy the settled message text to the pasteboard")
    }

    func testSettledRowRealTapsOpenImageLinkDisclosureAndRetryFailedSend() {
        let app = launchApp(["--companion-preview", "--companion-preview-settled-interactions"], attempts: 1)
        openRiver(app)

        // 1. Real tap on a settled image opens the preview sheet.
        let imageButton = app.buttons.matching(identifier: "companion-message-image").firstMatch
        XCTAssertTrue(imageButton.waitForExistence(timeout: 10), "Settled image button must exist")
        XCTAssertTrue(bringTranscriptRowIntoView(imageButton, in: app))
        imageButton.tap()
        let done = app.buttons["companion-preview-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5), "Tapping a settled image must open the preview sheet")
        XCTAssertTrue(app.scrollViews["Image you sent"].waitForExistence(timeout: 5), "Preview sheet must display the settled image")
        waitAndTap(done, untilGone: done)

        // 2. Real tap on a settled local-file link opens the file preview sheet.
        let link = app.links["Conversation.swift"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 5), "Settled link must exist")
        XCTAssertTrue(bringTranscriptRowIntoView(link, in: app))
        link.tap()
        XCTAssertTrue(app.navigationBars["Conversation.swift"].waitForExistence(timeout: 10),
                      "Tapping a settled file link must open the file preview sheet")
        waitAndTap(done, untilGone: done)

        // 3. Real tap on a settled disclosure toggles output open and closed again.
        let toggle = app.buttons["companion-tool-toggle-settled-disclosure"]
        let output = element(app, "companion-tool-output-settled-disclosure")
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertFalse(output.exists, "Settled failed tool output starts folded")
        XCTAssertTrue(bringTranscriptRowIntoView(toggle, in: app))
        toggle.tap()
        XCTAssertTrue(output.waitForExistence(timeout: 5), "First tap on settled disclosure must expand output")
        toggle.tap()
        XCTAssertTrue(output.waitForNonExistence(timeout: 5), "Second tap on settled disclosure must fold output again")

        // 4. Real tap on "Try sending again" on a settled failed user message retries through CompanionStore.
        let retry = app.buttons["Try sending again"].firstMatch
        XCTAssertTrue(retry.waitForExistence(timeout: 5), "Settled failed user message must show Try sending again")
        XCTAssertTrue(bringTranscriptRowIntoView(retry, in: app))
        retry.tap()
        XCTAssertTrue(app.staticTexts["Preview only. Pair a desktop to send messages."].waitForExistence(timeout: 10),
                      "Tapping Try sending again on a settled failed user message must execute retry and update delivery status")
    }
}
