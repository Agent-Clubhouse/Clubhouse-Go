import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Disclosure v2 and start compatibility with the desktop broker (588ce820). Synthetic values only.
@MainActor private struct DisclosureHarness {
    let broker = CompanionMockVoiceBroker()
    let audio = CompanionMockVoiceAudio()
    let path = CompanionMockVoicePath()
    let disclosure: CompanionMemoryVoiceDisclosure
    let controller: CompanionVoiceController
    final class Peers { var all: [CompanionMockVoicePeer] = [] }
    let peers = Peers()

    /// `accepted`: the version this phone stored earlier (0 = never, 1 = the old notice).
    init(accepted: Int, makeID: (@MainActor () -> String)? = nil) {
        disclosure = CompanionMemoryVoiceDisclosure(acceptedVersion: accepted)
        let peers = peers
        let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
        if let makeID {
            controller = CompanionVoiceController(broker: broker, makePeer: { let p = CompanionMockVoicePeer(); peers.all.append(p); return p },
                audio: audio, pathMonitor: path, disclosure: disclosure, clock: clock.clock, makeID: makeID)
        } else {
            controller = CompanionVoiceController(broker: broker, makePeer: { let p = CompanionMockVoicePeer(); peers.all.append(p); return p },
                audio: audio, pathMonitor: path, disclosure: disclosure, clock: clock.clock)
        }
    }
    func start() async { await controller.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi") }
    /// Nothing that could capture or reach the voice service happened.
    var untouched: Bool { audio.permissionRequests == 0 && !audio.active && peers.all.isEmpty && broker.starts.isEmpty }
}

@Suite @MainActor struct CompanionVoiceDisclosureV2Tests {
    @Test func theAppShowsAndSendsVersionTwo() {
        #expect(CompanionVoiceController.disclosureVersion == 2)
    }

    /// A stored v1 (or no) acceptance never counts: notice first, nothing captured or sent until the tap; then exactly 2.
    @Test(arguments: [0, 1])
    func staleAcceptanceShowsTheNoticeAndSendsNothingBeforeTheTap(accepted: Int) async {
        let h = DisclosureHarness(accepted: accepted)
        await h.start()
        #expect(h.controller.phase == .disclosure)
        #expect(h.untouched, "Zero mic, capture, SDP or POST before the tap")
        #expect(h.disclosure.acceptedVersion == accepted, "Showing the notice records nothing")
        await h.controller.acceptDisclosure()
        #expect(h.disclosure.acceptedVersion == 2)
        #expect(h.controller.phase == .live)
        #expect(h.broker.starts.map(\.disclosureVersion) == [2])
        #expect(h.broker.requirementReads == 1)
    }

    @Test func anAcceptedV2StartsAfterTheRequirementRead() async {
        let h = DisclosureHarness(accepted: 2)
        await h.start()
        #expect(h.controller.phase == .live)
        #expect(h.broker.requirementReads == 1)
        #expect(h.broker.starts.map(\.disclosureVersion) == [2])
    }

    /// The computer asks for a newer notice than this app has, a different voice service, an older notice, or the
    /// requirement can't be read: a readable state, no notice, and zero mic, SDP or POST, whatever was accepted.
    @Test(arguments: [(3, "GPT-Live", CompanionVoiceFailure.updateApp), (2, "Azure Voice", .providerUnsupported),
                      (2, "", .providerUnsupported), (1, "GPT-Live", .updateDesktop)])
    func anUnsupportedRequirementStartsNothing(version: Int, provider: String, expected: CompanionVoiceFailure) async {
        for accepted in [0, 2] {
            let h = DisclosureHarness(accepted: accepted)
            h.broker.requiredVersionValue = version
            h.broker.providerValue = provider
            await h.start()
            #expect(h.controller.phase == .failed(expected))
            #expect(h.untouched)
            #expect(h.disclosure.acceptedVersion == accepted)
            #expect(!expected.message.isEmpty)
        }
    }

    @Test(arguments: [CompanionVoiceFailure.requirementUnreadable, .network, .unknown(code: "x"), .notPaired, .updateDesktop])
    func anUnreadableRequirementFailsClosed(failure: CompanionVoiceFailure) async {
        let h = DisclosureHarness(accepted: 2)
        h.broker.requiredVersion = .fail(failure)
        await h.start()
        let expected: CompanionVoiceFailure = (failure == .notPaired || failure == .updateDesktop) ? failure : .requirementUnreadable
        #expect(h.controller.phase == .failed(expected))
        #expect(h.untouched)
    }

    /// 412: media and transcript released, acceptance cleared, the notice again. No POST until a fresh tap, and that
    /// tap reads the requirement again first. A new attempt id each time.
    @Test func disclosureRequiredReleasesMediaAndNeverLoops() async {
        let h = DisclosureHarness(accepted: 2)
        h.broker.startResults = [.fail(.disclosureRequired)]
        await h.start()
        #expect(h.controller.phase == .disclosure)
        #expect(h.disclosure.acceptedVersion == 0)
        #expect(!h.audio.active && h.peers.all.allSatisfy(\.closed) && !h.path.running)
        #expect(h.controller.lines.isEmpty)
        #expect(h.broker.starts.count == 1)
        for _ in 0..<20 { await Task.yield() }
        #expect(h.broker.starts.count == 1, "No automatic POST")
        // The computer moved on to a newer notice meanwhile: the tap reads it and starts nothing.
        h.broker.requiredVersionValue = 3
        await h.controller.acceptDisclosure()
        #expect(h.controller.phase == .failed(.updateApp))
        #expect(h.broker.starts.count == 1)
        #expect(h.broker.requirementReads == 2)
        #expect(h.disclosure.acceptedVersion == 0, "A refused notice is never recorded as accepted")
    }

    @Test func disclosureRequiredThenAFreshTapStartsWithANewAttemptID() async {
        var n = 0
        let h = DisclosureHarness(accepted: 2, makeID: { n += 1; return "attempt-id-0000-\(n)" })
        h.broker.startResults = [.fail(.disclosureRequired)]
        await h.start()
        await h.controller.acceptDisclosure()
        #expect(h.controller.phase == .live)
        #expect(h.broker.starts.map(\.clientSessionID) == ["attempt-id-0000-1", "attempt-id-0000-2"])
        #expect(h.broker.requirementReads == 2)
    }

    /// The production attempt id: the desktop's pattern, and never reused across a refused start, a retry or a resume.
    @Test func productionAttemptIDsMatchThePatternAndAreFresh() async throws {
        let h = DisclosureHarness(accepted: 2)
        h.broker.startResults = [.fail(.startFailed)]
        await h.start()
        #expect(h.controller.phase == .failed(.startFailed))
        await h.controller.retry()
        #expect(h.controller.phase == .live)
        let ids = h.broker.starts.map(\.clientSessionID)
        #expect(ids.count == 2 && Set(ids).count == 2)
        let pattern = try Regex("^[A-Za-z0-9_-]{16,64}$")
        #expect(ids.allSatisfy { $0.wholeMatch(of: pattern) != nil })
    }

    /// busy and auth refusals: a readable state, one POST, no fresh retry and no Retry button.
    @Test(arguments: [CompanionVoiceFailure.busy, .notPaired, .notAllowed, .voiceOff, .dispatcherOff, .keyMissing, .requestRejected])
    func terminalRefusalsDoNotRetry(failure: CompanionVoiceFailure) async {
        let h = DisclosureHarness(accepted: 2)
        h.broker.startResults = [.fail(failure)]
        await h.start()
        for _ in 0..<20 { await Task.yield() }
        #expect(h.controller.phase == .failed(failure))
        #expect(h.broker.starts.count == 1)
        #expect(!h.audio.active)
    }

    @Test func aDeniedMicrophoneOrBackgroundSendsNothing() async {
        let denied = DisclosureHarness(accepted: 2)
        denied.audio.microphoneAllowed = false
        await denied.start()
        #expect(denied.controller.phase == .failed(.microphoneDenied))
        #expect(denied.broker.starts.isEmpty && denied.peers.all.isEmpty)

        let background = DisclosureHarness(accepted: 0)
        await background.start()
        background.controller.sceneBackgrounded()
        #expect(background.controller.phase == .idle)
        #expect(background.untouched)
    }

    /// Turning voice off (or the host going away) while the requirement is being read starts nothing afterwards.
    @Test func stoppingDuringTheRequirementReadStartsNothing() async {
        let h = DisclosureHarness(accepted: 2)
        let gate = RequirementGate()
        let held = HeldRequirementBroker(base: h.broker, gate: gate)
        let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
        let controller = CompanionVoiceController(broker: held, makePeer: { CompanionMockVoicePeer() }, audio: h.audio,
            pathMonitor: h.path, disclosure: h.disclosure, clock: clock.clock)
        let starting = Task { await controller.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi") }
        for _ in 0..<200 where !gate.waiting { await Task.yield() }
        #expect(gate.waiting)
        controller.settingDisabled()
        gate.release()
        await starting.value
        #expect(controller.phase == .idle)
        #expect(h.broker.starts.isEmpty && h.audio.permissionRequests == 0)
    }
}

@MainActor private final class RequirementGate {
    private var continuation: CheckedContinuation<Void, Never>?
    var waiting: Bool { continuation != nil }
    func hold() async { await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

@MainActor private final class HeldRequirementBroker: CompanionVoiceBroker {
    nonisolated deinit {}
    let base: CompanionMockVoiceBroker
    let gate: RequirementGate
    init(base: CompanionMockVoiceBroker, gate: RequirementGate) { self.base = base; self.gate = gate }
    func start(hostID: String, _ request: CompanionVoiceStartRequest) async throws -> CompanionVoiceSession { try await base.start(hostID: hostID, request) }
    func reoffer(hostID: String, sessionID: String, offerSDP: String) async throws -> String { try await base.reoffer(hostID: hostID, sessionID: sessionID, offerSDP: offerSDP) }
    func hangUp(hostID: String, sessionID: String) async { await base.hangUp(hostID: hostID, sessionID: sessionID) }
    func voiceRequirement(hostID: String) async throws -> CompanionVoiceRequirement {
        await gate.hold()
        return try await base.voiceRequirement(hostID: hostID)
    }
}

/// The wire, against the exact desktop shapes (588ce820 annex-voice-broker.ts parseStart / voice-broker.ts).
@Suite @MainActor struct CompanionVoiceStartWireV2Tests {
    private func keys(_ data: Data) throws -> Set<String> {
        guard case .object(let fields) = try JSONDecoder().decode(AnnexJSON.self, from: data) else { return [] }
        return Set(fields.keys)
    }

    /// The ACTUAL encoded bytes: exactly the desktop's key set, whatever voice preference is saved.
    @Test(arguments: [nil, "marin", "synthetic-voice"])
    func theEncodedStartBodyHasExactlyTheDesktopKeys(voiceID: String?) throws {
        let fresh = CompanionVoiceWire.startBody(.init(offerSDP: "v=0 synthetic", clientSessionID: "synthetic-attempt-0001",
                                                       disclosureVersion: CompanionVoiceController.disclosureVersion, resumeOf: nil, voiceID: voiceID))
        #expect(try keys(fresh) == ["offerSdp", "clientSessionId", "disclosureVersion"])
        let json = try JSONDecoder().decode(AnnexJSON.self, from: fresh)
        #expect(json["disclosureVersion"] == .integer(2))
        #expect(!String(decoding: fresh, as: UTF8.self).contains("null"), "resumeOf is omitted, never null")
        let resume = CompanionVoiceWire.startBody(.init(offerSDP: "v=0 synthetic", clientSessionID: "synthetic-attempt-0002",
                                                        disclosureVersion: 2, resumeOf: "vb_" + String(repeating: "0a", count: 16), voiceID: voiceID))
        #expect(try keys(resume) == ["offerSdp", "clientSessionId", "disclosureVersion", "resumeOf"])
    }

    private func response(_ status: Int, _ json: String, retryAfter: Int? = nil) -> AnnexHTTPResponse {
        AnnexHTTPResponse(status: status, data: Data(json.utf8), retryAfter: retryAfter)
    }

    /// Every exact desktop refusal body maps to fixed local copy; the server's message text is never shown.
    @Test func everyDesktopRefusalBodyMapsToFixedCopy() {
        let marker = "SERVER-TEXT-MARKER"
        let cases: [(Int, String, CompanionVoiceFailure)] = [
            (409, #"{"code":"voice_off","message":"\#(marker)"}"#, .voiceOff),
            (409, #"{"code":"key_missing","message":"\#(marker)"}"#, .keyMissing),
            (412, #"{"code":"disclosure_required","message":"\#(marker)"}"#, .disclosureRequired),
            (409, #"{"code":"busy","message":"\#(marker)"}"#, .busy),
            (401, #"{"code":"not_paired","message":"\#(marker)"}"#, .notPaired),
            (410, #"{"code":"session_gone","message":"\#(marker)"}"#, .sessionGone),
            (501, #"{"code":"renegotiate_unsupported","message":"\#(marker)"}"#, .renegotiateUnsupported),
            (409, #"{"code":"resume_refused","message":"\#(marker)","reason":"chain_cap"}"#, .resumeRefused),
            (403, #"{"code":"not_allowed","message":"\#(marker)"}"#, .notAllowed),
            (400, #"{"code":"bad_request","message":"\#(marker)"}"#, .requestRejected),
            (409, #"{"code":"replayed","message":"\#(marker)"}"#, .startFailed),
            (409, #"{"code":"dispatcher_off","message":"\#(marker)"}"#, .dispatcherOff),
            (502, #"{"code":"failed","message":"\#(marker)"}"#, .startFailed),
            (413, #"{"error":"too_large","maxBytes":131072}"#, .requestRejected),
            (403, #"{"error":"authorization_revoked"}"#, .notPaired),
            (401, #"{"error":"unauthorized","message":"\#(marker)"}"#, .notPaired),
            (401, #"{"error":"peer_not_paired","message":"\#(marker)"}"#, .notPaired),
            (403, #"{"error":"needs_pairing","message":"\#(marker)"}"#, .notPaired),
            (403, #"{"error":"peer_role_not_allowed","message":"\#(marker)"}"#, .notAllowed),
            (403, #"{"error":"client_certificate_required"}"#, .notPaired),
            (404, #"{"error":"not_found"}"#, .updateDesktop),
        ]
        for (status, body, expected) in cases {
            let failure = CompanionVoiceWire.failure(from: response(status, body))
            #expect(failure == expected, "\(status) \(body)")
            #expect(!failure.message.contains(marker))
        }
        let limited = CompanionVoiceWire.failure(from: response(429, #"{"code":"rate_limited","message":"\#(marker)","retryAfter":42}"#, retryAfter: 42))
        #expect(limited == .rateLimited(retryAfterSeconds: 42))
    }

    /// Unknown, malformed and disagreeing responses stay safe: fixed generic copy, never the server's text.
    @Test func unknownAndMalformedRefusalsUseFixedCopy() {
        for (status, body) in [(418, #"{"code":"something_new","message":"SERVER-TEXT"}"#), (500, "not json"), (400, "{}"),
                               (409, #"{"code":["x"]}"#), (409, #"{"code":"has spaces and <html>"}"#)] {
            let failure = CompanionVoiceWire.failure(from: response(status, body))
            #expect(!failure.message.contains("SERVER-TEXT") && !failure.message.contains("something_new") && !failure.message.contains("<html>"))
        }
        #expect(CompanionVoiceFailure.unknown(code: "anything").message == "Voice couldn't start.")
        // A body that says not_paired wins over a status that doesn't: fail closed.
        #expect(CompanionVoiceWire.failure(from: response(409, #"{"code":"not_paired"}"#)) == .notPaired)
    }

    @Test func theCatalogRequirementIsReadExactlyAndFailsClosed() throws {
        let exact = #"{"providers":[],"availability":{"dispatcherId":"d","voice":{"enabled":true,"provider":"GPT-Live","providerAvailable":true,"allowPairedCalls":true,"disclosureVersion":2,"reasons":[]}}}"#
        #expect(try CompanionVoiceWire.requirement(from: response(200, exact)) == .init(disclosureVersion: 2, provider: "GPT-Live"))
        for bad in [#"{"providers":[]}"#, #"{"availability":{"voice":{"provider":"GPT-Live"}}}"#,
                    #"{"availability":{"voice":{"provider":"GPT-Live","disclosureVersion":"2"}}}"#,
                    #"{"availability":{"voice":{"provider":"GPT-Live","disclosureVersion":2.5}}}"#,
                    #"{"availability":{"voice":{"provider":"GPT-Live","disclosureVersion":-1}}}"#,
                    #"{"availability":{"voice":{"disclosureVersion":2}}}"#, "nope"] {
            #expect(throws: CompanionVoiceFailure.requirementUnreadable) { try CompanionVoiceWire.requirement(from: response(200, bad)) }
        }
        #expect(throws: CompanionVoiceFailure.notPaired) {
            try CompanionVoiceWire.requirement(from: response(401, #"{"code":"not_paired","message":"x"}"#))
        }
        #expect(throws: CompanionVoiceFailure.updateDesktop) { try CompanionVoiceWire.requirement(from: response(404, #"{"error":"not_found"}"#)) }
    }

    @Test func theCatalogRouteIsAPlainGet() {
        #expect(AnnexVoiceRoute.catalog.method == "GET")
        #expect(AnnexVoiceRoute.catalog.path == ["api", "v1", "mobile", "voice", "catalog"])
    }
}

/// The desktop's remote notice, verbatim (588ce820 VoiceDisclosure.tsx), for the bound host.
@Suite @MainActor struct CompanionVoiceDisclosureTextTests {
    @Test func theNoticeIsTheDesktopTextForTheBoundHost() {
        #expect(CompanionVoiceController.disclosureTitle(name: "Navi") == "Before you call Navi")
        #expect(CompanionVoiceController.disclosureBullets(name: "Navi", computer: "Studio Mac") == [
            "Your voice goes to OpenAI, which hears it and speaks Navi's replies. What you say also shows in Navi's chat on Studio Mac.",
            "The call uses Studio Mac's own OPENAI_API_KEY, so OpenAI bills that key's account. The key stays on Studio Mac.",
            "A call costs about $0.05 a minute while it is active, dropping to $0.02 a minute after a minute of quiet. A call ends after 5 quiet minutes.",
            "Voice never answers approvals or permission requests. Those wait for you in Clubhouse.",
        ])
    }

    @Test func theControllerKeepsTheHostTheCallIsBoundTo() async {
        let h = DisclosureHarness(accepted: 0)
        await h.controller.start(hostID: "host-b", hostName: "Second Mac", targetName: "Echo")
        #expect(h.controller.phase == .disclosure)
        #expect(h.controller.hostID == "host-b" && h.controller.hostName == "Second Mac" && h.controller.targetName == "Echo")
    }
}
