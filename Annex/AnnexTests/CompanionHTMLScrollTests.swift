import XCTest
import SwiftUI
import WebKit
@testable import ClubhouseGo

@MainActor final class CompanionHTMLScrollTests: XCTestCase {
    func testTallReportKeepsNativeOffsetAndDocumentAcrossLayoutChanges() async throws {
        try await check(pageDrivenReset: false)
    }
    func testPageCodeCanResetOffsetWithoutAnyNewDocumentLoad() async throws {
        try await check(pageDrivenReset: true)
    }
    private func check(pageDrivenReset: Bool) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let content = CompanionContent(kind: "text", name: "e-tall-report.html", text: pageDrivenReset ? CompanionHTMLSamplePages.resetControl : CompanionHTMLSamplePages.tallReport)
        window.rootViewController = UIHostingController(rootView: CompanionHTMLFileView(content: content, identity: nil))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func webView(in root: UIView) -> WKWebView? {
            if let web = root as? WKWebView { return web }
            return root.subviews.lazy.compactMap { webView(in: $0) }.first
        }
        var found: WKWebView?
        for _ in 0..<150 {
            found = webView(in: window)
            if found != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let web = try XCTUnwrap(found)
        let coordinator = try XCTUnwrap(web.navigationDelegate as? CompanionHTMLSandbox.Coordinator)
        let probe = CompanionHTMLNativeLoadProbe(view: web, coordinator: coordinator)
        defer { coordinator.retire(); withExtendedLifetime(probe) {} }
        for _ in 0..<150 {
            if coordinator.document.served && !web.isLoading && web.scrollView.contentSize.height > 6000 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThan(web.scrollView.contentSize.height, web.bounds.height * 6)
        XCTAssertFalse(coordinator.retired)
        let generation = coordinator.generation, url = coordinator.document.url
        let actions = probe.actionCount, commits = probe.commitCount, finishes = probe.finishCount
        let offset = web.bounds.height * 2.5
        web.scrollView.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
        if pageDrivenReset {
            XCTAssertGreaterThan(web.scrollView.contentOffset.y, web.bounds.height * 2)
            _ = try await web.evaluateJavaScript("startRebuilding(); true")
            try await Task.sleep(for: .milliseconds(1400))
            print("HTML_SCROLL page-driven offset=\(web.scrollView.contentOffset.y) actions=\(probe.actionCount) commits=\(probe.commitCount)")
            XCTAssertEqual(web.scrollView.contentOffset.y, 0, accuracy: 2)
            XCTAssertEqual(coordinator.generation, generation)
            XCTAssertEqual(coordinator.document.url, url)
            XCTAssertEqual(probe.actionCount, actions)
            XCTAssertEqual(probe.commitCount, commits)
            XCTAssertEqual(probe.finishCount, finishes)
            return
        }
        // Exercise viewport/safe-area changes like collapsing native chrome while scrolling.
        for height in [760.0, 844.0, 780.0, 844.0] {
            window.frame.size.height = height
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(600))
            print("HTML_SCROLL native offset=\(web.scrollView.contentOffset.y) viewport=\(web.bounds.height) actions=\(probe.actionCount) commits=\(probe.commitCount)")
            XCTAssertEqual(web.scrollView.contentOffset.y, offset, accuracy: 2)
            XCTAssertEqual(coordinator.generation, generation)
            XCTAssertEqual(coordinator.document.url, url)
            XCTAssertEqual(probe.actionCount, actions)
            XCTAssertEqual(probe.commitCount, commits)
            XCTAssertEqual(probe.finishCount, finishes)
            XCTAssertFalse(coordinator.retired)
        }
    }
}
