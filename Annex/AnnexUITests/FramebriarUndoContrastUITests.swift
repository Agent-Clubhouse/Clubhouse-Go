import XCTest
import UIKit
import Vision

/// Go's real SDK editor, synthetic image, no live service. Sample only OCR-identified Undo text.
@MainActor final class FramebriarUndoContrastUITests: ReliableUITestCase {
    private var previousAppearance = XCUIDevice.Appearance.unspecified
    override func setUp() { super.setUp(); previousAppearance = XCUIDevice.shared.appearance }
    override func tearDown() { XCUIDevice.shared.appearance = previousAppearance; super.tearDown() }
    func testUndoIsLegibleInLightAppearance() throws { try check(dark: false) }
    func testUndoIsLegibleInDarkAppearance() throws { try check(dark: true) }
    private func check(dark: Bool) throws {
        XCUIDevice.shared.appearance = dark ? .dark : .light
        let app = launchApp(["--framebriar-shake-ui-testing", "--framebriar-wire-ui-testing", "--framebriar-wire-image"], attempts: 1)
        let menu = app.buttons["fixture-feedback-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10)); menu.tap()
        let send = app.buttons["Send feedback"]
        XCTAssertTrue(send.waitForExistence(timeout: 5)); send.tap()
        XCTAssertTrue(app.navigationBars["Send feedback"].waitForExistence(timeout: 5))
        let attachment = app.descendants(matching: .any)["framebriar-attachment"]
        for attempt in 0..<16 {
            var top = app.navigationBars["Send feedback"].frame.maxY
            for id in ["framebriar-error", "framebriar-send-reason"] where app.staticTexts[id].exists {
                top = max(top, app.staticTexts[id].frame.maxY)
            }
            let included = app.staticTexts["framebriar-included"]
            let bottom = included.exists ? included.frame.minY : app.windows.firstMatch.frame.maxY
            if attachment.exists, attachment.frame.midY > top + 10, attachment.frame.midY < bottom - 10 { break }
            let form = app.collectionViews.element(boundBy: max(0, app.collectionViews.count - 1))
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: form.frame.maxX - 12, dy: (top + bottom) / 2))
            let delta: CGFloat = attachment.exists ? (attachment.frame.midY < top + 10 ? 110 : -110) : (attempt < 8 ? -110 : 110)
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: delta)))
        }
        XCTAssertTrue(attachment.waitForExistence(timeout: 5) && attachment.isHittable)
        attachment.tap()
        let canvas = app.descendants(matching: .any)["framebriar-editor-canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 10))
        let undo = app.buttons["framebriar-editor-undo"]
        XCTAssertFalse(undo.isEnabled)
        try measure(undo, app: app, dark: dark, enabled: false)
        app.buttons["Pen"].tap()
        let side = min(canvas.frame.width, canvas.frame.height)
        let origin = canvas.coordinate(withNormalizedOffset: .zero)
        let x = (canvas.frame.width - side) / 2, y = (canvas.frame.height - side) / 2
        origin.withOffset(CGVector(dx: x + side * 0.2, dy: y + side * 0.2)).press(forDuration: 0.1,
            thenDragTo: origin.withOffset(CGVector(dx: x + side * 0.8, dy: y + side * 0.3)))
        XCTAssertTrue(waitFor(canvas, NSPredicate(format: "value BEGINSWITH %@", "1 mark"), timeout: 5))
        XCTAssertTrue(undo.isEnabled && undo.isHittable)
        try measure(undo, app: app, dark: dark, enabled: true)
        undo.tap()
        XCTAssertTrue(waitFor(canvas, NSPredicate(format: "value BEGINSWITH %@", "0 marks"), timeout: 5))
        XCTAssertFalse(undo.isEnabled)
        app.buttons["framebriar-editor-cancel"].tap(); app.buttons["Cancel"].tap()
    }
    private func measure(_ undo: XCUIElement, app: XCUIApplication, dark: Bool, enabled: Bool) throws {
        let name = "Undo-\(dark ? "dark" : "light")-\(enabled ? "enabled" : "disabled")"
        XCTAssertTrue(app.frame.contains(undo.frame))
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        XCTAssertEqual(shot.image.imageOrientation, .up)
        let image = try XCTUnwrap(shot.image.cgImage)
        let scale = shot.image.scale
        let rect = CGRect(x: undo.frame.minX * scale, y: undo.frame.minY * scale,
                          width: undo.frame.width * scale, height: undo.frame.height * scale).integral
        let button = try XCTUnwrap(image.cropping(to: rect))
        let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]; request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: button).perform([request])
        let text = try XCTUnwrap(request.results?.first { $0.topCandidates(1).first?.string.lowercased() == "undo" }, "Undo must be optically readable")
        let box = text.boundingBox
        let glyphs = try XCTUnwrap(button.cropping(to: CGRect(x: box.minX * CGFloat(button.width),
            y: (1 - box.maxY) * CGFloat(button.height), width: box.width * CGFloat(button.width), height: box.height * CGFloat(button.height)).integral))
        let w = glyphs.width, h = glyphs.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        try rgba.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(glyphs, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        func linear(_ v: UInt8) -> Double { let n = Double(v) / 255; return n <= 0.04045 ? n / 12.92 : pow((n + 0.055) / 1.055, 2.4) }
        let values = stride(from: 0, to: rgba.count, by: 4).map { 0.2126 * linear(rgba[$0]) + 0.7152 * linear(rgba[$0 + 1]) + 0.0722 * linear(rgba[$0 + 2]) }.sorted()
        XCTAssertGreaterThan(values.count, 100)
        guard values.count > 100 else { return }
        let low = values[values.count / 50], high = values[values.count * 49 / 50]
        let background = dark ? low : high
        if dark { XCTAssertLessThan(background, 0.15) } else { XCTAssertGreaterThan(background, 0.6) }
        let contrast = (high + 0.05) / (low + 0.05)
        print("FRAMEBRIAR_UNDO \(name) background=\(background) contrast=\(contrast) pixels=\(values.count)")
        XCTAssertGreaterThanOrEqual(contrast, enabled ? 4.5 : 3, "Actual Undo glyph/background contrast")
    }
}
