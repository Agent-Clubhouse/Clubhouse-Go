import XCTest
import UIKit
import WebKit
@testable import ClubhouseGo

@MainActor final class CompanionHTMLLivenessTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        try await CompanionHTMLWebKitTestSupport.warmUpIfNeeded(in: self)
    }

    private func mount(_ view: WKWebView) async throws -> @MainActor () -> Void {
        try await CompanionHTMLWebKitTestSupport.mount(view, in: self)
    }

    func testDelayedIsolationSetupDoesNotConsumeContentResponseBudget() async throws {
        var release: CheckedContinuation<Void, Never>?
        var stopReason: String?
        let compiling = expectation(description: "Isolation compiler held")
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { stopReason = $0 }, compileRules: { identifier, source in
            compiling.fulfill()
            await withCheckedContinuation { release = $0 }
            return try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: source)
        })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator)
        let unmount = try await mount(view)
        let probe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator)
        defer { release?.resume(); coordinator.retire(); unmount() }
        coordinator.update(source: "<h1>Delayed setup</h1>")
        await fulfillment(of: [compiling], timeout: 3)
        try await Task.sleep(for: .milliseconds(5300))
        XCTAssertFalse(coordinator.retired, "No page has executed or received a liveness probe during isolation setup (stopReason=\(stopReason ?? "nil"))")
        guard !coordinator.retired else { return }
        release?.resume(); release = nil
        do {
            try await probe.waitForFinish()
        } catch {
            if let stopReason { XCTFail("Coordinator stopped before finish: \(stopReason)") }
            throw error
        }
        XCTAssertNil(stopReason)
        XCTAssertFalse(coordinator.retired)
    }
    func testDelayedFirstDeliveryDoesNotConsumeContentResponseBudget() async throws {
        let requested = expectation(description: "First delivery held")
        var stopReason: String?
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { stopReason = $0 })
        let handler = HeldHTMLDelivery(document: coordinator.document, requested: { requested.fulfill() })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator, documentHandler: handler)
        let unmount = try await mount(view)
        let probe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator)
        defer { coordinator.retire(); handler.clear(); unmount() }
        coordinator.update(source: "<h1>Delayed delivery</h1>")
        await fulfillment(of: [requested], timeout: 5)
        try await Task.sleep(for: .milliseconds(5300))
        XCTAssertFalse(coordinator.retired, "A held native response has not committed any page content (stopReason=\(stopReason ?? "nil"))")
        guard !coordinator.retired else { return }
        handler.deliver(to: view)
        do {
            try await probe.waitForFinish()
        } catch {
            if let stopReason { XCTFail("Coordinator stopped before finish: \(stopReason)") }
            throw error
        }
        XCTAssertNil(stopReason)
        XCTAssertFalse(coordinator.retired)
    }
    func testDelayedIdlePollingDoesNotInventAnUnansweredProbe() async throws {
        var stopReason: String?
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { stopReason = $0 })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator)
        let unmount = try await mount(view)
        let probe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator)
        defer { coordinator.retire(); unmount() }
        coordinator.update(source: "<h1>Responsive idle page</h1>")
        do {
            try await probe.waitForFinish()
        } catch {
            if let stopReason { XCTFail("Coordinator stopped before finish: \(stopReason)") }
            throw error
        }
        // A native round trip fences didFinish's outstanding isolation check before delaying its next poll.
        _ = try await view.evaluateJavaScript("true")
        let confirmed = await eventually { coordinator.heartbeat != nil }
        XCTAssertTrue(confirmed)
        // Simulate an idle poll whose main-actor scheduling is delayed, not an outstanding WebKit request.
        coordinator.heartbeat?.cancel(); coordinator.heartbeat = nil
        try await Task.sleep(for: .milliseconds(5300))
        XCTAssertFalse(coordinator.retired, "No probe was issued during this idle interval (stopReason=\(stopReason ?? "nil"))")
        guard !coordinator.retired else { return }
        coordinator.ping()
        let answered = await eventually { coordinator.heartbeat != nil }
        XCTAssertTrue(answered)
        XCTAssertNil(stopReason)
    }
    func testNeverCommittingPageStopsAtBoundedSetupDeadline() async throws {
        let stopped = expectation(description: "Setup deadline stops page")
        var reason = ""
        var stoppedAt: ContinuousClock.Instant?
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { reason = $0; stoppedAt = .now; stopped.fulfill() })
        let handler = HeldHTMLDelivery(document: coordinator.document, requested: {})
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator, documentHandler: handler)
        let unmount = try await mount(view)
        defer { coordinator.retire(); handler.clear(); unmount(); withExtendedLifetime(view) {} }
        let start = ContinuousClock.now
        // A busy runner can hold up the main thread for seconds. A plain timer for the same moment is held up just as long,
        // so the page must stop close to that timer, not close to 15 s on the clock.
        let plainTimer = Task { @MainActor in
            try await Task.sleep(until: start.advanced(by: .seconds(15)), clock: .continuous)
            return ContinuousClock.now
        }
        coordinator.update(source: "<h1>Never delivered</h1>")
        await fulfillment(of: [stopped], timeout: 45)
        let stop = try XCTUnwrap(stoppedAt), due = try await plainTimer.value
        XCTAssertGreaterThanOrEqual(start.duration(to: stop), .milliseconds(14800))
        XCTAssertLessThan(due.duration(to: stop), .seconds(2))
        XCTAssertTrue(reason.hasPrefix("Page stopped:"))
        XCTAssertTrue(reason.contains("15 seconds"))
        XCTAssertTrue(reason.contains("Source remains available"))
        XCTAssertTrue(coordinator.retired)
        XCTAssertNil(coordinator.document.data)
    }
    func testRealPostCommitHangStillStopsWithinFiveSecondsWithoutPollExtension() async throws {
        let stopped = expectation(description: "Outstanding probe times out")
        var stoppedAt: ContinuousClock.Instant?
        var reason = ""
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { stoppedAt = .now; reason = $0; stopped.fulfill() })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator)
        let unmount = try await mount(view)
        let probe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator)
        defer { coordinator.retire(); unmount() }
        coordinator.update(source: "<h1>Committed before the hang</h1>")
        try await probe.waitForFinish()
        // A native round trip fences didFinish's outstanding isolation check before delaying its next poll.
        _ = try await view.evaluateJavaScript("true")
        let confirmed = await eventually { coordinator.heartbeat != nil }
        XCTAssertTrue(confirmed)
        coordinator.heartbeat?.cancel(); coordinator.heartbeat = nil
        let start = ContinuousClock.now
        view.evaluateJavaScript("while (true) {}") { _, _ in }
        coordinator.ping()
        let overlapping = Task {
            for _ in 0..<60 {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                coordinator.ping()
            }
        }
        defer { overlapping.cancel() }
        await fulfillment(of: [stopped], timeout: 7)
        let elapsed = start.duration(to: try XCTUnwrap(stoppedAt))
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(4500))
        XCTAssertLessThan(elapsed, .milliseconds(5750))
        XCTAssertTrue(reason.contains("5 seconds"))
        XCTAssertTrue(coordinator.retired)
        XCTAssertNil(coordinator.document.data)
    }
    func testInactiveAppDoesNotStopAPageAndReturningResumesItsChecks() async throws {
        var stopReason: String?
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { stopReason = $0 })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator)
        let unmount = try await mount(view)
        let probe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator)
        defer { coordinator.retire(); unmount() }
        coordinator.update(source: "<h1>Resting page</h1><script>window.score = 41</script>")
        try await probe.waitForFinish()
        // A page frozen by iOS leaves its probe unanswered. This one is busy past the whole five-second limit.
        view.evaluateJavaScript("const end = Date.now() + 6500; while (Date.now() < end) {} true") { _, _ in }
        coordinator.ping()
        XCTAssertNotNil(coordinator.pendingProbe)
        coordinator.setPaused(true)
        XCTAssertNil(coordinator.heartbeat); XCTAssertNil(coordinator.watchdog)
        try await Task.sleep(for: .milliseconds(7500))
        XCTAssertFalse(coordinator.retired, stopReason ?? "")
        XCTAssertNil(coordinator.heartbeat, "An answer that arrives while inactive must not start polling again")
        coordinator.setPaused(false)
        let resumed = await eventually { coordinator.heartbeat != nil }
        XCTAssertTrue(resumed)
        let score = try await view.evaluateJavaScript("++window.score") as? Int
        XCTAssertEqual(score, 42, "The same running page survives the interruption")
        XCTAssertNil(stopReason)
    }
    func testInactiveFlappingCannotRenewAHungPagesDeadline() async throws {
        let stopped = expectation(description: "Hung page stops")
        var reason = ""
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { reason = $0; stopped.fulfill() })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator)
        let unmount = try await mount(view)
        let probe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator)
        defer { coordinator.retire(); unmount() }
        coordinator.update(source: "<h1>Committed before the hang</h1>")
        try await probe.waitForFinish()
        _ = try await view.evaluateJavaScript("true")
        let confirmed = await eventually { coordinator.heartbeat != nil }
        XCTAssertTrue(confirmed)
        coordinator.heartbeat?.cancel(); coordinator.heartbeat = nil
        view.evaluateJavaScript("while (true) {}") { _, _ in }
        coordinator.ping()
        let original = try XCTUnwrap(coordinator.pendingProbe)
        // Three active stretches of 1.5 s use 4.5 s of the limit; the pauses between them use none and give none back.
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(1500))
            XCTAssertFalse(coordinator.retired)
            coordinator.setPaused(true)
            try await Task.sleep(for: .milliseconds(700))
            XCTAssertFalse(coordinator.retired)
            XCTAssertEqual(coordinator.pendingProbe, original)
            coordinator.setPaused(false)
        }
        let resumed = ContinuousClock.now
        await fulfillment(of: [stopped], timeout: 4)
        XCTAssertLessThan(resumed.duration(to: .now), .milliseconds(1500), "Only the unused half second may remain")
        XCTAssertTrue(reason.contains("5 seconds"))
        XCTAssertTrue(coordinator.retired)
    }
    func testReconfigurationDoesNotGiveExecutingOldContentTheSetupBudget() async throws {
        var calls = 0
        var release: CheckedContinuation<Void, Never>?
        var stoppedAt: ContinuousClock.Instant?
        let stopped = expectation(description: "Old executing page retains five-second bound")
        let compiling = expectation(description: "Replacement isolation held")
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { _ in stoppedAt = .now; stopped.fulfill() }, compileRules: { identifier, source in
            calls += 1
            if calls > 1 {
                compiling.fulfill()
                await withCheckedContinuation { release = $0 }
            }
            return try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: source)
        })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator)
        let unmount = try await mount(view)
        let probe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator)
        defer { release?.resume(); coordinator.retire(); unmount() }
        coordinator.update(source: "<h1>Old committed page</h1>")
        try await probe.waitForFinish()
        _ = try await view.evaluateJavaScript("true")
        let start = ContinuousClock.now
        view.evaluateJavaScript("while (true) {}") { _, _ in }
        coordinator.update(source: "<h1>Replacement still configuring</h1>")
        await fulfillment(of: [compiling], timeout: 2)
        await fulfillment(of: [stopped], timeout: 7)
        XCTAssertLessThan(start.duration(to: try XCTUnwrap(stoppedAt)), .milliseconds(5750))
        XCTAssertTrue(coordinator.retired)
    }
    func testDelayedRepeatedReconfigurationCannotRenewAnOutstandingProbeDeadline() async throws {
        var calls = 0
        var releases: [CheckedContinuation<Void, Never>] = []
        var stoppedAt: ContinuousClock.Instant?
        let stopped = expectation(description: "Original probe deadline survives repeated setup")
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { _ in stoppedAt = .now; stopped.fulfill() }, compileRules: { identifier, source in
            calls += 1
            if calls > 1 { await withCheckedContinuation { releases.append($0) } }
            return try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: source)
        })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator)
        let unmount = try await mount(view)
        let probe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator)
        defer { coordinator.retire(); releases.forEach { $0.resume() }; unmount() }
        coordinator.update(source: "<h1>Committed old page</h1>")
        try await probe.waitForFinish()
        _ = try await view.evaluateJavaScript("true")
        let confirmed = await eventually { coordinator.heartbeat != nil }
        XCTAssertTrue(confirmed)
        coordinator.heartbeat?.cancel(); coordinator.heartbeat = nil
        let start = ContinuousClock.now
        view.evaluateJavaScript("while (true) {}") { _, _ in }
        coordinator.ping()
        let original = try XCTUnwrap(coordinator.pendingProbe)
        let replacements = Task {
            for index in 1...2 {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                coordinator.update(source: "<h1>Held replacement \(index)</h1>")
                XCTAssertEqual(coordinator.pendingProbe, original, "Setup must retain the executing document's outstanding probe")
            }
        }
        defer { replacements.cancel() }
        await fulfillment(of: [stopped], timeout: 7)
        let elapsed = start.duration(to: try XCTUnwrap(stoppedAt))
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(4500))
        XCTAssertLessThan(elapsed, .milliseconds(5750), "Two and four seconds of consumed budget cannot be renewed by source updates")
        XCTAssertTrue(coordinator.retired)
    }
}

@MainActor private final class HeldHTMLDelivery: NSObject, WKURLSchemeHandler {
    let document: CompanionHTMLSandbox.Document
    let requested: () -> Void
    private var task: (any WKURLSchemeTask)?
    init(document: CompanionHTMLSandbox.Document, requested: @escaping () -> Void) {
        self.document = document; self.requested = requested
    }
    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        task = urlSchemeTask; requested()
    }
    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) { task = nil }
    func deliver(to view: WKWebView) {
        guard let task else { return }
        self.task = nil; document.webView(view, start: task)
    }
    func clear() { task = nil }
}
