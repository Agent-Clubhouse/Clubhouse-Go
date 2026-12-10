import Foundation
import Observation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Group calls (Agent-Clubhouse/Clubhouse#5189): adds a second Dispatcher to the running 1:1 call and runs the call
/// as a group from then on. See CompanionVoiceGroup.swift for the model and contract.
///
/// - The 1:1 `CompanionVoiceController` keeps everything it owns: the ONE CallKit call, the audio session, the
///   primary leg's peer, session, heartbeat and recovery. This controller owns only the ADDED leg's peer.
/// - Consent first: the added leg's peer and offer are made only after the person confirms the exact consent the
///   primary listed (every destination and the cap). A consent is used once, whatever the outcome.
/// - `add` is all-or-nothing: a failure leaves the 1:1 call exactly as it was. Snapshots count only after it.
/// - Routing follows the primary's snapshot: the microphone only to the addressed leg, playback only from the
///   floor-holder, nothing to a muted, paused, left or ended leg. Until its first snapshot a new leg gets neither.
/// - Teardown releases the added leg's media exactly once, whatever ends it.
@MainActor @Observable final class CompanionGroupCallController {
    // ARC-only teardown: values, weakly-captured hooks and cancellable tasks; `shutdown` releases media before the
    // owner drops this. See docs/isolated-deinit.md.
    nonisolated deinit {}

    /// After the floor-holder was heard, this long under the silence floor counts as its playback finished.
    static let groupDrainQuietWindow: Duration = .milliseconds(700)

    /// The Add sheet (consent first).
    enum Sheet: Equatable {
        case loading
        /// Who could join now, and who can't (with a fixed reason).
        case choose(CompanionGroupCallHosts)
        /// Every destination and the cap, waiting for the person's confirmation.
        case confirming(CompanionGroupCallConsentRequest)
        case joining
        case failed(String)
    }

    /// One row of the one transcript: words, or an inline joined/left notice.
    enum TranscriptRow: Equatable, Identifiable {
        case entry(CompanionGroupTranscriptEntry)
        case notice(CompanionGroupCallNotice)
        var id: String {
            switch self {
            case .entry(let entry): "e-" + entry.id
            case .notice(let notice): "n-" + notice.id
            }
        }
    }

    private(set) var sheet: Sheet?
    private(set) var selectedHostID: String?
    /// The primary's latest snapshot (transcript merged). Nil while the call is still 1:1.
    private(set) var snapshot: CompanionGroupCallSnapshot?
    private(set) var callID: String?
    private(set) var primaryHostID: String?
    /// No snapshot or keepalive from the primary within `CompanionGroupCall.snapshotStale`.
    private(set) var isDegraded = false
    /// The added leg this phone could not carry, by leg id, with fixed local text.
    private(set) var legProblems: [String: String] = [:]

    let voice: CompanionVoiceController
    private let transport: any CompanionGroupCallTransport
    private let makePeer: @MainActor () -> any CompanionVoicePeer
    private let clock: AnnexClock
    private let isEnabled: @MainActor () -> Bool

    private final class LegMedia {
        nonisolated deinit {}
        let legID: String
        let peer: any CompanionVoicePeer
        var connected = false
        init(legID: String, peer: any CompanionVoicePeer) { self.legID = legID; self.peer = peer }
    }
    /// The added legs' media. The primary leg's media is the 1:1 controller's.
    @ObservationIgnored private var legs: [String: LegMedia] = [:]
    /// A peer made for a confirmed add whose answer hasn't come back yet.
    @ObservationIgnored private var joiningPeer: (any CompanionVoicePeer)?
    @ObservationIgnored private var pendingConsent: CompanionGroupCallConsentRequest?
    @ObservationIgnored private var staleTask: Task<Void, Never>?
    @ObservationIgnored private var pulling = false
    /// After a stale primary or a reconnect, no added leg is played until a fresh snapshot is applied.
    @ObservationIgnored private var playbackHeld = false
    /// Each notice's anchor: the last transcript entry present when it was first seen (nil: before every entry).
    @ObservationIgnored private var noticeAnchors: [String: String?] = [:]
    /// Fences every await: bumped whenever the group is torn down, so a late answer can't revive anything.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var endAllSent = false
    /// The floor turn the drain detector watches: `legID#seq` when that leg became audible.
    @ObservationIgnored private var drainTurn: (legID: String, key: String)?
    @ObservationIgnored private var drainDetector: CompanionVoicePlaybackDrainDetector?

    init(voice: CompanionVoiceController, transport: any CompanionGroupCallTransport,
         makePeer: @escaping @MainActor () -> any CompanionVoicePeer, clock: AnnexClock = .live,
         isEnabled: @escaping @MainActor () -> Bool) {
        self.voice = voice; self.transport = transport; self.makePeer = makePeer; self.clock = clock
        self.isEnabled = isEnabled
        drainDetector = CompanionVoicePlaybackDrainDetector(
            clock: clock, quietWindow: Self.groupDrainQuietWindow,
            readLevel: { [weak self] in await self?.floorHolderLevel() ?? 0 },
            isPaused: { [weak self] in self?.voice.isInterrupted ?? true },
            onDrain: { [weak self] key in self?.floorTurnDrained(key) })
        voice.onGroupMicrophoneChanged = { [weak self] in self?.applyRoutes() }
        voice.onGroupReleased = { [weak self] in self?.callReleased() }
        voice.onGroupReconnected = { [weak self] in self?.reconnected() }
        transport.onSnapshot = { [weak self] host, session, snapshot in self?.receive(snapshot, primaryHostID: host, sessionID: session) }
    }

    // MARK: State for the call screen

    var isGroup: Bool { callID != nil }

    /// The participants as drawn: the primary's view, with an added leg this phone couldn't carry shown ended.
    var participants: [CompanionGroupParticipant] {
        (snapshot?.participants ?? []).map { participant in
            var participant = participant
            if legProblems[participant.id] != nil, participant.status.isPresent { participant.status = .ended }
            return participant
        }
    }

    var primaryLegID: String? { snapshot?.participants.first(where: \.isPrimary)?.id }

    private var presentCount: Int {
        isGroup ? participants.filter(\.status.isPresent).count : 1
    }

    /// Whether the call screen shows Add at all: group calls and voice on here, a call holding the mic, and a
    /// primary that answered a group capability this phone works with. Never with the toggle off.
    var showsAdd: Bool {
        guard isEnabled(), voice.phase.holdsMicrophone, let host = primaryHostID ?? voice.hostID else { return false }
        return transport.capability(hostID: host)?.allowsAdd == true
    }

    /// Add can be used now: live, room for one more, nothing else in progress.
    var canAdd: Bool {
        showsAdd && voice.phase == .live && voice.sessionID != nil && sheet == nil
            && presentCount < CompanionGroupCall.maximumParticipants && snapshot?.state != .ended
    }

    /// The one transcript, with joined/left notices inline where they were first seen.
    var transcriptRows: [TranscriptRow] {
        guard let snapshot else { return [] }
        let notices = snapshot.notices
        var rows: [TranscriptRow] = notices.filter { (noticeAnchors[$0.id] ?? nil) == nil }.map { .notice($0) }
        for entry in snapshot.transcript {
            rows.append(.entry(entry))
            rows += notices.filter { noticeAnchors[$0.id] == .some(entry.id) }.map { .notice($0) }
        }
        // A notice anchored to an entry trimmed away goes after the newest words.
        let placed = Set(rows.map(\.id))
        rows += notices.filter { !placed.contains("n-" + $0.id) }.map { .notice($0) }
        return rows
    }

    func route(for legID: String) -> CompanionGroupLegRoute {
        guard let snapshot else { return .closed }
        return CompanionGroupLegRoute.routes(snapshot, personMuted: voice.isMuted)[legID] ?? .closed
    }

    // MARK: Add (consent first)

    /// The call screen's Add: lists who could join, and who can't. Nothing is connected.
    func beginAdd() async {
        guard canAdd, let host = primaryHostID ?? voice.hostID, let session = voice.sessionID else { return }
        selectedHostID = nil
        sheet = .loading
        let current = generation
        do {
            let hosts = try await transport.hosts(primaryHostID: host, sessionID: session)
            guard current == generation, sheet == .loading else { return }
            // The phone carries only legs it can open: a candidate the host marks not phone-joinable shows as unavailable.
            let joinable = hosts.eligible.filter(\.phoneJoinable)
            let notJoinable = hosts.eligible.filter { !$0.phoneJoinable }
                .map { CompanionGroupCallUnavailable(hostID: $0.hostID, label: $0.label, reason: .providerNeedsDataChannel) }
            sheet = .choose(.init(eligible: joinable, unavailable: notJoinable + hosts.unavailable))
        } catch {
            guard current == generation, sheet == .loading else { return }
            sheet = .failed(Self.message(error))
        }
    }

    /// Picks the one Dispatcher to add. Only an eligible, phone-joinable host can be picked.
    func select(_ hostID: String) {
        guard case .choose(let hosts) = sheet, hosts.eligible.contains(where: { $0.hostID == hostID && $0.phoneJoinable }) else { return }
        selectedHostID = hostID
    }

    /// Asks the primary to list every destination and the cap for the person to confirm. Nothing is connected.
    func review() async {
        guard case .choose = sheet, let hostID = selectedHostID,
              let host = primaryHostID ?? voice.hostID, let session = voice.sessionID else { return }
        sheet = .loading
        let current = generation
        do {
            let consent = try await transport.prepareAdd(primaryHostID: host, sessionID: session, hostID: hostID)
            guard current == generation, sheet == .loading else { return }
            guard consent.participants.count <= CompanionGroupCall.maximumParticipants else {
                sheet = .failed(CompanionGroupCallError.tooMany.message); return
            }
            guard consent.participants.contains(where: { $0.hostID == hostID }),
                  consent.participants.filter({ $0.hostID != host }).allSatisfy(\.phoneJoinable) else {
                sheet = .failed(CompanionGroupCallError.providerNeedsDataChannel.message); return
            }
            pendingConsent = consent
            sheet = .confirming(consent)
        } catch {
            guard current == generation, sheet == .loading else { return }
            sheet = .failed(Self.message(error))
        }
    }

    /// The person confirmed exactly this consent: make the new leg's offer, and upgrade the call in place.
    func addParticipant(consent: CompanionGroupCallConsentRequest) async {
        // Consent first: only the exact listing the person saw, and only once.
        guard case .confirming(let shown) = sheet, shown == consent, pendingConsent == consent else { return }
        pendingConsent = nil
        guard isEnabled(), voice.phase == .live, let host = primaryHostID ?? voice.hostID, voice.sessionID != nil else {
            sheet = .failed(CompanionGroupCallError.notActive.message); return
        }
        sheet = .joining
        let current = generation
        let peer = makePeer()
        // Closed until the primary's snapshot routes it: no mic, no playback.
        peer.setMicrophoneEnabled(false)
        peer.setRemoteAudioEnabled(false)
        joiningPeer = peer
        let started: CompanionGroupCallStarted
        do {
            let offer = try await peer.makeOffer(iceRestart: false)
            guard current == generation, joiningPeer === peer else { peer.close(); return }
            started = try await transport.add(primaryHostID: host, consentID: consent.id, offerSDP: offer)
        } catch {
            // All-or-nothing: the 1:1 call continues exactly as it was; the consent is used up.
            guard current == generation, joiningPeer === peer else { return }
            joiningPeer = nil
            peer.close()
            sheet = .failed(Self.message(error))
            return
        }
        guard current == generation, joiningPeer === peer else {
            // Torn down while the primary answered: the call is over; nothing of the add remains.
            return
        }
        joiningPeer = nil
        guard voice.phase.holdsMicrophone,
              let newLeg = started.legs.first(where: { !$0.adopted }), let answer = newLeg.answerSDP, !newLeg.failed,
              consent.participants.contains(where: { $0.hostID == newLeg.hostID }), started.legs.count <= CompanionGroupCall.maximumParticipants else {
            peer.close()
            if started.legs.contains(where: \.adopted), voice.phase.holdsMicrophone {
                // The primary upgraded but the new leg can't run here: the group stays, with that leg ended.
                upgrade(callID: started.callID, host: host)
                if let newLeg = started.legs.first(where: { !$0.adopted }) {
                    legProblems[newLeg.id] = CompanionGroupCallError.failed.message
                    send(.endLeg(legID: newLeg.id))
                }
                sheet = nil
                Task { await pull() }
            } else {
                sheet = .failed(CompanionGroupCallError.failed.message)
            }
            return
        }
        upgrade(callID: started.callID, host: host)
        let media = LegMedia(legID: newLeg.id, peer: peer)
        legs[newLeg.id] = media
        legProblems[newLeg.id] = nil
        peer.onStateChange = { [weak self, weak media] state in
            guard let self, let media, self.legs[media.legID] === media else { return }
            self.legPeerChanged(media, state)
        }
        sheet = nil
        selectedHostID = nil
        // The first snapshot after `add`: pull it, so routing never waits for the next push.
        Task { await pull() }
        do {
            try await peer.accept(answerSDP: answer)
        } catch {
            guard current == generation, legs[newLeg.id] === media else { return }
            legLost(newLeg.id, message: Self.message(error))
        }
    }

    /// Cancel on the sheet. A listed consent can't be used after this (the primary's expires unused).
    func cancelSheet() {
        pendingConsent = nil
        sheet = nil
        selectedHostID = nil
    }

    private func upgrade(callID: String, host: String) {
        guard self.callID == nil else { return }
        // In place: same call id, same CallKit call; this host is the primary.
        self.callID = callID
        primaryHostID = host
        armStale()
    }

    private func legPeerChanged(_ media: LegMedia, _ state: CompanionVoicePeerState) {
        switch state {
        case .connected:
            media.connected = true
            applyRoutes()
        case .disconnected, .failed:
            legLost(media.legID, message: nil)
        case .connecting, .closed: break
        }
    }

    /// The added leg's media failed here: its audio stops now, and the primary pauses it (then it leaves).
    private func legLost(_ legID: String, message: String?) {
        releaseLeg(legID)
        if let message { legProblems[legID] = message }
        send(.mediaLost(legID: legID))
    }

    // MARK: Floor controls (sent only when valid)

    /// Talk to this participant: it gets the microphone and speaks next.
    func address(_ legID: String) {
        guard isGroup, let participant = participants.first(where: { $0.id == legID }),
              participant.status.isReachable, snapshot?.addressedID != legID else { return }
        send(.address(legID: legID))
    }

    func setMuted(_ legID: String, muted: Bool) {
        guard isGroup, let participant = participants.first(where: { $0.id == legID }) else { return }
        if muted, participant.status.isReachable { send(.mute(legID: legID)) }
        if !muted, participant.status == .muted { send(.unmute(legID: legID)) }
    }

    /// The person barged in: the primary cancels the audible reply and frees the floor (no auto-advance).
    func interrupt() {
        guard isGroup, snapshot?.audibleID != nil else { return }
        drainDetector?.cancel(); drainTurn = nil
        send(.interrupt)
    }

    /// Whether ending this participant ends the whole call: the primary's own leg, or the last one present.
    func endingEndsCall(_ legID: String) -> Bool {
        legID == primaryLegID || participants.first(where: { $0.id == legID })?.isPrimary == true || presentCount <= 1
    }

    /// End one participant. Ending the primary (or the last one) ends the whole call; the call screen confirms first.
    func endLeg(_ legID: String) {
        guard isGroup, let participant = participants.first(where: { $0.id == legID }), participant.status.isPresent else { return }
        if endingEndsCall(legID) { endAll(); return }
        releaseLeg(legID)
        send(.endLeg(legID: legID))
    }

    /// End all: every leg's capture, playback and session stop, and the one call (and CallKit call) ends.
    func endAll() {
        if isGroup, !endAllSent { endAllSent = true; send(.endAll) }
        voice.end()
        // `voice.end()` releases the call, which tears the group down; a call already gone tears it down here.
        callReleased()
    }

    private func send(_ control: CompanionGroupCallControl) {
        guard let host = primaryHostID, let callID else { return }
        let transport = transport
        Task { try? await transport.control(primaryHostID: host, callID: callID, control) }
    }

    // MARK: Snapshots

    /// A `voice.group.snapshot` push. Counts only for this call, after `add` returned ok.
    func receive(_ incoming: CompanionGroupCallSnapshot, primaryHostID host: String, sessionID: String) {
        guard host == primaryHostID, let callID, incoming.callID == callID, sessionID == callID else { return }
        // A remote leg's replies are gated only here, at playback: whatever this push says, a leg it doesn't name
        // as audible goes silent on this same turn, before anything else (even if the push is placed later by a pull).
        if incoming.seq >= (snapshot?.seq ?? 0) { silenceAllBut(incoming.state == .active ? incoming.audibleID : nil) }
        guard let current = snapshot else {
            // No base to place a delta on: the full snapshot is authoritative.
            if incoming.transcriptDelta { Task { await pull() } } else { apply(incoming) }
            return
        }
        if incoming.seq < current.seq { return }
        if incoming.seq > current.seq + 1 { Task { await pull() }; return }
        // seq + 1 is a change; the same seq is a keepalive (empty delta, every other field complete).
        apply(incoming.merged(onto: current))
        // A participant without the required `hearsMic` makes the snapshot invalid: its mic stays off; pull.
        if incoming.participants.contains(where: { $0.hearsMic == nil }) { Task { await pull() } }
    }

    /// `GET group/{callId}/snapshot`: replaces state. After a gap, a reconnect, a stale primary, or the first add.
    func pull() async {
        guard let host = primaryHostID, let callID, !pulling else { return }
        pulling = true
        defer { pulling = false }
        let current = generation
        guard let full = try? await transport.snapshot(primaryHostID: host, callID: callID),
              current == generation, full.callID == callID else { return }
        // An invalid snapshot (a participant without `hearsMic`) is replaced by the pull whatever its seq.
        if let snapshot, full.seq < snapshot.seq, !snapshot.participants.contains(where: { $0.hearsMic == nil }) { return }
        var replacement = full
        replacement.transcriptDelta = false
        apply(replacement)
    }

    private func apply(_ next: CompanionGroupCallSnapshot) {
        // First, synchronously: only the floor-holder may be heard.
        silenceAllBut(next.state == .active ? next.audibleID : nil)
        playbackHeld = false
        let previous = snapshot
        var next = next
        if next.transcript.count > CompanionGroupCall.transcriptMaximum {
            next.transcript.removeFirst(next.transcript.count - CompanionGroupCall.transcriptMaximum)
        }
        let lastEntryID = previous?.transcript.last?.id
        for notice in next.notices where noticeAnchors[notice.id] == nil {
            noticeAnchors[notice.id] = .some(previous == nil ? next.transcript.last?.id : lastEntryID)
        }
        noticeAnchors = noticeAnchors.filter { id, _ in next.notices.contains { $0.id == id } }
        snapshot = next
        isDegraded = false
        armStale()
        for participant in next.participants where !participant.isPrimary && !participant.status.isPresent {
            releaseLeg(participant.id)
        }
        if next.state == .ended {
            endedByPrimary(next.endReason ?? .stopped)
            return
        }
        trackFloor(previous: previous, next: next)
        applyRoutes()
    }

    private func endedByPrimary(_ reason: CompanionGroupCallEndReason) {
        endAllSent = true
        let voiceReason: CompanionVoiceEndReason = switch reason {
        case .cap: .lifetimeCap
        case .turnedOff: .dispatcherStopped
        case .backend, .failed: .providerError
        case .idle: .quietPeriod
        case .stopped, .unknown: .hangup
        }
        if voice.phase.holdsMicrophone, let host = primaryHostID {
            voice.handle(.ended(voiceReason, sessionID: voice.sessionID), hostID: host)
        }
        callReleased()
    }

    private func applyRoutes() {
        guard let snapshot, snapshot.state == .active else { return }
        let routes = CompanionGroupLegRoute.routes(snapshot, personMuted: voice.isMuted)
        if let primaryLegID { voice.setGroupRoute(routes[primaryLegID] ?? .closed) }
        for media in legs.values {
            let route = routes[media.legID] ?? .closed
            media.peer.setMicrophoneEnabled(route.sendMicrophone && media.connected && voice.phase.holdsMicrophone)
            media.peer.setRemoteAudioEnabled(route.play && media.connected && !playbackHeld)
        }
    }

    /// Disables every leg's playback except `audible`'s. Only ever turns audio off; `applyRoutes` turns it on.
    private func silenceAllBut(_ audible: String?) {
        for media in legs.values where media.legID != audible { media.peer.setRemoteAudioEnabled(false) }
        if let primaryLegID, primaryLegID != audible, let route = voice.groupRoute, route.play {
            voice.setGroupRoute(.init(sendMicrophone: route.sendMicrophone, play: false))
        }
    }

    /// No fresh snapshot to trust: every added leg is silent until one is applied (default off).
    private func holdPlayback() {
        playbackHeld = true
        for media in legs.values { media.peer.setRemoteAudioEnabled(false) }
    }

    /// The primary leg reconnected: added legs stay silent until the first snapshot after it.
    private func reconnected() {
        guard isGroup else { return }
        holdPlayback()
        Task { await pull() }
    }

    // MARK: Drained (the floor-holder's playback finished on this phone)

    /// Arms the drain detector when a leg takes the floor; words from it restart the quiet window.
    private func trackFloor(previous: CompanionGroupCallSnapshot?, next: CompanionGroupCallSnapshot) {
        guard let audible = next.audibleID else {
            if drainTurn != nil { drainDetector?.cancel(); drainTurn = nil }
            return
        }
        if drainTurn?.legID != audible {
            let key = "\(audible)#\(next.seq)"
            drainTurn = (audible, key)
            drainDetector?.arm(sessionID: key)
        } else if let previous, let turn = drainTurn {
            let before = previous.transcript.filter { $0.participantID == audible }
            let after = next.transcript.filter { $0.participantID == audible }
            if before != after { drainDetector?.noteTranscriptDelta(sessionID: turn.key) }
        }
    }

    private func floorHolderLevel() async -> Double {
        guard let turn = drainTurn else { return 0 }
        if turn.legID == primaryLegID { return await voice.remoteAudioLevel() }
        guard let media = legs[turn.legID], media.connected else { return 0 }
        return await media.peer.remoteAudioLevel()
    }

    private func floorTurnDrained(_ key: String) {
        guard let turn = drainTurn, turn.key == key, snapshot?.audibleID == turn.legID else { return }
        drainTurn = nil
        send(.drained(legID: turn.legID))
    }

    // MARK: Timers

    /// With no snapshot or keepalive for `snapshotStale`, the group is degraded and a full pull is asked for.
    private func armStale() {
        staleTask?.cancel()
        let clock = clock, current = generation
        staleTask = Task { [weak self] in
            do { try await clock.sleep(CompanionGroupCall.snapshotStale) } catch { return }
            guard let self, current == self.generation, self.isGroup else { return }
            self.isDegraded = true
            self.holdPlayback()
            await self.pull()
        }
    }

    // MARK: Lifecycle

    /// Group calls or voice were turned off here: like the desktop, a group call in progress ends.
    func settingDisabled() {
        cancelSheet()
        guard isGroup else { return }
        endAll()
    }

    /// Explicit owner teardown.
    func shutdown() {
        cancelSheet()
        callReleased()
        voice.onGroupMicrophoneChanged = nil
        voice.onGroupReleased = nil
        voice.onGroupReconnected = nil
        transport.onSnapshot = nil
    }

    /// The 1:1 call that carries the group was released (any reason). Everything the group owns goes, once.
    private func callReleased() {
        guard isGroup || !legs.isEmpty || sheet != nil || pendingConsent != nil || joiningPeer != nil else { return }
        // A call the phone dropped (CallKit End, failure, unpair): the primary ends the group too.
        if isGroup, !endAllSent { endAllSent = true; send(.endAll) }
        generation += 1
        for legID in Array(legs.keys) { releaseLeg(legID) }
        joiningPeer?.close(); joiningPeer = nil
        staleTask?.cancel(); staleTask = nil
        drainDetector?.reset(); drainTurn = nil
        pendingConsent = nil
        sheet = nil
        selectedHostID = nil
        snapshot = nil
        callID = nil
        primaryHostID = nil
        isDegraded = false
        legProblems = [:]
        noticeAnchors = [:]
        endAllSent = false
    }

    /// Closes one added leg's media. A leg is released at most once.
    private func releaseLeg(_ legID: String) {
        guard let media = legs.removeValue(forKey: legID) else { return }
        if drainTurn?.legID == legID { drainDetector?.cancel(); drainTurn = nil }
        media.peer.onStateChange = nil
        media.peer.setMicrophoneEnabled(false)
        media.peer.close()
    }

    private static func message(_ error: Error) -> String {
        if let error = error as? CompanionGroupCallError { return error.message }
        if let failure = error as? CompanionVoiceFailure { return failure.message }
        return CompanionGroupCallError.failed.message
    }
}
