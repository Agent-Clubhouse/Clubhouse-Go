import XCTest
import UIKit
import WebKit
@testable import ClubhouseGo

/// Test-only native readiness and timing. Never changes configuration, bridges, policy or the UI delegate.
/// While it waits for a load, the app's setup limit is off.
@MainActor final class CompanionHTMLNativeLoadProbe: NSObject, WKNavigationDelegate {
    let coordinator: CompanionHTMLSandbox.Coordinator
    private weak var view: WKWebView?
    private let clock = ContinuousClock()
    private let started = ContinuousClock.now
    private var events: [String] = []
    private var admittedURL: URL?
    private var committedURL: URL?
    private(set) var finishedURL: URL?
    private(set) var finishCount = 0
    private(set) var commitCount = 0
    /// When the first native commit reached the coordinator, which arms its response watchdog there.
    private(set) var committedAt: ContinuousClock.Instant?
    private(set) var actionCount = 0
    private(set) var sourceFrame: WKFrameInfo?
    private(set) var maximumReadinessGap = Duration.zero
    private(set) var readinessTicks = 0
    /// How long a page may take to load before the test gives up. Hosted runners have needed over 15 s (#1144); CI stops a
    /// test at 120 s, so a single stuck page still fails here, with this probe's diagnostics.
    private static let loadBudget = Duration.seconds(45)
    private var notedAdmission = false
    private var notedServing = false

    init(view: WKWebView, coordinator: CompanionHTMLSandbox.Coordinator) {
        self.view = view; self.coordinator = coordinator
        super.init()
        view.navigationDelegate = self
        note("observer installed; attached=\(view.window != nil)")
    }
    var diagnostics: String {
        // A readiness gap far above the 25 ms poll means the main actor stalled, not only the guest.
        (events + ["now=\(started.duration(to: clock.now)); served=\(coordinator.document.served); retired=\(coordinator.retired); attached=\(view?.window != nil); maximumReadinessGap=\(maximumReadinessGap); readinessTicks=\(readinessTicks)"]).joined(separator: "\n")
    }
    private func note(_ event: String) { events.append("\(started.duration(to: clock.now)): \(event)") }
    private func progress() {
        if !notedAdmission, coordinator.document.url != nil { notedAdmission = true; note("document admitted") }
        if !notedServing, coordinator.document.served { notedServing = true; note("document handler served") }
    }
    func record(_ label: String) {
        let attachment = XCTAttachment(string: diagnostics)
        let name = "Native HTML readiness: " + label
        attachment.name = name; attachment.lifetime = .keepAlways
        XCTContext.runActivity(named: name) { $0.add(attachment) }
    }
    func waitForFinish(file: StaticString = #filePath, line: UInt = #line) async throws {
        try await wait(finish: true, requireActive: true, file: file, line: line)
    }
    /// A deliberately runaway guest cannot finish; require its native commit before observing its budget.
    func waitForCommit(requireActive: Bool = true, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await wait(finish: false, requireActive: requireActive, file: file, line: line)
    }
    private func wait(finish: Bool, requireActive: Bool, file: StaticString, line: UInt) async throws {
        // These tests need a loaded page; how fast WebKit starts isn't what they check. So the app's 15 s setup limit is
        // off while they wait. `testNeverCommittingPageStopsAtBoundedSetupDeadline` covers that limit and never waits here.
        coordinator.setupWatchdog?.cancel()
        let deadline = clock.now.advanced(by: Self.loadBudget)
        var previous = clock.now
        defer { record(finish ? "finish" : "commit") }
        while true {
            let now = clock.now
            maximumReadinessGap = max(maximumReadinessGap, previous.duration(to: now)); previous = now
            readinessTicks += 1
            progress()
            let observed = finish ? finishCount > 0 : commitCount > 0
            if observed {
                guard !requireActive || !coordinator.retired else { break }
                let expected = try XCTUnwrap(admittedURL, "No admitted document at native commit\n\(diagnostics)", file: file, line: line)
                XCTAssertTrue(coordinator.document.served, "Native document handler never served\n\(diagnostics)", file: file, line: line)
                XCTAssertEqual(finish ? finishedURL : committedURL, expected, file: file, line: line)
                if requireActive { XCTAssertEqual(view?.url, expected, file: file, line: line) }
                return
            }
            if coordinator.retired || now >= deadline { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Initial native \(finish ? "finish" : "commit") unavailable; no security claim may use an uninitialized guest\n\(diagnostics)", file: file, line: line)
        throw URLError(.cannotLoadFromNetwork)
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        actionCount += 1; sourceFrame = action.sourceFrame
        coordinator.webView(webView, decidePolicyFor: action) { policy in
            self.note("action policy=\(policy.rawValue)"); decisionHandler(policy)
        }
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        coordinator.webView(webView, decidePolicyFor: response) { policy in
            self.note("response policy=\(policy.rawValue)"); decisionHandler(policy)
        }
    }
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        coordinator.webView(webView, didReceive: challenge, completionHandler: completionHandler)
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { progress(); note("provisional start") }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        commitCount += 1; admittedURL = coordinator.document.url; committedURL = webView.url
        progress(); note("native commit")
        if committedAt == nil { committedAt = ContinuousClock.now }
        coordinator.webView(webView, didCommit: navigation)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishCount += 1; finishedURL = webView.url; progress(); note("native finish")
        coordinator.webView(webView, didFinish: navigation)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        let error = error as NSError; note("provisional failure \(error.domain):\(error.code)")
        coordinator.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        note("WebContent terminated"); coordinator.webViewWebContentProcessDidTerminate(webView)
    }
}

/// Shared WebKit cold-launch warm-up and window-mounting support for hosted HTML sandbox suites (#975, #1144).
@MainActor enum CompanionHTMLWebKitTestSupport {
    private static var webKitLaunched = false

    /// The first page in a test process pays for launching WebKit's WebContent, Networking and GPU processes plus
    /// compiling the first content rule list (up to ~17 s on a loaded hosted runner). Warm those up once in a plain
    /// attached `WKWebView` outside `Coordinator`'s 15-second setup watchdog so tests measure sandbox/liveness budgets
    /// rather than cold simulator XPC launch (#975, #1144).
    ///
    /// Uses static HTML with `baseURL: nil`, `.nonPersistent()` storage, and attaches the compiled
    /// block-all-network rule list to the warm-up view so warm-up cannot issue any network request.
    static func warmUpIfNeeded(in testCase: XCTestCase) async throws {
        guard !webKitLaunched else { return }
        let ruleID = "companion-html-warmup-\(UUID().uuidString)"
        let ruleURL = URL(string: "\(CompanionHTMLPreviewPolicy.scheme)://warmup/document")!
        let compiledRules = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: ruleID,
            encodedContentRuleList: try CompanionHTMLPreviewPolicy.rules(documentURL: ruleURL)
        )
        defer { WKContentRuleListStore.default().removeContentRuleList(forIdentifier: ruleID) { _ in } }

        // Hosted runners can take >30 s for WebContent+GPU plus ~15 s for Networking on cold start,
        // or the initial WebContent process can become unresponsive / terminate before didFinish
        // (#1144, job 153062080895). Retry once on a fresh mounted WKWebView if attempt 1 terminates,
        // fails, or stalls past 30 s rather than failing on the first unresponsive process.
        var attemptNotes: [String] = []
        for attempt in 1...2 {
            let outcome = try await runWarmUpAttempt(compiledRules: compiledRules, in: testCase, timeout: .seconds(30))
            switch outcome {
            case .succeeded:
                webKitLaunched = true
                return
            case .failed(let reason):
                attemptNotes.append("attempt \(attempt): \(reason)")
                if attempt == 1 {
                    print("WEBKIT_WARMUP_RETRY attempt=1 reason=\(reason)")
                }
            }
        }
        let summary = attemptNotes.joined(separator: "; ")
        XCTFail("WebKit cold launch warm-up failed after retry (\(summary))")
        throw URLError(.cannotLoadFromNetwork)
    }

    /// Warms WebKit helper processes (`WebContent`, `Networking`, `GPU`) and keeps the mounted,
    /// network-blocked warm-up `WKWebView` alive in a non-key scene window until the returned cleanup
    /// closure is invoked. Keeping the warm-up view attached prevents iOS 26.5 WebKit from idle-exiting
    /// `GPUProcess` or `WebContent` before a subsequent `CompanionHTMLThumbnail.render` (4 s budget) runs,
    /// without touching `CompanionHTMLThumbnail`'s single-owner foreground/active gate (#1323).
    static func warmUpAndHold(in testCase: XCTestCase, timeout: Duration = .seconds(30)) async throws -> @MainActor () -> Void {
        let ruleID = "companion-html-warmup-hold-\(UUID().uuidString)"
        let ruleURL = URL(string: "\(CompanionHTMLPreviewPolicy.scheme)://warmup/document")!
        let compiledRules = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: ruleID,
            encodedContentRuleList: try CompanionHTMLPreviewPolicy.rules(documentURL: ruleURL)
        )
        var ownershipTransferred = false
        defer {
            if !ownershipTransferred {
                WKContentRuleListStore.default().removeContentRuleList(forIdentifier: ruleID) { _ in }
            }
        }
        var attemptNotes: [String] = []
        for attempt in 1...2 {
            switch try await startHeldWarmUpAttempt(compiledRules: compiledRules, in: testCase, timeout: timeout) {
            case .succeeded(let releaseView):
                webKitLaunched = true
                ownershipTransferred = true
                var cleanup: (@MainActor () -> Void)? = releaseView
                return {
                    guard let release = cleanup else { return }
                    cleanup = nil
                    release()
                    WKContentRuleListStore.default().removeContentRuleList(forIdentifier: ruleID) { _ in }
                }
            case .failed(let reason):
                attemptNotes.append("attempt \(attempt): \(reason)")
                if attempt == 1 {
                    print("WEBKIT_WARMUP_HOLD_RETRY attempt=1 reason=\(reason)")
                }
            }
        }
        let summary = attemptNotes.joined(separator: "; ")
        XCTFail("WebKit thumbnail warm-up failed after retry (\(summary))")
        throw URLError(.cannotLoadFromNetwork)
    }

    private enum WarmUpOutcome {
        case succeeded
        case failed(String)
    }

    private enum HeldWarmUpOutcome {
        case succeeded(@MainActor () -> Void)
        case failed(String)
    }

    private static func startHeldWarmUpAttempt(
        compiledRules: WKContentRuleList?,
        in testCase: XCTestCase,
        timeout: Duration
    ) async throws -> HeldWarmUpOutcome {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        if let compiledRules {
            configuration.userContentController.add(compiledRules)
        }
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 640), configuration: configuration)
        let unmount = try await mountNonKey(view, in: testCase)
        let observer = PlainWebKitWarmupObserver()
        view.navigationDelegate = observer
        let release: @MainActor () -> Void = {
            view.navigationDelegate = nil
            view.stopLoading()
            unmount()
            withExtendedLifetime(observer) {}
        }
        view.loadHTMLString("<!doctype html><p>WebKit thumbnail warm-up</p>", baseURL: nil)
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !observer.finished && observer.failure == nil && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if let failure = observer.failure {
            release()
            return .failed(failure)
        }
        guard observer.finished else {
            release()
            return .failed("timed out after \(timeout) without didFinish")
        }
        // Take one snapshot so WebKit's GPU compositor process is also warm before the chip's 4 s render.
        var snapshotFinished = false
        var snapshotFailure: String?
        let snapshotConfiguration = WKSnapshotConfiguration()
        snapshotConfiguration.rect = view.bounds.isEmpty ? CGRect(x: 0, y: 0, width: 390, height: 640) : view.bounds
        snapshotConfiguration.snapshotWidth = 195
        view.takeSnapshot(with: snapshotConfiguration) { image, error in
            if let error {
                snapshotFailure = "takeSnapshot failed: \(error.localizedDescription)"
            } else if image == nil {
                snapshotFailure = "takeSnapshot returned nil image"
            }
            snapshotFinished = true
        }
        while !snapshotFinished && observer.failure == nil && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if let failure = observer.failure ?? snapshotFailure {
            release()
            return .failed(failure)
        }
        guard snapshotFinished else {
            release()
            return .failed("timed out after \(timeout) without takeSnapshot")
        }
        return .succeeded(release)
    }

    /// Attaches a warm-up `WKWebView` to a visible non-key `UIWindow` behind normal test windows so
    /// iOS 26.5 WebKit keeps helper processes active without stealing key-window status or disturbing
    /// the caller's window teardown (#1323).
    private static func mountNonKey(_ view: WKWebView, in testCase: XCTestCase) async throws -> @MainActor () -> Void {
        await testCase.waitForCondition(timeout: 10, "window scene connected") {
            UIApplication.shared.connectedScenes.contains { $0 is UIWindowScene }
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 640)
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue - 1)
        let host = UIViewController()
        host.view.backgroundColor = .white
        host.view.frame = window.bounds
        view.frame = host.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.addSubview(view)
        window.rootViewController = host
        window.isHidden = false
        window.layoutIfNeeded()
        return {
            view.removeFromSuperview()
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    private static func runWarmUpAttempt(
        compiledRules: WKContentRuleList?,
        in testCase: XCTestCase,
        timeout: Duration
    ) async throws -> WarmUpOutcome {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        if let compiledRules {
            configuration.userContentController.add(compiledRules)
        }
        let view = WKWebView(frame: .zero, configuration: configuration)
        let unmount = try await mount(view, in: testCase)
        let observer = PlainWebKitWarmupObserver()
        view.navigationDelegate = observer
        defer { view.navigationDelegate = nil; view.stopLoading(); unmount(); withExtendedLifetime(observer) {} }
        view.loadHTMLString("<!doctype html><p>WebKit launch warm-up</p>", baseURL: nil)
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !observer.finished && observer.failure == nil && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if let failure = observer.failure {
            return .failed(failure)
        }
        guard observer.finished else {
            return .failed("timed out after \(timeout) without didFinish")
        }
        do {
            _ = try await view.evaluateJavaScript("true")
            return .succeeded
        } catch {
            return .failed("evaluateJavaScript failed: \(error.localizedDescription)")
        }
    }

    /// Attaches the test `WKWebView` to a key `UIWindow` matching the real preview sheet, so iOS 26.5 WebKit does
    /// not mark the unattached WebContent process freezable or idle-exit the GPU process mid-test.
    static func mount(_ view: WKWebView, in testCase: XCTestCase) async throws -> @MainActor () -> Void {
        await testCase.waitForCondition(timeout: 10, "window scene connected") {
            UIApplication.shared.connectedScenes.contains { $0 is UIWindowScene }
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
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
