import XCTest
import WebKit
import Network
@testable import ClubhouseGo

@MainActor final class CompanionHTMLNetworkTests: XCTestCase {
    private var coordinator: CompanionHTMLSandbox.Coordinator?
    private var view: WKWebView?
    private var loadProbe: CompanionHTMLNativeLoadProbe?
    private var unmountView: (@MainActor () -> Void)?

    override func setUp() async throws {
        try await super.setUp()
        try await CompanionHTMLWebKitTestSupport.warmUpIfNeeded(in: self)
    }

    override func tearDown() {
        unmountActiveWebView()
        super.tearDown()
    }

    private func unmountActiveWebView() {
        coordinator?.retire(); coordinator = nil
        loadProbe = nil
        unmountView?(); unmountView = nil
        view = nil
    }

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
    private func ruleProbe(_ source: String, rules remote: Bool?, servingTimeout: TimeInterval = 15) async throws {
        unmountActiveWebView()
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { reason in
            XCTFail("Unexpected rule-probe retirement: \(reason)")
        })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator)
        self.coordinator = coordinator; self.view = view
        self.unmountView = try await CompanionHTMLWebKitTestSupport.mount(view, in: self)
        let url = URL(string: "\(CompanionHTMLPreviewPolicy.scheme)://\(UUID().uuidString)/document")!
        if let remote {
            let identifier = "companion-test-rules-" + UUID().uuidString
            coordinator.ruleIdentifiers.append(identifier)
            let rules = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: CompanionHTMLPreviewPolicy.rules(remote: remote, documentURL: url))
            view.configuration.userContentController.add(try XCTUnwrap(rules))
        }
        try await loadRuleProbe(source, url: url, view: view, coordinator: coordinator, servingTimeout: servingTimeout)
    }
    private func loadRuleProbe(_ source: String, url: URL, view: WKWebView, coordinator: CompanionHTMLSandbox.Coordinator,
                               servingTimeout: TimeInterval) async throws {
        // Match update()'s navigation generation when reusing the fixed positive-control guest.
        // A pending heartbeat from the warm-up document must not retire its replacement document.
        coordinator.generation = UUID()
        coordinator.watchdog?.cancel(); coordinator.heartbeat?.cancel()
        coordinator.document.served = false
        coordinator.document.url = url
        coordinator.document.data = Data(source.utf8)
        coordinator.document.csp = "default-src 'none'; script-src 'unsafe-inline'; img-src http:; font-src http:; connect-src http: ws:; sandbox allow-scripts"
        coordinator.allowedInitial = url
        let loadProbe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator)
        self.loadProbe = loadProbe
        view.load(URLRequest(url: url))
        try await loadProbe.waitForFinish(timeout: .seconds(servingTimeout))
        let served = coordinator.document.served
        XCTAssertTrue(served, "The admitted document must actually reach WebKit")
        guard served else { throw URLError(.timedOut) }
    }
    private func requireActiveRuleProbe(file: StaticString = #filePath, line: UInt = #line) -> Bool {
        guard let coordinator, !coordinator.retired else {
            XCTFail("Inactive rule-probe cannot establish host-rule denial", file: file, line: line)
            return false
        }
        return true
    }
    func testRuleProbeRejectsProcessLossAfterNativeFinish() async throws {
        try await ruleProbe("<p>Synthetic retirement fault control</p>", rules: false)
        let coordinator = try XCTUnwrap(self.coordinator), view = try XCTUnwrap(self.view)
        XCTAssertEqual(loadProbe?.finishCount, 1)
        XCTAssertTrue(requireActiveRuleProbe())

        // Only these synchronous, deliberately injected failures are expected.
        // Readiness failures and the real transport-denial matrix remain ordinary failures.
        let stopped = XCTExpectedFailure.Options()
        stopped.isStrict = true
        stopped.issueMatcher = { $0.type == .assertionFailure && $0.compactDescription.contains("Unexpected rule-probe retirement:") }
        XCTExpectFailure("Native process loss must fail the rule-probe stop callback", options: stopped) {
            coordinator.webViewWebContentProcessDidTerminate(view)
        }
        XCTAssertTrue(coordinator.retired)
        let inactive = XCTExpectedFailure.Options()
        inactive.isStrict = true
        inactive.issueMatcher = { $0.type == .assertionFailure && $0.compactDescription.contains("Inactive rule-probe cannot establish host-rule denial") }
        var accepted = true
        XCTExpectFailure("A stopped guest must fail the same end-of-window denial fence", options: inactive) {
            accepted = requireActiveRuleProbe()
        }
        XCTAssertFalse(accepted)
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
        // The CI failure followed the bounded memory fixture, while WebKit was starting new processes.
        // Listener readiness and a served document do not prove that WebContent and Networking can issue requests.
        // Warm this SAME guest with a native-observed loopback fetch before starting the five-route control.
        let positiveBudget: TimeInterval = 15
        let warmupStart = Date()
        try await ruleProbe("<script>fetch('\(control.http)/warmup').catch(()=>{});</script>", rules: nil, servingTimeout: positiveBudget)
        let warmed = await eventually({ control.snapshot.paths.contains("/warmup") && self.view?.isLoading == false }, timeout: positiveBudget)
        recordPositiveControl(control, phase: "warmup", elapsed: Date().timeIntervalSince(warmupStart))
        guard warmed else {
            XCTFail("WebKit native warm-up is inconclusive; observed paths: \(control.snapshot.paths.sorted()). No denial claim is allowed.")
            return
        }
        let positiveStart = Date()
        let positiveView = try XCTUnwrap(self.view), positiveCoordinator = try XCTUnwrap(self.coordinator)
        let url = URL(string: "\(CompanionHTMLPreviewPolicy.scheme)://\(UUID().uuidString)/document")!
        try await loadRuleProbe(probes(control), url: url, view: positiveView, coordinator: positiveCoordinator, servingTimeout: positiveBudget)
        let expected = Set(["/fetch", "/xhr", "/image", "/font", "/socket"])
        let reached = await eventually({ Set(control.snapshot.paths).isSuperset(of: expected) }, timeout: positiveBudget)
        recordPositiveControl(control, phase: "five-route control", elapsed: Date().timeIntervalSince(positiveStart))
        XCTAssertTrue(reached, "WebKit positive control did not reach every native trap; blocking proof is inconclusive. Missing: \(expected.subtracting(control.snapshot.paths).sorted()); observed: \(control.snapshot.paths.sorted())")
        guard reached else { return }
        unmountActiveWebView()
        for remote in [false, true] {
            let trap = try CompanionHTMLNetworkTrap(); try await trap.start(); defer { trap.close() }
            try await ruleProbe(probes(trap), rules: remote)
            try await Task.sleep(for: .seconds(2))
            guard requireActiveRuleProbe() else { return }
            XCTAssertEqual(trap.snapshot.paths, [], "Host rules leaked HTTP/WebSocket traffic in remote=\(remote)")
            XCTAssertEqual(trap.snapshot.tcpConnections, 0, "Host rules allowed a TCP/preconnect in remote=\(remote)")
            XCTAssertEqual(trap.snapshot.datagrams, 0, "Realtime hardening leaked a datagram")
            unmountActiveWebView()
        }
    }
    private func recordPositiveControl(_ trap: CompanionHTMLNetworkTrap, phase: String, elapsed: TimeInterval) {
        let snapshot = trap.snapshot
        let receipt = XCTAttachment(string: "phase=\(phase); seconds=\(elapsed); nativePaths=\(snapshot.paths.sorted()); TCP=\(snapshot.tcpConnections); UDP=\(snapshot.datagrams); documentServed=\(coordinator?.document.served == true); loading=\(String(describing: view?.isLoading)); retired=\(coordinator?.retired == true)")
        receipt.name = "Native positive-control readiness: " + phase
        receipt.lifetime = .keepAlways; add(receipt)
    }
    func testProductionPolicyMakesNoHTTPWebSocketOrSTUNRequestsInEitherMode() async throws {
        for remote in [false, true] {
            let trap = try CompanionHTMLNetworkTrap(); try await trap.start(); defer { trap.close() }
            unmountActiveWebView()
            let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { reason in XCTFail(reason) })
            self.coordinator = coordinator
            let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator); self.view = view
            self.unmountView = try await CompanionHTMLWebKitTestSupport.mount(view, in: self)
            let loadProbe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator); self.loadProbe = loadProbe
            coordinator.update(source: probes(trap), remote: remote)
            try await loadProbe.waitForFinish()
            let served = coordinator.document.served
            XCTAssertTrue(served)
            try await Task.sleep(for: .seconds(2))
            XCTAssertFalse(coordinator.retired)
            XCTAssertEqual(loadProbe.finishCount, 1)
            XCTAssertEqual(trap.snapshot.paths, [])
            XCTAssertEqual(trap.snapshot.tcpConnections, 0)
            XCTAssertEqual(trap.snapshot.datagrams, 0)
            XCTAssertEqual(view.url, coordinator.document.url)
            unmountActiveWebView()
        }
    }
    func testControlledEndpointVariantsOfSharedTransportAndNestedFixturesRemainInert() async throws {
        for remote in [false, true] {
            for name in ["dns-prefetch.html", "webrtc.html", "nested-srcdoc.html"] {
                let trap = try CompanionHTMLNetworkTrap(); try await trap.start(); defer { trap.close() }
                var source = try XCTUnwrap(CompanionHTMLTestFixtures.sources[name])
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
                unmountActiveWebView()
                let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { reason in XCTFail("\(name), remote=\(remote): \(reason)") })
                self.coordinator = coordinator
                let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator); self.view = view
                self.unmountView = try await CompanionHTMLWebKitTestSupport.mount(view, in: self)
                let loadProbe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator); self.loadProbe = loadProbe
                coordinator.update(source: source, remote: remote)
                try await loadProbe.waitForFinish()
                let served = coordinator.document.served
                XCTAssertTrue(served)
                try await Task.sleep(for: .seconds(2))
                XCTAssertFalse(coordinator.retired)
                XCTAssertEqual(loadProbe.finishCount, 1)
                XCTAssertEqual(view.url, coordinator.document.url)
                XCTAssertEqual(trap.snapshot.paths, [], "\(name) leaked HTTP or a WebSocket handshake")
                XCTAssertEqual(trap.snapshot.tcpConnections, 0, "\(name) leaked a TCP/preconnect attempt")
                XCTAssertEqual(trap.snapshot.datagrams, 0, "\(name) leaked UDP/STUN")
                unmountActiveWebView()
            }
        }
    }

}
