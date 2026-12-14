import XCTest
import WebKit
@testable import ClubhouseGo

/// Test-only native readiness and timing. Never changes configuration, bridges, policy or the UI delegate.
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
    private var notedAdmission = false
    private var notedServing = false

    init(view: WKWebView, coordinator: CompanionHTMLSandbox.Coordinator) {
        self.view = view; self.coordinator = coordinator
        super.init()
        view.navigationDelegate = self
        note("observer installed; attached=\(view.window != nil)")
    }
    var diagnostics: String {
        (events + ["now=\(started.duration(to: clock.now)); served=\(coordinator.document.served); retired=\(coordinator.retired)"]).joined(separator: "\n")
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
    func waitForFinish(timeout: Duration = .seconds(15), file: StaticString = #filePath, line: UInt = #line) async throws {
        try await wait(finish: true, requireActive: true, timeout: timeout, file: file, line: line)
    }
    /// A deliberately runaway guest cannot finish; require its native commit before observing its budget.
    func waitForCommit(requireActive: Bool = true, timeout: Duration = .seconds(15), file: StaticString = #filePath, line: UInt = #line) async throws {
        try await wait(finish: false, requireActive: requireActive, timeout: timeout, file: file, line: line)
    }
    private func wait(finish: Bool, requireActive: Bool, timeout: Duration, file: StaticString, line: UInt) async throws {
        let deadline = clock.now.advanced(by: timeout)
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
