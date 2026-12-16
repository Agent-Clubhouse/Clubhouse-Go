import XCTest
import UIKit
import WebKit
@testable import ClubhouseGo

@MainActor final class CompanionHTMLLivenessTests: XCTestCase {
    /// The first page in a test process pays for launching WebKit's WebContent, Networking and GPU processes plus
    /// compiling the first content rule list (up to ~17 s on a loaded hosted runner). Warm those up once in a plain
    /// attached `WKWebView` outside `Coordinator`'s 15-second setup watchdog so tests measure liveness budgets rather
    /// than cold simulator XPC launch (#975, #1144).
    private static var webKitLaunched = false

    override func setUp() async throws {
        try await super.setUp()
        guard !Self.webKitLaunched else { return }
        let ruleID = "companion-html-warmup-\(UUID().uuidString)"
        let ruleURL = URL(string: "\(CompanionHTMLPreviewPolicy.scheme)://warmup/document")!
        _ = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: ruleID,
            encodedContentRuleList: try CompanionHTMLPreviewPolicy.rules(remote: false, documentURL: ruleURL)
        )
        defer { WKContentRuleListStore.default().removeContentRuleList(forIdentifier: ruleID) { _ in } }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        let unmount = try await mount(view)
        let observer = PlainWebKitWarmupObserver()
        view.navigationDelegate = observer
        defer { view.navigationDelegate = nil; view.stopLoading(); unmount(); withExtendedLifetime(observer) {} }
        view.loadHTMLString("<!doctype html><p>WebKit launch warm-up</p>", baseURL: nil)
        await waitForCondition(timeout: 45, "WebKit cold launch warm-up finished") { observer.finished || observer.failure != nil }
        if let failure = observer.failure {
            XCTFail("WebKit cold launch warm-up failed: \(failure)")
            throw URLError(.cannotLoadFromNetwork)
        }
        XCTAssertTrue(observer.finished, "WebKit cold launch warm-up did not finish")
        _ = try await view.evaluateJavaScript("true")
        Self.webKitLaunched = true
    }

    private func connectedWindowScene() async throws -> UIWindowScene {
        await waitForCondition(timeout: 10, "window scene connected") {
            UIApplication.shared.connectedScenes.contains { $0 is UIWindowScene }
        }
        return try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    }

    /// Attaches the test `WKWebView` to a key `UIWindow` matching the real preview sheet, so iOS 26.5 WebKit does
    /// not mark the unattached WebContent process freezable or idle-exit the GPU process mid-test.
    private func mount(_ view: WKWebView) async throws -> @MainActor () -> Void {
        let scene = try await connectedWindowScene()
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIViewController()
        host.view.backgroundColor = .white
        view.frame = host.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.addSubview(view)
        window.rootViewController = host
        window.makeKeyAndVisible()
        return {
            view.removeFromSuperview()
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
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
        coordinator.update(source: "<h1>Delayed setup</h1>", remote: false)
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
        coordinator.update(source: "<h1>Delayed delivery</h1>", remote: false)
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
        coordinator.update(source: "<h1>Responsive idle page</h1>", remote: false)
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
        coordinator.update(source: "<h1>Never delivered</h1>", remote: false)
        await fulfillment(of: [stopped], timeout: 17)
        let elapsed = start.duration(to: try XCTUnwrap(stoppedAt))
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(14800))
        XCTAssertLessThan(elapsed, .seconds(17))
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
        coordinator.update(source: "<h1>Committed before the hang</h1>", remote: false)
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
        coordinator.update(source: "<h1>Old committed page</h1>", remote: false)
        try await probe.waitForFinish()
        _ = try await view.evaluateJavaScript("true")
        let start = ContinuousClock.now
        view.evaluateJavaScript("while (true) {}") { _, _ in }
        coordinator.update(source: "<h1>Replacement still configuring</h1>", remote: false)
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
        coordinator.update(source: "<h1>Committed old page</h1>", remote: false)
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
                coordinator.update(source: "<h1>Held replacement \(index)</h1>", remote: false)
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
    private func eventually(_ predicate: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return predicate()
    }
}

@MainActor private final class PlainWebKitWarmupObserver: NSObject, WKNavigationDelegate {
    private(set) var finished = false
    private(set) var failure: String?
    nonisolated deinit {}
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        failure = "didFail: \(error.localizedDescription)"
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        failure = "didFailProvisional: \(error.localizedDescription)"
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        failure = "WebContent terminated during warm-up"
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
