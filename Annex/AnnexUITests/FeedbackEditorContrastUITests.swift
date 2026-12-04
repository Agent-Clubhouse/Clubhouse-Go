import XCTest
import UIKit

/// The real SDK composer/editor with the existing memory-only sample transport and image.
@MainActor final class FeedbackEditorContrastUITests: ReliableUITestCase {
    func testUndoIsReadableAndRemovesTheLastPenStroke() throws {
        let app = launchApp(["--framebriar-shake-ui-testing", "--framebriar-wire-ui-testing", "--framebriar-wire-image"],
                            allowance: 180, attempts: 1)
        let menu = app.buttons["fixture-feedback-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 15))
        XCTAssertTrue(scrollTo(menu, in: app, up: false, maxSwipes: 6))
        menu.tap()
        let send = app.buttons["Send feedback"]
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        send.tap()
        XCTAssertTrue(app.navigationBars["Send feedback"].waitForExistence(timeout: 5))
        let image = app.images["framebriar-attachment"]
        revealImage(image, in: app)
        image.tap()
        let canvas = app.descendants(matching: .any)["framebriar-editor-canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 10))
        let undo = app.buttons["framebriar-editor-undo"]
        XCTAssertTrue(undo.exists)
        XCTAssertFalse(undo.isEnabled)
        app.buttons["Pen"].tap()
        let side = min(canvas.frame.width, canvas.frame.height)
        let origin = canvas.coordinate(withNormalizedOffset: .zero)
        let top = CGPoint(x: (canvas.frame.width - side) / 2, y: (canvas.frame.height - side) / 2)
        origin.withOffset(CGVector(dx: top.x + side * 0.2, dy: top.y + side * 0.5))
            .press(forDuration: 0.1, thenDragTo: origin.withOffset(CGVector(dx: top.x + side * 0.8, dy: top.y + side * 0.5)))
        XCTAssertTrue(waitFor(canvas, NSPredicate(format: "value BEGINSWITH %@", "1 mark"), timeout: 5))
        XCTAssertTrue(undo.isEnabled)
        capturePrivately(app, state: "enabled")
        try assertTextContrast(undo, in: app)
        undo.tap()
        XCTAssertTrue(waitFor(canvas, NSPredicate(format: "value BEGINSWITH %@", "0 marks"), timeout: 5))
        XCTAssertFalse(undo.isEnabled)
        capturePrivately(app, state: "disabled after Undo")
        app.buttons["framebriar-editor-cancel"].tap()
        XCTAssertTrue(app.navigationBars["Send feedback"].waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
    }

    private func revealImage(_ image: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<12 {
            let top = app.navigationBars["Send feedback"].frame.maxY + 10
            let bottom = app.staticTexts["framebriar-included"].frame.minY - 10
            if image.exists, image.frame.midY > top, image.frame.midY < bottom { break }
            let form = app.collectionViews.element(boundBy: app.collectionViews.count - 1)
            let start = form.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: form.frame.width - 12, dy: form.frame.height / 2))
            let delta: CGFloat = image.exists && image.frame.midY < top ? 110 : -110
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: delta)))
        }
        XCTAssertTrue(image.isHittable)
    }

    private func capturePrivately(_ app: XCUIApplication, state: String) {
        guard ProcessInfo.processInfo.environment["CLUBHOUSE_CAPTURE_EDITOR_CHROME"] == "1" else { return }
        let appearance = ProcessInfo.processInfo.environment["EDITOR_CONTRAST_CASE"] ?? "default"
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Private editor Undo — \(appearance) \(state)"
        attachment.lifetime = .keepAlways; add(attachment)
    }

    private func assertTextContrast(_ undo: XCUIElement, in app: XCUIApplication) throws {
        let shot = app.screenshot()
        let source = try XCTUnwrap(shot.image.cgImage)
        let scale = CGFloat(source.width) / app.frame.width
        // Exclude a native glass rim; measure the text and its immediate fill, not the button edge.
        let frame = undo.frame.insetBy(dx: min(4, undo.frame.width / 6), dy: min(6, undo.frame.height / 5))
        let crop = try XCTUnwrap(source.cropping(to: frame.applying(.init(scaleX: scale, y: scale)).integral))
        var bytes = [UInt8](repeating: 0, count: crop.width * crop.height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: crop.width, height: crop.height,
                bitsPerComponent: 8, bytesPerRow: crop.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        }
        func linear(_ byte: UInt8) -> Double {
            let value = Double(byte) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let luminance = stride(from: 0, to: bytes.count, by: 4).map {
            0.2126 * linear(bytes[$0]) + 0.7152 * linear(bytes[$0 + 1]) + 0.0722 * linear(bytes[$0 + 2])
        }
        let fill = luminance.sorted()[luminance.count / 2]
        let ratios = luminance.map { (max($0, fill) + 0.05) / (min($0, fill) + 0.05) }.sorted()
        let contrast = ratios[Int(Double(ratios.count - 1) * 0.95)]
        let metrics = XCTAttachment(string: "Undo enabled frame=\(undo.frame) fill=\(fill) coreContrast=\(contrast)")
        metrics.name = "Undo text contrast metrics"; metrics.lifetime = .keepAlways; add(metrics)
        XCTAssertGreaterThanOrEqual(contrast, 4.5, "Enabled Undo text must remain readable against the editor toolbar")
    }
}
