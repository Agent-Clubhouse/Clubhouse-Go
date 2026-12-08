import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// The computer's voice requirement (provider and disclosure version, GET …/voice/catalog availability) gates
/// the notice, the mic and every POST (desktop 588ce820). Synthetic values only.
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

@Suite @MainActor struct CompanionVoiceRequirementTests {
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

    @Test(arguments: [CompanionVoiceFailure.requirementUnreadable, .network, .unknown(code: "x"), .voiceOff, .startFailed,
                      .notPaired, .notAllowed, .updateDesktop])
    func anUnreadableRequirementFailsClosed(failure: CompanionVoiceFailure) async {
        let h = DisclosureHarness(accepted: 2)
        h.broker.requiredVersion = .fail(failure)
        await h.start()
        let expected: CompanionVoiceFailure = [.notPaired, .notAllowed, .updateDesktop].contains(failure) ? failure : .requirementUnreadable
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
    func heartbeat(hostID: String, sessionID: String, seq: Int) async { await base.heartbeat(hostID: hostID, sessionID: sessionID, seq: seq) }
    func voiceRequirement(hostID: String) async throws -> CompanionVoiceRequirement {
        await gate.hold()
        return try await base.voiceRequirement(hostID: hostID)
    }
}

/// The catalog read, against the exact desktop shape (588ce820 annex-voice-broker.ts availability()).
@Suite @MainActor struct CompanionVoiceRequirementWireTests {
    private func response(_ status: Int, _ json: String, retryAfter: Int? = nil) -> AnnexHTTPResponse {
        AnnexHTTPResponse(status: status, data: Data(json.utf8), retryAfter: retryAfter)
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

    /// The live broker reads the requirement only over the host's current pairing, with no body, and never without one.
    @Test func theLiveBrokerReadsTheCatalogOverTheCurrentPairingOnly() async throws {
        final class Sent { var routes: [AnnexVoiceRoute] = []; var bodies: [Data?] = []; var bound: CompanionVoicePairingBinding? }
        let sent = Sent()
        let pairing = CompanionVoicePairingBinding(hostID: "host-a", incarnation: UUID(), epoch: UUID())
        let broker = CompanionLiveVoiceBroker(binding: { $0 == "host-a" ? pairing : nil }) { binding, route, body in
            sent.routes.append(route); sent.bodies.append(body); sent.bound = binding
            return AnnexHTTPResponse(status: 200, data: Data(#"{"providers":[],"availability":{"voice":{"provider":"GPT-Live","disclosureVersion":2}}}"#.utf8))
        }
        #expect(try await broker.voiceRequirement(hostID: "host-a") == .init(disclosureVersion: 2, provider: "GPT-Live"))
        #expect(sent.routes == [.catalog] && sent.bodies == [nil] && sent.bound == pairing)
        await #expect(throws: CompanionVoiceFailure.notPaired) { try await broker.voiceRequirement(hostID: "host-b") }
        #expect(sent.routes == [.catalog], "Nothing sent without a pairing")
    }

    @Test func theCatalogRouteIsAPlainGet() {
        #expect(AnnexVoiceRoute.catalog.method == "GET")
        #expect(AnnexVoiceRoute.catalog.path == ["api", "v1", "mobile", "voice", "catalog"])
    }
}
