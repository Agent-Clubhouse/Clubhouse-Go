import XCTest
import SwiftUI
import WebKit
@testable import ClubhouseGo

/// Local opt-in diagnosis. Inputs are served from a private loopback proof directory;
/// page text and screenshots are never attached or printed by this test.
@MainActor final class CompanionHTMLPrivateDiagnosisTests: XCTestCase {
    func testLocalReportsWithoutPublishingTheirContents() async throws {
        guard let base = ProcessInfo.processInfo.environment["GO_HTML_PRIVATE_BASE_URL"],
              let url = URL(string: base), url.host == "127.0.0.1" else {
            throw XCTSkip("Requires the local private HTML diagnosis server")
        }
        for name in ["a-original", "a-no-backdrop", "b-original", "b-no-backdrop"] {
            let (data, _) = try await URLSession.shared.data(from: url.appending(path: "native/" + name + ".html"))
            let source = try XCTUnwrap(String(data: data, encoding: .utf8))
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            window.rootViewController = UIHostingController(rootView: CompanionHTMLFileView(content: .init(kind: "text", name: name + ".html", text: source), identity: nil))
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            func find(_ root: UIView) -> WKWebView? {
                if let web = root as? WKWebView { return web }
                return root.subviews.lazy.compactMap { find($0) }.first
            }
            var web: WKWebView?
            for _ in 0..<150 {
                web = find(window)
                if web != nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let view = try XCTUnwrap(web)
            let coordinator = try XCTUnwrap(view.navigationDelegate as? CompanionHTMLSandbox.Coordinator)
            let probe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator)
            defer { coordinator.retire(); withExtendedLifetime(probe) {} }
            for _ in 0..<150 {
                if coordinator.retired || (coordinator.document.served && !view.isLoading && view.scrollView.contentSize.height > 1000) { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let originalGeneration = coordinator.generation
            print("PRIVATE_HTML start case=\(name) height=\(view.scrollView.contentSize.height) viewport=\(view.bounds.height) ready=\(coordinator.document.served && !view.isLoading) retired=\(coordinator.retired)")
            for step in 0..<36 {
                guard !coordinator.retired else { break }
                let maximum = max(0, view.scrollView.contentSize.height - view.bounds.height)
                let distance = CGFloat(step < 24 ? step : 35 - step) * view.bounds.height * 0.6
                let requested = min(maximum, distance)
                view.scrollView.setContentOffset(CGPoint(x: 0, y: requested), animated: true)
                try await Task.sleep(for: .milliseconds(650))
                let sameView = find(window) === view
                print("PRIVATE_HTML step case=\(name) step=\(step) requested=\(requested) offset=\(view.scrollView.contentOffset.y) height=\(view.scrollView.contentSize.height) actions=\(probe.actionCount) commits=\(probe.commitCount) finishes=\(probe.finishCount) terminations=\(probe.terminationCount) sameView=\(sameView) sameGeneration=\(coordinator.generation == originalGeneration)")
                if !sameView { break }
            }
            print("PRIVATE_HTML end case=\(name) actions=\(probe.actionCount) commits=\(probe.commitCount) finishes=\(probe.finishCount) terminations=\(probe.terminationCount) offset=\(view.scrollView.contentOffset.y) retired=\(coordinator.retired)")
        }
    }
}
