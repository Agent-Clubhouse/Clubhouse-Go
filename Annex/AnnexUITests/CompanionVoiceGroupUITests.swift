import XCTest

/// Group calls (Agent-Clubhouse/Clubhouse#5189) against the DEBUG mock primary (`--voice-group-mock`) and the fake
/// voice broker (`--voice-mock`): no computer, provider or audio. A 1:1 call adds Atlas in place, then ends all.
@MainActor
final class CompanionVoiceGroupUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    /// The Group calls switch: under the Voice switch, off by default, shown only while Voice is on. Restores what it changed.
    func testGroupCallsToggleSitsUnderVoiceAndNeedsIt() {
        let app = launchApp(["--companion-preview", "--companion-preview-start-home", "--companion-preview-dispatcher"], attempts: 1)
        waitAndTap(app.buttons["Settings"], until: app.buttons["settings-close"])
        let voice = app.switches["settings-voice-calls"]
        for _ in 0..<10 where !voice.isHittable { app.swipeUp() }
        XCTAssertTrue(voice.isHittable)
        XCTAssertEqual(voice.label, "Voice", "Voice is a normal setting, not a prototype; the desktop's wording")
        func flip(_ toggle: XCUIElement) { toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap() }
        func isOn(_ toggle: XCUIElement) -> Bool { (toggle.value as? String) == "1" }
        let voiceWasOn = isOn(voice)
        let group = app.switches["settings-voice-group-calls"]
        if !voiceWasOn {
            XCTAssertFalse(group.exists, "Group calls needs Voice on")
            flip(voice)
        }
        XCTAssertTrue(group.waitForExistence(timeout: 5))
        for _ in 0..<4 where !group.isHittable { app.swipeUp() }
        XCTAssertFalse(isOn(group), "off by default")
        flip(group)
        XCTAssertTrue(waitFor(group, NSPredicate(format: "value == '1'"), timeout: 5))
        flip(group)
        XCTAssertTrue(waitFor(group, NSPredicate(format: "value == '0'"), timeout: 5))
        if !voiceWasOn {
            flip(voice)
            XCTAssertTrue(group.waitForNonExistence(timeout: 5), "hidden again with Voice off")
        }
    }

    /// UIKit can expose a native alert action through more than one AX node. Count distinct visible hit targets.
    private func removalActions(_ dialog: XCUIElement) throws -> (keep: XCUIElement, end: XCUIElement) {
        let nodes = dialog.buttons.allElementsBoundByIndex
        let details = nodes.map { "label=\($0.label) id=\($0.identifier) frame=\($0.frame) hittable=\($0.isHittable)" }.joined(separator: "\n")
        let tree = XCTAttachment(string: dialog.debugDescription + "\n" + details)
        print("GROUP_REMOVAL_ALERT_TREE \(dialog.debugDescription)"); print("GROUP_REMOVAL_BUTTONS\n" + details)
        tree.name = "group-removal-alert-actions"; tree.lifetime = .keepAlways; self.add(tree)
        let shot = XCTAttachment(screenshot: dialog.screenshot())
        shot.name = "group-removal-alert"; shot.lifetime = .keepAlways; self.add(shot)
        let visible = nodes.filter { $0.isHittable && !$0.frame.isEmpty }
        let positions = Set(visible.map { "\($0.label)@\(Int($0.frame.midX.rounded())):\(Int($0.frame.midY.rounded()))" })
        XCTAssertEqual(Set(visible.map(\.label)), Set(["Keep", "End call"]), "only the two intended visible actions")
        XCTAssertEqual(positions.count, 2, "two physical actions, regardless of duplicate AX nodes")
        XCTAssertEqual(dialog.buttons.matching(NSPredicate(format: "label == 'Cancel'")).count, 0, "no automatic Cancel")
        return (try XCTUnwrap(visible.first { $0.label == "Keep" }), try XCTUnwrap(visible.first { $0.label == "End call" }))
    }

    private func liveCall(_ extra: [String]) -> XCUIApplication {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-dispatch",
                             "--voice-mock", "--voice-mock-accepted"] + extra, attempts: 1)
        XCTAssertTrue(element(app, "voice-mic").waitForExistence(timeout: 15))
        element(app, "voice-mic").tap()
        XCTAssertTrue(waitFor(element(app, "voice-call-status"), NSPredicate(format: "label CONTAINS 'Live'"), timeout: 10))
        return app
    }

    func testAddIsAbsentWithGroupCallsOff() {
        let app = liveCall([])
        XCTAssertTrue(element(app, "voice-mute").exists)
        XCTAssertFalse(element(app, "voice-add").exists, "no Add control with the setting off")
        element(app, "voice-end").tap()
    }

    func testTwoLegMockCallAddsInPlaceAddressesAndEndsAll() throws {
        let app = liveCall(["--voice-group-mock"])
        let add = element(app, "voice-add")
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(add.frame.height, 44)
        // Add sits between Mute and Hang up.
        XCTAssertLessThan(element(app, "voice-mute").frame.minX, add.frame.minX)
        XCTAssertLessThan(add.frame.maxX, element(app, "voice-end").frame.minX)
        add.tap()

        // The list: Atlas can be picked; the Azure host is shown but can't join from the phone.
        let atlas = element(app, "voice-group-candidate-mock-host-b")
        XCTAssertTrue(atlas.waitForExistence(timeout: 5))
        let azure = element(app, "voice-group-unavailable-mock-host-c")
        XCTAssertTrue(azure.exists)
        XCTAssertTrue(azure.label.contains("Can't join from phone yet"))
        XCTAssertFalse(app.buttons["voice-group-next"].isEnabled, "nothing picked yet")
        atlas.tap()
        element(app, "voice-group-next").tap()

        // Consent: every destination and the cap, before anything connects.
        XCTAssertTrue(element(app, "voice-group-confirm").waitForExistence(timeout: 5))
        XCTAssertTrue(element(app, "voice-group-consent-mock-host-b").waitForExistence(timeout: 5))
        let cap = element(app, "voice-group-consent-cap")
        for _ in 0..<4 where !cap.exists { app.swipeUp() }
        XCTAssertTrue(cap.exists, "the cap is part of the consent")
        // §18: the host's relay line, word for word.
        let relayLine = element(app, "voice-group-consent-relay")
        for _ in 0..<4 where !relayLine.exists { app.swipeUp() }
        XCTAssertTrue(relayLine.exists, "both legs can take a relay: the line is part of the consent")
        XCTAssertTrue(relayLine.label.hasSuffix("hear each other: what one says is sent, as text, to the other's provider."))
        XCTAssertFalse(element(app, "voice-group-status").exists, "still a 1:1 call until confirmed")
        element(app, "voice-group-confirm").tap()

        // The same call, now a group: both legs, the one transcript, Atlas joining.
        let status = element(app, "voice-group-status")
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        XCTAssertTrue(waitFor(status, NSPredicate(format: "label ENDSWITH ' · Hear each other'"), timeout: 10),
                      "the line was shown, so the token went back and they hear each other")
        let atlasLeg = element(app, "voice-group-leg-mock-session-1-2")
        XCTAssertTrue(atlasLeg.waitForExistence(timeout: 10))
        XCTAssertTrue(element(app, "voice-group-leg-mock-session-1-1").exists)
        XCTAssertTrue(element(app, "voice-group-line-demo-b-1").waitForExistence(timeout: 10))
        XCTAssertTrue(element(app, "voice-group-line-demo-b-1").label.hasPrefix("Atlas:"), "speaker label on every line")
        XCTAssertTrue(app.staticTexts["Atlas joined"].waitForExistence(timeout: 5))
        XCTAssertFalse(element(app, "voice-add").isEnabled, "the call is full")

        // Talk to Atlas: Atlas is addressed (an indicator; who hears the mic follows the host's hearsMic).
        let address = element(app, "voice-group-address-mock-session-1-2")
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        address.tap()
        XCTAssertTrue(waitFor(atlasLeg, NSPredicate(format: "label CONTAINS 'Listening'"), timeout: 5))

        // Keep asking Atlas (§17): Atlas answers each time until Back to auto.
        let pin = element(app, "voice-group-pin-mock-session-1-2")
        for _ in 0..<4 where !pin.isHittable { app.swipeUp() }
        pin.tap()
        XCTAssertTrue(waitFor(atlasLeg, NSPredicate(format: "label CONTAINS 'answers each time'"), timeout: 5))
        let auto = element(app, "voice-group-auto")
        XCTAssertTrue(auto.waitForExistence(timeout: 5))
        XCTAssertFalse(element(app, "voice-group-pin-mock-session-1-2").exists, "already kept")
        auto.tap()
        XCTAssertTrue(waitFor(atlasLeg, NSPredicate(format: "NOT (label CONTAINS 'answers each time')"), timeout: 5))
        XCTAssertTrue(element(app, "voice-group-auto").waitForNonExistence(timeout: 5))

        // Removing the computer that started the call asks first, in the desktop's words; Keep keeps the call.
        let endPrimary = element(app, "voice-group-end-mock-session-1-1")
        for _ in 0..<4 where !endPrimary.isHittable { app.swipeUp() }
        endPrimary.tap()
        let dialog = app.alerts.firstMatch
        XCTAssertTrue(dialog.waitForExistence(timeout: 5), "the same two-action alert in every size class")
        let warning = dialog.staticTexts.matching(NSPredicate(format: "label ENDSWITH 'ends the call for everyone.' AND label BEGINSWITH 'Removing '")).firstMatch
        XCTAssertTrue(warning.exists, "the desktop's warning")
        let actions = try removalActions(dialog)
        actions.keep.tap()
        XCTAssertTrue(warning.waitForNonExistence(timeout: 5))
        XCTAssertTrue(element(app, "voice-group-status").exists, "Keep keeps the call")

        // Removing the primary ends every leg only after the destructive answer.
        endPrimary.tap()
        XCTAssertTrue(dialog.waitForExistence(timeout: 5))
        let confirmed = try removalActions(dialog)
        confirmed.end.tap()
        XCTAssertTrue(element(app, "voice-group-status").waitForNonExistence(timeout: 5))
        XCTAssertTrue(element(app, "voice-mic").waitForExistence(timeout: 10))
    }

    private func addAtlas(_ app: XCUIApplication) {
        let add = element(app, "voice-add")
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.tap()
        let atlas = element(app, "voice-group-candidate-mock-host-b")
        XCTAssertTrue(atlas.waitForExistence(timeout: 5))
        for _ in 0..<6 where !atlas.isHittable { app.swipeUp() }
        atlas.tap()
        XCTAssertTrue(app.buttons["voice-group-next"].isEnabled)
        element(app, "voice-group-next").tap()
        let confirm = element(app, "voice-group-confirm")
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertTrue(confirm.isHittable, "Confirm stays on screen")
        confirm.tap()
        XCTAssertTrue(element(app, "voice-group-address-mock-session-1-2").waitForExistence(timeout: 10))
    }

    func testAccessibilityXLInLandscapeKeepsEveryGroupControlReachable() {
        let app = liveCall(["--voice-group-mock", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])
        XCUIDevice.shared.orientation = .landscapeRight
        defer { XCUIDevice.shared.orientation = .portrait }
        addAtlas(app)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "group-call-ax-xl-landscape"; shot.lifetime = .keepAlways
        add(shot)
        for id in ["voice-mute", "voice-add", "voice-route", "voice-end"] {
            let control = element(app, id)
            XCTAssertTrue(control.exists, id)
            XCTAssertTrue(control.isHittable, id)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, id)
        }
        let address = element(app, "voice-group-address-mock-session-1-2")
        for _ in 0..<4 where !address.isHittable { element(app, "voice-group-leg-mock-session-1-1").swipeUp() }
        XCTAssertTrue(address.isHittable, "Talk to Atlas is reachable at AX-XL")
        address.tap()
        XCTAssertTrue(waitFor(element(app, "voice-group-leg-mock-session-1-2"), NSPredicate(format: "label CONTAINS 'Listening'"), timeout: 5))
        element(app, "voice-end").tap()
        XCTAssertTrue(element(app, "voice-group-status").waitForNonExistence(timeout: 5))
    }
}
