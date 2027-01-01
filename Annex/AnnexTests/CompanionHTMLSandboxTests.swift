import XCTest
import SwiftUI
import WebKit
@testable import ClubhouseGo

@MainActor final class CompanionHTMLSandboxTests: XCTestCase {
    private var coordinator: CompanionHTMLSandbox.Coordinator?
    private var webView: WKWebView?
    private var loadProbe: CompanionHTMLNativeLoadProbe?
    override func tearDown() { coordinator?.retire(); coordinator = nil; webView = nil; loadProbe = nil; super.tearDown() }
    private func start(_ source: String, stopped: @escaping @MainActor (String) -> Void = { _ in }) -> WKWebView {
        let view = makeGuest(stopped: stopped)
        coordinator?.update(source: source)
        return view
    }
    private func makeGuest(stopped: @escaping @MainActor (String) -> Void) -> WKWebView {
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: stopped)
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator)
        self.coordinator = coordinator; webView = view
        loadProbe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator)
        return view
    }
    func testNativeRuleCompilerAcceptsEveryEffectiveConfiguration() async throws {
        let identifier = "companion-native-rule-regression-" + UUID().uuidString
        defer { WKContentRuleListStore.default().removeContentRuleList(forIdentifier: identifier) { _ in } }
        let url = URL(string: "clubhouse-html-preview://native-rule-test/document")!
        let list = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier,
            encodedContentRuleList: CompanionHTMLPreviewPolicy.rules(documentURL: url))
        XCTAssertNotNil(list)
    }
    func testRealRuleCompileFailureRetiresWithoutLoadingAnyDocument() async throws {
        var reason: String?
        let stopped = expectation(description: "Native isolation configuration failure")
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { reason = $0; stopped.fulfill() }, compileRules: { identifier, _ in
            // Deliberately unsupported WebKit regex; exercise the real compiler failure path.
            try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier,
                encodedContentRuleList: #"[{"trigger":{"url-filter":"(data|blob):"},"action":{"type":"block"}}]"#)
        })
        self.coordinator = coordinator
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator); self.webView = view
        coordinator.update(source: "<script>throw new Error('must never load')</script>")
        await fulfillment(of: [stopped], timeout: 15)
        XCTAssertTrue(coordinator.retired && reason != nil)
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
        let probe = try XCTUnwrap(loadProbe)
        try await probe.waitForFinish()
        let body = try await view.evaluateJavaScript("document.body?.textContent") as? String
        XCTAssertEqual(body, "Retirement fixture")
        let original = view.url
        coordinator?.retire(); coordinator = nil // UIKit/test may still retain the actual view.
        XCTAssertEqual(view.configuration.userContentController.userScripts.count, 1)
        XCTAssertTrue(view.navigationDelegate === CompanionHTMLSandbox.RetiredDelegate.shared)
        XCTAssertTrue(view.uiDelegate === CompanionHTMLSandbox.RetiredDelegate.shared)
        let previousDenials = CompanionHTMLSandbox.RetiredDelegate.shared.deniedNavigations
        view.load(URLRequest(url: URL(string: "data:text/html,retired-document-must-not-open")!))
        let denied = await eventually { CompanionHTMLSandbox.RetiredDelegate.shared.deniedNavigations > previousDenials }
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
        let probe = try XCTUnwrap(loadProbe)
        try await probe.waitForFinish()
        let rendered = try await view.evaluateJavaScript("document.getElementById('result')?.textContent") as? String
        XCTAssertEqual(rendered, "Inline result: 42", "The real WebKit engine must execute inline data scripts")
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
        let previousActions = probe.actionCount
        view.load(URLRequest(url: URL(string: "data:text/html,native-origin-probe-must-not-open")!))
        // Collect source-frame origin from WebKit's native navigation metadata.
        try await waitUntilMet("WebKit asking about the navigation") { probe.actionCount > previousActions }
        let nativeOrigin = try XCTUnwrap(probe.sourceFrame?.securityOrigin)
        XCTAssertEqual(nativeOrigin.host, "")
        XCTAssertEqual(nativeOrigin.protocol, "")
        let frame = try XCTUnwrap(probe.sourceFrame)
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
    func testBusyLoopRetiresFromNativeWatchdogAndReleasesGuest() async throws {
        // The window below and the stop reason's "5 seconds" both rely on this constant.
        XCTAssertEqual(CompanionHTMLPreviewPolicy.watchdogSeconds, 5)
        let stopped = expectation(description: "Native watchdog retires the runaway view")
        let started = ContinuousClock.now
        let retiredAt = WatchdogRetireInstant()
        _ = start(CompanionHTMLTestFixtures.sources["busy-loop.html"]!) { reason in
            retiredAt.at = retiredAt.at ?? ContinuousClock.now
            XCTAssertTrue(reason.contains("5 seconds")); self.webView = nil; stopped.fulfill()
        }
        let probe = try XCTUnwrap(loadProbe)
        try await probe.waitForCommit(requireActive: false)
        await fulfillment(of: [stopped], timeout: 8)
        // The product's claim: the watchdog armed at native commit retires an unresponsive guest after 5 s.
        // Setup and WebKit process launch before the commit are not part of it, so they are only logged.
        let committedAt = try XCTUnwrap(probe.committedAt), retired = try XCTUnwrap(retiredAt.at)
        let retireSeconds = (retired - committedAt) / .seconds(1)
        print("HTML_WATCHDOG setupMS=\(Int((committedAt - started) / .milliseconds(1))) commitToRetireMS=\(Int(retireSeconds * 1_000))")
        XCTAssertGreaterThanOrEqual(retireSeconds, 4.9, "The watchdog must not retire a guest before its 5 s response window")
        XCTAssertLessThan(retireSeconds, 6.5, "The watchdog armed at commit must retire the busy guest promptly after 5 s")
        XCTAssertTrue(coordinator?.retired == true)
        XCTAssertNil(coordinator?.document.data)
        coordinator = nil; webView = nil
    }

    func testPublishedNonBudgetHostileFixturesCannotLeaveTheAdmittedDocument() async throws {
        let fixtures = ["escape-origin", "meta-refresh", "base-href", "nested-srcdoc", "data-navigation", "blob-navigation", "form-action", "dns-prefetch", "webrtc", "window-open-top"]
        try await CompanionHTMLWebKitTestSupport.warmUpIfNeeded(in: self)
        for name in fixtures {
            coordinator?.retire(); coordinator = nil; webView = nil
            let source = try XCTUnwrap(CompanionHTMLTestFixtures.sources[name + ".html"])
            let view = makeGuest { reason in XCTFail("\(name): \(reason)\n\(self.loadProbe?.diagnostics ?? "")") }
            // The product only shows a preview in a window. WebKit treats an unattached page as
            // background work, which the 5 s response deadline does not allow for (#1327).
            let unmount = try await CompanionHTMLWebKitTestSupport.mount(view, in: self)
            defer { coordinator?.retire(); unmount() }
            coordinator?.update(source: source)
            let probe = try XCTUnwrap(loadProbe)
            try await probe.waitForFinish()
            XCTAssertTrue(coordinator?.document.served == true, "\(name) never reached the WebKit document handler")
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertEqual(view.url, coordinator?.document.url, "\(name) navigated out of its admitted document")
            XCTAssertFalse(coordinator?.retired == true, "\(name) unexpectedly retired its preview")
            XCTAssertEqual(probe.finishCount, 1, "\(name) committed a subsequent document")
            // Native URL/delegate state is checked here. Page data-* markers are never a security assertion.
        }
    }
    func testFreshDataStoreAndNativeProcessLossRetainSourceReason() async throws {
        let first = start("<h1>First preview</h1>")
        try await XCTUnwrap(loadProbe).waitForFinish()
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
        try await XCTUnwrap(loadProbe).waitForFinish()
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
    func testLostProcessRetiresThePageBeforeAskingForRecovery() async throws {
        var ended: [String] = []
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { XCTFail("A lost process is not a stop: \($0)") }, terminated: { [weak self] in
            XCTAssertTrue(self?.coordinator?.retired == true, "Recovery may only start once the old page is gone")
            XCTAssertNil(self?.coordinator?.document.data)
            ended.append($0)
        })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator)
        self.coordinator = coordinator; webView = view
        loadProbe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator)
        coordinator.update(source: "<h1>Lost page</h1>")
        try await XCTUnwrap(loadProbe).waitForFinish()
        coordinator.webViewWebContentProcessDidTerminate(view)
        coordinator.webViewWebContentProcessDidTerminate(view)
        XCTAssertEqual(ended, ["Page stopped: WebKit ended this preview. Source remains available."])
        XCTAssertTrue(view.navigationDelegate === CompanionHTMLSandbox.RetiredDelegate.shared)
    }
    func testRecoveryIsBoundedAndNeverClearsARealStop() {
        let start = ContinuousClock.now
        func at(_ seconds: Int) -> ContinuousClock.Instant { start.advanced(by: .seconds(seconds)) }
        var life = CompanionHTMLPreviewLife()
        life.processEnded("ended", now: at(0))
        XCTAssertNil(life.reason); XCTAssertEqual(life.mount, 1)
        life.processEnded("ended", now: at(10))
        XCTAssertEqual(life.reason, "ended", "A page that soon dies again stays stopped"); XCTAssertEqual(life.mount, 1)
        for phase in [ScenePhase.inactive, .background, .inactive, .active] { life.change(to: phase) }
        XCTAssertEqual(life.reason, "ended", "Leaving the app must not clear a real stop")
        life.retry()
        XCTAssertNil(life.reason)

        var slow = CompanionHTMLPreviewLife()
        for index in 0...CompanionHTMLPreviewLife.maximumRecoveries { slow.processEnded("ended", now: at(index * 120)) }
        XCTAssertEqual(slow.reason, "ended", "A slow crash loop must end too")
        XCTAssertEqual(slow.mount, CompanionHTMLPreviewLife.maximumRecoveries)

        var opened = CompanionHTMLPreviewLife()
        opened.change(to: .active)
        XCTAssertEqual(opened, CompanionHTMLPreviewLife(), "Opening in an active app changes nothing")

        var resting = CompanionHTMLPreviewLife()
        resting.change(to: .inactive); resting.change(to: .active)
        XCTAssertEqual(resting.mount, 0, "A brief interruption keeps the same page")
        resting.change(to: .inactive); resting.processEnded("ended", now: at(0))
        XCTAssertEqual(resting.mount, 0); XCTAssertNil(resting.reason)
        resting.change(to: .active)
        XCTAssertEqual(resting.mount, 1, "A page lost while inactive comes back with the app")
        resting.change(to: .background); resting.processEnded("ended", now: at(1))
        XCTAssertTrue(resting.suspended); XCTAssertNil(resting.reason)
        resting.change(to: .inactive)
        XCTAssertTrue(resting.suspended, "Nothing runs until the app is active again")
        resting.change(to: .active)
        XCTAssertFalse(resting.suspended); XCTAssertEqual(resting.mount, 2)
    }

    func testNativeNavigationGuardRejectsAllSubsequentLoads() async throws {
        var stopped: String?
        let view = start("<h1>Initial file</h1>", stopped: { stopped = $0 })
        let coordinator = try XCTUnwrap(self.coordinator)
        let probe = try XCTUnwrap(loadProbe)
        try await probe.waitForFinish()
        let original = try XCTUnwrap(probe.finishedURL, "Stopped: \(stopped ?? "none")")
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
        let blocked = await eventually { coordinator.deniedNavigations > scriptDenials }
        XCTAssertTrue(blocked, "The direct load must receive its own native denial")
        XCTAssertEqual(view.url, original)
        XCTAssertEqual(probe.finishCount, 1)
        if !coordinator.retired { XCTAssertNotNil(view.uiDelegate) }
    }
}

/// When the sandbox's stop callback retired the guest.
@MainActor private final class WatchdogRetireInstant {
    var at: ContinuousClock.Instant?
}
