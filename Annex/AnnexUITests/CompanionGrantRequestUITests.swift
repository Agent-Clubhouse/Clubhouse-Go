import XCTest

/// Clubhouse grant requests in Needs you and chat (Go #337, #357): the desktop's lines, full call arguments, the agent's
/// reason, and only the answers each request takes. The preview accepts these answers so the rows can go.
@MainActor final class CompanionGrantRequestUITests: ReliableUITestCase {
    private let callSummary = "Wants to run remove_device, which needs: Manage devices on the app."
    private let askSummary = "Asks for Change app settings on the app."

    private func openNeedsYou() -> XCUIApplication {
        let app = launchApp(["--companion-preview", "--companion-preview-grant-requests"])
        let tab = app.tabBars.buttons["Needs you"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        waitAndTap(tab, until: app.navigationBars["Needs you"], timeout: 10)
        return app
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    private func button(_ identifier: String, _ label: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(identifier: identifier).matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    private func revealChatAnswer(_ answer: XCUIElement, in app: XCUIApplication) {
        openReviewIfNeeded(in: app)
        let reviewScroll = app.scrollViews["companion-grant-review-scroll"]
        let viewport = reviewScroll.exists
            ? reviewScroll
            : app.scrollViews.containing(.button, identifier: answer.identifier).firstMatch
        func visibleBounds() -> CGRect {
            var bounds = viewport.frame.intersection(app.frame)
            let inReview = app.buttons["companion-grant-review-close"].exists
            let navigation = inReview ? app.navigationBars["Review permission"] : app.navigationBars.firstMatch
            let top = max(bounds.minY, navigation.frame.maxY)
            bounds = CGRect(x: bounds.minX, y: top, width: bounds.width, height: max(0, bounds.maxY - top))
            if inReview { return bounds }
            let composer = app.descendants(matching: .any).matching(identifier: "companion-composer-region").firstMatch
            for footer in [composer, app.staticTexts["companion-chat-activity"]] where footer.exists {
                bounds.size.height = max(0, min(bounds.maxY, footer.frame.minY) - bounds.minY)
            }
            return bounds
        }
        for _ in 0..<6 {
            if answer.exists && answer.isHittable && (!viewport.exists || pixelContains(visibleBounds(), answer.frame)) { return }
            XCTAssertTrue(viewport.exists, "Long requests have their own scroll viewport")
            // Scroll views extend under safe-area bars; start the drag above the composer, not inside it.
            let bounds = visibleBounds()
            XCTAssertGreaterThan(bounds.height, 60)
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let start = origin.withOffset(CGVector(dx: bounds.midX, dy: bounds.minY + bounds.height * 0.8))
            let end = origin.withOffset(CGVector(dx: bounds.midX, dy: bounds.minY + bounds.height * 0.2))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        attach(app, "Grant request: unreachable chat answer")
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "Grant request chat hierarchy"; hierarchy.lifetime = .keepAlways; add(hierarchy)
        XCTAssertTrue(answer.isHittable && pixelContains(visibleBounds(), answer.frame),
                      "The complete answer button is reachable: answer \(answer.frame), viewport \(visibleBounds())")
    }

    private func openReviewIfNeeded(in app: XCUIApplication) {
        if app.buttons["companion-grant-review-close"].exists { return }
        let review = app.buttons["companion-grant-review"]
        if review.exists {
            XCTAssertTrue(review.isHittable)
            XCTAssertGreaterThanOrEqual(review.frame.minY, app.navigationBars.firstMatch.frame.maxY)
            assertMinimumTarget(review, "Review")
            waitAndTap(review, until: app.buttons["companion-grant-review-close"])
        }
    }

    private func closeReviewIfNeeded(in app: XCUIApplication) {
        let close = app.buttons["companion-grant-review-close"]
        if close.exists { waitAndTap(close, untilGone: close) }
    }

    func testAnswerInChatRemovesNeedsYouCardAndKeepsCLIApprovalSeparate() {
        let app = openNeedsYou()
        let call = app.staticTexts[callSummary]
        XCTAssertTrue(scrollUntilExists(call, in: app))
        let openChat = app.cells.containing(.staticText, identifier: callSummary).buttons["grant-request-open-chat"]
        XCTAssertTrue(scrollUntilExists(openChat, in: app) && scrollIntoClearArea(openChat, in: app))
        let card = app.descendants(matching: .any).matching(identifier: "companion-chat-grant-requests").firstMatch
        tapVisibleRow(openChat, in: app, until: card)

        XCTAssertTrue(app.navigationBars["River"].exists, "The request opens its own agent's chat")
        XCTAssertTrue(app.buttons["Deny"].exists, "The CLI approval remains its own pinned request")
        openReviewIfNeeded(in: app)
        XCTAssertTrue(app.staticTexts["Clubhouse permission request"].exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "grant-request-detail").firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "grant-request-arguments").firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "grant-request-reason").firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "grant-request-effect").firstMatch.exists)
        XCTAssertFalse(app.buttons["grant-request-open-chat"].exists, "Chat does not link to itself")
        let allow = button("grant-request-allow", "Allow once", in: app)
        revealChatAnswer(allow, in: app)
        attach(app, "Grant request: answer in chat")
        waitAndTap(allow, untilGone: allow)
        XCTAssertTrue(card.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Deny"].exists && app.buttons["Allow once"].exists, "Answering the grant does not answer the CLI approval")

        let back = app.navigationBars.buttons.firstMatch
        waitAndTap(back, until: app.navigationBars["Needs you"])
        XCTAssertFalse(call.exists, "The answered chat request is gone from Needs you")
        XCTAssertTrue(scrollUntilExists(app.staticTexts[askSummary], in: app), "The other agent's request still waits")
    }

    func testNeedsYouAnswerRemovesRequestFromPreviouslyOpenedChat() {
        let app = openNeedsYou()
        let ask = app.staticTexts[askSummary]
        XCTAssertTrue(scrollUntilExists(ask, in: app))
        let openChat = app.cells.containing(.staticText, identifier: askSummary).buttons["grant-request-open-chat"]
        XCTAssertTrue(scrollUntilExists(openChat, in: app) && scrollIntoClearArea(openChat, in: app))
        let card = app.descendants(matching: .any).matching(identifier: "companion-chat-grant-requests").firstMatch
        tapVisibleRow(openChat, in: app, until: card)
        XCTAssertTrue(app.navigationBars["Cedar"].exists)
        let allow = button("grant-request-allow", "Allow", in: app)
        revealChatAnswer(allow, in: app)
        XCTAssertFalse(button("grant-request-allow", "Allow once", in: app).exists)
        XCTAssertTrue(app.staticTexts["Allow adds this to its Clubhouse permissions, where you can remove it later."].exists)
        closeReviewIfNeeded(in: app)
        waitAndTap(app.navigationBars.buttons.firstMatch, until: app.navigationBars["Needs you"])
        XCTAssertTrue(scrollTo(allow, in: app))
        waitAndTap(allow, untilGone: ask)

        let search = app.tabBars.buttons["Search"]
        if !search.exists { waitAndTap(app.tabBars.buttons["Needs you"], until: search) }
        waitAndTap(search, until: app.navigationBars["Search"])
        let cedar = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-cedar").firstMatch
        XCTAssertTrue(scrollUntilExists(cedar, in: app) && scrollTo(cedar, in: app))
        waitAndTap(cedar, until: app.navigationBars["Cedar"])
        XCTAssertFalse(card.exists, "The Needs you answer is reflected when chat reopens")
        XCTAssertFalse(app.buttons["grant-request-allow"].exists)
    }

    func testDesktopUpdateInChatRequiresExplicitRestartMode() {
        desktopUpdateInChat(opensFromNeedsYou: false)
    }

    func testDispatcherGrantOpenChatSwitchesTabsAndShowsTheRequest() {
        desktopUpdateInChat(opensFromNeedsYou: true)
    }

    private func desktopUpdateInChat(opensFromNeedsYou: Bool) {
        let app = launchApp(["--companion-preview", "--companion-preview-app-update"])
        closeCompanionDispatcherIfPresented(in: app)
        let home = app.tabBars.buttons["Home"]
        XCTAssertTrue(home.waitForExistence(timeout: 15))
        waitAndTap(home, until: app.navigationBars["Clubhouse"])
        let indicator = app.buttons["app-update-preview-studio"]
        XCTAssertTrue(scrollTo(indicator, in: app))
        waitAndTap(indicator, until: app.navigationBars["Computer update"])
        app.buttons["app-update-request"].tap()
        XCTAssertTrue(app.staticTexts["app-update-working-agents"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        waitAndTap(app.tabBars.buttons["Needs you"], until: app.navigationBars["Needs you"])
        let summary = app.staticTexts["Update Clubhouse to 1.1.0"]
        XCTAssertTrue(scrollUntilExists(summary, in: app))
        let card = app.descendants(matching: .any).matching(identifier: "companion-chat-grant-requests").firstMatch
        if opensFromNeedsYou {
            let openChat = app.cells.containing(.staticText, identifier: "Update Clubhouse to 1.1.0").buttons["grant-request-open-chat"]
            XCTAssertTrue(scrollUntilExists(openChat, in: app) && scrollIntoClearArea(openChat, in: app))
            tapVisibleRow(openChat, in: app, until: card)
        } else {
            waitAndTap(app.buttons["companion-dispatcher-launch"], until: card)
        }
        XCTAssertTrue(app.buttons["companion-dispatcher-close"].exists)
        XCTAssertFalse(app.tabBars.firstMatch.isHittable)
        XCTAssertTrue(app.navigationBars["Dispatcher"].exists)

        openReviewIfNeeded(in: app)
        let reviewScroll = app.scrollViews["companion-grant-review-scroll"].firstMatch
        let scope: XCUIElement = reviewScroll.exists ? reviewScroll : app
        let allow = scope.buttons["app-update-restart-when-idle"].firstMatch
        revealChatAnswer(allow, in: app)
        XCTAssertTrue(scope.buttons["app-update-restart-now"].firstMatch.exists && scope.buttons["app-update-decline"].firstMatch.exists)
        XCTAssertTrue(scope.staticTexts["app-update-working-agents"].firstMatch.exists)
        XCTAssertFalse(scope.buttons["grant-request-allow"].firstMatch.exists, "Updates never offer a generic or lasting Allow")
        XCTAssertTrue(allow.isEnabled)
        attach(app, "Grant request: desktop update mode in chat")
        waitAndTap(allow, untilGone: allow)
        XCTAssertTrue(card.waitForNonExistence(timeout: 5))
        returnToNeedsYouAfterAnswer(in: app)
        XCTAssertFalse(summary.exists, "Answering the update in chat also clears its Needs you card")
    }

    private func returnToNeedsYouAfterAnswer(in app: XCUIApplication) {
        closeCompanionDispatcherIfPresented(in: app)
        let needsYou = app.tabBars.buttons["Needs you"]
        if !needsYou.exists {
            // The source tab may have minimized its bar before opening the Dispatcher.
            // Expand that real selected root control before requiring the destination tab.
            let selected = app.tabBars.buttons.matching(NSPredicate(format: "selected == true")).firstMatch
            guard selected.exists && selected.isSelected && selected.isHittable,
                  (selected.value as? String)?.contains("Collapsed") == true else {
                XCTFail("Needs you is absent without a hittable, selected, collapsed source tab")
                return
            }
            selected.tap()
        }
        XCTAssertTrue(needsYou.waitForExistence(timeout: 5), "The native bar must expose Needs you")
        XCTAssertTrue(needsYou.isHittable)
        // Require a real destination tap even if a navigation-bar query could already match.
        needsYou.tap()
        XCTAssertTrue(app.navigationBars["Needs you"].waitForExistence(timeout: 10))
    }

    func testAllowOnceAndDeclineAnswerGrantRequests() {
        let app = openNeedsYou()
        // A held call: the host's line, its arguments whole, the agent's reason, and Allow once or Decline.
        let call = app.staticTexts[callSummary]
        XCTAssertTrue(scrollUntilExists(call, in: app), "The held call is in Needs you")
        let detail = app.descendants(matching: .any).matching(identifier: "grant-request-detail").firstMatch
        XCTAssertTrue(detail.exists)
        XCTAssertTrue(detail.label.hasPrefix("Remove Travel iPad (tablet, in this network)."), "The host's plain-words line for the call")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "grant-request-arguments").firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Reason: You said the iPad was lost.")).firstMatch.exists)
        let allowOnce = button("grant-request-allow", "Allow once", in: app)
        XCTAssertTrue(scrollTo(allowOnce, in: app), "A call takes Allow once")
        XCTAssertTrue(app.staticTexts["Allow runs this one call when it tries again. Its permissions stay as they are."].exists)
        attach(app, "Grant request: held call")
        waitAndTap(allowOnce, untilGone: call, "Allow once answers the call and its row goes")

        // The agent asking for itself: a lasting Allow or Decline, never Allow once.
        let ask = app.staticTexts[askSummary]
        XCTAssertTrue(scrollUntilExists(ask, in: app) || scrollUntilExists(ask, in: app, up: false), "The request_grant ask is in Needs you")
        XCTAssertTrue(button("grant-request-allow", "Allow", in: app).exists, "A grant takes a lasting Allow")
        XCTAssertFalse(button("grant-request-allow", "Allow once", in: app).exists)
        XCTAssertTrue(app.staticTexts["Allow adds this to its Clubhouse permissions, where you can remove it later."].exists)
        attach(app, "Grant request: lasting ask")
        let decline = app.buttons.matching(identifier: "grant-request-decline").firstMatch
        XCTAssertTrue(scrollTo(decline, in: app))
        waitAndTap(decline, untilGone: ask, "Decline answers the ask and its row goes")
        XCTAssertFalse(app.buttons.matching(identifier: "grant-request-allow").firstMatch.exists, "No grant requests are left")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "grant-request-error").firstMatch.exists)
    }
}
