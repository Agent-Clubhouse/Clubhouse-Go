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
    private func open(_ largest: Bool = false, dispatcher: Bool = false, byHand: Bool = false) -> XCUIApplication {
        var flags = ["--companion-preview", "--companion-preview-context-window", "--companion-preview-chat-context",
                     "--companion-chat-controls-se-width", "--companion-sample-images", "--companion-preview-input-controls"]
        if largest { flags += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        if dispatcher {
            flags += ["--companion-preview-dispatcher", "--companion-preview-dispatcher-settings", "--companion-preview-start-dispatch"]
            if byHand { flags += ["--companion-preview-dispatcher-models-by-hand"] }
        } else { flags += ["--companion-preview-working-composer", "--companion-preview-assistive-keyboard"] }
        let app = launchApp(flags, attempts: 1)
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
    private func imageOutside(_ largest: Bool) throws {
        let app = open(largest)
        let editor = element(app, "companion-composer")
        editor.tap(); editor.typeText("Keep this draft")
        requireVisibleKeyboard(app, for: editor)
        capture(app, largest ? "SE AX XXXL keyboard" : "SE default keyboard")
        let state = try geometry(app)
        let card = try XCTUnwrap(state.frames["companion-composer-card-bounds"])
        let attach = try XCTUnwrap(state.frames["companion-attach"])
        XCTAssertLessThanOrEqual(card.width, 343.5, "Exercise SE-class width")
        XCTAssertLessThanOrEqual(attach.maxX + 6, card.minX, "Image attachment is outside the text/composer lens")
        XCTAssertFalse(card.intersects(attach), "No image control inside the text box")
        for id in ["companion-level-menu", "companion-attach", "companion-interrupt", "companion-send", "companion-dismiss-keyboard"] {
            let rect = try XCTUnwrap(state.frames[id])
            XCTAssertGreaterThanOrEqual(rect.width, 43.5, id)
            XCTAssertGreaterThanOrEqual(rect.height, 43.5, id)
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
    func testImageControlOutsideComposerAtSEWidth() throws { try imageOutside(false) }
    func testImageControlOutsideComposerAtSEWidthAXXXXL() throws { try imageOutside(true) }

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
        let options = app.buttons["companion-level-menu"]
        capture(app, largest ? "Dispatcher SE AX XXXL" : "Dispatcher SE")
        waitValue(options, contains: "Behavior: Standard")
        waitAndTap(options, until: element(app, "companion-dispatcher-behavior-menu"), attempts: 1)
        XCTAssertFalse(element(app, "companion-effort-menu").exists, "Dispatcher never offers the provider effort list")
        waitAndTap(element(app, "companion-dispatcher-behavior-menu"), until: element(app, "companion-dispatcher-behavior-light"), attempts: 1)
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
        waitValue(options, contains: "Behavior: \(byHand ? "Thorough" : "Light")")
        let evidence = element(app, "companion-input-command-evidence")
        waitValue(evidence, contains: "dispatcher.update")
        let command = evidence.value as? String ?? ""
        XCTAssertTrue(command.contains("\"behavior\":\"\(choice)\""), command)
        XCTAssertFalse(command.contains("\"effort\""), command)
        capture(app, largest ? "Dispatcher Behavior saved AX XXXL" : "Dispatcher Behavior saved")
    }
    func testDispatcherUsesBehaviorInsteadOfProviderEffortSE() { behavior(false, byHand: false) }
    func testDispatcherUsesBehaviorAXXXXLWithModelsByHandNote() { behavior(true, byHand: true) }
}
