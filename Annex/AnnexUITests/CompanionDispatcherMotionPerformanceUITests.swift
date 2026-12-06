import XCTest

/// Opt-in Release simulator benchmark. It deliberately bypasses ReliableUITestCase's
/// --ui-testing-fast flag, which disables UIKit animations and cannot prove motion quality.
@MainActor final class CompanionDispatcherMotionPerformanceUITests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["GO_DISPATCHER_MOTION_BENCHMARK"] == "1",
                          "Opt-in Release animation measurements; ordinary CI retains the functional motion tests")
        continueAfterFailure = false
        executionTimeAllowance = 300
        if XCUIDevice.shared.orientation != .portrait { XCUIDevice.shared.orientation = .portrait }
    }

    private func application(_ sample: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-home", "--companion-preview-long-reply", "--dispatcher-motion-probe"]
        app.launchEnvironment["GO_DISPATCHER_MOTION_CASE"] = sample
        return app
    }

    private func sample(_ app: XCUIApplication) {
        if app.state != .notRunning { app.terminate() }
        app.launch()
        let launch = app.buttons["companion-dispatcher-launch"]
        XCTAssertTrue(launch.waitForExistence(timeout: 15))
        XCTAssertTrue(launch.wait(for: \.isHittable, toEqual: true, timeout: 10))
    }

    private func cycle(_ app: XCUIApplication, screenshots: Bool = false) {
        let launch = app.buttons["companion-dispatcher-launch"]
        // Native transforms can round 44pt down by one representable CGFloat; no pixel tolerance.
        XCTAssertGreaterThanOrEqual(launch.frame.width.nextUp, 44)
        XCTAssertGreaterThanOrEqual(launch.frame.height.nextUp, 44)
        launch.tap()
        let close = app.buttons["companion-dispatcher-close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertGreaterThanOrEqual(close.frame.width.nextUp, 44)
        XCTAssertGreaterThanOrEqual(close.frame.height.nextUp, 44)
        XCTAssertFalse(app.tabBars.firstMatch.isHittable)
        if screenshots {
            let image = XCTAttachment(screenshot: app.screenshot())
            image.name = "Dispatcher fully open"; image.lifetime = .keepAlways; add(image)
        }
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))
        XCTAssertTrue(launch.wait(for: \.isHittable, toEqual: true, timeout: 10))
        if screenshots {
            let image = XCTAttachment(screenshot: app.screenshot())
            image.name = "Dispatcher returned to Home"; image.lifetime = .keepAlways; add(image)
        }
    }

    private func metrics(_ app: XCUIApplication) -> [any XCTMetric] {
        [XCTOSSignpostMetric(subsystem: "com.Agent-Clubhouse.Go", category: "DispatcherMotion", name: "DispatcherOpen"),
         XCTOSSignpostMetric(subsystem: "com.Agent-Clubhouse.Go", category: "DispatcherMotion", name: "DispatcherClose"),
         XCTOSSignpostMetric(subsystem: "com.Agent-Clubhouse.Go", category: "DispatcherMotion", name: "DispatcherContentUpdate"),
         XCTHitchMetric(application: app), XCTClockMetric()]
    }

    func testDispatcherReferenceScreenshots() {
        let app = application("reference")
        sample(app)
        cycle(app, screenshots: true)
    }

    func testWarmDispatcherOpenAndCloseMotion() {
        let app = application("warm")
        sample(app)
        cycle(app) // Warm the retained hosting graph and its transcript outside measurement.
        let options = XCTMeasureOptions()
        options.iterationCount = 8
        measure(metrics: metrics(app), options: options) { cycle(app) }
    }

    func testColdDispatcherOpenAndCloseMotion() {
        let app = application("cold")
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        measure(metrics: metrics(app), options: options) {
            sample(app)
            startMeasuring()
            cycle(app)
            stopMeasuring()
            app.terminate()
        }
    }
}
