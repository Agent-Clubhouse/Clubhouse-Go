import XCTest
import SwiftUI
import Observation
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
    private var schemeProbe: SchemeProbe?
    private var closeWindow: (@MainActor () -> Void)?
    private var opened: [Result<String, any Error>] = []
    private var window: UIWindow?

    override func tearDown() async throws {
        coordinator?.retire(); coordinator = nil; probe = nil; schemeProbe = nil
        // SwiftUI can hold a closed window's page a little longer, and only one preview may be open at a time.
        page().flatMap(owner)?.retire()
        closeWindow?(); closeWindow = nil; window = nil; opened = []
        try await super.tearDown()
    }

    private final class Desktop {
        var files: [String: CompanionContent] = [:]
        var real: [String: String] = [:]
        var resolvedKind: [String: String] = [:]
        private(set) var resolved: [String] = []
        private(set) var read: [String] = []
        private(set) var mostReading = 0
        private var reading = 0
        var held = false

        init() { files["index.html"] = .init(kind: "text", name: "index.html", text: "") }
        func add(_ name: String, kind: String = "image", type: String? = "image/png", bytes: Data? = nil, text: String? = nil,
                 real: String? = nil, truncated: Bool = false) {
            let bytes = text == nil ? bytes ?? CompanionMediaSyntheticFixtures.solidPNG(colorIndex: 1) : nil
            files[name] = .init(kind: kind, name: ((real ?? name) as NSString).lastPathComponent,
                                mimeType: type, bytes: bytes, text: text, truncated: truncated)
            self.real[name] = real
        }
        private func link(_ href: String) -> CompanionLinkTarget {
            resolved.append(href)
            let name = href.hasPrefix("/site/") ? String(href.dropFirst(6)) : href
            guard let file = files[name] else { return .missing }
            return .file(path: real[name] ?? "/site/" + name, name: file.name, kind: resolvedKind[name] ?? file.kind, size: file.loadedBytes)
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

    private func start(_ source: String, desktop: Desktop?, recordSchemeTraffic: Bool = false) async throws -> WKWebView {
        try await CompanionHTMLWebKitTestSupport.warmUpIfNeeded(in: self)
        let siblings = desktop.map { CompanionHTMLSandbox.Siblings(source: $0.source, open: { [weak self] in self?.opened.append($0) }) }
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { XCTFail("Stopped: \($0)") }, siblings: siblings)
        let schemeProbe = recordSchemeTraffic ? SchemeProbe(coordinator.document) : nil
        self.schemeProbe = schemeProbe
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator, documentHandler: schemeProbe)
        self.coordinator = coordinator
        closeWindow = try await CompanionHTMLWebKitTestSupport.mount(view, in: self)
        let probe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator); self.probe = probe
        coordinator.update(source: source)
        try await probe.waitForFinish()
        return view
    }

    /// Observe the production handler's requests and responses without replacing their contents.
    @MainActor private final class SchemeProbe: NSObject, WKURLSchemeHandler {
        let document: CompanionHTMLSandbox.Document
        private var active: [ObjectIdentifier: RecordedTask] = [:]
        private(set) var responses: [(URLRequest, HTTPURLResponse)] = []

        init(_ document: CompanionHTMLSandbox.Document) { self.document = document }

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            let key = ObjectIdentifier(task)
            let recorded = RecordedTask(task: task, received: { [weak self] request, response in
                self?.responses.append((request, response))
            }, completed: { [weak self] in self?.active[key] = nil })
            active[key] = recorded
            document.webView(webView, start: recorded)
        }

        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
            guard let recorded = active.removeValue(forKey: ObjectIdentifier(task)) else { return }
            document.webView(webView, stop: recorded)
        }

        @MainActor private final class RecordedTask: NSObject, WKURLSchemeTask {
            let task: any WKURLSchemeTask
            let received: (URLRequest, HTTPURLResponse) -> Void
            let completed: () -> Void
            var request: URLRequest { task.request }

            init(task: any WKURLSchemeTask, received: @escaping (URLRequest, HTTPURLResponse) -> Void, completed: @escaping () -> Void) {
                self.task = task; self.received = received; self.completed = completed
            }

            func didReceive(_ response: URLResponse) {
                if let http = response as? HTTPURLResponse { received(request, http) }
                task.didReceive(response)
            }
            func didReceive(_ data: Data) { task.didReceive(data) }
            func didFinish() { completed(); task.didFinish() }
            func didFailWithError(_ error: any Error) { completed(); task.didFailWithError(error) }
        }
    }
    private func run(_ script: String, in view: WKWebView) async throws -> String? {
        try await view.callAsyncJavaScript(script, contentWorld: .page) as? String
    }
    private static let widths = "return ['eager','lazy','lightbox'].map(id=>document.getElementById(id).naturalWidth).join(',')"
    // A synthetic WOFF2 font with one triangular A glyph, generated for this test.
    private static let fixtureFont = Data(base64Encoded: """
    d09GMgABAAAAAAFsAAoAAAAAA1QAAAElAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAABmAANAocNgE2AiQDBgsGAAQgBYJEByYbswIA
    Lgps5zSpVLnp3JS6Mgz5KR76xtqfnT1DxJNoNi1Bu0UiJdMCj0xJVAiFfEfnFknj2YG8wDo8ogvSvdJ28x8Yx/K2LgXpsl7tNza/
    mU3q1j8omiBnRRSsqyLdpsqclyCFEvR19Z3MpaChQh0Ix7gGp6Rc6kYu+QYALIGCxJgUGFMtoaoCp12rUxYACqgIJJqACojsfSK+
    bR0IBG9fP0EmHPxzkX/wexsyOd3ypslW+UQqILiDyX4pFI7ucwgUKUABAECPdzgIgwhQtAwKkMZNCFBN2hCgadyEFLUjLDjboxjw
    iLTuFdW2D2728vX24Cx1//2czRdUlgSHhFSOR/CdmGEDbqQ8LnBl8Ls9To1Yo/OYFcRTsoe06uQWxACh0AyvAQ==
    """, options: .ignoreUnknownCharacters)!

    private static let storageProbe = """
    let storage;
    try { localStorage.setItem('test', 'yes'); storage = localStorage.getItem('test'); }
    catch (error) { storage = error.name; }
    let cookieDenied;
    try { document.cookie = 'test=yes'; cookieDenied = document.cookie === ''; }
    catch (error) { cookieDenied = error.name === 'SecurityError'; }
    """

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

    /// The app's own preview, with the app's phase and connection in the test's hands.
    private func open(_ model: PreviewModel) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: PreviewHarness(model: model))
        window.makeKeyAndVisible()
        self.window = window
        closeWindow = { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
    }
    private func page() -> WKWebView? {
        func find(_ view: UIView) -> WKWebView? { (view as? WKWebView) ?? view.subviews.lazy.compactMap(find).first }
        return window?.rootViewController?.view.flatMap(find)
    }
    private func owner(of view: WKWebView) -> CompanionHTMLSandbox.Coordinator? { view.navigationDelegate as? CompanionHTMLSandbox.Coordinator }
    /// A live page other than `old`, with its script, stylesheet and picture all working.
    private func workingPage(replacing old: WKWebView? = nil) async throws -> WKWebView {
        for _ in 0..<600 {
            if let view = page(), view !== old, owner(of: view)?.hasCommitted == true,
               // A page can be replaced while it answers, so a failed answer only means look again.
               (try? await run(Self.companionState, in: view)) == "null|Ready|rgb(1, 2, 3)|64" { return view }
            try await Task.sleep(for: .milliseconds(50))
        }
        let state = if let view = page() { try? await run(Self.companionState, in: view) } else { String?.none }
        XCTFail("The page and its companion files never worked: \(state ?? "no page")")
        throw URLError(.cannotLoadFromNetwork)
    }
    private static let companionState = """
    return [origin, document.getElementById('status')?.textContent,
      getComputedStyle(document.getElementById('status') ?? document.body).color, document.getElementById('picture')?.naturalWidth].join('|')
    """
    /// Ends the real WebContent process, as iOS does when it needs the memory. The simulator lets the app signal it.
    private func endProcess(of view: WKWebView) throws {
        let key = "_webProcessIdentifier"
        try XCTSkipUnless(view.responds(to: NSSelectorFromString(key)), "This WebKit doesn't name its process")
        let process = try XCTUnwrap(view.value(forKey: key) as? NSNumber).int32Value
        XCTAssertGreaterThan(process, 0)
        XCTAssertEqual(kill(process, SIGKILL), 0, "errno \(errno)")
    }
    private func companionModel() -> (PreviewModel, Desktop) {
        let desktop = Desktop()
        desktop.add("app.js", kind: "text", type: nil, text: "window.score = 0; document.getElementById('status').textContent = 'Ready';")
        desktop.add("report.css", kind: "text", type: nil, text: "#status{color:rgb(1, 2, 3)}")
        desktop.add("open.png")
        return (PreviewModel(source: """
        <link rel="stylesheet" href="report.css"><p id="status">Waiting</p><img id="picture" src="open.png"><script src="app.js"></script>
        """, siblings: desktop.source), desktop)
    }

    func testInactiveKeepsThePageAndBackgroundReloadsItWithItsFiles() async throws {
        try await CompanionHTMLWebKitTestSupport.warmUpIfNeeded(in: self)
        let (model, desktop) = companionModel()
        try open(model)
        let first = try await workingPage()
        let firstOwner = try XCTUnwrap(owner(of: first)), firstURL = first.url
        _ = try await run("window.score = 7; return ''", in: first)

        model.phase = .inactive
        try await waitUntilMet("The page to rest") { firstOwner.paused }
        model.phase = .active
        try await waitUntilMet("The page to resume") { !firstOwner.paused && firstOwner.heartbeat != nil }
        XCTAssertTrue(page() === first)
        let score = try await run("return String(window.score)", in: first)
        XCTAssertEqual(score, "7", "A brief interruption keeps the page's state")

        model.phase = .inactive; try await Task.sleep(for: .milliseconds(100))
        model.phase = .background
        try await waitUntilMet("The page to go away") { self.page() == nil }
        XCTAssertTrue(firstOwner.retired)
        XCTAssertNil(firstOwner.document.data); XCTAssertNil(firstOwner.document.origin)
        XCTAssertEqual(firstOwner.document.siblingRequestCount, 0)
        let reads = desktop.read.count
        // The app is active again before its computer is.
        model.connected = false
        model.phase = .inactive; try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(page(), "Nothing runs until the app is active")
        model.phase = .active
        try await waitUntilMet("A new page") { self.page().flatMap { self.owner(of: $0) }?.hasCommitted == true }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(desktop.read.count, reads, "Files wait for the computer instead of failing")
        model.connected = true
        let second = try await workingPage(replacing: first)
        XCTAssertNotEqual(second.url, firstURL, "A new throwaway origin")
        XCTAssertFalse(second.configuration.websiteDataStore === first.configuration.websiteDataStore)
        XCTAssertFalse(second.configuration.websiteDataStore.isPersistent)
        XCTAssertGreaterThan(desktop.read.count, reads, "Nothing is kept from the old page")
    }

    func testAPageOpenedInTheBackgroundWaitsForTheApp() async throws {
        try await CompanionHTMLWebKitTestSupport.warmUpIfNeeded(in: self)
        let (model, desktop) = companionModel()
        model.phase = .background
        try open(model)
        for phase in [ScenePhase.background, .inactive] {
            model.phase = phase
            for _ in 0..<10 {
                try await Task.sleep(for: .milliseconds(50))
                XCTAssertNil(page(), "No page, so no script, may exist before the app is active")
            }
        }
        XCTAssertTrue(desktop.resolved.isEmpty); XCTAssertTrue(desktop.read.isEmpty)
        model.phase = .active
        let view = try await workingPage()
        XCTAssertEqual(owner(of: view)?.paused, false)
    }
    func testAPageOpenedWhileInactiveStartsWithItsLimitsPaused() async throws {
        try await CompanionHTMLWebKitTestSupport.warmUpIfNeeded(in: self)
        let (model, _) = companionModel()
        model.phase = .inactive
        try open(model)
        let view = try await workingPage()
        let coordinator = try XCTUnwrap(owner(of: view))
        XCTAssertTrue(coordinator.paused)
        XCTAssertNil(coordinator.setupWatchdog); XCTAssertNil(coordinator.watchdog)
        XCTAssertNil(coordinator.heartbeat); XCTAssertNil(coordinator.pendingProbe)
        model.phase = .active
        try await waitUntilMet("The page's checks to start") { !coordinator.paused && coordinator.heartbeat != nil }
        XCTAssertTrue(page() === view, "Becoming active keeps the same page")
    }

    func testALostProcessReloadsOnceAndThenStaysStopped() async throws {
        try await CompanionHTMLWebKitTestSupport.warmUpIfNeeded(in: self)
        let (model, _) = companionModel()
        try open(model)
        let first = try await workingPage()
        let firstOwner = try XCTUnwrap(owner(of: first)), firstURL = first.url
        try endProcess(of: first)
        let second = try await workingPage(replacing: first)
        XCTAssertTrue(firstOwner.retired); XCTAssertNil(firstOwner.document.data)
        XCTAssertNotEqual(second.url, firstURL)
        XCTAssertFalse(second.configuration.websiteDataStore === first.configuration.websiteDataStore)

        let secondOwner = try XCTUnwrap(owner(of: second))
        try endProcess(of: second)
        try await waitUntilMet("The page to stay stopped") { secondOwner.retired && self.page() == nil }
        for phase in [ScenePhase.inactive, .background, .inactive, .active] {
            model.phase = phase; try await Task.sleep(for: .milliseconds(100))
        }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(page(), "Coming back to the app must not restart a page that keeps dying")
    }

    func testFilesWaitOnceForAReconnectButNotForARefusal() async throws {
        var connected = false, asked = 0
        let source = CompanionHTMLSiblingSource(document: "index.html", windows: false, resolve: { _ in
            asked += 1
            if asked == 1 { connected = false; throw CompanionServiceError.unavailable("Connection lost") }
            return .missing
        }, read: { _, _ in asked += 1; throw CompanionHTMLSiblingError.refused })
        let waiting = source.afterReconnecting(until: .now.advanced(by: .seconds(10)), connected: { connected })
        let request = Task { try await waiting.resolve("index.html") }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(asked, 0)
        connected = true
        try await waitUntilMet("The request the reconnect cut off") { asked == 1 }
        connected = true
        _ = try await request.value
        XCTAssertEqual(asked, 2)
        do { _ = try await waiting.read("x.js") { _ in }; XCTFail("Refused") } catch { XCTAssertEqual(error as? CompanionHTMLSiblingError, .refused) }
        XCTAssertEqual(asked, 3, "A refusal is never repeated")
        connected = false
        let late = source.afterReconnecting(until: .now, connected: { connected }), started = ContinuousClock.now
        for _ in 0..<5 { _ = try? await late.read("x.js") { _ in } }
        XCTAssertLessThan(started.duration(to: .now), .seconds(2), "Files don't wait in turn for a computer that stays offline")
    }

    func testWithoutSiblingsThePageStaysASingleDocument() async throws {
        let view = try await start(Self.report + """
        <script src="app.js" onerror="document.body.dataset.classic='blocked'"></script>
        <script type="module" src="app.mjs" onerror="document.body.dataset.module='blocked'"></script>
        <script>document.body.dataset.inline='ran'</script>
        """, desktop: nil, recordSchemeTraffic: true)
        XCTAssertNil(coordinator?.document.siblings)
        XCTAssertEqual(view.configuration.userContentController.userScripts.count, 1)
        XCTAssertEqual(coordinator?.document.csp, CompanionHTMLPreviewPolicy.csp)
        let state = try await run("document.getElementById('lazy').scrollIntoView();await new Promise(r=>setTimeout(r,500));" + Self.widths, in: view)
        XCTAssertEqual(state, "0,0,0")
        let scripts = try await run("return [document.body.dataset.inline,document.body.dataset.classic,document.body.dataset.module].join(',')", in: view)
        XCTAssertEqual(scripts, "ran,blocked,blocked")
        XCTAssertEqual(schemeProbe?.responses.map { $0.0.url?.lastPathComponent }, ["document"])
    }

    func testClassicScriptsModulesFontsAndMediaWorkInAnOpaquePreview() async throws {
        let desktop = try await reportDesktop()
        desktop.add("report.css", kind: "text", type: nil, text: """
        @font-face { font-family: Report; src: url(fonts/report.woff2) format('woff2'); }
        #styled { color: rgb(1, 2, 3); font-family: Report; }
        """)
        desktop.add("fonts/report.woff2", kind: "other", type: "font/woff2", bytes: Self.fixtureFont)
        // A mono, 8-bit PCM WAV with one second of silence at 8 kHz.
        let waveHeader: [UInt8] = [82, 73, 70, 70, 100, 31, 0, 0, 87, 65, 86, 69, 102, 109, 116, 32, 16, 0, 0, 0,
                                   1, 0, 1, 0, 64, 31, 0, 0, 64, 31, 0, 0, 1, 0, 8, 0, 100, 97, 116, 97, 64, 31, 0, 0]
        desktop.add("cue.wav", kind: "audio", type: "audio/wav", bytes: Data(waveHeader) + Data(repeating: 128, count: 8000))
        let scriptTags = (1...16).map { index in
            let script = switch index {
            case 1: "globalThis.order = [1];"
            case 16: """
                order.push(16);
                document.getElementById('classic').textContent = 'Ready';
                document.getElementById('bump').addEventListener('click', () => {
                  document.getElementById('classic').textContent = ++window.score;
                });
                window.score = 16;
                """
            default: "order.push(\(index));"
            }
            desktop.add("code/\(index).js", kind: "text", type: nil, text: script)
            return "<script src='code/\(index).js'></script>"
        }.joined()
        desktop.add("code/mod.mjs", kind: "text", type: nil, text: """
        import { label } from './dep.mjs';
        const output = document.getElementById('module-output');
        output.textContent = label;
        document.getElementById('bump').addEventListener('click', () => { output.textContent = label + ':' + window.score; });
        """)
        desktop.add("code/dep.mjs", kind: "script", type: nil, bytes: Data("export { label } from './label.js';".utf8))
        desktop.add("code/label.js", kind: "text", type: nil, text: "export const label = 'Montréal';")

        let view = try await start(Self.report + """
        <button id="bump">Add</button><output id="classic"></output><output id="module-output"></output>
        <audio id="cue" controls muted preload="auto" src="cue.wav"></audio>
        \(scriptTags)<script type="module" src="code/mod.mjs"></script>
        """, desktop: desktop, recordSchemeTraffic: true)
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
        let state = try await run(Self.storageProbe + """
        const text = id => document.getElementById(id).textContent;
        // Navigation can finish before WebKit evaluates the imported module graph.
        for (let i = 0; i < 100 && !text('module-output'); i++) await new Promise(r => setTimeout(r, 50));
        const initial = [text('classic'), text('module-output')];
        document.getElementById('bump').click();
        const clip = document.getElementById('clip'), cue = document.getElementById('cue');
        clip.play().catch(() => {});
        cue.play().catch(() => {});
        const faces = await document.fonts.load('16px Report', 'A').catch(() => []);
        for (let i = 0; i < 100 && (!clip.videoWidth || !cue.readyState); i++) await new Promise(r => setTimeout(r, 100));
        return [origin, storage, cookieDenied, order.join(','), ...initial, text('classic'), text('module-output'),
          getComputedStyle(document.getElementById('styled')).color, document.getElementById('eager').naturalWidth,
          faces.length === 1 && faces[0].status === 'loaded', clip.videoWidth > 0 && clip.error === null,
          cue.duration === 1 && cue.error === null].join('|');
        """, in: view)
        let order = (1...16).map(String.init).joined(separator: ",")
        XCTAssertEqual(state, "null|SecurityError|true|\(order)|Ready|Montréal|17|Montréal:17|rgb(1, 2, 3)|64|true|true|true")

        let traffic = try XCTUnwrap(schemeProbe?.responses)
        for (request, response) in traffic {
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Referer"))
            XCTAssertEqual(response.value(forHTTPHeaderField: "X-Content-Type-Options"), "nosniff")
            XCTAssertEqual(response.value(forHTTPHeaderField: "Cache-Control"), "no-store")
            XCTAssertEqual(response.value(forHTTPHeaderField: "Referrer-Policy"), "no-referrer")
            XCTAssertNil(response.value(forHTTPHeaderField: "Access-Control-Allow-Credentials"))
        }
        func response(_ name: String) throws -> HTTPURLResponse {
            try XCTUnwrap(traffic.first { $0.0.url?.lastPathComponent == name }?.1, name)
        }
        for script in ["1.js", "16.js", "mod.mjs", "dep.mjs", "label.js"] {
            let reply = try response(script)
            XCTAssertEqual(reply.value(forHTTPHeaderField: "Content-Type"), "text/javascript; charset=utf-8")
            XCTAssertEqual(reply.value(forHTTPHeaderField: "Access-Control-Allow-Origin"), "*")
        }
        let font = try response("report.woff2")
        XCTAssertEqual(font.value(forHTTPHeaderField: "Content-Type"), "font/woff2")
        XCTAssertEqual(font.value(forHTTPHeaderField: "Access-Control-Allow-Origin"), "*")
        XCTAssertEqual(try response("cue.wav").value(forHTTPHeaderField: "Content-Type"), "audio/wav")
        let ranges = traffic.filter { $0.0.url?.lastPathComponent == "clip.mp4" && $0.0.value(forHTTPHeaderField: "Range") != nil }
        XCTAssertFalse(ranges.isEmpty, "The media player should ask for at least one byte range")
        for (_, range) in ranges {
            XCTAssertEqual(range.statusCode, 206)
            XCTAssertEqual(range.value(forHTTPHeaderField: "Content-Type"), "video/mp4")
            XCTAssertEqual(range.value(forHTTPHeaderField: "Accept-Ranges"), "bytes")
            XCTAssertTrue(range.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes ") == true)
        }
        XCTAssertEqual(desktop.read.filter { $0.hasSuffix("/clip.mp4") }.count, 1)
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

    func testRefusedAssetsAndConnectionsStayBlockedWithSiblingScriptsEnabled() async throws {
        let trap = try CompanionHTMLNetworkTrap()
        defer { trap.close() }
        try await trap.start()
        let desktop = Desktop()
        desktop.add("escape.png", real: "/etc/secret.png"); desktop.add("neighbour.png", real: "/site-private/x.png")
        desktop.add("app.js", kind: "text", type: nil, text: "globalThis.appLoaded = true;")
        desktop.add("outside.js", kind: "text", type: nil, text: "globalThis.escaped = true;", real: "/site-private/outside.js")
        desktop.add("truncated.js", kind: "text", type: nil, text: "globalThis.escaped = true;", truncated: true)
        desktop.add("report.css", kind: "text", type: nil, text: "globalThis.escaped = true;")
        desktop.add("module.js", kind: "image")
        desktop.add("changed.js", kind: "image"); desktop.resolvedKind["changed.js"] = "text"
        desktop.files["legacy.woff2"] = .init(kind: "other", name: "legacy.woff2")
        desktop.add("fake.bin", kind: "other", type: "font/woff2", bytes: Self.fixtureFont)
        desktop.add("frame.html", kind: "text", type: "text/html", text: "<script>parent.escaped=1</script>")
        desktop.add("data.json", kind: "text", type: "application/json", text: "globalThis.escaped = true;"); desktop.add("x.png")
        let refusedScripts = ["module.js", "changed.js", "truncated.js", "outside.js", "../escape.js", "data.json", "index.html", "report.css",
                              "https://siblings.html-preview-test.invalid/evil.js", "\(trap.http)/evil.js"]
        let refusedTags = refusedScripts.enumerated().map { index, name in
            "<script \(index == 0 ? "type='module'" : "") src='\(name)' onerror='this.dataset.blocked=1'></script>"
        }.joined()
        let view = try await start("""
        <script src="app.js"></script>\(refusedTags)<iframe src="frame.html"></iframe><object data="x.png"></object><embed src="x.png">
        <img src="escape.png"><img src="neighbour.png"><img src="../x.png"><img src="%2e%2e/x.png"><img src="%252e%252e/x.png"><img src="/x.png"><img src="//site/x.png">
        <img src="a\\x.png"><img src="index.html"><img src="document"><img src="data.json"><img src="frame.html"><img src="file:///site/x.png"><img src="https://siblings.html-preview-test.invalid/x.png"><img src="\(trap.http)/image">
        <link rel="stylesheet" href="\(trap.http)/style.css">
        """, desktop: desktop, recordSchemeTraffic: true)
        let state = try await run("""
        const tried = [];
        const fonts = await Promise.all(['legacy.woff2', 'fake.bin'].map(url =>
          new FontFace('RefusedFont', 'url(' + url + ')').load().then(() => 'open', () => 'denied')));
        for (const url of ['x.png', 'data.json', 'app.js', 'https://siblings.html-preview-test.invalid/fetch', '\(trap.http)/fetch']) {
          try { await fetch(url); tried.push('open'); } catch { tried.push('denied'); }
        }
        for (const url of ['app.js', '\(trap.http)/xhr']) {
          await new Promise(r => {
            const q = new XMLHttpRequest(); q.onloadend = () => { tried.push(q.status === 0 ? 'denied' : 'open'); r(); };
            try { q.open('GET', url); q.send(); } catch { q.onloadend(); }
          });
        }
        const socket = await new Promise(r => {
          try {
            const s = new WebSocket('\(trap.socket)/socket'); s.onopen = () => { s.close(); r('open'); };
            s.onerror = () => r('denied');
          } catch { r('denied'); }
        });
        return [fonts.join(','), tried.join(','), socket, typeof navigator.sendBeacon, globalThis.appLoaded, typeof globalThis.escaped,
          [...document.images].map(i => i.naturalWidth).join(''), document.querySelectorAll('script[data-blocked]').length].join('|');
        """, in: view)
        XCTAssertEqual(state, "denied,denied|denied,denied,denied,denied,denied,denied,denied|denied|undefined|true|undefined|" + String(repeating: "0", count: 15) + "|\(refusedScripts.count)")
        XCTAssertEqual(Set(desktop.read), ["/site/app.js", "/site/changed.js", "/site/truncated.js", "/site/report.css", "/site/legacy.woff2"])
        XCTAssertEqual(schemeProbe?.responses.compactMap { $0.0.url?.lastPathComponent }.sorted(), ["app.js", "document", "report.css"])
        let stylesheet = try XCTUnwrap(schemeProbe?.responses.first { $0.0.url?.lastPathComponent == "report.css" }?.1)
        XCTAssertEqual(stylesheet.value(forHTTPHeaderField: "Content-Type"), "text/css; charset=utf-8")
        XCTAssertEqual(stylesheet.value(forHTTPHeaderField: "X-Content-Type-Options"), "nosniff")
        let asked = Set(desktop.resolved)
        XCTAssertEqual(asked, ["index.html", "/site/app.js", "/site/escape.png", "/site/neighbour.png", "/site/module.js", "/site/changed.js", "/site/truncated.js", "/site/outside.js", "/site/report.css", "/site/legacy.woff2"])
        XCTAssertEqual(trap.snapshot.tcpConnections, 0)
        XCTAssertEqual(trap.snapshot.datagrams, 0)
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

@Observable @MainActor private final class PreviewModel {
    let content: CompanionContent
    let siblings: CompanionHTMLSiblingSource
    var phase = ScenePhase.active
    var connected = true
    init(source: String, siblings: CompanionHTMLSiblingSource) {
        content = .init(kind: "text", name: "index.html", mimeType: "text/html", text: source)
        self.siblings = siblings
    }
}

@MainActor private struct PreviewHarness: View {
    let model: PreviewModel
    var body: some View {
        CompanionHTMLFileView(content: model.content, siblings: model.siblings, connected: { model.connected })
            .environment(\.scenePhase, model.phase)
    }
}
