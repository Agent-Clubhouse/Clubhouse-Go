import XCTest

/// Opt-in Release simulator benchmark. UIKit animations remain enabled. One launched app owns
/// the first open and every warm pair; unsupported simulator XCTHitchMetric is deliberately omitted.
@MainActor final class CompanionDispatcherMotionPerformanceUITests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["GO_DISPATCHER_MOTION_BENCHMARK"] == "1",
                          "Opt-in Release motion measurements; ordinary CI retains functional motion tests")
        continueAfterFailure = false
        executionTimeAllowance = 240
        if XCUIDevice.shared.orientation != .portrait { XCUIDevice.shared.orientation = .portrait }
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name; image.lifetime = .keepAlways; add(image)
    }

    private func launcher(_ app: XCUIApplication) -> XCUIElement {
        // iOS's native bottom accessory can preserve the label but omit its SwiftUI identifier.
        app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@",
                                        "companion-dispatcher-launch", "Dispatcher")).firstMatch
    }

    private func cycle(_ app: XCUIApplication, captureViews: Bool = false) {
        let launch = launcher(app)
        XCTAssertTrue(launch.waitForExistence(timeout: 15))
        XCTAssertTrue(launch.wait(for: \.isHittable, toEqual: true, timeout: 10))
        // Native transforms can round 44pt down by one representable CGFloat; no pixel tolerance.
        XCTAssertGreaterThanOrEqual(launch.frame.width.nextUp, 44)
        XCTAssertGreaterThanOrEqual(launch.frame.height.nextUp, 44)
        XCTAssertGreaterThan(launch.frame.midX, app.tabBars.buttons["Search"].frame.maxX,
                             "The benchmark opens the native trailing slot, never a similarly named row")
        if captureViews {
            FileHandle.standardOutput.write(Data("DISPATCHER_PROFILE_FIRST_OPEN\n".utf8))
            Thread.sleep(forTimeInterval: 2) // Let the external CPU sampler attach before the first tap.
        }
        launch.tap()
        Thread.sleep(forTimeInterval: 1) // Runner-only: no AX snapshots may obstruct the live animation.
        let close = app.buttons["companion-dispatcher-close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertGreaterThanOrEqual(close.frame.width.nextUp, 44)
        XCTAssertGreaterThanOrEqual(close.frame.height.nextUp, 44)
        XCTAssertFalse(app.tabBars.firstMatch.isHittable)
        if captureViews { capture(app, "First Dispatcher fully open") }
        close.tap()
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))
        XCTAssertTrue(launch.wait(for: \.isHittable, toEqual: true, timeout: 10))
        if captureViews { capture(app, "First close returned to Home") }
    }

    func testWarmupReadinessProbe() {
        let app = XCUIApplication()
        app.launchArguments = ["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-home",
            "--companion-preview-long-reply", "--companion-preview-cached-dispatcher", "--dispatcher-motion-probe", "--dispatcher-warmup-readiness"]
        app.launchEnvironment["GO_DISPATCHER_MOTION_CASE"] = "readiness"
        app.launch()
        defer { app.terminate() }
        Thread.sleep(forTimeInterval: 3)
        cycle(app, captureViews: true)
    }

    func testFirstOpenThenEightMeasuredWarmMaximizeMinimizePairs() {
        let app = XCUIApplication()
        app.launchArguments = ["--companion-preview", "--companion-preview-dispatcher",
                               "--companion-preview-start-home", "--companion-preview-long-reply", "--companion-preview-cached-dispatcher",
                               "--dispatcher-motion-probe"]
        app.launchEnvironment["GO_DISPATCHER_MOTION_CASE"] = "driver"
        app.launch()
        defer { app.terminate() }
        let launch = launcher(app)
        if !launch.waitForExistence(timeout: 20) {
            capture(app, "Missing initial Dispatcher launcher")
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "Initial hierarchy"; tree.lifetime = .keepAlways; add(tree)
            XCTFail("The sample desktop must provide its Dispatcher launcher")
            return
        }
        cycle(app, captureViews: true) // First-ever hosted layout is retained as its own frame pair.
        let options = XCTMeasureOptions()
        options.iterationCount = 8
        measure(metrics: [
            XCTOSSignpostMetric(subsystem: "com.Agent-Clubhouse.Go", category: "DispatcherMotion", name: "DispatcherOpen"),
            XCTOSSignpostMetric(subsystem: "com.Agent-Clubhouse.Go", category: "DispatcherMotion", name: "DispatcherClose"),
            XCTClockMetric()
        ], options: options) { cycle(app) }
        // XCTest discards one warm-up pair: frame audit requires 20 ordered rows in total,
        // then compares first-open separately and the final eight measured warm pairs.
    }
}
