import SwiftUI
import WebKit
import XCTest
@testable import ClubhouseGo

/// Chat cards for pages whose look lives in a file beside them: a real folder, a real symlink and a real `WKWebView`.
extension CompanionHTMLThumbnailTests {
    static let darkShell = """
    <!doctype html><html lang="en"><head><meta name="theme-color" content="#04070d"><meta name="color-scheme" content="dark">
    <title>Agents Wrapped 2026</title><link rel="stylesheet" href="show.css"></head>
    <body><span>Agents / 2026</span><button>Chapters</button><div>15.95B</div><button>01 Begin</button><script src="app.js"></script></body></html>
    """

    /// Answers like the desktop does, from a folder on disk, with symlinks resolved.
    @MainActor private final class Folder {
        let root: URL
        private(set) var read: [String] = []
        private(set) var resolved: [String] = []
        var failure: (any Error)?
        init(_ files: [String: String]) throws {
            let parent = FileManager.default.temporaryDirectory.appendingPathComponent("go-html-card-" + UUID().uuidString)
            root = parent.appendingPathComponent("site")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for (name, text) in files.merging(["index.html": ""], uniquingKeysWith: { old, _ in old }) { try write(name, text) }
        }
        func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: root.path + "/" + name)) }
        func remove() { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        private func link(_ path: String) -> CompanionLinkTarget {
            resolved.append((path as NSString).lastPathComponent)
            guard let real = realpath(path, nil) else { return .missing }
            defer { free(real) }
            let file = String(cString: real)
            return .file(path: file, name: (file as NSString).lastPathComponent, kind: "text", size: try? Data(contentsOf: URL(fileURLWithPath: file)).count)
        }
        var source: CompanionHTMLSiblingSource {
            .init(document: root.path + "/index.html", windows: false, resolve: { [self] in
                if let failure { throw failure }
                return link($0)
            }, read: { [self] path, admit in
                let target = link(path)
                try admit(target)
                guard case .file(let real, let name, _, _) = target else { throw CompanionHTMLSiblingError.refused }
                read.append(name)
                return .init(kind: "text", name: name, text: try String(contentsOfFile: real, encoding: .utf8))
            })
        }
    }

    /// Records each request a card's page makes and whether the app answered it.
    @MainActor private final class Requests: NSObject, WKURLSchemeHandler {
        let document: CompanionHTMLSandbox.Document
        private(set) var asked: [String] = []
        init(_ document: CompanionHTMLSandbox.Document) { self.document = document }
        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            asked.append(task.request.url?.lastPathComponent ?? "")
            document.webView(webView, start: task)
        }
        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) { document.webView(webView, stop: task) }
    }

    private func pixel(_ data: Data?, x: CGFloat = 0.5, y: CGFloat = 0.5) throws -> [Int] {
        let image = try XCTUnwrap(data.flatMap(UIImage.init(data:))?.cgImage)
        let point = CGRect(x: Int(CGFloat(image.width - 1) * x), y: Int(CGFloat(image.height - 1) * y), width: 1, height: 1)
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(try XCTUnwrap(image.cropping(to: point)), in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return (0..<4).map { Int(bytes[$0]) }
    }
    private func assertColor(_ actual: [Int], _ wanted: [Int], _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(zip(actual, wanted).allSatisfy { abs($0 - $1) <= 12 }, "\(actual) is not \(wanted). \(message)", file: file, line: line)
    }
    private func card(_ source: String, siblings: CompanionHTMLSiblingSource?, dark: Bool = false, state: Binding<CompanionHTMLThumbnailState>,
                      render: @escaping @MainActor (String, String, Bool, CompanionHTMLStylesheets) async -> Data? = {
                          await CompanionHTMLThumbnail.render(path: $0, source: $1, dark: $2, stylesheets: $3, timeout: 15)
                      }) async -> Data? {
        await CompanionHTMLThumbnailRequestPipeline.load(reference: .file("site/index.html"), dark: dark, scope: "card", state: state, isCurrent: { true },
            read: { .init(kind: "text", name: "index.html", mimeType: "text/html", text: source) }, siblings: siblings, render: render)
    }
    private func freshState() -> Binding<CompanionHTMLThumbnailState> {
        var state = CompanionHTMLThumbnailState(); state.activate("card")
        return Binding(get: { state }, set: { state = $0 })
    }

    func testCardLoadsOnlyTheContainedStylesheetAndRunsNothing() async throws {
        try await CompanionHTMLWebKitTestSupport.warmUpIfNeeded(in: self)
        let trap = try CompanionHTMLNetworkTrap()
        try await trap.start()
        defer { trap.close() }
        let bad = "html,body{background:red!important}"
        let folder = try Folder([
            "show.css": "@import 'extra.css'; @import '\(trap.http)/import.css'; html,body{margin:0;background:rgb(0,160,60)} i{background:url(shot.png),url(\(trap.http)/css-image)}",
            "extra.css": bad, "app.js": "document.documentElement.style.cssText='background:red!important'", "app.css.js": bad, "../escape.css": bad
        ])
        defer { folder.remove() }
        try FileManager.default.createSymbolicLink(atPath: folder.root.path + "/linked.css", withDestinationPath: "../escape.css")
        let source = """
        <meta http-equiv="Content-Security-Policy" content="script-src *"><link rel="stylesheet" href="show.css"><link rel="stylesheet" href="linked.css">
        <link rel="stylesheet" href="../escape.css"><link rel="stylesheet" href="app.css.js"><link rel="stylesheet" href="\(trap.http)/remote.css"><link rel="stylesheet" href="https://cards.html-preview-test.invalid/a.css">
        <script>document.documentElement.style.cssText='background:red!important';fetch('\(trap.http)/fetch')</script><script src="app.js"></script><script type="module" src="app.js"></script>
        <body onload="document.documentElement.style.cssText='background:red!important'"><i>Card</i><img src="shot.png" onerror="document.documentElement.style.cssText='background:red!important'"><img src="\(trap.http)/image">
        <iframe src="index.html"></iframe><iframe srcdoc="<script src='\(trap.http)/frame'></script>"></iframe><object data="app.js"></object><video src="clip.mp4" autoplay></video>
        """
        let metadata = CompanionHTMLThumbnailMetadata(source)
        XCTAssertEqual(metadata.localStylesheets, ["show.css", "linked.css"])
        let sheets = await CompanionHTMLStylesheets.load(metadata.localStylesheets, from: folder.source)
        XCTAssertEqual(Array(sheets.assets.keys), ["show.css"], "A symlink out of the page's real folder is refused")
        XCTAssertEqual(folder.read, ["show.css"])

        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { XCTFail("Stopped: \($0)") }, stylesheets: sheets)
        let requests = Requests(coordinator.document)
        // `scripts: true` must not turn scripts on for a card.
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator, scripts: true, documentHandler: requests)
        defer { coordinator.retire() }
        XCTAssertFalse(view.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
        let close = try await CompanionHTMLWebKitTestSupport.mount(view, in: self)
        defer { close() }
        let probe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator)
        coordinator.update(source: source)
        try await probe.waitForFinish()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(coordinator.document.csp, CompanionHTMLPreviewPolicy.thumbnailCSP(stylesheets: coordinator.document.origin))
        XCTAssertNil(coordinator.document.siblings)
        XCTAssertFalse(coordinator.retired)
        // WebKit may ask for anything a stylesheet link names, but only the checked file has an answer. The red in every
        // other file would show in the pixels below. Scripts, pictures, frames and media are never even asked for.
        XCTAssertTrue(Set(requests.asked).isSubset(of: ["document", "show.css", "extra.css", "linked.css", "app.css.js"]), "\(requests.asked)")
        XCTAssertTrue(requests.asked.contains("show.css"))
        XCTAssertEqual(trap.snapshot.tcpConnections, 0)
        XCTAssertEqual(trap.snapshot.datagrams, 0)
        XCTAssertEqual(folder.read, ["show.css"], "The page itself can't make the desktop read anything")

        let image = await CompanionHTMLThumbnail.render(path: "contained-" + UUID().uuidString, source: source, dark: false, stylesheets: sheets, timeout: 15)
        XCTAssertNil(image, "An open preview still keeps cards from rendering")
        coordinator.retire()
        let snapshot = await CompanionHTMLThumbnail.render(path: "contained-" + UUID().uuidString, source: source, dark: false, stylesheets: sheets, timeout: 15)
        for y in [0.02, 0.6, 0.98] { assertColor(try pixel(snapshot, x: 0.98, y: y), [0, 160, 60], "y \(y)") }
        XCTAssertEqual(trap.snapshot.tcpConnections, 0)
    }

    func testExternallyStyledPageRendersWithItsStylesheetAndEditsRefreshIt() async throws {
        let release = try await CompanionHTMLWebKitTestSupport.warmUpAndHold(in: self)
        defer { release() }
        let folder = try Folder(["show.css": "body{margin:0;background:rgb(10,20,90);color:white}"])
        defer { folder.remove() }
        for dark in [false, true] {
            assertColor(try pixel(await card(Self.darkShell, siblings: folder.source, dark: dark, state: freshState()), y: 0.9), [10, 20, 90])
        }
        let before = await CompanionHTMLStylesheets.load(["show.css"], from: folder.source)
        try folder.write("show.css", "body{margin:0;background:rgb(90,20,10)}")
        let after = await CompanionHTMLStylesheets.load(["show.css"], from: folder.source)
        XCTAssertNotEqual(CompanionHTMLThumbnail.key(path: "p", source: "s", dark: true, stylesheets: before),
                          CompanionHTMLThumbnail.key(path: "p", source: "s", dark: true, stylesheets: after))
        assertColor(try pixel(await card(Self.darkShell, siblings: folder.source, state: freshState()), y: 0.9), [90, 20, 10])
    }

    func testPageWithoutItsStylesGetsATitledCardInsteadOfRawText() async throws {
        let folder = try Folder([:]) // No show.css.
        defer { folder.remove() }
        let never: @MainActor (String, String, Bool, CompanionHTMLStylesheets) async -> Data? = { _, _, _, _ in
            XCTFail("Raw unstyled HTML must never render"); return nil
        }
        for dark in [false, true] {
            for siblings in [nil, folder.source] {
                let state = freshState()
                let bytes = await card(Self.darkShell, siblings: siblings, dark: dark, state: state, render: never)
                let image = try XCTUnwrap(bytes.flatMap(UIImage.init(data:)))
                XCTAssertEqual(image.size.width / image.size.height, 390.0 / 640.0, accuracy: 0.01)
                for (x, y) in [(0, 0), (1, 0), (0, 1), (1, 1), (0.01, 0.5)] as [(CGFloat, CGFloat)] { assertColor(try pixel(bytes, x: x, y: y), [4, 7, 13, 255]) }
                XCTAssertEqual(state.wrappedValue.ready.count, 1)
            }
            // No declared colors: the chat card's own fill shows through.
            let plain = await card("<div id=root></div><script src=app.js></script>", siblings: nil, dark: dark, state: freshState(), render: never)
            XCTAssertEqual(try pixel(plain, x: 1, y: 0)[3], 0)
        }
    }

    func testAnUnreachableStylesheetIsAskedForAgainNextTime() async throws {
        let release = try await CompanionHTMLWebKitTestSupport.warmUpAndHold(in: self)
        defer { release() }
        let folder = try Folder(["show.css": "body{margin:0;background:rgb(10,20,90)}"])
        defer { folder.remove() }
        folder.failure = URLError(.networkConnectionLost)
        let state = freshState()
        assertColor(try pixel(await card(Self.darkShell, siblings: folder.source, state: state), x: 1, y: 0), [4, 7, 13])
        XCTAssertTrue(state.wrappedValue.ready.isEmpty, "A card that missed its styles must not be remembered as done")
        folder.failure = nil
        assertColor(try pixel(await card(Self.darkShell, siblings: folder.source, state: state), y: 0.9), [10, 20, 90])
        XCTAssertEqual(state.wrappedValue.ready.count, 1)
    }

    func testSelfContainedCardKeepsItsLayoutAndStillRunsNothing() async throws {
        let release = try await CompanionHTMLWebKitTestSupport.warmUpAndHold(in: self)
        defer { release() }
        let source = """
        <style>body{margin:0;background:white}canvas{display:block}div{background:rgb(0,160,60);height:600px}</style><canvas width="100" height="200"></canvas><div></div>
        <script>document.body.style.cssText='display:none';document.documentElement.style.background='red'</script>
        """
        let snapshot = await CompanionHTMLThumbnail.render(path: "canvas-" + UUID().uuidString, source: source, dark: false, timeout: 15)
        assertColor(try pixel(snapshot, y: 0.2), [255, 255, 255], "The canvas keeps its 200 points")
        assertColor(try pixel(snapshot, y: 0.5), [0, 160, 60])
    }

    func testDeclaredColorsBackOnlyPagesThatAreDark() async throws {
        let release = try await CompanionHTMLWebKitTestSupport.warmUpAndHold(in: self)
        defer { release() }
        func render(_ source: String, dark: Bool = false) async -> Data? {
            await CompanionHTMLThumbnail.render(path: "colors-" + UUID().uuidString, source: source, dark: dark, timeout: 15)
        }
        let dark = "<meta name=color-scheme content=dark><meta name=theme-color content=#101c38><style>p{margin:9px}</style><p>x</p>"
        assertColor(try pixel(await render(dark)), [16, 28, 56, 255], "No white flash behind a dark page")
        let light = "<meta name=theme-color content=#ff0000><style>p{margin:9px}</style><p>x</p>"
        assertColor(try pixel(await render(light)), [255, 255, 255], "A brand color is not a page background")
        let own = "<meta name=color-scheme content=dark><meta name=theme-color content=#101c38><style>body{background:rgb(0,160,60)}</style><p>x</p>"
        assertColor(try pixel(await render(own)), [0, 160, 60], "The page's own background wins")
    }

    func testEditingAStylesheetRefreshesTheVisibleCard() async throws {
        let release = try await CompanionHTMLWebKitTestSupport.warmUpAndHold(in: self)
        defer { release() }
        let service = StyledPageService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        var hosts = CompanionPreviewService.hosts(now: .now)
        for index in hosts.indices { hosts[index].richContentAvailable = true }
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        func show(_ items: [CompanionTimelineItem], _ sequence: Int) {
            store.apply(.timeline(target, items: items, sequence: sequence, reset: true, sessionID: "styled-page"))
        }
        let page = CompanionTimelineItem.message(.init(id: "page", role: .assistant, text: "See `/site/index.html`."))
        show([page], 20_000)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack { CompanionConversationView(store: store, agent: agent) }
            .environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }
        let loaded = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(15)) { service.stylesheetReads == 1 }
        XCTAssertTrue(loaded, "The chat must fetch the stylesheet beside the page")
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(service.stylesheetReads, 1)
        show([page, .tool(.init(id: "other", name: "Edit", summary: "edit", output: "Updated `/site/other.css`", state: .completed))], 20_001)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(service.stylesheetReads, 1, "Another stylesheet doesn't concern this card")
        show([page, .tool(.init(id: "edit", name: "Edit", summary: "edit", output: "Updated `/site/show.css`", state: .completed))], 20_002)
        let refreshed = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(15)) { service.stylesheetReads == 2 }
        XCTAssertTrue(refreshed, "An edited stylesheet must refresh the card")
    }
}

@MainActor private final class StyledPageService: PreviewBackedService {
    nonisolated deinit {}
    let preview = CompanionPreviewService()
    private(set) var stylesheetReads = 0
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func statFiles(_ paths: [String], target: CompanionTarget) async throws -> Set<String> { Set(paths.filter { $0 == "/site/index.html" }) }
    func resolveLink(_ href: String, target: CompanionTarget) async throws -> CompanionLinkTarget {
        .file(path: href, name: (href as NSString).lastPathComponent, kind: "text", size: nil)
    }
    func content(_ reference: CompanionContentReference, target: CompanionTarget) async throws -> CompanionContent {
        try await content(reference, target: target, maximumBytes: CompanionContent.maximumPreviewBytes)
    }
    func content(_ reference: CompanionContentReference, target: CompanionTarget, maximumBytes: Int) async throws -> CompanionContent {
        let css = reference.label.hasSuffix(".css")
        if css {
            XCTAssertEqual(maximumBytes, CompanionHTMLSiblingLimits.stylesheetBytes)
            stylesheetReads += 1
        }
        return .init(kind: "text", name: (reference.label as NSString).lastPathComponent,
                     text: css ? "body{background:#123}" : CompanionHTMLThumbnailTests.darkShell)
    }
}
