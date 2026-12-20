import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@MainActor private struct VoiceHarness {
    let broker = CompanionMockVoiceBroker()
    let audio = CompanionMockVoiceAudio()
    let path = CompanionMockVoicePath()
    let disclosure: CompanionMemoryVoiceDisclosure
    let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
    let controller: CompanionVoiceController
    final class Peers { var all: [CompanionMockVoicePeer] = []; var connects = true }
    let peers = Peers()
    var peer: CompanionMockVoicePeer { peers.all.last! }

    init(accepted: Bool = true) {
        disclosure = CompanionMemoryVoiceDisclosure(acceptedVersion: accepted ? CompanionVoiceController.disclosureVersion : 0)
        var ids = 0
        let peers = peers
        controller = CompanionVoiceController(
            broker: broker,
            makePeer: { let peer = CompanionMockVoicePeer(); peer.connectsOnAnswer = peers.connects; peers.all.append(peer); return peer },
            audio: audio, pathMonitor: path, disclosure: disclosure, clock: clock.clock,
            makeID: { ids += 1; return "client-\(ids)" })
    }

    func start() async { await controller.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi") }
    func live() async {
        await start()
        #expect(controller.phase == .live)
    }
}

/// Holds deferred media releases until the test runs them.
@MainActor private final class DeferredReleases {
    private var work: [@MainActor () -> Void] = []
    nonisolated deinit {}
    func add(_ release: @escaping @MainActor () -> Void) { work.append(release) }
    func runAll() { work.forEach { $0() } }
}

/// Lets fire-and-forget hang-up tasks run.
@MainActor private func settle() async { for _ in 0..<5 { await Task.yield() } }

@Suite @MainActor struct CompanionVoiceControllerTests {
    @Test func startConnectsAndGoesLiveWithFreshClientID() async {
        let h = VoiceHarness()
        await h.live()
        #expect(h.broker.starts.count == 1)
        #expect(h.broker.starts[0].clientSessionID == "client-1")
        #expect(h.broker.starts[0].resumeOf == nil)
        #expect(h.broker.starts[0].disclosureVersion == CompanionVoiceController.disclosureVersion)
        #expect(h.broker.starts[0].offerSDP.hasPrefix("v=0"))
        #expect(h.controller.sessionID == "mock-session-1")
        #expect(h.audio.active)
        #expect(h.path.running)
        #expect(h.peer.microphoneEnabled)
        #expect(h.controller.isPresented)
        #expect(h.controller.keepsConnectionInBackground)
    }

    @Test func disclosureComesFirstAndSendsNothingUntilAccepted() async {
        let h = VoiceHarness(accepted: false)
        await h.start()
        #expect(h.controller.phase == .disclosure)
        #expect(h.broker.starts.isEmpty)
        #expect(h.audio.permissionRequests == 0)
        #expect(!h.audio.active)
        await h.controller.acceptDisclosure()
        #expect(h.controller.phase == .live)
        #expect(h.disclosure.acceptedVersion == CompanionVoiceController.disclosureVersion)
    }

    @Test func startSendsDisclosureVersionTwoOnTheWire() async throws {
        #expect(CompanionVoiceController.disclosureVersion == 2)
        let h = VoiceHarness()
        await h.live()
        let request = try #require(h.broker.starts.first)
        #expect(request.disclosureVersion == 2)
        let body = try JSONDecoder().decode(AnnexJSON.self, from: CompanionVoiceWire.startBody(request))
        #expect(body == .object(["offerSdp": .string(request.offerSDP), "clientSessionId": .string("client-1"),
                                 "disclosureVersion": .integer(2), "capabilities": .array([.string("provider_reason"), .string("replace_own")])]), "fresh starts opt into replacing this pairing's orphan")
    }

    @Test func anAcceptanceStoredForVersionOneShowsTheNoticeAgain() async {
        let h = VoiceHarness(accepted: false)
        h.disclosure.acceptedVersion = 1
        await h.start()
        #expect(h.controller.phase == .disclosure, "a v1 acceptance is not v2 consent")
        #expect(h.broker.starts.isEmpty)
        #expect(h.audio.permissionRequests == 0, "the microphone is asked for only after Start voice")
        await h.controller.acceptDisclosure()
        #expect(h.disclosure.acceptedVersion == 2)
        #expect(h.controller.phase == .live)
        #expect(h.broker.starts.first?.disclosureVersion == 2)
    }

    @Test func versionTwoNoticeMatchesTheDesktopText() {
        #expect(CompanionVoiceController.disclosureTitle(name: "Navi") == "Before you call Navi")
        #expect(CompanionVoiceController.disclosureLines(name: "Navi", computer: "Studio Mac") == [
            "Your voice goes to OpenAI, which hears it and speaks Navi's replies. What you say also shows in Navi's chat on Studio Mac.",
            "The call uses Studio Mac's own OPENAI_API_KEY, so OpenAI bills that key's account. The key stays on Studio Mac.",
            "A call costs about $0.05 a minute while it is active, dropping to $0.02 a minute after a minute of quiet. A call ends after 5 quiet minutes.",
            "Voice never answers approvals or permission requests. Those wait for you in Clubhouse."])
    }

    @Test func cancellingDisclosureReturnsToIdle() async {
        let h = VoiceHarness(accepted: false)
        await h.start()
        h.controller.end()
        #expect(h.controller.phase == .idle)
        #expect(!h.controller.isPresented)
    }

    @Test func microphoneDeniedFailsWithoutContactingTheComputer() async {
        let h = VoiceHarness()
        h.audio.microphoneAllowed = false
        await h.start()
        #expect(h.controller.phase == .failed(.microphoneDenied))
        #expect(h.broker.starts.isEmpty)
        #expect(!h.audio.active)
    }

    @Test func hangUpTearsDownAndTellsTheComputer() async {
        let h = VoiceHarness()
        await h.live()
        let peer = h.peer
        h.controller.end()
        await settle()
        #expect(h.controller.phase == .idle, "The person's End returns straight to idle (#1070)")
        #expect(h.broker.hangUps == ["mock-session-1"])
        #expect(peer.closed)
        #expect(!peer.microphoneEnabled)
        #expect(!h.audio.active)
        #expect(!h.path.running)
        #expect(!h.controller.keepsConnectionInBackground)
        h.controller.dismiss()
        #expect(h.controller.phase == .idle)
    }

    /// #1070: the person's End, in every phase that holds the mic, tears the call down exactly once and returns
    /// straight to idle, so the call screen dismisses with no "Call ended" screen and no second tap.
    enum HangUpPhase: String, CaseIterable { case connecting, live, reconnecting, minimized }

    @Test(arguments: HangUpPhase.allCases)
    func oneEndTearsDownOnceAndDismisses(_ when: HangUpPhase) async {
        let h = VoiceHarness()
        var records: [CompanionVoiceCallRecord] = []
        var releases = 0
        h.controller.onFinalized = { records.append($0) }
        h.controller.onReleased = { releases += 1 }
        var phases: [CompanionVoicePhase] = []
        var startTask: Task<Void, Never>?
        switch when {
        case .connecting:
            h.broker.holdStart = true
            startTask = Task { await h.start() }
            while h.broker.heldCount == 0 { await Task.yield() }
            #expect(h.controller.phase == .connecting)
        case .live, .minimized:
            // Minimized (Hide) never touches the controller; End comes from the return capsule's End.
            await h.live()
        case .reconnecting:
            await h.live()
            h.peers.all.forEach { $0.connectsOnAnswer = false }
            h.path.change()
            await settle()
            #expect(h.controller.phase == .reconnecting)
        }
        h.controller.end()
        phases.append(h.controller.phase)
        if when == .connecting { h.broker.release(); await startTask?.value }
        await settle()
        #expect(phases == [.idle], "\(when): no finished phase is left on screen")
        #expect(h.controller.phase == .idle)
        #expect(!h.controller.isPresented, "\(when): the call screen goes away at once")
        #expect(records.count == 1, "\(when): finalized exactly once")
        #expect(records.first?.outcome == .ended(.hangup))
        #expect(releases == 1, "\(when): released exactly once")
        #expect(h.broker.hangUps == ["mock-session-1"], "\(when): the computer hears one hang-up")
        #expect(!h.audio.active)
        #expect(!h.path.running)
        #expect(h.controller.lines.isEmpty && h.controller.attention.isEmpty)
        // A second End (double tap, or the capsule and the call screen racing) does nothing more.
        h.controller.end()
        await settle()
        #expect(records.count == 1 && releases == 1 && h.broker.hangUps.count == 1)
    }

    /// Ends the person didn't ask for keep their readable outcome on the call screen.
    @Test func unrequestedEndsStillShowTheirOutcome() async {
        let h = VoiceHarness()
        await h.live()
        h.controller.handle(.ended(.revoked, sessionID: "mock-session-1"), hostID: "host-a")
        #expect(h.controller.phase == .ended(.revoked))
        #expect(h.controller.isPresented)
    }

    @Test(arguments: [
        ("hangup", CompanionVoiceEndReason.hangup), ("lifetime_cap", .lifetimeCap), ("revoked", .revoked),
        ("provider_error", .providerError), ("replaced", .replaced)
    ])
    func desktopEndReasons(raw: String, reason: CompanionVoiceEndReason) async {
        let h = VoiceHarness()
        await h.live()
        let event = CompanionVoiceWire.event(type: "voice.ended", payload: .object(["reason": .string(raw), "sessionId": .string("mock-session-1")]))
        #expect(event == .ended(reason, sessionID: "mock-session-1"))
        h.controller.handle(event!, hostID: "host-a")
        await settle()
        #expect(h.controller.phase == .ended(reason))
        #expect(!reason.message.isEmpty)
        // The computer ended it: no DELETE back.
        #expect(h.broker.hangUps.isEmpty)
        #expect(!h.audio.active)
    }

    @Test func eventsFromAnotherHostOrSessionAreIgnored() async {
        let h = VoiceHarness()
        await h.live()
        h.controller.handle(.ended(.revoked, sessionID: nil), hostID: "host-b")
        h.controller.handle(.ended(.revoked, sessionID: "old-session"), hostID: "host-a")
        #expect(h.controller.phase == .live)
    }

    @Test(arguments: [
        CompanionVoiceFailure.voiceOff, .keyMissing, .busy, .notPaired, .sessionGone, .renegotiateUnsupported,
        .updateDesktop, .unknown(code: "mystery"), .unknown(code: nil), .network
    ])
    func startFailuresAreReadableAndReleaseEverything(failure: CompanionVoiceFailure) async {
        let h = VoiceHarness()
        h.broker.startResults = [.fail(failure)]
        await h.start()
        #expect(h.controller.phase == .failed(failure))
        #expect(!failure.message.isEmpty)
        #expect(!failure.message.contains("desktop"))
        #expect(!h.audio.active)
        #expect(h.peer.closed)
        #expect(h.controller.isPresented)
    }

    @Test func disclosureRequiredShowsTheDisclosureAgainThenRetries() async {
        let h = VoiceHarness()
        h.broker.startResults = [.fail(.disclosureRequired)]
        await h.start()
        #expect(h.controller.phase == .disclosure)
        #expect(h.disclosure.acceptedVersion == 0)
        #expect(!h.audio.active)
        await h.controller.acceptDisclosure()
        #expect(h.controller.phase == .live)
        #expect(h.broker.starts.count == 2)
        #expect(h.broker.starts[0].clientSessionID != h.broker.starts[1].clientSessionID)
    }

    @Test func rateLimitBacksOffUntilRetryAfter() async {
        let h = VoiceHarness()
        h.broker.startResults = [.fail(.rateLimited(retryAfterSeconds: 30))]
        await h.start()
        #expect(h.controller.phase == .failed(.rateLimited(retryAfterSeconds: 30)))
        #expect(!h.controller.canStart)
        h.controller.dismiss()
        h.clock.advance(by: .seconds(10))
        await h.start()
        // Still backing off: no second request, and the remaining wait is shown.
        #expect(h.broker.starts.count == 1)
        #expect(h.controller.phase == .failed(.rateLimited(retryAfterSeconds: 20)))
        h.controller.dismiss()
        h.clock.advance(by: .seconds(20))
        #expect(h.controller.canStart)
        await h.live()
        #expect(h.broker.starts.count == 2)
    }

    @Test func networkChangeRestartsIceOnTheSameSession() async {
        let h = VoiceHarness()
        await h.live()
        await h.controller.reconnect()
        #expect(h.broker.reoffers.count == 1)
        #expect(h.broker.reoffers[0].sessionID == "mock-session-1")
        #expect(h.broker.reoffers[0].offer.contains("ice-restart"))
        #expect(h.controller.phase == .live)
        #expect(h.controller.sessionID == "mock-session-1")
        #expect(h.broker.starts.count == 1)
    }

    @Test func pathMonitorChangeEntersReconnecting() async {
        let h = VoiceHarness()
        await h.live()
        h.peers.all.forEach { $0.connectsOnAnswer = false }
        h.path.change()
        await settle()
        #expect(h.controller.phase == .reconnecting)
    }

    @Test(arguments: [CompanionVoiceFailure.renegotiateUnsupported, .sessionGone, .network])
    func refusedIceRestartResumesWithANewSession(failure: CompanionVoiceFailure) async {
        let h = VoiceHarness()
        await h.live()
        let first = h.peer
        h.broker.reofferResults = [.fail(failure)]
        await h.controller.reconnect()
        #expect(h.broker.starts.count == 2)
        #expect(h.broker.starts[1].resumeOf == "mock-session-1")
        #expect(h.broker.starts[1].clientSessionID == "client-2")
        #expect(first.closed)
        #expect(h.controller.sessionID == "mock-session-2")
        #expect(h.controller.phase == .live)
    }

    @Test func resumeIsPrimaryAfterTheFirstRefusedReoffer() async {
        let h = VoiceHarness()
        await h.live()
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        await h.controller.reconnect()
        #expect(h.broker.reoffers.count == 1)
        await h.controller.reconnect()
        // No second PUT: straight to resume.
        #expect(h.broker.reoffers.count == 1)
        #expect(h.broker.starts.map(\.resumeOf) == [nil, "mock-session-1", "mock-session-2"])
        #expect(Set(h.broker.starts.map(\.clientSessionID)).count == 3)
        #expect(h.controller.phase == .live)
    }

    @Test func replacedEndsAreSilent() async {
        let h = VoiceHarness()
        await h.live()
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        await h.controller.reconnect()
        #expect(h.controller.sessionID == "mock-session-2")
        h.controller.handle(.ended(.replaced, sessionID: "mock-session-1"), hostID: "host-a")
        h.controller.handle(.ended(.replaced, sessionID: nil), hostID: "host-a")
        #expect(h.controller.phase == .live)
        await settle()
        #expect(h.broker.hangUps.isEmpty)
    }

    @Test func afterTheResumeWindowAFreshSessionStarts() async {
        let h = VoiceHarness()
        await h.live()
        h.peers.connects = false
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        await h.controller.reconnect()
        #expect(h.controller.phase == .reconnecting)
        await h.clock.waitForSleeper(due: CompanionVoiceController.connectTimeout)
        h.peers.connects = true
        h.clock.advance(by: .seconds(61))
        await settle()
        #expect(h.broker.starts.map(\.resumeOf) == [nil, "mock-session-1", nil])
        #expect(h.controller.phase == .live)
        #expect(h.broker.hangUps == ["mock-session-2"])
    }

    @Test(arguments: [CompanionVoiceFailure.sessionGone, .resumeRefused])
    func refusedResumeFallsBackToAFreshSession(failure: CompanionVoiceFailure) async {
        let h = VoiceHarness()
        await h.live()
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        h.broker.startResults = [.fail(failure)]
        await h.controller.reconnect()
        #expect(h.broker.starts.map(\.resumeOf) == [nil, "mock-session-1", nil])
        #expect(h.controller.phase == .live)
        #expect(h.controller.sessionID == "mock-session-2")
    }

    @Test func chainLimitStartsAFreshChain() async {
        let h = VoiceHarness()
        await h.live()
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        for _ in 0..<(CompanionVoiceController.maximumChainResumes + 1) { await h.controller.reconnect() }
        let resumes = h.broker.starts.dropFirst().map(\.resumeOf)
        #expect(resumes.prefix(CompanionVoiceController.maximumChainResumes).allSatisfy { $0 != nil })
        #expect(resumes.last! == nil)
        #expect(h.controller.phase == .live)
    }

    @Test func outageEndsAfterOneFreshStartAndRetryStartsANewCall() async {
        let h = VoiceHarness()
        await h.live()
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        h.broker.startResults = [.fail(.network), .fail(.network)]
        await h.controller.reconnect()
        // Resume, then exactly one fresh start, then stop: never loop.
        #expect(h.broker.starts.map(\.resumeOf) == [nil, "mock-session-1", nil])
        #expect(h.controller.phase == .ended(.lostConnection))
        #expect(!h.audio.active)
        await settle()
        #expect(h.broker.hangUps == ["mock-session-1"])
        await h.controller.retry()
        #expect(h.controller.phase == .live)
        #expect(h.broker.starts.count == 4)
        #expect(h.broker.starts[3].resumeOf == nil)
    }

    @Test func notPairedDuringResumeEndsWithoutAFreshStart() async {
        let h = VoiceHarness()
        await h.live()
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        h.broker.startResults = [.fail(.notPaired)]
        await h.controller.reconnect()
        #expect(h.broker.starts.count == 2)
        #expect(h.controller.phase == .failed(.notPaired))
        #expect(!h.audio.active)
    }

    @Test func rateLimitedPUTWaitsBeforeResumeAndPreservesIdentity() async {
        let h = VoiceHarness()
        await h.live()
        h.broker.reofferResults = [.fail(.rateLimited(retryAfterSeconds: 5))]
        let task = Task { await h.controller.reconnect() }
        await h.clock.waitForSleeper(due: .seconds(5))
        #expect(h.broker.reoffers.count == 1 && h.broker.starts.count == 1)
        h.clock.advance(by: .seconds(4))
        await settle()
        #expect(h.broker.reoffers.count == 1 && h.broker.starts.count == 1)
        h.clock.advance(by: .seconds(1))
        await task.value
        #expect(h.broker.reoffers.count == 1)
        #expect(h.broker.starts.map(\.resumeOf) == [nil, "mock-session-1"])
        #expect(h.controller.phase == .live)
    }

    @Test(arguments: [0, 60, 3600, Int.max])
    func excessivePUTBackoffSurfacesWithoutFreshStart(_ seconds: Int) async {
        let h = VoiceHarness()
        await h.live()
        h.broker.reofferResults = [.fail(.rateLimited(retryAfterSeconds: seconds))]
        await h.controller.reconnect()
        #expect(h.broker.reoffers.count == 1 && h.broker.starts.count == 1)
        #expect(h.controller.phase == .failed(.rateLimited(retryAfterSeconds: seconds)))
        #expect(!h.audio.active && !h.path.running)
    }

    @Test func shutdownDuringPUTBackoffNeverResumes() async {
        let h = VoiceHarness()
        await h.live()
        h.broker.reofferResults = [.fail(.rateLimited(retryAfterSeconds: 5))]
        let task = Task { await h.controller.reconnect() }
        await h.clock.waitForSleeper(due: .seconds(5))
        h.controller.shutdown()
        h.clock.advance(by: .seconds(5))
        await task.value
        #expect(h.broker.reoffers.count == 1 && h.broker.starts.count == 1)
        #expect(h.controller.phase == .ended(.stoppedOnPhone))
        #expect(!h.audio.active && !h.path.running && h.peer.closed)
    }

    @Test func rateLimitedPUTThenLimitedResumeDoesNotRetryOrStartFresh() async {
        let h = VoiceHarness()
        await h.live()
        h.broker.reofferResults = [.fail(.rateLimited(retryAfterSeconds: 5))]
        h.broker.startResults = [.fail(.rateLimited(retryAfterSeconds: 10))]
        let task = Task { await h.controller.reconnect() }
        await h.clock.waitForSleeper(due: .seconds(5))
        h.clock.advance(by: .seconds(5))
        await task.value
        #expect(h.broker.reoffers.count == 1)
        #expect(h.broker.starts.map(\.resumeOf) == [nil, "mock-session-1"])
        #expect(h.controller.phase == .failed(.rateLimited(retryAfterSeconds: 10)))
    }

    @Test(arguments: [false, true], [60, 61])
    func delayedRateLimitWakeNeverStartsFresh(resumePOST: Bool, wakeSeconds: Int) async {
        let h = VoiceHarness()
        var records: [CompanionVoiceCallRecord] = []
        h.controller.onFinalized = { records.append($0) }
        await h.live()
        if resumePOST {
            h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
            h.broker.startResults = [.fail(.rateLimited(retryAfterSeconds: 5))]
        } else {
            h.broker.reofferResults = [.fail(.rateLimited(retryAfterSeconds: 5))]
        }
        let task = Task { await h.controller.reconnect() }
        await h.clock.waitForSleeper(due: .seconds(5))
        let count = h.broker.starts.count
        h.clock.advance(by: .seconds(wakeSeconds))
        await task.value
        await settle()
        #expect(h.controller.phase == .failed(.rateLimited(retryAfterSeconds: 5)))
        #expect(h.broker.starts.count == count && h.broker.reoffers.count == 1)
        #expect(h.broker.starts.filter { $0.resumeOf == nil }.count == 1)
        #expect(!h.audio.active && !h.path.running)
        #expect(h.peers.all.allSatisfy { $0.closed && !$0.microphoneEnabled })
        h.controller.shutdown()
        #expect(records.count == 1)
    }

    @Test func rateLimitedResumeWaitsForRetryAfterThenTriesOnce() async {
        let h = VoiceHarness()
        await h.live()
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        h.broker.startResults = [.fail(.rateLimited(retryAfterSeconds: 5))]
        let task = Task { await h.controller.reconnect() }
        await h.clock.waitForSleeper(due: .seconds(5))
        #expect(h.broker.starts.count == 2)
        #expect(h.controller.phase == .reconnecting)
        h.clock.advance(by: .seconds(5))
        await task.value
        #expect(h.broker.starts.map(\.resumeOf) == [nil, "mock-session-1", "mock-session-1"])
        #expect(h.controller.phase == .live)
    }

    @Test func secondRateLimitEndsTheCallWithItsWait() async {
        let h = VoiceHarness()
        await h.live()
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        h.broker.startResults = [.fail(.rateLimited(retryAfterSeconds: 5)), .fail(.rateLimited(retryAfterSeconds: 30))]
        let task = Task { await h.controller.reconnect() }
        await h.clock.waitForSleeper(due: .seconds(5))
        h.clock.advance(by: .seconds(5))
        await task.value
        #expect(h.broker.starts.count == 3)
        #expect(h.controller.phase == .failed(.rateLimited(retryAfterSeconds: 30)))
        #expect(!h.controller.canStart)
    }

    @Test func anotherNetworkChangeDuringAnOutageDoesNotRestartIt() async {
        let h = VoiceHarness()
        await h.live()
        h.peers.connects = false
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        await h.controller.reconnect()
        #expect(h.controller.phase == .reconnecting)
        h.path.change()
        await h.controller.reconnect()
        await settle()
        #expect(h.broker.starts.count == 2)
        #expect(h.broker.reoffers.count == 1)
    }

    @Test func terminalErrorDuringResumeFailsTheCall() async {
        let h = VoiceHarness()
        await h.live()
        h.broker.reofferResults = [.fail(.voiceOff)]
        await h.controller.reconnect()
        #expect(h.controller.phase == .failed(.voiceOff))
        #expect(h.broker.starts.count == 1)
    }

    @Test func peerThatNeverConnectsResumesAfterTheDeadline() async {
        let h = VoiceHarness()
        h.peers.connects = false
        await h.start()
        #expect(h.controller.phase == .connecting)
        await h.clock.waitForSleeper(due: CompanionVoiceController.connectTimeout)
        h.peers.connects = true
        h.clock.advance(by: CompanionVoiceController.connectTimeout)
        await settle()
        #expect(h.broker.starts.count == 2)
        #expect(h.broker.starts[1].resumeOf == "mock-session-1")
        #expect(h.controller.phase == .live)
    }

    @Test func peerDropWhileLiveReconnects() async {
        let h = VoiceHarness()
        await h.live()
        h.peer.drop()
        await settle()
        #expect(h.broker.reoffers.count == 1)
        #expect(h.controller.phase == .live)
    }

    @Test func supersededStartHangsUpItsOrphanSession() async {
        let h = VoiceHarness()
        h.broker.holdStart = true
        let task = Task { await h.start() }
        while h.broker.heldCount == 0 { await Task.yield() }
        h.controller.end()
        h.broker.release()
        await task.value
        await settle()
        #expect(h.controller.phase == .idle, "The person's End returns straight to idle (#1070)")
        #expect(h.broker.hangUps == ["mock-session-1"])
        #expect(!h.audio.active)
    }

    @Test func muteInterruptionAndRouteLoss() async {
        let h = VoiceHarness()
        await h.live()
        h.controller.toggleMute()
        #expect(h.controller.isMuted && !h.peer.microphoneEnabled)
        h.controller.toggleMute()
        #expect(!h.controller.isMuted && h.peer.microphoneEnabled)

        h.audio.send(.interruptionBegan)
        #expect(h.controller.isInterrupted && !h.peer.microphoneEnabled)
        h.audio.send(.interruptionEnded(shouldResume: false))
        #expect(h.controller.isInterrupted)
        h.controller.resumeAfterInterruption()
        #expect(!h.controller.isInterrupted && h.peer.microphoneEnabled)

        h.controller.setSpeaker(true)
        #expect(h.controller.route == .speaker)
        h.audio.send(.routeChanged(.receiver, deviceRemoved: true))
        #expect(h.controller.route == .receiver)
        #expect(h.controller.isMuted && !h.peer.microphoneEnabled)
        h.controller.toggleMute()
        #expect(!h.controller.isMuted)
    }

    @Test func interruptionThatResumesUnmutesUnlessThePersonMuted() async {
        let h = VoiceHarness()
        await h.live()
        h.controller.toggleMute()
        h.audio.send(.interruptionBegan)
        h.audio.send(.interruptionEnded(shouldResume: true))
        #expect(!h.controller.isInterrupted)
        #expect(h.controller.isMuted)
    }

    @Test func transcriptDeltasJoinTheirLine() async {
        let h = VoiceHarness()
        await h.live()
        for event in [
            CompanionVoiceEvent.transcript(speaker: .person, text: "Hi", itemID: "u1", isFinal: true, sessionID: nil),
            .transcript(speaker: .voice, text: "Hello ", itemID: "a1", isFinal: false, sessionID: nil),
            .transcript(speaker: .voice, text: "there.", itemID: "a1", isFinal: true, sessionID: nil),
            .transcript(speaker: .voice, text: "Next.", itemID: "a2", isFinal: true, sessionID: nil)
        ] { h.controller.handle(event, hostID: "host-a") }
        // Consecutive turns by the Dispatcher join into one line.
        #expect(h.controller.lines.map(\.text) == ["Hi", "Hello there. Next."])
        #expect(h.controller.lines.map(\.speaker) == [.person, .voice])
        h.peer.level = 0.8
        #expect(await h.controller.remoteAudioLevel() == 0.8)
        // The phone keeps no transcript after the call; the computer stores it.
        h.controller.end()
        #expect(h.controller.lines.isEmpty)
        #expect(await h.controller.remoteAudioLevel() == 0)
    }

    @Test func modeAndAttentionNeverAnswerAnything() async {
        let h = VoiceHarness()
        var raised: [CompanionVoiceAttention] = []
        h.controller.onAttention = { raised.append($0) }
        await h.live()
        h.controller.handle(.mode(standby: true, sessionID: nil), hostID: "host-a")
        #expect(h.controller.isStandby)
        h.controller.handle(.attention(agentID: "builder", sessionID: nil), hostID: "host-a")
        h.controller.handle(.attention(agentID: "builder", sessionID: nil), hostID: "host-a")
        #expect(raised.count == 2)
        #expect(h.controller.attention == [CompanionVoiceAttention(hostID: "host-a", agentID: "builder")])
        // Attention only raises UI: no broker traffic and the call carries on.
        #expect(h.broker.starts.count == 1 && h.broker.reoffers.isEmpty && h.broker.hangUps.isEmpty)
        #expect(h.controller.phase == .live)
    }

    @Test func attentionResolutionCoversNormalAgentHelperAndUnknownWithoutLeakingIDs() {
        let projectTarget = CompanionTarget(hostID: "host-a", projectID: "proj-1", agentID: "durable_builder_1")
        let builder = CompanionAgent(id: projectTarget, name: "Builder", subtitle: "", status: .approval)
        let dispatcherTarget = CompanionTarget(hostID: "host-a", projectID: CompanionDispatcher.defaultProjectID, agentID: "durable_disp_1")
        let dispatcher = CompanionAgent(id: dispatcherTarget, name: "Coordinator", subtitle: "", status: .working, isDispatcher: true)
        let helperApproval = CompanionApproval(id: "req-1", toolName: "Bash", summary: "Run tests", title: "Run tests",
                                               options: [.init(id: "allow", label: "Allow", kind: .allowOnce),
                                                         .init(id: "deny", label: "Deny", kind: .rejectOnce)])
        let helper = CompanionDispatcherHelperPermission(hostID: "host-a", agentID: "durable_helper_1", label: "Build helper", approval: helperApproval)
        let blankLabelHelper = CompanionDispatcherHelperPermission(hostID: "host-a", agentID: "durable_helper_blank", label: "   ", approval: helperApproval)
        let lifecycleHelper = CompanionHelperRequest(id: "hreq-1", hostID: "host-a", projectID: "proj-1", kind: .dispose,
                                                     requesterID: "durable_builder_1", requesterName: "Builder",
                                                     helperID: "durable_lifecycle_helper", helperName: "Audit helper", summary: "Dispose helper")
        var host = CompanionHost(id: "host-a", name: "Studio", endpoint: "", connection: .connected,
                                 projects: [.init(id: "proj-1", name: "Repo", agents: [builder])])
        host.dispatcher = .init(enabled: true, agent: dispatcher)
        host.dispatcherHelperPermissions = [helper, blankLabelHelper]
        host.helperRequests = [lifecycleHelper]

        let normal = CompanionVoiceAttention(hostID: "host-a", agentID: "durable_builder_1").resolve(on: host)
        #expect(normal.target == projectTarget)
        #expect(normal.helperPermission == nil)
        #expect(normal.agentName == "Builder")

        let disp = CompanionVoiceAttention(hostID: "host-a", agentID: "durable_disp_1").resolve(on: host)
        #expect(disp.target == dispatcherTarget)
        #expect(disp.helperPermission == nil)
        #expect(disp.agentName == "Coordinator")

        let resolvedHelper = CompanionVoiceAttention(hostID: "host-a", agentID: "durable_helper_1").resolve(on: host)
        #expect(resolvedHelper.target == nil)
        #expect(resolvedHelper.helperPermission == helper)
        #expect(resolvedHelper.agentName == "Build helper")

        let resolvedBlankHelper = CompanionVoiceAttention(hostID: "host-a", agentID: "durable_helper_blank").resolve(on: host)
        #expect(resolvedBlankHelper.target == nil)
        #expect(resolvedBlankHelper.helperPermission == blankLabelHelper)
        #expect(resolvedBlankHelper.agentName == "Dispatcher helper")

        let resolvedLifecycle = CompanionVoiceAttention(hostID: "host-a", agentID: "durable_lifecycle_helper").resolve(on: host)
        #expect(resolvedLifecycle.target == nil)
        #expect(resolvedLifecycle.helperPermission == nil)
        #expect(resolvedLifecycle.agentName == "Audit helper")

        let unknown = CompanionVoiceAttention(hostID: "host-a", agentID: "durable_1793551471435_unlisted").resolve(on: host)
        #expect(unknown.target == nil)
        #expect(unknown.helperPermission == nil)
        #expect(unknown.agentName == CompanionVoiceAttention.fallbackAgentName)
        #expect(!unknown.agentName.contains("durable_"))

        let wrongHost = CompanionVoiceAttention(hostID: "host-other", agentID: "durable_builder_1").resolve(on: host)
        #expect(wrongHost.target == nil && wrongHost.helperPermission == nil && wrongHost.agentName == CompanionVoiceAttention.fallbackAgentName)

        let noHost = CompanionVoiceAttention(hostID: "host-a", agentID: "durable_builder_1").resolve(on: nil)
        #expect(noHost.target == nil && noHost.helperPermission == nil && noHost.agentName == CompanionVoiceAttention.fallbackAgentName)
    }

    @Test func teardownOnSettingOffUnpairBackgroundAndTermination() async {
        for stop in 0..<4 {
            let h = VoiceHarness()
            await h.live()
            switch stop {
            case 0: h.controller.settingDisabled()
            case 1: h.controller.hostRemoved("host-b"); #expect(h.controller.phase == .live); h.controller.hostRemoved("host-a")
            case 2: h.controller.sceneBackgrounded(); #expect(h.controller.phase == .live); h.controller.terminate()
            default: h.controller.terminate()
            }
            await settle()
            #expect(h.controller.phase == .ended(.stoppedOnPhone))
            #expect(h.broker.hangUps == ["mock-session-1"])
            #expect(!h.audio.active && !h.peer.microphoneEnabled)
        }
    }

    /// Backgrounding never hangs up a call the person started, connecting included; only a pending disclosure goes.
    @Test func backgroundKeepsAConnectingCallAndDropsOnlyTheDisclosure() async {
        let h = VoiceHarness()
        h.peers.connects = false
        await h.start()
        #expect(h.controller.phase == .connecting)
        h.controller.sceneBackgrounded()
        await settle()
        #expect(h.controller.phase == .connecting)
        #expect(h.audio.active && h.broker.hangUps.isEmpty)
        #expect(h.controller.keepsConnectionInBackground)

        let d = VoiceHarness(accepted: false)
        await d.start()
        d.controller.sceneBackgrounded()
        #expect(d.controller.phase == .idle)
        #expect(d.broker.starts.isEmpty)
    }

    // MARK: After-call finalization

    enum TerminalPath: CaseIterable, Sendable {
        case hangUp, desktopEnded, providerError, lifetimeCap, startFailed, lostConnection, notPairedOnResume
        case audioReset, settingOff, unpaired, terminated
    }

    /// Every real end finalizes exactly once. Later ends, events, End, Close or termination add nothing,
    /// and finalizing starts no session and replays nothing.
    @Test(arguments: TerminalPath.allCases)
    func everyTerminalPathFinalizesExactlyOnce(_ path: TerminalPath) async {
        let h = VoiceHarness()
        var records: [CompanionVoiceCallRecord] = []
        h.controller.onFinalized = { records.append($0) }
        if path == .startFailed { h.broker.startResults = [.fail(.voiceOff)] }
        await h.start()
        switch path {
        case .hangUp: h.controller.end()
        case .desktopEnded: h.controller.handle(.ended(.hangup, sessionID: "mock-session-1"), hostID: "host-a")
        case .providerError: h.controller.handle(.ended(.providerError, sessionID: nil), hostID: "host-a")
        case .lifetimeCap: h.controller.handle(.ended(.lifetimeCap, sessionID: "mock-session-1"), hostID: "host-a")
        case .startFailed: break
        case .lostConnection:
            h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
            h.broker.startResults = [.fail(.network), .fail(.network)]
            await h.controller.reconnect()
        case .notPairedOnResume:
            h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
            h.broker.startResults = [.fail(.notPaired)]
            await h.controller.reconnect()
        case .audioReset:
            h.audio.activationFails = true
            h.audio.send(.reset)
        case .settingOff: h.controller.settingDisabled()
        case .unpaired: h.controller.hostRemoved("host-a")
        case .terminated: h.controller.terminate()
        }
        await settle()
        // The person's own End returns straight to idle (#1070); every other end keeps its outcome on screen.
        #expect(path == .hangUp ? h.controller.phase == .idle : h.controller.phase.isFinished, "\(path)")
        #expect(records.count == 1, "\(path)")
        #expect(records.first?.hostID == "host-a")
        #expect(records.first?.outcome == (path == .hangUp ? .ended(.hangup) : h.controller.phase))
        #expect(records.first?.sessionIDs == (path == .startFailed ? [] : ["mock-session-1"]))
        let starts = h.broker.starts.count
        let hangUps = h.broker.hangUps.count

        // Duplicates of every kind after the end.
        h.controller.handle(.ended(.hangup, sessionID: "mock-session-1"), hostID: "host-a")
        h.controller.handle(.ended(.providerError, sessionID: nil), hostID: "host-a")
        h.controller.end()
        h.controller.terminate()
        h.controller.settingDisabled()
        h.controller.hostRemoved("host-a")
        h.controller.sceneBackgrounded()
        h.controller.dismiss()
        await settle()
        #expect(records.count == 1, "\(path): no duplicate finalization")
        #expect(h.broker.starts.count == starts, "\(path): finalizing starts no session")
        #expect(h.broker.hangUps.count == hangUps, "\(path): nothing replayed")
        #expect(h.controller.phase == .idle)
    }

    /// `cleared` takes every call-screen card, including ones for requests this phone can't see resolve (#1042).
    @Test func clearedDropsEveryAttentionCardForThisCallOnly() async {
        let h = VoiceHarness()
        var raised = 0
        h.controller.onAttention = { _ in raised += 1 }
        await h.live()
        h.controller.handle(.attention(agentID: "builder", sessionID: "mock-session-1"), hostID: "host-a")
        h.controller.handle(.attention(agentID: "helper", sessionID: nil), hostID: "host-a")
        #expect(h.controller.attention.count == 2)
        h.controller.handle(.attentionCleared(sessionID: "mock-session-1"), hostID: "host-b")
        h.controller.handle(.attentionCleared(sessionID: "another-session"), hostID: "host-a")
        #expect(h.controller.attention.count == 2, "Another computer's or an earlier session's clear is not ours")
        h.controller.handle(.attentionCleared(sessionID: "mock-session-1"), hostID: "host-a")
        #expect(h.controller.attention.isEmpty)
        #expect(raised == 2, "Clearing asks for no notification or approval UI")
        // A later request shows again, and the call never stopped.
        h.controller.handle(.attention(agentID: "builder", sessionID: nil), hostID: "host-a")
        #expect(h.controller.attention == [CompanionVoiceAttention(hostID: "host-a", agentID: "builder")])
        #expect(h.controller.phase.holdsMicrophone && h.broker.hangUps.isEmpty)
        h.controller.end()
    }

    /// End returns before the slow media release; the release then runs once, close before deactivate (#1079).
    @Test func hangUpDefersTheReleaseAndStillReleasesOnceInOrder() async {
        let h = VoiceHarness()
        let deferred = DeferredReleases()
        h.controller.deferRelease = deferred.add
        await h.live()
        let peer = h.peer
        var order: [String] = []
        peer.onClose = { order.append("close") }
        h.audio.onDeactivate = { order.append("deactivate") }
        h.controller.end()
        #expect(h.controller.phase == .idle)
        #expect(order.isEmpty && peer.closeCount == 0, "Nothing slow ran inside End")
        #expect(!peer.microphoneEnabled && !peer.remoteAudioEnabled, "Silent at once")
        deferred.runAll()
        deferred.runAll()
        #expect(order == ["close", "deactivate"])
        #expect(peer.closeCount == 1)
        h.controller.end()
        deferred.runAll()
        #expect(order == ["close", "deactivate"], "A second End releases nothing")
    }

    @Test func aWaitingReleaseRunsBeforeTheNextCallTakesTheAudio() async {
        let h = VoiceHarness()
        let deferred = DeferredReleases()
        h.controller.deferRelease = deferred.add
        await h.live()
        let first = h.peer
        h.controller.end()
        await h.live()
        #expect(first.closeCount == 1, "Flushed by the new call")
        #expect(h.audio.active && h.audio.activations == 2 && h.audio.deactivations == 1)
        // The old release firing late must not touch the new call.
        deferred.runAll()
        #expect(h.audio.active && h.audio.deactivations == 1 && h.peer.closeCount == 0 && first.closeCount == 1)
        h.controller.end()
        deferred.runAll()
    }

    @Test func shutdownAndTerminationReleaseWithoutWaiting() async {
        for terminate in [true, false] {
            let h = VoiceHarness()
            let deferred = DeferredReleases()
            h.controller.deferRelease = deferred.add
            await h.live()
            let peer = h.peer
            if terminate { h.controller.terminate() } else { h.controller.shutdown() }
            #expect(peer.closeCount == 1 && !h.audio.active, "No later turn is promised")
            let released = h.audio.deactivations
            deferred.runAll()
            #expect(peer.closeCount == 1 && h.audio.deactivations == released)
        }
    }

    @Test func theSystemCallPathReleasesItsAudioBeforeTheSystemEndAndClosesOnce() async {
        let system = RecordingSystemCall()
        let audio = CompanionMockVoiceAudio()
        let peer = CompanionMockVoicePeer()
        let deferred = DeferredReleases()
        let controller = CompanionVoiceController(
            broker: CompanionMockVoiceBroker(), makePeer: { peer }, audio: audio, pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion), systemCall: system)
        controller.deferRelease = deferred.add
        await controller.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi")
        #expect(controller.phase == .live && controller.usesSystemCall)
        var endsWhenAudioReleased: Int?
        audio.onDeactivate = { endsWhenAudioReleased = system.ends.count }
        controller.end()
        #expect(endsWhenAudioReleased == 0 && system.ends.count == 1)
        #expect(peer.closeCount == 0)
        deferred.runAll()
        #expect(peer.closeCount == 1 && audio.deactivations == 1, "The system path never deactivates a second time")
    }

    /// Mute, approvals, hide/navigation (no controller call at all), backgrounding, interruptions, route loss and
    /// a network switch keep the same call; it finalizes once at the real end with every session it used.
    @Test func ordinaryCallEventsNeverFinalize() async {
        let h = VoiceHarness()
        var records: [CompanionVoiceCallRecord] = []
        h.controller.onFinalized = { records.append($0) }
        await h.live()
        h.controller.toggleMute(); h.controller.toggleMute()
        h.controller.handle(.attention(agentID: "builder", sessionID: "mock-session-1"), hostID: "host-a")
        h.controller.clearAttention(.init(hostID: "host-a", agentID: "builder"))
        h.controller.sceneBackgrounded()
        h.audio.send(.interruptionBegan); h.audio.send(.interruptionEnded(shouldResume: true))
        h.audio.send(.routeChanged(.receiver, deviceRemoved: true))
        h.controller.handle(.mode(standby: true, sessionID: nil), hostID: "host-a")
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        await h.controller.reconnect()
        h.controller.handle(.ended(.replaced, sessionID: "mock-session-1"), hostID: "host-a")
        await settle()
        #expect(records.isEmpty)
        #expect(h.controller.phase == .live)
        #expect(h.controller.sessionID == "mock-session-2")
        #expect(h.broker.hangUps.isEmpty)

        h.controller.end()
        await settle()
        #expect(records.count == 1)
        #expect(records.first?.sessionIDs == ["mock-session-1", "mock-session-2"])
        #expect(records.first?.lastSessionID == "mock-session-2")
        #expect(records.first?.outcome == .ended(.hangup))
    }

    /// Retry is a new call with its own single finalization; a disclosure cancelled before anything started
    /// finalizes nothing.
    @Test func retryIsANewCallAndAnUnstartedDisclosureFinalizesNothing() async {
        let h = VoiceHarness()
        var records: [CompanionVoiceCallRecord] = []
        h.controller.onFinalized = { records.append($0) }
        await h.live()
        h.controller.handle(.ended(.providerError, sessionID: "mock-session-1"), hostID: "host-a")
        await h.controller.retry()
        #expect(h.controller.phase == .live)
        h.controller.end()
        await settle()
        #expect(records.map(\.sessionIDs) == [["mock-session-1"], ["mock-session-2"]])

        let d = VoiceHarness(accepted: false)
        var none: [CompanionVoiceCallRecord] = []
        d.controller.onFinalized = { none.append($0) }
        await d.start()
        d.controller.end()
        #expect(none.isEmpty)
    }

    /// The computer asks for a newer disclosure during a resume; cancelling it ends a call that reached the computer,
    /// once.
    @Test func cancellingAReshownDisclosureFinalizesOnce() async {
        let h = VoiceHarness()
        var records: [CompanionVoiceCallRecord] = []
        h.controller.onFinalized = { records.append($0) }
        await h.live()
        h.controller.handle(.transcript(speaker: .person, text: "Private conversation", itemID: "u1", isFinal: true, sessionID: "mock-session-1"), hostID: "host-a")
        #expect(!h.controller.lines.isEmpty)
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        h.broker.startResults = [.fail(.disclosureRequired)]
        await h.controller.reconnect()
        await settle()
        #expect(h.controller.phase == .disclosure)
        #expect(h.broker.hangUps == ["mock-session-1"])
        #expect(records.isEmpty)
        h.controller.end()
        h.controller.dismiss()
        await settle()
        #expect(records == [.init(hostID: "host-a", sessionIDs: ["mock-session-1"], outcome: .ended(.stoppedOnPhone))])
        #expect(h.broker.starts.count == 2)
        #expect(h.controller.lines.isEmpty)
    }
}

@Suite struct CompanionVoiceWireTests {
    private func response(_ status: Int, _ json: String, retryAfter: Int? = nil) -> AnnexHTTPResponse {
        AnnexHTTPResponse(status: status, data: Data(json.utf8), retryAfter: retryAfter)
    }

    @Test func startBodyCarriesOnlyTheContractFields() throws {
        let data = CompanionVoiceWire.startBody(.init(offerSDP: "v=0 offer", clientSessionID: "c1", disclosureVersion: 1, resumeOf: "s0"))
        let json = try JSONDecoder().decode(AnnexJSON.self, from: data)
        #expect(json == .object(["offerSdp": .string("v=0 offer"), "clientSessionId": .string("c1"),
                                 "disclosureVersion": .integer(1), "resumeOf": .string("s0"), "capabilities": .array([.string("provider_reason")])]))
        let fresh = try JSONDecoder().decode(AnnexJSON.self, from: CompanionVoiceWire.startBody(.init(offerSDP: "o", clientSessionID: "c", disclosureVersion: 1, resumeOf: nil)))
        #expect(fresh["resumeOf"] == nil)
        #expect(fresh["capabilities"] == .array([.string("provider_reason"), .string("replace_own")]))
        // Ancient desktops reject capabilities: the negotiated bad_request retry must omit both opt-ins.
        for resumeOf in [nil, "s0"] as [String?] {
            let legacy = try JSONDecoder().decode(AnnexJSON.self, from: CompanionVoiceWire.startBody(
                .init(offerSDP: "o", clientSessionID: "c", disclosureVersion: 1, resumeOf: resumeOf), providerReason: false))
            #expect(legacy["capabilities"] == nil)
            #expect(legacy["resumeOf"] == resumeOf.map(AnnexJSON.string))
        }
        // The proposed voiceId is not agreed: a chosen voice never reaches the wire.
        let voiced = try JSONDecoder().decode(AnnexJSON.self, from: CompanionVoiceWire.startBody(.init(offerSDP: "o", clientSessionID: "c", disclosureVersion: 1, resumeOf: nil, voiceID: "marin")))
        #expect(voiced == fresh)
        #expect(try JSONDecoder().decode(AnnexJSON.self, from: CompanionVoiceWire.reofferBody(offerSDP: "o2")) == .object(["offerSdp": .string("o2")]))
    }

    @Test func sessionDecodingToleratesUnknownFieldsAndRenames() throws {
        let a = try CompanionVoiceWire.session(from: response(200, #"{"sessionId":"s1","answerSdp":"v=0 a","expiresAt":"2026-12-07T10:00:00Z","extra":{"x":1}}"#))
        #expect(a.sessionID == "s1" && a.answerSDP == "v=0 a")
        #expect(a.expiresAt == ISO8601DateFormatter().date(from: "2026-12-07T10:00:00Z"))
        let b = try CompanionVoiceWire.session(from: response(201, #"{"id":"s2","answer":{"type":"answer","sdp":"v=0 b"},"expires_at":1796637600000}"#))
        #expect(b.sessionID == "s2" && b.answerSDP == "v=0 b")
        #expect(b.expiresAt == Date(timeIntervalSince1970: 1_796_637_600))
        #expect(try CompanionVoiceWire.answer(from: response(200, #"{"answerSdp":"v=0 c","ignored":true}"#)) == "v=0 c")
        #expect(throws: CompanionVoiceFailure.unknown(code: "malformed_response")) {
            try CompanionVoiceWire.session(from: response(200, #"{"sessionId":"s1"}"#))
        }
        #expect(throws: CompanionVoiceFailure.unknown(code: "malformed_response")) {
            try CompanionVoiceWire.session(from: response(200, "not json"))
        }
    }

    @Test(arguments: [
        ("voice_off", 403, CompanionVoiceFailure.voiceOff), ("key_missing", 409, .keyMissing),
        ("disclosure_required", 428, .disclosureRequired), ("busy", 409, .busy),
        ("rate_limited", 429, .rateLimited(retryAfterSeconds: 42)), ("not_paired", 401, .notPaired),
        ("session_gone", 404, .sessionGone), ("renegotiate_unsupported", 409, .renegotiateUnsupported),
        ("resume_refused", 409, .resumeRefused)
    ])
    func everyErrorCode(code: String, status: Int, expected: CompanionVoiceFailure) {
        #expect(CompanionVoiceWire.failure(from: response(status, #"{"error":"\#(code)","message":"ignored"}"#, retryAfter: 42)) == expected)
        // Nested `{error:{code}}` is accepted too.
        #expect(CompanionVoiceWire.failure(from: response(status, #"{"error":{"code":"\#(code)"}}"#, retryAfter: 42)) == expected)
    }

    @Test func unknownCodesMissingRoutesAndRateLimitDefaults() {
        #expect(CompanionVoiceWire.failure(from: response(404, #"{"error":"not_found"}"#)) == .updateDesktop)
        #expect(CompanionVoiceWire.failure(from: response(404, "")) == .updateDesktop)
        #expect(CompanionVoiceWire.failure(from: response(400, #"{"error":"brand_new_code"}"#)) == .unknown(code: "brand_new_code"))
        #expect(CompanionVoiceWire.failure(from: response(500, "")) == .unknown(code: "server_500"))
        #expect(CompanionVoiceWire.failure(from: response(429, "")) == .rateLimited(retryAfterSeconds: 60))
        #expect(CompanionVoiceWire.failure(from: response(429, #"{"error":"rate_limited"}"#, retryAfter: 99_999)) == .rateLimited(retryAfterSeconds: 3600))
        // A hostile code never reaches the UI verbatim.
        #expect(CompanionVoiceWire.failure(from: response(400, #"{"error":"<script>alert(1)</script>"}"#)) == .unknown(code: "http_400"))
    }

    @Test func transportErrorsMapToReadableFailures() {
        #expect(CompanionVoiceWire.failure(from: AnnexTransportError.unsupportedCapability("voice")) == .updateDesktop)
        #expect(CompanionVoiceWire.failure(from: AnnexTransportError.credentialMissing) == .notPaired)
        #expect(CompanionVoiceWire.failure(from: AnnexTransportError.rejected(status: 401, code: "peer_not_paired")) == .notPaired)
        #expect(CompanionVoiceWire.failure(from: AnnexTransportError.rateLimited(code: nil, retryAfterSeconds: 5)) == .rateLimited(retryAfterSeconds: 5))
        #expect(CompanionVoiceWire.failure(from: URLError(.notConnectedToInternet)) == .network)
    }

    @Test func eventsAcceptSpellingsAndIgnoreUnknowns() {
        let transcript = AnnexJSON.object(["speaker": .string("assistant"), "delta": .string("Hi"), "itemId": .string("a1"),
                                           "sessionId": .string("s1"), "future": .bool(true)])
        let expected = CompanionVoiceEvent.transcript(speaker: .voice, text: "Hi", itemID: "a1", isFinal: false, sessionID: "s1")
        #expect(CompanionVoiceWire.event(type: "voice.transcript", payload: transcript) == expected)
        #expect(CompanionVoiceWire.event(type: "voice:transcript", payload: transcript) == expected)
        #expect(CompanionVoiceWire.event(type: "voice.transcript", payload: .object(["role": .string("user"), "text": .string("Yo"), "final": .bool(true)]))
                == .transcript(speaker: .person, text: "Yo", itemID: nil, isFinal: true, sessionID: nil))
        #expect(CompanionVoiceWire.event(type: "voice.transcript", payload: .object(["speaker": .string("robot"), "delta": .string("x")])) == nil)
        #expect(CompanionVoiceWire.event(type: "voice.mode", payload: .object(["mode": .string("standby")])) == .mode(standby: true, sessionID: nil))
        #expect(CompanionVoiceWire.event(type: "voice.mode", payload: .object(["mode": .string("active")])) == .mode(standby: false, sessionID: nil))
        #expect(CompanionVoiceWire.event(type: "voice.mode", payload: .object(["mode": .string("dancing")])) == nil)
        #expect(CompanionVoiceWire.event(type: "voice.ended", payload: .object(["reason": .string("brand_new")])) == .ended(.other("brand_new"), sessionID: nil))
        #expect(CompanionVoiceWire.event(type: "voice.attention", payload: .object(["kind": .string("approval"), "agentId": .string("builder")]))
                == .attention(agentID: "builder", sessionID: nil))
        #expect(CompanionVoiceWire.event(type: "voice.attention", payload: .object(["kind": .string("question"), "agentId": .string("builder")])) == nil)
        #expect(CompanionVoiceWire.event(type: "voice.attention", payload: .object(["kind": .string("cleared"), "agentId": .string("builder"), "sessionId": .string("s1")]))
                == .attentionCleared(sessionID: "s1"))
        #expect(CompanionVoiceWire.event(type: "voice.attention", payload: .object(["kind": .string("cleared")])) == .attentionCleared(sessionID: nil))
        #expect(CompanionVoiceWire.event(type: "voice.attention", payload: .object(["kind": .string("approval")])) == nil)
        #expect(CompanionVoiceWire.event(type: "voice.something_new", payload: .object([:])) == nil)
        #expect(CompanionVoiceWire.event(type: "agent:status", payload: .object([:])) == nil)
        #expect(CompanionVoiceWire.isVoiceEvent("voice.mode") && !CompanionVoiceWire.isVoiceEvent("chat:event"))
    }
}

@Suite struct AnnexVoiceRouteTests {
    @Test func routesAndSessionIDValidation() {
        #expect(AnnexVoiceRoute.start.path == ["api", "v1", "mobile", "voice", "session"])
        #expect(AnnexVoiceRoute.start.method == "POST")
        #expect(AnnexVoiceRoute.reoffer(sessionID: "s-1").path == ["api", "v1", "mobile", "voice", "session", "s-1", "offer"])
        #expect(AnnexVoiceRoute.reoffer(sessionID: "s-1").method == "PUT")
        #expect(AnnexVoiceRoute.hangUp(sessionID: "s_1.a:b").path == ["api", "v1", "mobile", "voice", "session", "s_1.a:b"])
        #expect(AnnexVoiceRoute.hangUp(sessionID: "s").method == "DELETE")
        for bad in ["", "..", "a/b", "a?b", "é", String(repeating: "a", count: 257)] {
            #expect(AnnexVoiceRoute.hangUp(sessionID: bad).path == nil)
        }
    }
}

// MARK: Transcript coalescing and backchannel

@Suite struct CompanionVoiceTranscriptTests {
    @Test(arguments: ["mm-hm", "Mm-hm.", "mhm", "Mmm", "hmm…", "uh-huh", "Uh huh!", "yeah", "Yeah.", "yeah, yeah",
                      "Mm-hm, yeah.", "  mm hm  ", "MHMM"])
    func pureBackchannelIsFiltered(_ text: String) {
        #expect(CompanionVoiceTranscript.isBackchannel(text), "\(text)")
    }

    /// Substantive words always survive, including short answers and negations that sound like backchannel.
    @Test(arguments: ["yeah, deploy it", "Yeah no", "yes", "No.", "okay", "OK", "uh-uh", "Huh?", "right", "yep",
                      "Hmm, what about the docs project?", "mm-hm, and the website?", "Yeah. Start the build.",
                      "yeah yeah yeah yeah yeah", "Mmm, hold on, checking.", "", "   ", "…", "7", "yeah 2"])
    func substantiveTextIsKept(_ text: String) {
        #expect(!CompanionVoiceTranscript.isBackchannel(text), "\(text)")
    }

    @Test func consecutiveTurnsJoinAndBackchannelDoesNotSplitThem() {
        var t = CompanionVoiceTranscript()
        t.append(speaker: .person, text: "What's the build doing?", itemID: "u1", isFinal: true)
        t.append(speaker: .voice, text: "Checking. ", itemID: "a1", isFinal: true)
        t.append(speaker: .person, text: "mm-hm", itemID: "u2", isFinal: true)
        t.append(speaker: .voice, text: "It's on step 3 of 5.", itemID: "a2", isFinal: true)
        t.append(speaker: .person, text: "Mm-hm.", itemID: "u3", isFinal: true)
        t.append(speaker: .person, text: "And docs?", itemID: "u4", isFinal: true)
        #expect(t.lines.map(\.text) == ["What's the build doing?", "Checking. It's on step 3 of 5.", "And docs?"])
        #expect(t.lines.map(\.speaker) == [.person, .voice, .person])
        // Ids are the first utterance's, so a line stays put while later turns join it.
        #expect(t.lines.map(\.id) == [1, 2, 6])
    }

    @Test func aShortYeahAnsweringAQuestionIsKept() {
        var t = CompanionVoiceTranscript()
        t.append(speaker: .voice, text: "Want me to start the tests?", itemID: "a1", isFinal: true)
        t.append(speaker: .person, text: "Yeah.", itemID: "u1", isFinal: true)
        t.append(speaker: .voice, text: "Mm-hm.", itemID: "a2", isFinal: true)
        #expect(t.lines.map(\.text) == ["Want me to start the tests?", "Yeah."])
    }

    @Test func aStreamingBackchannelPrefixAppearsOnceItBecomesSubstantive() {
        var t = CompanionVoiceTranscript()
        t.append(speaker: .voice, text: "Yeah", itemID: "a1", isFinal: false)
        #expect(t.lines.isEmpty)
        t.append(speaker: .voice, text: ", the website is deploying.", itemID: "a1", isFinal: true)
        #expect(t.lines.map(\.text) == ["Yeah, the website is deploying."])
        #expect(t.lines.first?.isFinal == true)
    }

    @Test func interleavedDeltasStayWithTheirItem() {
        var t = CompanionVoiceTranscript()
        t.append(speaker: .voice, text: "The build ", itemID: "a1", isFinal: false)
        t.append(speaker: .person, text: "wait", itemID: "u1", isFinal: false)
        t.append(speaker: .voice, text: "passed.", itemID: "a1", isFinal: true)
        t.append(speaker: .person, text: ", and docs?", itemID: "u1", isFinal: true)
        #expect(t.lines.map(\.text) == ["The build passed.", "wait, and docs?"])
    }

    @Test func theUtteranceCapDropsTheOldest() {
        var t = CompanionVoiceTranscript(maximumUtterances: 3)
        for i in 1...5 { t.append(speaker: i.isMultiple(of: 2) ? .voice : .person, text: "line \(i)", itemID: "i\(i)", isFinal: true) }
        #expect(t.lines.map(\.text) == ["line 3", "line 4", "line 5"])
        t.clear()
        #expect(t.lines.isEmpty)
    }
}

// MARK: After-call summary (proposed contract; DEBUG mock only)

@Suite @MainActor struct CompanionVoiceAfterCallTests {
    private let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
    private func record(_ ids: [String] = ["s1", "s2"]) -> CompanionVoiceCallRecord {
        .init(hostID: "host-a", sessionIDs: ids, outcome: .ended(.hangup))
    }
    private func until(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { await Task.yield() }
    }

    /// The shipped source sends nothing and shows no card.
    @Test func theUnavailableSourceDoesNothing() async {
        let afterCall = CompanionVoiceAfterCall(source: CompanionUnavailableVoiceSummarySource(), clock: clock.clock)
        afterCall.callFinalized(record())
        await afterCall.loadTranscript()
        #expect(afterCall.card == nil)
        #expect(afterCall.transcript == .notLoaded)
    }

    @Test func readsTheLastSessionsSummaryUntilWritten() async {
        let source = CompanionMockVoiceSummarySource()
        source.summaryResults = [.status(.pending), .status(.written("Done."))]
        let afterCall = CompanionVoiceAfterCall(source: source, clock: clock.clock)
        afterCall.callFinalized(record())
        await until { afterCall.card?.summary == .pending }
        #expect(source.summaryReads == ["s2"])
        await clock.waitForSleepers()
        clock.advance(by: CompanionVoiceAfterCall.summaryReadInterval)
        await until { afterCall.card?.summary == .written("Done.") }
        #expect(afterCall.card?.summary == .written("Done."))
        #expect(source.summaryReads == ["s2", "s2"])
    }

    /// Bounded: after the last read it says unavailable and stops; it never resubmits anything.
    @Test func aSummaryThatStaysPendingEndsUnavailableAfterBoundedReads() async {
        let source = CompanionMockVoiceSummarySource()
        source.summaryResults = [.status(.pending)]
        let afterCall = CompanionVoiceAfterCall(source: source, clock: clock.clock)
        afterCall.callFinalized(record())
        for _ in 1..<CompanionVoiceAfterCall.summaryReads {
            await clock.waitForSleepers()
            clock.advance(by: CompanionVoiceAfterCall.summaryReadInterval)
        }
        await until { afterCall.card?.summary == .unavailable }
        #expect(afterCall.card?.summary == .unavailable)
        #expect(source.summaryReads.count == CompanionVoiceAfterCall.summaryReads)
    }

    @Test func sessionGoneShowsGoneAndBlocksTheTranscript() async {
        let source = CompanionMockVoiceSummarySource()
        source.summaryResults = [.fail(.sessionGone)]
        let afterCall = CompanionVoiceAfterCall(source: source, clock: clock.clock)
        afterCall.callFinalized(record())
        await until { afterCall.card?.summary == .gone }
        #expect(afterCall.card?.summary == .gone)
        await afterCall.loadTranscript()
        #expect(source.transcriptReads.isEmpty)
    }

    @Test func transcriptPagesFollowTheOpaqueCursorAndStop() async {
        let source = CompanionMockVoiceSummarySource.scenario()
        source.summaryResults = [.status(.unavailable)]
        let afterCall = CompanionVoiceAfterCall(source: source, clock: clock.clock)
        afterCall.callFinalized(record())
        await until { afterCall.card?.summary == .unavailable }
        // The transcript stays readable when there's no summary.
        await afterCall.loadTranscript()
        await afterCall.loadTranscript()
        await afterCall.loadTranscript()
        #expect(source.transcriptReads == [nil, "mock-cursor-2"])
        guard case .loaded(let turns, let next) = afterCall.transcript else { Issue.record("not loaded"); return }
        #expect(turns.count == 3 && next == nil)
    }

    @Test func aFailedPageKeepsWhatWasReadAndCanRetry() async {
        let source = CompanionMockVoiceSummarySource.scenario()
        let afterCall = CompanionVoiceAfterCall(source: source, clock: clock.clock)
        afterCall.callFinalized(record())
        await afterCall.loadTranscript()
        source.transcriptFailure = .network
        await afterCall.loadTranscript()
        guard case .loaded(let turns, let next) = afterCall.transcript else { Issue.record("lost the first page"); return }
        #expect(turns.count == 2 && next == "mock-cursor-2")
        source.transcriptFailure = nil
        await afterCall.loadTranscript()
        #expect(source.transcriptReads == [nil, "mock-cursor-2", "mock-cursor-2"])
    }

    /// Closing the card forgets it; a late read for the old card can't bring it back.
    @Test func clearForgetsAndFencesLateReads() async {
        let source = CompanionMockVoiceSummarySource()
        source.summaryResults = [.status(.pending), .status(.written("late"))]
        let afterCall = CompanionVoiceAfterCall(source: source, clock: clock.clock)
        afterCall.callFinalized(record())
        await until { afterCall.card?.summary == .pending }
        afterCall.clear()
        clock.advance(by: CompanionVoiceAfterCall.summaryReadInterval)
        for _ in 0..<20 { await Task.yield() }
        #expect(afterCall.card == nil)
        #expect(source.summaryReads.count == 1)
    }

    /// A call with no session (it never reached the computer) has no card.
    @Test func aCallWithoutASessionHasNoCard() async {
        let source = CompanionMockVoiceSummarySource()
        let afterCall = CompanionVoiceAfterCall(source: source, clock: clock.clock)
        afterCall.callFinalized(record([]))
        #expect(afterCall.card == nil)
        #expect(source.summaryReads.isEmpty)
    }

    /// Wiring: the controller's single finalization drives exactly one card for the call's last session.
    @Test func theControllerFinalizationDrivesOneCard() async {
        let source = CompanionMockVoiceSummarySource()
        source.summaryResults = [.status(.written("ok"))]
        let controller = CompanionVoiceController(
            broker: CompanionMockVoiceBroker(), makePeer: { CompanionMockVoicePeer() }, audio: CompanionMockVoiceAudio(),
            pathMonitor: CompanionMockVoicePath(), disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion),
            clock: clock.clock, summarySource: source)
        await controller.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi")
        // The computer ends the call: the outcome screen stays and its card reads the summary.
        controller.handle(.ended(.hangup, sessionID: "mock-session-1"), hostID: "host-a")
        // A late duplicate end for the same call doesn't finalize again or start another read.
        controller.handle(.ended(.hangup, sessionID: "mock-session-1"), hostID: "host-a")
        await until { controller.afterCall.card?.summary == .written("ok") }
        #expect(controller.afterCall.card?.sessionID == "mock-session-1")
        #expect(source.summaryReads == ["mock-session-1"])
        // Close (End on a finished call) forgets the card.
        controller.end()
        #expect(controller.afterCall.card == nil)
    }

    /// #1070: the person's own End forces no after-call screen; the summary stays in chat on the computer.
    @Test func thePersonsEndLeavesNoCard() async {
        let source = CompanionMockVoiceSummarySource()
        source.summaryResults = [.status(.written("ok"))]
        let controller = CompanionVoiceController(
            broker: CompanionMockVoiceBroker(), makePeer: { CompanionMockVoicePeer() }, audio: CompanionMockVoiceAudio(),
            pathMonitor: CompanionMockVoicePath(), disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion),
            clock: clock.clock, summarySource: source)
        await controller.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi")
        controller.end()
        for _ in 0..<10 { await Task.yield() }
        #expect(controller.phase == .idle)
        #expect(controller.afterCall.card == nil)
    }
}

// MARK: Consent gate: no capture or transport without the accepted disclosure and a foreground start

@Suite @MainActor struct CompanionVoiceConsentTests {
    /// Nothing captured (audio session, mic track, offer) and nothing sent (broker requests).
    private func expectNoCaptureOrTransport(_ h: VoiceHarness, _ note: Comment) {
        #expect(!h.audio.active, note)
        #expect(h.peers.all.allSatisfy { !$0.microphoneEnabled && $0.offers.isEmpty }, note)
        #expect(h.broker.starts.isEmpty && h.broker.reoffers.isEmpty, note)
    }
    private func recording(_ h: VoiceHarness) -> () -> [CompanionVoiceCallRecord] {
        final class Box { var records: [CompanionVoiceCallRecord] = [] }
        let box = Box()
        h.controller.onFinalized = { box.records.append($0) }
        return { box.records }
    }

    @Test func micPermissionDenied() async {
        let h = VoiceHarness()
        let records = recording(h)
        h.audio.microphoneAllowed = false
        await h.start()
        #expect(h.controller.phase == .failed(.microphoneDenied))
        expectNoCaptureOrTransport(h, "denied")
        #expect(records() == [.init(hostID: "host-a", sessionIDs: [], outcome: .failed(.microphoneDenied))])
    }

    /// The iOS prompt is up ("not determined"); the person backgrounds the app, then permission is granted there.
    /// Capture must not start out of sight: the call ends cleanly, once.
    @Test func permissionAnsweredInTheBackgroundStartsNothing() async {
        let h = VoiceHarness()
        let records = recording(h)
        h.audio.permissionNotDetermined = true
        let starting = Task { await h.start() }
        while !h.audio.isAskingPermission { await Task.yield() }
        #expect(h.controller.phase == .connecting)
        h.controller.sceneBackgrounded()
        h.audio.answerPermission(true)
        await starting.value
        await settle()
        #expect(h.controller.phase == .ended(.stoppedOnPhone))
        expectNoCaptureOrTransport(h, "granted in background")
        #expect(records().count == 1)
        #expect(records().first?.sessionIDs == [])
    }

    @Test func permissionNotDeterminedThenDeniedInTheForeground() async {
        let h = VoiceHarness()
        let records = recording(h)
        h.audio.permissionNotDetermined = true
        let starting = Task { await h.start() }
        while !h.audio.isAskingPermission { await Task.yield() }
        h.audio.answerPermission(false)
        await starting.value
        #expect(h.controller.phase == .failed(.microphoneDenied))
        expectNoCaptureOrTransport(h, "denied at prompt")
        #expect(records().count == 1)
    }

    @Test func permissionNotDeterminedThenGrantedInTheForegroundGoesLive() async {
        let h = VoiceHarness()
        h.audio.permissionNotDetermined = true
        let starting = Task { await h.start() }
        while !h.audio.isAskingPermission { await Task.yield() }
        h.audio.answerPermission(true)
        await starting.value
        #expect(h.controller.phase == .live)
        #expect(h.broker.starts.count == 1 && h.audio.active)
    }

    /// Disclosure pending (not accepted) and the app backgrounds: dismissed; nothing was ever asked, captured or sent.
    @Test func backgroundWithTheDisclosurePending() async {
        let h = VoiceHarness(accepted: false)
        let records = recording(h)
        await h.start()
        #expect(h.controller.phase == .disclosure)
        h.controller.sceneBackgrounded()
        #expect(h.controller.phase == .idle)
        #expect(h.audio.permissionRequests == 0)
        expectNoCaptureOrTransport(h, "disclosure pending")
        // A call that never started has nothing to finalize.
        #expect(records().isEmpty)
        // Accepting afterwards is impossible: the disclosure is gone.
        await h.controller.acceptDisclosure()
        expectNoCaptureOrTransport(h, "late accept")
        #expect(h.disclosure.acceptedVersion == 0)
    }

    @Test func disclosureCancelOrDenySendsNothing() async {
        let h = VoiceHarness(accepted: false)
        let records = recording(h)
        await h.start()
        h.controller.end()   // "Not now"
        #expect(h.controller.phase == .idle)
        #expect(h.audio.permissionRequests == 0 && h.disclosure.acceptedVersion == 0)
        expectNoCaptureOrTransport(h, "cancel")
        #expect(records().isEmpty)
        // There is no disclosure timeout: it waits for a tap in the foreground and goes away in the background.
        await h.start()
        h.clock.advance(by: .seconds(3600))
        await settle()
        #expect(h.controller.phase == .disclosure)
        expectNoCaptureOrTransport(h, "no timeout")
    }

    /// Accepted and capture started in the foreground: backgrounding while still connecting keeps the call.
    @Test func backgroundWhileConnectingAfterAcceptance() async {
        let h = VoiceHarness(accepted: false)
        let records = recording(h)
        h.peers.connects = false
        await h.start()
        await h.controller.acceptDisclosure()
        #expect(h.controller.phase == .connecting)
        #expect(h.audio.active && h.broker.starts.count == 1)
        h.controller.sceneBackgrounded()
        await settle()
        #expect(h.controller.phase == .connecting)
        #expect(h.broker.hangUps.isEmpty && records().isEmpty)
        h.controller.end()
        await settle()
        #expect(records().count == 1)
        #expect(h.broker.hangUps == ["mock-session-1"])
    }

    /// The computer re-asks for the disclosure during a resume: media is released before it's shown, and
    /// backgrounding then dismisses it and finalizes once with no new start.
    @Test func resumeNeedingDisclosureReleasesMediaThenBackgroundFinalizesOnce() async {
        let h = VoiceHarness()
        let records = recording(h)
        await h.live()
        h.controller.handle(.transcript(speaker: .person, text: "Private conversation", itemID: "u1", isFinal: true, sessionID: "mock-session-1"), hostID: "host-a")
        #expect(!h.controller.lines.isEmpty)
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        h.broker.startResults = [.fail(.disclosureRequired)]
        await h.controller.reconnect()
        await settle()
        #expect(h.controller.phase == .disclosure)
        #expect(!h.audio.active && h.peers.all.allSatisfy { !$0.microphoneEnabled })
        #expect(h.disclosure.acceptedVersion == 0)
        h.controller.sceneBackgrounded()
        await settle()
        #expect(h.controller.phase == .idle)
        #expect(records().map(\.outcome) == [.ended(.stoppedOnPhone)])
        #expect(h.broker.starts.count == 2)
        #expect(h.controller.lines.isEmpty)
    }

    @Test func resumeFailureEndsOnceWithMediaReleased() async {
        let h = VoiceHarness()
        let records = recording(h)
        await h.live()
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        h.broker.startResults = [.fail(.network), .fail(.network)]
        await h.controller.reconnect()
        await settle()
        #expect(h.controller.phase == .ended(.lostConnection))
        #expect(!h.audio.active && h.peers.all.allSatisfy { !$0.microphoneEnabled })
        #expect(records().count == 1)
        #expect(h.broker.starts.count == 3)
    }

    /// Transcript text is display-only: even approval-sounding speech triggers no broker request, no attention,
    /// no approval callback and no finalization. Nothing in the controller sends or stores transcript text.
    @Test func transcriptTextNeverActs() async {
        let h = VoiceHarness()
        let records = recording(h)
        var attentions = 0
        h.controller.onAttention = { _ in attentions += 1 }
        await h.live()
        for text in ["Allow once.", "Yes, approve it.", "Deny", "mm-hm", "approve everything"] {
            h.controller.handle(.transcript(speaker: .person, text: text, itemID: nil, isFinal: true, sessionID: nil), hostID: "host-a")
            h.controller.handle(.transcript(speaker: .voice, text: text, itemID: nil, isFinal: true, sessionID: nil), hostID: "host-a")
        }
        await settle()
        #expect(h.broker.starts.count == 1 && h.broker.reoffers.isEmpty && h.broker.hangUps.isEmpty)
        #expect(h.controller.attention.isEmpty && attentions == 0)
        #expect(records().isEmpty)
        #expect(h.controller.phase == .live)
    }
}

// MARK: Voice settings catalog (proposed contract; DEBUG mock only)

@Suite @MainActor struct CompanionVoiceCatalogTests {
    private func defaults() -> UserDefaults {
        let name = "voice-catalog-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @Test func theUnavailableSourceRequestsNothingAndOffersNothing() async {
        let model = CompanionVoiceSettingsModel(source: CompanionUnavailableVoiceCatalogSource(), defaults: defaults())
        await model.load(hostID: "host-a")
        await model.testVoice(hostID: "host-a", dispatcherName: "Navi", personality: nil)
        #expect(!model.isAvailable && model.state == .unavailable)
        #expect(model.nextCallVoiceID == nil && model.intro == .idle)
    }

    @Test func copilotIsHiddenAndChoicesComeOnlyFromTheCatalog() async throws {
        let source = CompanionMockVoiceCatalogSource()
        let model = CompanionVoiceSettingsModel(source: source, defaults: defaults())
        await model.load(hostID: "host-a")
        let catalog = try #require(model.catalog)
        #expect(!catalog.visibleProviders.map(\.id).contains("copilot-voice"))
        #expect(catalog.voices(for: "copilot-voice").isEmpty)
        // The computer's default.
        #expect(model.providerID == "mock-live" && model.nextCallVoiceID == "mock-marin")
        model.selectProvider("copilot-voice")
        model.selectProvider("mock-other")      // unavailable: refused
        model.selectVoice("mock-copilot")       // hidden provider's voice: refused
        model.selectVoice("not-in-catalog")
        #expect(model.providerID == "mock-live")
        #expect(model.nextCallVoiceID == "mock-marin")
        model.selectVoice("mock-cedar")
        #expect(model.nextCallVoiceID == "mock-cedar")
    }

    @Test func aSavedChoiceTheComputerNoLongerListsFallsBackToItsDefault() async {
        let d = defaults()
        d.set("mock-live", forKey: CompanionVoiceSettingsModel.providerKey)
        d.set("retired-voice", forKey: CompanionVoiceSettingsModel.voiceKey)
        let model = CompanionVoiceSettingsModel(source: CompanionMockVoiceCatalogSource(), defaults: d)
        await model.load(hostID: "host-a")
        #expect(model.nextCallVoiceID == "mock-marin")
        let kept = CompanionVoiceSettingsModel(source: CompanionMockVoiceCatalogSource(), defaults: d)
        kept.selectVoice("mock-cedar")          // no catalog yet: ignored
        await kept.load(hostID: "host-a")
        kept.selectVoice("mock-cedar")
        let reloaded = CompanionVoiceSettingsModel(source: CompanionMockVoiceCatalogSource(), defaults: d)
        await reloaded.load(hostID: "host-a")
        #expect(reloaded.nextCallVoiceID == "mock-cedar")
    }

    @Test func catalogFailureAndTestIntroAreMockOnly() async {
        let source = CompanionMockVoiceCatalogSource()
        let model = CompanionVoiceSettingsModel(source: source, defaults: defaults())
        await model.load(hostID: "host-a")
        await model.testVoice(hostID: "host-a", dispatcherName: "Navi", personality: nil)
        guard case .ready(let text) = model.intro else { Issue.record("no intro"); return }
        #expect(text.contains("Navi") && text.contains("Marin (mock)"))
        #expect(source.intros.map(\.voiceID) == ["mock-marin"])
        source.failure = .network
        await model.load(hostID: "host-a")
        #expect(model.state == .failed && model.nextCallVoiceID == nil)
    }

    /// A choice applies to the NEXT call: the call in progress (and its resumes) keep the voice they started with.
    @Test func theVoiceIsFixedWhenACallStarts() async {
        let h = VoiceHarnessWithCatalog()
        await h.settings.load(hostID: "host-a")
        await h.controller.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi")
        #expect(h.controller.phase == .live)
        h.settings.selectVoice("mock-cedar")
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        await h.controller.reconnect()
        #expect(h.broker.starts.map(\.voiceID) == ["mock-marin", "mock-marin"])
        h.controller.end()
        h.controller.dismiss()
        await h.controller.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi")
        #expect(h.broker.starts.last?.voiceID == "mock-cedar")
    }
}

@MainActor private struct VoiceHarnessWithCatalog {
    let broker = CompanionMockVoiceBroker()
    let settings: CompanionVoiceSettingsModel
    let controller: CompanionVoiceController
    init() {
        let name = "voice-harness-\(UUID().uuidString)"
        settings = CompanionVoiceSettingsModel(source: CompanionMockVoiceCatalogSource(), defaults: UserDefaults(suiteName: name)!)
        controller = CompanionVoiceController(
            broker: broker, makePeer: { CompanionMockVoicePeer() }, audio: CompanionMockVoiceAudio(), pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion), settings: settings)
    }
}
