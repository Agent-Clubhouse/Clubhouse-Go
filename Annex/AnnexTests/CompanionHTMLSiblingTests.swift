import XCTest
import WebKit
@testable import ClubhouseGo

/// A saved report with a folder of assets, opened the way the app opens it: the real sandbox configuration, a real
/// `WKWebView`, and a stand-in desktop that answers `/link` and `/content` for that folder.
@MainActor final class CompanionHTMLSiblingTests: XCTestCase {
    /// The shape of the page that showed broken pictures: a CSS background, lazy images, a poster, and links.
    private static let report = """
    <style>#hero{height:40px;background:url(shots/establishing.png)}</style><link rel="stylesheet" href="report.css"><div id="hero"></div><p id="styled">Report</p>
    <video id="clip" controls muted playsinline preload="auto" src="clip.mp4" poster="shots/open.png"></video>
    <img id="eager" src="shots/defense.png"><div style="height:200px"></div><img id="lazy" loading="lazy" src="shots/caf%C3%A9%20siege.png">
    <img id="lightbox"><a id="text" href="verification.txt">Verification</a><a id="data" href="sample.jsonl" download>Data</a><a id="original" target="_blank" href="shots/open.png">Original</a>
    """
    private var coordinator: CompanionHTMLSandbox.Coordinator?
    private var probe: CompanionHTMLNativeLoadProbe?
    private var closeWindow: (@MainActor () -> Void)?
    private var opened: [Result<String, any Error>] = []

    override func tearDown() async throws {
        coordinator?.retire(); coordinator = nil; probe = nil
        closeWindow?(); closeWindow = nil; opened = []
        try await super.tearDown()
    }

    private final class Desktop {
        var files: [String: CompanionContent] = [:]
        var real: [String: String] = [:]
        private(set) var resolved: [String] = []
        private(set) var read: [String] = []
        private(set) var mostReading = 0
        private var reading = 0
        var held = false

        init() { files["index.html"] = .init(kind: "text", name: "index.html", text: "") }
        func add(_ name: String, kind: String = "image", type: String? = "image/png", bytes: Data? = nil, text: String? = nil, real: String? = nil) {
            let bytes = text == nil ? bytes ?? CompanionMediaSyntheticFixtures.solidPNG(colorIndex: 1) : nil
            files[name] = .init(kind: kind, name: (name as NSString).lastPathComponent, mimeType: type, bytes: bytes, text: text)
            self.real[name] = real
        }
        private func link(_ href: String) -> CompanionLinkTarget {
            resolved.append(href)
            let name = href.hasPrefix("/site/") ? String(href.dropFirst(6)) : href
            guard let file = files[name] else { return .missing }
            return .file(path: real[name] ?? "/site/" + name, name: file.name, kind: file.kind, size: file.bytes?.count)
        }
        var source: CompanionHTMLSiblingSource {
            .init(document: "index.html", windows: false, resolve: { self.link($0) }, read: { href, admit in
                let target = self.link(href)
                try admit(target)
                guard case .file(let path, _, _, _) = target, let file = self.files[String(href.dropFirst(6))] else { throw CompanionHTMLSiblingError.refused }
                self.read.append(path); self.reading += 1; self.mostReading = max(self.mostReading, self.reading)
                defer { self.reading -= 1 }
                repeat { try? await Task.sleep(for: .milliseconds(5)) } while self.held
                return file
            })
        }
    }

    private func start(_ source: String, desktop: Desktop?) async throws -> WKWebView {
        try await CompanionHTMLWebKitTestSupport.warmUpIfNeeded(in: self)
        let siblings = desktop.map { CompanionHTMLSandbox.Siblings(source: $0.source, open: { [weak self] in self?.opened.append($0) }) }
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { XCTFail("Stopped: \($0)") }, siblings: siblings)
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator)
        self.coordinator = coordinator
        closeWindow = try await CompanionHTMLWebKitTestSupport.mount(view, in: self)
        let probe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator); self.probe = probe
        coordinator.update(source: source)
        try await probe.waitForFinish()
        return view
    }
    private func run(_ script: String, in view: WKWebView) async throws -> String? {
        try await view.callAsyncJavaScript(script, contentWorld: .page) as? String
    }
    private static let widths = "return ['eager','lazy','lightbox'].map(id=>document.getElementById(id).naturalWidth).join(',')"

    private func reportDesktop() async throws -> Desktop {
        let desktop = Desktop()
        for name in ["shots/establishing.png", "shots/defense.png", "shots/open.png", "shots/café siege.png"] { desktop.add(name) }
        desktop.add("report.css", kind: "text", type: nil, text: "#styled{color:rgb(1, 2, 3)}")
        desktop.add("verification.txt", kind: "text", type: nil, text: "ok"); desktop.add("sample.jsonl", kind: "text", type: nil, text: "{}")
        let clip = FileManager.default.temporaryDirectory.appendingPathComponent("go-html-sibling-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: clip) }
        try await CompanionMediaSyntheticFixtures.steadyH264(frames: 20, bitRate: 150_000, fps: 20, to: clip)
        desktop.add("clip.mp4", kind: "video", type: "video/mp4", bytes: try Data(contentsOf: clip))
        return desktop
    }

    func testWithoutSiblingsThePageStaysASingleDocument() async throws {
        let view = try await start(Self.report, desktop: nil)
        XCTAssertNil(coordinator?.document.siblings)
        XCTAssertEqual(view.configuration.userContentController.userScripts.count, 1)
        XCTAssertEqual(coordinator?.document.csp, CompanionHTMLPreviewPolicy.csp)
        let state = try await run("document.getElementById('lazy').scrollIntoView();await new Promise(r=>setTimeout(r,500));" + Self.widths, in: view)
        XCTAssertEqual(state, "0,0,0")
    }

    func testImagesStylesPosterAndVideoBesideThePageLoad() async throws {
        let desktop = try await reportDesktop()
        let view = try await start(Self.report, desktop: desktop)
        let origin = try await view.evaluateJavaScript("globalThis.origin") as? String
        XCTAssertEqual(origin, "null", "Siblings must not give the page an origin of its own")
        let script = """
        document.getElementById('lazy').scrollIntoView();
        document.getElementById('lightbox').src = document.getElementById('original').href;
        const clip = document.getElementById('clip'), ready = () => ['eager','lazy','lightbox'].every(id => document.getElementById(id).naturalWidth) && clip.videoWidth;
        clip.play().catch(() => {}); // The preview's settings fetch no media before a person presses Play.
        for (let i = 0; i < 100 && !ready(); i++) await new Promise(r => setTimeout(r, 100));
        return [getComputedStyle(document.getElementById('styled')).color, clip.videoWidth > 0, clip.readyState > 0, clip.error === null,
          ['eager','lazy','lightbox'].map(id => document.getElementById(id).naturalWidth).join('/')].join('|');
        """
        let state = try await run(script, in: view)
        XCTAssertEqual(state, "rgb(1, 2, 3)|true|true|true|64/64/64")
        let read = Set(desktop.read)
        XCTAssertEqual(read, ["/site/shots/establishing.png", "/site/shots/defense.png", "/site/shots/open.png", "/site/shots/café siege.png", "/site/report.css", "/site/clip.mp4"])
        XCTAssertEqual(desktop.read.count, read.count, "The poster, lightbox and each video range share one read")
        XCTAssertTrue(opened.isEmpty)
    }

    func testEscapesScriptsFramesAndConnectionsNeverReachADesktopRead() async throws {
        let desktop = Desktop()
        desktop.add("escape.png", real: "/etc/secret.png"); desktop.add("neighbour.png", real: "/site-private/x.png")
        desktop.add("app.js", kind: "text", type: "application/javascript", text: "globalThis.escaped=1")
        desktop.add("module.js", kind: "image", type: "image/png"); desktop.add("frame.html", kind: "text", type: "text/html", text: "<script>parent.escaped=1</script>")
        desktop.add("data.json", kind: "text", type: "application/json", text: "{}"); desktop.add("x.png")
        let view = try await start("""
        <script src="app.js"></script><script type="module" src="module.js"></script><iframe src="frame.html"></iframe><object data="x.png"></object><embed src="x.png">
        <img src="escape.png"><img src="neighbour.png"><img src="../x.png"><img src="%2e%2e/x.png"><img src="%252e%252e/x.png"><img src="/x.png"><img src="//site/x.png">
        <img src="a\\x.png"><img src="index.html"><img src="document"><img src="data.json"><img src="frame.html"><img src="file:///site/x.png"><img src="https://siblings.html-preview-test.invalid/x.png">
        """, desktop: desktop)
        let state = try await run("""
        const tried = [];
        for (const go of [() => fetch('x.png'), () => fetch('data.json'), () => import('./app.js')]) { try { await go(); tried.push('open'); } catch { tried.push('denied'); } }
        await new Promise(r => { const q = new XMLHttpRequest(); q.onloadend = () => { tried.push(q.status === 0 ? 'denied' : 'open'); r(); }; try { q.open('GET', 'x.png'); q.send(); } catch { q.onloadend(); } });
        await new Promise(r => setTimeout(r, 500));
        return tried.join(',') + '|' + typeof globalThis.escaped + '|' + [...document.images].map(i => i.naturalWidth).join('');
        """, in: view)
        XCTAssertEqual(state, "denied,denied,denied,denied|undefined|" + String(repeating: "0", count: 14))
        XCTAssertEqual(desktop.read, [], "Nothing refused may be read")
        let asked = Set(desktop.resolved)
        XCTAssertTrue(asked.isSubset(of: ["index.html", "/site/escape.png", "/site/neighbour.png", "/site/index.html", "/site/data.json", "/site/frame.html"]), "\(asked)")
    }

    func testScriptsCannotOpenSiblingsOrNavigate() async throws {
        let desktop = try await reportDesktop()
        let view = try await start(Self.report, desktop: desktop)
        let url = view.url
        let denied = coordinator?.deniedNavigations ?? 0
        for script in ["document.getElementById('text').click()", "document.getElementById('data').click()", "document.getElementById('original').click()",
                       "document.getElementById('text').dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true,button:0,buttons:1}))",
                       "const a=document.createElement('a');a.href='verification.txt';a.click()", "location.href='verification.txt'", "window.open('verification.txt')"] {
            _ = try await run(script + ";return ''", in: view)
        }
        try await waitUntilMet("WebKit asking about the clicks") { (self.coordinator?.deniedNavigations ?? 0) >= denied + 4 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(opened.isEmpty, "Only a person's tap opens a file: \(opened)")
        // By name: the page may still be asking for its own pictures here.
        let asked = desktop.resolved + desktop.read
        XCTAssertFalse(asked.contains { $0.hasSuffix("verification.txt") || $0.hasSuffix("sample.jsonl") }, "\(asked)")
        XCTAssertEqual(view.url, url)
        XCTAssertEqual(probe?.finishCount, 1)
    }

    func testStoppedAndRetiredRequestsAreNeverAnswered() async throws {
        let desktop = Desktop(); desktop.held = true
        for index in 0..<16 { desktop.add("\(index).png") }
        let view = try await start("<p>Held</p>", desktop: desktop)
        let document = try XCTUnwrap(coordinator?.document)
        func request(_ indexes: Range<Int>) async throws {
            _ = try await run("for(let i=\(indexes.lowerBound);i<\(indexes.upperBound);i++)document.body.append(Object.assign(new Image(),{src:i+'.png'}));return ''", in: view)
        }
        try await request(0..<8)
        try await waitUntilMet("the first requests held") { document.siblingRequestCount == 8 && desktop.read.count == 5 }
        // WebKit stops these itself. Answering one afterwards would raise an Objective-C exception and end the test run.
        _ = try await run("window.stop();return ''", in: view)
        try await waitUntilMet("WebKit stopping requests") { document.siblingRequestCount == 0 }
        desktop.held = false
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(desktop.read.count, 5, "Stopped requests that hadn't started never read")
        desktop.held = true
        try await request(8..<16)
        try await waitUntilMet("the second requests held") { document.siblingRequestCount == 8 && desktop.read.count == 10 }
        coordinator?.retire()
        XCTAssertEqual(document.siblingRequestCount, 0)
        desktop.held = false
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(document.siblingRequestCount, 0)
        XCTAssertEqual(desktop.read.count, 10, "A retired page starts no more reads")
    }

    func testAPageOfManyImagesLoadsAFewAtATime() async throws {
        let desktop = Desktop()
        for index in 0..<76 { desktop.add("shots/\(index).png") }
        let view = try await start((0..<76).map { "<img loading=lazy width=100 height=100 src='shots/\($0).png'>" }.joined(), desktop: desktop)
        let loaded = try await run("""
        const images = [...document.images], count = () => images.filter(i => i.naturalWidth).length;
        for (let i = 0; i < 200 && count() < images.length; i++) { images[(i * 7) % images.length].scrollIntoView(); await new Promise(r => setTimeout(r, 50)); }
        return String(count());
        """, in: view)
        XCTAssertEqual(loaded, "76")
        XCTAssertLessThanOrEqual(desktop.mostReading, CompanionHTMLSiblingLimits.concurrentReads)
        XCTAssertFalse(coordinator?.retired == true)
    }
}
