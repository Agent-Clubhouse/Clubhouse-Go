import Foundation
import AnnexTestSupport
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// `failed` / `replayed` mid-call: the real controller and the real live broker/wire mapping, fed exact desktop
/// response bodies (588ce820). The call ends with the readable reason; nothing starts again until a Retry tap.
@MainActor private final class ScriptedDesktop {
    var postBodies: [AnnexJSON] = []
    var puts = 0
    var deletes = 0
    var loseNextResumeReply = false
    var hasOrphanedResume = false
    /// Responses for POST /session after the first (which always answers), in order.
    var laterPosts: [AnnexHTTPResponse] = []
    var put: AnnexHTTPResponse = .init(status: 501, data: Data(#"{"code":"renegotiate_unsupported","message":"This voice service cannot switch networks mid-call. Start the call again."}"#.utf8))

    static func session(_ n: Int) -> String { "vb_" + String(format: "%032x", n) }

    func send(_ route: AnnexVoiceRoute, _ body: Data?) throws -> AnnexHTTPResponse {
        switch route {
        case .start:
            let json = (try? JSONDecoder().decode(AnnexJSON.self, from: body ?? Data())) ?? .null
            postBodies.append(json)
            if loseNextResumeReply, json["resumeOf"] != nil {
                loseNextResumeReply = false
                hasOrphanedResume = true // Desktop created S2, but its 200 was lost with the old socket.
                throw AnnexTransportError.disconnected
            }
            if hasOrphanedResume, json["resumeOf"] == nil {
                guard json["capabilities"] == .array([.string("provider_reason"), .string("replace_own")]) else {
                    return .init(status: 409, data: Data(#"{"code":"busy"}"#.utf8))
                }
                hasOrphanedResume = false
            }
            if postBodies.count > 1, !laterPosts.isEmpty { return laterPosts.removeFirst() }
            let id = Self.session(postBodies.count)
            return .init(status: 200, data: Data(#"{"sessionId":"\#(id)","answerSdp":"v=0 answer","expiresAt":"2026-12-08T10:00:00.000Z"}"#.utf8))
        case .reoffer: puts += 1; return put
        case .hangUp: deletes += 1; return .init(status: 204, data: Data())
        case .summary, .transcript, .catalog, .catalogWithProviderReason, .groupHosts, .groupPrepareAdd, .groupAdd, .groupSnapshot, .groupControl:
            return .init(status: 404, data: Data())
        }
    }
}

@MainActor private struct RecoveryHarness {
    let desktop = ScriptedDesktop()
    let audio = CompanionMockVoiceAudio()
    let path = CompanionMockVoicePath()
    let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
    let controller: CompanionVoiceController
    final class Box { var peers: [CompanionMockVoicePeer] = []; var finalized: [CompanionVoiceCallRecord] = [] }
    let box = Box()

    init() {
        let binding = CompanionVoicePairingBinding(hostID: "host-a", incarnation: UUID(), epoch: UUID())
        let desktop = desktop, box = box
        let broker = CompanionLiveVoiceBroker(binding: { $0 == "host-a" ? binding : nil }) { _, route, body in try desktop.send(route, body) }
        controller = CompanionVoiceController(broker: broker, makePeer: { let p = CompanionMockVoicePeer(); box.peers.append(p); return p },
            audio: audio, pathMonitor: path,
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion), clock: clock.clock)
        controller.onFinalized = { box.finalized.append($0) }
    }
    func settle() async { for _ in 0..<30 { await Task.yield() } }
    /// Lets any stale timer, backoff or late reply run.
    func waitOut() async {
        for _ in 0..<12 { clock.advance(by: .seconds(15)); await settle() }
    }
    var postCount: Int { desktop.postBodies.count }
    var freshPosts: Int { desktop.postBodies.dropFirst().filter { $0["resumeOf"] == nil }.count }
}

/// Exact desktop refusal bodies for a start (voice-broker.ts VOICE_BROKER_REFUSAL_TEXT / _STATUS).
enum StartRefusalBody: String, CaseIterable, Sendable {
    case failed, replayed
    /// Answers this app can't classify: an uncoded server error, a 200 without a session, a code it doesn't know.
    case uncoded5xx, malformed200, unknownCode
    var response: AnnexHTTPResponse {
        switch self {
        case .failed: .init(status: 502, data: Data(#"{"code":"failed","message":"Voice couldn't start."}"#.utf8))
        case .replayed: .init(status: 409, data: Data(#"{"code":"replayed","message":"That voice start was already used."}"#.utf8))
        case .uncoded5xx: .init(status: 500, data: Data())
        case .malformed200: .init(status: 200, data: Data(#"{"ok":true}"#.utf8))
        case .unknownCode: .init(status: 409, data: Data(#"{"code":"brand_new_refusal","message":"x"}"#.utf8))
        }
    }
    /// The reason the call ends with (the wire adapter's mapping of that exact answer).
    var failure: CompanionVoiceFailure {
        switch self {
        case .failed, .replayed: .startFailed
        case .uncoded5xx: .unknown(code: "server_500")
        case .malformed200: .unknown(code: "malformed_response")
        case .unknownCode: .hostRefusal(code: "brand_new_refusal", message: "x")
        }
    }
}

@Suite @MainActor struct CompanionVoiceStartFailedRecoveryTests {
    /// S1 drops, unsupported reoffer, lost S2 resume reply: the one fresh fallback replaces the orphan.
    @Test func lostResumeReplyRecoversWithFreshReplaceOwnStart() async throws {
        let h = RecoveryHarness()
        await h.controller.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi")
        #expect(h.controller.phase == .live)
        let first = try #require(h.controller.sessionID)
        h.desktop.loseNextResumeReply = true
        h.box.peers.last?.drop()
        await h.settle()
        #expect(h.controller.phase == .live)
        #expect(h.desktop.puts == 1 && h.postCount == 3)
        #expect(h.desktop.postBodies[1]["resumeOf"] == .string(first))
        #expect(h.desktop.postBodies[1]["capabilities"] == .array([.string("provider_reason")]))
        #expect(h.desktop.postBodies[2]["resumeOf"] == nil)
        #expect(h.desktop.postBodies[2]["capabilities"] == .array([.string("provider_reason"), .string("replace_own")]))
        #expect(Set(h.desktop.postBodies.compactMap { $0["clientSessionId"]?.string }).count == 3)
        #expect(!h.desktop.hasOrphanedResume && h.controller.sessionID == ScriptedDesktop.session(3))
        #expect(h.box.finalized.isEmpty && h.audio.active && h.path.running)
        #expect(h.box.peers.dropLast().allSatisfy(\.closed) && h.box.peers.last?.microphoneEnabled == true)
        h.controller.end()
    }

    /// Live call → refused PUT → resume POST refused with failed/replayed → the readable reason, and nothing more:
    /// zero fresh POSTs, no capture reopened, one finalization; only the Retry tap makes a new start with a new id.
    @Test(arguments: StartRefusalBody.allCases)
    func aRefusedResumeEndsTheCallAndWaitsForRetry(refusal: StartRefusalBody) async throws {
        let h = RecoveryHarness()
        await h.controller.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi")
        #expect(h.controller.phase == .live)
        let firstSession = try #require(h.controller.sessionID)
        h.desktop.laterPosts = [refusal.response]

        await h.controller.reconnect()
        await h.settle()
        #expect(h.desktop.puts == 1)
        #expect(h.postCount == 2, "The first start and the refused resume")
        #expect(h.desktop.postBodies[1]["resumeOf"] == .string(firstSession))
        #expect(h.controller.phase == .failed(refusal.failure))
        #expect(h.controller.phase.isFinished && !h.controller.phase.holdsMicrophone)
        #expect(!refusal.failure.message.isEmpty && !refusal.failure.message.contains("brand_new_refusal"))
        #expect(!h.audio.active && h.box.peers.allSatisfy(\.closed) && !h.path.running)
        let peersAfterFailure = h.box.peers.count, permissions = h.audio.permissionRequests

        await h.waitOut()
        #expect(h.postCount == 2, "No automatic POST, fresh or resume, after waiting")
        #expect(h.freshPosts == 0)
        #expect(h.box.peers.count == peersAfterFailure && h.audio.permissionRequests == permissions && !h.audio.active,
                "Nothing reopens capture")
        #expect(h.controller.phase == .failed(refusal.failure))
        #expect(h.box.finalized.count == 1, "Finalized exactly once")
        #expect(h.box.finalized.first?.outcome == .failed(refusal.failure))

        // Only the tap starts again: a fresh call (no resumeOf) with a new attempt id.
        #expect(CompanionVoiceFailure.offersRetry(refusal.failure, canStart: h.controller.canStart))
        await h.controller.retry()
        #expect(h.postCount == 3)
        #expect(h.desktop.postBodies[2]["resumeOf"] == nil)
        let ids = h.desktop.postBodies.compactMap { $0["clientSessionId"]?.string }
        #expect(ids.count == 3 && Set(ids).count == 3)
        #expect(h.controller.phase == .live)
        #expect(h.box.finalized.count == 1)
        h.controller.end()
    }

    /// The PUT itself refused with failed/replayed: the call ends there; no resume or fresh POST at all.
    @Test(arguments: StartRefusalBody.allCases)
    func aRefusedReofferEndsTheCallAndWaitsForRetry(refusal: StartRefusalBody) async {
        let h = RecoveryHarness()
        await h.controller.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi")
        #expect(h.controller.phase == .live)
        h.desktop.put = refusal.response
        await h.controller.reconnect()
        await h.settle()
        await h.waitOut()
        #expect(h.desktop.puts == 1)
        #expect(h.postCount == 1, "No resume and no fresh POST after the refused PUT")
        #expect(h.controller.phase == .failed(refusal.failure))
        #expect(!h.audio.active && h.box.peers.allSatisfy(\.closed))
        #expect(h.box.finalized.count == 1)
    }

    /// Sentinel: every failure reason, through the resume path. The expectation per reason is an exhaustive switch,
    /// so a new reason can't be added without deciding whether it may start anything automatically.
    @Test(arguments: CompanionVoiceFailureSentinel.all)
    func everyReasonThroughTheResumePath(failure: CompanionVoiceFailure) async {
        let broker = CompanionMockVoiceBroker()
        let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
        let controller = CompanionVoiceController(broker: broker, makePeer: { CompanionMockVoicePeer() }, audio: CompanionMockVoiceAudio(),
            pathMonitor: CompanionMockVoicePath(), disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion),
            clock: clock.clock)
        await controller.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi")
        broker.reofferResults = [.fail(.renegotiateUnsupported)]
        broker.startResults = [.fail(failure)]
        // Some reasons wait on the clock inside the recovery (Retry-After), so time moves while it runs.
        let recovering = Task { await controller.reconnect() }
        for _ in 0..<12 { for _ in 0..<30 { await Task.yield() }; clock.advance(by: .seconds(15)) }
        await recovering.value
        for _ in 0..<30 { await Task.yield() }
        let automaticFresh = broker.starts.dropFirst(2).filter { $0.resumeOf == nil }.count
        if CompanionVoiceFailureSentinel.mayStartAutomatically(failure) {
            #expect(automaticFresh <= 1, "At most the one fresh start")
        } else {
            #expect(automaticFresh == 0, "\(failure) must not start anything automatically")
            #expect(broker.starts.count == 2)
            #expect(!controller.phase.holdsMicrophone)
        }
        #expect(failure.stopsAutomaticRecovery == !CompanionVoiceFailureSentinel.mayStartAutomatically(failure))
        controller.shutdown()
    }
}

/// One value of every `CompanionVoiceFailure` case, and the policy for each, both exhaustive (no default).
enum CompanionVoiceFailureSentinel {
    static let all: [CompanionVoiceFailure] = [.voiceOff, .keyMissing, .disclosureRequired, .busy, .rateLimited(retryAfterSeconds: 5),
        .notPaired, .sessionGone, .cursorExpired, .renegotiateUnsupported, .resumeRefused, .updateDesktop, .dispatcherOff, .notAllowed,
        .requestRejected, .startFailed, .microphoneDenied, .audioUnavailable, .network, .unknown(code: nil), .hostRefusal(code: "provider_unsupported_for_paired_calls", message: "Host refusal.")]

    /// Index per case; `all` must cover every index.
    static func index(_ failure: CompanionVoiceFailure) -> Int {
        switch failure {
        case .voiceOff: 0; case .keyMissing: 1; case .disclosureRequired: 2; case .busy: 3; case .rateLimited: 4
        case .notPaired: 5; case .sessionGone: 6; case .renegotiateUnsupported: 7; case .resumeRefused: 8; case .updateDesktop: 9
        case .dispatcherOff: 10; case .notAllowed: 11; case .requestRejected: 12; case .startFailed: 13; case .microphoneDenied: 14
        case .audioUnavailable: 15; case .network: 16; case .unknown: 17; case .hostRefusal: 18; case .cursorExpired: 19
        }
    }
    static let caseCount = 20

    /// The intended policy, written independently of production: only these may lead to the one automatic fresh start.
    static func mayStartAutomatically(_ failure: CompanionVoiceFailure) -> Bool {
        switch failure {
        case .sessionGone, .renegotiateUnsupported, .resumeRefused, .network, .audioUnavailable, .rateLimited: true
        case .voiceOff, .keyMissing, .disclosureRequired, .busy, .notPaired, .cursorExpired, .updateDesktop, .dispatcherOff, .notAllowed,
             .requestRejected, .startFailed, .microphoneDenied, .unknown, .hostRefusal: false
        }
    }
}

@Test func theFailureSentinelCoversEveryCase() {
    #expect(Set(CompanionVoiceFailureSentinel.all.map(CompanionVoiceFailureSentinel.index)) == Set(0..<CompanionVoiceFailureSentinel.caseCount))
}
