import XCTest

/// #554: with a long name while a reply streams and the transcript scrolls, the header must not reflow. The name
/// stays centred between the side items and the trailing actions pill stays on screen, at every sampled tick.
///
/// Each sample is one navigation-bar accessibility snapshot. Its cadence depends on the runner, so a reflow shorter
/// than that can slip between samples. Nothing is sampled while a disturbance (drag, push, background) runs; a
/// sample with the name or actions missing counts as a violation, except within 1s after a disturbance.
/// The fixture advances the context ring with every streamed chunk. Require distinct context values before and
/// after both disturbances, plus a sample-density floor in each phase. Runner timing evidence is in the fixing PR.
@MainActor final class CompanionHeaderReflowUITests: ReliableUITestCase {
    private struct Frames { let identity: CGRect; let actions: CGRect; let leading: CGRect?; let context: String? }

    /// One accessibility snapshot per sample, so a sample is a single moment rather than several queries apart.
    private func frames(_ app: XCUIApplication, leadingID: String?) -> Frames? {
        // Serializing the growing transcript is unrelated work for this sampler.
        // All measured controls share the navigation bar, including the native Back button.
        guard let root = try? app.navigationBars.firstMatch.snapshot() else { return nil }
        var found: [String: CGRect] = [:]
        var back: CGRect?
        var context: String?
        func walk(_ node: XCUIElementSnapshot) {
            if ["companion-chat-header", "companion-chat-header-actions"].contains(node.identifier) || node.identifier == leadingID {
                found[node.identifier] = node.frame
            }
            if leadingID == nil, back == nil, node.elementType == .button, node.label == "Back" { back = node.frame }
            if node.identifier == "companion-context-usage" { context = node.value as? String }
            node.children.forEach(walk)
        }
        walk(root)
        guard let identity = found["companion-chat-header"], let actions = found["companion-chat-header-actions"] else { return nil }
        return Frames(identity: identity, actions: actions, leading: leadingID.flatMap { found[$0] } ?? back, context: context)
    }

    enum Disturbance { case scroll, pushPop, background }

    private func sampleReflow(_ flags: [String], name: String, disturbance: Disturbance = .scroll) {
        let app = launchApp(["--companion-preview", "--companion-preview-header-fixture", "--companion-header-stream"] + flags,
                            attempts: 1)
        let pushed = flags.contains("--companion-header-pushed")
        if pushed {
            let open = app.buttons["header-fixture-open-chat"]
            XCTAssertTrue(open.waitForExistence(timeout: 10)); open.tap()
        }
        XCTAssertTrue(app.buttons["companion-chat-header"].waitForExistence(timeout: 10))
        let screen = app.frame
        let leadingID = pushed ? nil : "header-fixture-menu"
        var samples = 0
        var violations: [String] = []
        let started = Date()
        var scrolled = 0 // disturbances so far
        var missing = 0, seenFull = false
        var graceUntil = Date.distantPast
        var streamingContexts = [Set<String>](repeating: [], count: 3)
        var phaseSamples = [Int](repeating: 0, count: 3)
        while Date().timeIntervalSince(started) < 14 {
            // Disturb the header twice mid-stream, as on the phone.
            // Leave room for sampling after the first gesture and its grace, rather than spending almost all
            // of the middle phase waiting for the gesture. The overall observation window remains 14s.
            if scrolled < 2, Date().timeIntervalSince(started) > Double(2 + 6 * scrolled) {
                switch disturbance {
                case .scroll:
                    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: scrolled == 0 ? 0.35 : 0.65))
                    start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset:
                        CGVector(dx: 0.5, dy: scrolled == 0 ? 0.65 : 0.35)))
                case .pushPop:
                    if scrolled == 0 {
                        // Stop before releasing: a fast release can finish an interactive pop even at 20% width.
                        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
                        edge.press(forDuration: 0.05,
                                   thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)),
                                   withVelocity: .slow, thenHoldForDuration: 0.5)
                        XCTAssertTrue(app.buttons["companion-chat-header"].exists, "The partial swipe must leave the chat open")
                    } else {
                        app.navigationBars.buttons["Back"].firstMatch.tap()
                        let open = app.buttons["header-fixture-open-chat"]
                        if open.waitForExistence(timeout: 5) { open.tap() }
                        _ = app.buttons["companion-chat-header"].waitForExistence(timeout: 5)
                    }
                case .background:
                    XCUIDevice.shared.press(.home)
                    app.activate()
                    _ = app.buttons["companion-chat-header"].waitForExistence(timeout: 10)
                }
                scrolled += 1
                graceUntil = Date().addingTimeInterval(1)
            }
            guard let f = frames(app, leadingID: leadingID) else {
                // A missing name or actions pill is the #554 symptom itself, once the header has been seen whole.
                if seenFull, Date() > graceUntil {
                    missing += 1
                    let t = String(format: "%.2f", Date().timeIntervalSince(started))
                    violations.append("t=\(t)s name or actions missing from the header")
                }
                continue
            }
            seenFull = true
            samples += 1
            if Date() > graceUntil {
                phaseSamples[scrolled] += 1
                if let context = f.context { streamingContexts[scrolled].insert(context) }
            }
            var problems: [String] = []
            if f.actions.maxX > screen.maxX + 0.5 { problems.append("actions past the right edge") }
            if f.identity.maxX + 4 > f.actions.minX { problems.append("identity overlaps actions") }
            if let leading = f.leading, f.identity.minX - 4 < leading.maxX { problems.append("identity overlaps the leading item") }
            if abs(f.identity.midX - screen.midX) > 1 { problems.append("identity off centre") }
            if !problems.isEmpty {
                let t = String(format: "%.2f", Date().timeIntervalSince(started))
                violations.append("t=\(t)s \(problems.joined(separator: ", ")) identity=\(f.identity) actions=\(f.actions) leading=\(String(describing: f.leading))")
                if violations.count == 1 {
                    let shot = XCTAttachment(screenshot: app.screenshot())
                    shot.name = "554 first reflow \(name)"; shot.lifetime = .keepAlways; add(shot)
                }
            }
        }
        let coverage = "phaseSamples=\(phaseSamples) streamedValues=\(streamingContexts.map(\.count))"
        print("HEADER_REFLOW \(name) samples=\(samples) missing=\(missing) violations=\(violations.count) \(coverage)")
        violations.prefix(20).forEach { print("HEADER_REFLOW \(name) \($0)") }
        let report = XCTAttachment(string: coverage + "\n" + violations.joined(separator: "\n"))
        report.name = "554 reflow samples \(name)"; report.lifetime = .keepAlways; add(report)
        let settled = XCTAttachment(screenshot: app.screenshot())
        settled.name = "554 after stream \(name)"; settled.lifetime = .keepAlways; add(settled)
        XCTAssertEqual(scrolled, 2, "\(name): both disturbances must run")
        for (phase, contexts) in streamingContexts.enumerated() {
            // Narrow snapshots measured at least 85 per phase on iOS 26.5 locally. Nine leaves roughly 9x
            // headroom for CI while rejecting a phase with only a couple of observations.
            XCTAssertGreaterThanOrEqual(phaseSamples[phase], 9,
                "\(name): too few header samples in phase \(phase), outside transition grace")
            XCTAssertGreaterThanOrEqual(contexts.count, 2,
                "\(name): must sample the header across streaming updates in phase \(phase), outside transition grace")
        }
        XCTAssertEqual(missing, 0, "\(name): the name or actions pill was missing in \(missing) samples")
        XCTAssertTrue(violations.isEmpty, "\(name): header reflowed in \(violations.count) of \(samples) samples; first: \(violations.first ?? "")")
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
