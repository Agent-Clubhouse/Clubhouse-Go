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
            let service = PrivateHTMLDiagnosisService(source: source)
            let store = CompanionStore(service: service)
            store.start()
            for _ in 0..<100 {
                if store.richContentAvailable(for: CompanionPreviewService.target) { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            window.rootViewController = UIHostingController(rootView: CompanionContentView(reference: .file(name + ".html"), store: store,
                target: CompanionPreviewService.target, archiveRoots: .init(anyPath: true), loaded: { _ in }, close: {}))
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; store.shutdown() }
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
            if ProcessInfo.processInfo.environment["GO_HTML_LAYOUT_SAMPLING"] == "1" {
                let script = "JSON.stringify({ready:document.readyState,innerWidth,innerHeight,dpr:devicePixelRatio,clientWidth:document.documentElement.clientWidth,domHeight:document.documentElement.scrollHeight,fonts:document.fonts.status,grid:Array.from(document.querySelectorAll('*')).filter(e=>getComputedStyle(e).display==='grid').slice(0,3).map(e=>({width:e.clientWidth,height:e.clientHeight,columns:getComputedStyle(e).gridTemplateColumns}))})"
                for sample in 0..<4 {
                    print("DOM_LAYOUT before t=\(Date().timeIntervalSince1970) case=\(name) sample=\(sample) bounds=\(view.bounds.width),\(view.bounds.height) nativeContent=\(view.scrollView.contentSize.width),\(view.scrollView.contentSize.height) zoom=\(view.scrollView.zoomScale) commits=\(probe.commitCount) finishes=\(probe.finishCount)")
                    if let result = try? await view.evaluateJavaScript(script) as? String {
                        print("DOM_LAYOUT result t=\(Date().timeIntervalSince1970) case=\(name) sample=\(sample) nativeHeight=\(view.scrollView.contentSize.height) json=\(result)")
                    }
                    try await Task.sleep(for: .milliseconds(150))
                }
            }
            let originalGeneration = coordinator.generation
            print("PRIVATE_HTML start t=\(Date().timeIntervalSince1970) case=\(name) height=\(view.scrollView.contentSize.height) viewport=\(view.bounds.height) ready=\(coordinator.document.served && !view.isLoading) retired=\(coordinator.retired)")
            for step in 0..<36 {
                guard !coordinator.retired else { break }
                let maximum = max(0, view.scrollView.contentSize.height - view.bounds.height)
                let distance = CGFloat(step < 24 ? step : 35 - step) * view.bounds.height * 0.6
                let requested = min(maximum, distance)
                view.scrollView.setContentOffset(CGPoint(x: 0, y: requested), animated: true)
                try await Task.sleep(for: .milliseconds(650))
                let sameView = find(window) === view
                print("PRIVATE_HTML step t=\(Date().timeIntervalSince1970) case=\(name) step=\(step) requested=\(requested) offset=\(view.scrollView.contentOffset.y) height=\(view.scrollView.contentSize.height) actions=\(probe.actionCount) commits=\(probe.commitCount) finishes=\(probe.finishCount) terminations=\(probe.terminationCount) sameView=\(sameView) sameGeneration=\(coordinator.generation == originalGeneration)")
                if !sameView { break }
            }
            print("PRIVATE_HTML end t=\(Date().timeIntervalSince1970) case=\(name) actions=\(probe.actionCount) commits=\(probe.commitCount) finishes=\(probe.finishCount) terminations=\(probe.terminationCount) offset=\(view.scrollView.contentOffset.y) retired=\(coordinator.retired) contentReads=\(service.contentReads) terminationY=\(probe.lastTerminationOffset?.y ?? -1)")
        }
    }
}

@MainActor private final class PrivateHTMLDiagnosisService: CompanionService {
    private let preview = CompanionPreviewService()
    private let source: String
    private(set) var contentReads = 0
    init(source: String) { self.source = source }
    func events() -> AsyncStream<CompanionEvent> { preview.events() }
    func history(for target: CompanionTarget) async throws -> CompanionHistory { try await preview.history(for: target) }
    func content(_ reference: CompanionContentReference, target: CompanionTarget) async throws -> CompanionContent {
        contentReads += 1
        return .init(kind: "text", name: reference.label, mimeType: "text/html", size: source.utf8.count, text: source)
    }
    func resolveLink(_ href: String, target: CompanionTarget) async throws -> CompanionLinkTarget {
        .file(path: href, name: href, kind: "text", size: source.utf8.count)
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt {
        throw CompanionServiceError.unavailable("Read-only local diagnosis")
    }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {
        throw CompanionServiceError.unavailable("Read-only local diagnosis")
    }
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt {
        throw CompanionServiceError.unavailable("Read-only local diagnosis")
    }
    func reconnect(hostID: String) async {}
}
