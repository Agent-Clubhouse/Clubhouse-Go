import notify
import XCTest

/// Drives the real composer against the harness's fake transport. No network. Opened by a simulator-injected shake.
final class ComposerUITests: XCTestCase {
    private var app: XCUIApplication!
    override func setUp() { continueAfterFailure = false }

    private func open(_ arguments: String...) {
        app = XCUIApplication(); app.launchArguments = ["--callback"] + arguments; app.launch()
        XCTAssertTrue(app.buttons["open-sheet"].waitForExistence(timeout: 15))
        Thread.sleep(forTimeInterval: 0.5)
        notify_post("com.apple.UIKit.SimulatorShake")
        XCTAssertTrue(app.navigationBars["Send feedback"].waitForExistence(timeout: 5))
    }
    private var send: XCUIElement { app.buttons["framebriar-send"] }
    private var included: String { app.staticTexts["framebriar-included"].label }

    func testOneScreenSummarySwitchAndAlwaysVisibleSend() {
        open()
        XCTAssertTrue(send.isHittable, "Send is in the top bar")
        XCTAssertFalse(app.buttons["Review feedback"].exists, "There is no Review step")
        XCTAssertEqual(included, "Included: screenshot · recent diagnostics (2 events)")
        XCTAssertTrue(send.isEnabled, "The attached screenshot alone is sendable")

        let toggle = app.switches["framebriar-diagnostics-switch"]
        toggle.switches.firstMatch.tap()
        XCTAssertEqual(included, "Included: screenshot · diagnostics left out")
        toggle.switches.firstMatch.tap()
        XCTAssertEqual(included, "Included: screenshot · recent diagnostics (2 events)", "Switching back doesn't recapture")
    }

    func testRemovingTheOnlyContentDisablesSendAndSaysWhy() {
        open()
        app.buttons["framebriar-remove-attachment"].tap()
        XCTAssertFalse(app.descendants(matching: .any)["framebriar-attachment"].exists)
        XCTAssertFalse(send.isEnabled)
        XCTAssertEqual(app.staticTexts["framebriar-send-reason"].label, "Add a note or include a screenshot to send.")
        let notes = app.textViews["framebriar-notes"]
        notes.tap(); notes.typeText("It broke")
        XCTAssertTrue(send.isEnabled)
        XCTAssertFalse(app.staticTexts["framebriar-send-reason"].exists)
        XCTAssertEqual(included, "Included: note · recent diagnostics (2 events)")
    }

    func testSendShowsSent() {
        open()
        send.tap()
        let title = app.staticTexts["framebriar-result-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        let sent = NSPredicate(format: "label == 'Sent'")
        wait(for: [expectation(for: sent, evaluatedWith: title)], timeout: 10)
        XCTAssertEqual(app.staticTexts["framebriar-result-detail"].label, "The service confirmed it received your report.")
        app.buttons["framebriar-done"].tap()
        XCTAssertTrue(app.buttons["open-sheet"].waitForExistence(timeout: 5))
    }

    func testModelOffShowsNoDiagnosticsOrSwitch() {
        open("--model-off")
        XCTAssertEqual(included, "Included: screenshot")
        XCTAssertFalse(app.switches["framebriar-diagnostics-switch"].exists, "No telemetry, so nothing to switch")
    }

    func testOverrideAppliesToTheFirstComposerOnly() {
        open("--model-off", "--override-on")
        XCTAssertEqual(included, "Included: screenshot · recent diagnostics (2 events)")
        XCTAssertTrue(app.switches["framebriar-diagnostics-switch"].exists)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["open-sheet"].waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 2.5)
        notify_post("com.apple.UIKit.SimulatorShake")
        XCTAssertTrue(app.navigationBars["Send feedback"].waitForExistence(timeout: 5))
        XCTAssertEqual(included, "Included: screenshot", "A cancelled override doesn't reach the next composer")
    }

    func testEnrollmentChangeDropsTheOverrideInTheSameComposer() {
        open("--model-off", "--override-on", "--reenroll-after-open", "--no-capture")
        let notes = app.textViews["framebriar-notes"]
        notes.tap(); notes.typeText("It broke")
        XCTAssertEqual(included, "Included: note · recent diagnostics (2 events)")
        Thread.sleep(forTimeInterval: 2)
        send.tap()
        XCTAssertTrue(app.staticTexts["framebriar-error"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["framebriar-error"].label, "Your enrollment changed while this was open, so nothing was saved or sent. Your note and image are still here. Check what's included, then tap Send.")
        XCTAssertEqual(included, "Included: note", "The new draft uses the model's mode")
        XCTAssertFalse(app.switches["framebriar-diagnostics-switch"].exists)
        XCTAssertFalse(app.staticTexts["framebriar-result-title"].exists, "Nothing sends until a new Send")
        send.tap()
        let title = app.staticTexts["framebriar-result-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        wait(for: [expectation(for: NSPredicate(format: "label == 'Sent'"), evaluatedWith: title)], timeout: 10)
    }

    func testNoCaptureOpensTextOnlyAndSendsANote() {
        open("--no-capture", "--model-off")
        // Rows on both sides of the image's place are built, so its absence means something on a small phone.
        let start = app.collectionViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5))
        for _ in 0..<6 where !app.buttons["What this means"].exists { start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -80))) }
        XCTAssertTrue(app.buttons["Add screenshot"].exists && app.buttons["What this means"].exists, "The rows either side of the image's place")
        XCTAssertFalse(app.descendants(matching: .any)["framebriar-attachment"].exists)
        for _ in 0..<6 where !app.textViews["framebriar-notes"].isHittable { start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 80))) }
        XCTAssertFalse(app.switches["framebriar-screenshot-switch"].exists, "Nothing to leave out")
        XCTAssertFalse(app.staticTexts["framebriar-screenshot-unavailable"].exists, "Capture was off, so nothing's missing")
        XCTAssertTrue(app.buttons["Add screenshot"].exists, "The gallery path is still here")
        let notes = app.textViews["framebriar-notes"]
        notes.tap(); notes.typeText("It broke")
        XCTAssertTrue(send.isEnabled)
        XCTAssertEqual(included, "Included: note")
    }

    func testAnUnavailableScreenshotSaysWhyAndDoesntBlockANote() {
        open("--no-capture", "--model-off", "--unavailable-secure")
        let reason = app.staticTexts["framebriar-screenshot-unavailable"]
        XCTAssertTrue(reason.waitForExistence(timeout: 5))
        XCTAssertTrue(reason.label.contains("secure text field") && reason.label.contains("You can still send a note"), reason.label)
        let notes = app.textViews["framebriar-notes"]
        notes.tap(); notes.typeText("It broke")
        send.tap()
        let title = app.staticTexts["framebriar-result-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        wait(for: [expectation(for: NSPredicate(format: "label == 'Sent'"), evaluatedWith: title)], timeout: 10)
    }

    func testOfflineSendSaysSaved() {
        open("--offline")
        send.tap()
        let title = app.staticTexts["framebriar-result-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        wait(for: [expectation(for: NSPredicate(format: "label == 'Saved, will send when online'"), evaluatedWith: title)], timeout: 10)
        app.buttons["framebriar-done"].tap()
        XCTAssertTrue(app.buttons["open-sheet"].waitForExistence(timeout: 5))
    }
}

/// The composer and editor at the largest text size, on the smallest phone. Run on a 375 pt simulator to mean that.
/// The harness's own form is lazy too, so these wait for its first row rather than `open-sheet`.
final class LargeTextUITests: XCTestCase {
    private var app: XCUIApplication!
    override func setUp() { continueAfterFailure = false; XCUIDevice.shared.orientation = .portrait }
    override func tearDown() { XCUIDevice.shared.orientation = .portrait }

    private var pinnedBar = false
    private func open(size: String = "AccessibilityXXXL", _ arguments: String...) { open(size: size, arguments: arguments) }
    private func open(size: String, arguments: [String]) {
        pinnedBar = !size.hasPrefix("Accessibility")
        app = XCUIApplication()
        app.launchArguments = ["--callback", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategory\(size)"] + arguments
        app.launch()
        XCTAssertTrue(app.staticTexts["count-chain"].waitForExistence(timeout: 15))
        Thread.sleep(forTimeInterval: 0.5)
        notify_post("com.apple.UIKit.SimulatorShake")
        XCTAssertTrue(nav.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 0.5)
    }
    private var nav: XCUIElement { app.navigationBars["Send feedback"] }
    private var send: XCUIElement { app.buttons["framebriar-send"] }
    private var summary: XCUIElement { app.staticTexts["framebriar-included"] }
    private var attachment: XCUIElement { app.descendants(matching: .any)["framebriar-attachment"] }
    private var canvas: XCUIElement { app.descendants(matching: .any)["framebriar-editor-canvas"] }
    private var zoom: Int { Int((canvas.value as? String ?? "").split(separator: " ").dropLast().last?.filter(\.isNumber) ?? "") ?? -1 }

    /// The part of the screen the form shows: below the top bars, above the keyboard.
    private var band: ClosedRange<CGFloat> {
        var top = nav.frame.maxY
        for id in ["framebriar-error", "framebriar-send-reason"] where app.staticTexts[id].exists { top = max(top, min(app.staticTexts[id].frame.maxY, top + 200)) }
        // The suggestion bar shows above the frame the keyboard reports.
        let bottom = app.keyboards.firstMatch.exists ? app.keyboards.firstMatch.frame.minY - 44 : app.windows.firstMatch.frame.maxY
        return top...(pinnedBar ? min(bottom, summary.frame.minY - 8) : bottom)
    }
    /// Scrolls as a person would, from the margin of the visible form, until `element` is built and its center is visible.
    /// Rows off screen aren't in the tree, so it looks down the form and then back up.
    @discardableResult private func reach(_ element: XCUIElement, _ name: String, above: Bool = false) -> XCUIElement {
        for step in 0..<60 {
            let visible = band
            if element.exists, visible.contains(element.frame.midY) { return element }
            let down = element.exists ? element.frame.midY > visible.upperBound : (step < 30) != above
            // The title bar's left edge is the sheet's, which is inset in landscape.
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: nav.frame.minX + 8, dy: (visible.lowerBound + visible.upperBound) / 2))
            let travel = (visible.upperBound - visible.lowerBound) * 0.35
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: down ? -travel : travel)))
            Thread.sleep(forTimeInterval: 0.4)
        }
        if element.exists, band.contains(element.frame.midY) { return element }
        XCTFail("Couldn't scroll to \(name). Form \(band), element \(element.exists ? "\(element.frame)" : "not built")")
        return element
    }
    private func draw(_ from: CGVector, _ to: CGVector) {
        canvas.coordinate(withNormalizedOffset: from).press(forDuration: 0.1, thenDragTo: canvas.coordinate(withNormalizedOffset: to))
    }
    private func marks(_ expected: String) {
        wait(for: [expectation(for: NSPredicate(format: "value BEGINSWITH %@", expected), evaluatedWith: canvas)], timeout: 5)
    }
    private func expectOnScreen(_ element: XCUIElement, _ name: String) {
        XCTAssertTrue(element.exists && element.isHittable, name)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(element.frame), "\(name) at \(element.frame)")
    }

    func testLargestTypeReachesTheAttachmentAndEveryControl() {
        open()
        // Nothing pins below the form, the summary is on screen when the form opens, and it scrolls away with the form.
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertLessThan(summary.frame.minY - nav.frame.maxY, 60, "The summary opens right under the title, with no gap above it: \(summary.frame)")
        XCTAssertTrue(band.contains(summary.frame.midY), "On screen at open: \(summary.frame)")
        XCTAssertEqual(summary.label, "Included: screenshot · recent diagnostics (2 events)", "Same words as at any size")
        XCTAssertTrue(send.isHittable, "Send is in the top bar")

        let diagnostics = app.switches["framebriar-diagnostics-switch"]
        reach(diagnostics, "logs switch").switches.firstMatch.tap()
        reach(summary, "summary")
        XCTAssertEqual(summary.label, "Included: screenshot · diagnostics left out", "The switch still drives the summary")
        reach(diagnostics, "logs switch").switches.firstMatch.tap()

        // A note, with the keyboard up.
        let notes = app.textViews["framebriar-notes"]
        reach(notes, "notes").tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        notes.typeText("It broke")
        XCTAssertTrue(band.contains(notes.frame.midY), "The note is visible while typing: \(notes.frame), form \(band)")
        XCTAssertTrue(send.isHittable, "Send stays reachable with the keyboard up")

        // Every control below it, keyboard still up.
        reach(app.buttons["framebriar-remove-attachment"], "Remove")
        reach(app.buttons["Replace screenshot"], "Replace")
        reach(app.switches["framebriar-screenshot-switch"], "Include screenshot").switches.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["framebriar-screenshot-left-out-note"].waitForExistence(timeout: 5))
        reach(app.switches["framebriar-screenshot-switch"], "Include screenshot").switches.firstMatch.tap()
        let meaning = app.buttons["What this means"]
        reach(meaning, "What this means").tap()
        reach(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Every report includes'")).firstMatch, "the explanation")

        // The image opens with a real tap at its center.
        reach(attachment, "the image", above: true).tap()
        XCTAssertTrue(canvas.waitForExistence(timeout: 5), "The image opens the editor. Image at \(attachment.frame)")

        // Every tool in the editor.
        let undo = app.buttons["framebriar-editor-undo"], clear = app.buttons["framebriar-editor-clear"], done = app.buttons["framebriar-editor-done"]
        for (element, name) in [(canvas, "canvas"), (app.buttons["Move"], "Move"), (app.buttons["Pen"], "Pen"), (app.buttons["Redact"], "Redact"), (clear, "Clear edits"), (undo, "Undo"), (done, "Done"), (app.buttons["framebriar-editor-cancel"], "Cancel"), (app.staticTexts["framebriar-editor-hint"], "hint")] {
            expectOnScreen(element, name)
        }
        XCTAssertGreaterThan(canvas.frame.height, 150, "Room for the image under Move")
        canvas.pinch(withScale: 10, velocity: 5)
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertGreaterThan(zoom, 100, "Pinch zooms: \(canvas.value ?? "")")
        canvas.pinch(withScale: 0.1, velocity: -5)
        Thread.sleep(forTimeInterval: 0.5)
        canvas.doubleTap()
        Thread.sleep(forTimeInterval: 0.5)

        app.buttons["Pen"].tap()
        XCTAssertGreaterThan(canvas.frame.height, 150, "Room to draw with the inks showing: \(canvas.frame)")
        expectOnScreen(clear, "Clear edits under Pen")
        var count = 0
        for ink in ["red", "yellow", "blue", "white"] {
            let swatch = app.buttons["framebriar-editor-ink-\(ink)"]
            expectOnScreen(swatch, ink)
            swatch.tap()
            XCTAssertTrue(swatch.isSelected, ink)
            let y = 0.2 + Double(count) * 0.2
            draw(CGVector(dx: 0.3, dy: y), CGVector(dx: 0.7, dy: y))
            count += 1
            marks("\(count) mark")
        }
        app.buttons["Redact"].tap()
        XCTAssertGreaterThan(canvas.frame.height, 150, "Room to redact with the longest hint: \(canvas.frame)")
        expectOnScreen(clear, "Clear edits under Redact")
        draw(CGVector(dx: 0.2, dy: 0.3), CGVector(dx: 0.8, dy: 0.7))
        marks("5 marks")
        XCTAssertEqual(undo.frame.height, done.frame.height, accuracy: 1, "Undo's target matches Done's at the largest type")
        undo.tap()
        marks("4 marks")
        clear.tap()
        let confirm = app.buttons["framebriar-editor-clear-confirm"]
        XCTAssertTrue(confirm.firstMatch.waitForExistence(timeout: 5) || app.sheets.buttons["Clear edits"].firstMatch.exists)
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'including anything you covered'")).firstMatch.exists, "The confirmation is readable")
        (confirm.exists ? confirm.firstMatch : app.sheets.buttons["Clear edits"].firstMatch).tap()
        marks("0 marks")
        draw(CGVector(dx: 0.2, dy: 0.3), CGVector(dx: 0.8, dy: 0.7))
        marks("1 mark")
        done.tap()

        let edited = app.staticTexts["framebriar-edited-note"]
        for _ in 0..<30 where !edited.exists { Thread.sleep(forTimeInterval: 0.5) }
        reach(edited, "the edited note", above: true)
        reach(summary, "summary", above: true)
        XCTAssertEqual(summary.label, "Included: note · screenshot · recent diagnostics (2 events)")

        send.tap()
        let title = app.staticTexts["framebriar-result-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 15))
        wait(for: [expectation(for: NSPredicate(format: "label == 'Sent'"), evaluatedWith: title)], timeout: 15)
    }

    private var longNotice: XCUIElement { app.staticTexts["framebriar-error"] }
    /// Sends into an enrollment change, the longest message the composer pins.
    private func showLongNotice() {
        Thread.sleep(forTimeInterval: 2)
        send.tap()
        XCTAssertTrue(longNotice.waitForExistence(timeout: 10))
        XCTAssertTrue(longNotice.label.hasPrefix("Your enrollment changed"), longNotice.label)
    }
    /// The form at its top, where its first row sits directly under whatever is pinned above it.
    private func scrollFormToTop() {
        let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: nav.frame.minX + 8, dy: app.windows.firstMatch.frame.maxY - 30))
        for _ in 0..<12 where !(summary.exists && summary.isHittable && summary.frame.minY > nav.frame.maxY) {
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 120)))
            Thread.sleep(forTimeInterval: 0.3)
        }
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 60)))
        Thread.sleep(forTimeInterval: 0.6)
    }
    /// Reads where the form's first row really is, so the limit on the notice can't be assumed by the measurement.
    private func expectNoticeBounded(to limit: CGFloat, scrolls: Bool = true) {
        scrollFormToTop()
        XCTAssertTrue(summary.exists, "The first row")
        let window = app.windows.firstMatch.frame.height
        XCTAssertGreaterThan(longNotice.frame.height, limit, "The message is longer than the limit, or this proves nothing: \(longNotice.frame)")
        XCTAssertLessThan(summary.frame.minY - nav.frame.maxY, limit + 60, "The form starts below the bounded notice. Nav ends \(nav.frame.maxY), row \(summary.frame), notice \(longNotice.frame)")
        XCTAssertLessThan(summary.frame.minY, window * 0.75, "Most of the screen isn't a pinned message: \(summary.frame)")

        // The rest of the message is reachable by scrolling inside the notice.
        let before = longNotice.frame.maxY
        // Relative to the title bar, because dragging the notice can collapse a large title, which moves everything.
        let formRow = summary.frame.minY - nav.frame.maxY
        for _ in 0..<12 where longNotice.frame.maxY > summary.frame.minY {
            // Worked out each time, because the first drag can collapse a large title.
            let inside = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 60, dy: nav.frame.maxY + limit * 0.8))
            inside.press(forDuration: 0.05, thenDragTo: inside.withOffset(CGVector(dx: 0, dy: -limit * 0.6)))
            Thread.sleep(forTimeInterval: 0.4)
        }
        XCTAssertLessThan(longNotice.frame.maxY, before, "Dragging inside the notice moves its text")
        XCTAssertLessThanOrEqual(longNotice.frame.maxY, summary.frame.minY, "The end of the message comes into view above the form: \(longNotice.frame), row \(summary.frame)")
        XCTAssertEqual(summary.frame.minY - nav.frame.maxY, formRow, accuracy: 1, "That scrolls the notice, not the form")
    }

    /// The longest pinned message at the largest size scrolls in its own area, and leaves the form usable under it.
    func testLargestTypeKeepsALongErrorBoundedAndTheFormReachable() {
        open("--model-off", "--override-on", "--reenroll-after-open")
        showLongNotice()
        expectNoticeBounded(to: 200)
        reach(attachment, "the image").tap()
        XCTAssertTrue(canvas.waitForExistence(timeout: 5), "The image still opens")
        app.buttons["framebriar-editor-cancel"].tap()
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        send.tap()
        let title = app.staticTexts["framebriar-result-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 15))
        wait(for: [expectation(for: NSPredicate(format: "label == 'Sent'"), evaluatedWith: title)], timeout: 15)
    }

    func testShortLandscapeKeepsALongErrorToTheShortLimit() {
        open("--model-off", "--override-on", "--reenroll-after-open")
        XCUIDevice.shared.orientation = .landscapeLeft
        Thread.sleep(forTimeInterval: 1.5)
        showLongNotice()
        expectNoticeBounded(to: 100)
    }

    /// Every control and editor tool on a short landscape phone. `L` keeps the pinned bar, and the largest size doesn't.
    func testShortLandscapeReachesEveryControlAndTool() {
        for size in ["L", "AccessibilityXXXL"] {
            open(size: size, arguments: [])
            XCUIDevice.shared.orientation = .landscapeLeft
            Thread.sleep(forTimeInterval: 1.5)
            let window = app.windows.firstMatch.frame
            XCTAssertLessThan(window.height, 400, "This is the short window")
            XCTAssertTrue(send.isHittable, "\(size): Send")
            // Nothing pins below the form in a short window, at either size.
            pinnedBar = false
            XCTAssertTrue(summary.waitForExistence(timeout: 5))
            reach(summary, "summary")
            let included = summary.label
            let logs = app.switches["framebriar-diagnostics-switch"]
            reach(logs, "logs switch").switches.firstMatch.tap()
            reach(summary, "summary")
            XCTAssertNotEqual(summary.label, included, "\(size): the switch drives the summary")
            reach(logs, "logs switch").switches.firstMatch.tap()
            let notes = app.textViews["framebriar-notes"]
            reach(notes, "notes").tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "\(size)")
            notes.typeText("It broke")
            XCTAssertTrue(band.contains(notes.frame.minY + 10) || band.contains(notes.frame.midY), "\(size): the note shows while typing. \(notes.frame), form \(band)")
            XCTAssertGreaterThan(band.upperBound - band.lowerBound, 80, "\(size): room around the note with the keyboard up: \(band)")
            XCTAssertTrue(send.isHittable, "\(size): Send with the keyboard up")
            // The form still scrolls with the keyboard up. This form has little room then, so the rest walks without it.
            let row = app.buttons["framebriar-remove-attachment"]
            XCTAssertTrue(row.waitForExistence(timeout: 5), "\(size): the row after the note")
            let rowBefore = row.frame.minY, visible = band
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: nav.frame.minX + 8, dy: visible.upperBound - 5))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -70)))
            Thread.sleep(forTimeInterval: 0.6)
            XCTAssertTrue(!row.exists || row.frame.minY < rowBefore, "\(size): a drag moves the form with the keyboard up: \(rowBefore) to \(row.frame.minY)")

            app.terminate()
            open(size: size, arguments: [])
            pinnedBar = false
            Thread.sleep(forTimeInterval: 1)
            reach(notes, "notes")
            reach(app.buttons["framebriar-remove-attachment"], "Remove")
            reach(app.buttons["Replace screenshot"], "Replace")
            reach(app.switches["framebriar-screenshot-switch"], "Include screenshot")
            reach(attachment, "the image").tap()
            XCTAssertTrue(canvas.waitForExistence(timeout: 5), "\(size): the image opens: \(attachment.frame), form \(band)")
            Thread.sleep(forTimeInterval: 0.6)
            let clear = app.buttons["framebriar-editor-clear"]
            for (element, name) in [(canvas, "canvas"), (app.buttons["Move"], "Move"), (app.buttons["Pen"], "Pen"), (app.buttons["Redact"], "Redact"), (clear, "Clear edits"), (app.buttons["framebriar-editor-undo"], "Undo"), (app.buttons["framebriar-editor-done"], "Done"), (app.buttons["framebriar-editor-cancel"], "Cancel")] {
                expectOnScreen(element, "\(size): \(name)")
            }
            app.buttons["Pen"].tap()
            Thread.sleep(forTimeInterval: 0.4)
            for ink in ["red", "yellow", "blue", "white"] { expectOnScreen(app.buttons["framebriar-editor-ink-\(ink)"], "\(size): \(ink)") }
            expectOnScreen(clear, "\(size): Clear edits under Pen")
            XCTAssertGreaterThan(canvas.frame.height, 60, "\(size): room to draw: \(canvas.frame)")
            draw(CGVector(dx: 0.3, dy: 0.3), CGVector(dx: 0.7, dy: 0.7))
            marks("1 mark")
            app.buttons["Redact"].tap()
            Thread.sleep(forTimeInterval: 0.4)
            expectOnScreen(clear, "\(size): Clear edits under Redact")
            XCTAssertGreaterThan(canvas.frame.height, 60, "\(size): room to redact: \(canvas.frame)")
            draw(CGVector(dx: 0.3, dy: 0.3), CGVector(dx: 0.7, dy: 0.7))
            marks("2 marks")
            app.buttons["framebriar-editor-undo"].tap()
            marks("1 mark")
            app.buttons["framebriar-editor-cancel"].tap()
            XCTAssertTrue(attachment.waitForExistence(timeout: 5))
            reach(app.buttons["What this means"], "What this means")
            app.terminate()
            XCUIDevice.shared.orientation = .portrait
            Thread.sleep(forTimeInterval: 1)
        }
    }

    /// The frame UI tests and assistive technology see is the whole row, and a narrow thumbnail draws only part of it.
    func testTheWholeDeclaredAttachmentOpensTheEditor() {
        for size in ["L", "AccessibilityXXXL"] {
            for image in [["--model-off"], ["--tall-image"], ["--square-image", "120"]] {
                open(size: size, arguments: image)
                for dx in [0.03, 0.5, 0.97] {
                    reach(attachment, "the image")
                    XCTAssertEqual(attachment.elementType, .button, "VoiceOver hears a button")
                    let frame = attachment.frame
                    XCTAssertEqual(frame.width, app.windows.firstMatch.frame.width - 2 * frame.minX, accuracy: 1, "The row: \(frame)")
                    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.minX + frame.width * dx, dy: frame.midY)).tap()
                    XCTAssertTrue(canvas.waitForExistence(timeout: 5), "\(size) \(image): a tap at \(dx) of \(frame) opens the editor")
                    app.buttons["framebriar-editor-cancel"].tap()
                    XCTAssertTrue(attachment.waitForExistence(timeout: 5))
                }
                app.terminate()
            }
        }
    }

    /// `accessibilityActivate` and the named action through the app's own accessibility tree. VoiceOver and Switch
    /// Control themselves aren't running.
    func testTheAccessibleActionsOpenTheEditor() {
        for size in ["L", "AccessibilityXXXL"] {
            for notification in ["dev.framebriar.harness.activate-attachment", "dev.framebriar.harness.named-action-attachment"] {
                open(size: size, arguments: ["--model-off"])
                reach(attachment, "the image")
                notify_post(notification)
                XCTAssertTrue(canvas.waitForExistence(timeout: 5), "\(size): \(notification)")
                app.terminate()
            }
        }
    }

    /// What the row exposes in the app's own accessibility tree. Each answer has a new number, so a stale one can't pass.
    private func inspectRow() -> String {
        let probe = app.staticTexts["attachment-probe"].firstMatch
        let previous = Int(probe.label.split(separator: " ").first ?? "") ?? 0
        notify_post("dev.framebriar.harness.inspect-attachment")
        wait(for: [expectation(for: NSPredicate(format: "label BEGINSWITH %@", "\(previous + 1) "), evaluatedWith: probe)], timeout: 5)
        return probe.label.split(separator: " ", maxSplits: 1).last.map(String.init) ?? ""
    }
    private func expectNoAction(_ state: String) {
        XCTAssertEqual(inspectRow(), "found plain actions:", "\(state): no button and no named action")
        XCTAssertEqual(attachment.elementType, .image, "\(state): any action, default too, would make it a button")
        attachment.tap()
        XCTAssertFalse(canvas.waitForExistence(timeout: 1), "\(state): nothing opens")
    }

    func testAnOpenableAttachmentHasItsActions() {
        open(size: "L", arguments: ["--model-off"])
        reach(attachment, "the image")
        XCTAssertEqual(inspectRow(), "found button actions:Zoom and mark up", "The control for the states below")
    }

    func testALeftOutAttachmentHasNoAction() {
        open(size: "L", arguments: ["--model-off"])
        reach(app.switches["framebriar-screenshot-switch"], "Include screenshot").switches.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["framebriar-screenshot-left-out-note"].waitForExistence(timeout: 5))
        reach(attachment, "the image")
        expectNoAction("Left out")
    }

    func testAnAttachmentHasNoActionWhileSaving() {
        open(size: "L", arguments: ["--model-off", "--slow-first-save"])
        reach(attachment, "the image")
        XCTAssertEqual(inspectRow(), "found button actions:Zoom and mark up", "Before Send")
        send.tap()
        XCTAssertFalse(send.isEnabled, "The save has started")
        expectNoAction("Saving")
        XCTAssertTrue(app.staticTexts["framebriar-result-title"].waitForExistence(timeout: 15))
    }

    func testAnAttachmentHasNoActionWhileAnImageLoads() {
        open(size: "L", arguments: ["--model-off", "--loading-image"])
        XCTAssertTrue(app.staticTexts["Preparing image…"].exists || app.progressIndicators.firstMatch.waitForExistence(timeout: 5), "It's loading")
        reach(attachment, "the image")
        expectNoAction("Loading")
    }

    /// A short notice takes only its own height, at any size: an inflated one pushes the form's rows off screen.
    func testAShortNoticeTakesOnlyItsOwnHeight() {
        for size in ["L", "AccessibilityXXXL"] {
            open(size: size, "--no-capture", "--model-off")
            let reason = app.staticTexts["framebriar-send-reason"]
            XCTAssertTrue(reason.waitForExistence(timeout: 5))
            let note = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Included:'")).firstMatch
            XCTAssertTrue(note.waitForExistence(timeout: 5))
            let below = size == "L" ? app.textViews["framebriar-notes"].frame.minY : note.frame.minY
            // At the largest size the text can run a little past the 200 pt area, and scrolls inside it.
            let noticeEnd = min(reason.frame.maxY, nav.frame.maxY + 200)
            XCTAssertLessThan(below - noticeEnd, size == "L" ? 150 : 60, "\(size): no gap under the notice, with the note prompt's row between them at L. Notice \(reason.frame), next row at \(below)")
            app.terminate()
        }
    }

    /// Below the accessibility sizes the summary and switch stay pinned, and stay small.
    func testTheBarStaysPinnedAndSmallBelowTheAccessibilitySizes() {
        for size in ["L", "XXXL"] {
            open(size: size)
            let window = app.windows.firstMatch.frame.height
            let toggle = app.switches["framebriar-diagnostics-switch"]
            XCTAssertTrue(summary.waitForExistence(timeout: 5) && toggle.exists)
            XCTAssertGreaterThan(toggle.frame.maxY, window - 60, "Pinned to the bottom at \(size): \(toggle.frame)")
            XCTAssertLessThan(window - summary.frame.minY, window * 0.25, "\(size): \(summary.frame)")
            app.terminate()
        }
    }
}
