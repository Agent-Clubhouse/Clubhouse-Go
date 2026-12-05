import XCTest
import WebKit
import SwiftUI
@testable import ClubhouseGo

@MainActor final class CompanionHTMLThumbnailTests: XCTestCase {
    func testScopeReplacementRejectsHeldOldReadAndRender() throws {
        var state = CompanionHTMLThumbnailState()
        state.activate("session-a:epoch-1")
        let old = try XCTUnwrap(state.begin("page.html:false"))
        state.activate("session-b:epoch-2")
        let replacement = try XCTUnwrap(state.begin("page.html:false"))
        XCTAssertFalse(state.finish(old, result: .init(status: .rendered, snapshot: Data([1]))))
        state.abandon(old)
        XCTAssertTrue(state.owns(replacement))
        XCTAssertTrue(state.finish(replacement, result: .init(status: .rendered, snapshot: Data([2]))))
        XCTAssertEqual(state.cached("page.html:false")?.snapshot, Data([2]))
        state.activate("session-b:epoch-3")
        XCTAssertNil(state.cached("page.html:false"))
    }
    func testCompletionInvalidationRestartsHeldOperationWithoutScrolling() throws {
        var state = CompanionHTMLThumbnailState()
        state.activate("session")
        let old = try XCTUnwrap(state.begin("file:page.html:false"))
        state.invalidate(["file:page.html:false"])
        let new = try XCTUnwrap(state.begin("file:page.html:false"))
        state.abandon(old)
        XCTAssertTrue(state.owns(new))
        XCTAssertFalse(state.finish(old, result: .init(status: .rendered)))
        XCTAssertTrue(state.finish(new, result: .init(status: .rendered, snapshot: Data([2]))))
        XCTAssertEqual(state.cached("file:page.html:false")?.snapshot, Data([2]))
    }
    func testCompletedOutputOnlyToolInvalidatesItsOwnFiles() {
        let tool = CompanionTool(id: "edit", name: "Edit", summary: "done", output: "Updated `report.html`", state: .completed)
        XCTAssertEqual(CompanionHTMLThumbnailState.completedPaths(in: [.tool(tool)])["edit"], ["report.html"])
    }
    func testForegroundAdmissionRetiresHeldThumbnail() async throws {
        let admitted = expectation(description: "Thumbnail admitted")
        var held: CheckedContinuation<Void, Never>?
        var thumbnail: CompanionHTMLSandbox.Coordinator?
        let task = Task {
            await CompanionHTMLThumbnail.render(path: "held.html", source: "<p>held</p>", dark: false, afterAdmission: { coordinator in
                thumbnail = coordinator
                admitted.fulfill()
                await withCheckedContinuation { held = $0 }
            })
        }
        await fulfillment(of: [admitted], timeout: 5)
        let foreground = CompanionHTMLSandbox.Coordinator(stopped: { XCTFail($0) })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: foreground)
        defer { foreground.retire(); held?.resume(); task.cancel() }
        foreground.update(source: "<p>Human preview</p>", remote: false)
        XCTAssertTrue(thumbnail?.retired == true)
        XCTAssertFalse(foreground.retired)
        XCTAssertNotNil(view)
    }
    func testClippedCardBehindComposerDoesNotRead() async {
        var reads = 0
        let reference = CompanionContentReference.file("page.html")
        let presenter = CompanionContentPresenter(richContentAvailable: true, open: { _ in }, loadHTMLThumbnail: { _, _ in reads += 1; return nil })
        let host = UIHostingController(rootView: VStack(spacing: 0) {
            ScrollView {
                VStack { Color.clear.frame(height: 400); CompanionContentChip(reference: reference, presenter: presenter) }
            }.frame(height: 200).clipped()
            Color.gray.frame(height: 400) // Composer/keyboard leaves only the scroll viewport above it.
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(reads, 0)
    }
    func testRenderedSnapshotIsReused() async throws {
        let source = "<style>body{background:white;color:black}</style><h1>Snapshot cache</h1>"
        let first = await CompanionHTMLThumbnail.render(path: "cache.html", source: source, dark: false)
        let bytes = try XCTUnwrap(first)
        let second = await CompanionHTMLThumbnail.render(path: "cache.html", source: source, dark: false)
        XCTAssertEqual(bytes, second)
        XCTAssertEqual(CompanionHTMLThumbnail.cache[CompanionHTMLThumbnail.key(path: "cache.html", source: source, dark: false)], bytes)
    }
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
        CompanionHTMLThumbnail.remember(Data([1]), for: "76")
        CompanionHTMLThumbnail.remember(Data([2]), for: "new")
        XCTAssertNotNil(CompanionHTMLThumbnail.cache["76"])
        XCTAssertNil(CompanionHTMLThumbnail.cache["77"])
        XCTAssertEqual(CompanionHTMLThumbnail.cache.count, 24)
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
