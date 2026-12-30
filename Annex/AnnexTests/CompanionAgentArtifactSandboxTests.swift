import XCTest
import WebKit
import ClubhouseTransport
@testable import ClubhouseGo

@MainActor final class CompanionAgentArtifactSandboxTests: XCTestCase {
    typealias Sandbox = CompanionAgentArtifactSandboxView
    private var owner: Sandbox.Coordinator?
    private var view: WKWebView?
    private var failure = false
    private var requests: [AnnexAgentArtifact.Operation] = []
    private var links: [URL] = []
    private var remoteRequests = 0
    private var anchors: [CompanionArtifactAnchor] = []
    private var image: Data?
    private var fixture = CompanionAgentArtifactFixture()

    override func tearDown() {
        owner?.retire()
        view = nil
        owner = nil
        super.tearDown()
    }

    private func open(_ files: [String: Data], id: String = "tides", sameOrigin: Bool = true,
                      changes: AsyncStream<AnnexAgentArtifact.Change>? = nil,
                      worksheet: Sandbox.Worksheet? = nil) throws {
        owner?.retire()
        failure = false
        let manifest = try CompanionAgentArtifactFixture.manifest(id: id, version: 1, files: files)
        let snapshot = try CompanionAgentArtifactSnapshot(manifest: manifest, files: files)
        let page = Sandbox(snapshot: snapshot, worksheet: worksheet ?? { [weak self] operation in
            guard let self else { throw CancellationError() }
            requests.append(operation)
            let (result, _) = try fixture.request(.data(id: id, operation: operation))
            guard case .data(let data) = result else { throw AnnexTransportError.malformedResponse }
            return data
        }, captured: { [weak self] _, png in self?.image = png },
           observed: { [weak self] in self?.anchors.append($0) }, changes: { changes },
           external: { [weak self] in self?.links.append($0) }, remote: { [weak self] in self?.remoteRequests += 1 },
           failed: { [weak self] in self?.failure = true })
        let coordinator = Sandbox.Coordinator(page)
        owner = coordinator
        let web = coordinator.mount(sameOrigin: sameOrigin)
        web.frame = CGRect(x: 0, y: 0, width: 390, height: 740)
        view = web
    }

    private func evaluate(_ expression: String) async throws -> String {
        let web = try XCTUnwrap(view)
        return try await web.evaluateJavaScript("String(\(expression))") as? String ?? ""
    }

    private func wait(_ expression: String = "true") async throws {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline && !failure {
            if owner?.loaded == true, try await evaluate(expression) == "true" { return }
            try await Task.sleep(for: .milliseconds(70))
        }
        let status = try? await evaluate("JSON.stringify([document.title,document.readyState,document.body?.innerText,typeof window.clubhouse,window.testError])")
        XCTFail("Could not render \(expression), loaded=\(owner?.loaded == true) failed=\(failure) page=\(status ?? "none")")
        throw AnnexTransportError.malformedResponse
    }

    func testWebKitSandboxOriginExperiment() async throws {
        let files = [
            "index.html": Data(#"<!doctype html><link rel="stylesheet" href="./styles.css"><script defer src="./app.js"></script><body>Sample</body>"#.utf8),
            "styles.css": Data("body{color:rgb(12,34,56)}".utf8),
            "app.js": Data("window.scriptRan=true;fetch('./data.json').then(r=>r.json()).then(o=>window.answer=o.n).catch(()=>window.answer='blocked')".utf8),
            "data.json": Data(#"{"n":42}"#.utf8)
        ]
        var hosts = Set<String>()
        for sameOrigin in [false, true] {
            try open(files, sameOrigin: sameOrigin)
            try await wait()
            try await Task.sleep(for: .milliseconds(500))
            let probe = try await evaluate("[window.scriptRan===true,getComputedStyle(document.body).color,window.answer].join('|')")
            print("AGENT_ARTIFACT_WEBKIT sameOrigin=\(sameOrigin) \(probe)")
            hosts.insert(try XCTUnwrap(view?.url?.host()))
            if sameOrigin { XCTAssertEqual(probe, "true|rgb(12, 34, 56)|42") }
            else if #available(iOS 27.3, *) { XCTAssertEqual(probe, "true|rgb(12, 34, 56)|blocked") }
        }
        XCTAssertEqual(hosts.count, 2)
    }

    func testRenderedBundlesCanvasVectorAndWorksheet() async throws {
        for id in ["tides", "orbit"] {
            try open(CompanionAgentArtifactFixture.files(id: id, version: 2), id: id)
            try await wait("document.body.dataset.rendered === '\(id)' && document.getElementById('sheet').textContent.includes('connected')")
            let visible = try await evaluate("""
                document.querySelector('svg').getBoundingClientRect().width > 0 &&
                document.querySelector('canvas').getContext('2d').getImageData(0,0,document.querySelector('canvas').width,document.querySelector('canvas').height).data.some(v=>v!==0)
                """)
            XCTAssertEqual(visible, "true", id)
            let retina = try await evaluate("document.querySelector('canvas').width === document.querySelector('canvas').clientWidth * devicePixelRatio")
            XCTAssertEqual(retina, "true", id)
            _ = try await evaluate("document.getElementById('save').click()")
            try await wait("document.getElementById('sheet').textContent.includes('Rev 1')")
            XCTAssertFalse(try XCTUnwrap(view).configuration.websiteDataStore.isPersistent)
        }
    }

    func testExportCapturesOnlyPassiveViewportPixels() async throws {
        // Warm up WebKit before the sandbox watchdog starts, then snapshot a visible viewport as the viewer does.
        try await CompanionHTMLWebKitTestSupport.warmUpIfNeeded(in: self)
        try open(CompanionAgentArtifactFixture.files(id: "tides", version: 2))
        let unmount = try await CompanionHTMLWebKitTestSupport.mount(XCTUnwrap(view), in: self)
        defer { unmount() }
        try await wait("document.body.dataset.rendered === 'tides'")
        owner?.capture(UUID())
        for _ in 0..<100 where image == nil { try await Task.sleep(for: .milliseconds(50)) }
        let data = try XCTUnwrap(image)
        let exported = try CompanionFileExport(content: CompanionContent(kind: "image", name: "Tide Almanac v2.png", bytes: data))
        XCTAssertEqual(exported.filename, "Tide Almanac v2.png")
        XCTAssertTrue(exported.bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
        XCTAssertNil(exported.bytes.range(of: Data("clubhouse-artifact://".utf8)))
        XCTAssertNil(exported.bytes.range(of: Data("window.clubhouse.data".utf8)))
    }

    func testWorksheetRoundTripResetUnsubscribeAndRejectedGuestInputs() async throws {
        try open(["index.html": Data("<!doctype html><body>Worksheet</body>".utf8)])
        try await wait()
        let web = try XCTUnwrap(view)
        let report = try await web.callAsyncJavaScript(#"""
            const api=window.clubhouse.data;
            if (!Object.isFrozen(api) || !Object.isFrozen(window.clubhouse) ||
                Object.getOwnPropertyDescriptor(window,'clubhouse').configurable) return 'mutable';
            const missing=await api.get('row');
            const stored=await api.set('row',{a:[null,3,true,'🌿']});
            const read=await api.get('row');
            const page=await api.list('ro','',1);
            const removed=await api.delete('row');
            const tombstones=await api.list();
            window.resets=[];
            window.off=api.subscribe(e=>window.resets.push([e.revision,e.reset]));
            let rejected=0, nested=0;
            for(let i=0;i<33;i++)nested=[nested];
            for(const fn of [()=>api.list('', '', 129),()=>api.get('é'.repeat(129)),()=>api.set('x','a'.repeat(262143)),
               ()=>api.set('x',nested),()=>api.set('x',undefined),
               ()=>window.webkit.messageHandlers.worksheet.postMessage(JSON.stringify({nonce:'wrong',operation:{op:'get',key:'x'}}))]) {
              try { await fn() } catch {rejected++}
            }
            return [missing.exists,stored.revision,read.value.a[3],page.keys[0].key,removed.exists,
                    tombstones.keys[0].deleted,tombstones.clearGeneration,rejected].join('|')
            """#, contentWorld: .page)
        XCTAssertEqual(report as? String, "false|1|🌿|row|false|true|0|6")
        XCTAssertEqual(requests.count, 6)
        owner?.notify(4)
        try await wait("window.resets.length === 1")
        let reset = try await evaluate("JSON.stringify(window.resets)")
        XCTAssertEqual(reset, "[[4,true]]")
        _ = try await evaluate("window.off()")
        owner?.notify(5)
        try await Task.sleep(for: .milliseconds(100))
        let count = try await evaluate("window.resets.length")
        XCTAssertEqual(count, "1")
    }

    func testPagePrototypeCannotReadNonceOrSpoofNativeLinks() async throws {
        try open(["index.html": Data(#"<body><a href="https://example.invalid/">Example</a></body>"#.utf8)])
        try await wait()
        let web = try XCTUnwrap(view)
        let result = try await web.callAsyncJavaScript(#"""
            let observed = false;
            Object.prototype.toJSON = function() {
              if (typeof this.nonce === 'string') observed = true;
              return this;
            };
            try {
              await clubhouse.data.get('probe');
              const anchor = document.querySelector('a');
              anchor.addEventListener('click', event => event.preventDefault());
              anchor.click();
              document.dispatchEvent(new SecurityPolicyViolationEvent('securitypolicyviolation',
                {blockedURI:'https://example.invalid/'}));
            } finally { delete Object.prototype.toJSON; }
            return [observed, typeof window.webkit.messageHandlers.artifactNavigation].join('|');
            """#, contentWorld: .page)
        XCTAssertEqual(result as? String, "false|undefined")
        XCTAssertEqual(requests, [.get("probe")])

        // Even given the correct test nonce, the page channel must reject both privileged actions.
        let nonce = try XCTUnwrap(owner?.policy.nonce)
        let denied = try await web.callAsyncJavaScript(#"""
            let count = 0;
            for (const message of [{nonce,link:'https://example.invalid/'},{nonce,remote:true}]) {
              try { await window.webkit.messageHandlers.worksheet.postMessage(JSON.stringify(message)) }
              catch { count++ }
            }
            return count;
            """#, arguments: ["nonce": nonce], contentWorld: .page)
        XCTAssertEqual(denied as? Int, 2)
        XCTAssertTrue(links.isEmpty)
        XCTAssertEqual(remoteRequests, 0)
        XCTAssertEqual(web.url, owner?.policy.entryURL)

        // Exercise the native confirmation route in the client world without opening a browser.
        _ = try await web.callAsyncJavaScript(#"""
            await window.webkit.messageHandlers.artifactNavigation.postMessage(
              JSON.stringify({nonce,link:'https://example.invalid/'}));
            """#, arguments: ["nonce": nonce], contentWorld: .defaultClient)
        XCTAssertEqual(links.map(\.absoluteString), ["https://example.invalid/"])
        XCTAssertEqual(web.url, owner?.policy.entryURL)
    }

    func testLiveWorksheetBurstsAndDeletionAreScopedToPage() async throws {
        let (changes, source) = AsyncStream<AnnexAgentArtifact.Change>.makeStream()
        defer { source.finish() }
        try open(["index.html": Data("<body>Notifications</body>".utf8)], changes: changes)
        try await wait()
        _ = try await evaluate("(window.updates=[],clubhouse.data.subscribe(e=>updates.push(e.revision)))")
        source.yield(try fixture.change("orbit", action: .cleared))
        source.yield(try fixture.change("tides", action: .published))
        let (_, first) = try fixture.request(.data(id: "tides", operation: .set("key", .integer(1))))
        source.yield(try XCTUnwrap(first))
        source.yield(try fixture.change("tides", action: .cleared))
        try await wait("updates.length === 2")
        let updates = try await evaluate("JSON.stringify(updates)")
        XCTAssertEqual(updates, "[1,2]")
        source.yield(try fixture.change("orbit", action: .deleted))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(owner?.retired, false)
        source.yield(try fixture.change("tides", action: .deleted))
        for _ in 0..<50 where owner?.retired == false { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(owner?.retired, true)
    }

    func testOnlyStaticExecutableBlocksGrantHashes() async throws {
        let page = """
        <!doctype html>
        <!-- <script>window.commentRan=true</script> -->
        <script type="application/json">window.dataRan=true</script>
        <script type="text/javascript ; charset=utf-8">window.classicRan=true</script>
        <script src="./app.js">window.sourceRan=true</script>
        <style type="text/css">body{margin:17px}</style>
        <script type="module">
        window.moduleRan = true;
        </script>
        """
        try open(["index.html": Data(page.replacingOccurrences(of: "\n", with: "\r\n").utf8),
                  "app.js": Data("window.assetRan=true".utf8)])
        try await wait("window.assetRan && window.moduleRan")
        let csp = try XCTUnwrap(owner?.csp)
        // Two script hashes, plus the same style hash on style-src and style-src-elem.
        XCTAssertEqual(csp.components(separatedBy: "'sha256-").count - 1, 4)
        let margin = try await evaluate("getComputedStyle(document.body).margin")
        XCTAssertEqual(margin, "17px")
    }

    func testNetworkAndStorageLockdownAndStaticHashCSP() async throws {
        let trap = try CompanionHTMLNetworkTrap()
        try await trap.start()
        defer { trap.close() }
        let source = #"""
        <!doctype html><html><head><meta charset="utf-8">
        <style>body { color:rgb(4,5,6) }</style>
        <link rel="stylesheet" href="\#(trap.http)/styles">
        <script src="\#(trap.http)/script"></script>
        </head><body style="padding:11px" onload="window.inlineEventRan=true">
        <img src="\#(trap.http)/image">
        <iframe src="\#(trap.http)/frame"></iframe>
        <script>
        window.staticAllowed=true;
        const injected=document.createElement('script');
        injected.textContent="window.injected=true";document.body.appendChild(injected);
        try{eval("window.evalRan=true")}catch{}
        try{document.cookie='probe=private'}catch{}
        try{localStorage.setItem('probe','1')}catch{}
        try{navigator.sendBeacon('\#(trap.http)/beacon','probe')}catch{}
        try{new WebSocket('\#(trap.socket)/socket')}catch{}
        try{new RTCPeerConnection({iceServers:[{urls:'\#(trap.stun)'}]})}catch{}
        try{new Worker('\#(trap.http)/worker')}catch{}
        fetch('\#(trap.http)/fetch').then(()=>window.remote=true).catch(()=>window.remote=false);
        fetch('clubhouse-artifact://different.invalid/index.html').then(()=>window.escape=true).catch(()=>window.escape=false);
        </script></body></html>
        """#
        try open(["index.html": Data(source.utf8)])
        try await wait("window.remote === false && window.escape === false")
        let result = try await evaluate("[window.staticAllowed,!!window.injected,!!window.evalRan,!!window.inlineEventRan,getComputedStyle(document.body).color,getComputedStyle(document.body).padding].join('|')")
        XCTAssertEqual(result, "true|false|false|false|rgb(4, 5, 6)|11px")
        let denied = try await evaluate(#"""
            ['WebSocket','WebTransport','EventSource','RTCPeerConnection','webkitRTCPeerConnection','RTCDataChannel',
             'Worker','SharedWorker','BroadcastChannel','ShadowRealm','localStorage','sessionStorage','indexedDB','caches']
             .filter(n=>typeof window[n]!=='undefined')
             .concat(['sendBeacon','getUserMedia','registerProtocolHandler','serviceWorker','storage','locks','mediaDevices']
             .filter(n=>navigator[n]!==undefined||Navigator.prototype[n]!==undefined))
             .concat(['cookie'].filter(n=>document[n]!==undefined || Document.prototype[n]!==undefined)).join(',')
            """#)
        XCTAssertEqual(denied, "")
        _ = try await evaluate("location.assign('\(trap.http)/navigate')")
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(view?.url, owner?.policy.entryURL)
        XCTAssertTrue(links.isEmpty)
        XCTAssertGreaterThan(remoteRequests, 0)
        XCTAssertEqual(trap.snapshot.tcpConnections, 0)
        XCTAssertEqual(trap.snapshot.datagrams, 0)
    }

    func testNoCredentialsMetadataOrServerErrorExposureAndRetirement() async throws {
        let secret = "Bearer fixture-token Cookie=host-cookie https://host.invalid /Users/agent/private"
        try open(["index.html": Data("<body>Private</body>".utf8)], worksheet: { operation in
            if case .get("fail") = operation { throw AnnexTransportError.rejected(status: 500, code: nil, message: secret) }
            return .object(["value": .null, "exists": .bool(false), "revision": .integer(0), "dataRevision": .integer(0),
                            "clearGeneration": .integer(0), "token": .string(secret)])
        })
        try await wait()
        let web = try XCTUnwrap(view)
        let answer = try await web.callAsyncJavaScript("""
            const reply=await clubhouse.data.get('x');
            let error;
            try { await clubhouse.data.get('fail') } catch(e) {error=String(e)}
            const r=await fetch('./index.html');
            return JSON.stringify([location.href,document.referrer,document.cookie,reply,error,[...r.headers],performance.getEntriesByType('resource').map(e=>e.name)])
            """, contentWorld: .page)
        let text = try XCTUnwrap(answer as? String)
        for item in secret.split(separator: " ") { XCTAssertFalse(text.contains(item)) }
        XCTAssertTrue(text.contains("Worksheet unavailable"))
        XCTAssertTrue(text.contains("clubhouse-artifact://"))
        owner?.retire()
        XCTAssertTrue(web.navigationDelegate === CompanionHTMLSandbox.RetiredDelegate.shared)
        let blocked = try await web.callAsyncJavaScript("try {await clubhouse.data.get('x'); return false} catch {return true}", contentWorld: .page)
        XCTAssertEqual(blocked as? Bool, true)
    }

    private func observe(_ x: CGFloat, _ y: CGFloat) async throws -> CompanionArtifactAnchor {
        let count = anchors.count
        owner?.observe(CGPoint(x: x, y: y))
        for _ in 0..<80 where anchors.count == count { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(anchors.count, count + 1)
        return try XCTUnwrap(anchors.last)
    }

    func testAnchorObservationStaysInTheClientWorldAndIsBounded() async throws {
        let long = String(repeating: "tide ", count: 300)
        let page = """
        <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
        <style>body{margin:0} body>*{position:absolute;left:0;width:200px;height:40px;margin:0}</style>
        <h1 id="title" style="top:0">High tide</h1>
        <div style="top:50px"><span style="display:block;height:40px">Plain</span></div>
        <p data-id="long" style="top:100px;overflow:hidden">\(long)</p>
        <section id="code" style="top:150px"><script type="application/json">{"private":1}</script></section>
        <i id="\(String(repeating: "i", count: 400))" style="top:200px"></i>
        <b id="far" style="top:3000px">Far</b>
        <script>
        window.calls=0;
        document.elementFromPoint=()=>{calls++;return null};
        Document.prototype.elementFromPoint=()=>{calls++;return null};
        Element.prototype.getAttribute=function(){calls++;return 'spoofed'};
        Element.prototype.getBoundingClientRect=function(){calls++;return {x:1,y:1,width:1,height:1}};
        for(const name of ['click','touchstart','pointerdown'])addEventListener(name,()=>calls++,true);
        window.before=0;window.before=Object.getOwnPropertyNames(window).length;
        </script>
        """
        try await CompanionHTMLWebKitTestSupport.warmUpIfNeeded(in: self)
        try open(["index.html": Data(page.utf8)])
        let unmount = try await CompanionHTMLWebKitTestSupport.mount(XCTUnwrap(view), in: self)
        defer { unmount() }
        try await wait("window.before > 0")
        owner?.setCommenting(true, marks: true)

        let title = try await observe(20, 20)
        XCTAssertEqual(title.selector, "#title")
        XCTAssertEqual(title.textQuote, "High tide")
        XCTAssertEqual(title.rect, .init(x: 0, y: 0, width: 200, height: 40))
        let plain = try await observe(20, 70)
        XCTAssertTrue(plain.selector.contains(" > span:nth-child(1)"))
        XCTAssertEqual(plain.excerpt, "Plain")
        let quoted = try await observe(20, 110)
        XCTAssertEqual(quoted.textQuote.utf16.count, 512)
        let code = try await observe(20, 170)
        XCTAssertEqual(code.selector, "#code")
        XCTAssertEqual(code.textQuote, "")
        let unnamed = try await observe(20, 220)
        XCTAssertLessThanOrEqual(unnamed.selector.utf16.count, 512)
        XCTAssertFalse(unnamed.selector.contains("iiii"))
        // Nothing there, and outside the page: the point itself, with no quote.
        for (x, y) in [(300.0, 400.0), (-50.0, -50.0), (20.0, 90_000.0)] {
            let missing = try await observe(x, y)
            XCTAssertEqual(missing.textQuote, "")
            XCTAssertEqual(missing.selector, ":root")
            XCTAssertEqual(missing.rect.width, 0)
            XCTAssertTrue((0...8192).contains(missing.rect.x) && (0...8192).contains(missing.rect.y))
        }
        // A scrolled page still resolves the element under the document point.
        let web = try XCTUnwrap(view)
        // WebKit reports the page's height to the scroll view a little after it renders.
        for _ in 0..<100 where web.scrollView.contentSize.height <= 2500 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(web.scrollView.contentSize.height, 2500)
        web.scrollView.contentOffset.y = web.scrollView.contentSize.height - web.scrollView.bounds.height
        try await wait("window.scrollY > 2000")
        let far = try await observe(20, 3010)
        XCTAssertEqual(far.selector, "#far")
        // So does a zoomed one, panned away from the layout viewport's corner.
        web.scrollView.setZoomScale(2, animated: false)
        web.scrollView.contentOffset = CGPoint(x: 60, y: 10)
        try await wait("visualViewport.scale > 1.9 && visualViewport.pageTop < 60 && visualViewport.pageLeft > 20")
        let zoomed = try await observe(150, 70)
        XCTAssertEqual(zoomed.excerpt, "Plain")

        let untouched = try await evaluate("[calls, Object.getOwnPropertyNames(window).length - before, typeof webkit.messageHandlers.artifactNavigation].join('|')")
        XCTAssertEqual(untouched, "0|0|undefined")
        let leftovers = try await web.callAsyncJavaScript("return Object.getOwnPropertyNames(window).filter(n => /anchor|observ.*artifact|comment/i.test(n) && !/^(HTML|SVG|Comment)/.test(n)).join(',')",
                                                          contentWorld: .defaultClient)
        XCTAssertEqual(leftovers as? String, "")
        owner?.retire()
        owner?.observe(CGPoint(x: 20, y: 20))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(anchors.count, 10)
    }

    func testObservationFallsBackWhenThePageNeverAnswers() async throws {
        try open(["index.html": Data("<!doctype html><body>Busy</body><script>window.hang=()=>{const end=Date.now()+4000;while(Date.now()<end);}</script>".utf8)])
        try await wait()
        view?.evaluateJavaScript("setTimeout(hang,0)", completionHandler: nil)
        try await Task.sleep(for: .milliseconds(200))
        let anchor = try await observe(30, 40)
        XCTAssertEqual(anchor, .viewportPoint(x: 30, y: 40))
        // The late answer is dropped.
        try await Task.sleep(for: .seconds(4))
        XCTAssertEqual(anchors.count, 1)
    }

    func testCommentSurfaceComesAndGoesWithCommentMode() throws {
        try open(["index.html": Data("<body>Tap</body>".utf8)])
        let scroll = try XCTUnwrap(view).scrollView
        let before = scroll.subviews.count
        owner?.setCommenting(true, marks: false)
        owner?.setCommenting(true, marks: false)
        XCTAssertEqual(scroll.subviews.count, before + 1)
        owner?.setCommenting(false, marks: false)
        XCTAssertEqual(scroll.subviews.count, before)
        owner?.setCommenting(true, marks: false)
        owner?.retire()
        XCTAssertEqual(scroll.subviews.count, before)
        owner?.setCommenting(true, marks: false)
        XCTAssertEqual(scroll.subviews.count, before)
    }
}
