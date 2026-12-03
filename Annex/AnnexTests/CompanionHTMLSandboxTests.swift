import XCTest
import WebKit
@testable import ClubhouseGo

@MainActor final class CompanionHTMLSandboxTests: XCTestCase {
    private var coordinator: CompanionHTMLSandbox.Coordinator?
    private var webView: WKWebView?
    override func tearDown() { coordinator?.retire(); coordinator = nil; webView = nil; super.tearDown() }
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
    func testActualConfigurationAndInlineScriptInOpaqueGuest() async throws {
        let view = start("<h1 id='result'>Waiting</h1><script>document.getElementById('result').textContent='Inline result: '+(20+22)</script>")
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
        XCTAssertTrue(view.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(view.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        XCTAssertEqual(view.configuration.userContentController.userScripts.count, 1)
        XCTAssertFalse(view.configuration.userContentController.userScripts[0].isForMainFrameOnly)
        let ready = await waitUntil { (try? await view.evaluateJavaScript("document.getElementById('result')?.textContent")) as? String == "Inline result: 42" }
        XCTAssertTrue(ready, "The real WebKit engine must execute inline data scripts")
        XCTAssertEqual(try await view.evaluateJavaScript("location.origin") as? String, "null")
        XCTAssertEqual(try await view.evaluateJavaScript("typeof RTCPeerConnection") as? String, "undefined")
        XCTAssertEqual(try await view.evaluateJavaScript("Object.getOwnPropertyDescriptor(globalThis,'RTCPeerConnection').configurable") as? Bool, false)
        XCTAssertEqual(try await view.evaluateJavaScript("typeof navigator.mediaDevices") as? String, "undefined")
        XCTAssertEqual(try await view.evaluateJavaScript("(()=>{try{localStorage.setItem('probe','1');return false}catch{return true}})()") as? Bool, true)
        XCTAssertEqual(try await view.evaluateJavaScript("(()=>{try{document.cookie='probe=1';return false}catch{return true}})()") as? Bool, true)
        XCTAssertEqual(try await view.evaluateJavaScript("typeof window.webkit?.messageHandlers?.clubhouse") as? String, "undefined")
    }
    func testBusyLoopRetiresFromNativeWatchdogAndReleasesGuest() async {
        let stopped = expectation(description: "Native watchdog retires the runaway view")
        let started = Date()
        _ = start("<script>while(true){}</script>") { reason in
            XCTAssertTrue(reason.contains("5 seconds")); self.webView = nil; stopped.fulfill()
        }
        // This expectation is delivered by native code, outside the blocked WebContent loop.
        await fulfillment(of: [stopped], timeout: 8)
        XCTAssertLessThan(Date().timeIntervalSince(started), 8)
        XCTAssertTrue(coordinator?.retired == true)
        XCTAssertNil(coordinator?.document.data)
    }
    func testNativeNavigationGuardRejectsAllSubsequentLoads() async throws {
        let view = start("<h1>Initial file</h1>")
        let ready = await waitUntil { self.coordinator?.allowedInitial == nil && view.url != nil }
        XCTAssertTrue(ready)
        let original = view.url
        _ = try? await view.evaluateJavaScript("location.href='data:text/html,escaped'")
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(view.url, original)
        view.load(URLRequest(url: URL(string: "https://navigation.html-preview-test.invalid/never-opened")!))
        let blocked = await waitUntil { (self.coordinator?.deniedNavigations ?? 0) > 0 }
        XCTAssertTrue(blocked)
        if coordinator?.retired != true { XCTAssertNotNil(view.uiDelegate) }
    }
}
