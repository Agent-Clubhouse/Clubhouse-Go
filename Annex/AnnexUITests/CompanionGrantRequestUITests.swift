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
        capture(app, "Grant request: unreachable chat answer")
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
        capture(app, "Grant request: answer in chat")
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
        capture(app, "Grant request: desktop update mode in chat")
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
        capture(app, "Grant request: held call")
        waitAndTap(allowOnce, untilGone: call, "Allow once answers the call and its row goes")

        // The agent asking for itself: a lasting Allow or Decline, never Allow once.
        let ask = app.staticTexts[askSummary]
        XCTAssertTrue(scrollUntilExists(ask, in: app) || scrollUntilExists(ask, in: app, up: false), "The request_grant ask is in Needs you")
        XCTAssertTrue(button("grant-request-allow", "Allow", in: app).exists, "A grant takes a lasting Allow")
        XCTAssertFalse(button("grant-request-allow", "Allow once", in: app).exists)
        XCTAssertTrue(app.staticTexts["Allow adds this to its Clubhouse permissions, where you can remove it later."].exists)
        capture(app, "Grant request: lasting ask")
        let decline = app.buttons.matching(identifier: "grant-request-decline").firstMatch
        XCTAssertTrue(scrollTo(decline, in: app))
        waitAndTap(decline, untilGone: ask, "Decline answers the ask and its row goes")
        XCTAssertFalse(app.buttons.matching(identifier: "grant-request-allow").firstMatch.exists, "No grant requests are left")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "grant-request-error").firstMatch.exists)
    }

    /// A repository import leads with the reason and the review in words. The request as sent stays closed until asked for.
    func testImportReviewKeepsRawDetailsClosedUntilAsked() {
        checkImportReview(extra: ["--companion-preview-light"])
    }

    func testImportReviewRawDetailsInDarkMode() {
        checkImportReview(extra: ["--companion-preview-dark"])
    }

    func testImportReviewRawDetailsAtAccessibilityThreeText() {
        checkImportReview(extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])
    }

    func testImportReviewRawDetailsInLandscape() {
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        checkImportReview(extra: [], landscape: true)
    }

    func testImportReviewRawDetailsOpenInPlaceInNeedsYou() {
        let app = launchApp(["--companion-preview", "--companion-preview-import-grant", "--companion-preview-hide-banner"])
        let tab = app.tabBars.buttons["Needs you"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        waitAndTap(tab, until: app.navigationBars["Needs you"], timeout: 10)
        let toggle = app.buttons["grant-review-raw-toggle"]
        XCTAssertTrue(scrollTo(toggle, in: app))
        XCTAssertFalse(app.staticTexts["grant-review-code-complete"].exists)
        toggle.tap()
        XCTAssertTrue(app.staticTexts["grant-review-code-complete"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["companion-grant-review-close"].exists, "Needs you opens it where it is")
    }

    private func checkImportReview(extra: [String], landscape: Bool = false) {
        let app = launchApp(["--companion-preview", "--companion-preview-import-grant", "--companion-preview-hide-banner"] + extra)
        let sheet = openCedarReview(in: app, landscape: landscape)
        for text in ["https://github.com/example/garden-planner.git", "/Users/sam/Projects/garden-planner",
                     "4f9c2a7d1e8b3056c9a4d2f7b1e6083a5c7d9e21"] {
            XCTAssertTrue(sheet.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists, text)
        }
        let reason = sheet.staticTexts["grant-request-reason"], review = sheet.staticTexts["Repository to import"]
        XCTAssertTrue(reason.exists && review.exists)
        XCTAssertLessThan(reason.frame.maxY, review.frame.minY, "Why comes before the review")

        let toggle = sheet.buttons["grant-review-raw-toggle"]
        let raw = ["grant-review-code-complete", "grant-request-details", "grant-request-arguments"].map { sheet.staticTexts[$0] }
        XCTAssertEqual(toggle.value as? String, "Collapsed")
        XCTAssertFalse(raw.contains { $0.exists }, "Raw details start closed")
        reveal(toggle, in: sheet, of: app)
        assertMinimumTarget(toggle, "Raw details")
        capture(app, "Import review: raw details closed")
        toggle.tap()
        XCTAssertTrue(raw[0].waitForExistence(timeout: 5) && raw[2].exists)
        XCTAssertTrue(raw[0].label.contains("\"parentIdentity\""), "The review as sent")
        XCTAssertEqual(toggle.value as? String, "Expanded")
        capture(app, "Import review: raw details open")
        reveal(toggle, in: sheet, of: app)
        toggle.tap()
        XCTAssertTrue(raw[0].waitForNonExistence(timeout: 5))
        XCTAssertFalse(raw[2].exists)
        let allow = sheet.buttons["grant-request-allow"]
        reveal(allow, in: sheet, of: app)
        XCTAssertTrue(allow.isEnabled)
    }

    private func openCedarReview(in app: XCUIApplication, landscape: Bool) -> XCUIElement {
        let search = app.tabBars.buttons["Search"]
        XCTAssertTrue(search.waitForExistence(timeout: 15))
        waitAndTap(search, until: app.navigationBars["Search"])
        let cedar = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-cedar").firstMatch
        XCTAssertTrue(scrollUntilExists(cedar, in: app) && scrollTo(cedar, in: app))
        waitAndTap(cedar, until: app.buttons["companion-grant-review"])
        openReviewIfNeeded(in: app)
        let sheet = app.scrollViews["companion-grant-review-scroll"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["Review permission"].exists)
        if landscape {
            // Launching always starts in portrait, so turn the open sheet.
            XCUIDevice.shared.orientation = .landscapeLeft
            let turned = expectation(for: NSPredicate { _, _ in app.windows.firstMatch.frame.width > app.windows.firstMatch.frame.height },
                                     evaluatedWith: nil)
            wait(for: [turned], timeout: 10)
        }
        return sheet
    }

    /// A reviewed create_managed_agent call shows everything its Allow covers. One this device wasn't sent whole says to
    /// answer on the computer, and still declines.
    func testReviewedGrantShowsItsWholeReviewAndAnUnavailableOneOnlyDeclines() {
        checkReviewedGrants(extra: [])
    }

    func testReviewedGrantReachesItsAnswersAtTheLargestText() {
        checkReviewedGrants(extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
    }

    func testReviewedGrantReachesItsAnswersInLandscape() {
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        checkReviewedGrants(extra: [], landscape: true)
    }

    private func checkReviewedGrants(extra: [String], landscape: Bool = false) {
        let app = launchApp(["--companion-preview", "--companion-preview-reviewed-grants", "--companion-preview-hide-banner"] + extra)
        let sheet = openCedarReview(in: app, landscape: landscape)
        for text in ["New agent", "Create one agent in its own new worktree."] {
            XCTAssertTrue(sheet.staticTexts[text].exists, text)
        }
        for value in ["Workspace write", "Ask when needed", "code-review"] {
            XCTAssertTrue(sheet.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", value)).firstMatch.exists, value)
        }
        let code = sheet.staticTexts["grant-review-code-complete"]
        XCTAssertFalse(code.exists || sheet.staticTexts["grant-request-arguments"].exists, "Raw details start closed")
        let toggle = sheet.buttons["grant-review-raw-toggle"]
        reveal(toggle, in: sheet, of: app)
        toggle.tap()
        XCTAssertTrue(code.waitForExistence(timeout: 5) && code.label.contains("\"templateId\": \"reviewer\"")
                      && code.label.contains("\"access\": \"ask\""), "The complete review includes what the summary leaves out")
        XCTAssertTrue(sheet.staticTexts["grant-request-arguments"].exists)
        capture(app, "Reviewed grant: raw details")
        reveal(toggle, in: sheet, of: app)
        toggle.tap()
        XCTAssertTrue(code.waitForNonExistence(timeout: 5))

        let allow = sheet.buttons.matching(identifier: "grant-request-allow")
        let decline = sheet.buttons.matching(identifier: "grant-request-decline")
        XCTAssertEqual(allow.count, 1, "The request this device can't show whole has no Allow")
        XCTAssertEqual(decline.count, 2, "Both can be declined")
        XCTAssertTrue(allow.firstMatch.isEnabled && decline.element(boundBy: 0).isEnabled && decline.element(boundBy: 1).isEnabled)
        XCTAssertTrue(sheet.descendants(matching: .any)["grant-request-review-unavailable"].firstMatch.exists)
        reveal(decline.element(boundBy: 0), in: sheet, of: app)
        reveal(allow.firstMatch, in: sheet, of: app)
        capture(app, "Reviewed grant: answers")
        allow.firstMatch.tap()
        XCTAssertTrue(sheet.staticTexts["New agent"].waitForNonExistence(timeout: 5), "Allow answers the reviewed request")
        // What is left fits above the composer or stays in the sheet.
        let lastDecline = app.buttons.matching(identifier: "grant-request-decline").firstMatch
        if !lastDecline.exists { openReviewIfNeeded(in: app) }
        XCTAssertTrue(lastDecline.waitForExistence(timeout: 5) && lastDecline.isEnabled)
        XCTAssertFalse(app.buttons["grant-request-allow"].exists)
        if sheet.exists { reveal(lastDecline, in: sheet, of: app) }
        capture(app, "Reviewed grant: unavailable review")
        lastDecline.tap()
        XCTAssertTrue(lastDecline.waitForNonExistence(timeout: 5), "Decline is never held back")
    }

    /// Scrolls the review until the whole button is inside it.
    private func reveal(_ button: XCUIElement, in sheet: XCUIElement, of app: XCUIApplication) {
        for _ in 0..<40 {
            let top = max(sheet.frame.minY, app.navigationBars["Review permission"].frame.maxY)
            let bounds = CGRect(x: sheet.frame.minX, y: top, width: sheet.frame.width, height: min(sheet.frame.maxY, app.frame.maxY) - top)
            if button.isHittable && pixelContains(bounds, button.frame) { return }
            // Drag as far as the button is away, within the review, and hold so it doesn't coast past.
            let reach = bounds.height * 0.3
            let distance = max(-reach, min(reach, (button.frame.midY - bounds.midY) / 2))
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let start = origin.withOffset(CGVector(dx: bounds.midX, dy: bounds.midY + distance))
            let end = origin.withOffset(CGVector(dx: bounds.midX, dy: bounds.midY - distance))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.1)
        }
        XCTFail("\(button.identifier) can't be reached in the review")
    }
}
