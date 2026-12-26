import Foundation
import AnnexTestSupport
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

// Group calls (Agent-Clubhouse/Clubhouse#5189), contract voice-group-v1 DRAFT 1, against the mock primary.

@MainActor private final class GroupHarness {
    let broker = CompanionMockVoiceBroker()
    let audio = CompanionMockVoiceAudio()
    let path = CompanionMockVoicePath()
    let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
    let transport = CompanionMockGroupCallTransport()
    let voice: CompanionVoiceController
    var group: CompanionGroupCallController!
    final class Flag { var on = true }
    let enabledBox = Flag()
    var enabled: Bool { get { enabledBox.on } set { enabledBox.on = newValue } }

    init(systemCall: (any CompanionVoiceSystemCall)? = nil) {
        var ids = 0
        let box = Box()
        voice = CompanionVoiceController(
            broker: broker,
            makePeer: { let peer = CompanionMockVoicePeer(); box.voicePeers.append(peer); return peer },
            audio: audio, pathMonitor: path,
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion),
            clock: clock.clock, makeID: { ids += 1; return "client-\(ids)" }, systemCall: systemCall)
        self.box = box
        group = CompanionGroupCallController(
            voice: voice, transport: transport,
            makePeer: { let peer = CompanionMockVoicePeer(); peer.level = 0; box.groupPeers.append(peer); return peer },
            clock: clock.clock, isEnabled: { [weak enabledBox] in enabledBox?.on ?? false })
        transport.onHoldTimeout = { Issue.record("\($0)") }
        transport.oneToOneTranscript = [(true, "What is the build doing?"), (false, "Step 3 of 5.")]
    }

    final class Box { var voicePeers: [CompanionMockVoicePeer] = []; var groupPeers: [CompanionMockVoicePeer] = [] }
    let box: Box
    var primaryPeer: CompanionMockVoicePeer { box.voicePeers.last! }
    var legPeer: CompanionMockVoicePeer { box.groupPeers.last! }

    func shutdown() {
        group.shutdown()
        voice.shutdown()
        transport.cancelHolds()
    }

    func live() async throws {
        try await groupStep("start 1:1 voice") {
            await self.voice.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi")
        }
        try #require(voice.phase == .live)
    }

    /// Add → choose Atlas → consent listed. Nothing connected yet.
    func reachConsent(_ hostID: String = "mock-host-b") async throws -> CompanionGroupCallConsentRequest {
        try await group.beginTestAdd()
        group.select(hostID)
        try await group.reviewTestAdd()
        let consent: CompanionGroupCallConsentRequest? = if case .confirming(let listed) = group.sheet { listed } else { nil }
        return try #require(consent, "missing consent for \(hostID)")
    }

    /// A full add: consent, confirm, upgrade, B joins. Mock pushes are synchronous.
    func added() async throws {
        try await live()
        let consent = try await reachConsent()
        try await group.confirmTestAdd(consent)
        try await waitForGroup("initial group snapshot") { group.snapshot != nil }
        try #require(transport.legIDs.count == 2)
        transport.join(legB)
    }

    /// Exercise the exact window between sending an atomic add and receiving its answer.
    func whileAdding(_ consent: CompanionGroupCallConsentRequest, perform action: () -> Void) async throws {
        transport.holdAdd = true
        let adding = Task { await group.addParticipant(consent: consent) }
        defer { adding.cancel() }
        try await waitForGroup("mock add registered") { transport.heldCount(.add) == 1 }
        action()
        transport.releaseAdd()
        try await groupStep("released addParticipant returns") { await adding.value }
        if group.isGroup {
            try await waitForGroup("released add snapshot") { group.snapshot != nil }
            try await waitForGroup("end_leg after released add") {
                !group.isSendingControlForTesting || transport.heldCount(.control) == 1
            }
        }
    }

    func waitForHeldControl() async throws {
        try await waitForGroup("mock control registered") { transport.heldCount(.control) == 1 }
    }

    var legA: String { transport.legIDs[0] }
    var legB: String { transport.legIDs[1] }
    var sent: [CompanionGroupCallControl] { transport.controls }

    /// Wait for each active loop to finish the previous tick and register its next sleep. A held
    /// control owns a timeout sleeper too. A normal control must finish before the next tick.
    func parkClock(_ step: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitForGroup(step, sourceLocation: sourceLocation) {
            let expected = voice.expectedClockSleeperCountForTesting + group.expectedClockSleeperCountForTesting
            return clock.sleeperCount == expected && !group.isPullingForTesting
                && (!group.isSendingControlForTesting || transport.heldCount(.control) == 1)
        }
    }

    func advance(milliseconds total: Int, step: Int = 50, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await parkClock("clock before advancing \(total) ms", sourceLocation: sourceLocation)
        var remaining = total
        while remaining > 0 {
            let chunk = min(step, remaining)
            clock.advance(by: .milliseconds(chunk))
            remaining -= chunk
            try await parkClock("clock after \(total - remaining)/\(total) ms", sourceLocation: sourceLocation)
        }
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct CompanionVoiceGroupTests {

    // MARK: Wait and teardown regressions (#1234)

    @Test func earlyReleaseDisarmsBothHolds() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        h.transport.holdAdd = true
        h.transport.holdNextControl = true
        h.transport.releaseAdd()
        h.transport.releaseControl()
        try await h.added()
        h.group.address(h.legB)
        try await waitForGroup("early-released address") { h.group.snapshot?.addressedID == h.legB }
        #expect(h.transport.heldCount(.add) == 0 && h.transport.heldCount(.control) == 0)
    }

    @Test(arguments: [true, false])
    func cancellationOrFixtureTeardownUnblocksHeldAdd(cancel: Bool) async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        let consent = try await h.reachConsent()
        h.transport.holdAdd = true
        let adding = Task { try await h.group.confirmTestAdd(consent) }
        defer { adding.cancel() }
        try await waitForGroup("held add before cancellation") { h.transport.heldCount(.add) == 1 }
        if cancel {
            adding.cancel()
            await #expect(throws: CancellationError.self) {
                try await groupStep("cancelled add returns without release") { try await adding.value }
            }
        } else {
            h.shutdown()
            try await groupStep("add returns after fixture shutdown") { try await adding.value }
        }
        try await waitForGroup("held add unwound") { h.transport.heldCount(.add) == 0 && h.legPeer.closed }
        #expect(h.legPeer.closeCount == 1 && !h.group.isGroup)
        h.transport.releaseAdd()
        #expect(h.transport.callID == nil)
    }

    @Test func releasingACallCancelsItsOutstandingSnapshot() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.holdNextSnapshot = true
        h.transport.skipSeq()
        try await waitForGroup("held gap pull") { h.transport.heldCount(.snapshot) == 1 }
        h.voice.end()
        try await waitForGroup("cancelled gap pull and end_all") {
            h.transport.heldCount(.snapshot) == 0 && h.sent.contains(.endAll)
        }
        try await h.added()
        #expect(h.group.snapshot?.callID == "mock-session-2")
    }

    @Test func heldControlsCannotOverwriteEachOther() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        let id = try #require(h.group.callID)
        func hold() -> Task<Void, Error> {
            h.transport.holdNextControl = true
            return Task { try await h.transport.control(primaryHostID: "host-a", callID: id, .interrupt) }
        }
        let first = hold()
        defer { first.cancel() }
        try await h.waitForHeldControl()
        let second = hold()
        defer { second.cancel() }
        try await waitForGroup("two held controls") { h.transport.heldCount(.control) == 2 }
        first.cancel()
        try await waitForGroup("one held control after cancellation") { h.transport.heldCount(.control) == 1 }
        h.transport.releaseControl()
        await #expect(throws: CancellationError.self) {
            try await groupStep("cancelled first control") { try await first.value }
        }
        try await groupStep("released second control") { try await second.value }
        #expect(h.transport.controlsAnswered == [.interrupt])
    }

    @Test func mockHoldTimesOutOnRealTimeWithTheCallClockFrozen() async throws {
        let transport = CompanionMockGroupCallTransport()
        defer { transport.cancelHolds() }
        transport.holdTimeout = .zero
        transport.holdNextControl = true
        await #expect(throws: CompanionMockGroupCallTransport.HoldTimeout(request: .control)) {
            try await groupStep("mock control timeout") {
                try await transport.control(primaryHostID: "host-a", callID: "call", .interrupt)
            }
        }
        #expect(transport.heldCount(.control) == 0)
    }

    @Test func timeoutReportsTheStalledStepWithoutJoiningTheLoser() async throws {
        let location = #_sourceLocation
        let (stream, release) = AsyncStream<Void>.makeStream()
        let blocker = Task { for await _ in stream {} }
        // Keep this regression bounded even if groupStep were to start joining its loser.
        let backstop = Task {
            try await Task.sleep(for: .seconds(5))
            Issue.record("The timeout waited for the blocked operation to finish")
            release.finish()
        }
        defer { backstop.cancel(); release.finish(); blocker.cancel() }
        do {
            try await groupStep("held group answer", timeout: .zero, sourceLocation: location) { await blocker.value }
            Issue.record("a held answer completed without a release")
        } catch let timeout as VoiceGroupTimeout {
            #expect(timeout.description.contains("held group answer"))
            #expect(timeout.sourceLocation == location)
        }
        release.finish()
        try await groupStep("test blocker returned") { await blocker.value }
        do {
            try await waitForGroup("missing snapshot", timeout: .zero) { false }
            Issue.record("an unmet predicate succeeded")
        } catch let timeout as VoiceGroupTimeout {
            #expect(timeout.description.contains("missing snapshot"))
        }
    }

    // MARK: Visibility

    @Test func addIsHiddenWithTheToggleOffWithoutVoiceOrWithAnOldPrimary() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        #expect(!h.group.showsAdd, "no call, no Add")
        try await h.live()
        #expect(h.group.showsAdd && h.group.canAdd)
        h.enabled = false
        #expect(!h.group.showsAdd && !h.group.canAdd)
        h.enabled = true
        h.transport.capabilities["host-a"] = .some(nil)
        #expect(!h.group.showsAdd, "a host that sent no availability.group is outdated")
        h.transport.capabilities["host-a"] = .init(version: 0, enabled: true)
        #expect(!h.group.showsAdd, "a lower version hides Add")
        h.transport.capabilities["host-a"] = .init(version: 1, enabled: false)
        #expect(!h.group.showsAdd)
        h.transport.capabilities["host-a"] = .init(version: 2, enabled: true)
        #expect(h.group.showsAdd)
    }

    @Test func theUnavailableTransportNeverOffersAdd() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        let group = CompanionGroupCallController(voice: h.voice, transport: CompanionUnavailableGroupCallTransport(),
                                                 makePeer: { CompanionMockVoicePeer() }, isEnabled: { true })
        #expect(!group.showsAdd)
        group.shutdown()
    }

    // MARK: Consent first

    @Test func nothingConnectsBeforeTheExactConsentIsConfirmed() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        let consent = try await h.reachConsent()
        #expect(consent.participants.map(\.hostID) == ["host-a", "mock-host-b"], "the current participant first, then the new one")
        #expect(consent.capSeconds == CompanionGroupCall.defaultCapSeconds)
        #expect(consent.upgradeOf == h.voice.sessionID)
        #expect(h.box.groupPeers.isEmpty, "no peer, offer or audio before confirmation")
        #expect(h.transport.adds.isEmpty)
        // A consent the person didn't see is refused.
        let altered = CompanionGroupCallConsentRequest(id: consent.id, participants: consent.participants, capSeconds: consent.capSeconds * 2,
                                                       upgradeOf: consent.upgradeOf)
        try await h.group.confirmTestAdd(altered)
        #expect(h.transport.adds.isEmpty && h.box.groupPeers.isEmpty)
        // Cancel: the listed consent can't be used afterwards.
        h.group.cancelSheet()
        try await h.group.confirmTestAdd(consent)
        #expect(h.transport.adds.isEmpty && h.box.groupPeers.isEmpty)
        #expect(!h.group.isGroup)
    }

    @Test func aConsentIsUsedOnce() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        let consent = try await h.reachConsent()
        try await h.group.confirmTestAdd(consent)
        try await h.group.confirmTestAdd(consent)
        #expect(h.transport.adds.count == 1)
        #expect(h.box.groupPeers.count == 1)
    }

    @Test func azureHostsShowButCantBeSelected() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        try await h.group.beginTestAdd()
        guard case .choose(let hosts) = h.group.sheet else { Issue.record("no list"); return }
        #expect(hosts.eligible.map(\.hostID) == ["mock-host-b"])
        #expect(hosts.unavailable.contains { $0.hostID == "mock-host-c" && $0.reason == .providerNeedsDataChannel })
        #expect(hosts.unavailable.contains { $0.hostID == "mock-host-d" && $0.reason == .hostOffline })
        #expect(CompanionGroupCallUnavailableReason.providerNeedsDataChannel.message == "Can't join from this device yet")
        h.group.select("mock-host-c")
        #expect(h.group.selectedHostID == nil)
        h.group.select("mock-host-d")
        #expect(h.group.selectedHostID == nil)
        h.group.select("mock-host-b")
        #expect(h.group.selectedHostID == "mock-host-b")
    }

    @Test func phoneJoinableFromTheHostDecidesNotTheProviderID() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        // A host that marks a candidate not phone-joinable: shown as unavailable, whatever its provider id.
        h.transport.hostsFixture = .init(eligible: [CompanionGroupCallCandidate(
            hostID: "mock-host-b", label: "Atlas", providerID: "openai-realtime", providerLabel: "X", audioRecipient: "X", voice: "v",
            voiceLabel: "V", activePerMinute: nil, requiresDataChannel: true, phoneJoinable: false)], unavailable: [])
        try await h.live()
        try await h.group.beginTestAdd()
        guard case .choose(let hosts) = h.group.sheet else { Issue.record("no list"); return }
        #expect(hosts.eligible.isEmpty)
        #expect(hosts.unavailable.first?.reason == .providerNeedsDataChannel)
    }

    /// Review round 1: a destination without its full privacy disclosure can never be confirmed, whatever the transport.
    @Test(arguments: ["providerID", "providerLabel", "audioRecipient", "voice", "voiceLabel"])
    func aConsentMissingADisclosureFieldIsNeverConfirmable(_ field: String) async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        func value(_ name: String, _ normal: String) -> String { name == field ? "  " : normal }
        h.transport.hostsFixture = .init(eligible: [CompanionGroupCallCandidate(
            hostID: "mock-host-b", label: "Atlas", providerID: value("providerID", "openai-realtime"),
            providerLabel: value("providerLabel", "OpenAI"), audioRecipient: value("audioRecipient", "OpenAI"),
            voice: value("voice", "cedar"), voiceLabel: value("voiceLabel", "Cedar"), activePerMinute: nil,
            requiresDataChannel: false, phoneJoinable: true)], unavailable: [])
        try await h.live()
        try await h.group.beginTestAdd()
        h.group.select("mock-host-b")
        try await h.group.reviewTestAdd()
        #expect(h.group.sheet == .failed(CompanionGroupCallError.failed.message))
        #expect(h.transport.adds.isEmpty && h.box.groupPeers.isEmpty, "nothing connected")
    }

    // MARK: Upgrade in place

    @Test func addUpgradesTheOneToOneCallInPlace() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        let session = "mock-session-1"
        try await h.added()
        #expect(h.group.isGroup)
        #expect(h.group.callID == session, "the group call id is the 1:1 session id")
        #expect(h.voice.sessionID == session && h.voice.phase == .live, "the same 1:1 session carries on")
        #expect(h.broker.starts.count == 1, "no second 1:1 start")
        #expect(h.box.voicePeers.count == 1 && !h.primaryPeer.closed, "the primary leg keeps its peer")
        #expect(h.transport.adds.first?.offer.hasPrefix("v=0") == true)
        #expect(h.legPeer.answers == ["v=0 mock-group-answer-2"])
        #expect(h.transport.pulls >= 1, "the first snapshot is pulled after add")
        #expect(h.group.participants.map(\.label) == ["Navi", "Atlas"])
        #expect(h.group.participants.first?.isPrimary == true)
        #expect(h.group.primaryLegID == h.legA)
        // The one transcript includes the 1:1 turns, with the joined notice after them.
        let rows = h.group.transcriptRows
        #expect(rows.count == 3)
        if case .entry(let first) = rows[0] { #expect(first.text == "What is the build doing?" && first.speaker == "You") }
        if case .notice(let notice) = rows.last { #expect(notice.text == "Atlas joined") } else { Issue.record("no joined notice") }
    }

    @Test func atMostTwoParticipants() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        #expect(!h.group.canAdd)
        try await h.group.beginTestAdd()
        #expect(h.group.sheet == nil)
        #expect(CompanionGroupCall.maximumParticipants == 2)
    }

    @Test func aConsentListingMoreThanTwoIsRefused() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        h.transport.hostsFixture = .init(eligible: CompanionMockGroupCallTransport.fixture.eligible, unavailable: [])
        try await h.live()
        try await h.group.beginTestAdd()
        h.group.select("mock-host-b")
        h.transport.prepareFailure = .tooMany
        try await h.group.reviewTestAdd()
        #expect(h.group.sheet == .failed(CompanionGroupCallError.tooMany.message))
    }

    // MARK: A failed add changes nothing

    @Test func aFailedAddLeavesTheOneToOneCallExactlyAsItWas() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        h.voice.handle(.transcript(speaker: .person, text: "Hello", itemID: "u1", isFinal: true, sessionID: "mock-session-1"), hostID: "host-a")
        let lines = h.voice.lines
        try await h.parkClock("initial heartbeat")
        let beatsBefore = h.broker.heartbeats.count
        let consent = try await h.reachConsent()
        h.transport.addFailure = .hostOffline
        try await h.group.confirmTestAdd(consent)
        #expect(h.group.sheet == .failed(CompanionGroupCallError.hostOffline.message))
        #expect(!h.group.isGroup && h.group.snapshot == nil && h.group.transcriptRows.isEmpty, "no group entries, no notices")
        #expect(h.voice.phase == .live && h.voice.sessionID == "mock-session-1")
        #expect(h.voice.lines == lines, "the 1:1 transcript is untouched")
        #expect(h.voice.groupRoute == nil && h.primaryPeer.microphoneEnabled && h.primaryPeer.remoteAudioEnabled)
        #expect(h.audio.active && h.audio.deactivations == 0)
        #expect(h.broker.hangUps.isEmpty && h.broker.starts.count == 1)
        #expect(h.legPeer.closeCount == 1, "the unused leg peer is closed once")
        // The heartbeat to the primary carries on.
        h.clock.advance(by: CompanionVoiceController.heartbeatInterval)
        try await waitForGroup("next heartbeat") { h.broker.heartbeats.count > beatsBefore }
        #expect(h.broker.heartbeats.count > beatsBefore)
        // The consent was used up: retrying needs a fresh prepare-add.
        h.transport.addFailure = nil
        h.group.cancelSheet()
        try await h.group.confirmTestAdd(consent)
        #expect(h.transport.adds.count == 1)
        // Pushes for a call that never upgraded are ignored.
        h.group.receive(.init(callID: "mock-session-1", seq: 5, state: .active, participants: [], addressedID: nil, audibleID: nil,
                              transcript: [], notices: [], remainingSeconds: 1),
                        primaryHostID: "host-a", sessionID: "mock-session-1")
        #expect(h.group.snapshot == nil)
    }

    @Test func aFailedAddLeavesCallKitUntouched() async throws {
        let system = RecordingSystemCall()
        let h = GroupHarness(systemCall: system)
        defer { h.shutdown() }
        try await h.live()
        let consent = try await h.reachConsent()
        h.transport.addFailure = .failed
        try await h.group.confirmTestAdd(consent)
        #expect(system.starts == 1 && system.ends.isEmpty, "the one system call is untouched")
        #expect(h.voice.usesSystemCall)
    }

    // MARK: Floor routing

    @Test func micGoesToEveryNonMutedLegAndAddressOnlyMovesTheIndicator() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        // Both connected: both hear the person; neither is played (nobody holds the floor).
        #expect(h.voice.groupRoute == .init(sendMicrophone: true, play: false))
        #expect(h.primaryPeer.microphoneEnabled && h.legPeer.microphoneEnabled)
        #expect(!h.primaryPeer.remoteAudioEnabled && !h.legPeer.remoteAudioEnabled)
        // Address B: only the indicator moves.
        h.group.address(h.legB)
        try await waitForGroup("address B") { h.group.snapshot?.addressedID == h.legB }
        #expect(h.sent.contains(.address(legID: h.legB)))
        #expect(h.group.snapshot?.addressedID == h.legB)
        #expect(h.primaryPeer.microphoneEnabled && h.legPeer.microphoneEnabled, "addressing never gates the mic")
        // Self-mute closes every leg's mic; unmute opens them all again.
        h.voice.toggleMute()
        #expect(!h.legPeer.microphoneEnabled && !h.primaryPeer.microphoneEnabled)
        h.voice.toggleMute()
        #expect(h.legPeer.microphoneEnabled && h.primaryPeer.microphoneEnabled)
    }

    @Test func aMutedDispatcherIsListenOnly() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.group.setMuted(h.legB, muted: true)
        try await waitForGroup("mute B") { h.group.participants.last?.status == .muted }
        #expect(h.group.snapshot?.participants[1].hearsMic == true, "the host says a muted leg still hears")
        #expect(h.group.participants[1].status == .muted)
        #expect(h.legPeer.microphoneEnabled, "listen-only: it still hears the person")
        h.transport.speak(h.legB, "Can I say something?")
        #expect(!h.legPeer.remoteAudioEnabled, "never voiced")
        #expect(h.group.snapshot?.audibleID != h.legB, "never holds the floor")
    }

    @Test func playbackComesOnlyFromTheFloorHolder() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.speak(h.legB, "Atlas here.")
        #expect(h.legPeer.remoteAudioEnabled && !h.primaryPeer.remoteAudioEnabled)
    }

    @Test func aLegProducingAudioWhileAnotherIsAudibleStaysSilent() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.speak(h.legA, "Navi first.")
        #expect(h.primaryPeer.remoteAudioEnabled)
        // B's own host produces a reply anyway (only the phone can gate it): B's track stays off.
        h.legPeer.level = 0.8
        h.transport.speak(h.legB, "Talking over.")
        #expect(!h.legPeer.remoteAudioEnabled)
        #expect(h.primaryPeer.remoteAudioEnabled)
    }

    @Test func anAudibleSwitchNeverOverlaps() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.speak(h.legA, "Navi first.")
        // Watch both tracks at every change: never both on.
        var overlapped = false
        let check = { overlapped = overlapped || (h.primaryPeer.remoteAudioEnabled && h.legPeer.remoteAudioEnabled) }
        let switched = CompanionGroupCallSnapshot(
            callID: "mock-session-1", seq: (h.group.snapshot?.seq ?? 0) + 1, state: .active,
            participants: h.group.snapshot!.participants, addressedID: h.legA, audibleID: h.legB, transcript: [],
            transcriptDelta: true, notices: h.group.snapshot!.notices, remainingSeconds: 100)
        h.group.receive(switched, primaryHostID: "host-a", sessionID: "mock-session-1")
        check()
        #expect(!h.primaryPeer.remoteAudioEnabled, "A is silenced on the same turn")
        #expect(!overlapped)
        // A push that can't be placed (a seq gap) still silences everything it doesn't name, at once.
        let gap = CompanionGroupCallSnapshot(
            callID: "mock-session-1", seq: switched.seq + 5, state: .active,
            participants: h.group.snapshot!.participants, addressedID: h.legA, audibleID: h.legA, transcript: [],
            transcriptDelta: true, notices: [], remainingSeconds: 100)
        h.group.receive(gap, primaryHostID: "host-a", sessionID: "mock-session-1")
        #expect(!h.legPeer.remoteAudioEnabled)
        check()
        #expect(!overlapped)
    }

    @Test func aStalePrimarySilencesAddedLegsUntilAFreshSnapshot() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.speak(h.legB, "Atlas here.")
        #expect(h.legPeer.remoteAudioEnabled)
        h.transport.holdPulls = true
        try await h.advance(milliseconds: 10_500, step: 500)
        #expect(h.group.isDegraded)
        #expect(!h.legPeer.remoteAudioEnabled, "stale: default off")
        // The person's mute or a route re-apply can't turn it back on while stale.
        h.voice.toggleMute(); h.voice.toggleMute()
        #expect(!h.legPeer.remoteAudioEnabled)
        h.transport.holdPulls = false
        h.transport.keepalive()
        #expect(!h.group.isDegraded)
        #expect(h.legPeer.remoteAudioEnabled, "a fresh snapshot naming B audible restores it")
    }

    @Test func aReconnectSilencesAddedLegsUntilTheFirstSnapshot() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.speak(h.legB, "Atlas here.")
        #expect(h.legPeer.remoteAudioEnabled)
        h.transport.holdPulls = true
        let pulls = h.transport.pulls
        h.primaryPeer.drop()
        try await waitForGroup("reconnect snapshot attempt") { h.transport.pulls > pulls }
        #expect(h.voice.phase == .live)
        #expect(!h.legPeer.remoteAudioEnabled, "silent until the first snapshot after the reconnect")
        h.transport.holdPulls = false
        h.transport.keepalive()
        #expect(h.legPeer.remoteAudioEnabled)
    }

    @Test func aNewLegGetsNoAudioBeforeItsFirstSnapshot() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        let consent = try await h.reachConsent()
        try await h.whileAdding(consent) {
            #expect(!h.legPeer.microphoneEnabled && !h.legPeer.remoteAudioEnabled)
        }
        #expect(!h.legPeer.microphoneEnabled, "connecting, not addressed: no mic")
    }

    @Test func repliesWaitInLineAndShowAsQueued() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.speak(h.legA, "First.")
        h.transport.speak(h.legB, "Me next.")
        #expect(h.group.participants[0].status == .speaking)
        #expect(h.group.participants[1].queued == 1)
        #expect(!h.legPeer.remoteAudioEnabled && h.primaryPeer.remoteAudioEnabled)
        h.group.interrupt()
        try await waitForGroup("interrupt answer") { h.sent.contains(.interrupt) }
        #expect(h.sent.contains(.interrupt))
        #expect(h.group.snapshot?.audibleID == nil, "no auto-advance after an interrupt")
    }

    @Test func controlsAreSentOnlyWhenValid() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.group.address(h.legA)       // already addressed
        h.group.setMuted(h.legA, muted: false)  // not muted
        h.group.interrupt()           // nobody audible
        #expect(!h.group.isSendingControlForTesting)
        #expect(h.sent.isEmpty)
    }

    // MARK: Drained

    @Test func drainedIsSentAfterTheFloorHolderWasHeardThenWentQuiet() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.speak(h.legB, "Atlas here.")
        h.legPeer.level = 0.5
        try await h.advance(milliseconds: 200)
        #expect(!h.sent.contains(.drained(legID: h.legB)))
        h.legPeer.level = 0
        try await h.advance(milliseconds: 500)
        #expect(!h.sent.contains(.drained(legID: h.legB)), "still inside the quiet window")
        try await h.advance(milliseconds: 400)
        #expect(h.sent.filter { $0 == .drained(legID: h.legB) }.count == 1)
    }

    @Test func drainedIsNotSentWhenNothingWasHeard() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.speak(h.legB, "Atlas here.")
        try await h.advance(milliseconds: 2_000)
        #expect(!h.sent.contains(.drained(legID: h.legB)))
    }

    // MARK: Per-leg failure and coming back

    @Test func aDroppedLegStopsItsAudioAndLeavesTheOtherAlone() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        let peer = h.legPeer
        peer.drop()
        try await waitForGroup("media lost for B") { h.sent.contains(.mediaLost(legID: h.legB)) }
        #expect(peer.closeCount == 1)
        #expect(h.sent.contains(.mediaLost(legID: h.legB)))
        #expect(h.voice.phase == .live && !h.primaryPeer.closed)
        h.transport.leave(h.legB)
        #expect(h.group.participants[1].status == .paused || h.group.participants[1].status == .left)
        #expect(peer.closeCount == 1, "released once")
        if case .notice(let notice) = h.group.transcriptRows.last { #expect(notice.text == "Atlas left") }
    }

    @Test func aLeftParticipantComesBackOnlyWithFreshConsent() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.legPeer.drop()
        try await waitForGroup("media lost before leave") { h.sent.contains(.mediaLost(legID: h.legB)) }
        h.transport.leave(h.legB)
        #expect(h.group.canAdd, "room again once B has left")
        let consent = try await h.reachConsent()
        #expect(consent.upgradeOf == nil, "already a group call")
        #expect(h.transport.prepares.count == 2)
        try await h.group.confirmTestAdd(consent)
        try await waitForGroup("replacement leg snapshot") { h.group.participants.count == 3 }
        #expect(h.box.groupPeers.count == 2)
        #expect(h.group.callID == "mock-session-1")
    }

    @Test func anAddedLegThatFailsAtTheHostShowsEndedAndTheCallContinues() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        h.transport.newLegFails = true
        try await h.live()
        let consent = try await h.reachConsent()
        try await h.group.confirmTestAdd(consent)
        try await waitForGroup("failed leg snapshot and end") { h.group.snapshot != nil && !h.group.isSendingControlForTesting }
        #expect(h.group.isGroup)
        #expect(h.legPeer.closeCount == 1)
        #expect(h.group.participants.last?.status == .ended)
        #expect(h.voice.phase == .live)
    }

    // MARK: Ending

    @Test func endingTheAddedLegKeepsTheCall() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        #expect(!h.group.endingEndsCall(h.legB))
        h.group.endLeg(h.legB)
        try await waitForGroup("end B") { h.sent.contains(.endLeg(legID: h.legB)) }
        #expect(h.sent.contains(.endLeg(legID: h.legB)))
        #expect(h.legPeer.closeCount == 1)
        #expect(h.voice.phase == .live && h.group.isGroup)
    }

    @Test func endingThePrimaryEndsEverythingOnce() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        #expect(h.group.endingEndsCall(h.legA))
        h.group.endLeg(h.legA)
        try await waitForGroup("primary end_all") { h.sent.contains(.endAll) }
        #expect(h.sent.filter { $0 == .endAll }.count == 1)
        #expect(h.voice.phase == .idle)
        #expect(h.legPeer.closeCount == 1 && h.primaryPeer.closed)
        #expect(!h.group.isGroup)
        h.group.endAll()
        #expect(h.sent.filter { $0 == .endAll }.count == 1)
        #expect(h.legPeer.closeCount == 1)
    }

    @Test func theCallsOwnEndTearsTheGroupDownExactlyOnce() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.voice.end()  // the in-app End, or the system's End
        try await waitForGroup("voice end_all") { h.sent.contains(.endAll) }
        #expect(h.legPeer.closeCount == 1)
        #expect(h.sent.filter { $0 == .endAll }.count == 1)
        #expect(!h.group.isGroup && h.group.snapshot == nil)
        h.voice.shutdown()
        h.group.shutdown()
        #expect(h.legPeer.closeCount == 1)
    }

    @Test func theCapEndsTheWholeCall() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.endCall(.cap)
        #expect(h.voice.phase == .ended(.lifetimeCap))
        #expect(h.legPeer.closeCount == 1 && h.primaryPeer.closed)
        #expect(!h.audio.active)
        #expect(!h.sent.contains(.endAll), "the primary ended it; nothing is sent back")
    }

    @Test func turningGroupCallsOffEndsTheGroupCall() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.enabled = false
        h.group.settingDisabled()
        try await waitForGroup("setting disabled end_all") { h.sent.contains(.endAll) }
        #expect(h.voice.phase == .idle)
        #expect(h.legPeer.closeCount == 1)
    }

    @Test func teardownDuringAnAddClosesTheJoiningPeerOnce() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        let consent = try await h.reachConsent()
        try await h.whileAdding(consent) {
            h.voice.end()
        }
        #expect(h.legPeer.closeCount == 1)
        #expect(!h.group.isGroup)
    }

    // MARK: Snapshots

    @Test func seqGapsPullTheFullSnapshotAndOlderPushesAreIgnored() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        let pulls = h.transport.pulls
        h.transport.skipSeq(by: 3)
        try await waitForGroup("sequence gap snapshot") { h.transport.pulls > pulls }
        #expect(h.transport.pulls == pulls + 1)
        #expect(h.group.snapshot?.seq == h.transport.pushes.last?.seq)
        let seq = try #require(h.group.snapshot?.seq)
        h.group.receive(.init(callID: "mock-session-1", seq: seq - 1, state: .ended, participants: [], addressedID: nil, audibleID: nil,
                              transcript: [], notices: [], remainingSeconds: 0),
                        primaryHostID: "host-a", sessionID: "mock-session-1")
        #expect(h.group.snapshot?.seq == seq && h.voice.phase == .live)
    }

    @Test func keepalivesHoldOffDegradedAndStalenessPulls() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        let rows = h.group.transcriptRows
        try await h.advance(milliseconds: 8_000, step: 1_000)
        h.transport.keepalive()
        try await h.advance(milliseconds: 8_000, step: 1_000)
        #expect(!h.group.isDegraded)
        #expect(h.group.transcriptRows == rows, "a keepalive's empty delta keeps the transcript")
        let pulls = h.transport.pulls
        try await h.advance(milliseconds: 3_000, step: 1_000)
        #expect(h.transport.pulls > pulls, "stale past 10 s: pull")
    }

    @Test func aReconnectPullsTheFullSnapshot() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        let pulls = h.transport.pulls
        h.primaryPeer.drop()
        try await waitForGroup("reconnect snapshot") { h.transport.pulls > pulls }
        #expect(h.voice.phase == .reconnecting || h.voice.phase == .live)
        #expect(h.transport.pulls > pulls)
    }

    @Test func deltaPushesUpsertByIDInPlaceAndTrimToTheNewest200() {
        func entry(_ id: String, _ text: String) -> CompanionGroupTranscriptEntry {
            .init(id: id, participantID: nil, speaker: "You", text: text, isFinal: false)
        }
        func snapshot(_ seq: Int, _ entries: [CompanionGroupTranscriptEntry], delta: Bool) -> CompanionGroupCallSnapshot {
            .init(callID: "c", seq: seq, state: .active, participants: [], addressedID: nil, audibleID: nil, transcript: entries,
                  transcriptDelta: delta, notices: [], remainingSeconds: 1)
        }
        let base = snapshot(1, [entry("a", "one"), entry("b", "two")], delta: false)
        let merged = snapshot(2, [entry("a", "one more"), entry("c", "three")], delta: true).merged(onto: base)
        #expect(merged.transcript.map(\.id) == ["a", "b", "c"])
        #expect(merged.transcript[0].text == "one more")
        #expect(!merged.transcriptDelta)
        let many = snapshot(3, (0..<250).map { entry("x\($0)", "") }, delta: true).merged(onto: merged)
        #expect(many.transcript.count == 200 && many.transcript.last?.id == "x249")
    }

    @Test func routesFollowHearsMicAndAudibleOnly() {
        func leg(_ id: String, _ status: CompanionGroupParticipantStatus, hears: Bool?) -> CompanionGroupParticipant {
            .init(id: id, hostID: "h", label: "L", providerLabel: "P", voiceLabel: "V", status: status, queued: 0, isPrimary: false, hearsMic: hears)
        }
        let participants = [leg("a", .listening, hears: true), leg("b", .muted, hears: true), leg("c", .connecting, hears: false),
                            leg("d", .waiting, hears: nil)]
        func snapshot(_ state: CompanionGroupCallSnapshot.State, audible: String?) -> CompanionGroupCallSnapshot {
            .init(callID: "c", seq: 1, state: state, participants: participants, addressedID: "c", audibleID: audible, transcript: [],
                  notices: [], remainingSeconds: 1)
        }
        let routes = CompanionGroupLegRoute.routes(snapshot(.active, audible: "a"), personMuted: false)
        #expect(routes["a"] == .init(sendMicrophone: true, play: true))
        #expect(routes["b"] == .init(sendMicrophone: true, play: false), "muted: listen-only")
        #expect(routes["c"] == .closed, "addressed but not hearing: the indicator never gates the mic")
        #expect(routes["d"] == .closed, "a missing hearsMic is false")
        #expect(CompanionGroupLegRoute.routes(snapshot(.active, audible: "a"), personMuted: true).values.allSatisfy { !$0.sendMicrophone })
        #expect(CompanionGroupLegRoute.routes(snapshot(.ended, audible: "a"), personMuted: false).values.allSatisfy { $0 == .closed })
    }

    @Test func aSnapshotMissingHearsMicIsPulled() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        let current = try #require(h.group.snapshot)
        let invalid = CompanionGroupCallSnapshot(
            callID: current.callID, seq: current.seq + 1, state: .active,
            participants: current.participants.map { var p = $0; p.hearsMic = nil; return p },
            addressedID: current.addressedID, audibleID: nil, transcript: [], transcriptDelta: true, notices: current.notices, remainingSeconds: 1)
        let pulls = h.transport.pulls
        h.group.receive(invalid, primaryHostID: "host-a", sessionID: current.callID)
        #expect(!h.legPeer.microphoneEnabled && !h.primaryPeer.microphoneEnabled)
        try await waitForGroup("missing hearsMic snapshot") { h.transport.pulls > pulls }
        #expect(h.transport.pulls == pulls + 1)
        #expect(h.legPeer.microphoneEnabled, "the full snapshot restores it")
    }

    @Test func aStoppedPrimaryDispatcherEndsTheCallWithFixedText() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.endCall(.turnedOff)
        #expect(h.voice.phase == .ended(.dispatcherStopped))
        #expect(CompanionVoiceEndReason.dispatcherStopped.message == "The Dispatcher was stopped or turned off on your computer, so the call ended.")
        #expect(h.legPeer.closeCount == 1)
    }

    @Test func aQuietGroupCallEndsWithFixedText() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.endCall(.idle)
        #expect(h.voice.phase == .ended(.quietPeriod))
        #expect(CompanionVoiceEndReason.quietPeriod.message == "The call ended after a quiet period.")
        #expect(h.legPeer.closeCount == 1)
    }

    @Test func anUnknownEndReasonEndsWithGenericText() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.endCall(CompanionGroupCallEndReason(wire: "something_new"))
        #expect(h.voice.phase == .ended(.hangup))
        #expect(CompanionVoiceEndReason.hangup.message == "Call ended.", "unknown reasons show the generic text")
        #expect(h.legPeer.closeCount == 1)
    }

    @Test func endReasonsDecodeFromTheWire() {
        let known: [String: CompanionGroupCallEndReason] = ["stopped": .stopped, "cap": .cap, "backend": .backend,
                                                            "turned_off": .turnedOff, "failed": .failed, "idle": .idle]
        for (wire, reason) in known { #expect(CompanionGroupCallEndReason(wire: wire) == reason, "\(wire)") }
        #expect(CompanionGroupCallEndReason(wire: "something_new") == .unknown)
        #expect(CompanionGroupCallEndReason(wire: "") == .unknown)
    }

    // MARK: Review fixes (go-review-group on 483f9d036); the first five are its probes, now passing

    // Round 2 (desktop rule): `add` is atomic. Abandoning it mid-flight waits for the answer; ok makes the call a
    // group (same call id) whose new leg is ended, drawn as 1:1 while only the primary is present.

    @Test func turningGroupCallsOffDuringAnAcceptedAddUpgradesThenEndsTheNewLeg() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        let consent = try await h.reachConsent()
        try await h.whileAdding(consent) {
            h.enabled = false
            h.group.settingDisabled()
            #expect(h.box.groupPeers.allSatisfy { $0.closed }, "the joining peer closes at once")
            #expect(h.voice.phase == .live, "flipping the toggle mid-add doesn't end the person's call")
        }
        #expect(h.group.isGroup, "add succeeded: the call is a group from then on")
        #expect(h.group.callID == h.voice.sessionID, "same call id")
        #expect(!h.group.showsGroupLayout, "only the primary: drawn as the 1:1 call")
        #expect(h.group.sheet == nil)
        #expect(h.box.groupPeers.allSatisfy { $0.closeCount == 1 }, "closed once")
        #expect(h.sent == [.endLeg(legID: h.legB)])
        #expect(h.voice.phase == .live && !h.primaryPeer.closed && h.primaryPeer.microphoneEnabled, "the call goes on as before")
    }

    @Test func cancelWhileAddingUpgradesThenEndsTheNewLeg() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        let consent = try await h.reachConsent()
        try await h.whileAdding(consent) {
            #expect(h.group.sheet == .joining)
            h.group.cancelSheet()
            #expect(h.legPeer.closed)
            #expect(!h.group.isGroup, "nothing changes before the answer")
        }
        #expect(h.group.isGroup && !h.group.showsGroupLayout)
        #expect(h.legPeer.closeCount == 1)
        #expect(h.sent == [.endLeg(legID: h.legB)])
        #expect(h.voice.phase == .live)
        #expect(h.group.canAdd, "the person can Add again")
    }

    @Test func cancelWhileAddingStaysOneToOneWhenTheAddFails() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        let consent = try await h.reachConsent()
        h.transport.addFailure = .hostOffline
        try await h.whileAdding(consent) {
            h.group.cancelSheet()
        }
        #expect(!h.group.isGroup)
        #expect(h.group.sheet == nil, "abandoned: no failure shown")
        #expect(h.sent.isEmpty)
        #expect(h.voice.phase == .live)
    }

    @Test func anAbandonedAddStillHearsTheGroupEnd() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        let consent = try await h.reachConsent()
        try await h.whileAdding(consent) {
            h.group.cancelSheet()
        }
        // The primary adopted the 1:1 session as a group; it now ends it (idle). The phone must end the call.
        h.transport.endCall(.idle)
        #expect(h.voice.phase == .ended(.quietPeriod))
    }

    @Test func anUpgradedCallWithOnlyThePrimaryShowsTheGroupTranscript() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        let session = try #require(h.voice.sessionID)
        h.voice.handle(.transcript(speaker: .person, text: "Phone-only line.", itemID: "p1", isFinal: true, sessionID: session), hostID: "host-a")
        #expect(h.voice.lines.map(\.text) == ["Phone-only line."])
        let consent = try await h.reachConsent()
        try await h.whileAdding(consent) {
            h.group.cancelSheet()
        }
        #expect(h.group.isGroup && !h.group.showsGroupLayout, "drawn as the 1:1 call")
        // The group transcript replaces the 1:1 one: the earlier turns, carried over by the primary.
        #expect(h.voice.lines.map(\.text) == ["What is the build doing?", "Step 3 of 5."])
        #expect(h.voice.lines.map(\.speaker) == [.person, .voice])
        // New group turns appear; a late 1:1 transcript event does not.
        h.transport.speak(h.legA, "Build is green.")
        h.voice.handle(.transcript(speaker: .voice, text: "Late 1:1 line.", itemID: "late", isFinal: true, sessionID: session), hostID: "host-a")
        #expect(h.voice.lines.map(\.text) == ["What is the build doing?", "Step 3 of 5.", "Build is green."])
        let ids = h.voice.lines.map(\.id)
        h.transport.keepalive()
        #expect(h.voice.lines.map(\.id) == ids, "stable line ids")
        h.voice.end()
        try await waitForGroup("primary-only end_all") { h.sent.contains(.endAll) }
        #expect(h.voice.lines.isEmpty, "nothing kept after the call")
    }

    // Round 3

    @Test func reAddingIntoAnExistingGroupUsesTheDesktopAnswerShape() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        let firstB = h.legB
        h.transport.leave(firstB)
        #expect(h.group.canAdd, "room again after Atlas left")
        let consent = try await h.reachConsent()
        try await h.group.confirmTestAdd(consent)
        try await waitForGroup("second B snapshot") { h.group.participants.count == 3 }
        let secondB = try #require(h.transport.legIDs.last)
        #expect(secondB != firstB)
        #expect(h.group.sheet == nil, "the answer names only the new leg: still a success")
        #expect(!h.legPeer.closed, "the new leg's peer stays open")
        #expect(!h.sent.contains(.endLeg(legID: secondB)))
        h.transport.join(secondB)
        #expect(h.group.showsGroupLayout)
        #expect(h.legPeer.microphoneEnabled)
    }

    @Test func reAddingAfterACancelledAddWorks() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        let consent = try await h.reachConsent()
        try await h.whileAdding(consent) {
            h.group.cancelSheet()
        }
        #expect(h.group.isGroup && h.group.canAdd)
        let again = try await h.reachConsent()
        try await h.group.confirmTestAdd(again)
        try await waitForGroup("new leg after cancelled add") { h.group.participants.count == 3 }
        #expect(h.group.sheet == nil)
        h.transport.join(h.legB)
        #expect(h.group.showsGroupLayout && !h.legPeer.closed)
    }

    @Test func anAnswerThatIsNeitherAnUpgradeNorThisGroupEndsTheLegItNames() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        h.group.shutdown()
        let group = CompanionGroupCallController(voice: h.voice, transport: NoAdoptedLegTransport(h.transport),
                                                 makePeer: { CompanionMockVoicePeer() }, clock: h.clock.clock, isEnabled: { true })
        defer { group.shutdown() }
        try await group.beginTestAdd()
        group.select("mock-host-b")
        try await group.reviewTestAdd()
        guard case .confirming(let consent) = group.sheet else { Issue.record("no consent"); return }
        try await group.confirmTestAdd(consent)
        try await waitForGroup("unadopted end_leg") { !h.sent.isEmpty }
        #expect(!group.isGroup, "stays 1:1")
        #expect(group.sheet == .failed(CompanionGroupCallError.failed.message))
        #expect(h.sent == [.endLeg(legID: h.legB)], "the billed leg the answer named is ended")
        #expect(h.voice.phase == .live)
    }

    @Test func aCancelledAddNeverFlashesTheGroupLayout() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        let consent = try await h.reachConsent()
        // Freeze the end_leg so the initial snapshot still shows the abandoned leg connecting.
        h.transport.holdNextControl = true
        try await h.whileAdding(consent) { h.group.cancelSheet() }
        try await h.waitForHeldControl()
        #expect(h.group.snapshot?.participants.last?.status == .connecting)
        #expect(h.group.isGroup && !h.group.showsGroupLayout)
        #expect(h.group.participants.last?.status == .ended, "drawn ended, with no problem text")
        h.transport.releaseControl()
        try await waitForGroup("abandoned end_leg answer") { !h.group.isSendingControlForTesting }
        #expect(!h.group.showsGroupLayout)
    }

    @Test func theOneToOneLayoutNamesALeftParticipantsWords() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.speak(h.legB, "Atlas words before leaving.")
        h.transport.floorFreed()
        h.transport.speak(h.legA, "Navi again.")
        h.transport.floorFreed()
        h.transport.leave(h.legB)
        #expect(h.group.isGroup && !h.group.showsGroupLayout, "back to the 1:1 layout")
        let atlas = try #require(h.voice.lines.first { $0.text == "Atlas words before leaving." })
        #expect(atlas.speakerName == "Atlas")
        #expect(atlas.speakerLabel(dispatcherName: "Navi") == "Atlas", "shown and read as Atlas, not the call's Dispatcher")
        let navi = try #require(h.voice.lines.first { $0.text == "Navi again." })
        #expect(navi.speakerName == nil && navi.speakerLabel(dispatcherName: "Navi") == "Navi")
        let person = try #require(h.voice.lines.first { $0.speaker == .person })
        #expect(person.speakerLabel(dispatcherName: "Navi") == "You")
    }

    @Test func aGroupLeftWithOnlyThePrimaryHangsUpWithEndAll() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        let consent = try await h.reachConsent()
        try await h.whileAdding(consent) {
            h.group.cancelSheet()
        }
        h.voice.end()
        try await waitForGroup("abandoned add end_all") { h.sent.last == .endAll }
        #expect(h.sent.last == .endAll)
        #expect(h.sent.filter { $0 == .endAll }.count == 1)
        #expect(!h.group.isGroup)
    }

    @Test func theCallEndingWhileAddingEndsTheGroupTheAnswerMade() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        let consent = try await h.reachConsent()
        try await h.whileAdding(consent) {
            h.voice.end()
        }
        try await waitForGroup("late adopted answer end_all") { !h.sent.isEmpty }
        #expect(!h.group.isGroup)
        #expect(h.legPeer.closeCount == 1)
        #expect(h.sent == [.endAll], "adopted by the primary on a call that is over")
    }

    @Test func aGapPushThatClosesALegsMicClosesItAtOnce() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        #expect(h.legPeer.microphoneEnabled)
        let snap = try #require(h.group.snapshot)
        let parts = snap.participants.map { p -> CompanionGroupParticipant in
            var p = p
            if !p.isPrimary { p.status = .paused; p.hearsMic = false }
            return p
        }
        let pulls = h.transport.pulls
        h.transport.holdPulls = true
        let gap = CompanionGroupCallSnapshot(callID: snap.callID, seq: snap.seq + 3, state: .active, participants: parts,
                                             addressedID: snap.addressedID, audibleID: nil, transcript: [], transcriptDelta: true,
                                             notices: snap.notices, remainingSeconds: 100)
        h.group.receive(gap, primaryHostID: "host-a", sessionID: snap.callID)
        #expect(!h.legPeer.microphoneEnabled, "synchronously, before any pull")
        #expect(h.primaryPeer.microphoneEnabled, "the primary still hears the mic")
        try await waitForGroup("bounded gap snapshot") { h.transport.pulls > pulls }
        #expect(!h.legPeer.microphoneEnabled, "a failed pull doesn't reopen it")
        h.voice.toggleMute(); h.voice.toggleMute()
        #expect(!h.legPeer.microphoneEnabled, "re-routing still honours the newer push")
    }

    @Test func aGapPushThatSaysEndedReleasesTheAddedLegsAtOnce() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        let snap = try #require(h.group.snapshot)
        h.transport.holdPulls = true
        let gap = CompanionGroupCallSnapshot(callID: snap.callID, seq: snap.seq + 3, state: .ended, endReason: .stopped,
                                             participants: snap.participants, addressedID: nil, audibleID: nil, transcript: [],
                                             transcriptDelta: true, notices: snap.notices, remainingSeconds: 0)
        h.group.receive(gap, primaryHostID: "host-a", sessionID: snap.callID)
        #expect(!h.legPeer.microphoneEnabled)
        #expect(h.legPeer.closeCount == 1)
        #expect(!h.primaryPeer.microphoneEnabled, "nothing is sent until the end is confirmed")
    }

    @Test func aStaleGroupClosesTheAddedMicAndRetriesThePullWithBackoff() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        #expect(h.legPeer.microphoneEnabled)
        h.transport.holdPulls = true
        try await h.advance(milliseconds: 10_500, step: 500)
        #expect(h.group.isDegraded)
        #expect(!h.legPeer.microphoneEnabled, "degraded: no mic to added legs")
        #expect(!h.legPeer.remoteAudioEnabled)
        let pulls = h.transport.pulls
        try await h.advance(milliseconds: 25_000, step: 500)
        let retries = h.transport.pulls - pulls
        #expect(retries >= 3, "retried")
        #expect(retries <= 6, "bounded: 1, 2, 4, then every 8 s")
        h.transport.holdPulls = false
        try await h.advance(milliseconds: 8_500, step: 500)
        #expect(!h.group.isDegraded)
        #expect(h.legPeer.microphoneEnabled, "a fresh snapshot restores the route")
    }

    @Test func duplicateTranscriptIDsNeverTrap() async throws {
        func entry(_ id: String, _ text: String) -> CompanionGroupTranscriptEntry {
            .init(id: id, participantID: nil, speaker: "You", text: text, isFinal: true)
        }
        let base = CompanionGroupCallSnapshot(callID: "c", seq: 1, state: .active, participants: [], addressedID: nil, audibleID: nil,
                                              transcript: [entry("a", "1"), entry("b", "2"), entry("a", "3")], notices: [], remainingSeconds: 1)
        let delta = CompanionGroupCallSnapshot(callID: "c", seq: 2, state: .active, participants: [], addressedID: nil, audibleID: nil,
                                               transcript: [entry("b", "4"), entry("c", "5"), entry("c", "6")], transcriptDelta: true,
                                               notices: [], remainingSeconds: 1)
        let merged = delta.merged(onto: base)
        #expect(merged.transcript.map(\.id) == ["a", "b", "c"], "first-seen order")
        #expect(merged.transcript.map(\.text) == ["3", "4", "6"], "latest content")

        // And through the controller: a full snapshot with a repeated id.
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        let snap = try #require(h.group.snapshot)
        let full = CompanionGroupCallSnapshot(callID: snap.callID, seq: snap.seq + 1, state: .active, participants: snap.participants,
                                              addressedID: snap.addressedID, audibleID: snap.audibleID,
                                              transcript: [entry("x", "1"), entry("x", "2")], notices: snap.notices, remainingSeconds: 10)
        h.group.receive(full, primaryHostID: "host-a", sessionID: snap.callID)
        #expect(h.group.snapshot?.transcript.map(\.text) == ["2"])
        #expect(h.group.transcriptRows.count == Set(h.group.transcriptRows.map(\.id)).count, "unique row ids")
    }

    @Test func controlsGoInOrderEvenWhenAnAnswerIsSlow() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.holdNextControl = true
        h.group.address(h.legB)
        h.group.setMuted(h.legA, muted: true)
        try await h.waitForHeldControl()
        #expect(h.sent == [.address(legID: h.legB)], "the second waits for the first's answer")
        h.transport.releaseControl()
        try await waitForGroup("ordered address and mute answers") { h.transport.controlsAnswered.count == 2 }
        #expect(h.transport.controlsAnswered == [.address(legID: h.legB), .mute(legID: h.legA)])
    }

    @Test func aRefusedControlResyncsFromAFullSnapshot() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        let pulls = h.transport.pulls
        h.transport.controlFailure = .notActive
        h.group.address(h.legB)
        try await waitForGroup("refused control resync") { h.transport.pulls > pulls }
        #expect(h.transport.pulls == pulls + 1)
    }

    @Test func anInterruptedTurnIsNeverReportedDrained() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.speak(h.legB, "Atlas here.")
        h.legPeer.level = 0.5
        try await h.advance(milliseconds: 200)
        h.transport.holdNextControl = true
        h.group.interrupt()
        try await h.waitForHeldControl()
        // The primary hasn't taken the interrupt yet: its keepalive still names Atlas audible.
        h.transport.keepalive()
        h.legPeer.level = 0.5
        try await h.advance(milliseconds: 200)
        h.legPeer.level = 0
        try await h.advance(milliseconds: 1_500)
        #expect(!h.sent.contains(.drained(legID: h.legB)))
        h.transport.releaseControl()
        try await waitForGroup("interrupt after keepalive") { !h.group.isSendingControlForTesting }
        #expect(!h.sent.contains(.drained(legID: h.legB)))
    }

    @Test func aHungControlNeverBlocksEndAll() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.holdNextControl = true   // never answered
        h.group.address(h.legB)
        try await h.waitForHeldControl()
        h.group.setMuted(h.legA, muted: true)
        try await h.parkClock("held address timeout armed")
        h.group.endAll()
        try await waitForGroup("end_all cancels held address and its timer") {
            h.sent.contains(.endAll) && h.transport.heldCount(.control) == 0 && h.clock.sleeperCount == 0
        }
        h.transport.releaseControl()
        #expect(h.sent == [.address(legID: h.legB), .endAll], "the queued mute was discarded")
        #expect(h.transport.controlsAnswered == [.endAll])
    }

    @Test func anUnansweredControlTimesOutResyncsAndTheQueueMovesOn() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.holdNextControl = true
        h.group.address(h.legB)
        h.group.setMuted(h.legA, muted: true)
        try await h.waitForHeldControl()
        #expect(h.sent == [.address(legID: h.legB)])
        let pulls = h.transport.pulls
        try await h.advance(milliseconds: 10_500, step: 500)
        #expect(h.sent == [.address(legID: h.legB), .mute(legID: h.legA)], "the next control goes after the timeout")
        try await waitForGroup("timed out address cancelled") { h.transport.heldCount(.control) == 0 }
        #expect(h.transport.controlsAnswered == [.mute(legID: h.legA)])
        #expect(h.transport.pulls > pulls, "resynced")
    }

    @Test func theNextCallsControlsDontWaitOnTheLastCallsStuckOne() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.holdNextControl = true
        h.group.address(h.legB)
        try await h.waitForHeldControl()
        h.group.endAll()
        try await waitForGroup("previous end_all") { h.sent.contains(.endAll) }
        // A new call, a new group: its controls go at once.
        try await h.live()
        let consent = try await h.reachConsent()
        try await h.group.confirmTestAdd(consent)
        try await waitForGroup("next call snapshot") { h.group.snapshot != nil }
        let newB = try #require(h.group.participants.first { !$0.isPrimary }?.id)
        h.transport.join(newB)
        let before = h.sent.count
        h.group.setMuted(newB, muted: true)
        try await waitForGroup("next call mute") { h.sent.count > before }
        #expect(h.sent.count == before + 1 && h.sent.last == .mute(legID: newB))
        h.transport.releaseControl()
    }

    @Test func aLaterTurnOfAnInterruptedLegStillDrains() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.speak(h.legB, "Atlas here.")
        h.group.interrupt()
        try await waitForGroup("interrupt frees floor") { h.group.snapshot?.audibleID == nil }
        #expect(h.group.snapshot?.audibleID == nil)
        h.transport.speak(h.legB, "Next turn.")
        h.legPeer.level = 0.5
        try await h.advance(milliseconds: 200)
        h.legPeer.level = 0
        try await h.advance(milliseconds: 1_000)
        #expect(h.sent.filter { $0 == .drained(legID: h.legB) }.count == 1)
    }

    @Test func aNewTurnOfTheSameLegDrainsEvenIfTheFreeFloorWasNeverSeen() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.added()
        h.transport.speak(h.legB, "Atlas here.")
        h.transport.holdNextControl = true   // the primary hasn't taken the interrupt: Atlas stays audible
        h.group.interrupt()
        try await h.waitForHeldControl()
        h.legPeer.level = 0.5
        try await h.advance(milliseconds: 200)
        h.legPeer.level = 0
        try await h.advance(milliseconds: 1_000)
        #expect(!h.sent.contains(.drained(legID: h.legB)), "the interrupted turn never drains")
        // A new reply from Atlas (the free floor in between was coalesced away): a new turn.
        h.transport.speak(h.legB, "Second reply.")
        h.legPeer.level = 0.5
        try await h.advance(milliseconds: 200)
        h.legPeer.level = 0
        try await h.advance(milliseconds: 1_000)
        h.transport.releaseControl()          // drained queues behind the interrupt, in order
        try await waitForGroup("drained after interrupt") { !h.group.isSendingControlForTesting }
        #expect(h.sent.filter { $0 == .drained(legID: h.legB) }.count == 1)
        let interruptAt = try #require(h.sent.firstIndex(of: .interrupt))
        let drainedAt = try #require(h.sent.firstIndex(of: .drained(legID: h.legB)))
        #expect(interruptAt < drainedAt)
    }

    @Test func addsHintSaysWhyItIsDimmed() async throws {
        let h = GroupHarness()
        defer { h.shutdown() }
        try await h.live()
        #expect(h.group.addUnavailableReason == nil)
        try await h.group.beginTestAdd()
        #expect(h.group.addUnavailableReason == "Adding is already in progress.")
        h.group.cancelSheet()
        let consent = try await h.reachConsent()
        try await h.group.confirmTestAdd(consent)
        try await waitForGroup("added participant snapshot") { h.group.snapshot != nil }
        h.transport.join(h.legB)
        #expect(h.group.addUnavailableReason == "The call already has 2 Dispatchers.")
    }

    @Test func refusalCodesMapToFixedText() {
        for code in ["too_many", "consent_changed", "host_offline", "group_calls_off", "voice_calls_off", "voice_not_configured",
                     "provider_needs_data_channel", "host_outdated", "not_upgradable"] {
            #expect(CompanionGroupCallError(code: code) != .failed, "\(code) is known")
        }
        #expect(CompanionGroupCallError(code: "something_new") == .failed)
        #expect(CompanionGroupCallUnavailableReason(wire: "something_new") == .unknown)
        #expect(CompanionGroupCallError(code: "cap") == .failed, "cap is an end reason, not a refusal")
    }
}

/// Answers `add` with no adopted leg, even for the first add (a malformed or foreign answer).
@MainActor private final class NoAdoptedLegTransport: CompanionGroupCallTransport {
    nonisolated deinit {}
    let inner: CompanionMockGroupCallTransport
    init(_ inner: CompanionMockGroupCallTransport) { self.inner = inner }
    var onSnapshot: (@MainActor (String, String, CompanionGroupCallSnapshot) -> Void)? {
        get { inner.onSnapshot } set { inner.onSnapshot = newValue }
    }
    func capability(hostID: String) -> CompanionGroupCallCapability? { inner.capability(hostID: hostID) }
    func hosts(primaryHostID: String, sessionID: String) async throws -> CompanionGroupCallHosts {
        try await inner.hosts(primaryHostID: primaryHostID, sessionID: sessionID)
    }
    func prepareAdd(primaryHostID: String, sessionID: String, hostID: String) async throws -> CompanionGroupCallConsentRequest {
        try await inner.prepareAdd(primaryHostID: primaryHostID, sessionID: sessionID, hostID: hostID)
    }
    func add(primaryHostID: String, consentID: String, offerSDP: String) async throws -> CompanionGroupCallStarted {
        let started = try await inner.add(primaryHostID: primaryHostID, consentID: consentID, offerSDP: offerSDP)
        return .init(callID: started.callID, legs: started.legs.filter { !$0.adopted })
    }
    func snapshot(primaryHostID: String, callID: String) async throws -> CompanionGroupCallSnapshot {
        try await inner.snapshot(primaryHostID: primaryHostID, callID: callID)
    }
    func control(primaryHostID: String, callID: String, _ control: CompanionGroupCallControl) async throws {
        try await inner.control(primaryHostID: primaryHostID, callID: callID, control)
    }
}

/// Records the system call UI's requests; starts succeed.
@MainActor final class RecordingSystemCall: CompanionVoiceSystemCall {
    nonisolated deinit {}
    var onAction: (@MainActor (CompanionVoiceSystemCallAction) -> Bool)?
    private(set) var starts = 0
    private(set) var ends: [CompanionVoicePhase] = []
    func startCall() async -> Bool {
        starts += 1
        _ = onAction?(.prepareAudio)
        _ = onAction?(.audioActivated)
        return true
    }
    func reportConnected() {}
    func reportMuted(_ muted: Bool) {}
    func requestResume() {}
    func callEnded(_ outcome: CompanionVoicePhase) { ends.append(outcome) }
}

@Test(arguments: [0, 1, 1_200, 86_399, 86_400, 86_401, Int.max])
func groupCallTimeCopyHonorsTheNoCapSentinel(seconds: Int) {
    let consent = [0: "0 min", 1: "0 min 1 s", 1_200: "20 min", 86_399: "1439 min 59 s"]
    let active = [0: "0 min left", 1: "1 min left", 1_200: "20 min left", 86_399: "1440 min left"]
    #expect(CompanionGroupCall.capText(seconds) == consent[seconds])
    #expect(CompanionGroupCall.remainingText(seconds) == (active[seconds] ?? "Connected"))
}
