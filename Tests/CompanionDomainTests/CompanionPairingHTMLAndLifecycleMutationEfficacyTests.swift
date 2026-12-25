import Foundation
import AnnexTestSupport
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@Suite struct CompanionPairingHTMLAndLifecycleMutationEfficacyTests {

    // MARK: - CompanionHTMLPreviewPolicy

    @Test func htmlSourceBudgetAllowsExact512KiBAndRejectsOneByteOverWithLimitError() throws {
        #expect(CompanionHTMLPreviewPolicy.maximumSourceBytes == 512 * 1024)
        let exact = String(repeating: "a", count: 512 * 1024)
        let rendered = try CompanionHTMLPreviewPolicy.document(exact)
        #expect(rendered.suffix(exact.utf8.count) == Data(exact.utf8))

        let oversized = String(repeating: "a", count: 512 * 1024 + 1)
        do {
            _ = try CompanionHTMLPreviewPolicy.document(oversized)
            Issue.record("Expected CompanionStructuredPreviewError.limit for 512 KiB + 1 byte")
        } catch CompanionStructuredPreviewError.limit {
            // Expected limit error.
        }
    }

    @Test func htmlPreviewSchemeAndDebugFeatureGateStayLockedDown() throws {
        #expect(CompanionHTMLPreviewPolicy.scheme == "clubhouse-html-preview")
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        let expected = args.contains("--companion-preview") && args.contains("--companion-preview-html-sandbox")
        #expect(CompanionHTMLPreviewPolicy.enabled == expected)
        #expect(!CompanionHTMLPreviewPolicy.enabled)
        #else
        #expect(CompanionHTMLPreviewPolicy.enabled)
        #endif

        let url = try #require(URL(string: "\(CompanionHTMLPreviewPolicy.scheme)://isolated/doc"))
        let rulesData = Data(try CompanionHTMLPreviewPolicy.rules(documentURL: url).utf8)
        let rules = try #require(JSONSerialization.jsonObject(with: rulesData) as? [[String: Any]])
        let allowTrigger = try #require(rules[1]["trigger"] as? [String: Any])
        let allowAction = try #require(rules[1]["action"] as? [String: Any])
        let allowPattern = try #require(allowTrigger["url-filter"] as? String)
        #expect(allowAction["type"] as? String == "ignore-previous-rules")
        let regex = try NSRegularExpression(pattern: allowPattern)
        func matches(_ candidate: String) -> Bool {
            regex.firstMatch(in: candidate, range: NSRange(candidate.startIndex..., in: candidate)) != nil
        }
        #expect(matches("clubhouse-html-preview://isolated/doc"))
        #expect(!matches("http://isolated/doc"))
        #expect(!matches("https://isolated/doc"))
    }

    @Test func htmlCSPDeclaresDefaultDenyChildDenyAndEmbeddedDataBlobAllowances() {
        let directives = Set(
            CompanionHTMLPreviewPolicy.csp
                .split(separator: ";")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        )
        #expect(directives.contains("default-src 'none'"))
        #expect(directives.contains("child-src 'none'"))
        #expect(directives.contains("img-src data: blob:"))
        #expect(directives.contains("font-src data: blob:"))
        #expect(directives.contains("media-src data: blob:"))
        #expect(directives.contains("connect-src 'none'"))
        #expect(directives.contains("frame-src 'none'"))
        #expect(directives.contains("worker-src 'none'"))
        #expect(directives.contains("object-src 'none'"))
        #expect(directives.contains("base-uri 'none'"))
        #expect(directives.contains("form-action 'none'"))
        #expect(directives.contains("sandbox allow-scripts"))
    }

    @Test func htmlContentRulesAllowOnlyAnchoredDataAndBlobEmbeddedMediaNeverHTTPS() throws {
        let url = try #require(URL(string: "clubhouse-html-preview://doc/index.html"))
        let rulesData = Data(try CompanionHTMLPreviewPolicy.rules(documentURL: url).utf8)
        let rules = try #require(JSONSerialization.jsonObject(with: rulesData) as? [[String: Any]])
        #expect(rules.count == 4)

        let embeddedRules = Array(rules.dropFirst(2))
        let filters = embeddedRules.compactMap { ($0["trigger"] as? [String: Any])?["url-filter"] as? String }
        #expect(filters == ["^data:", "^blob:"])
        for rule in embeddedRules {
            let trigger = try #require(rule["trigger"] as? [String: Any])
            let action = try #require(rule["action"] as? [String: Any])
            #expect(action["type"] as? String == "ignore-previous-rules")
            #expect(trigger["resource-type"] as? [String] == ["image", "font", "media"])
        }

        let dataRegex = try NSRegularExpression(pattern: filters[0])
        let blobRegex = try NSRegularExpression(pattern: filters[1])
        func matches(_ regex: NSRegularExpression, _ value: String) -> Bool {
            regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
        }
        #expect(matches(dataRegex, "data:image/png;base64,AA=="))
        #expect(!matches(dataRegex, "https://evil.invalid/data:image/png"))
        #expect(matches(blobRegex, "blob:null/1234-5678"))
        #expect(!matches(blobRegex, "https://evil.invalid/blob:1234"))
        #expect(!matches(dataRegex, "https://evil.invalid/img.png"))
        #expect(!matches(blobRegex, "https://evil.invalid/img.png"))
    }

    @Test func htmlDisableRealtimeScriptLocksDownWebRTCNavigatorAndNonConfigurableDescriptors() {
        let script = CompanionHTMLPreviewPolicy.disableRealtime
        for api in [
            "RTCPeerConnection",
            "webkitRTCPeerConnection",
            "mozRTCPeerConnection",
            "RTCDataChannel",
            "WebTransport",
            "Worker",
            "SharedWorker",
        ] {
            #expect(script.contains("'\(api)'"), "Expected disableRealtime to deny \(api)")
        }
        for navAPI in [
            "mediaDevices",
            "getUserMedia",
            "webkitGetUserMedia",
            "mozGetUserMedia",
            "getDisplayMedia",
            "sendBeacon",
        ] {
            #expect(script.contains("'\(navAPI)'"), "Expected disableRealtime to deny navigator.\(navAPI)")
        }
        #expect(script.contains("deny(navigator, name)"))
        #expect(script.contains("{value: undefined, writable: false, configurable: false}"))
        #expect(!script.contains("configurable: true"))
        #expect(!script.contains("writable: true"))
        #expect(script.contains("__clubhousePreviewRealtimeDisabled"))
    }

    @Test func htmlDocumentPrependsSandboxMetaAndHandlesDelimitersQuotesWhitespaceCaseAndLinks() throws {
        let expectedPrefix = "<!doctype html><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><style>img,canvas{max-width:100% !important}</style>"
        let minimal = String(decoding: try CompanionHTMLPreviewPolicy.document("<p>hello</p>"), as: UTF8.self)
        #expect(minimal == expectedPrefix + "<p>hello</p>")

        // Speculation rules must strip both body and closing </script> tag without leaking </script>.
        let spec = String(
            decoding: try CompanionHTMLPreviewPolicy.document(
                "<script type=\"speculationrules\">{\"prerender\":[{\"urls\":[\"https://bad.invalid\"]}]}</script><p>ok</p>"
            ),
            as: UTF8.self
        )
        #expect(spec == expectedPrefix + "<p>ok</p>")
        #expect(!spec.contains("</script>"))

        // Double-quoted '>' inside a stripped tag must not terminate the tag early.
        let doubleQuoted = String(
            decoding: try CompanionHTMLPreviewPolicy.document(
                "<base href=\"https://bad.invalid/a>b\" target=\"_top\"><p title=\"1 > 0\">safe</p>"
            ),
            as: UTF8.self
        )
        #expect(doubleQuoted == expectedPrefix + "<p title=\"1 > 0\">safe</p>")

        // Leading whitespace after '<' and uppercase tag names must still be blocked.
        let caseAndWS = String(
            decoding: try CompanionHTMLPreviewPolicy.document(
                "<  base href='https://ws.invalid/'><\tMETA HTTP-EQUIV='refresh' CONTENT='0;url=https://ws.invalid'><BASE HREF='https://upper.invalid/'><LINK REL='PRECONNECT' HREF='https://upper.invalid/'><SCRIPT TYPE='SPECULATIONRULES'>{\"prefetch\":[]}</SCRIPT><p>clean</p>"
            ),
            as: UTF8.self
        )
        #expect(caseAndWS == expectedPrefix + "<p>clean</p>")

        // Self-closing <script/> must not enter raw mode and allow a following <base> tag through.
        let selfClosing = String(
            decoding: try CompanionHTMLPreviewPolicy.document("<script/><base href='https://bad.invalid/'><p>after</p>"),
            as: UTF8.self
        )
        #expect(!selfClosing.contains("https://bad.invalid"))
        #expect(selfClosing == expectedPrefix + "<script/><p>after</p>")

        // Raw closing tags terminated by tab, LF, CR, FF, and slash must exit raw mode so following <base>/<meta> are stripped.
        let delimiters = "<script>1</script\t><base href='https://d1.invalid/'><style>a{}</style\n><meta http-equiv='refresh' content='0'><script>2</script\r><base href='https://d2.invalid/'><style>b{}</style\u{0C}><base href='https://d3.invalid/'><script>3</script/><base href='https://d4.invalid/'><p>end</p>"
        let renderedDelimiters = String(decoding: try CompanionHTMLPreviewPolicy.document(delimiters), as: UTF8.self)
        for bad in ["d1.invalid", "d2.invalid", "d3.invalid", "d4.invalid", "http-equiv"] {
            #expect(!renderedDelimiters.contains(bad), "Expected \(bad) to be stripped after delimited raw close")
        }
        #expect(renderedDelimiters.hasSuffix("<p>end</p>"))

        // Strip prefetch and prerender links while preserving benign non-speculative <link> elements.
        let links = "<link rel='prefetch' href='https://p1.invalid/'><link rel='prerender' href='https://p2.invalid/'><link rel='stylesheet' href='data:text/css,body{}'>"
        let renderedLinks = String(decoding: try CompanionHTMLPreviewPolicy.document(links), as: UTF8.self)
        #expect(!renderedLinks.contains("p1.invalid"))
        #expect(!renderedLinks.contains("p2.invalid"))
        #expect(renderedLinks == expectedPrefix + "<link rel='stylesheet' href='data:text/css,body{}'>")
    }

    // MARK: - CompanionPairingLink & CompanionPairingInvitation

    private let validID = "aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99"
    private let validCert = String(repeating: "ab", count: 32)

    private func pairingString(
        scheme: String = "clubhousego",
        host: String = "pair",
        query: String? = nil
    ) -> String {
        let q = query ?? "v=1&host=10.0.0.2&port=8443&id=\(validID)&cert=\(validCert)&pin=123456"
        return "\(scheme)://\(host)?\(q)"
    }

    @Test func pairingLinkNeedsUpdateMessageAndCaseInsensitiveHostCheck() throws {
        #expect(CompanionPairingLink.needsUpdateMessage == "Update Clubhouse Go to pair with this computer.")
        #expect(CompanionPairingLink.needsNewerApp(string: "clubhousego://PAIR?v=2"))
        let url = try #require(URL(string: "CLUBHOUSEGO://PAIR?v=3"))
        #expect(CompanionPairingLink.needsNewerApp(url: url))
        #expect(!CompanionPairingLink.needsNewerApp(string: "clubhousego://PAIR?v=1"))
    }

    @Test func pairingLinkNormalizesCaseWhitespaceColonCertEmptyHostsAndEmptyName() throws {
        let colonCert = stride(from: 0, to: 64, by: 2)
            .map { idx in
                let start = validCert.index(validCert.startIndex, offsetBy: idx)
                let end = validCert.index(start, offsetBy: 2)
                return String(validCert[start..<end]).uppercased()
            }
            .joined(separator: ":")

        let raw = "  \nCLUBHOUSEGO://PAIR?v=1&host=&host=10.0.0.2&host=&host=100.64.0.9&port=8443&id=\(validID.uppercased())&cert=\(colonCert)&pin=0042&name=\t\n "
        let parsed = try #require(CompanionPairingLink(string: raw))
        #expect(parsed.hosts == ["10.0.0.2", "100.64.0.9"])
        #expect(parsed.port == 8443)
        #expect(parsed.identity == validID)
        #expect(parsed.certificate == validCert)
        #expect(parsed.pin == "0042")
        #expect(parsed.name == nil)
    }

    @Test func pairingLinkRejectsInvalidHostPortPinCertAndIdentityFormats() {
        // Non-'pair' host must be rejected.
        #expect(CompanionPairingLink(string: pairingString(host: "open")) == nil)

        // Port 0 and out-of-range ports must be rejected.
        #expect(CompanionPairingLink(string: pairingString(query: "v=1&host=10.0.0.2&port=0&id=\(validID)&cert=\(validCert)&pin=1234")) == nil)
        #expect(CompanionPairingLink(string: pairingString(query: "v=1&host=10.0.0.2&port=65536&id=\(validID)&cert=\(validCert)&pin=1234")) == nil)

        // Empty pin must be rejected (guards against vacuous allSatisfy).
        #expect(CompanionPairingLink(string: pairingString(query: "v=1&host=10.0.0.2&port=8443&id=\(validID)&cert=\(validCert)&pin=")) == nil)

        // Empty-only host items must be rejected.
        #expect(CompanionPairingLink(string: pairingString(query: "v=1&host=&host=&port=8443&id=\(validID)&cert=\(validCert)&pin=1234")) == nil)

        // 64-char non-hex certificate must be rejected.
        let nonHexCert = String(repeating: "g", count: 64)
        #expect(CompanionPairingLink(string: pairingString(query: "v=1&host=10.0.0.2&port=8443&id=\(validID)&cert=\(nonHexCert)&pin=1234")) == nil)

        // Invalid identity fingerprints: wrong count, double/leading/trailing colons, wrong octet width, non-hex octets.
        let badIDs = [
            "not-an-identity",
            Array(repeating: "aa", count: 15).joined(separator: ":"),
            Array(repeating: "aa", count: 17).joined(separator: ":"),
            ":" + validID,
            validID + ":",
            "aa::bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99",
            "a:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99",
            "aaa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99",
            "zz:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99",
        ]
        for badID in badIDs {
            let url = pairingString(query: "v=1&host=10.0.0.2&port=8443&id=\(badID)&cert=\(validCert)&pin=1234")
            #expect(CompanionPairingLink(string: url) == nil, "Expected invalid identity \(badID) to be rejected")
        }
    }

    @Test func pairingNamesTrimNonEmptyDesktopLabelAndClearBlank() {
        let trimmed = CompanionPairingNames(deviceName: "Phone", desktopName: "  Studio Mac \n")
        #expect(trimmed.alias == "Phone")
        #expect(trimmed.desktopLabel == "Studio Mac")

        let blank = CompanionPairingNames(deviceName: "Phone", desktopName: " \t\n ")
        #expect(blank.desktopLabel == nil)
    }

    @Test func pairingInvitationCancellationRevokesCameraAndExternalAndReauthorizeRevokesPriorDecision() throws {
        let link = try #require(CompanionPairingLink(string: pairingString()))
        let trustedHost = try TrustedAnnexHost(
            endpoint: AnnexEndpoint.advertised(host: "10.0.0.2", port: 8443),
            verifiedHostID: link.identity,
            verifiedCertificatePin: AnnexCertificatePin(sha256: link.certificate)
        )

        // Cancelling a camera invitation must prevent pairing and revoke its active confirmation.
        var camera = CompanionPairingInvitation(link: link, origin: .camera)
        let firstCameraDecision = try camera.authorize()
        let secondCameraDecision = try camera.authorize()
        #expect(throws: AnnexTransportError.trustRequired) { try firstCameraDecision.check(trustedHost) }
        try secondCameraDecision.check(trustedHost)

        camera.cancel()
        #expect(camera.cancelled)
        #expect(!camera.canPair)
        #expect(camera.confirmation == nil)
        #expect(throws: AnnexTransportError.trustRequired) { try secondCameraDecision.check(trustedHost) }
        #expect(throws: AnnexTransportError.trustRequired) { try camera.authorize() }

        // Cancelling an external invitation clears comparisonConfirmed as well as confirmation.
        var external = CompanionPairingInvitation(link: link, origin: .externalLink)
        external.setComparison(true)
        #expect(external.comparisonConfirmed)
        let extDecision = try external.authorize()
        external.cancel()
        #expect(external.cancelled)
        #expect(!external.comparisonConfirmed)
        #expect(external.confirmation == nil)
        #expect(throws: AnnexTransportError.trustRequired) { try extDecision.check(trustedHost) }

        // An invitation whose hosts produce no valid advertised routes must fail authorize with trustRequired.
        var invalidRoutesLink = link
        invalidRoutesLink.hosts = ["bad host/path", "https://not-a-bare-host"]
        var invalidRoutesInvitation = CompanionPairingInvitation(link: invalidRoutesLink, origin: .camera)
        #expect(throws: AnnexTransportError.trustRequired) { try invalidRoutesInvitation.authorize() }
        #expect(invalidRoutesInvitation.confirmation == nil)
    }

    // MARK: - CompanionLifecycle

    @MainActor private final class Signal {
        nonisolated deinit {}
        private var fired = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func fire() {
            fired = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
        func wait() async {
            guard !fired else { return }
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    @MainActor private final class AsyncGate {
        nonisolated deinit {}
        private var released = false
        private let enteredSignal = Signal()
        private let exitedSignal = Signal()
        private var holdContinuation: CheckedContinuation<Void, Never>?

        func pass() async {
            enteredSignal.fire()
            if !released {
                await withCheckedContinuation { holdContinuation = $0 }
            }
            exitedSignal.fire()
        }
        func waitUntilEntered() async { await enteredSignal.wait() }
        func waitUntilExited() async { await exitedSignal.wait() }
        func release() {
            released = true
            holdContinuation?.resume()
            holdContinuation = nil
        }
    }

    @MainActor private final class RecordingBackgroundTasks: CompanionBackgroundTasking {
        nonisolated deinit {}
        var refuses = false
        private var next = 1
        private(set) var begun: [(id: Int, name: String)] = []
        private(set) var ended: [Int] = []
        var begunNames: [String] { begun.map(\.name) }
        var held: Set<Int> { Set(begun.map(\.id)).subtracting(ended) }
        var endedExactlyOnce: Bool { ended.count == Set(ended).count && Set(ended).isSubset(of: Set(begun.map(\.id))) }

        func begin(name: String, expiration: @escaping @MainActor @Sendable () -> Void) -> Int? {
            guard !refuses else { return nil }
            let id = next
            next += 1
            begun.append((id: id, name: name))
            return id
        }
        func end(_ id: Int) {
            ended.append(id)
        }
    }

    @Test @MainActor func lifecycleDefaultGraceDurationAndBackgroundTaskNamesAndNegativeGrace() async {
        #expect(CompanionLifecycle.defaultGraceDuration == .seconds(25))

        // Positive default grace duration uses "companion.grace" and expires at 25s, not 24s.
        let graceClock = AnnexManualClock()
        let graceTasks = RecordingBackgroundTasks()
        var graceEvents: [String] = []
        let graceLifecycle = CompanionLifecycle(
            backgroundTasks: graceTasks,
            graceDuration: CompanionLifecycle.defaultGraceDuration,
            clock: graceClock.clock,
            transition: { active in graceEvents.append(active ? "resume" : "suspend") },
            onGraceStart: { graceEvents.append("grace") },
            onWakeFromGrace: { graceEvents.append("wake") }
        )
        graceLifecycle.update(.background)
        #expect(graceTasks.begunNames == ["companion.grace"])
        await graceClock.waitForSleeper(due: .seconds(25))
        graceClock.advance(by: .seconds(24))
        graceLifecycle.update(.active)
        await graceLifecycle.settle()
        #expect(graceEvents == ["grace", "wake"])
        #expect(graceTasks.endedExactlyOnce && graceTasks.held.isEmpty)

        // Negative grace duration suspends immediately using "companion.suspend" without starting grace.
        let negClock = AnnexManualClock()
        let negTasks = RecordingBackgroundTasks()
        var negEvents: [String] = []
        let negLifecycle = CompanionLifecycle(
            backgroundTasks: negTasks,
            graceDuration: .seconds(-5),
            clock: negClock.clock,
            transition: { active in negEvents.append(active ? "resume" : "suspend") },
            onGraceStart: { negEvents.append("grace") }
        )
        negLifecycle.update(.background)
        await negLifecycle.settle()
        #expect(negTasks.begunNames == ["companion.suspend"])
        #expect(negEvents == ["suspend"])
        #expect(negClock.sleeperCount == 0)
        #expect(negTasks.endedExactlyOnce && negTasks.held.isEmpty)
    }

    @Test @MainActor func lifecycleGraceWindowWorksWithoutBackgroundTasksProvider() async {
        let clock = AnnexManualClock()
        var events: [String] = []
        let lifecycle = CompanionLifecycle(
            backgroundTasks: nil,
            graceDuration: .seconds(25),
            clock: clock.clock,
            transition: { active in events.append(active ? "resume" : "suspend") },
            onGraceStart: { events.append("grace") },
            onWakeFromGrace: { events.append("wake") }
        )

        lifecycle.update(.background)
        #expect(events == ["grace"])
        await clock.waitForSleeper(due: .seconds(25))
        clock.advance(by: .seconds(24))
        lifecycle.update(.active)
        await lifecycle.settle()
        #expect(events == ["grace", "wake"])

        lifecycle.update(.background)
        await clock.waitForSleeper(due: .seconds(25))
        clock.advance(by: .seconds(25))
        await lifecycle.settle()
        #expect(events == ["grace", "wake", "grace", "suspend"])
    }

    @Test @MainActor func cancelledResumeCompletingInsideGraceDoesNotMarkServiceUp() async {
        let clock = AnnexManualClock()
        let tasks = RecordingBackgroundTasks()
        let resumeGate = AsyncGate()
        var resumeCount = 0
        var wakeCount = 0
        let lifecycle = CompanionLifecycle(
            backgroundTasks: tasks,
            graceDuration: .seconds(25),
            clock: clock.clock,
            transition: { active in
                if active {
                    resumeCount += 1
                    if resumeCount == 1 {
                        await resumeGate.pass()
                    }
                }
            },
            onWakeFromGrace: { wakeCount += 1 }
        )

        // Drive service to .down first.
        lifecycle.update(.background)
        await clock.waitForSleeper(due: .seconds(25))
        clock.advance(by: .seconds(25))
        await lifecycle.settle()

        // Start resume #1 and hold it while entering grace.
        lifecycle.update(.active)
        await resumeGate.waitUntilEntered()
        lifecycle.update(.background)
        await clock.waitForSleeper(due: .seconds(25))

        // Let the cancelled resume #1 finish WHILE still inside the grace window.
        resumeGate.release()
        await resumeGate.waitUntilExited()
        await Task.yield()

        // Returning inside grace must still execute a full resume (not wakeFromGrace) because resume #1 was cancelled.
        lifecycle.update(.active)
        await lifecycle.settle()
        #expect(resumeCount == 2)
        #expect(wakeCount == 0)
        #expect(tasks.endedExactlyOnce && tasks.held.isEmpty)
    }

    @Test @MainActor func cancelledQueuedWakeDoesNotInvokeOnWakeFromGraceAfterPriorWakeFinishes() async {
        let clock = AnnexManualClock()
        let tasks = RecordingBackgroundTasks()
        let wakeGate = AsyncGate()
        var wakeCount = 0
        var suspendCount = 0
        let lifecycle = CompanionLifecycle(
            backgroundTasks: tasks,
            graceDuration: .seconds(25),
            clock: clock.clock,
            transition: { active in
                if !active { suspendCount += 1 }
            },
            onWakeFromGrace: {
                wakeCount += 1
                if wakeCount == 1 {
                    await wakeGate.pass()
                }
            }
        )

        // Start wake #1 and hold it.
        lifecycle.update(.background)
        lifecycle.update(.active)
        await wakeGate.waitUntilEntered()
        #expect(wakeCount == 1)

        // Enter grace #2, return (queues wake #2 awaiting wake #1), then leave again (cancels queued wake #2 and starts grace #3).
        lifecycle.update(.background)
        lifecycle.update(.active)
        lifecycle.update(.background)
        await clock.waitForSleeper(due: .seconds(25))

        // Release wake #1; cancelled wake #2 must exit without invoking onWakeFromGrace.
        wakeGate.release()
        await wakeGate.waitUntilExited()
        clock.advance(by: .seconds(25))
        await lifecycle.settle()

        #expect(wakeCount == 1)
        #expect(suspendCount == 1)
        #expect(tasks.endedExactlyOnce && tasks.held.isEmpty)
    }

    @Test @MainActor func settleContinuesWaitingAcrossChainedGraceWindows() async {
        let clock = AnnexManualClock()
        let tasks = RecordingBackgroundTasks()
        let settleEntered = Signal()
        var settleReturned = false
        var suspendCount = 0
        let lifecycle = CompanionLifecycle(
            backgroundTasks: tasks,
            graceDuration: .seconds(25),
            clock: clock.clock,
            transition: { active in
                if !active { suspendCount += 1 }
            }
        )

        lifecycle.update(.background)
        await clock.waitForSleeper(due: .seconds(25))

        let settled = Task { @MainActor in
            settleEntered.fire()
            await lifecycle.settle()
            settleReturned = true
        }
        await settleEntered.wait()
        await Task.yield()
        #expect(!settleReturned)

        // Cancel grace #1 via foreground and immediately re-enter background to start grace #2.
        lifecycle.update(.active)
        lifecycle.update(.background)
        await clock.waitForSleeper(due: .seconds(25))
        for _ in 0..<5 { await Task.yield() }

        #expect(!settleReturned, "settle() must loop while a replacement grace window is active")
        #expect(suspendCount == 0)

        clock.advance(by: .seconds(25))
        await settled.value
        #expect(settleReturned)
        #expect(suspendCount == 1)
        #expect(tasks.endedExactlyOnce && tasks.held.isEmpty)
    }
}
