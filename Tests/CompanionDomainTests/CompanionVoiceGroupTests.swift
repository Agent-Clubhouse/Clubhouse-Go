import Foundation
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
        transport.oneToOneTranscript = [(true, "What is the build doing?"), (false, "Step 3 of 5.")]
    }

    final class Box { var voicePeers: [CompanionMockVoicePeer] = []; var groupPeers: [CompanionMockVoicePeer] = [] }
    let box: Box
    var primaryPeer: CompanionMockVoicePeer { box.voicePeers.last! }
    var legPeer: CompanionMockVoicePeer { box.groupPeers.last! }

    func settle() async { for _ in 0..<30 { await Task.yield() } }

    func live() async {
        await voice.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi")
        await settle()
        #expect(voice.phase == .live)
    }

    /// Add → choose Atlas → consent listed. Nothing connected yet.
    @discardableResult
    func reachConsent(_ hostID: String = "mock-host-b") async -> CompanionGroupCallConsentRequest? {
        await group.beginAdd()
        group.select(hostID)
        await group.review()
        guard case .confirming(let consent) = group.sheet else { return nil }
        return consent
    }

    /// A full add: consent, confirm, upgrade, B joins.
    func added() async {
        await live()
        let consent = await reachConsent()
        await group.addParticipant(consent: consent!)
        await settle()
        transport.join(legB)
        await settle()
    }

    var legA: String { transport.legIDs[0] }
    var legB: String { transport.legIDs[1] }
    var sent: [CompanionGroupCallControl] { transport.controls }

    func advance(milliseconds total: Int, step: Int = 50) async {
        var remaining = total
        while remaining > 0 {
            let chunk = min(step, remaining)
            clock.advance(by: .milliseconds(chunk))
            await settle()
            remaining -= chunk
        }
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct CompanionVoiceGroupTests {

    // MARK: Visibility

    @Test func addIsHiddenWithTheToggleOffWithoutVoiceOrWithAnOldPrimary() async {
        let h = GroupHarness()
        #expect(!h.group.showsAdd, "no call, no Add")
        await h.live()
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

    @Test func theUnavailableTransportNeverOffersAdd() async {
        let h = GroupHarness()
        await h.live()
        let group = CompanionGroupCallController(voice: h.voice, transport: CompanionUnavailableGroupCallTransport(),
                                                 makePeer: { CompanionMockVoicePeer() }, isEnabled: { true })
        #expect(!group.showsAdd)
        group.shutdown()
    }

    // MARK: Consent first

    @Test func nothingConnectsBeforeTheExactConsentIsConfirmed() async throws {
        let h = GroupHarness()
        await h.live()
        let consent = try #require(await h.reachConsent())
        #expect(consent.participants.map(\.hostID) == ["host-a", "mock-host-b"], "the current participant first, then the new one")
        #expect(consent.capSeconds == CompanionGroupCall.defaultCapSeconds)
        #expect(consent.upgradeOf == h.voice.sessionID)
        #expect(h.box.groupPeers.isEmpty, "no peer, offer or audio before confirmation")
        #expect(h.transport.adds.isEmpty)
        // A consent the person didn't see is refused.
        let altered = CompanionGroupCallConsentRequest(id: consent.id, participants: consent.participants, capSeconds: consent.capSeconds * 2,
                                                       upgradeOf: consent.upgradeOf)
        await h.group.addParticipant(consent: altered)
        #expect(h.transport.adds.isEmpty && h.box.groupPeers.isEmpty)
        // Cancel: the listed consent can't be used afterwards.
        h.group.cancelSheet()
        await h.group.addParticipant(consent: consent)
        #expect(h.transport.adds.isEmpty && h.box.groupPeers.isEmpty)
        #expect(!h.group.isGroup)
    }

    @Test func aConsentIsUsedOnce() async throws {
        let h = GroupHarness()
        await h.live()
        let consent = try #require(await h.reachConsent())
        await h.group.addParticipant(consent: consent)
        await h.group.addParticipant(consent: consent)
        #expect(h.transport.adds.count == 1)
        #expect(h.box.groupPeers.count == 1)
    }

    @Test func azureHostsShowButCantBeSelected() async throws {
        let h = GroupHarness()
        await h.live()
        await h.group.beginAdd()
        guard case .choose(let hosts) = h.group.sheet else { Issue.record("no list"); return }
        #expect(hosts.eligible.map(\.hostID) == ["mock-host-b"])
        #expect(hosts.unavailable.contains { $0.hostID == "mock-host-c" && $0.reason == .providerNeedsDataChannel })
        #expect(hosts.unavailable.contains { $0.hostID == "mock-host-d" && $0.reason == .hostOffline })
        #expect(CompanionGroupCallUnavailableReason.providerNeedsDataChannel.message == "Can't join from phone yet")
        h.group.select("mock-host-c")
        #expect(h.group.selectedHostID == nil)
        h.group.select("mock-host-d")
        #expect(h.group.selectedHostID == nil)
        h.group.select("mock-host-b")
        #expect(h.group.selectedHostID == "mock-host-b")
    }

    @Test func phoneJoinableFromTheHostDecidesNotTheProviderID() async throws {
        let h = GroupHarness()
        // A host that marks a candidate not phone-joinable: shown as unavailable, whatever its provider id.
        h.transport.hostsFixture = .init(eligible: [CompanionGroupCallCandidate(
            hostID: "mock-host-b", label: "Atlas", providerID: "openai-realtime", providerLabel: "X", audioRecipient: "X", voice: "v",
            voiceLabel: "V", activePerMinute: nil, requiresDataChannel: true, phoneJoinable: false)], unavailable: [])
        await h.live()
        await h.group.beginAdd()
        guard case .choose(let hosts) = h.group.sheet else { Issue.record("no list"); return }
        #expect(hosts.eligible.isEmpty)
        #expect(hosts.unavailable.first?.reason == .providerNeedsDataChannel)
    }

    // MARK: Upgrade in place

    @Test func addUpgradesTheOneToOneCallInPlace() async throws {
        let h = GroupHarness()
        let session = "mock-session-1"
        await h.added()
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
        await h.added()
        #expect(!h.group.canAdd)
        await h.group.beginAdd()
        #expect(h.group.sheet == nil)
        #expect(CompanionGroupCall.maximumParticipants == 2)
    }

    @Test func aConsentListingMoreThanTwoIsRefused() async throws {
        let h = GroupHarness()
        h.transport.hostsFixture = .init(eligible: CompanionMockGroupCallTransport.fixture.eligible, unavailable: [])
        await h.live()
        await h.group.beginAdd()
        h.group.select("mock-host-b")
        h.transport.prepareFailure = .tooMany
        await h.group.review()
        #expect(h.group.sheet == .failed(CompanionGroupCallError.tooMany.message))
    }

    // MARK: A failed add changes nothing

    @Test func aFailedAddLeavesTheOneToOneCallExactlyAsItWas() async throws {
        let h = GroupHarness()
        await h.live()
        h.voice.handle(.transcript(speaker: .person, text: "Hello", itemID: "u1", isFinal: true, sessionID: "mock-session-1"), hostID: "host-a")
        let lines = h.voice.lines
        let beatsBefore = h.broker.heartbeats.count
        let consent = try #require(await h.reachConsent())
        h.transport.addFailure = .hostOffline
        await h.group.addParticipant(consent: consent)
        await h.settle()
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
        await h.settle()
        #expect(h.broker.heartbeats.count > beatsBefore)
        // The consent was used up: retrying needs a fresh prepare-add.
        h.transport.addFailure = nil
        h.group.cancelSheet()
        await h.group.addParticipant(consent: consent)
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
        await h.live()
        let consent = try #require(await h.reachConsent())
        h.transport.addFailure = .failed
        await h.group.addParticipant(consent: consent)
        await h.settle()
        #expect(system.starts == 1 && system.ends.isEmpty, "the one system call is untouched")
        #expect(h.voice.usesSystemCall)
    }

    // MARK: Floor routing

    @Test func micGoesOnlyToTheAddressedLegAndPlaybackOnlyFromTheFloorHolder() async throws {
        let h = GroupHarness()
        await h.added()
        // Primary addressed; B connected and waiting.
        #expect(h.voice.groupRoute == .init(sendMicrophone: true, play: false))
        #expect(h.primaryPeer.microphoneEnabled && !h.primaryPeer.remoteAudioEnabled)
        #expect(!h.legPeer.microphoneEnabled && !h.legPeer.remoteAudioEnabled)
        // Address B: the mic moves.
        h.group.address(h.legB)
        await h.settle()
        #expect(h.sent.contains(.address(legID: h.legB)))
        #expect(!h.primaryPeer.microphoneEnabled && h.legPeer.microphoneEnabled)
        // B speaks: only B is heard.
        h.transport.speak(h.legB, "Atlas here.")
        await h.settle()
        #expect(h.legPeer.remoteAudioEnabled && !h.primaryPeer.remoteAudioEnabled)
        // The person's own mute closes every leg's mic.
        h.voice.toggleMute()
        await h.settle()
        #expect(!h.legPeer.microphoneEnabled && !h.primaryPeer.microphoneEnabled)
        h.voice.toggleMute()
        #expect(h.legPeer.microphoneEnabled)
        // Muting B: neither heard nor sent the mic.
        h.group.setMuted(h.legB, muted: true)
        await h.settle()
        #expect(h.group.participants[1].status == .muted)
        #expect(!h.legPeer.microphoneEnabled && !h.legPeer.remoteAudioEnabled)
        #expect(h.primaryPeer.microphoneEnabled, "the addressed participant moves back to the primary")
    }

    @Test func aNewLegGetsNoAudioBeforeItsFirstSnapshot() async throws {
        let h = GroupHarness()
        await h.live()
        let consent = try #require(await h.reachConsent())
        h.transport.holdAdd = true
        let adding = Task { await h.group.addParticipant(consent: consent) }
        await h.settle()
        #expect(!h.legPeer.microphoneEnabled && !h.legPeer.remoteAudioEnabled)
        h.transport.releaseAdd()
        await adding.value
        #expect(!h.legPeer.microphoneEnabled, "connecting, not addressed: no mic")
    }

    @Test func repliesWaitInLineAndShowAsQueued() async throws {
        let h = GroupHarness()
        await h.added()
        h.transport.speak(h.legA, "First.")
        h.transport.speak(h.legB, "Me next.")
        await h.settle()
        #expect(h.group.participants[0].status == .speaking)
        #expect(h.group.participants[1].queued == 1)
        #expect(!h.legPeer.remoteAudioEnabled && h.primaryPeer.remoteAudioEnabled)
        h.group.interrupt()
        await h.settle()
        #expect(h.sent.contains(.interrupt))
        #expect(h.group.snapshot?.audibleID == nil, "no auto-advance after an interrupt")
    }

    @Test func controlsAreSentOnlyWhenValid() async throws {
        let h = GroupHarness()
        await h.added()
        h.group.address(h.legA)       // already addressed
        h.group.setMuted(h.legA, muted: false)  // not muted
        h.group.interrupt()           // nobody audible
        await h.settle()
        #expect(h.sent.isEmpty)
    }

    // MARK: Drained

    @Test func drainedIsSentAfterTheFloorHolderWasHeardThenWentQuiet() async throws {
        let h = GroupHarness()
        await h.added()
        h.transport.speak(h.legB, "Atlas here.")
        await h.settle()
        h.legPeer.level = 0.5
        await h.advance(milliseconds: 200)
        #expect(!h.sent.contains(.drained(legID: h.legB)))
        h.legPeer.level = 0
        await h.advance(milliseconds: 500)
        #expect(!h.sent.contains(.drained(legID: h.legB)), "still inside the quiet window")
        await h.advance(milliseconds: 400)
        #expect(h.sent.filter { $0 == .drained(legID: h.legB) }.count == 1)
    }

    @Test func drainedIsNotSentWhenNothingWasHeard() async throws {
        let h = GroupHarness()
        await h.added()
        h.transport.speak(h.legB, "Atlas here.")
        await h.settle()
        await h.advance(milliseconds: 2_000)
        #expect(!h.sent.contains(.drained(legID: h.legB)))
    }

    // MARK: Per-leg failure and coming back

    @Test func aDroppedLegStopsItsAudioAndLeavesTheOtherAlone() async throws {
        let h = GroupHarness()
        await h.added()
        let peer = h.legPeer
        peer.drop()
        await h.settle()
        #expect(peer.closeCount == 1)
        #expect(h.sent.contains(.mediaLost(legID: h.legB)))
        #expect(h.voice.phase == .live && !h.primaryPeer.closed)
        h.transport.leave(h.legB)
        await h.settle()
        #expect(h.group.participants[1].status == .paused || h.group.participants[1].status == .left)
        #expect(peer.closeCount == 1, "released once")
        if case .notice(let notice) = h.group.transcriptRows.last { #expect(notice.text == "Atlas left") }
    }

    @Test func aLeftParticipantComesBackOnlyWithFreshConsent() async throws {
        let h = GroupHarness()
        await h.added()
        h.legPeer.drop()
        await h.settle()
        h.transport.leave(h.legB)
        await h.settle()
        #expect(h.group.canAdd, "room again once B has left")
        let consent = try #require(await h.reachConsent())
        #expect(consent.upgradeOf == nil, "already a group call")
        #expect(h.transport.prepares.count == 2)
        await h.group.addParticipant(consent: consent)
        await h.settle()
        #expect(h.box.groupPeers.count == 2)
        #expect(h.group.callID == "mock-session-1")
    }

    @Test func anAddedLegThatFailsAtTheHostShowsEndedAndTheCallContinues() async throws {
        let h = GroupHarness()
        h.transport.newLegFails = true
        await h.live()
        let consent = try #require(await h.reachConsent())
        await h.group.addParticipant(consent: consent)
        await h.settle()
        #expect(h.group.isGroup)
        #expect(h.legPeer.closeCount == 1)
        #expect(h.group.participants.last?.status == .ended)
        #expect(h.voice.phase == .live)
    }

    // MARK: Ending

    @Test func endingTheAddedLegKeepsTheCall() async throws {
        let h = GroupHarness()
        await h.added()
        #expect(!h.group.endingEndsCall(h.legB))
        h.group.endLeg(h.legB)
        await h.settle()
        #expect(h.sent.contains(.endLeg(legID: h.legB)))
        #expect(h.legPeer.closeCount == 1)
        #expect(h.voice.phase == .live && h.group.isGroup)
    }

    @Test func endingThePrimaryEndsEverythingOnce() async throws {
        let h = GroupHarness()
        await h.added()
        #expect(h.group.endingEndsCall(h.legA))
        h.group.endLeg(h.legA)
        await h.settle()
        #expect(h.sent.filter { $0 == .endAll }.count == 1)
        #expect(h.voice.phase == .idle)
        #expect(h.legPeer.closeCount == 1 && h.primaryPeer.closed)
        #expect(!h.group.isGroup)
        h.group.endAll()
        await h.settle()
        #expect(h.sent.filter { $0 == .endAll }.count == 1)
        #expect(h.legPeer.closeCount == 1)
    }

    @Test func theCallsOwnEndTearsTheGroupDownExactlyOnce() async throws {
        let h = GroupHarness()
        await h.added()
        h.voice.end()  // the in-app End, or the system's End
        await h.settle()
        #expect(h.legPeer.closeCount == 1)
        #expect(h.sent.filter { $0 == .endAll }.count == 1)
        #expect(!h.group.isGroup && h.group.snapshot == nil)
        h.voice.shutdown()
        h.group.shutdown()
        #expect(h.legPeer.closeCount == 1)
    }

    @Test func theCapEndsTheWholeCall() async throws {
        let h = GroupHarness()
        await h.added()
        h.transport.endCall(.cap)
        await h.settle()
        #expect(h.voice.phase == .ended(.lifetimeCap))
        #expect(h.legPeer.closeCount == 1 && h.primaryPeer.closed)
        #expect(!h.audio.active)
        #expect(!h.sent.contains(.endAll), "the primary ended it; nothing is sent back")
    }

    @Test func turningGroupCallsOffEndsTheGroupCall() async throws {
        let h = GroupHarness()
        await h.added()
        h.enabled = false
        h.group.settingDisabled()
        await h.settle()
        #expect(h.voice.phase == .idle)
        #expect(h.legPeer.closeCount == 1)
    }

    @Test func teardownDuringAnAddClosesTheJoiningPeerOnce() async throws {
        let h = GroupHarness()
        await h.live()
        let consent = try #require(await h.reachConsent())
        h.transport.holdAdd = true
        let adding = Task { await h.group.addParticipant(consent: consent) }
        await h.settle()
        h.voice.end()
        h.transport.releaseAdd()
        await adding.value
        await h.settle()
        #expect(h.legPeer.closeCount == 1)
        #expect(!h.group.isGroup)
    }

    // MARK: Snapshots

    @Test func seqGapsPullTheFullSnapshotAndOlderPushesAreIgnored() async throws {
        let h = GroupHarness()
        await h.added()
        let pulls = h.transport.pulls
        h.transport.skipSeq(by: 3)
        await h.settle()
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
        await h.added()
        let rows = h.group.transcriptRows
        await h.advance(milliseconds: 8_000, step: 1_000)
        h.transport.keepalive()
        await h.settle()
        await h.advance(milliseconds: 8_000, step: 1_000)
        #expect(!h.group.isDegraded)
        #expect(h.group.transcriptRows == rows, "a keepalive's empty delta keeps the transcript")
        let pulls = h.transport.pulls
        await h.advance(milliseconds: 3_000, step: 1_000)
        #expect(h.transport.pulls > pulls, "stale past 10 s: pull")
    }

    @Test func aReconnectPullsTheFullSnapshot() async throws {
        let h = GroupHarness()
        await h.added()
        let pulls = h.transport.pulls
        h.primaryPeer.drop()
        await h.settle()
        #expect(h.voice.phase == .reconnecting || h.voice.phase == .live)
        await h.settle()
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

    @Test func routesMirrorTheDesktopRenderer() {
        let participants: [CompanionGroupParticipant] = CompanionGroupParticipantStatus.allCases.enumerated().map {
            .init(id: "l\($0.offset)", hostID: "h", label: "L", providerLabel: "P", voiceLabel: "V", status: $0.element, queued: 0, isPrimary: false)
        }
        for participant in participants {
            let snapshot = CompanionGroupCallSnapshot(callID: "c", seq: 1, state: .active, participants: participants,
                                                      addressedID: participant.id, audibleID: participant.id, transcript: [],
                                                      notices: [], remainingSeconds: 1)
            let route = CompanionGroupLegRoute.routes(snapshot, personMuted: false)[participant.id]
            #expect(route == .init(sendMicrophone: participant.status.isReachable, play: participant.status.isReachable))
            #expect(CompanionGroupLegRoute.routes(snapshot, personMuted: true)[participant.id]?.sendMicrophone == false)
        }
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
