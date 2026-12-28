import Foundation
import AnnexTestSupport
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Start refusals from the computer (desktop 588ce820 src/shared/voice-broker.ts VOICE_BROKER_REFUSAL_CODES /
/// _TEXT / _STATUS, plus the authorizer's `{error}` answers): each maps to fixed local text, the computer's own
/// message is never shown, and none starts a POST loop.
@MainActor private struct RefusalHarness {
    let broker = CompanionMockVoiceBroker()
    let audio = CompanionMockVoiceAudio()
    let path = CompanionMockVoicePath()
    let disclosure = CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion)
    let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
    let controller: CompanionVoiceController
    final class Peers { var all: [CompanionMockVoicePeer] = [] }
    let peers = Peers()

    init() {
        let peers = peers
        controller = CompanionVoiceController(broker: broker, makePeer: { let p = CompanionMockVoicePeer(); peers.all.append(p); return p },
            audio: audio, pathMonitor: path, disclosure: disclosure, clock: clock.clock)
    }
    func start() async { await controller.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi") }
    func settle() async { for _ in 0..<20 { await Task.yield() } }
}

/// One exact desktop refusal body.
struct DesktopRefusal: CustomTestStringConvertible, Sendable {
    let status: Int
    let body: String
    let expected: CompanionVoiceFailure
    var retryAfter: Int? = nil
    var testDescription: String { "\(status) \(body)" }

    /// `{code, message}` with the desktop's own fixed text for that code.
    static func broker(_ code: String, _ status: Int, _ text: String, _ expected: CompanionVoiceFailure) -> Self {
        .init(status: status, body: #"{"code":"\#(code)","message":"\#(text)"}"#, expected: expected)
    }

    static let all: [Self] = [
        broker("voice_off", 409, "Voice is turned off on this computer.", .voiceOff),
        broker("key_missing", 409, "This computer has no voice key set.", .keyMissing),
        broker("disclosure_required", 412, "Read and accept how voice works before starting it.", .disclosureRequired),
        broker("busy", 409, "Voice is already on.", .busy),
        broker("not_paired", 401, "This device is not paired with this computer.", .notPaired),
        broker("session_gone", 410, "That voice session is no longer on.", .sessionGone),
        broker("renegotiate_unsupported", 501, "This voice service cannot switch networks mid-call. Start the call again.", .renegotiateUnsupported),
        .init(status: 409, body: #"{"code":"resume_refused","message":"That voice call cannot be picked up again. Start a new call.","reason":"chain_cap"}"#, expected: .resumeRefused),
        broker("not_allowed", 403, "This device is not allowed to use voice on this computer.", .notAllowed),
        broker("bad_request", 400, "The voice request was not valid.", .requestRejected),
        broker("replayed", 409, "That voice start was already used.", .startFailed),
        broker("dispatcher_off", 409, "Turn on the Dispatcher on this computer to talk with it.", .dispatcherOff),
        broker("failed", 502, "Voice couldn't start.", .startFailed),
        .init(status: 429, body: #"{"code":"rate_limited","message":"Too many voice starts. Wait a minute and try again.","retryAfter":42}"#,
              expected: .rateLimited(retryAfterSeconds: 42), retryAfter: 42),
        // Body cap and the authorizer in front of the voice routes.
        .init(status: 413, body: #"{"error":"too_large","maxBytes":131072}"#, expected: .requestRejected),
        .init(status: 401, body: #"{"error":"unauthorized","message":"Missing or invalid bearer token"}"#, expected: .notPaired),
        .init(status: 401, body: #"{"error":"peer_not_paired","message":"Peer is not paired"}"#, expected: .notPaired),
        .init(status: 403, body: #"{"error":"needs_pairing","message":"Pair this device first"}"#, expected: .notPaired),
        .init(status: 403, body: #"{"error":"peer_role_not_allowed","message":"This role cannot use that route"}"#, expected: .notAllowed),
        .init(status: 403, body: #"{"error":"authorization_revoked"}"#, expected: .notPaired),
        .init(status: 403, body: #"{"error":"client_certificate_required"}"#, expected: .notPaired),
        .init(status: 404, body: #"{"error":"not_found"}"#, expected: .updateDesktop),
    ]
}

@Suite @MainActor struct CompanionVoiceRefusalTests {
    private func response(_ refusal: DesktopRefusal) -> AnnexHTTPResponse {
        AnnexHTTPResponse(status: refusal.status, data: Data(refusal.body.utf8), retryAfter: refusal.retryAfter)
    }

    /// Every desktop body maps to its fixed local reason; the computer's own message text never reaches the screen.
    @Test(arguments: DesktopRefusal.all)
    func eachDesktopRefusalHasFixedLocalText(refusal: DesktopRefusal) throws {
        let failure = CompanionVoiceWire.failure(from: response(refusal))
        #expect(failure == refusal.expected)
        #expect(!failure.message.isEmpty)
        // The text shown doesn't depend on the computer's message: the same body with other text reads the same.
        if let message = try JSONDecoder().decode(AnnexJSON.self, from: Data(refusal.body.utf8))["message"]?.string {
            let swapped = refusal.body.replacingOccurrences(of: message, with: "SERVER-TEXT-MARKER")
            let other = CompanionVoiceWire.failure(from: AnnexHTTPResponse(status: refusal.status, data: Data(swapped.utf8), retryAfter: refusal.retryAfter))
            #expect(other == failure && other.message == failure.message)
            #expect(!other.message.contains("SERVER-TEXT-MARKER"))
        }
    }

    @Test func everyReasonHasDistinctFixedText() {
        let all: [CompanionVoiceFailure] = [.voiceOff, .keyMissing, .disclosureRequired, .busy, .rateLimited(retryAfterSeconds: 30),
            .notPaired, .sessionGone, .cursorExpired, .renegotiateUnsupported, .resumeRefused, .updateDesktop, .dispatcherOff, .notAllowed,
            .requestRejected, .startFailed, .microphoneDenied, .audioUnavailable, .network, .unknown(code: nil)]
        #expect(Set(all.map(\.message)).count == all.count)
    }

    /// A code this phone doesn't know, a hostile one or a malformed body: generic fixed text; nothing from the
    /// computer is shown.
    @Test func unknownAndMalformedRefusalsUseGenericFixedText() {
        let marker = "SERVER-TEXT-MARKER"
        for (status, body) in [(409, #"{"code":"brand_new_code","message":"\#(marker)"}"#), (410, #"{"code":"future_gone_code","message":"\#(marker)"}"#),
                               (500, "not json \(marker)"), (400, "{}"), (409, #"{"code":["x"],"message":"\#(marker)"}"#),
                               (409, #"{"code":"<b>\#(marker)</b>"}"#)] {
            let failure = CompanionVoiceWire.failure(from: AnnexHTTPResponse(status: status, data: Data(body.utf8), retryAfter: nil))
            #expect(failure.message == (status == 409 && body.contains("brand_new_code") ? marker : "Voice couldn't start."), "\(status) \(body)")
        }
        // Known cursor_expired keeps its fixed local text and never echoes host wording.
        let expired = CompanionVoiceWire.failure(from: AnnexHTTPResponse(status: 410, data: Data(#"{"code":"cursor_expired","message":"\#(marker)"}"#.utf8), retryAfter: nil))
        #expect(expired == .cursorExpired && !expired.message.contains(marker))
        #expect(CompanionVoiceFailure.unknown(code: "brand_new_code").message == "Voice couldn't start.")
        // Negative control on the generic text: a known code keeps its own reason.
        #expect(CompanionVoiceWire.failure(from: AnnexHTTPResponse(status: 409, data: Data(#"{"code":"dispatcher_off"}"#.utf8), retryAfter: nil)).message
                != "Voice couldn't start.")
    }

    /// Pairing/authorisation and shape refusals: one POST, a readable reason, media released, no automatic
    /// fresh start and no Retry button.
    @Test(arguments: [CompanionVoiceFailure.notPaired, .notAllowed, .voiceOff, .keyMissing, .dispatcherOff, .requestRejected, .updateDesktop])
    func terminalRefusalsNeverRetry(failure: CompanionVoiceFailure) async {
        let h = RefusalHarness()
        h.broker.startResults = [.fail(failure)]
        await h.start()
        await h.settle()
        h.clock.advance(by: .seconds(120))
        await h.settle()
        #expect(h.controller.phase == .failed(failure))
        #expect(h.broker.starts.count == 1)
        #expect(!h.audio.active && h.peers.all.allSatisfy(\.closed))
        #expect(!CompanionVoiceFailure.offersRetry(failure, canStart: true))
    }

    /// The same refusals mid-call (a resume refused): the call ends with the reason; no further fresh start.
    @Test(arguments: [CompanionVoiceFailure.busy, .notPaired, .notAllowed, .dispatcherOff, .requestRejected, .startFailed,
                      .voiceOff, .keyMissing, .updateDesktop])
    func terminalRefusalsDuringAResumeEndTheCall(failure: CompanionVoiceFailure) async {
        let h = RefusalHarness()
        await h.start()
        #expect(h.controller.phase == .live)
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        h.broker.startResults = [.fail(failure)]
        await h.controller.reconnect()
        await h.settle()
        #expect(h.controller.phase == .failed(failure))
        #expect(h.broker.starts.count == 2, "The first start and the one resume; no fresh start after")
        #expect(!h.audio.active)
    }

    /// A refused PUT (ICE restart) with one of these: the call ends with the reason; no resume and no fresh POST.
    @Test(arguments: [CompanionVoiceFailure.startFailed, .busy, .notAllowed, .dispatcherOff, .requestRejected])
    func terminalRefusalsOfTheReofferEndTheCall(failure: CompanionVoiceFailure) async {
        let h = RefusalHarness()
        await h.start()
        #expect(h.controller.phase == .live)
        h.broker.reofferResults = [.fail(failure)]
        await h.controller.reconnect()
        await h.settle()
        h.clock.advance(by: .seconds(120))
        await h.settle()
        #expect(h.controller.phase == .failed(failure))
        #expect(h.broker.starts.count == 1, "No resume or fresh POST after the refused PUT")
        #expect(h.broker.reoffers.count == 1)
    }

    /// Exactly the reasons the start path ends on also stop every automatic recovery.
    @Test func everyNonRetriedReasonStopsAutomaticRecovery() {
        let stopping: [CompanionVoiceFailure] = [.notPaired, .voiceOff, .keyMissing, .updateDesktop, .disclosureRequired, .busy,
                                                 .microphoneDenied, .dispatcherOff, .notAllowed, .requestRejected, .startFailed,
                                                 .unknown(code: nil), .unknown(code: "server_500")]
        #expect(stopping.allSatisfy { $0.stopsAutomaticRecovery })
        let recovering: [CompanionVoiceFailure] = [.network, .sessionGone, .resumeRefused, .renegotiateUnsupported, .audioUnavailable,
                                                   .rateLimited(retryAfterSeconds: 5)]
        #expect(!recovering.contains { $0.stopsAutomaticRecovery })
    }

    /// Busy can be an orphan awaiting expiry on an older desktop. Like failed/replayed it allows only a tap.
    @Test(arguments: [CompanionVoiceFailure.startFailed, .busy])
    func startRefusalOffersOnlyAManualRetry(failure: CompanionVoiceFailure) async {
        let h = RefusalHarness()
        h.broker.startResults = [.fail(failure)]
        await h.start()
        await h.settle()
        h.clock.advance(by: .seconds(120))
        await h.settle()
        #expect(failure.stopsAutomaticRecovery)
        #expect(h.controller.phase == .failed(failure))
        #expect(h.broker.starts.count == 1)
        #expect(!h.audio.active && h.peers.all.allSatisfy(\.closed))
        #expect(CompanionVoiceFailure.offersRetry(failure, canStart: true))
        await h.controller.retry()
        #expect(h.controller.phase == .live)
        #expect(h.broker.starts.count == 2)
        #expect(h.broker.starts[0].clientSessionID != h.broker.starts[1].clientSessionID)
        #expect(h.broker.starts[1].resumeOf == nil)
    }

    /// rate_limited keeps the computer's Retry-After: no start before it passes.
    @Test func rateLimitedKeepsRetryAfter() async {
        let h = RefusalHarness()
        h.broker.startResults = [.fail(.rateLimited(retryAfterSeconds: 42))]
        await h.start()
        #expect(h.controller.phase == .failed(.rateLimited(retryAfterSeconds: 42)))
        #expect(!CompanionVoiceFailure.offersRetry(.rateLimited(retryAfterSeconds: 42), canStart: false))
        h.clock.advance(by: .seconds(10))
        await h.start()
        #expect(h.broker.starts.count == 1, "No POST before Retry-After")
        guard case .failed(.rateLimited(let left)) = h.controller.phase else { Issue.record("\(h.controller.phase)"); return }
        #expect(left == 32)
        h.clock.advance(by: .seconds(33))
        await h.start()
        #expect(h.broker.starts.count == 2)
        #expect(h.controller.phase == .live)
    }

    /// 412 disclosure_required: media and transcript released, acceptance cleared, the notice again, and no POST
    /// until a fresh tap (which is a new attempt).
    @Test func disclosureRequiredReleasesMediaAndNeverLoops() async {
        let h = RefusalHarness()
        await h.start()
        h.controller.handle(.transcript(speaker: .voice, text: "Before", itemID: nil, isFinal: true, sessionID: h.controller.sessionID), hostID: "host-a")
        #expect(!h.controller.lines.isEmpty)
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        h.broker.startResults = [.fail(.disclosureRequired)]
        await h.controller.reconnect()
        #expect(h.controller.phase == .disclosure)
        #expect(h.disclosure.acceptedVersion == 0)
        #expect(!h.audio.active && h.peers.all.allSatisfy(\.closed) && !h.path.running)
        #expect(h.controller.lines.isEmpty, "The ended call's transcript is released")
        #expect(h.controller.sessionID == nil)
        let posts = h.broker.starts.count
        await h.settle()
        h.clock.advance(by: .seconds(120))
        await h.settle()
        #expect(h.broker.starts.count == posts, "No automatic POST")
        await h.controller.acceptDisclosure()
        #expect(h.controller.phase == .live)
        #expect(h.broker.starts.count == posts + 1)
        #expect(h.broker.starts.last?.disclosureVersion == 2)
        #expect(h.broker.starts.last?.resumeOf == nil, "A fresh call, never a resume of the refused one")
        #expect(Set(h.broker.starts.map(\.clientSessionID)).count == h.broker.starts.count)
    }

    @Test func aTooLargeRequestIsARejectedRequestNotANetworkError() {
        #expect(CompanionVoiceWire.failure(from: AnnexTransportError.commandTooLarge) == .requestRejected)
    }
}
