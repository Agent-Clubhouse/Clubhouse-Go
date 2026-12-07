import notify
import XCTest

/// Drives the real editor from the real composer, opened by a simulator-injected shake. No network. The
/// harness's fake service hashes and counts the image it receives, so these compare delivered bytes.
final class ScreenshotEditorUITests: XCTestCase {
    private var app: XCUIApplication!
    override func setUp() { continueAfterFailure = false; XCUIDevice.shared.orientation = .portrait }
    override func tearDown() { XCUIDevice.shared.orientation = .portrait }

    private func openComposer(_ arguments: String...) { openComposer(arguments) }
    private func openComposer(_ arguments: [String]) {
        app = XCUIApplication(); app.launchArguments = ["--callback", "--model-off"] + arguments; app.launch()
        XCTAssertTrue(app.buttons["open-sheet"].waitForExistence(timeout: 15))
        Thread.sleep(forTimeInterval: 0.5)
        notify_post("com.apple.UIKit.SimulatorShake")
        XCTAssertTrue(app.navigationBars["Send feedback"].waitForExistence(timeout: 5))
    }
    private var attachment: XCUIElement { app.descendants(matching: .any)["framebriar-attachment"] }
    private var canvas: XCUIElement { app.descendants(matching: .any)["framebriar-editor-canvas"] }
    private var undo: XCUIElement { app.buttons["framebriar-editor-undo"] }
    private var hint: XCUIElement { app.staticTexts["framebriar-editor-hint"] }
    private var canvasValue: String { canvas.value as? String ?? "" }

    /// Scrolls the form until `element`'s center is between the pinned bars, because a tap under one lands on the bar.
    /// With a long note or the keyboard up, either bar can be over it, and the form stays scrolled after the editor closes.
    /// On a small phone a row below the first screen isn't built yet, so one that doesn't exist counts as below.
    private func clear(_ element: XCUIElement) -> XCUIElement {
        let form = app.collectionViews.firstMatch
        // The form's margin, so a drag never starts on the image or the notes.
        let start = form.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5))
        for _ in 0..<8 {
            var top = app.navigationBars["Send feedback"].frame.maxY
            for id in ["framebriar-error", "framebriar-send-reason"] where app.staticTexts[id].exists { top = max(top, app.staticTexts[id].frame.maxY) }
            let bottom = app.staticTexts["framebriar-included"].frame.minY, y = element.exists ? element.frame.midY : bottom
            if y < top + 8 { start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 120))) }
            else if y > bottom - 8 { start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -120))) }
            else { break }
            Thread.sleep(forTimeInterval: 0.4)
        }
        return element
    }

    private func openEditor() {
        clear(attachment)
        XCTAssertTrue(attachment.waitForExistence(timeout: 5))
        clear(attachment).tap()
        XCTAssertTrue(canvas.waitForExistence(timeout: 5), "The image opens the editor. Image at \(attachment.frame), summary at \(app.staticTexts["framebriar-included"].frame)")
    }
    private func choose(_ tool: String) { app.buttons[tool].tap() }
    private func drag(from: CGVector, to: CGVector) {
        canvas.coordinate(withNormalizedOffset: from).press(forDuration: 0.1, thenDragTo: canvas.coordinate(withNormalizedOffset: to))
    }
    private func marks(_ expected: String) {
        wait(for: [expectation(for: NSPredicate(format: "value BEGINSWITH %@", expected), evaluatedWith: canvas)], timeout: 5)
    }
    private func send(expecting title: String = "Sent") {
        app.buttons["framebriar-send"].tap()
        let result = app.staticTexts["framebriar-result-title"]
        XCTAssertTrue(result.waitForExistence(timeout: 15))
        wait(for: [expectation(for: NSPredicate(format: "label == %@", title), evaluatedWith: result)], timeout: 15)
        app.buttons["framebriar-done"].tap()
        XCTAssertTrue(app.buttons["open-sheet"].waitForExistence(timeout: 5))
    }
    private func label(_ id: String) -> String { app.staticTexts[id].label }

    /// Uses generated pixels directly, never a shake or screen capture from another app.
    func testBarActionContrastWithBlackHostTint() {
        for dark in [false, true] {
            for increased in [false, true] {
                let appearance = ["--editor-black-tint", dark ? "--editor-dark" : "--editor-light"] + (increased ? ["--editor-high-contrast"] : [])
                app = XCUIApplication()
                app.launchArguments = ["--callback", "--no-capture"] + appearance
                app.launch()
                XCTAssertTrue(app.buttons["open-editor"].waitForExistence(timeout: 15))
                app.buttons["open-editor"].tap()
                XCTAssertTrue(canvas.waitForExistence(timeout: 5))
                let mode = "\(dark ? "dark" : "light")-\(increased ? "increased" : "standard")"
                let cancel = app.buttons["framebriar-editor-cancel"], done = app.buttons["framebriar-editor-done"]
                XCTAssertFalse(undo.isEnabled)
                Thread.sleep(forTimeInterval: 1)
                attach("Black-\(mode)-disabled")
                XCTAssertGreaterThanOrEqual(Pixels(app).contrast(in: undo.frame), 3, "\(mode): disabled Undo is readable")
                choose("Pen")
                drag(from: CGVector(dx: 0.2, dy: 0.2), to: CGVector(dx: 0.8, dy: 0.3))
                marks("1 mark")
                XCTAssertTrue(undo.isEnabled && undo.isHittable)
                Thread.sleep(forTimeInterval: 1)
                attach("Black-\(mode)-enabled")
                let editor = Pixels(app)
                for element in [cancel, undo, done] {
                    XCTAssertGreaterThanOrEqual(editor.contrast(in: element.frame), 4.5, "\(mode): \(element.label) is readable")
                }
                undo.tap()
                marks("0 marks")
                XCTAssertFalse(undo.isEnabled)
                cancel.tap()

                openComposer(["--tall-image"] + appearance)
                Thread.sleep(forTimeInterval: 1)
                attach("Black-\(mode)-composer")
                let composer = Pixels(app)
                for element in [app.navigationBars["Send feedback"].buttons["Cancel"], app.buttons["framebriar-send"]] {
                    XCTAssertGreaterThanOrEqual(composer.contrast(in: element.frame), 4.5, "\(mode): composer \(element.label) is readable")
                }
            }
        }
    }

    /// Cancel, Undo, Done and the composer's Cancel and Send look alike in the rendered pixels: same surface,
    /// text color, size, weight and target. Under the default tint and under a themed host.
    func testUndoCancelDoneAndSendMatch() {
        continueAfterFailure = true
        var runs: [(String, [String])] = []
        for dark in [false, true] {
            let appearance = [dark ? "--editor-dark" : "--editor-light"], name = dark ? "dark" : "light"
            runs += [(name + "-standard", appearance), (name + "-increased", appearance + ["--editor-high-contrast"]),
                     (name + "-themed", appearance + ["--host-theme"])]
        }
        for (mode, appearance) in runs {
            app = XCUIApplication()
            app.launchArguments = ["--callback", "--no-capture"] + appearance
            app.launch()
            XCTAssertTrue(app.buttons["open-editor"].waitForExistence(timeout: 15))
            app.buttons["open-editor"].tap()
            XCTAssertTrue(canvas.waitForExistence(timeout: 5))
            Thread.sleep(forTimeInterval: 1)
            XCTAssertFalse(undo.isEnabled)
            attach("Bars-\(mode)-editor-disabled")
            let disabled = Pixels(app).contrast(in: undo.frame)

            choose("Pen")
            drag(from: CGVector(dx: 0.2, dy: 0.2), to: CGVector(dx: 0.8, dy: 0.3))
            marks("1 mark")
            Thread.sleep(forTimeInterval: 1)
            attach("Bars-\(mode)-editor-enabled")
            let editor = Pixels(app)
            let cancel = editor.action(app.buttons["framebriar-editor-cancel"].frame)
            let peers = [("Undo", editor.action(undo.frame)), ("Done", editor.action(app.buttons["framebriar-editor-done"].frame))]
            for (name, peer) in peers {
                expectSameText(peer, cancel, "\(mode): \(name) and Cancel")
                XCTAssertEqual(peer.surface, cancel.surface, accuracy: 0.03, "\(mode): \(name)'s surface matches Cancel's")
                XCTAssertEqual(peer.height, cancel.height, accuracy: 1, "\(mode): \(name)'s target height")
            }
            XCTAssertGreaterThanOrEqual(disabled, 3, "\(mode): disabled Undo is readable")
            XCTAssertLessThan(disabled, peers[0].1.contrast * 0.6, "\(mode): disabled still looks disabled")

            openComposer(["--tall-image"] + appearance)
            Thread.sleep(forTimeInterval: 1)
            attach("Bars-\(mode)-composer")
            XCTAssertTrue(app.buttons["framebriar-send"].isEnabled)
            let composer = Pixels(app)
            let send = composer.action(app.buttons["framebriar-send"].frame)
            let back = composer.action(app.navigationBars["Send feedback"].buttons["Cancel"].frame)
            expectSameText(send, back, "\(mode): Send and the composer's Cancel")
            XCTAssertEqual(send.surface, back.surface, accuracy: 0.03, "\(mode): Send's surface")
            expectSameText(send, cancel, "\(mode): Send and the editor's actions")

            // With nothing to send, Send is dimmed like Undo with nothing to undo.
            openComposer(["--no-capture"] + appearance)
            Thread.sleep(forTimeInterval: 1)
            attach("Bars-\(mode)-composer-disabled")
            XCTAssertFalse(app.buttons["framebriar-send"].isEnabled)
            let unsendable = Pixels(app).action(app.buttons["framebriar-send"].frame)
            XCTAssertGreaterThanOrEqual(unsendable.contrast, 3, "\(mode): disabled Send is readable")
            XCTAssertLessThan(unsendable.contrast, send.contrast * 0.6, "\(mode): disabled Send looks disabled")
        }
    }

    private func expectSameText(_ a: Pixels.Action, _ b: Pixels.Action, _ what: String) {
        XCTAssertGreaterThanOrEqual(min(a.contrast, b.contrast), 4.5, "\(what) are readable")
        XCTAssertEqual(a.ink, b.ink, accuracy: 0.05, "\(what): text color")
        XCTAssertEqual(a.color, b.color, accuracy: 20, "\(what): hue")
        XCTAssertEqual(a.textHeight, b.textHeight, accuracy: 3, "\(what): text size")
        XCTAssertEqual(a.stroke, b.stroke, accuracy: 0.6, "\(what): weight")
    }

    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testZoomIsReportedAndMarksDontMoveTheImage() {
        openComposer(); openEditor()
        XCTAssertTrue(canvasValue.hasSuffix("100% zoom"), canvasValue)
        canvas.pinch(withScale: 3, velocity: 3)
        Thread.sleep(forTimeInterval: 0.5)
        let pinched = canvasValue
        XCTAssertFalse(pinched.hasSuffix(" 100% zoom"), "Pinch zooms under Move: \(pinched)")
        canvas.doubleTap()
        wait(for: [expectation(for: NSPredicate(format: "value ENDSWITH '100% zoom'"), evaluatedWith: canvas)], timeout: 5)
        canvas.doubleTap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertFalse(canvasValue.hasSuffix(" 100% zoom"), "Double-tap zooms in from the fit")

        // Under the pen a drag draws, and a pinch and a double-tap do nothing to the zoom.
        canvas.doubleTap()
        wait(for: [expectation(for: NSPredicate(format: "value ENDSWITH '100% zoom'"), evaluatedWith: canvas)], timeout: 5)
        choose("Pen")
        XCTAssertTrue(hint.label.contains("To hide something, choose Redact"), "The pen steers to the redaction tool")
        canvas.pinch(withScale: 3, velocity: 3)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(canvasValue.hasSuffix(" 100% zoom"), "No zoom while drawing: \(canvasValue)")
    }

    func testPenRedactUndoAndCancelKeepTheOriginalBytes() {
        openComposer(); openEditor()
        XCTAssertFalse(undo.isEnabled)
        choose("Pen")
        drag(from: CGVector(dx: 0.2, dy: 0.2), to: CGVector(dx: 0.8, dy: 0.3))
        marks("1 mark")
        choose("Redact")
        XCTAssertTrue(hint.label.contains("solid black") && hint.label.contains("only covers what you cover"))
        drag(from: CGVector(dx: 0.2, dy: 0.5), to: CGVector(dx: 0.8, dy: 0.7))
        marks("2 marks")
        XCTAssertTrue(undo.isEnabled)
        undo.tap()
        marks("1 mark")
        undo.tap()
        marks("0 marks")
        XCTAssertFalse(undo.isEnabled)
        drag(from: CGVector(dx: 0.2, dy: 0.5), to: CGVector(dx: 0.8, dy: 0.7))
        marks("1 mark")

        app.buttons["framebriar-editor-cancel"].tap()
        XCTAssertTrue(attachment.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["framebriar-captured-screen-note"].exists, "Still the capture")
        XCTAssertFalse(app.staticTexts["framebriar-edited-note"].exists)

        send()
        XCTAssertEqual(label("delivered-sha"), label("capture-sha"), "Cancel keeps the original, byte for byte")
    }

    func testDoneWithNoMarksChangesNothing() {
        openComposer(); openEditor()
        app.buttons["framebriar-editor-done"].tap()
        XCTAssertTrue(attachment.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["framebriar-edited-note"].exists)
        send()
        XCTAssertEqual(label("delivered-sha"), label("capture-sha"))
    }

    func testDoneReplacesTheImageAndSendDeliversTheFlattenedBytes() {
        openComposer(); openEditor()
        choose("Redact")
        drag(from: CGVector(dx: 0.1, dy: 0.2), to: CGVector(dx: 0.9, dy: 0.8))
        marks("1 mark")
        app.buttons["framebriar-editor-done"].tap()
        let note = app.staticTexts["framebriar-edited-note"]
        XCTAssertTrue(note.waitForExistence(timeout: 15), "The note says it's edited")
        XCTAssertTrue(note.label.contains("You edited this image") && note.label.contains("until you tap Send") && note.label.contains("Redact"))
        XCTAssertFalse(app.staticTexts["framebriar-captured-screen-note"].exists)

        // Coming back, the marks are still marks, until a Send.
        XCTAssertTrue(attachment.exists)
        openEditor()
        XCTAssertTrue(canvasValue.hasPrefix("1 mark"), "Still editable before any Send")
        app.buttons["framebriar-editor-cancel"].tap()
        XCTAssertTrue(note.waitForExistence(timeout: 5), "Cancel on a later visit keeps the edit")

        send()
        XCTAssertNotEqual(label("delivered-sha"), label("capture-sha"))
        XCTAssertNotEqual(label("delivered-sha"), "none")
        let before = Int(label("capture-black")) ?? 0, after = Int(label("delivered-black")) ?? 0
        XCTAssertGreaterThan(after, before + 10_000, "The redaction is in the delivered pixels")
    }

    func testRemoveAfterAnEditStartsOver() {
        openComposer(); openEditor()
        choose("Pen")
        drag(from: CGVector(dx: 0.2, dy: 0.2), to: CGVector(dx: 0.8, dy: 0.3))
        marks("1 mark")
        app.buttons["framebriar-editor-done"].tap()
        XCTAssertTrue(app.staticTexts["framebriar-edited-note"].waitForExistence(timeout: 15))
        app.buttons["framebriar-remove-attachment"].tap()
        XCTAssertFalse(attachment.exists)
        XCTAssertFalse(app.staticTexts["framebriar-edited-note"].exists)
        XCTAssertFalse(app.buttons["framebriar-send"].isEnabled, "Nothing to send, and the original doesn't come back")
    }

    func testATallScreenshotCanBeZoomedAndRedacted() {
        openComposer("--tall-image"); openEditor()
        XCTAssertTrue(canvasValue.hasSuffix(" 100% zoom"), "Opens fitted: \(canvasValue)")
        canvas.doubleTap()
        Thread.sleep(forTimeInterval: 0.5)
        let zoomed = Int(canvasValue.split(separator: " ").dropLast().last?.filter(\.isNumber) ?? "") ?? 0
        XCTAssertGreaterThan(zoomed, 300, "Double-tap fills the width, enough to read: \(canvasValue)")
        canvas.swipeUp()
        choose("Redact")
        drag(from: CGVector(dx: 0.1, dy: 0.3), to: CGVector(dx: 0.9, dy: 0.5))
        marks("1 mark")
        app.buttons["framebriar-editor-done"].tap()
        XCTAssertTrue(app.staticTexts["framebriar-edited-note"].waitForExistence(timeout: 15))
        send()
        XCTAssertGreaterThan(Int(label("delivered-black")) ?? 0, 10_000)
    }

    /// A synthetic `pinch(withScale: 2)` leaves an iPad at 100% with any image, with or without the composer's sheet,
    /// so it says nothing about zoom there. A larger scale gets through, and a small image zooms like a full-size one.
    func testASmallImageZooms() {
        openComposer("--square-image", "120"); openEditor()
        XCTAssertTrue(canvasValue.hasSuffix(" 100% zoom"), "Opens fitted: \(canvasValue)")
        canvas.pinch(withScale: 10, velocity: 5)
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertFalse(canvasValue.hasSuffix(" 100% zoom"), "Pinch zooms: \(canvasValue)")
        canvas.pinch(withScale: 0.1, velocity: -5)
        wait(for: [expectation(for: NSPredicate(format: "value ENDSWITH ' 100% zoom'"), evaluatedWith: canvas)], timeout: 5)
        canvas.doubleTap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertFalse(canvasValue.hasSuffix(" 100% zoom"), "Double-tap zooms: \(canvasValue)")
    }

    func testRotationKeepsMarksAndTheEditorUsable() {
        openComposer(); openEditor()
        choose("Redact")
        drag(from: CGVector(dx: 0.2, dy: 0.2), to: CGVector(dx: 0.8, dy: 0.4))
        marks("1 mark")
        XCUIDevice.shared.orientation = .landscapeLeft
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertTrue(canvas.exists && canvas.isHittable)
        marks("1 mark")
        XCTAssertTrue(app.buttons["framebriar-editor-done"].isHittable, "Done stays on screen in landscape")
        drag(from: CGVector(dx: 0.4, dy: 0.6), to: CGVector(dx: 0.6, dy: 0.9))
        marks("2 marks")
        XCUIDevice.shared.orientation = .portrait
        Thread.sleep(forTimeInterval: 1.5)
        marks("2 marks")
        app.buttons["framebriar-editor-done"].tap()
        XCTAssertTrue(app.staticTexts["framebriar-edited-note"].waitForExistence(timeout: 15))
        send()
        XCTAssertGreaterThan(Int(label("delivered-black")) ?? 0, Int(label("capture-black")) ?? 0)
    }

    func testAShakeWhileTheEditorIsOpenOpensNothingAndCapturesNothing() {
        openComposer(); openEditor()
        choose("Redact")
        drag(from: CGVector(dx: 0.2, dy: 0.2), to: CGVector(dx: 0.8, dy: 0.4))
        marks("1 mark")
        Thread.sleep(forTimeInterval: 2.5) // Past the cooldown from opening, so only the guards can refuse it.
        notify_post("com.apple.UIKit.SimulatorShake")
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(canvas.exists, "The editor is still in front")
        marks("1 mark")
        XCTAssertFalse(app.navigationBars["Send feedback"].isHittable, "No second composer over it")

        app.buttons["framebriar-editor-cancel"].tap()
        XCTAssertTrue(attachment.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 2.5)
        notify_post("com.apple.UIKit.SimulatorShake") // Back on the composer, which is also still open.
        Thread.sleep(forTimeInterval: 1)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["open-sheet"].waitForExistence(timeout: 5))
        wait(for: [expectation(for: NSPredicate(format: "label != '0'"), evaluatedWith: app.staticTexts["count-chain"])], timeout: 5)
        XCTAssertEqual(label("count-perform"), "1", "Only the shake that opened the composer")
        XCTAssertEqual(label("count-capture"), "1", "Nothing captured the editor")
        // The harness's last row, which a small phone doesn't build until it's scrolled to.
        if !app.staticTexts["composer-state"].exists { app.swipeUp() }
        XCTAssertEqual(label("composer-state"), "closed", "The open count balances after the cover")
    }

    /// A host's own composer doesn't count as open on the model, so only the editor's guard can refuse this.
    func testAShakeWhileTheEditorIsOpenWithNoComposerOpensNothing() {
        app = XCUIApplication(); app.launchArguments = ["--callback"]; app.launch()
        XCTAssertTrue(app.buttons["open-editor"].waitForExistence(timeout: 15))
        app.buttons["open-editor"].tap()
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 2.5)
        notify_post("com.apple.UIKit.SimulatorShake")
        Thread.sleep(forTimeInterval: 1)
        XCTAssertFalse(app.navigationBars["Send feedback"].exists, "No composer over the editor")
        app.buttons["framebriar-editor-cancel"].tap()
        XCTAssertTrue(app.buttons["open-sheet"].waitForExistence(timeout: 5))
        wait(for: [expectation(for: NSPredicate(format: "label != '0'"), evaluatedWith: app.staticTexts["count-chain"])], timeout: 5)
        XCTAssertEqual(label("count-perform"), "0")
        XCTAssertEqual(label("count-capture"), "0", "The editor was never captured")
    }

    func testAShakeAfterTheComposerClosesStillWorks() {
        openComposer(); openEditor()
        app.buttons["framebriar-editor-cancel"].tap()
        XCTAssertTrue(attachment.waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["open-sheet"].waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 2.5)
        notify_post("com.apple.UIKit.SimulatorShake")
        XCTAssertTrue(app.navigationBars["Send feedback"].waitForExistence(timeout: 5), "The editor's guard ended with it")
    }

    func testOfflineSendAfterAnEditSaysSavedAndTheEditorIsGone() {
        openComposer("--offline"); openEditor()
        choose("Redact")
        drag(from: CGVector(dx: 0.2, dy: 0.2), to: CGVector(dx: 0.8, dy: 0.4))
        marks("1 mark")
        app.buttons["framebriar-editor-done"].tap()
        XCTAssertTrue(app.staticTexts["framebriar-edited-note"].waitForExistence(timeout: 15))
        app.buttons["framebriar-send"].tap()
        let result = app.staticTexts["framebriar-result-title"]
        XCTAssertTrue(result.waitForExistence(timeout: 15))
        wait(for: [expectation(for: NSPredicate(format: "label == 'Saved, will send when online'"), evaluatedWith: result)], timeout: 15)
        XCTAssertFalse(attachment.exists, "After commit there's no image to open the editor from")
        XCTAssertFalse(canvas.exists)
    }

    func testEnrollmentChangeKeepsTheEditForANewSend() {
        openComposer("--reenroll-after-open"); openEditor()
        choose("Redact")
        drag(from: CGVector(dx: 0.1, dy: 0.2), to: CGVector(dx: 0.9, dy: 0.8))
        marks("1 mark")
        app.buttons["framebriar-editor-done"].tap()
        XCTAssertTrue(app.staticTexts["framebriar-edited-note"].waitForExistence(timeout: 15))
        Thread.sleep(forTimeInterval: 2)
        app.buttons["framebriar-send"].tap()
        XCTAssertTrue(app.staticTexts["framebriar-error"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["framebriar-edited-final-note"].exists, "The edited image stays, and is final now")
        XCTAssertFalse(app.staticTexts["framebriar-edited-note"].exists)
        XCTAssertFalse(app.staticTexts["framebriar-result-title"].exists, "Nothing sends until a new Send")
        send()
        XCTAssertNotEqual(label("delivered-sha"), label("capture-sha"), "The original doesn't come back")
        XCTAssertGreaterThan(Int(label("delivered-black")) ?? 0, (Int(label("capture-black")) ?? 0) + 10_000)
    }

    // MARK: ink

    func testEachInkReachesTheDeliveredBytes() {
        openComposer("--tall-image"); openEditor()
        choose("Pen")
        var count = 0
        for (index, ink) in ["red", "yellow", "blue", "white"].enumerated() {
            let swatch = app.buttons["framebriar-editor-ink-\(ink)"]
            XCTAssertTrue(swatch.waitForExistence(timeout: 5), ink)
            swatch.tap()
            XCTAssertTrue(swatch.isSelected, "\(ink) is the selected ink")
            let y = 0.2 + Double(index) * 0.15
            drag(from: CGVector(dx: 0.3, dy: y), to: CGVector(dx: 0.7, dy: y))
            count += 1
            marks("\(count) mark")
        }
        XCTAssertTrue(hint.label.contains("To hide something, choose Redact"), "Any ink is still not redaction")
        app.buttons["framebriar-editor-done"].tap()
        XCTAssertTrue(app.staticTexts["framebriar-edited-note"].waitForExistence(timeout: 15))
        send()
        XCTAssertEqual(label("delivered-inks"), "red yellow blue white")
    }

    // MARK: Clear edits

    private func clearEdits(confirming text: String) {
        let clear = app.buttons["framebriar-editor-clear"]
        XCTAssertTrue(clear.isEnabled)
        clear.tap()
        let title = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5), "The confirmation says: \(text)")
        let confirm = app.buttons["framebriar-editor-clear-confirm"]
        // iOS 26 reports the id on more than one element of the dialog.
        (confirm.exists ? confirm.firstMatch : app.sheets.buttons["Clear edits"].firstMatch).tap()
    }

    func testClearEditsBeforeSendConfirmsAndBringsTheOriginalBack() {
        openComposer(); openEditor()
        XCTAssertFalse(app.buttons["framebriar-editor-clear"].isEnabled, "Nothing to clear yet")
        choose("Redact")
        drag(from: CGVector(dx: 0.1, dy: 0.2), to: CGVector(dx: 0.9, dy: 0.8))
        marks("1 mark")
        app.buttons["framebriar-editor-done"].tap()
        XCTAssertTrue(app.staticTexts["framebriar-edited-note"].waitForExistence(timeout: 15))

        openEditor()
        marks("1 mark")
        undo.tap()
        marks("0 marks")
        app.buttons["framebriar-editor-cancel"].tap()
        XCTAssertTrue(app.staticTexts["framebriar-edited-note"].waitForExistence(timeout: 5), "Cancel keeps the edit")

        openEditor()
        marks("1 mark")
        clearEdits(confirming: "including anything you covered")
        marks("0 marks")
        app.buttons["framebriar-editor-done"].tap()
        XCTAssertTrue(app.staticTexts["framebriar-captured-screen-note"].waitForExistence(timeout: 15), "It's the capture again")
        XCTAssertFalse(app.staticTexts["framebriar-edited-note"].exists)
        send()
        XCTAssertEqual(Int(label("delivered-black")), Int(label("capture-black")), "No redaction in the delivered pixels")
    }

    /// The boundary: once Send was tapped, covered pixels can never come back, whatever happens to that save.
    func testRedactThenAFailedSendThenClearKeepsTheRedaction() {
        openComposer("--fail-first-save"); openEditor()
        choose("Redact")
        drag(from: CGVector(dx: 0.1, dy: 0.2), to: CGVector(dx: 0.9, dy: 0.8))
        marks("1 mark")
        app.buttons["framebriar-editor-done"].tap()
        XCTAssertTrue(app.staticTexts["framebriar-edited-note"].waitForExistence(timeout: 15))

        app.buttons["framebriar-send"].tap()
        let error = app.staticTexts["framebriar-error"]
        XCTAssertTrue(error.waitForExistence(timeout: 10))
        XCTAssertTrue(error.label.hasPrefix("Couldn't confirm this saved"), error.label)
        let final = app.staticTexts["framebriar-edited-final-note"]
        XCTAssertTrue(final.waitForExistence(timeout: 5))
        XCTAssertTrue(final.label.contains("can't be undone") && final.label.contains("stays covered"), final.label)

        openEditor()
        marks("0 marks")
        XCTAssertFalse(app.buttons["framebriar-editor-clear"].isEnabled, "Nothing here can be cleared: the redaction is part of the image")
        choose("Pen")
        drag(from: CGVector(dx: 0.2, dy: 0.1), to: CGVector(dx: 0.8, dy: 0.1))
        marks("1 mark")
        clearEdits(confirming: "stays covered")
        marks("0 marks")
        app.buttons["framebriar-editor-done"].tap()
        XCTAssertTrue(final.waitForExistence(timeout: 5))
        send()
        XCTAssertGreaterThan(Int(label("delivered-black")) ?? 0, (Int(label("capture-black")) ?? 0) + 10_000, "The redaction is still in the delivered pixels")
    }

    // MARK: Include screenshot

    private var includeSwitch: XCUIElement { app.switches["framebriar-screenshot-switch"].switches.firstMatch }
    private var included: String { app.staticTexts["framebriar-included"].label }

    func testAnUncheckedScreenshotSendsNoMediaAndTheSummarySaysSo() {
        openComposer()
        XCTAssertEqual(included, "Included: screenshot", "On by default when an image is attached")
        clear(includeSwitch).tap()
        XCTAssertEqual(included, "Included: screenshot left out")
        XCTAssertTrue(app.staticTexts["framebriar-screenshot-left-out-note"].exists)
        XCTAssertFalse(app.buttons["framebriar-send"].isEnabled, "Nothing left to send")
        XCTAssertEqual(app.staticTexts["framebriar-send-reason"].label, "Add a note or include a screenshot to send.")
        let notes = app.textViews["framebriar-notes"]
        clear(notes).tap(); notes.typeText("Just text")
        XCTAssertEqual(included, "Included: note · screenshot left out")
        send()
        XCTAssertEqual(label("reports-posted"), "1")
        XCTAssertEqual(label("reports-with-media"), "0")
        XCTAssertEqual(label("delivered-sha"), "none", "No image on the wire")
    }

    func testRecheckingBeforeSendRestoresTheSameEditWithItsMarks() {
        openComposer(); openEditor()
        choose("Redact")
        drag(from: CGVector(dx: 0.1, dy: 0.2), to: CGVector(dx: 0.9, dy: 0.8))
        marks("1 mark")
        app.buttons["framebriar-editor-done"].tap()
        XCTAssertTrue(app.staticTexts["framebriar-edited-note"].waitForExistence(timeout: 15))
        clear(includeSwitch).tap()
        XCTAssertFalse(app.staticTexts["framebriar-edited-note"].exists)
        clear(includeSwitch).tap()
        XCTAssertTrue(app.staticTexts["framebriar-edited-note"].waitForExistence(timeout: 5))
        openEditor()
        marks("1 mark")
        app.buttons["framebriar-editor-cancel"].tap()
        XCTAssertTrue(attachment.waitForExistence(timeout: 5))
        send()
        XCTAssertGreaterThan(Int(label("delivered-black")) ?? 0, (Int(label("capture-black")) ?? 0) + 10_000)
    }

    /// Send ends reversibility even for an image left out of that Send.
    func testAFailedSendWhileUncheckedLeavesOnlyTheFlattenedImageWhenRechecked() {
        openComposer("--fail-first-save"); openEditor()
        choose("Redact")
        drag(from: CGVector(dx: 0.1, dy: 0.2), to: CGVector(dx: 0.9, dy: 0.8))
        marks("1 mark")
        app.buttons["framebriar-editor-done"].tap()
        XCTAssertTrue(app.staticTexts["framebriar-edited-note"].waitForExistence(timeout: 15))
        clear(includeSwitch).tap()
        let notes = app.textViews["framebriar-notes"]
        clear(notes).tap(); notes.typeText("Just text")
        app.buttons["framebriar-send"].tap()
        XCTAssertTrue(app.staticTexts["framebriar-error"].waitForExistence(timeout: 10))

        clear(includeSwitch).tap()
        XCTAssertTrue(app.staticTexts["framebriar-edited-final-note"].waitForExistence(timeout: 5))
        openEditor()
        marks("0 marks")
        app.buttons["framebriar-editor-cancel"].tap()
        XCTAssertTrue(attachment.waitForExistence(timeout: 5))
        send()
        XCTAssertGreaterThan(Int(label("delivered-black")) ?? 0, (Int(label("capture-black")) ?? 0) + 10_000)
    }
}

/// A portrait screenshot's pixels, to judge what's drawn rather than which colors the source names.
private struct Pixels {
    /// How one bar button is drawn.
    struct Action {
        var surface = 0.0, ink = 0.0, contrast = 0.0, stroke = 0.0, textHeight = 0.0, color = 0.0, height = 0.0
    }
    private let width: Int, height: Int, scale: CGFloat
    private var bytes: [UInt8]

    init(_ app: XCUIApplication) {
        let image = app.screenshot().image.cgImage!
        width = image.width; height = image.height
        scale = CGFloat(image.width) / app.frame.width
        bytes = [UInt8](repeating: 0, count: width * height * 4)
        let (w, h) = (width, height)
        bytes.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
                .draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
    }

    /// Rows of byte offsets in the middle of `frame`, inset past a button's glass edge.
    private func rows(_ frame: CGRect) -> [[Int]] {
        let inner = frame.insetBy(dx: min(6, frame.width / 8), dy: frame.height / 5)
        return (max(0, Int(inner.minY * scale))..<min(height, Int(inner.maxY * scale))).map { y in
            (max(0, Int(inner.minX * scale))..<min(width, Int(inner.maxX * scale))).map { (y * width + $0) * 4 }
        }
    }
    private func luminance(_ i: Int) -> Double {
        func linear(_ byte: UInt8) -> Double { let c = Double(byte) / 255; return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(bytes[i]) + 0.7152 * linear(bytes[i + 1]) + 0.0722 * linear(bytes[i + 2])
    }

    private func saturation(_ i: Int) -> Int {
        let channels = [bytes[i], bytes[i + 1], bytes[i + 2]].map { Int($0) }
        return channels.max()! - channels.min()!
    }

    func contrast(in frame: CGRect) -> Double { action(frame).contrast }

    /// The surface is the median, as text covers well under half of a button. The ink is the farthest from it,
    /// by the 99th percentile to skip stray antialiasing. Stroke is twice the ink's area over its perimeter, which
    /// is about a stem's width whatever the letters: semibold comes out some 1.4 pixels over regular.
    func action(_ frame: CGRect) -> Action {
        let offsets = rows(frame), values = offsets.map { $0.map(luminance) }
        let all = values.flatMap { $0 }.sorted()
        var result = Action()
        result.surface = all[all.count / 2]
        func ratio(_ other: Double) -> Double { (max(result.surface, other) + 0.05) / (min(result.surface, other) + 0.05) }
        let low = all[all.count / 100], high = all[all.count * 99 / 100]
        result.ink = ratio(low) > ratio(high) ? low : high
        result.contrast = ratio(result.ink)
        result.height = frame.height
        // Halfway as perceived (sRGB), so light and dark text thicken alike.
        func gamma(_ l: Double) -> Double { pow(l, 1 / 2.2) }
        let surface = gamma(result.surface), half = (gamma(result.ink) - surface) / 2
        let ink: [[Double]] = values.map { $0.map { max(0, min(1, (gamma($0) - surface) / (half * 2))) } }
        var area = 0.0, edge = 0.0, inked: [Int] = []
        for (y, line) in ink.enumerated() {
            for (x, value) in line.enumerated() {
                area += value
                if x > 0 { edge += abs(value - line[x - 1]) }
                if y > 0 { edge += abs(value - ink[y - 1][x]) }
            }
            if line.contains(where: { $0 >= 0.5 }) { inked.append(y) }
        }
        result.stroke = edge > 0 ? 2 * area / edge : 0
        result.textHeight = inked.isEmpty ? 0 : Double(inked.last! - inked.first! + 1)
        let colors: [Int] = offsets.flatMap { $0 }.map { saturation($0) }.sorted()
        result.color = Double(colors[colors.count * 99 / 100])
        return result
    }
}
