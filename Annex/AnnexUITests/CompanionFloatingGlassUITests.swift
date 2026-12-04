import XCTest

/// Material evidence uses only the built-in sample desktop, with socket-free fixture states.
@MainActor final class CompanionFloatingGlassUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func capture(theme: String, light: Bool = false) {
        for scenario in ["idle", "working", "slash", "pending", "sleeping", "ready", "terminal"] {
            var flags = ["--companion-preview", "--companion-preview-header-fixture", theme,
                         "--companion-glass-scenario=" + scenario]
            if light { flags.append("--companion-header-light") }
            let app = launchApp(flags, attempts: 1)
            defer { app.terminate() }
            XCTAssertTrue(app.buttons["companion-chat-header"].waitForExistence(timeout: 10))
            if scenario == "slash" { element(app, "companion-composer").tap() }
            let expected = switch scenario {
            case "slash": element(app, "companion-slash-menu")
            case "pending": element(app, "companion-pinned-decision")
            case "ready": element(app, "companion-created-agent")
            case "sleeping": app.buttons["companion-wake"]
            case "terminal": app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "runs in a terminal")).firstMatch
            default: element(app, "companion-composer")
            }
            XCTAssertTrue(expected.waitForExistence(timeout: 10), scenario)
            if scenario == "working" {
                element(app, "companion-composer").tap()
                XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
                XCTAssertTrue(app.buttons["companion-interrupt"].isHittable)
            }
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "Floating glass \(theme) \(scenario)"
            shot.lifetime = .keepAlways
            add(shot)
        }
    }

    func testSampleLightSurfaces() { capture(theme: "--companion-header-latte", light: true) }
    func testSampleDarkSurfaces() { capture(theme: "--companion-header-mocha") }
    func testSampleHighContrastSurfaces() { capture(theme: "--companion-header-terminal") }

    func testDarkFloatingLabelsOverBrightWash() throws {
        for scenario in ["slash", "idle", "terminal"] {
            let app = launchApp(["--companion-preview", "--companion-preview-header-fixture",
                "--companion-header-bright-wash", "--companion-glass-scenario=" + scenario], attempts: 1)
            defer { app.terminate() }
            XCTAssertTrue(app.buttons["companion-chat-header"].waitForExistence(timeout: 10))
            if scenario == "slash" { element(app, "companion-composer").tap() }
            let label = switch scenario {
            case "slash": app.staticTexts["/review"]
            case "terminal": app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "runs in a terminal")).firstMatch
            default: app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Review worker")).firstMatch
            }
            XCTAssertTrue(label.waitForExistence(timeout: 10))
            XCTAssertTrue(label.isHittable && app.frame.contains(label.frame), "Sample the visible label, not clipped popup content")
            if scenario == "slash" {
                XCTAssertTrue(element(app, "companion-slash-menu").frame.contains(label.frame))
            }
            let shot = app.screenshot()
            let attachment = XCTAttachment(screenshot: shot)
            attachment.name = "Floating contrast \(scenario)"; attachment.lifetime = .keepAlways; add(attachment)
            let image = try XCTUnwrap(shot.image.cgImage)
            let raster = try XCTUnwrap(HeaderContrastPixels(image))
            let scale = CGFloat(image.width) / app.frame.width
            let sample = try XCTUnwrap(raster.sample(label.frame, scale: scale, lightLabels: true))
            print("FLOATING_CONTRAST scenario=\(scenario) rect=\(label.frame) scale=\(scale) fill=\(sample.background) ink=\(sample.foreground) ratio=\(sample.contrast)")
            XCTAssertLessThan(sample.background, 0.2, "Dark material keeps its appearance over the bright wash")
            XCTAssertGreaterThanOrEqual(sample.contrast, 4.5, "Actual rendered \(scenario) label")
        }
    }

    func testDispatcherPrincipalClearsChipRow() {
        for flags in [["--companion-preview-theme-latte"], ["--companion-preview-theme-mocha"],
                      ["--companion-preview-theme-mocha", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]] {
            let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-dispatch",
                "--companion-preview-multiple-dispatchers", "--companion-preview-named-dispatchers"] + flags, attempts: 1)
            defer { app.terminate() }
            let identity = app.buttons["companion-chat-header"]
            XCTAssertTrue(identity.waitForExistence(timeout: 10))
            for host in ["preview-studio", "preview-laptop"] {
                let chip = app.buttons["dispatcher-desktop-" + host]
                XCTAssertTrue(chip.exists && chip.isHittable)
                XCTAssertLessThanOrEqual(identity.frame.maxY, chip.frame.minY, "The principal clears \(host)'s chip")
            }
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "Dispatcher chip clearance \(flags.joined(separator: " "))"
            shot.lifetime = .keepAlways
            add(shot)
        }
    }
}
