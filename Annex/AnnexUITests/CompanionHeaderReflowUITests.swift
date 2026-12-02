import XCTest

/// #554: record 14 seconds of main-run-loop header geometry across streaming, scroll/navigation/background
/// disturbances. AX is used for phase commands and one final snapshot, never as the sampling clock.
@MainActor final class CompanionHeaderReflowUITests: ReliableUITestCase {
    private struct Report: Decodable {
        struct Range: Decodable {
            let minX: Double; let maxX: Double; let minWidth: Double; let maxWidth: Double
            private enum CodingKeys: String, CodingKey { case minX = "x", maxX = "X", minWidth = "w", maxWidth = "W" }
        }
        struct Phase: Decodable {
            let samples: Int
            let missing: Int
            let violations: Int
            let streamedChunks: Int
            private enum CodingKeys: String, CodingKey {
                case samples = "s", missing = "m", violations = "v", streamedChunks = "t"
            }
        }
        let finished: Bool
        let disturbances: Int
        let phases: [Phase]
        let ranges: [String: Range]
        private enum CodingKeys: String, CodingKey { case finished = "f", disturbances = "d", phases = "p", ranges = "r" }
    }

    enum Disturbance { case scroll, pushPop, background }

    private func disturb(_ app: XCUIApplication, _ disturbance: Disturbance, index: Int) {
        switch disturbance {
        case .scroll:
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: index == 0 ? 0.35 : 0.65))
            start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset:
                CGVector(dx: 0.5, dy: index == 0 ? 0.65 : 0.35)))
        case .pushPop:
            if index == 0 {
                // Stop before releasing: a fast release can finish an interactive pop even at 20% width.
                let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
                edge.press(forDuration: 0.05,
                           thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)),
                           withVelocity: .slow, thenHoldForDuration: 0.5)
                XCTAssertTrue(app.buttons["companion-chat-header"].exists, "The partial swipe must leave the chat open")
            } else {
                app.navigationBars.buttons["Back"].firstMatch.tap()
                let open = app.buttons["header-fixture-open-chat"]
                XCTAssertTrue(open.waitForExistence(timeout: 5)); open.tap()
                XCTAssertTrue(app.buttons["companion-chat-header"].waitForExistence(timeout: 5))
            }
        case .background:
            XCUIDevice.shared.press(.home)
            app.activate()
            XCTAssertTrue(app.buttons["companion-chat-header"].waitForExistence(timeout: 10))
        }
    }

    private func sampleReflow(_ flags: [String], name: String, disturbance: Disturbance = .scroll) {
        let app = launchApp(["--companion-preview", "--companion-preview-header-fixture", "--companion-header-stream",
                             "--companion-header-reflow-recorder"] + flags, attempts: 1)
        let pushed = flags.contains("--companion-header-pushed")
        if pushed {
            let open = app.buttons["header-fixture-open-chat"]
            XCTAssertTrue(open.waitForExistence(timeout: 10)); open.tap()
        }
        XCTAssertTrue(app.buttons["companion-chat-header"].waitForExistence(timeout: 10))
        var disturbances = 0
        for phase in 0..<3 {
            let record = app.buttons["header-reflow-record-\(phase)"]
            XCTAssertTrue(record.waitForExistence(timeout: 10), "The preceding phase must finish recording")
            if phase > 0 {
                disturb(app, disturbance, index: phase - 1)
                disturbances += 1
            }
            record.tap()
            // Sleep only the test runner while the app's display link records. Even phase-status polling would
            // serialize AX trees during the observation window and could stall the app on an overloaded host.
            Thread.sleep(forTimeInterval: phase == 0 ? 2 : 6)
        }
        XCTAssertTrue(app.staticTexts["header-reflow-result"].waitForExistence(timeout: 10))

        // One final AX snapshot contains the completed summary and the actual accessible header controls.
        // Cross-check the probes against AX so a misplaced/oversized debug anchor cannot produce a false green.
        guard let root = try? app.snapshot() else { XCTFail("The final accessibility snapshot must exist"); return }
        var summary: String?
        var frames: [String: CGRect] = [:]
        func walk(_ node: XCUIElementSnapshot) {
            if node.identifier == "header-reflow-result" { summary = node.value as? String }
            if ["companion-chat-header", "companion-chat-header-actions", "header-fixture-menu"].contains(node.identifier) {
                frames[node.identifier] = node.frame
            }
            if pushed, node.elementType == .button, node.label == "Back" { frames["Back"] = node.frame }
            node.children.forEach(walk)
        }
        walk(root)
        guard let summary, let data = summary.data(using: .utf8), let report = try? JSONDecoder().decode(Report.self, from: data) else {
            XCTFail("The recorder must return its completed JSON report: \(summary ?? "missing")"); return
        }
        let attachment = XCTAttachment(string: summary)
        attachment.name = "554 in-app reflow samples \(name)"; attachment.lifetime = .keepAlways; add(attachment)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "554 after stream \(name)"; shot.lifetime = .keepAlways; add(shot)
        print("HEADER_REFLOW \(name) phaseSamples=\(report.phases.map(\.samples)) streamedChunks=\(report.phases.map(\.streamedChunks)) missing=\(report.phases.map(\.missing)) violations=\(report.phases.map(\.violations))")
        XCTAssertTrue(report.finished)
        XCTAssertEqual(disturbances, 2, "Both disturbances must run")
        XCTAssertEqual(report.disturbances, 2)
        XCTAssertEqual(report.phases.count, 3)
        for (phase, sample) in report.phases.enumerated() {
            // At least 30 display-link observations per phase, independent of host/AX round-trip speed.
            XCTAssertGreaterThanOrEqual(sample.samples, 30, "\(name): too few in-app samples in phase \(phase)")
            XCTAssertGreaterThanOrEqual(sample.streamedChunks, 2, "\(name): streaming must advance in phase \(phase)")
            XCTAssertEqual(sample.missing, 0, "\(name): name/actions missing in phase \(phase)")
            XCTAssertEqual(sample.violations, 0, "\(name): geometry violations in phase \(phase): \(report.ranges)")
        }
        if let identity = report.ranges["identity"] {
            XCTAssertLessThanOrEqual(identity.maxX - identity.minX, 1, "The title position must stay stable while streaming")
            XCTAssertLessThanOrEqual(identity.maxWidth - identity.minWidth, 1, "The title width must stay stable while streaming")
        }
        for (part, identifier) in [("identity", "companion-chat-header"), ("actions", "companion-chat-header-actions"),
                                   ("leading", pushed ? "Back" : "header-fixture-menu")] {
            guard let measured = report.ranges[part], let frame = frames[identifier] else {
                XCTFail("\(name): missing \(part) probe or AX control"); continue
            }
            XCTAssertGreaterThanOrEqual(Double(frame.minX), measured.minX - 0.5, "\(part): probe must match AX")
            XCTAssertLessThanOrEqual(Double(frame.minX), measured.maxX + 0.5, "\(part): probe must match AX")
            XCTAssertGreaterThanOrEqual(Double(frame.width), measured.minWidth - 0.5, "\(part): probe must match AX")
            XCTAssertLessThanOrEqual(Double(frame.width), measured.maxWidth + 0.5, "\(part): probe must match AX")
        }
    }

    func testOrchestratorNameWithBackDoesNotReflowWhileStreaming() {
        sampleReflow(["--companion-header-orchestrator-name", "--companion-header-pushed"], name: "orchestrator back")
    }
    func testOrchestratorNameWithLeadingItemDoesNotReflowWhileStreaming() {
        sampleReflow(["--companion-header-orchestrator-name"], name: "orchestrator leading")
    }
    func testOrchestratorNameDoesNotReflowAcrossBackSwipeAndPushWhileStreaming() {
        sampleReflow(["--companion-header-orchestrator-name", "--companion-header-pushed"], name: "orchestrator push-pop",
                     disturbance: .pushPop)
    }
    func testOrchestratorNameDoesNotReflowAcrossBackgroundingWhileStreaming() {
        sampleReflow(["--companion-header-orchestrator-name", "--companion-header-pushed"], name: "orchestrator background",
                     disturbance: .background)
    }
    func testLongNameWithBackDoesNotReflowWhileStreaming() {
        sampleReflow(["--companion-header-long-name", "--companion-header-pushed"], name: "long back")
    }
}
