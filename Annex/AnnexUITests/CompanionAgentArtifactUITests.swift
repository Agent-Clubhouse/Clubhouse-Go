import XCTest

@MainActor final class CompanionAgentArtifactUITests: ReliableUITestCase {
    private func capture(_ name: String) {
        let image = XCUIScreen.main.screenshot()
        let shot = XCTAttachment(data: image.pngRepresentation, uniformTypeIdentifier: "public.png")
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func open(_ id: String, _ extra: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = launchApp(["--companion-preview-agent-artifacts", "--companion-preview-light"] + extra, attempts: 1)
        let row = app.buttons["artifact-row-\(id)"]
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["artifact-list-close"].exists)
        if id == "tides" { capture("01-artifacts") }
        row.tap()
        XCTAssertTrue(app.buttons["artifact-versions"].waitForExistence(timeout: 10))
        return app
    }

    private func openActions(for agent: String, _ extra: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = launchApp(["--companion-preview", "--companion-preview-start-home", "--companion-preview-hide-banner"] + extra)
        let row = element(app, "agent-preview-studio-\(agent)")
        scrollUntilExists(row, in: app)
        XCTAssertTrue(scrollTo(row, in: app))
        let actions = element(app, "conversation-actions-menu")
        waitAndTap(row, until: actions)
        waitAndTap(actions, until: app.buttons["Conversation archive"])
        return app
    }

    func testConversationWithoutArtifactScopeOmitsArtifacts() {
        let app = openActions(for: "cedar")
        XCTAssertFalse(app.buttons["Artifacts"].exists)
    }

    func testConversationArtifactsSheetDismissesBackToChat() {
        #if compiler(>=6.4.4) && targetEnvironment(simulator)
        if #available(iOS 27.3, *), let hinge = XCUIDevice.shared.hinge {
            let initial = hinge.angle
            defer { hinge.angle = initial }
            hinge.angle = 0
            return checkArtifactsSheet()
        }
        #endif
        checkArtifactsSheet()
    }

    private func checkArtifactsSheet() {
        let app = openActions(for: "river")
        let row = app.buttons["artifact-row-tides"]
        waitAndTap(app.buttons["Artifacts"], until: row)
        let close = app.buttons["artifact-list-close"]
        XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 5))
        assertMinimumTarget(close, "Close artifacts")
        let actions = element(app, "conversation-actions-menu")
        XCTAssertFalse(actions.exists && actions.isHittable)
        waitAndTap(close, untilGone: row)
        XCTAssertTrue(actions.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertTrue(element(app, "companion-composer").isHittable)
    }

    /// An open artifact in the Dispatcher chat (root of a NavigationStack) must stay open through rotation and live refreshes.
    func testDispatcherArtifactViewerSurvivesRotationAndRefreshes() {
        continueAfterFailure = false
        let app = launchApp([
            "--companion-preview", "--companion-preview-start-home",
            "--companion-preview-dispatcher", "--companion-preview-dispatcher-artifacts",
            "--companion-preview-periodic-refresh", "--companion-preview-hide-banner"
        ])
        let dispatcherTab = element(app, "companion-dispatcher-launch")
        XCTAssertTrue(dispatcherTab.waitForExistence(timeout: 15))
        let actions = element(app, "conversation-actions-menu")
        waitAndTap(dispatcherTab, until: actions)
        waitAndTap(actions, until: app.buttons["Artifacts"])
        let row = app.buttons["artifact-row-tides"]
        waitAndTap(app.buttons["Artifacts"], until: row)
        let versions = app.buttons["artifact-versions"]
        waitAndTap(row, until: versions)

        // Confirm live periodic publishes actually reach the open viewer.
        XCTAssertTrue(app.buttons["artifact-open-latest"].waitForExistence(timeout: 12))

        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width > app.frame.height }, timeout: 12))
        XCTAssertTrue(versions.exists, "The open artifact must stay open after rotating to landscape")
        XCTAssertFalse(row.isHittable, "The artifact list must not replace the open viewer in landscape")
        Thread.sleep(forTimeInterval: 3)
        XCTAssertTrue(versions.exists, "The open artifact must stay open through refreshes in landscape")
        XCTAssertFalse(row.isHittable, "The artifact list must not return during landscape refreshes")

        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.height > app.frame.width }, timeout: 12))
        XCTAssertTrue(versions.exists, "The open artifact must stay open after rotating back to portrait")
        XCTAssertFalse(row.isHittable, "The artifact list must not replace the open viewer in portrait")
    }

    /// Coverage: a pushed agent chat inside the Dispatcher stack opens its own target's artifacts, and an open viewer survives rotation.
    /// It does not tell which presenter ran: it also passes with the hosted `companionOpenArtifacts` action removed (#1610).
    func testPushedDispatcherAgentArtifactsOpenRightTargetAndSurviveRotation() {
        continueAfterFailure = false
        let app = launchApp([
            "--companion-preview", "--companion-preview-start-home",
            "--companion-preview-dispatcher", "--companion-preview-dispatcher-artifacts",
            "--companion-preview-hide-banner"
        ])
        let dispatcherTab = element(app, "companion-dispatcher-launch")
        XCTAssertTrue(dispatcherTab.waitForExistence(timeout: 15))
        let viewRiver = app.buttons["View River"]
        waitAndTap(dispatcherTab, until: viewRiver)
        let actions = element(app, "conversation-actions-menu")
        waitAndTap(viewRiver, until: app.navigationBars["River"])
        waitAndTap(actions, until: app.buttons["Artifacts"])
        let row = app.buttons["artifact-row-tides"]
        waitAndTap(app.buttons["Artifacts"], until: row)
        XCTAssertTrue(app.staticTexts["Published by River"].waitForExistence(timeout: 5), "Pushed agent chat must open its own artifacts, not the Dispatcher's")
        XCTAssertFalse(app.staticTexts["Published by Dispatcher"].exists)
        let versions = app.buttons["artifact-versions"]
        waitAndTap(row, until: versions)

        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width > app.frame.height }, timeout: 12))
        XCTAssertTrue(versions.exists, "Pushed Dispatcher agent's artifact must stay open in landscape")
        XCTAssertFalse(row.isHittable, "The artifact list must not replace the open viewer in landscape")
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.height > app.frame.width }, timeout: 12))
        XCTAssertTrue(versions.exists, "Pushed Dispatcher agent's artifact must stay open after returning to portrait")
        XCTAssertFalse(row.isHittable, "The artifact list must not replace the open viewer in portrait")
    }

    /// A transient list refresh failure on a background publication must not replace a ready artifact list with retry.
    /// Tides starts at v2; the fixture fails the reload for the v3 publication only, so the row must go
    /// straight from v2 to v4 with no retry screen in between. Seeing v4 but never v3 proves the failing reload ran.
    func testArtifactListSurvivesTransientRefreshFailure() {
        let app = openActions(for: "river", ["--companion-preview-periodic-refresh", "--companion-preview-artifact-refresh-failure"])
        let row = app.buttons["artifact-row-tides"]
        waitAndTap(app.buttons["Artifacts"], until: row)
        XCTAssertTrue(row.label.contains("v2 "), "Unexpected initial tides row: \(row.label)")

        let retry = app.staticTexts["Couldn’t load artifacts"]
        let deadline = Date().addingTimeInterval(25)
        var reachedV4 = false
        while Date() < deadline {
            XCTAssertFalse(retry.exists, "A transient background refresh error must not replace a ready list with retry")
            let label = row.exists ? row.label : ""
            XCTAssertFalse(label.contains("v3 "), "The v3 reload must fail in the fixture; a v3 row means the failure never ran")
            if label.contains("v4 ") { reachedV4 = true; break }
            Thread.sleep(forTimeInterval: 0.25)
        }
        XCTAssertTrue(reachedV4, "The next publication after the failed reload must refresh the list (last: \(row.label))")
        XCTAssertFalse(retry.exists)
        XCTAssertTrue(row.isHittable, "The ready artifact list must remain usable after a failed background refresh")
        waitAndTap(row, until: app.buttons["artifact-versions"])
    }

    /// Pull-to-refresh is a user-requested reload: its failure must still surface retry, then Try again recovers.
    func testArtifactListPullToRefreshFailureShowsRetry() {
        let app = openActions(for: "river", ["--companion-preview-artifact-refresh-failure"])
        let row = app.buttons["artifact-row-tides"]
        waitAndTap(app.buttons["Artifacts"], until: row)
        let retry = app.staticTexts["Couldn’t load artifacts"]
        XCTAssertFalse(retry.exists)

        let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 400)), withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(retry.waitForExistence(timeout: 8), "A failed pull-to-refresh must show retry")

        app.buttons["Try again"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 8), "Try again must reload the list once the failure clears")
        XCTAssertFalse(retry.exists)
    }

    func testMultiFileWorksheetPublicationVersionsFullscreenAndRotation() async throws {
        let app = open("tides")
        let save = app.buttons["Save time"]
        XCTAssertTrue(save.waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Worksheet connected · Ready to save"].waitForExistence(timeout: 10))
        app.buttons["Later"].tap()
        save.tap()
        XCTAssertTrue(app.staticTexts["Worksheet · 1 PM saved · Rev 1"].waitForExistence(timeout: 10))
        capture("02-tide-almanac")
        let latest = app.buttons["artifact-open-latest"]
        XCTAssertTrue(latest.waitForExistence(timeout: 20))
        capture("03-live-update")
        latest.tap()
        XCTAssertTrue(app.staticTexts["Pacific City"].waitForExistence(timeout: 15))
        app.buttons["artifact-versions"].tap()
        XCTAssertTrue(app.buttons["v1"].waitForExistence(timeout: 5))
        capture("04-versions")
        app.buttons["v1"].tap()
        XCTAssertTrue(app.staticTexts["Cannon Beach"].waitForExistence(timeout: 15))
        app.buttons["artifact-versions"].tap()
        app.buttons["v2"].tap()
        XCTAssertTrue(app.staticTexts["Cape Kiwanda"].waitForExistence(timeout: 15))
        app.buttons["artifact-actions"].tap()
        let full = app.buttons["artifact-fullscreen"]
        XCTAssertTrue(full.waitForExistence(timeout: 5))
        capture("05-export-actions")
        full.tap()
        let exit = app.buttons["artifact-exit-fullscreen"]
        XCTAssertTrue(exit.waitForExistence(timeout: 5))
        capture("06-fullscreen")
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(save.waitForExistence(timeout: 8))
        // Existence alone can be true while iOS is still rotating a cached portrait snapshot.
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            if app.frame.width > app.frame.height, save.frame.midX > app.frame.midX, save.isHittable { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThan(save.frame.midX, app.frame.midX)
        try await Task.sleep(for: .milliseconds(750))
        capture("07-landscape")
        exit.tap()
        XCTAssertTrue(app.buttons["artifact-actions"].waitForExistence(timeout: 10))
    }

    func testSingleFileAndTitleSwitcher() {
        let app = open("orbit")
        XCTAssertTrue(app.staticTexts["Worksheet connected · Ready to save"].waitForExistence(timeout: 20))
        app.buttons["Save tilt"].tap()
        XCTAssertTrue(app.staticTexts["Worksheet · 24° saved · Rev 1"].waitForExistence(timeout: 10))
        capture("08-orbit-studio")
        app.buttons["artifact-title"].tap()
        let tides = app.buttons["Tide Almanac"]
        XCTAssertTrue(tides.waitForExistence(timeout: 5))
        tides.tap()
        XCTAssertTrue(app.buttons["Save time"].waitForExistence(timeout: 15))
    }

    // MARK: Sorting and comments

    private let named = ["--companion-preview-dispatcher", "--companion-preview-named-dispatchers"]

    /// Turns on comment mode and taps the page until the card opens.
    private func startComment(in app: XCUIApplication, at offset: CGVector = CGVector(dx: 0.35, dy: 0.12)) {
        let mode = app.buttons["artifact-comment-mode"]
        XCTAssertTrue(mode.wait(for: \.isEnabled, toEqual: true, timeout: 25))
        let hint = element(app, "artifact-comment-hint")
        waitAndTap(mode, until: hint)
        let input = element(app, "artifact-comment-input")
        for _ in 0..<3 where !input.exists {
            app.webViews.firstMatch.coordinate(withNormalizedOffset: offset).tap()
            _ = input.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(input.exists)
        XCTAssertTrue(element(app, "artifact-comment-card").exists)
    }

    private func type(_ text: String, into identifier: String, in app: XCUIApplication) {
        let input = element(app, identifier)
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText(text)
    }

    /// Text a person could read on the comment card must never be an anchor's selector or a bare tag name.
    private func assertNoSelectorText(in card: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let labels = card.staticTexts.allElementsBoundByIndex.map(\.label) + card.buttons.allElementsBoundByIndex.map(\.label)
        for label in labels {
            XCTAssertNil(label.range(of: #"nth-child|:root|^#|\[data-| > |^(div|span|section|main|body|canvas|svg|p)$"#, options: .regularExpression),
                         "Selector text is showing: \(label)", file: file, line: line)
        }
    }

    func testArtifactListPickerAndVersionsAreNewestFirst() {
        let app = open("orbit")
        app.buttons["Back to artifacts"].tap()
        let tides = app.buttons["artifact-row-tides"], orbit = app.buttons["artifact-row-orbit"]
        XCTAssertTrue(orbit.waitForExistence(timeout: 10))
        XCTAssertLessThan(tides.frame.minY, orbit.frame.minY)
        orbit.tap()
        // A worksheet write is an edit, so Orbit Studio moves above Tide Almanac.
        let save = app.buttons["Save tilt"]
        XCTAssertTrue(save.waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Worksheet connected · Ready to save"].waitForExistence(timeout: 15))
        save.tap()
        XCTAssertTrue(app.staticTexts["Worksheet · 24° saved · Rev 1"].waitForExistence(timeout: 10))
        app.buttons["artifact-title"].tap()
        let tidesItem = app.buttons["Tide Almanac"]
        XCTAssertTrue(tidesItem.waitForExistence(timeout: 5))
        let orbitItem = app.buttons.matching(NSPredicate(format: "label == 'Orbit Studio'")).allElementsBoundByIndex
            .map(\.frame).filter { $0.minX >= tidesItem.frame.minX - 40 && abs($0.height - tidesItem.frame.height) < 12 }
        XCTAssertTrue(orbitItem.contains { $0.minY < tidesItem.frame.minY }, "\(orbitItem) \(tidesItem.frame)")
        capture("09-picker-order")
        tidesItem.tap()
        XCTAssertTrue(app.buttons["Save time"].waitForExistence(timeout: 20))
        app.buttons["artifact-versions"].tap()
        XCTAssertTrue(app.buttons["v1"].waitForExistence(timeout: 5))
        let v1 = app.buttons["v1"].frame.minY
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == 'v2'")).allElementsBoundByIndex.contains { $0.frame.minY < v1 })
        app.buttons["v1"].tap()
        app.buttons["Back to artifacts"].tap()
        XCTAssertTrue(orbit.waitForExistence(timeout: 10))
        XCTAssertTrue(waitFor(orbit, NSPredicate { _, _ in orbit.frame.minY < tides.frame.minY }, timeout: 8))
    }

    func testFloatingCommentThreadReplyAndAgentAnswers() {
        let app = open("orbit", named)
        startComment(in: app)
        let card = element(app, "artifact-comment-card"), confirm = app.buttons["artifact-comment-confirm"]
        XCTAssertFalse(confirm.isEnabled)
        assertNoSelectorText(in: card)
        type("   ", into: "artifact-comment-input", in: app)
        XCTAssertFalse(confirm.isEnabled)
        capture("10-comment-card")
        waitAndTap(app.buttons["artifact-comment-cancel"], untilGone: card)
        XCTAssertFalse(element(app, "artifact-comment-hint").exists)

        startComment(in: app)
        type("Make this bolder", into: "artifact-comment-input", in: app)
        let assign = app.buttons["artifact-assign-dispatcher"].exists ? app.buttons["artifact-assign-dispatcher"] : element(app, "artifact-assign-dispatcher")
        XCTAssertEqual(assign.label, "Assign to Navi")
        assign.tap()
        XCTAssertTrue(confirm.isEnabled)
        capture("11-comment-assigned")
        let thread = element(app, "artifact-thread-card")
        waitAndTap(confirm, until: thread)
        XCTAssertFalse(card.exists)
        XCTAssertTrue(app.staticTexts["Assigned to Navi"].waitForExistence(timeout: 5))
        XCTAssertTrue(element(app, "artifact-reply-dispatcher").waitForExistence(timeout: 10))
        assertNoSelectorText(in: thread)

        type("Also the title", into: "artifact-reply-input", in: app)
        app.buttons["artifact-reply-confirm"].tap()
        XCTAssertTrue(element(app, "artifact-reply-user").waitForExistence(timeout: 10))
        XCTAssertTrue(element(app, "artifact-reply-agent").waitForExistence(timeout: 10))
        capture("12-thread")
        waitAndTap(app.buttons["artifact-thread-close"], untilGone: thread)
        let threads = app.buttons["artifact-threads-button"]
        XCTAssertEqual(threads.label, "Comments, 1")
        let row = app.buttons["artifact-thread-row"]
        waitAndTap(threads, until: row)
        assertNoSelectorText(in: element(app, "artifact-threads-card"))
        capture("13-threads")
        waitAndTap(row, until: thread)
    }

    func testMentionPickerListsDurableAgentsAndInsertsTheName() {
        let app = open("orbit")
        startComment(in: app)
        let input = element(app, "artifact-comment-input"), picker = element(app, "artifact-mention-picker")
        XCTAssertEqual(element(app, "artifact-assign-dispatcher").label, "Assign to Dispatcher")
        type("mail a@b", into: "artifact-comment-input", in: app)
        XCTAssertFalse(picker.waitForExistence(timeout: 1))
        input.typeText(" @")
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertTrue(element(app, "artifact-mention-option-cedar").label.contains("Awake"))
        for quick in ["lint", "quick-willow", "quick-aspen"] { XCTAssertFalse(element(app, "artifact-mention-option-\(quick)").exists) }
        input.typeText("JUN")
        let juniper = element(app, "artifact-mention-option-juniper")
        XCTAssertTrue(juniper.waitForExistence(timeout: 5))
        XCTAssertTrue(juniper.label.contains("Will wake"))
        XCTAssertTrue(element(app, "artifact-mention-option-cedar").waitForNonExistence(timeout: 5))
        capture("14-mention-picker")
        waitAndTap(juniper, untilGone: picker)
        XCTAssertEqual(input.value as? String, "mail a@b @Juniper ")
        input.typeText("please look")
        XCTAssertEqual(input.value as? String, "mail a@b @Juniper please look")
        waitAndTap(app.buttons["artifact-comment-confirm"], until: element(app, "artifact-thread-card"))
        let answer = element(app, "artifact-reply-agent")
        XCTAssertTrue(answer.waitForExistence(timeout: 10))
        XCTAssertTrue(answer.label.contains("Juniper"))
    }

    func testFailedCommentKeepsTheDraftForRetry() {
        let app = open("orbit", ["--companion-preview-artifact-comment-failure"])
        startComment(in: app)
        type("Keep me", into: "artifact-comment-input", in: app)
        let confirm = app.buttons["artifact-comment-confirm"]
        waitAndTap(confirm, until: element(app, "artifact-comment-error"), attempts: 1)
        XCTAssertEqual(element(app, "artifact-comment-input").value as? String, "Keep me")
        capture("15-comment-failed")
        waitAndTap(confirm, until: element(app, "artifact-thread-card"))
    }

    func testMissedDeliveryIsNotedUntilTheNextPost() {
        let app = open("orbit", ["--companion-preview-artifact-missed-delivery"])
        startComment(in: app)
        type("Hello", into: "artifact-comment-input", in: app)
        waitAndTap(app.buttons["artifact-comment-confirm"], until: element(app, "artifact-thread-card"))
        let notice = app.staticTexts["Cedar is waiting for an answer, so it wasn’t told."]
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        capture("15b-missed-delivery")
        type("Again", into: "artifact-reply-input", in: app)
        app.buttons["artifact-reply-confirm"].tap()
        XCTAssertTrue(element(app, "artifact-reply-user").waitForExistence(timeout: 10))
        XCTAssertTrue(notice.waitForNonExistence(timeout: 5))
    }

    func testCommentModeEndsWhenTheArtifactChangesOrFailsToLoad() {
        let app = open("tides", ["--companion-preview-artifact-v1-failure"])
        let mode = app.buttons["artifact-comment-mode"], hint = element(app, "artifact-comment-hint")
        XCTAssertTrue(mode.wait(for: \.isEnabled, toEqual: true, timeout: 25))
        waitAndTap(mode, until: hint)
        app.buttons["artifact-versions"].tap()
        XCTAssertTrue(app.buttons["v1"].waitForExistence(timeout: 5))
        app.buttons["v1"].tap()
        XCTAssertTrue(app.buttons["Try again"].waitForExistence(timeout: 10))
        XCTAssertFalse(hint.exists)
        XCTAssertFalse(mode.isSelected)
        app.buttons["artifact-versions"].tap()
        XCTAssertTrue(app.buttons["v2"].waitForExistence(timeout: 5))
        app.buttons["v2"].tap()
        XCTAssertTrue(mode.wait(for: \.isEnabled, toEqual: true, timeout: 20))
        XCTAssertFalse(hint.exists)

        waitAndTap(mode, until: hint)
        app.buttons["artifact-title"].tap()
        XCTAssertTrue(app.buttons["Orbit Studio"].waitForExistence(timeout: 5))
        app.buttons["Orbit Studio"].tap()
        XCTAssertTrue(app.buttons["Save tilt"].waitForExistence(timeout: 20))
        XCTAssertTrue(mode.wait(for: \.isEnabled, toEqual: true, timeout: 20))
        XCTAssertFalse(hint.exists)
        XCTAssertFalse(mode.isSelected)
    }

    func testCommentsAreHiddenWithoutTheCapability() {
        let app = open("orbit", ["--companion-preview-artifact-comments-off"])
        XCTAssertTrue(app.buttons["Save tilt"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["artifact-comment-mode"].exists)
        XCTAssertFalse(app.buttons["artifact-threads-button"].exists)
    }

    /// Landscape with the keyboard up, then the largest text size: every control stays on screen and takes a real tap.
    private func checkCardFits(_ name: String, extra: [String], landscape: Bool) {
        let app = open("orbit", named + extra)
        defer { XCUIDevice.shared.orientation = .portrait }
        if landscape {
            XCUIDevice.shared.orientation = .landscapeLeft
            XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width > app.frame.height }, timeout: 12))
        }
        // XCTest reports controls above a landscape keyboard as not hittable although taps reach them, so tap by position.
        func tapInside(_ element: XCUIElement, line: UInt = #line) {
            XCTAssertTrue(element.exists, name, line: line)
            let frame = element.frame, keyboard = app.keyboards.firstMatch
            let bottom = keyboard.exists && !keyboard.frame.isEmpty ? min(keyboard.frame.minY, app.frame.maxY) : app.frame.maxY
            XCTAssertTrue(app.frame.contains(frame), "\(name) \(frame)", line: line)
            XCTAssertLessThanOrEqual(frame.maxY, bottom + 1, name, line: line)
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
        }
        startComment(in: app, at: CGVector(dx: 0.3, dy: 0.3))
        element(app, "artifact-comment-input").typeText("Fits")
        capture(name)
        tapInside(app.buttons["artifact-comment-cancel"])
        XCTAssertTrue(element(app, "artifact-comment-card").waitForNonExistence(timeout: 5), name)
        startComment(in: app, at: CGVector(dx: 0.3, dy: 0.3))
        element(app, "artifact-comment-input").typeText("Fits")
        tapInside(app.buttons["artifact-comment-confirm"])
        let close = app.buttons["artifact-thread-close"], input = element(app, "artifact-reply-input")
        XCTAssertTrue(close.waitForExistence(timeout: 8), name)
        XCTAssertTrue(element(app, "artifact-reply-agent").waitForExistence(timeout: 8), name)
        XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 5), name)
        capture(name + "-thread")
        input.tap()
        input.typeText("Again")
        capture(name + "-reply")
        tapInside(app.buttons["artifact-reply-confirm"])
        XCTAssertTrue(element(app, "artifact-reply-user").waitForExistence(timeout: 8), name)
    }

    func testCommentCardFitsLandscape() { checkCardFits("16-landscape", extra: [], landscape: true) }

    func testCommentCardFitsLargestText() {
        checkCardFits("17-large-text", extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"], landscape: false)
    }

    // MARK: "Would like to show you something" (#1606)

    private let presented = ["--companion-preview-artifact-presented"]

    /// River's conversation, from Home.
    private func openRiver(_ extra: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = launchApp(["--companion-preview", "--companion-preview-start-home", "--companion-preview-hide-banner"] + extra)
        let row = element(app, "agent-preview-studio-river")
        scrollUntilExists(row, in: app)
        XCTAssertTrue(scrollTo(row, in: app))
        waitAndTap(row, until: element(app, "companion-composer"))
        return app
    }

    private func presentationControls(_ app: XCUIApplication) -> (bar: XCUIElement, open: XCUIElement, dismiss: XCUIElement) {
        let bar = element(app, "companion-artifact-presentation")
        XCTAssertTrue(bar.waitForExistence(timeout: 15))
        return (bar, app.buttons["companion-artifact-presentation-open"], app.buttons["companion-artifact-presentation-dismiss"])
    }

    /// Every control on screen, at least 44pt, and taking a real tap.
    private func assertReachable(_ app: XCUIApplication, _ controls: [(XCUIElement, String)], line: UInt = #line) {
        for (control, name) in controls {
            XCTAssertTrue(control.wait(for: \.isHittable, toEqual: true, timeout: 5), name, line: line)
            XCTAssertTrue(app.frame.contains(control.frame), "\(name) \(control.frame) in \(app.frame)", line: line)
            assertMinimumTarget(control, name, line: line)
        }
    }

    func testPresentedArtifactBarOpensThatArtifactAndClears() {
        let app = openRiver(presented)
        let (bar, open, dismiss) = presentationControls(app)
        XCTAssertTrue(bar.staticTexts["River would like to show you something"].exists)
        XCTAssertTrue(bar.staticTexts["Tide Almanac"].exists)
        assertReachable(app, [(open, "Open"), (dismiss, "Dismiss")])
        capture("18-presented-bar")
        waitAndTap(open, until: app.buttons["artifact-versions"])
        // The version River presented, not the latest.
        XCTAssertTrue(app.staticTexts["Cannon Beach"].waitForExistence(timeout: 20))
        XCTAssertEqual(app.buttons["artifact-versions"].label, "v1")
        XCTAssertTrue(app.buttons["artifact-title"].label.contains("Tide Almanac"), app.buttons["artifact-title"].label)
        capture("19-presented-artifact")
        XCTAssertFalse(app.buttons["Back to artifacts"].exists, "From the bar, Back closes the sheet")
        let back = app.buttons["Close"]
        waitAndTap(back, untilGone: app.buttons["artifact-versions"])
        XCTAssertTrue(element(app, "companion-composer").wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertFalse(bar.exists, "Opening clears it")
    }

    func testPresentedArtifactBarDismissClearsIt() {
        let app = openRiver(presented)
        let (bar, _, dismiss) = presentationControls(app)
        waitAndTap(dismiss, untilGone: bar)
        XCTAssertFalse(app.buttons["artifact-versions"].exists, "Dismiss opens nothing")
        XCTAssertTrue(element(app, "companion-composer").isHittable)
    }

    func testPresentedArtifactBarFitsLargestTextAndLandscape() {
        let app = openRiver(presented + ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        let (bar, open, dismiss) = presentationControls(app)
        XCTAssertTrue(bar.staticTexts["River would like to show you something"].exists)
        assertReachable(app, [(open, "Open"), (dismiss, "Dismiss")])
        let prompt = element(app, "companion-artifact-presentation-prompt")
        XCTAssertTrue(app.frame.contains(prompt.frame), "The prompt wraps instead of running off: \(prompt.frame)")
        capture("20-presented-bar-large-text")
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width > app.frame.height }, timeout: 12))
        let scroll = element(app, "companion-grant-footer-scroll")
        // A short landscape footer scrolls, with the composer kept in place: bring the bar's controls up if needed.
        var swipes = 0
        while swipes < 4, !(open.isHittable && dismiss.isHittable) { scroll.swipeDown(); swipes += 1 }
        assertReachable(app, [(open, "Open (landscape)"), (dismiss, "Dismiss (landscape)")])
        capture("21-presented-bar-landscape")
        waitAndTap(open, until: app.buttons["artifact-versions"])
        XCTAssertTrue(app.staticTexts["Cannon Beach"].waitForExistence(timeout: 20))
    }

    func testPresentedArtifactThatIsGoneSaysSoAndCloses() {
        let app = openRiver(["--companion-preview-artifact-presented-missing"])
        let (bar, open, _) = presentationControls(app)
        XCTAssertTrue(bar.staticTexts["Retired Chart"].exists)
        let failure = element(app, "companion-artifact-presentation-failure")
        waitAndTap(open, until: failure)
        XCTAssertEqual(failure.label, "This artifact is no longer available.")
        XCTAssertTrue(app.staticTexts["Couldn’t open Retired Chart"].exists)
        XCTAssertFalse(app.staticTexts["Check the connection to your computer and try again."].exists)
        capture("22-presented-artifact-gone")
        let close = app.buttons["companion-artifact-presentation-close"]
        assertMinimumTarget(close, "Close")
        waitAndTap(close, untilGone: failure)
        XCTAssertTrue(element(app, "companion-composer").wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertFalse(bar.exists, "Opening cleared it, even though the artifact is gone")
    }

    func testNoPresentationBarWithoutTheFlag() {
        let app = openRiver()
        XCTAssertTrue(element(app, "companion-composer").wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertFalse(element(app, "companion-artifact-presentation").waitForExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts["River would like to show you something"].exists)
    }
}
