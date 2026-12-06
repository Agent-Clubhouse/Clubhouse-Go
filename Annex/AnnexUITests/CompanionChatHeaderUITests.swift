import XCTest

@MainActor final class CompanionChatHeaderUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func openRiver(_ app: XCUIApplication) {
        let row = element(app, "agent-preview-studio-river")
        XCTAssertTrue(scrollUntilExists(row, in: app) && scrollTo(row, in: app))
        waitAndTap(row, until: element(app, "companion-composer"))
    }

    private func focusComposer(_ app: XCUIApplication, typing text: String) {
        let composer = element(app, "companion-composer")
        composer.tap()
        let keyboard = app.keyboards.firstMatch
        if !keyboard.waitForExistence(timeout: 2), app.buttons["Keyboard"].exists {
            app.buttons["Keyboard"].tap()
            let show = app.buttons["Show Keyboard"]
            XCTAssertTrue(show.waitForExistence(timeout: 3))
            show.tap()
        }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        composer.typeText(text)
    }

    func testIdentityDisclosesDetailsAndUsageOpensContextAndDesktopPlanLimits() {
        let app = launchApp(["--companion-preview", "--companion-preview-context-window"])
        openRiver(app)
        let identity = app.buttons["companion-chat-header"]
        let details = element(app, "companion-chat-details")
        let activity = app.staticTexts["companion-chat-activity"]
        let context = app.buttons["companion-context-usage"]
        // #392 puts pending approvals in one actionable tray and suppresses the duplicate
        // activity footer. This fixture is waiting on Run xcodebuild, not working.
        let approval = app.staticTexts.matching(identifier: "companion-approval-title")
            .matching(NSPredicate(format: "label == %@", "Run xcodebuild")).firstMatch
        // #448 moves roomy Review to the actionable title's native menu and named AX action.
        let review = app.buttons["companion-decision-show-in-chat"]
        XCTAssertTrue(approval.waitForExistence(timeout: 5))
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        XCTAssertTrue(review.isHittable)
        XCTAssertTrue(review.label.contains("Run xcodebuild"), review.label)
        XCTAssertFalse(activity.exists, "Pending approval content is not duplicated in an activity footer")
        assertMinimumTarget(review, "approval Review")
        XCTAssertTrue(identity.label.contains("Access: "), identity.label)
        XCTAssertFalse(details.exists, "Status and permission details start collapsed")
        assertMinimumTarget(identity, "identity")
        XCTAssertTrue(context.isHittable)
        assertMinimumTarget(context, "context usage")
        XCTAssertGreaterThan(review.frame.minY, identity.frame.maxY, "Approval review belongs above the composer")
        XCTAssertLessThanOrEqual(review.frame.maxY, element(app, "companion-composer").frame.minY)
        let close = app.buttons["companion-approval-review-close"]
        openPinnedDecisionReview(in: app, until: close)
        waitAndTap(close, untilGone: close, attempts: 1)
        XCTAssertEqual(review.label, "Run xcodebuild")
        XCTAssertEqual(review.value as? String, "1 of 2 waiting · Bash")
        XCTAssertFalse(app.staticTexts["Preview only. This action does not contact a desktop."].exists, "Opening Review sends nothing")
        waitAndTap(identity, until: details)
        XCTAssertTrue(details.isHittable)
        waitAndTap(identity, untilGone: details)

        let before = context.frame
        tapChatStatusBar(in: app)
        XCTAssertEqual(context.frame.minY, before.minY, accuracy: 1, "Reading older messages keeps the header pinned")
        XCTAssertTrue(context.isHittable)
        waitAndTap(context, until: app.navigationBars["Context and limits"])
        XCTAssertEqual(element(app, "companion-context-token-count").label, "84k of 300k tokens")
        XCTAssertEqual(element(app, "companion-context-reading-note").label, "Report time unknown")
        XCTAssertTrue(element(app, "plan-limits-unavailable-preview-studio").exists,
                      "Unsupported plan limits remain explicitly unavailable, independent of context settings")
        XCTAssertEqual(element(app, "companion-context-plan-limits-footer").label,
                       "Every computer and provider: Settings › Plan limits.")
        let settings = app.buttons["companion-context-settings-row"]
        XCTAssertTrue(settings.isHittable)
        assertMinimumTarget(settings, "Context settings", width: 0)
        waitAndTap(settings, until: app.buttons["agent-settings-context-window"])
        XCTAssertTrue(element(app, "companion-context-report").exists, "The explicit settings row retains the reported context details")
    }

    func testConversationDetailsLiveInTheHeaderWithoutARepeatedMenuSection() {
        let app = launchApp(["--companion-preview"], attempts: 1)
        openRiver(app)
        let identity = app.buttons["companion-chat-header"]
        let details = element(app, "companion-chat-details")
        waitAndTap(identity, until: details, attempts: 1)
        XCTAssertEqual(element(app, "companion-chat-host-tag").label, "Studio Mac / Clubhouse")
        XCTAssertEqual(element(app, "companion-chat-details-model").label, "Opus")
        waitAndTap(identity, untilGone: details, attempts: 1)
        let actions = app.buttons["conversation-actions-menu"]
        assertMinimumTarget(actions, "Conversation actions")
        waitAndTap(actions, until: app.buttons["Refresh conversation"], attempts: 1)
        XCTAssertFalse(app.staticTexts["Conversation details"].exists,
                       "Project, computer and model details have one home in the disclosed header")
        XCTAssertTrue(app.buttons["Conversation archive"].exists)
        XCTAssertTrue(app.buttons["companion-context-settings-menu"].exists)
    }

    func testOfflineAndReconnectingActivityShowsLastKnownStateWithoutTimer() {
        for state in ["offline", "synchronizing"] {
            let app = launchApp(["--companion-preview", "--companion-preview-header-fixture", "--companion-header-" + state], attempts: 1)
            let activity = app.staticTexts["companion-chat-activity"]
            XCTAssertTrue(activity.waitForExistence(timeout: 10))
            XCTAssertEqual(activity.label, "Header worker, Last seen working")
            RunLoop.current.run(until: Date().addingTimeInterval(2))
            XCTAssertEqual(activity.label, "Header worker, Last seen working")
            app.terminate()
        }
    }

    func testWorkingActivityStillShowsItsLabelInTheFooter() {
        let app = launchApp(["--companion-preview", "--companion-preview-header-fixture"], attempts: 1)
        let identity = app.buttons["companion-chat-header"]
        let activity = app.staticTexts["companion-chat-activity"]
        let composer = element(app, "companion-composer")
        XCTAssertTrue(activity.waitForExistence(timeout: 10))
        XCTAssertTrue(NSPredicate(format: "SELF MATCHES %@", #"Header worker, \d+:\d{2}"#).evaluate(with: activity.label), activity.label)
        XCTAssertTrue(identity.label.contains("Working"), identity.label)
        XCTAssertGreaterThan(activity.frame.minY, identity.frame.maxY, "Working activity belongs in the footer")
        XCTAssertLessThanOrEqual(activity.frame.maxY, composer.frame.minY)
        XCTAssertFalse(app.buttons["companion-review-approval"].exists)
    }

    func testAccessibilityKeyboardKeepsIdentityAndUsageActionReachable() {
        let app = launchApp(["--companion-preview", "--companion-preview-context-window",
                             "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        openRiver(app)
        let status = element(app, "companion-chat-header")
        let context = app.buttons["companion-context-usage"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertTrue(status.label.contains("Access: "), status.label)
        XCTAssertTrue(context.isHittable, "The large-text header keeps usage reachable before editing")
        XCTAssertFalse(element(app, "companion-chat-details").exists)

        focusComposer(app, typing: "Header draft")
        XCTAssertTrue(context.isHittable, "Usage remains reachable while editing without an expanded status row")
        XCTAssertTrue(status.label.contains("Access: "), status.label)
        let actions = app.buttons["conversation-actions-menu"]
        waitAndTap(actions, until: app.buttons["companion-context-settings-menu"])
        waitAndTap(app.buttons["companion-context-settings-menu"], until: app.buttons["companion-context-settings-row"])
        waitAndTap(app.buttons["companion-context-settings-row"], until: app.buttons["agent-settings-context-window"])
        // At accessibility sizes the report can sit below the context picker; the form scrolls to it.
        let report = element(app, "companion-context-report")
        XCTAssertTrue(scrollUntilExists(report, in: app, maxSwipes: 3, wait: 1), "Context stays available through conversation actions")
    }

    func testUnknownContextStillOffersDesktopPlanLimits() {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-dispatch"])
        XCTAssertTrue(app.navigationBars["Dispatcher"].waitForExistence(timeout: 15))
        let usage = app.buttons["companion-context-settings"]
        XCTAssertTrue(usage.isHittable)
        XCTAssertEqual(usage.value as? String, "Context usage unknown")
        waitAndTap(usage, until: element(app, "companion-context-reading-note"))
        XCTAssertTrue(app.staticTexts["Context usage unknown"].exists)
        XCTAssertEqual(element(app, "companion-context-reading-note").label, "Report time unknown")
        XCTAssertTrue(app.navigationBars["Context and limits"].exists)
        XCTAssertTrue(element(app, "companion-context-plan-limits-footer").exists)
    }

    func testReviewHasOneIdentityPrincipalWithPositionDisclosureAndUsage() {
        let app = launchApp(["--companion-preview"], attempts: 1)
        let open = app.buttons["companion-open-review"].firstMatch
        let title = app.buttons["review-title"]
        waitAndTap(open, until: title, attempts: 1)
        XCTAssertTrue(waitFor(title, NSPredicate(format: "label == %@", "Maple, 1 of 3"), timeout: 5))
        XCTAssertEqual(app.navigationBars.descendants(matching: .any).matching(identifier: "review-title").count, 1,
                       "The selected conversation alone owns Review's principal")
        XCTAssertFalse(app.navigationBars.descendants(matching: .any).matching(identifier: "companion-chat-header").firstMatch.exists)
        let details = element(app, "companion-chat-details")
        waitAndTap(title, until: details, attempts: 1)
        waitAndTap(title, untilGone: details, attempts: 1)

        // Match Review's existing gesture; usable-region changes need runtime evidence before adjustment.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.24))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.24))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(waitFor(title, NSPredicate(format: "label == %@", "Cedar, 2 of 3"), timeout: 5))
        XCTAssertEqual(app.navigationBars.descendants(matching: .any).matching(identifier: "review-title").count, 1)
        let usage = app.navigationBars.buttons["companion-context-settings"]
        waitAndTap(usage, until: element(app, "companion-context-reading-note"), attempts: 1)
        XCTAssertTrue(app.navigationBars["Context and limits"].exists)
        XCTAssertTrue(app.buttons["companion-context-settings-row"].exists)
        let footer = element(app, "companion-context-plan-limits-footer")
        let list = app.collectionViews.firstMatch
        XCTAssertTrue(list.staticTexts["companion-context-reading-note"].exists, "The reported context belongs to the presented sheet's List")
        for _ in 0..<4 {
            if footer.exists && footer.isHittable && pixelContains(list.frame.intersection(app.frame), footer.frame) { break }
            list.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(footer.exists && footer.isHittable, "The Settings disclosure remains reachable by scrolling the sheet")
        XCTAssertEqual(footer.label, "Every computer and provider: Settings › Plan limits.")
        XCTAssertTrue(pixelContains(list.frame.intersection(app.frame), footer.frame))
        let disclosure = XCTAttachment(screenshot: app.screenshot())
        disclosure.name = "Review Cedar context footer after normal List scroll"
        disclosure.lifetime = .keepAlways; add(disclosure)
    }
}
