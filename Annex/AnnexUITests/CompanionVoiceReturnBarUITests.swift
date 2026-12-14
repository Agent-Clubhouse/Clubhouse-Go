import XCTest

@MainActor final class CompanionVoiceReturnBarUITests: ReliableUITestCase {
    private func item(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }
    private func clear(_ app: XCUIApplication, _ control: XCUIElement, _ name: String) {
        let pill = item(app, "voice-return-pill")
        XCTAssertTrue(pill.waitForExistence(timeout: 5))
        XCTAssertFalse(pill.frame.intersects(control.frame), "Return pill must not cover \(name): pill=\(pill.frame), control=\(control.frame)")
        XCTAssertTrue(control.isHittable, "\(name) remains tappable")
        if let bar = app.tabBars.allElementsBoundByIndex.first(where: { $0.isHittable }) {
            XCTAssertFalse(pill.frame.intersects(bar.frame), "Tab bar remains unobstructed")
            XCTAssertLessThanOrEqual(pill.frame.maxY, bar.frame.minY + 0.5, "Pill stays above the tab bar")
        }
        for nav in app.navigationBars.allElementsBoundByIndex where nav.isHittable {
            XCTAssertFalse(pill.frame.intersects(nav.frame), "Pill stays out of navigation chrome")
        }
    }
    private func assertComposerClear(_ app: XCUIApplication, screen: String, expectsMic: Bool, landscape: Bool) {
        let pill = item(app, "voice-return-pill")
        XCTAssertTrue(pill.waitForExistence(timeout: 5), "\(screen): return pill exists")
        let composerRegion = item(app, "companion-composer-region")
        XCTAssertTrue(composerRegion.waitForExistence(timeout: 5), "\(screen): composer region exists")
        XCTAssertFalse(pill.frame.intersects(composerRegion.frame), "\(screen): return pill must not overlap composer region: pill=\(pill.frame), composerRegion=\(composerRegion.frame)")
        // Stacked below the composer when it fits; beside it in true landscape or when stacking would overflow (#1041).
        let below = pill.frame.minY >= composerRegion.frame.maxY - 0.5
        let beside = pill.frame.minX >= composerRegion.frame.maxX - 0.5
        XCTAssertTrue(below || beside, "\(screen): return pill must sit below or beside the composer region: pill=\(pill.frame), composerRegion=\(composerRegion.frame)")
        if landscape { XCTAssertTrue(beside, "\(screen): true landscape keeps the capsule beside the composer") }
        let composer = item(app, "companion-composer")
        XCTAssertTrue(composer.waitForExistence(timeout: 5), "\(screen): composer exists")
        XCTAssertFalse(pill.frame.intersects(composer.frame), "\(screen): return pill must not overlap composer text field: pill=\(pill.frame), composer=\(composer.frame)")
        XCTAssertTrue(composer.isHittable, "\(screen): composer remains hittable")
        var micDescription = "none"
        if expectsMic {
            let mic = item(app, "voice-mic")
            XCTAssertTrue(mic.waitForExistence(timeout: 5), "\(screen): voice-mic exists")
            XCTAssertFalse(pill.frame.intersects(mic.frame), "\(screen): return pill must not overlap voice-mic: pill=\(pill.frame), mic=\(mic.frame)")
            XCTAssertTrue(mic.isHittable, "\(screen): voice-mic remains hittable")
            micDescription = "\(mic.frame)"
        }
        print("RETURN_BAR_COMPOSER screen=\(screen) landscape=\(landscape) pill=\(pill.frame) composerRegion=\(composerRegion.frame) composer=\(composer.frame) mic=\(micDescription)")
    }
    /// The content strip between navigation and the capsule/composer, 8 points clear of each.
    private func contentRegion(_ app: XCUIApplication) -> CGRect {
        let transcript = app.scrollViews["companion-transcript"]
        var top = app.navigationBars.firstMatch.frame.maxY + 8
        var bottom = item(app, "voice-return-pill").frame.minY - 8
        let composer = item(app, "companion-composer-region")
        if composer.exists { bottom = min(bottom, composer.frame.minY - 8) }
        if transcript.exists {
            top = max(top, transcript.frame.minY)
            let footer = item(app, "companion-grant-footer-scroll")
            if footer.exists { bottom = min(bottom, footer.frame.minY) }
        }
        return CGRect(x: app.frame.minX + 12, y: top, width: app.frame.width - 24, height: max(0, bottom - top))
    }
    /// Pan only the visible content between navigation and the capsule/composer. A whole-app
    /// swipe can start on the capsule or native tab bar in landscape and never reach the list.
    /// Searching pans flick to cover distance. Once a target that must be fully visible exists,
    /// pan slowly by the remaining distance: a flick carries the list well past a short landscape
    /// viewport and bounces either side of it (#1041).
    /// In a chat, pans start inside the transcript: a banner above it or the footer over it doesn't
    /// scroll it. The strip can be short, so the finger carries on past it. Pans keep to the left of
    /// the Latest button, which can fill the strip, and a target is reached when enough of it shows (#1066).
    /// `forTap` asks for enough of a row inside the strip to tap: a hittable row can still have its centre on the capsule.
    private func reach(_ target: XCUIElement, in app: XCUIApplication, fullTarget: Bool = false, towardEnd: Bool = true, forTap: Bool = false) -> Bool {
        var clear = CGRect.zero
        let transcript = app.scrollViews["companion-transcript"]
        func reached() -> Bool {
            clear = contentRegion(app)
            if forTap || (transcript.exists && !fullTarget) {
                return target.exists && target.frame.intersection(clear).height >= min(target.frame.height, 24)
            }
            return target.exists && target.isHittable && (!fullTarget || clear.contains(target.frame))
        }
        for _ in 0..<12 {
            if reached() { return true }
            guard clear.height > 24 else { XCTFail("No content gesture region clear of the capsule/composer: \(clear)"); return false }
            // Remaining content travel: positive pans toward the end of the list.
            let remaining = target.exists ? target.frame.midY - clear.midY : (towardEnd ? clear.height : -clear.height)
            let bounded = target.exists && (fullTarget || forTap || transcript.exists)
            let down = bounded ? remaining < 0 : (target.exists ? target.frame.minY < clear.minY : !towardEnd)
            // The extra 10 points cover the pan recognizer's slop.
            let travel = transcript.exists ? max(120, clear.height - 16) : clear.height - 16
            let distance = bounded ? min(max(abs(remaining) + 10, 24), travel) : travel
            let from = down ? clear.minY + 8 : clear.maxY - 8
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let x = transcript.exists ? clear.minX + 188 : clear.midX
            let start = origin.withOffset(CGVector(dx: x, dy: from))
            let end = origin.withOffset(CGVector(dx: x, dy: down ? from + distance : from - distance))
            if transcript.exists { print("REACH_PAN target=\(target.exists ? target.frame : .zero) clear=\(clear) from=(\(x), \(from)) distance=\(distance) down=\(down)") }
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: bounded ? .slow : .default, thenHoldForDuration: bounded ? 0.3 : 0.1)
        }
        return reached()
    }
    /// `tap()` aims at the row's centre, which in a short landscape window can be on the return capsule and reopen
    /// the call (#1041). Tap the middle of the part of the row that `reach(forTap:)` brought into the content strip.
    private func tapClear(_ row: XCUIElement, in app: XCUIApplication) {
        let visible = row.frame.intersection(contentRegion(app))
        let point = CGPoint(x: visible.midX, y: visible.midY)
        let pill = item(app, "voice-return-pill").frame
        XCTAssertFalse(pill.insetBy(dx: -8, dy: -8).contains(point), "Tap stays clear of the return capsule: point=\(point), pill=\(pill)")
        for bar in app.tabBars.allElementsBoundByIndex where bar.isHittable {
            XCTAssertFalse(bar.frame.contains(point), "Tap stays clear of the tab bar: point=\(point), bar=\(bar.frame)")
        }
        print("RETURN_BAR_TAP row=\(row.frame) pill=\(pill) point=\(point)")
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
    }
    private func exercise(largeLandscape: Bool) {
        defer { XCUIDevice.shared.orientation = .portrait }
        let flags = largeLandscape ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"] : []
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-dispatch", "--companion-preview-pinned-decisions", "--voice-mock", "--voice-mock-accepted"] + flags, attempts: 1)
        if largeLandscape {
            XCUIDevice.shared.orientation = .landscapeLeft
            XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width > app.frame.height }, timeout: 5), "Landscape must be established AFTER launch")
        }
        let mic = item(app, "voice-mic")
        XCTAssertTrue(mic.waitForExistence(timeout: 15)); mic.tap()
        XCTAssertTrue(waitFor(item(app, "voice-call-status"), NSPredicate(format: "label CONTAINS 'Live'"), timeout: 10))
        let session = item(app, "voice-debug-session").label
        let mute = item(app, "voice-mute").value as? String
        XCTAssertFalse(session.isEmpty)
        item(app, "voice-minimize").tap()
        XCTAssertTrue(item(app, "voice-return-pill").waitForExistence(timeout: 10))
        if largeLandscape { XCTAssertGreaterThan(app.frame.width, app.frame.height) }
        for id in ["voice-return", "voice-return-end"] {
            let target = item(app, id)
            XCTAssertGreaterThanOrEqual(target.frame.width, 44, "\(id) AX/hit width")
            XCTAssertGreaterThanOrEqual(target.frame.height, 44, "\(id) AX/hit height")
            XCTAssertTrue(target.isHittable)
            print("RETURN_BAR_AX landscape=\(largeLandscape) window=\(app.frame) id=\(id) frame=\(target.frame)")
        }
        let ax = XCTAttachment(string: app.debugDescription); ax.name = "Return capsule AX landscape=\(largeLandscape)"; ax.lifetime = .keepAlways; add(ax)
        let capsuleShot = XCTAttachment(screenshot: app.screenshot()); capsuleShot.name = "Return capsule landscape=\(largeLandscape)"; capsuleShot.lifetime = .keepAlways; add(capsuleShot)
        assertComposerClear(app, screen: "Dispatcher", expectsMic: true, landscape: largeLandscape)
        let close = item(app, "companion-dispatcher-close")
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        clear(app, close, "Close Dispatcher"); close.tap()
        let home = app.tabBars.buttons["Home"]
        XCTAssertTrue(home.waitForExistence(timeout: 10)); home.tap()
        let river = item(app, "agent-preview-studio-river")
        XCTAssertTrue(reach(river, in: app, forTap: true)); tapClear(river, in: app)
        let composer = item(app, "companion-composer")
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        assertComposerClear(app, screen: "River", expectsMic: false, landscape: largeLandscape)
        let riverAX = XCTAttachment(string: app.debugDescription); riverAX.name = "Return capsule River AX landscape=\(largeLandscape)"; riverAX.lifetime = .keepAlways; add(riverAX)
        let riverShot = XCTAttachment(screenshot: app.screenshot()); riverShot.name = "Return capsule River landscape=\(largeLandscape)"; riverShot.lifetime = .keepAlways; add(riverShot)
        let back = app.navigationBars.buttons.firstMatch
        clear(app, back, "Back"); back.tap()
        XCTAssertTrue(composer.waitForNonExistence(timeout: 10), "Back actually leaves the chat")
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5)); clear(app, settings, "Settings"); settings.tap()
        let dismiss = item(app, "settings-close")
        XCTAssertTrue(dismiss.waitForExistence(timeout: 10)); XCTAssertTrue(dismiss.isHittable); dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 10), "Sheet Dismiss actually works")
        expandCollapsedTabBarIfNeeded(in: app)
        let needs = app.tabBars.buttons["Needs you"]
        clear(app, needs, "Needs you tab"); needs.tap()
        XCTAssertTrue(app.navigationBars["Needs you"].waitForExistence(timeout: 10))
        let allow = app.buttons["attention-allow-agent:preview-studio:clubhouse:river"]
        XCTAssertTrue(app.staticTexts["Run xcodebuild"].waitForExistence(timeout: 10))
        let footer = app.staticTexts["Its requests show up when it reconnects."]
        XCTAssertTrue(reach(footer, in: app, fullTarget: true), "The end of the list scrolls clear of the capsule")
        XCTAssertTrue(reach(allow, in: app, fullTarget: true, towardEnd: false))
        clear(app, allow, "approval Allow")
        print("RETURN_BAR_DECISION landscape=\(largeLandscape) allow=\(allow.frame) pill=\(item(app, "voice-return-pill").frame)")
        allow.tap()
        XCTAssertTrue(app.staticTexts["Run xcodebuild"].waitForNonExistence(timeout: 10), "Allow resolves the first fake-host request")
        let deny = app.buttons["attention-deny-agent:preview-studio:clubhouse:river"]
        XCTAssertTrue(app.staticTexts["Edit Docs/Companion.md"].waitForExistence(timeout: 10))
        XCTAssertTrue(reach(deny, in: app, fullTarget: true)); clear(app, deny, "approval Deny")
        print("RETURN_BAR_DECISION landscape=\(largeLandscape) deny=\(deny.frame) pill=\(item(app, "voice-return-pill").frame)")
        deny.tap()
        XCTAssertTrue(app.staticTexts["Edit Docs/Companion.md"].waitForNonExistence(timeout: 10), "Deny resolves the second request")
        expandCollapsedTabBarIfNeeded(in: app)
        app.tabBars.buttons["Home"].tap()
        XCTAssertTrue(reach(river, in: app, forTap: true)); tapClear(river, in: app)
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        for receipt in ["Synthetic decision: approval-1 / allow-once", "Synthetic decision: approval-2 / reject-once-2"] {
            let received = app.staticTexts[receipt]
            XCTAssertTrue(reach(received, in: app, towardEnd: false), "Exact fake-host decision receipt: \(receipt)")
        }
        let returning = item(app, "voice-return")
        XCTAssertTrue(returning.waitForExistence(timeout: 5)); returning.tap()
        XCTAssertTrue(waitFor(item(app, "voice-call-status"), NSPredicate(format: "label CONTAINS 'Live'"), timeout: 10))
        XCTAssertEqual(item(app, "voice-debug-session").label, session, "Same call/session after all navigation and decisions")
        XCTAssertEqual(item(app, "voice-mute").value as? String, mute, "Navigation does not mute or end the call")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Return to same call"; shot.lifetime = .keepAlways; add(shot)
        item(app, "voice-minimize").tap()
        XCTAssertTrue(item(app, "voice-return-end").waitForExistence(timeout: 5))
        item(app, "voice-return-end").tap()
        XCTAssertTrue(item(app, "voice-return-pill").waitForNonExistence(timeout: 5), "Ended call leaves no active pill")
        XCTAssertFalse(item(app, "voice-finished-message").exists, "One End returns to the previous view with no post-call screen (#1070)")
        XCTAssertFalse(item(app, "voice-call-status").exists)
    }
    func testMinimizedCallDoesNotBlockNavigationSheetsOrNeedsYou() { exercise(largeLandscape: false) }
    func testLargeLandscapeMinimizedCallDoesNotBlockNavigation() { exercise(largeLandscape: true) }
}
