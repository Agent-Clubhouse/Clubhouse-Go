import XCTest

/// Voice calls (#1024) against the DEBUG fake broker and peer (`--voice-mock`): no computer, key or audio.
/// The preview Dispatcher's composer offers the mic; the scripted call talks back, then raises an approval for River.
@MainActor
final class CompanionVoiceUITests: ReliableUITestCase {
    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-dispatch", "--voice-mock"] + extra, attempts: 1)
        XCTAssertTrue(element(app, "voice-mic").waitForExistence(timeout: 15), "The Dispatcher composer offers the mic with the setting on")
        return app
    }

    func testLandscapeApprovalKeepsReplyAndActionsVisible() {
        let app = launch(["--voice-mock-accepted"])
        XCUIDevice.shared.orientation = .landscapeRight
        defer { XCUIDevice.shared.orientation = .portrait }
        element(app, "voice-mic").tap()
        XCTAssertTrue(element(app, "voice-approval-allow").waitForExistence(timeout: 10))
        let copies = app.staticTexts.matching(NSPredicate(format: "label == %@", "The build agent is on step 3 of 5. Tests are next."))
        XCTAssertEqual(copies.count, 1)
        XCTAssertTrue(copies.firstMatch.isHittable)
        for id in ["voice-approval-allow", "voice-approval-deny", "voice-end"] {
            let button = element(app, id)
            assertMinimumTarget(button, id)
            XCTAssertTrue(button.isHittable, id)
        }
        element(app, "voice-end").tap()
    }

    func testCallFlowStaysLiveThroughATapApprovalAndANetworkSwitch() {
        let app = launch()
        element(app, "voice-mic").tap()

        // One-time disclosure first; nothing has started.
        let start = element(app, "voice-disclosure-continue")
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()

        let status = element(app, "voice-call-status")
        XCTAssertTrue(waitFor(status, NSPredicate(format: "label CONTAINS 'Live'"), timeout: 10))
        XCTAssertTrue(element(app, "voice-avatar").exists)
        XCTAssertTrue(app.staticTexts["The build agent is on step 3 of 5. Tests are next."].waitForExistence(timeout: 5))
        for id in ["voice-mute", "voice-route", "voice-end"] { assertMinimumTarget(element(app, id), id) }

        // Mid-call approval: a tap-only card by the avatar; the call is not paused or ended.
        let allow = element(app, "voice-approval-allow")
        XCTAssertTrue(allow.waitForExistence(timeout: 10))
        assertMinimumTarget(allow, "Allow")
        let copies = app.staticTexts.matching(NSPredicate(format: "label == %@", "The build agent is on step 3 of 5. Tests are next."))
        XCTAssertEqual(copies.count, 1, "Only one accessible copy of the pending reply")
        let reply = copies.firstMatch
        XCTAssertTrue(reply.isHittable, "The latest reply stays visible while approval is pending")
        assertMinimumTarget(element(app, "voice-approval-deny"), "Deny")
        assertMinimumTarget(element(app, "voice-end"), "End call")
        XCTAssertTrue(element(app, "voice-end").isHittable)
        XCTAssertTrue(status.label.contains("Live"))
        allow.tap()
        XCTAssertTrue(element(app, "voice-approval-card").waitForNonExistence(timeout: 10), "The answered card goes away")
        XCTAssertTrue(status.label.contains("Live"), "Answering doesn't touch the call")
        XCTAssertTrue(element(app, "voice-end").isHittable)

        // Network switch: Reconnecting…, then live again on the same screen.
        element(app, "voice-switch-network").tap()
        XCTAssertTrue(waitFor(status, NSPredicate(format: "label CONTAINS 'Live'"), timeout: 10))

        // Mute only disables the mic: the call stays live and the same session carries on.
        let session = element(app, "voice-debug-session").label
        element(app, "voice-mute").tap()
        XCTAssertTrue(waitFor(status, NSPredicate(format: "label CONTAINS 'Muted'"), timeout: 5))
        XCTAssertEqual(element(app, "voice-mute").value as? String, "Muted")
        XCTAssertFalse(element(app, "voice-finished-message").exists, "Mute doesn't hang up")
        XCTAssertEqual(element(app, "voice-debug-session").label, session)
        element(app, "voice-mute").tap()
        XCTAssertEqual(element(app, "voice-mute").value as? String, "Not muted")

        // One End tears the call down and goes straight back to the chat (#1070): no "Call ended" screen, no
        // Close, no forced after-call card. The live transcript is gone; the computer keeps it for the chat.
        element(app, "voice-end").tap()
        XCTAssertTrue(element(app, "voice-mic").waitForExistence(timeout: 5), "Back in the Dispatcher chat after one End")
        XCTAssertTrue(element(app, "voice-mic").isHittable)
        XCTAssertFalse(element(app, "voice-finished-message").exists, "No post-call screen")
        XCTAssertFalse(element(app, "voice-close").exists, "No second tap needed")
        XCTAssertFalse(element(app, "voice-end").exists)
        XCTAssertFalse(element(app, "voice-return-pill").exists, "The ended call leaves no return capsule")
        XCTAssertFalse(app.staticTexts["The build agent is on step 3 of 5. Tests are next."].exists, "No live transcript after the call")
    }

    func testMinimizeKeepsTheCallAndTheReturnBarBringsItBack() {
        let app = launch(["--voice-mock-accepted"])
        element(app, "voice-mic").tap()
        XCTAssertTrue(waitFor(element(app, "voice-call-status"), NSPredicate(format: "label CONTAINS 'Live'"), timeout: 10))
        XCTAssertEqual(element(app, "voice-minimize").label, "Minimize", "The control says the call goes on (#1046)")
        element(app, "voice-minimize").tap()
        let back = element(app, "voice-return")
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        assertMinimumTarget(back, "Return to call")
        back.tap()
        XCTAssertTrue(waitFor(element(app, "voice-call-status"), NSPredicate(format: "label CONTAINS 'Live'"), timeout: 5))
        // Minimize again, then End from the capsule: the call ends once and nothing is presented over the app (#1070).
        element(app, "voice-minimize").tap()
        let end = element(app, "voice-return-end")
        XCTAssertTrue(end.waitForExistence(timeout: 5))
        assertMinimumTarget(end, "End call")
        end.tap()
        XCTAssertTrue(element(app, "voice-return-pill").waitForNonExistence(timeout: 5))
        XCTAssertFalse(element(app, "voice-finished-message").exists, "No post-call screen after a minimized End")
        XCTAssertFalse(element(app, "voice-call-status").exists)
        XCTAssertTrue(element(app, "voice-mic").isHittable, "Still on the previous view")
    }

    /// Leaving the call screen never ends the call: Minimize, move around the app, then return to the SAME session.
    func testNavigatingAwayAndReturningKeepsTheSameSession() {
        let app = launch(["--voice-mock-accepted"])
        element(app, "voice-mic").tap()
        let status = element(app, "voice-call-status")
        XCTAssertTrue(waitFor(status, NSPredicate(format: "label CONTAINS 'Live'"), timeout: 10))
        let session = element(app, "voice-debug-session")
        XCTAssertTrue(session.waitForExistence(timeout: 5))
        let before = session.label
        XCTAssertFalse(before.isEmpty)

        element(app, "voice-minimize").tap()
        let back = element(app, "voice-return")
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        // Move around the app while the call runs behind the return bar.
        let tabs = app.tabBars.buttons
        if tabs.count > 1 {
            tabs.element(boundBy: tabs.count - 1).tap()
            XCTAssertTrue(back.waitForExistence(timeout: 5), "The return bar stays while navigating")
            tabs.element(boundBy: 0).tap()
        }
        XCTAssertTrue(back.isHittable)
        back.tap()
        XCTAssertTrue(waitFor(status, NSPredicate(format: "label CONTAINS 'Live'"), timeout: 5))
        XCTAssertEqual(element(app, "voice-debug-session").label, before, "Same session after returning")
        XCTAssertFalse(element(app, "voice-finished-message").exists)
        element(app, "voice-end").tap()
    }

    // MARK: Pinned stage (#1043) and following new text (#1059)

    private func text(_ app: XCUIApplication, containing value: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", value)).firstMatch
    }

    /// Streams many long replies and samples the stage's frame throughout: it must stay within 1 pt.
    private func assertStagePinnedWhileStreaming(_ extra: [String], landscape: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let app = launch(["--voice-mock-accepted", "--voice-mock-stream"] + extra)
        if landscape { XCUIDevice.shared.orientation = .landscapeRight }
        defer { XCUIDevice.shared.orientation = .portrait }
        element(app, "voice-mic").tap()
        let stage = element(app, "voice-avatar")
        XCTAssertTrue(stage.waitForExistence(timeout: 10), file: file, line: line)
        // First content follows with no gesture.
        let first = text(app, containing: "Line 1:")
        XCTAssertTrue(first.waitForExistence(timeout: 10), file: file, line: line)
        let start = stage.frame
        var worst: CGFloat = 0, samples = 0
        let done = text(app, containing: "Stream done.")
        let deadline = Date().addingTimeInterval(60)
        while !done.exists, Date() < deadline {
            let frame = stage.frame
            worst = max(worst, abs(frame.minX - start.minX), abs(frame.minY - start.minY),
                        abs(frame.width - start.width), abs(frame.height - start.height))
            samples += 1
            // Every query holds the app's main thread. Back to back on a hosted runner, they kept the reply from streaming.
            Thread.sleep(forTimeInterval: 0.5)
        }
        let attachment = XCTAttachment(string: "stage=\(start) samples=\(samples) worst=\(worst)")
        attachment.lifetime = .keepAlways; add(attachment)
        XCTAssertTrue(done.exists, "The stream finished", file: file, line: line)
        XCTAssertGreaterThan(samples, 5, file: file, line: line)
        XCTAssertLessThanOrEqual(worst, 1, "The stage stays within 1 pt while text streams", file: file, line: line)
        XCTAssertTrue(waitFor(done, NSPredicate(format: "isHittable == true"), timeout: 5), "The latest text is followed into view", file: file, line: line)
        for id in ["voice-mute", "voice-route", "voice-end"] {
            assertMinimumTarget(element(app, id), id, file: file, line: line)
            XCTAssertTrue(element(app, id).isHittable, id, file: file, line: line)
        }
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Pinned stage after streaming"; shot.lifetime = .keepAlways; add(shot)
        element(app, "voice-end").tap()
    }

    func testStreamingKeepsTheStagePinnedPortrait() { assertStagePinnedWhileStreaming([], landscape: false) }
    func testStreamingKeepsTheStagePinnedLandscape() { assertStagePinnedWhileStreaming([], landscape: true) }
    func testStreamingKeepsTheStagePinnedAtAccessibilitySizes() {
        assertStagePinnedWhileStreaming(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"], landscape: false)
    }

    /// Scrolling up pauses following and keeps the reading position; back at the bottom, following resumes.
    /// The full transcript stays one tap away and the call carries on.
    func testScrollingUpPausesFollowingAndTheBottomResumesIt() {
        let app = launch(["--voice-mock-accepted", "--voice-mock-stream"])
        element(app, "voice-mic").tap()
        XCTAssertTrue(text(app, containing: "Line 3:").waitForExistence(timeout: 15))
        // The scroll view itself: "voice-transcript" also tags each line, and the first line scrolls offscreen.
        let transcript = app.scrollViews.containing(.any, identifier: "voice-transcript").firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 5))
        let stage = element(app, "voice-avatar").frame
        // The stream keeps adding long replies, so how far back Line 1 sits depends on when the swipes start: swipe
        // until it is on screen (bounded) instead of a fixed count that a busy simulator can outrun.
        let anchor = text(app, containing: "Line 1:")
        for _ in 0..<8 {
            if anchor.exists && anchor.isHittable { break }
            transcript.swipeDown(velocity: .fast)
        }
        XCTAssertTrue(waitFor(anchor, NSPredicate(format: "isHittable == true"), timeout: 5), "Scrolled back to the first line")
        let held = anchor.frame
        // More text arrives while the person reads: their place holds. Wait for a line that isn't there yet.
        guard let next = (4...15).lazy.map({ self.text(app, containing: "Line \($0):") }).first(where: { !$0.exists }) else {
            return XCTFail("The reply must still be streaming while the person reads")
        }
        XCTAssertTrue(next.waitForExistence(timeout: 15))
        XCTAssertLessThanOrEqual(abs(anchor.frame.minY - held.minY), 1, "Reading position holds while following is paused")
        XCTAssertLessThanOrEqual(abs(element(app, "voice-avatar").frame.minY - stage.minY), 1)
        // Full transcript, one tap away; the call carries on.
        element(app, "voice-full-transcript").tap()
        XCTAssertTrue(element(app, "voice-full-transcript-sheet").waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertTrue(waitFor(element(app, "voice-call-status"), NSPredicate(format: "label CONTAINS 'Live'"), timeout: 5))
        // Back to the bottom: following resumes and the stream's last line comes into view by itself.
        for _ in 0..<6 { transcript.swipeUp(velocity: .fast) }
        let done = text(app, containing: "Stream done.")
        XCTAssertTrue(done.waitForExistence(timeout: 60))
        XCTAssertTrue(waitFor(done, NSPredicate(format: "isHittable == true"), timeout: 5), "Following resumed at the bottom")
        element(app, "voice-end").tap()
    }

    func testBrokerErrorsAreReadable() {
        for (code, text) in [("voice_off", "Voice is off on your computer"), ("404", "Update Clubhouse on your computer"),
                             ("rate_limited", "Too many calls")] {
            let app = launch(["--voice-mock-accepted", "--voice-mock-error=\(code)"])
            element(app, "voice-mic").tap()
            let message = element(app, "voice-finished-message")
            XCTAssertTrue(waitFor(message, NSPredicate(format: "label CONTAINS %@", text), timeout: 10), code)
            element(app, "voice-close").tap()
            app.terminate()
        }
    }
}
