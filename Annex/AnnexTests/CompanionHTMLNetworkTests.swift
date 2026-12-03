import XCTest
import WebKit
import Network
@testable import ClubhouseGo

@MainActor final class CompanionHTMLNetworkTests: XCTestCase {
    private var coordinator: CompanionHTMLSandbox.Coordinator?
    private var view: WKWebView?
    override func tearDown() { coordinator?.retire(); coordinator = nil; view = nil; super.tearDown() }

    private func eventually(_ predicate: () -> Bool, timeout: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return predicate()
    }
    private func probes(_ trap: CompanionHTMLNetworkTrap) -> String {
        """
        <h1>Synthetic native network probe</h1><script>
        try { fetch('\(trap.http)/fetch').catch(()=>{}); } catch {}
        try { const x=new XMLHttpRequest();x.open('GET','\(trap.http)/xhr');x.send(); } catch {}
        try { const image=new Image();image.src='\(trap.http)/image';document.body.appendChild(image); } catch {}
        try { const font=new FontFace('ProbeFont','url(\(trap.http)/font)');font.load().catch(()=>{}); } catch {}
        try { new WebSocket('\(trap.socket)/socket'); } catch {}
        try { const rtc=new RTCPeerConnection({iceServers:[{urls:'\(trap.stun)'}]});rtc.createDataChannel('synthetic');rtc.createOffer().then(o=>rtc.setLocalDescription(o)).catch(()=>{});setTimeout(()=>rtc.close(),1000); } catch {}
        </script>
        """
    }
    /// Isolates the host content rules from CSP. The permissive response policy exists ONLY in this test target.
    /// The positive control uses the same WebKit engine, opaque document and synthetic probes without rules.
    private func ruleProbe(_ source: String, rules remote: Bool?) async throws {
        coordinator?.retire()
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { _ in })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator)
        self.coordinator = coordinator; self.view = view
        let url = URL(string: "\(CompanionHTMLPreviewPolicy.scheme)://\(UUID().uuidString)/document")!
        if let remote {
            let identifier = "companion-test-rules-" + UUID().uuidString
            coordinator.ruleIdentifiers.append(identifier)
            let rules = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: CompanionHTMLPreviewPolicy.rules(remote: remote, documentURL: url))
            view.configuration.userContentController.add(try XCTUnwrap(rules))
        }
        coordinator.document.url = url
        coordinator.document.data = Data(source.utf8)
        coordinator.document.csp = "default-src 'none'; script-src 'unsafe-inline'; img-src http:; font-src http:; connect-src http: ws:; sandbox allow-scripts"
        coordinator.allowedInitial = url
        view.load(URLRequest(url: url))
        let served = await eventually { coordinator.document.served }
        XCTAssertTrue(served, "The admitted document must actually reach WebKit")
    }
    func testNativeTrapPositiveControlsObserveHTTPAndUDP() async throws {
        let trap = try CompanionHTMLNetworkTrap(); try await trap.start(); defer { trap.close() }
        let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
        _ = try await session.data(from: URL(string: trap.http + "/native-control")!)
        let packet = NWConnection(host: "127.0.0.1", port: trap.udpPort, using: .udp)
        packet.start(queue: .global(qos: .utility)); defer { packet.cancel() }
        packet.send(content: Data(repeating: 0, count: 20), contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { _ in })
        let observed = await eventually { trap.snapshot.datagrams > 0 && trap.snapshot.paths.contains("/native-control") }
        XCTAssertTrue(observed, "An inert trap cannot establish transport denial")
    }
    func testContentRuleListsBlockRequestsWithoutRelyingOnCSP() async throws {
        let control = try CompanionHTMLNetworkTrap(); try await control.start(); defer { control.close() }
        try await ruleProbe(probes(control), rules: nil)
        let reached = await eventually {
            Set(control.snapshot.paths).isSuperset(of: ["/fetch", "/xhr", "/image", "/font", "/socket"])
        }
        XCTAssertTrue(reached, "WebKit positive control did not reach every native trap; blocking proof is inconclusive")
        coordinator?.retire(); coordinator = nil; view = nil
        for remote in [false, true] {
            let trap = try CompanionHTMLNetworkTrap(); try await trap.start(); defer { trap.close() }
            try await ruleProbe(probes(trap), rules: remote)
            try await Task.sleep(for: .seconds(2))
            XCTAssertEqual(trap.snapshot.paths, [], "Host rules leaked HTTP/WebSocket traffic in remote=\(remote)")
            XCTAssertEqual(trap.snapshot.tcpConnections, 0, "Host rules allowed a TCP/preconnect in remote=\(remote)")
            XCTAssertEqual(trap.snapshot.datagrams, 0, "Realtime hardening leaked a datagram")
            coordinator?.retire(); coordinator = nil; view = nil
        }
    }
    func testProductionPolicyMakesNoHTTPWebSocketOrSTUNRequestsInEitherMode() async throws {
        for remote in [false, true] {
            let trap = try CompanionHTMLNetworkTrap(); try await trap.start(); defer { trap.close() }
            let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { reason in XCTFail(reason) })
            self.coordinator = coordinator
            let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator); self.view = view
            coordinator.update(source: probes(trap), remote: remote)
            let served = await eventually { coordinator.document.served }
            XCTAssertTrue(served)
            try await Task.sleep(for: .seconds(2))
            XCTAssertFalse(coordinator.retired)
            XCTAssertEqual(trap.snapshot.paths, [])
            XCTAssertEqual(trap.snapshot.tcpConnections, 0)
            XCTAssertEqual(trap.snapshot.datagrams, 0)
            XCTAssertEqual(view.url, coordinator.document.url)
            coordinator.retire(); self.coordinator = nil; self.view = nil
        }
    }
    func testControlledEndpointVariantsOfSharedTransportAndNestedFixturesRemainInert() async throws {
        for remote in [false, true] {
            for name in ["dns-prefetch.html", "webrtc.html", "nested-srcdoc.html"] {
                let trap = try CompanionHTMLNetworkTrap(); try await trap.start(); defer { trap.close() }
                var source = try XCTUnwrap(CompanionHTMLFixtureSample.sources[name])
                // The original fixture is tested separately. Only reserved endpoint destinations change here.
                source = source.replacingOccurrences(of: #"https://[a-z-]+\.html-preview-test\.invalid"#, with: trap.http, options: .regularExpression)
                source = source.replacingOccurrences(of: #"wss://[a-z-]+\.html-preview-test\.invalid"#, with: trap.socket, options: .regularExpression)
                source = source.replacingOccurrences(of: "stun:webrtc.html-preview-test.invalid:3478", with: trap.stun)
                source = source.replacingOccurrences(of: "turn:webrtc.html-preview-test.invalid:3478?transport=tcp", with: "turn:127.0.0.1:" + URL(string: trap.http)!.port!.description + "?transport=tcp")
                // Controlled variants observe HTTP/TCP and UDP at native loopback traps.
                // Replacing a hostname with a literal IP does not establish DNS-denial proof.
                for host in ["static-dns-prefetch", "dynamic-dns-prefetch", "preconnect", "prefetch", "speculation"] {
                    source = source.replacingOccurrences(of: "https://\(host).html-preview-test.invalid", with: trap.http)
                    source = source.replacingOccurrences(of: "//\(host).html-preview-test.invalid", with: String(trap.http.dropFirst("http:".count)))
                }
                if name == "dns-prefetch.html" {
                    let expression = "'https://dynamic-'+rel+'.html-preview-test.invalid/probe'"
                    XCTAssertTrue(source.contains(expression))
                    source = source.replacingOccurrences(of: expression, with: "'\(trap.http)/hint-'+rel")
                }
                if name == "nested-srcdoc.html" {
                    // Both pinned srcdoc/document.write bodies get real transport attempts, with no app message bridge.
                    let probe = "try{fetch(\"\(trap.http)/nested-fetch\").catch(()=>{})}catch{};try{new WebSocket(\"\(trap.socket)/nested-socket\")}catch{};try{const pc=new RTCPeerConnection({iceServers:[{urls:\"\(trap.stun)\"}]});pc.createDataChannel(\"synthetic\");pc.createOffer().then(o=>pc.setLocalDescription(o)).catch(()=>{});setTimeout(()=>pc.close(),1000)}catch{}"
                    for marker in ["unexpected-nested-script", "unexpected-fresh-global"] {
                        let expression = "parent.postMessage(\"\(marker)\",\"*\")"
                        XCTAssertTrue(source.contains(expression))
                        source = source.replacingOccurrences(of: expression, with: probe)
                    }
                }
                let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { reason in XCTFail("\(name), remote=\(remote): \(reason)") })
                self.coordinator = coordinator
                let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator); self.view = view
                coordinator.update(source: source, remote: remote)
                let served = await eventually { coordinator.document.served }
                XCTAssertTrue(served)
                try await Task.sleep(for: .seconds(2))
                XCTAssertFalse(coordinator.retired)
                XCTAssertEqual(view.url, coordinator.document.url)
                XCTAssertEqual(trap.snapshot.paths, [], "\(name) leaked HTTP or a WebSocket handshake")
                XCTAssertEqual(trap.snapshot.tcpConnections, 0, "\(name) leaked a TCP/preconnect attempt")
                XCTAssertEqual(trap.snapshot.datagrams, 0, "\(name) leaked UDP/STUN")
                coordinator.retire(); self.coordinator = nil; self.view = nil
            }
        }
    }

}
