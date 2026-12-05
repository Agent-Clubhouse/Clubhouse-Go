import XCTest
import WebKit
@testable import ClubhouseGo

@MainActor final class CompanionHTMLSandboxTests: XCTestCase {
    private var coordinator: CompanionHTMLSandbox.Coordinator?
    private var webView: WKWebView?
    override func tearDown() { coordinator?.retire(); coordinator = nil; webView = nil; super.tearDown() }
    /// Test-target-only observer; forwards native policy to the unchanged production coordinator.
    @MainActor private final class NativeOriginProbe: NSObject, WKNavigationDelegate {
        let downstream: CompanionHTMLSandbox.Coordinator
        var origin: WKSecurityOrigin?
        var frame: WKFrameInfo?
        init(downstream: CompanionHTMLSandbox.Coordinator) { self.downstream = downstream }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            origin = action.sourceFrame.securityOrigin; frame = action.sourceFrame
            downstream.webView(webView, decidePolicyFor: action, decisionHandler: decisionHandler)
        }
    }
    /// Observes actual engine completion while forwarding all admission/lifecycle decisions unchanged.
    @MainActor private final class NativeNavigationProbe: NSObject, WKNavigationDelegate {
        let downstream: CompanionHTMLSandbox.Coordinator
        let initialFinish: XCTestExpectation
        var finishedURL: URL?
        var finishCount = 0
        var failures: [String] = []
        init(downstream: CompanionHTMLSandbox.Coordinator, initialFinish: XCTestExpectation) {
            self.downstream = downstream; self.initialFinish = initialFinish
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            downstream.webView(webView, decidePolicyFor: action, decisionHandler: decisionHandler)
        }
        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            downstream.webView(webView, decidePolicyFor: response, decisionHandler: decisionHandler)
        }
        func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            downstream.webView(webView, didReceive: challenge, completionHandler: completionHandler)
        }
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { downstream.webView(webView, didCommit: navigation) }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            downstream.webView(webView, didFinish: navigation)
            finishCount += 1
            if finishCount == 1 { finishedURL = webView.url; initialFinish.fulfill() }
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            let error = error as NSError
            failures.append("\(error.domain):\(error.code)")
            downstream.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            failures.append("WebContent terminated")
            downstream.webViewWebContentProcessDidTerminate(webView)
        }
    }
    private func start(_ source: String, remote: Bool = false, stopped: @escaping @MainActor (String) -> Void = { _ in }) -> WKWebView {
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: stopped)
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator)
        self.coordinator = coordinator; webView = view
        coordinator.update(source: source, remote: remote)
        return view
    }
    private func waitUntil(_ predicate: @escaping @MainActor () async -> Bool, timeout: TimeInterval = 4) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
    func testNativeRuleCompilerAcceptsEveryEffectiveConfiguration() async throws {
        for remote in [false, true] {
            let identifier = "companion-native-rule-regression-" + UUID().uuidString
            defer { WKContentRuleListStore.default().removeContentRuleList(forIdentifier: identifier) { _ in } }
            let url = URL(string: "clubhouse-html-preview://native-rule-test/document")!
            let list = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier,
                encodedContentRuleList: CompanionHTMLPreviewPolicy.rules(remote: remote, documentURL: url))
            XCTAssertNotNil(list)
        }
    }
    func testRealRuleCompileFailureRetiresWithoutLoadingAnyDocument() async throws {
        var reason: String?
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { reason = $0 }, compileRules: { identifier, _ in
            // Deliberately unsupported WebKit regex; exercise the real compiler failure path.
            try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier,
                encodedContentRuleList: #"[{"trigger":{"url-filter":"(data|blob):"},"action":{"type":"block"}}]"#)
        })
        self.coordinator = coordinator
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator); self.webView = view
        coordinator.update(source: "<script>throw new Error('must never load')</script>", remote: true)
        let unavailable = await waitUntil { coordinator.retired && reason != nil }
        XCTAssertTrue(unavailable)
        XCTAssertTrue(reason?.contains("isolation could not be configured") == true)
        XCTAssertTrue(reason?.contains("Source remains available") == true)
        XCTAssertFalse(coordinator.document.served)
        XCTAssertNil(coordinator.document.data)
        XCTAssertNil(coordinator.allowedInitial)
        XCTAssertNil(view.url)
        XCTAssertFalse(view.isLoading)
        XCTAssertTrue(view.navigationDelegate === CompanionHTMLSandbox.RetiredDelegate.shared)
    }
    func testRetiredViewKeepsHardeningAndIndependentNavigationDenial() async throws {
        let view = start("<p>Retirement fixture</p>")
        let ready = await waitUntil { (try? await view.evaluateJavaScript("document.body?.textContent")) as? String == "Retirement fixture" }
        XCTAssertTrue(ready)
        let original = view.url
        coordinator?.retire(); coordinator = nil // UIKit/test may still retain the actual view.
        XCTAssertEqual(view.configuration.userContentController.userScripts.count, 1)
        XCTAssertTrue(view.navigationDelegate === CompanionHTMLSandbox.RetiredDelegate.shared)
        XCTAssertTrue(view.uiDelegate === CompanionHTMLSandbox.RetiredDelegate.shared)
        let previousDenials = CompanionHTMLSandbox.RetiredDelegate.shared.deniedNavigations
        view.load(URLRequest(url: URL(string: "data:text/html,retired-document-must-not-open")!))
        let denied = await waitUntil { CompanionHTMLSandbox.RetiredDelegate.shared.deniedNavigations > previousDenials }
        XCTAssertTrue(denied)
        XCTAssertEqual(view.url, original)
    }
    func testActualConfigurationAndInlineScriptInOpaqueGuest() async throws {
        let view = start("<h1 id='result'>Waiting</h1><script>document.getElementById('result').textContent='Inline result: '+(20+22)</script>")
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
        XCTAssertTrue(view.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(view.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        XCTAssertFalse(view.configuration.preferences.isTextInteractionEnabled)
        XCTAssertFalse(view.configuration.preferences.isElementFullscreenEnabled)
        XCTAssertTrue(view.configuration.dataDetectorTypes.isEmpty)
        XCTAssertFalse(view.configuration.allowsAirPlayForMediaPlayback)
        XCTAssertFalse(view.configuration.allowsPictureInPictureMediaPlayback)
        XCTAssertEqual(view.configuration.userContentController.userScripts.count, 1)
        XCTAssertFalse(view.configuration.userContentController.userScripts[0].isForMainFrameOnly)
        let ready = await waitUntil { (try? await view.evaluateJavaScript("document.getElementById('result')?.textContent")) as? String == "Inline result: 42" }
        XCTAssertTrue(ready, "The real WebKit engine must execute inline data scripts")
        // Location.origin serializes the URL origin; the Window origin is the document security origin.
        // https://html.spec.whatwg.org/multipage/nav-history-apis.html#dom-location-origin
        let origin = try await view.evaluateJavaScript("globalThis.origin")
        XCTAssertEqual(origin as? String, "null")
        let rtc = try await view.evaluateJavaScript("typeof RTCPeerConnection")
        XCTAssertEqual(rtc as? String, "undefined")
        let rtcConfigurable = try await view.evaluateJavaScript("Object.getOwnPropertyDescriptor(globalThis,'RTCPeerConnection').configurable")
        XCTAssertEqual(rtcConfigurable as? Bool, false)
        let capture = try await view.evaluateJavaScript("typeof navigator.mediaDevices")
        XCTAssertEqual(capture as? String, "undefined")
        let storageDenied = try await view.evaluateJavaScript("(()=>{try{localStorage.setItem('probe','1');return false}catch{return true}})()")
        XCTAssertEqual(storageDenied as? Bool, true)
        // WebKit may silently ignore an opaque-origin cookie write instead of throwing.
        let visibleCookies = try await view.evaluateJavaScript("(()=>{try{document.cookie='probe=1';return document.cookie}catch{return ''}})()")
        XCTAssertEqual(visibleCookies as? String, "")
        let storedCookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            view.configuration.websiteDataStore.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
        XCTAssertFalse(storedCookies.contains { $0.name == "probe" })
        let bridge = try await view.evaluateJavaScript("typeof window.webkit?.messageHandlers?.clubhouse")
        XCTAssertEqual(bridge as? String, "undefined")
        let probe = NativeOriginProbe(downstream: try XCTUnwrap(coordinator))
        view.navigationDelegate = probe
        defer { view.navigationDelegate = coordinator }
        view.load(URLRequest(url: URL(string: "data:text/html,native-origin-probe-must-not-open")!))
        let observed = await waitUntil { probe.origin != nil }
        XCTAssertTrue(observed, "Collect source-frame origin from WebKit's native navigation metadata")
        let nativeOrigin = try XCTUnwrap(probe.origin)
        XCTAssertEqual(nativeOrigin.host, "")
        XCTAssertEqual(nativeOrigin.protocol, "")
        let frame = try XCTUnwrap(probe.frame)
        for delegate in [try XCTUnwrap(coordinator) as any WKUIDelegate, CompanionHTMLSandbox.RetiredDelegate.shared as any WKUIDelegate] {
            var media: WKPermissionDecision?
            delegate.webView?(view, requestMediaCapturePermissionFor: nativeOrigin, initiatedByFrame: frame, type: .cameraAndMicrophone) { media = $0 }
            XCTAssertEqual(media, .deny)
            var motion: WKPermissionDecision?
            delegate.webView?(view, requestDeviceOrientationAndMotionPermissionFor: nativeOrigin, initiatedByFrame: frame) { motion = $0 }
            XCTAssertEqual(motion, .deny)
            var alertCompleted = false
            delegate.webView?(view, runJavaScriptAlertPanelWithMessage: "Synthetic alert", initiatedByFrame: frame) { alertCompleted = true }
            XCTAssertTrue(alertCompleted)
            var confirm: Bool?
            delegate.webView?(view, runJavaScriptConfirmPanelWithMessage: "Synthetic confirm", initiatedByFrame: frame) { confirm = $0 }
            XCTAssertEqual(confirm, false)
            var promptCompleted = false
            delegate.webView?(view, runJavaScriptTextInputPanelWithPrompt: "Synthetic prompt", defaultText: "", initiatedByFrame: frame) { result in promptCompleted = true; XCTAssertNil(result) }
            XCTAssertTrue(promptCompleted)
        }
    }
    func testBusyLoopRetiresFromNativeWatchdogAndReleasesGuest() async {
        for remote in [false, true] {
            let stopped = expectation(description: "Native watchdog retires the runaway view, remote=\(remote)")
            let started = Date()
            _ = start(CompanionHTMLTestFixtures.sources["busy-loop.html"]!, remote: remote) { reason in
                XCTAssertTrue(reason.contains("5 seconds")); self.webView = nil; stopped.fulfill()
            }
            await fulfillment(of: [stopped], timeout: 8)
            XCTAssertLessThan(Date().timeIntervalSince(started), 8)
            XCTAssertTrue(coordinator?.retired == true)
            XCTAssertNil(coordinator?.document.data)
            coordinator = nil; webView = nil
        }
    }

    func testPublishedNonBudgetHostileFixturesCannotLeaveTheAdmittedDocument() async throws {
        let fixtures = ["escape-origin", "meta-refresh", "base-href", "nested-srcdoc", "data-navigation", "blob-navigation", "form-action", "dns-prefetch", "webrtc", "window-open-top"]
        for remote in [false, true] {
            for name in fixtures {
                coordinator?.retire(); coordinator = nil; webView = nil
                let source = try XCTUnwrap(CompanionHTMLTestFixtures.sources[name + ".html"])
                let view = start(source, remote: remote) { reason in XCTFail("\(name), remote=\(remote): \(reason)") }
                let served = await waitUntil { self.coordinator?.document.served == true }
                XCTAssertTrue(served, "\(name) never reached the WebKit document handler")
                try await Task.sleep(for: .milliseconds(600))
                XCTAssertEqual(view.url, coordinator?.document.url, "\(name) navigated out of its admitted document")
                XCTAssertFalse(coordinator?.retired == true, "\(name) unexpectedly retired its preview")
                // Native URL/delegate state is checked here. Page data-* markers are never a security assertion.
            }
        }
    }
    func testFreshDataStoreAndNativeProcessLossRetainSourceReason() async throws {
        let first = start("<h1>First preview</h1>")
        let firstStore = first.configuration.websiteDataStore
        // Native positive control: a synthetic cookie in the first ephemeral store must not enter a new store.
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.domain: "cookie.html-preview-test.invalid", .path: "/", .name: "native-probe", .value: "synthetic"]))
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            firstStore.httpCookieStore.setCookie(cookie) { continuation.resume() }
        }
        let firstCookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            firstStore.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(firstCookies.contains { $0.name == "native-probe" })
        coordinator?.retire()
        var reason: String?
        let second = start("<h1>Second preview</h1>", stopped: { reason = $0 })
        XCTAssertFalse(firstStore === second.configuration.websiteDataStore)
        let secondCookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            second.configuration.websiteDataStore.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
        XCTAssertFalse(secondCookies.contains { $0.name == "native-probe" })
        coordinator?.webViewWebContentProcessDidTerminate(second)
        XCTAssertTrue(coordinator?.retired == true)
        XCTAssertNil(coordinator?.document.data)
        XCTAssertTrue(reason?.contains("Source remains available") == true)
    }

    func testNativeNavigationGuardRejectsAllSubsequentLoads() async throws {
        var stopped: String?
        let view = start("<h1>Initial file</h1>", stopped: { stopped = $0 })
        let coordinator = try XCTUnwrap(self.coordinator)
        let finished = expectation(description: "Initial isolated document finished in WebKit")
        let probe = NativeNavigationProbe(downstream: coordinator, initialFinish: finished)
        view.navigationDelegate = probe
        defer { withExtendedLifetime(probe) {} } // WKWebView keeps its delegate weakly.
        // allowedInitial is consumed before commit, and view.url may be provisional.
        // Do not replace that in-flight load with the very navigation this test rejects.
        await fulfillment(of: [finished], timeout: 15)
        let original = try XCTUnwrap(probe.finishedURL, "Native failures: \(probe.failures); stopped: \(stopped ?? "none")")
        XCTAssertEqual(original, coordinator.document.url)
        XCTAssertEqual(view.url, original)
        XCTAssertNil(coordinator.allowedInitial)
        XCTAssertFalse(coordinator.retired)
        _ = try? await view.evaluateJavaScript("location.href='data:text/html,escaped'")
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(view.url, original)
        XCTAssertEqual(probe.finishCount, 1)
        let scriptDenials = coordinator.deniedNavigations
        view.load(URLRequest(url: URL(string: "https://navigation.html-preview-test.invalid/never-opened")!))
        let blocked = await waitUntil { coordinator.deniedNavigations > scriptDenials }
        XCTAssertTrue(blocked, "The direct load must receive its own native denial")
        XCTAssertEqual(view.url, original)
        XCTAssertEqual(probe.finishCount, 1)
        if !coordinator.retired { XCTAssertNotNil(view.uiDelegate) }
    }
}
