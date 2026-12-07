import XCTest

/// Actual sample-desktop composers, capped at 375pt, with the system keyboard and menus.
@MainActor final class CompanionInputControlsUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "PRIVATE input controls \(name)"; shot.lifetime = .keepAlways; add(shot)
    }
    private func waitValue(_ value: XCUIElement, contains text: String) {
        XCTAssertTrue(waitFor(value, NSPredicate { _, _ in (value.value as? String ?? "").contains(text) }, timeout: 10))
    }
    private func open(_ largest: Bool = false, dispatcher: Bool = false, byHand: Bool = false, arguments: [String] = []) -> XCUIApplication {
        var flags = ["--companion-preview", "--companion-preview-context-window", "--companion-preview-chat-context",
                     "--companion-chat-controls-se-width", "--companion-sample-images", "--companion-preview-input-controls"]
        if largest { flags += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        if dispatcher {
            flags += ["--companion-preview-dispatcher", "--companion-preview-dispatcher-settings", "--companion-preview-dispatcher-chrome", "--companion-preview-start-dispatch"]
            if byHand { flags += ["--companion-preview-dispatcher-models-by-hand"] }
        } else { flags += ["--companion-preview-working-composer", "--companion-preview-assistive-keyboard"] }
        let app = launchApp(flags + arguments, attempts: 1)
        if !dispatcher {
            let home = app.buttons.matching(NSPredicate(format: "label == %@", "Home")).firstMatch
            if home.exists && !home.isSelected { home.tap() }
            let row = element(app, "agent-preview-studio-river")
            XCTAssertTrue(scrollTo(row, in: app))
            waitAndTap(row, until: app.buttons["companion-level-menu"], attempts: 1)
        }
        XCTAssertTrue(element(app, "companion-composer").waitForExistence(timeout: 10))
        return app
    }
    private struct Geometry {
        var frames: [String: CGRect] = [:]
        var values: [String: String] = [:]
        var counts: [String: Int] = [:]
    }
    private func geometry(_ app: XCUIApplication) throws -> Geometry {
        var result = Geometry()
        func visit(_ node: XCUIElementSnapshot) {
            let id = node.identifier
            if !id.isEmpty {
                result.counts[id, default: 0] += 1
                if result.frames[id] == nil || node.elementType == .button {
                    result.frames[id] = node.frame; result.values[id] = node.value as? String
                }
            }
            node.children.forEach(visit)
        }
        visit(try app.snapshot()); return result
    }
    private func imageInside(_ largest: Bool) throws {
        let app = open(largest)
        let editor = element(app, "companion-composer")
        editor.tap()
        let draftText = "Keep this draft\nSecond line wrapping across the full width of the composer without overlapping the photo button"
        editor.typeText(draftText)
        requireVisibleKeyboard(app, for: editor)
        capture(app, largest ? "SE AX XXXL keyboard" : "SE default keyboard")
        let state = try geometry(app)
        let card = try XCTUnwrap(state.frames["companion-composer-card-bounds"])
        let attach = try XCTUnwrap(state.frames["companion-attach"])
        let editorFrame = try XCTUnwrap(state.frames["companion-composer"])
        let controls = try XCTUnwrap(state.frames["companion-level-menu"])
        XCTAssertLessThanOrEqual(card.width, 343.5, "Exercise SE-class width")
        XCTAssertTrue(card.insetBy(dx: -1, dy: -1).contains(attach), "Image attachment sits inside the full-width composer card")
        XCTAssertGreaterThanOrEqual(attach.minX - card.minX, 5, "Image attachment clears the card's leading edge")
        XCTAssertLessThanOrEqual(attach.minX - card.minX, 12, "Image attachment is left-justified inside the composer card")
        XCTAssertLessThanOrEqual(attach.maxX, controls.minX + 1, "Image attachment sits to the left of chat controls without overlap")
        XCTAssertLessThanOrEqual(editorFrame.maxY, attach.minY + 1, "Typed text stays above the action row and never overlaps the photo button")
        XCTAssertGreaterThanOrEqual(editorFrame.width, card.width * 0.85, "Text box keeps the full composer width")
        for id in ["companion-attach", "companion-level-menu", "companion-interrupt", "companion-send", "companion-dismiss-keyboard"] {
            let rect = try XCTUnwrap(state.frames[id])
            XCTAssertGreaterThanOrEqual(rect.width, 43.5, id)
            XCTAssertGreaterThanOrEqual(rect.height, 43.5, id)
            XCTAssertTrue(card.insetBy(dx: -1, dy: -1).contains(rect), "\(id) stays inside the full-width card")
        }
        XCTAssertEqual(state.counts["companion-composer"], 1)
        XCTAssertEqual(state.values["companion-chat-controls-bounds"], "High", "Only effort, not context size, is visible beside the circle")
        XCTAssertEqual(element(app, "companion-attach").label, "Attach images")
        let draft = editor.value as? String
        element(app, "companion-attach").tap()
        XCTAssertTrue(element(app, "companion-attachment-thumbnail").waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, draft)
        XCTAssertTrue(editor.debugDescription.contains("Keyboard Focused"), "Adding the sample image preserves native editing focus")
        capture(app, largest ? "SE AX XXXL attached draft" : "SE attached draft")
    }
    func testImageControlInsideComposerAtSEWidth() throws { try imageInside(false) }
    func testImageControlInsideComposerAtSEWidthAXXXXL() throws { try imageInside(true) }

    func testContextWindowSizeRemovedFromVisibleInputCaption() {
        let app = open()
        let caption = element(app, "companion-chat-controls-bounds")
        XCTAssertTrue(caption.waitForExistence(timeout: 10))
        capture(app, "SE context caption")
        XCTAssertEqual(caption.value as? String, "High", "The input caption must not show a context token count")
        let spoken = app.buttons["companion-level-menu"].value as? String ?? ""
        XCTAssertTrue(spoken.contains("Context:") && spoken.contains("Reasoning effort:"), "Existing VoiceOver information remains available")
    }

    private func behavior(_ largest: Bool, byHand: Bool) {
        let app = open(largest, dispatcher: true, byHand: byHand)
        let behaviorButton = app.buttons["companion-dispatcher-behavior-menu"]
        XCTAssertTrue(behaviorButton.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["companion-level-menu"].exists, "Dispatcher composer omits regular agent model/effort/context controls")
        capture(app, largest ? "Dispatcher SE AX XXXL" : "Dispatcher SE")
        waitValue(behaviorButton, contains: "Standard")
        let editor = element(app, "companion-composer")
        editor.tap(); editor.typeText("Keep Dispatcher draft")
        requireVisibleKeyboard(app, for: editor)
        let draft = editor.value as? String
        for control in [behaviorButton, element(app, "companion-attach"), element(app, "companion-send")] {
            XCTAssertGreaterThanOrEqual(control.frame.width, 43.5)
            XCTAssertGreaterThanOrEqual(control.frame.height, 43.5)
        }
        waitAndTap(behaviorButton, until: element(app, "companion-dispatcher-behavior-light"), attempts: 1)
        for absent in ["companion-permissions-menu", "companion-model-menu", "companion-context-menu", "companion-effort-menu"] {
            XCTAssertFalse(element(app, absent).exists, "Dispatcher never offers regular agent control \(absent)")
        }
        for (id, label) in [("light", "Light"), ("standard", "Standard"), ("thorough", "Thorough")] {
            let choice = element(app, "companion-dispatcher-behavior-\(id)")
            XCTAssertTrue(choice.exists && choice.isEnabled)
            XCTAssertTrue(choice.label.contains(label), choice.label)
        }
        if byHand {
            XCTAssertTrue(element(app, "companion-dispatcher-behavior-note").exists)
            XCTAssertTrue(element(app, "companion-dispatcher-behavior-light").label.contains("Doesn’t check in on its own"))
        } else {
            XCTAssertTrue(element(app, "companion-dispatcher-behavior-standard").label.contains("Balanced models"))
        }
        capture(app, largest ? "Dispatcher Behavior choices AX XXXL by hand" : "Dispatcher Behavior choices")
        let choice = byHand ? "thorough" : "light"
        element(app, "companion-dispatcher-behavior-\(choice)").tap()
        waitValue(behaviorButton, contains: byHand ? "Thorough" : "Light")
        let evidence = element(app, "companion-input-command-evidence")
        waitValue(evidence, contains: "dispatcher.update")
        let command = evidence.value as? String ?? ""
        XCTAssertTrue(command.contains("\"behavior\":\"\(choice)\""), command)
        XCTAssertFalse(command.contains("\"effort\""), command)
        XCTAssertEqual(editor.value as? String, draft, "Behavior leaves the message draft intact")
        XCTAssertTrue(editor.debugDescription.contains("Keyboard Focused"), "Behavior keeps native editing focus")
        capture(app, largest ? "Dispatcher Behavior saved AX XXXL" : "Dispatcher Behavior saved")
    }
    func testDispatcherShowsAuthoritativeReceiptWhenRefreshFails() {
        let app = open(dispatcher: true, arguments: ["--companion-input-behavior-receipt-light", "--companion-input-behavior-refresh-fails"])
        let behaviorButton = app.buttons["companion-dispatcher-behavior-menu"]
        XCTAssertTrue(behaviorButton.waitForExistence(timeout: 10))
        waitValue(behaviorButton, contains: "Standard")
        waitAndTap(behaviorButton, until: element(app, "companion-dispatcher-behavior-thorough"), attempts: 1)
        element(app, "companion-dispatcher-behavior-thorough").tap()
        waitValue(behaviorButton, contains: "Light")
        let evidence = element(app, "companion-input-command-evidence")
        waitValue(evidence, contains: "\"behavior\":\"thorough\"")
        XCTAssertTrue(waitFor(evidence, NSPredicate { _, _ in
            guard let value = evidence.value as? String,
                  let prefix = value.components(separatedBy: ";").first,
                  let count = prefix.components(separatedBy: ": ").last.flatMap(Int.init) else { return false }
            return count > 0
        }, timeout: 10), "The post-write read actually fails")
        waitValue(behaviorButton, contains: "Light")
        waitAndTap(behaviorButton, until: element(app, "companion-dispatcher-behavior-light"), attempts: 1)
        XCTAssertFalse(app.staticTexts["Sample Behavior refresh failed."].exists, "Refresh failure cannot replace the saved receipt")
        capture(app, "Dispatcher authoritative Behavior receipt after failed refresh")
    }

    func testDispatcherUsesBehaviorInsteadOfProviderEffortSE() { behavior(false, byHand: false) }
    func testDispatcherUsesBehaviorAXXXXLWithModelsByHandNote() { behavior(true, byHand: true) }
}
