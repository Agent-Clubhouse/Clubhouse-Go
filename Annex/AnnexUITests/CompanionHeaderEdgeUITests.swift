import XCTest
import UIKit

/// The edges around a conversation: the theme wash behind the header and chips (#529), and layout and keyboard
/// regression guards for the transcript's bottom edge.
@MainActor final class CompanionHeaderEdgeUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }

    /// Relative luminance of the screenshot pixel at a point in app coordinates.
    private func luminance(_ image: UIImage, at point: CGPoint) -> Double {
        guard let cgImage = image.cgImage else { return -1 }
        let scale = CGFloat(cgImage.width) / image.size.width
        let x = Int(point.x * scale), y = Int(point.y * scale)
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return -1 }
        context.draw(cgImage, in: CGRect(x: -x, y: y - cgImage.height + 1, width: cgImage.width, height: cgImage.height))
        func linear(_ c: UInt8) -> Double {
            let v = Double(c) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(pixel[0]) + 0.7152 * linear(pixel[1]) + 0.0722 * linear(pixel[2])
    }

    /// f2cd07ab (2.0.0 2026111620): with two Dispatchers at rest, the header and chips sat on a flat band and the
    /// wash started with a hard seam under the chips. The chips are now a bar over the conversation, so its wash
    /// runs up behind them without a step at their lower edge.
    private func washRunsBehindChips(_ flags: [String], _ name: String) {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-dispatch",
                             "--companion-preview-multiple-dispatchers", "--companion-preview-named-dispatchers",
                             "--companion-preview-hide-banner"] + flags, attempts: 1)
        let chips = app.scrollViews["dispatcher-chips"]
        XCTAssertTrue(chips.waitForExistence(timeout: 15))
        app.buttons["dispatcher-desktop-preview-studio"].tap()
        XCTAssertTrue(app.navigationBars["Navi"].waitForExistence(timeout: 5))
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "529 Wash behind chips - \(name)"; attachment.lifetime = .keepAlways; add(attachment)
        // The trailing margin, clear of the chips, banners and transcript text.
        let x = app.frame.maxX - 4
        let above = luminance(screenshot.image, at: CGPoint(x: x, y: chips.frame.maxY - 6))
        let below = luminance(screenshot.image, at: CGPoint(x: x, y: chips.frame.maxY + 6))
        XCTAssertGreaterThanOrEqual(above, 0)
        XCTAssertLessThan(abs(above - below), 0.02, "No seam at the chips' lower edge: \(above) above vs \(below) below")
    }
    func testWashRunsBehindChipsDark() { washRunsBehindChips(["--companion-preview-dark"], "dark") }
    func testWashRunsBehindChipsMocha() {
        washRunsBehindChips(["--companion-preview-dark", "--companion-preview-theme-mocha"], "Catppuccin Mocha")
    }
    func testWashRunsBehindChipsLight() { washRunsBehindChips(["--companion-preview-light"], "light") }

    /// Realistic hosted-runner budget for single-snapshot layout waits (#1322; cf. `pinnedReviewReadinessBudget`).
    private static let bottomEdgeWaitBudget: Duration = .seconds(15)

    private struct BottomEdgeSnapshot {
        let latest: CGRect?
        let composerRegion: CGRect?
    }

    /// Reads both the newest message and the composer region from one atomic accessibility snapshot.
    private func bottomEdgeSnapshot(_ app: XCUIApplication) -> Result<BottomEdgeSnapshot, Error> {
        do {
            let root = try app.snapshot()
            var latest: CGRect?
            var composerRegion: CGRect?
            func visit(_ node: XCUIElementSnapshot) {
                if latest == nil, node.elementType == .staticText, node.label.hasPrefix("Reading marker 18.") {
                    latest = node.frame
                }
                if composerRegion == nil, node.identifier == "companion-composer-region" {
                    composerRegion = node.frame
                }
                guard latest == nil || composerRegion == nil else { return }
                for child in node.children {
                    visit(child)
                    if latest != nil && composerRegion != nil { return }
                }
            }
            visit(root)
            return .success(BottomEdgeSnapshot(latest: latest, composerRegion: composerRegion))
        } catch {
            return .failure(error)
        }
    }

    @discardableResult
    private func waitForLatestClearOfComposer(_ state: String, in app: XCUIApplication,
                                              file: StaticString = #filePath, line: UInt = #line) -> CGRect? {
        let started = ContinuousClock.now
        let deadline = started.advanced(by: Self.bottomEdgeWaitBudget)
        var attempts = 0
        var completeSamples = 0
        var lastComplete: (latest: CGRect, composerRegion: CGRect)?
        var lastIncomplete: BottomEdgeSnapshot?
        var lastError: Error?
        while true {
            attempts += 1
            switch bottomEdgeSnapshot(app) {
            case .failure(let error):
                lastError = error
            case .success(let sample):
                if let latestFrame = sample.latest, let composerFrame = sample.composerRegion,
                   !latestFrame.isEmpty, !composerFrame.isEmpty,
                   latestFrame.maxY.isFinite, composerFrame.minY.isFinite {
                    completeSamples += 1
                    lastComplete = (latestFrame, composerFrame)
                    if latestFrame.maxY <= composerFrame.minY { return latestFrame }
                } else {
                    lastIncomplete = sample
                }
            }
            if ContinuousClock.now >= deadline { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        let elapsed = started.duration(to: .now)
        if let observed = lastComplete {
            XCTFail("\(state): geometry failed — the newest message did not end above the composer after \(completeSamples) complete snapshot(s) (\(attempts) total, \(elapsed)): latest=\(observed.latest) (maxY=\(observed.latest.maxY)) vs composer=\(observed.composerRegion) (minY=\(observed.composerRegion.minY))",
                    file: file, line: line)
        } else if let lastIncomplete {
            XCTFail("\(state): timed out before both elements appeared with non-empty frames in one accessibility snapshot after \(attempts) attempt(s) (\(elapsed)): latest=\(String(describing: lastIncomplete.latest)) composer=\(String(describing: lastIncomplete.composerRegion))",
                    file: file, line: line)
        } else {
            let errorText = lastError.map { "\($0)" } ?? "none"
            XCTFail("\(state): timed out waiting for accessibility snapshot after \(attempts) attempt(s) (\(elapsed)), last error: \(errorText)",
                    file: file, line: line)
        }
        return nil
    }

    private func waitForReadingPositionReturn(_ rest: CGRect, in app: XCUIApplication,
                                              file: StaticString = #filePath, line: UInt = #line) {
        let started = ContinuousClock.now
        let deadline = started.advanced(by: Self.bottomEdgeWaitBudget)
        var attempts = 0
        var completeSamples = 0
        var lastLatest: CGRect?
        var lastError: Error?
        while true {
            attempts += 1
            switch bottomEdgeSnapshot(app) {
            case .failure(let error):
                lastError = error
            case .success(let sample):
                if let latestFrame = sample.latest, !latestFrame.isEmpty, latestFrame.maxY.isFinite {
                    completeSamples += 1
                    lastLatest = latestFrame
                    if abs(latestFrame.maxY - rest.maxY) <= 1 { return }
                }
            }
            if ContinuousClock.now >= deadline { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        let elapsed = started.duration(to: .now)
        if let lastLatest {
            XCTFail("The reading position did not return: geometry failed after \(completeSamples) snapshot(s) (\(attempts) total, \(elapsed)): latest=\(lastLatest) (maxY=\(lastLatest.maxY)) vs rest=\(rest) (maxY=\(rest.maxY))",
                    file: file, line: line)
        } else {
            let errorText = lastError.map { "\($0)" } ?? "none"
            XCTFail("The reading position check timed out waiting for latest frame after \(attempts) attempt(s) (\(elapsed)), last error: \(errorText)",
                    file: file, line: line)
        }
    }

    /// A layout and keyboard regression guard, not a test of #533's soft edge (iOS 26.0 draws both edge styles alike):
    /// the newest message stays fully above the composer with the keyboard hidden, shown and hidden again, and returns
    /// to the same place.
    private func latestClearsComposer(_ flags: [String], _ name: String) {
        let app = launchApp(["--companion-preview", "--companion-preview-header-fixture"] + flags, attempts: 1)
        XCTAssertTrue(app.buttons["companion-chat-header"].waitForExistence(timeout: 15))
        let latest = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Reading marker 18.")).firstMatch
        let composerRegion = element(app, "companion-composer-region")
        XCTAssertTrue(latest.waitForExistence(timeout: 10) && composerRegion.exists)
        guard let rest = waitForLatestClearOfComposer("Keyboard hidden", in: app) else { return }
        capture(app, "Bottom edge guard - latest above composer - \(name)")
        let composer = element(app, "companion-composer")
        composer.tap()
        let keyboard = app.keyboards.firstMatch
        if !keyboard.waitForExistence(timeout: 2), app.buttons["Keyboard"].exists {
            app.buttons["Keyboard"].tap()
            let show = app.buttons["Show Keyboard"]
            XCTAssertTrue(show.waitForExistence(timeout: 3)); show.tap()
        }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        waitForLatestClearOfComposer("Keyboard shown", in: app)
        XCTAssertLessThanOrEqual(composerRegion.frame.maxY, keyboard.frame.minY + 1, "The composer sits above the keyboard")
        capture(app, "Bottom edge guard - latest above composer with keyboard - \(name)")
        // A tap in the timeline's blank leading padding just above the composer dismisses without scrolling.
        let transcript = app.scrollViews["companion-transcript"].frame.intersection(app.frame)
        let point = CGPoint(x: transcript.minX + 8, y: min(transcript.maxY, composerRegion.frame.minY) - 12)
        XCTAssertFalse(keyboard.frame.contains(point))
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        waitForLatestClearOfComposer("Keyboard hidden again", in: app)
        waitForReadingPositionReturn(rest, in: app)
    }
    func testLatestClearsComposerDark() { latestClearsComposer(["--companion-header-idle"], "dark") }
    func testLatestClearsComposerLight() { latestClearsComposer(["--companion-header-idle", "--companion-header-light"], "light") }
}
