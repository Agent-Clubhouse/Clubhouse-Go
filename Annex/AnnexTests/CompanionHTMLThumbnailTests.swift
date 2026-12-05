import XCTest
import WebKit
@testable import ClubhouseGo

@MainActor final class CompanionHTMLThumbnailTests: XCTestCase {
    func testSourceCapAndTimeoutFallBack() async {
        let oversized = String(repeating: "x", count: CompanionHTMLThumbnail.maximumSourceBytes + 1)
        let over = await CompanionHTMLThumbnail.render(path: "large.html", source: oversized, dark: false)
        XCTAssertNil(over)
        let timedOut = await CompanionHTMLThumbnail.render(path: "timeout.html", source: "<p>Hello</p>", dark: false, timeout: 0)
        XCTAssertNil(timedOut)
    }
    func testCacheSeparatesContentAndAppearanceAndStaysBounded() {
        let first = CompanionHTMLThumbnail.key(path: "page.html", source: "one", dark: false)
        XCTAssertEqual(first, CompanionHTMLThumbnail.key(path: "page.html", source: "one", dark: false))
        XCTAssertNotEqual(first, CompanionHTMLThumbnail.key(path: "page.html", source: "two", dark: false))
        XCTAssertNotEqual(first, CompanionHTMLThumbnail.key(path: "page.html", source: "one", dark: true))
        for index in 0..<100 { CompanionHTMLThumbnail.remember(Data([1]), for: String(index)) }
        XCTAssertLessThanOrEqual(CompanionHTMLThumbnail.cache.count, 24)
        XCTAssertEqual(CompanionHTMLThumbnail.cache["99"], Data([1]))
    }
    func testRenderBlocksNetworkAndInlineScripts() async throws {
        let trap = try CompanionHTMLNetworkTrap()
        try await trap.start()
        defer { trap.close() }
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { _ in })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator, scripts: false)
        defer { coordinator.retire() }
        let probe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator)
        coordinator.update(source: "<p id='result'>unchanged</p><script>document.getElementById('result').textContent='script ran';fetch('\(trap.http)/script')</script><img src='\(trap.http)/image'><style>@import url('\(trap.http)/style');</style>", remote: false)
        try await probe.waitForFinish()
        let text = try await view.evaluateJavaScript("document.getElementById('result').textContent") as? String
        XCTAssertEqual(text, "unchanged")
        let requests = trap.snapshot
        XCTAssertEqual(requests.tcpConnections, 0)
        XCTAssertTrue(requests.paths.isEmpty)
    }
    func testThumbnailWebViewDisablesPageScripts() {
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { _ in })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator, scripts: false)
        defer { coordinator.retire() }
        XCTAssertFalse(view.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(view.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
    }
}
