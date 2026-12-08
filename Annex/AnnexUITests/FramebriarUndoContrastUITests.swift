import XCTest
import UIKit
import Vision

/// Go's real SDK composer and editor, synthetic image, no live service. Undo must be drawn like Cancel, Done and
/// Send, enabled and disabled, judged from the rendered glyphs of each OCR-identified word.
///
/// Increase Contrast is the simulator's setting, which XCTest can't change. To cover it, run these tests after
/// `xcrun simctl ui <udid> increase_contrast enabled`; the log and attachment names record which one ran.
@MainActor final class FramebriarUndoContrastUITests: ReliableUITestCase {
    private var mode = ""
    func testBarActionsMatchInLightAppearance() throws { try check(dark: false) }
    func testBarActionsMatchInDarkAppearance() throws { try check(dark: true) }

    private func check(dark: Bool) throws {
        mode = "\(dark ? "dark" : "light")-\(UIAccessibility.isDarkerSystemColorsEnabled ? "increased" : "standard")"
        let app = launchApp(["--framebriar-shake-ui-testing", "--framebriar-wire-ui-testing", "--framebriar-wire-image",
                             dark ? "--framebriar-appearance-dark" : "--framebriar-appearance-light"], attempts: 1)
        continueAfterFailure = true // Report every mismatch and keep every state's screenshot.
        let menu = app.buttons["fixture-feedback-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10)); menu.tap()
        let item = app.buttons["Send feedback"]
        XCTAssertTrue(item.waitForExistence(timeout: 5)); item.tap()
        let navigation = app.navigationBars["Send feedback"]
        XCTAssertTrue(navigation.waitForExistence(timeout: 5))
        let send = app.buttons["framebriar-send"], back = navigation.buttons["Cancel"]
        XCTAssertTrue(waitFor(send, NSPredicate(format: "enabled == true"), timeout: 10))
        let composer = try measure([("Send", send), ("Cancel", back)], in: app, dark: dark, state: "composer-enabled")

        let attachment = app.descendants(matching: .any)["framebriar-attachment"]
        reveal(attachment, in: app)
        attachment.tap()
        let canvas = app.descendants(matching: .any)["framebriar-editor-canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 10))
        let undo = app.buttons["framebriar-editor-undo"]
        let cancel = app.buttons["framebriar-editor-cancel"], done = app.buttons["framebriar-editor-done"]
        XCTAssertFalse(undo.isEnabled)
        let idle = try measure([("Undo", undo)], in: app, dark: dark, state: "editor-disabled")
        app.buttons["Pen"].tap()
        let side = min(canvas.frame.width, canvas.frame.height)
        let origin = canvas.coordinate(withNormalizedOffset: .zero)
        let x = (canvas.frame.width - side) / 2, y = (canvas.frame.height - side) / 2
        origin.withOffset(CGVector(dx: x + side * 0.2, dy: y + side * 0.2)).press(forDuration: 0.1,
            thenDragTo: origin.withOffset(CGVector(dx: x + side * 0.8, dy: y + side * 0.3)))
        XCTAssertTrue(waitFor(canvas, NSPredicate(format: "value BEGINSWITH %@", "1 mark"), timeout: 5))
        XCTAssertTrue(undo.isEnabled && undo.isHittable)
        let editor = try measure([("Undo", undo), ("Cancel", cancel), ("Done", done)], in: app, dark: dark, state: "editor-enabled")
        undo.tap()
        XCTAssertTrue(waitFor(canvas, NSPredicate(format: "value BEGINSWITH %@", "0 marks"), timeout: 5))
        XCTAssertFalse(undo.isEnabled)
        cancel.tap()

        // With the screenshot left out and no note there is nothing to send, so Send is disabled.
        XCTAssertTrue(navigation.waitForExistence(timeout: 5))
        let screenshot = app.switches["framebriar-screenshot-switch"]
        reveal(screenshot, in: app)
        if screenshot.switches.firstMatch.exists { screenshot.switches.firstMatch.tap() }
        else { screenshot.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap() }
        XCTAssertTrue(waitFor(send, NSPredicate(format: "enabled == false"), timeout: 5))
        let empty = try measure([("Send", send)], in: app, dark: dark, state: "composer-disabled")
        back.tap()

        let undoOn = try XCTUnwrap(editor["Undo"]), undoOff = try XCTUnwrap(idle["Undo"])
        let sendOn = try XCTUnwrap(composer["Send"]), sendOff = try XCTUnwrap(empty["Send"])
        let editorCancel = try XCTUnwrap(editor["Cancel"]), composerCancel = try XCTUnwrap(composer["Cancel"])
        for (name, peer) in [("Undo", undoOn), ("Done", try XCTUnwrap(editor["Done"]))] {
            expectSame(peer, editorCancel, "\(name) and Cancel")
            XCTAssertEqual(peer.surface, editorCancel.surface, accuracy: 0.03, "\(mode): \(name) and Cancel surface")
            XCTAssertEqual(peer.targetHeight, editorCancel.targetHeight, accuracy: 1, "\(mode): \(name) and Cancel target height")
        }
        expectSame(sendOn, composerCancel, "Send and the composer's Cancel")
        XCTAssertEqual(sendOn.surface, composerCancel.surface, accuracy: 0.03, "\(mode): Send and Cancel surface")
        expectSame(undoOn, sendOn, "Undo and Send")

        // secondaryLabel is translucent. Compare its effective opacity over each local glass
        // surface, rather than the composited ink: the composer can have scrolled content
        // behind its bar while the editor has a solid canvas behind it.
        expectSame(undoOff, sendOff, "disabled Undo and disabled Send", minimumContrast: 3, compareInk: false)
        let undoOpacity = undoOff.opacity(relativeTo: undoOn)
        let sendOpacity = sendOff.opacity(relativeTo: sendOn)
        print("FRAMEBRIAR_BAR \(mode) disabled opacity Undo=\(undoOpacity) Send=\(sendOpacity)")
        XCTAssertEqual(undoOpacity, sendOpacity, accuracy: 0.05, "\(mode): disabled Undo and Send foreground opacity")
        for (name, off, on) in [("Undo", undoOff, undoOn), ("Send", sendOff, sendOn)] {
            XCTAssertLessThan(off.contrast, on.contrast * 0.6, "\(mode): disabled \(name) looks disabled")
            XCTAssertEqual(off.textHeight, on.textHeight, accuracy: 3, "\(mode): disabled \(name) keeps its size")
            XCTAssertEqual(off.stroke, on.stroke, accuracy: 0.6, "\(mode): disabled \(name) keeps its weight")
        }
    }

    private func expectSame(_ a: Glyphs, _ b: Glyphs, _ what: String, minimumContrast: Double = 4.5, compareInk: Bool = true) {
        XCTAssertGreaterThanOrEqual(min(a.contrast, b.contrast), minimumContrast, "\(mode): \(what) are legible")
        if compareInk { XCTAssertEqual(a.ink, b.ink, accuracy: 0.05, "\(mode): \(what) text color") }
        XCTAssertEqual(a.saturation, b.saturation, accuracy: 20, "\(mode): \(what) hue")
        XCTAssertEqual(a.textHeight, b.textHeight, accuracy: 3, "\(mode): \(what) text size")
        XCTAssertEqual(a.stroke, b.stroke, accuracy: 0.6, "\(mode): \(what) weight")
    }

    /// Keep taps between the SDK's pinned notices and its summary.
    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for attempt in 0..<16 {
            var top = app.navigationBars["Send feedback"].frame.maxY
            for id in ["framebriar-error", "framebriar-send-reason"] where app.staticTexts[id].exists {
                top = max(top, app.staticTexts[id].frame.maxY)
            }
            let included = app.staticTexts["framebriar-included"]
            let bottom = included.exists ? included.frame.minY : app.windows.firstMatch.frame.maxY
            if element.exists, element.frame.midY > top + 10, element.frame.midY < bottom - 10 { break }
            let form = app.collectionViews.element(boundBy: max(0, app.collectionViews.count - 1))
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: form.frame.maxX - 12, dy: (top + bottom) / 2))
            let delta: CGFloat = element.exists ? (element.frame.midY < top + 10 ? 110 : -110) : (attempt < 8 ? -110 : 110)
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: delta)))
        }
        XCTAssertTrue(element.waitForExistence(timeout: 5) && element.isHittable)
    }

    /// How one bar button's word is drawn: luminances, and sizes in screenshot pixels.
    private struct Glyphs {
        var surface = 0.0, ink = 0.0, contrast = 0.0, stroke = 0.0, textHeight = 0.0, saturation = 0.0
        var targetHeight = 0.0

        /// UIKit composites these neutral label colors in encoded sRGB, not linear luminance.
        /// Recover the fraction of the enabled foreground present in the disabled glyph.
        /// Using the disabled surface accounts for content moving beneath the glass bar.
        func opacity(relativeTo enabled: Glyphs) -> Double {
            func encoded(_ value: Double) -> Double {
                value <= 0.0031308 ? value * 12.92 : 1.055 * pow(value, 1 / 2.4) - 0.055
            }
            return (encoded(ink) - encoded(surface)) / (encoded(enabled.ink) - encoded(surface))
        }
    }

    private enum SamplingError: Error { case unreadableWord(String) }

    /// A fresh simulator can display a system notification over the toolbar (observed with the
    /// Apple Intelligence ready banner). Wait at most ten seconds for every word to be visible.
    /// Retain every capture, and retry only missing OCR words: styling assertions are never retried.
    private func measure(_ buttons: [(String, XCUIElement)], in app: XCUIApplication, dark: Bool, state: String) throws -> [String: Glyphs] {
        let deadline = Date().addingTimeInterval(10)
        var attempt = 0
        while true {
            attempt += 1
            do {
                return try measureCapture(buttons, in: app, dark: dark, state: "\(state)-capture-\(attempt)")
            } catch SamplingError.unreadableWord(let word) {
                print("FRAMEBRIAR_BAR \(mode) \(state) capture=\(attempt) missing OCR word=\(word)")
                guard Date() < deadline else {
                    XCTFail("\(mode): \(word) must be optically readable after waiting for toolbar visibility")
                    throw SamplingError.unreadableWord(word)
                }
            }
        }
    }

    /// Only the OCR-identified word is sampled, so capsule edges and neighboring buttons cannot supply ink.
    private func measureCapture(_ buttons: [(String, XCUIElement)], in app: XCUIApplication, dark: Bool, state: String) throws -> [String: Glyphs] {
        Thread.sleep(forTimeInterval: 1) // Glass bar buttons animate between states.
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "Bar-\(mode)-\(state)"; attachment.lifetime = .keepAlways; add(attachment)
        XCTAssertEqual(shot.image.imageOrientation, .up)
        let image = try XCTUnwrap(shot.image.cgImage)
        let scale = shot.image.scale
        var result: [String: Glyphs] = [:]
        for (word, element) in buttons {
            XCTAssertTrue(app.frame.contains(element.frame))
            let rect = CGRect(x: element.frame.minX * scale, y: element.frame.minY * scale,
                              width: element.frame.width * scale, height: element.frame.height * scale).integral
            var glyphs = try sample(try XCTUnwrap(image.cropping(to: rect)), word: word)
            glyphs.targetHeight = element.frame.height
            print("FRAMEBRIAR_BAR \(mode) \(state) \(word) surface=\(glyphs.surface) ink=\(glyphs.ink) contrast=\(glyphs.contrast) "
                  + "stroke=\(glyphs.stroke) textHeight=\(glyphs.textHeight) saturation=\(glyphs.saturation) target=\(glyphs.targetHeight)")
            if dark { XCTAssertLessThan(glyphs.surface, 0.15, "\(mode): \(word) is drawn on a dark bar") }
            else { XCTAssertGreaterThan(glyphs.surface, 0.6, "\(mode): \(word) is drawn on a light bar") }
            result[word] = glyphs
        }
        return result
    }

    private func sample(_ button: CGImage, word: String) throws -> Glyphs {
        let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]; request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: button).perform([request])
        guard let text = request.results?.first(where: { $0.topCandidates(1).first?.string.lowercased() == word.lowercased() }) else {
            throw SamplingError.unreadableWord(word)
        }
        let box = text.boundingBox
        let word = CGRect(x: box.minX * CGFloat(button.width), y: (1 - box.maxY) * CGFloat(button.height),
                          width: box.width * CGFloat(button.width), height: box.height * CGFloat(button.height))
        let glyphs = try XCTUnwrap(button.cropping(to: word.insetBy(dx: -3, dy: -3).integral))
        let w = glyphs.width, h = glyphs.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        try rgba.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(glyphs, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        func linear(_ v: UInt8) -> Double { let n = Double(v) / 255; return n <= 0.04045 ? n / 12.92 : pow((n + 0.055) / 1.055, 2.4) }
        let offsets = stride(from: 0, to: rgba.count, by: 4)
        let values = offsets.map { 0.2126 * linear(rgba[$0]) + 0.7152 * linear(rgba[$0 + 1]) + 0.0722 * linear(rgba[$0 + 2]) }
        let saturations = offsets.map { Int(max(rgba[$0], rgba[$0 + 1], rgba[$0 + 2])) - Int(min(rgba[$0], rgba[$0 + 1], rgba[$0 + 2])) }.sorted()
        let sorted = values.sorted()
        _ = try XCTUnwrap(sorted.count > 100 ? true : nil, "\(mode): too few pixels to judge")
        var result = Glyphs()
        // Text covers well under half of the box, so the median is the surface behind it.
        result.surface = sorted[sorted.count / 2]
        func ratio(_ other: Double) -> Double { (max(result.surface, other) + 0.05) / (min(result.surface, other) + 0.05) }
        let low = sorted[sorted.count / 50], high = sorted[sorted.count * 49 / 50]
        result.ink = ratio(low) > ratio(high) ? low : high
        result.contrast = ratio(result.ink)
        result.saturation = Double(saturations[saturations.count * 99 / 100])
        // Twice the ink's area over its perimeter is about a stem's width whatever the letters, so it compares
        // weight across words. Ink is normalized to its own color, so dimming doesn't change it.
        func gamma(_ l: Double) -> Double { pow(l, 1 / 2.2) }
        let surface = gamma(result.surface), range = gamma(result.ink) - surface
        var area = 0.0, edge = 0.0, inked: [Int] = []
        let coverage = values.map { range == 0 ? 0 : max(0, min(1, (gamma($0) - surface) / range)) }
        for y in 0..<h {
            for x in 0..<w {
                let value = coverage[y * w + x]
                area += value
                if x > 0 { edge += abs(value - coverage[y * w + x - 1]) }
                if y > 0 { edge += abs(value - coverage[(y - 1) * w + x]) }
            }
            if (0..<w).contains(where: { coverage[y * w + $0] >= 0.5 }) { inked.append(y) }
        }
        result.stroke = edge > 0 ? 2 * area / edge : 0
        result.textHeight = inked.first.map { Double(inked.last! - $0 + 1) } ?? 0
        return result
    }
}
