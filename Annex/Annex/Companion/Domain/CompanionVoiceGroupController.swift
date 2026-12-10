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
/// - Routing follows the primary's snapshot: the microphone to every leg the host says `hearsMic` (a muted
///   participant is listen-only and still hears it), playback only from the `audibleID` leg. Until its first
///   snapshot a new leg gets neither. A newer push the phone can't place yet only ever narrows routes, at once.
/// - Stale or reconnecting: added legs get neither mic nor playback until a fresh snapshot, retried with backoff.
/// - Teardown releases the added leg's media exactly once, whatever ends it.
@MainActor @Observable final class CompanionGroupCallController {
    // ARC-only teardown: values, weakly-captured hooks and cancellable tasks; `shutdown` releases media before the
    // owner drops this. See docs/isolated-deinit.md.
    nonisolated deinit {}

    /// After the floor-holder was heard, this long under the silence floor counts as its playback finished.
    static let groupDrainQuietWindow: Duration = .milliseconds(700)
    /// A stale pull that failed is retried after this, doubling up to `staleRetryMaximum`.
    static let staleRetryInitial: Duration = .seconds(1)
    static let staleRetryMaximum: Duration = .seconds(8)
    /// A control the primary hasn't answered in this long counts as failed: the queue moves on and the phone resyncs.
    static let controlTimeout: Duration = .seconds(10)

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
    private(set) var snapshot: CompanionGroupCallSnapshot? { didSet { syncCallerNames() } }
    private(set) var callID: String?
    private(set) var primaryHostID: String?
    /// No snapshot or keepalive from the primary within `CompanionGroupCall.snapshotStale`.
    private(set) var isDegraded = false
    /// The added leg this phone could not carry, by leg id, with fixed local text.
    private(set) var legProblems: [String: String] = [:] { didSet { syncCallerNames() } }

    let voice: CompanionVoiceController
    private let transport: any CompanionGroupCallTransport
    private let makePeer: @MainActor () -> any CompanionVoicePeer
    private let clock: AnnexClock
    private let isEnabled: @MainActor () -> Bool

    /// Resumes its waiter once: with the work's outcome, or false at the time limit, whichever comes first.
    @MainActor private final class FirstAnswer {
        // ARC-only: a continuation and a cancellable timer, both finished before release.
        nonisolated deinit {}
        var continuation: CheckedContinuation<Bool, Never>?
        var timer: Task<Void, Never>?
        func finish(_ value: Bool) {
            timer?.cancel(); timer = nil
            continuation?.resume(returning: value); continuation = nil
        }
    }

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
    /// After a stale primary or a reconnect, no added leg is sent the mic or played until a fresh snapshot is applied.
    @ObservationIgnored private var routesHeld = false
    /// A newer push the phone couldn't place yet (seq gap, no base): until a snapshot at least this new is applied,
    /// every route is also bounded by this one's, so it can close the mic or playback but never open them.
    @ObservationIgnored private var pendingBound: CompanionGroupCallSnapshot?
    /// Controls go to the primary one at a time, in the order they were made.
    @ObservationIgnored private var controlChain: Task<Void, Never>?
    /// An `add` is waiting for its answer; Cancel or the toggle mark it abandoned (the answer still decides).
    @ObservationIgnored private var addInFlight = false
    @ObservationIgnored private var addAbandoned = false
    /// The current floor turn: `legID#seq` from when that leg became audible.
    @ObservationIgnored private var floorTurn: (legID: String, key: String)?
    /// The floor turn the person interrupted, with that leg's transcript entries at the time: no drained is ever
    /// sent for it. New words from that leg start a new turn even if the floor was never seen free in between.
    @ObservationIgnored private var interruptedTurn: (key: String, entryIDs: Set<String>)?
    /// New legs of an abandoned add: drawn ended (no problem text) until a snapshot no longer has them present.
    @ObservationIgnored private var abandonedLegIDs: Set<String> = [] { didSet { syncCallerNames() } }
    /// A stable line number per transcript entry id, for the 1:1 layout's lines.
    @ObservationIgnored private var lineNumbers: [String: Int] = [:]
    /// The floor turn drained was already sent for.
    @ObservationIgnored private var drainedTurnKey: String?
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

    /// Whether the call screen draws the group layout. A group with only the primary present draws as the normal
    /// 1:1 call (display only; on the wire it stays a group, and Add works again).
    var showsGroupLayout: Bool {
        isGroup && participants.contains { !$0.isPrimary && $0.status.isPresent }
    }

    /// The participants as drawn: the primary's view, with an added leg this phone couldn't carry shown ended.
    var participants: [CompanionGroupParticipant] {
        (snapshot?.participants ?? []).map { participant in
            var participant = participant
            if legProblems[participant.id] != nil || abandonedLegIDs.contains(participant.id), participant.status.isPresent {
                participant.status = .ended
            }
            return participant
        }
    }

    /// The others the system call UI names with the primary: the added participants the layout draws as present.
    var presentOtherNames: [String] {
        isGroup ? participants.filter { !$0.isPrimary && $0.status.isPresent }.map(\.label) : []
    }

    /// The system call UI (lock screen, Dynamic Island) names whoever the layout shows present.
    private func syncCallerNames() { voice.setGroupOtherNames(presentOtherNames) }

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

    /// Why Add is dimmed, as fixed text; nil when it can be used.
    var addUnavailableReason: String? {
        guard !canAdd else { return nil }
        if presentCount >= CompanionGroupCall.maximumParticipants {
            return "The call already has \(CompanionGroupCall.maximumParticipants) Dispatchers."
        }
        if sheet != nil { return "Adding is already in progress." }
        if snapshot?.state == .ended { return "The call is ending." }
        return "Available once the call is connected."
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
            // Every destination's disclosure must be shown before anything can be confirmed.
            guard consent.participants.allSatisfy(\.isDisclosed) else {
                sheet = .failed(CompanionGroupCallError.failed.message); return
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
        guard case .confirming(let shown) = sheet, shown == consent, pendingConsent == consent,
              consent.participants.allSatisfy(\.isDisclosed) else { return }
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
        addInFlight = true
        addAbandoned = false
        defer { if current == generation { addInFlight = false } }
        let started: CompanionGroupCallStarted
        do {
            let offer = try await peer.makeOffer(iceRestart: false)
            // Abandoned before anything was sent: nothing to wait for; the 1:1 call is untouched.
            guard current == generation, !addAbandoned else { return }
            started = try await transport.add(primaryHostID: host, consentID: consent.id, offerSDP: offer)
        } catch {
            // All-or-nothing: the 1:1 call continues exactly as it was; the consent is used up.
            guard current == generation else { return }
            if joiningPeer === peer { joiningPeer = nil; peer.close() }
            if !addAbandoned { sheet = .failed(Self.message(error)) }
            return
        }
        let adopted = started.legs.contains(where: \.adopted)
        let newLeg = started.legs.first(where: { !$0.adopted })
        guard current == generation else {
            // The call was released while the primary answered: make sure the primary ends what it just made.
            if adopted { sendNow(.endAll, host: host, callID: started.callID) }
            return
        }
        let ours = joiningPeer === peer
        joiningPeer = nil
        // The first add upgrades (its answer names the adopted 1:1 leg); adding to a group that already exists
        // answers only the new leg, for this call id.
        guard adopted || (isGroup && started.callID == callID) else {
            // Not upgraded: the 1:1 call continues exactly as it was. Any leg the answer names is ended (best effort).
            if ours { peer.close() }
            for leg in started.legs where !leg.adopted { sendNow(.endLeg(legID: leg.id), host: host, callID: started.callID) }
            if !addAbandoned { sheet = .failed(CompanionGroupCallError.failed.message) }
            return
        }
        // `add` is atomic and it succeeded: from here the call IS a group (same call id, this host the primary),
        // even if the person cancelled or turned group calls off meanwhile. Its snapshots keep the call's state.
        upgrade(callID: started.callID, host: host)
        guard voice.phase.holdsMicrophone else {
            // The call is ending anyway: end the whole group.
            if ours { peer.close() }
            endAll()
            return
        }
        let wanted = ours && !addAbandoned && isEnabled()
        guard wanted, let newLeg, let answer = newLeg.answerSDP, !newLeg.failed,
              consent.participants.contains(where: { $0.hostID == newLeg.hostID }), started.legs.count <= CompanionGroupCall.maximumParticipants else {
            // Abandoned, or the new leg can't run here: the group goes on with only the primary (drawn as 1:1).
            if ours { peer.close() }
            if let newLeg {
                // Shown ended at once, so the layout never flashes it while end_leg is on its way.
                if wanted { legProblems[newLeg.id] = CompanionGroupCallError.failed.message } else { abandonedLegIDs.insert(newLeg.id) }
                send(.endLeg(legID: newLeg.id))
            }
            sheet = wanted ? .failed(CompanionGroupCallError.failed.message) : nil
            Task { await pull() }
            return
        }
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

    /// Cancel on the sheet. A listed consent can't be used after this (the primary's expires unused). While
    /// Adding…, the new leg's peer closes now and the add is abandoned: `add` is atomic, so its answer still
    /// decides. Failed: the call stays 1:1. Ok: the call becomes a group and the new leg is ended.
    func cancelSheet() {
        pendingConsent = nil
        sheet = nil
        selectedHostID = nil
        if addInFlight { addAbandoned = true }
        if let peer = joiningPeer { joiningPeer = nil; peer.close() }
    }

    private func upgrade(callID: String, host: String) {
        guard self.callID == nil else { return }
        // In place: same call id, same CallKit call; this host is the primary.
        self.callID = callID
        primaryHostID = host
        // From the ok on, only the group transcript counts: hold what's shown until its first snapshot.
        voice.setGroupTranscript(voice.lines)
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
        if let turn = floorTurn {
            let spoken = snapshot?.transcript.filter { $0.participantID == turn.legID }.map(\.id) ?? []
            interruptedTurn = (turn.key, Set(spoken))
        }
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
        if isGroup, !endAllSent, let host = primaryHostID, let callID { endAllSent = true; sendNow(.endAll, host: host, callID: callID) }
        voice.end()
        // `voice.end()` releases the call, which tears the group down; a call already gone tears it down here.
        callReleased()
    }

    private func send(_ control: CompanionGroupCallControl) {
        guard let host = primaryHostID, let callID else { return }
        send(control, host: host, callID: callID)
    }

    /// One ordered queue: each control waits for the one before it, at most `controlTimeout` each. A refused,
    /// failed or unanswered control resyncs from a full snapshot (outside the queue), so the call screen never
    /// shows a state the primary didn't take and a stuck answer never blocks the rest. Teardown starts a fresh queue.
    private func send(_ control: CompanionGroupCallControl, host: String, callID: String) {
        let transport = transport, clock = clock, previous = controlChain, current = generation
        controlChain = Task { [weak self] in
            await previous?.value
            let answered = await Self.answered(within: Self.controlTimeout, clock: clock) {
                try await transport.control(primaryHostID: host, callID: callID, control)
            }
            guard !answered, let self, current == self.generation, self.callID == callID else { return }
            Task { await self.pull() }
        }
    }

    /// Outside the queue, never waiting on it: teardown's `end_all`. Best effort.
    private func sendNow(_ control: CompanionGroupCallControl, host: String, callID: String) {
        let transport = transport
        Task { try? await transport.control(primaryHostID: host, callID: callID, control) }
    }

    /// Whether `work` finished without error before `limit`. Returns at the limit even if `work` never answers.
    private static func answered(within limit: Duration, clock: AnnexClock,
                                 _ work: @escaping @MainActor () async throws -> Void) async -> Bool {
        let once = FirstAnswer()
        return await withCheckedContinuation { continuation in
            once.continuation = continuation
            once.timer = Task { @MainActor in
                do { try await clock.sleep(limit) } catch { return }
                once.finish(false)
            }
            Task { @MainActor in
                do { try await work(); once.finish(true) } catch { once.finish(false) }
            }
        }
    }

    // MARK: Snapshots

    /// A `voice.group.snapshot` push. Counts only for this call, after `add` returned ok.
    func receive(_ incoming: CompanionGroupCallSnapshot, primaryHostID host: String, sessionID: String) {
        guard host == primaryHostID, let callID, incoming.callID == callID, sessionID == callID else { return }
        // A remote leg's replies are gated only here, at playback: whatever this push says, a leg it doesn't name
        // as audible goes silent on this same turn, before anything else (even if the push is placed later by a pull).
        if incoming.seq >= (snapshot?.seq ?? 0) { silenceAllBut(incoming.state == .active ? incoming.audibleID : nil) }
        guard let current = snapshot else {
            // The call's end is final even with no base to place it on: its reason counts, nothing is pulled.
            if incoming.state == .ended { endedByPrimary(incoming.endReason ?? .stopped); return }
            // No base to place a delta on: the full snapshot is authoritative.
            if incoming.transcriptDelta { bound(by: incoming); Task { await pull() } } else { apply(incoming) }
            return
        }
        if incoming.seq < current.seq { return }
        if incoming.seq > current.seq + 1 {
            // The call's end is final across a gap too: its reason, one release, and no end_all from the phone (the
            // primary already ended it). A resync could only find the call gone and lose why.
            if incoming.state == .ended { endedByPrimary(incoming.endReason ?? .stopped); return }
            // Can't be placed: it still narrows the mic and playback now (and ends the added legs if it says ended).
            bound(by: incoming)
            Task { await pull() }
            return
        }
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

    /// A newer push not applied yet: every route is also bounded by it until a snapshot this new is applied.
    private func bound(by incoming: CompanionGroupCallSnapshot) {
        if let pendingBound, pendingBound.seq > incoming.seq { return }
        pendingBound = incoming
        if incoming.state != .active {
            for legID in Array(legs.keys) { releaseLeg(legID) }
            if voice.groupRoute != nil { voice.setGroupRoute(.closed) }
            return
        }
        applyRoutes()
    }

    private func apply(_ next: CompanionGroupCallSnapshot) {
        // First, synchronously: only the floor-holder may be heard.
        silenceAllBut(next.state == .active ? next.audibleID : nil)
        routesHeld = false
        if let pendingBound, next.seq >= pendingBound.seq { self.pendingBound = nil }
        let previous = snapshot
        var next = next
        next.transcript = CompanionGroupCallSnapshot.deduplicated(next.transcript)
        if next.transcript.count > CompanionGroupCall.transcriptMaximum {
            next.transcript.removeFirst(next.transcript.count - CompanionGroupCall.transcriptMaximum)
        }
        let lastEntryID = previous?.transcript.last?.id
        for notice in next.notices where noticeAnchors[notice.id] == nil {
            noticeAnchors[notice.id] = .some(previous == nil ? next.transcript.last?.id : lastEntryID)
        }
        noticeAnchors = noticeAnchors.filter { id, _ in next.notices.contains { $0.id == id } }
        snapshot = next
        abandonedLegIDs = abandonedLegIDs.filter { id in next.participants.contains { $0.id == id && $0.status.isPresent } }
        publishTranscript(next.transcript)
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

    /// The group transcript is the call's only transcript: the 1:1 layout (only the primary present) draws it too.
    private func publishTranscript(_ entries: [CompanionGroupTranscriptEntry]) {
        let primary = primaryLegID
        let lines = entries.map { entry -> CompanionVoiceLine in
            let number = lineNumbers[entry.id] ?? (lineNumbers.count + 1)
            lineNumbers[entry.id] = number
            // Words from anyone but the person and the primary keep their speaker's name.
            let other = entry.participantID != nil && entry.participantID != primary
            return CompanionVoiceLine(id: number, speaker: entry.participantID == nil ? .person : .voice,
                                      itemID: entry.id, text: entry.text, isFinal: entry.isFinal,
                                      speakerName: other ? entry.speaker : nil)
        }
        voice.setGroupTranscript(lines)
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
        var routes = CompanionGroupLegRoute.routes(snapshot, personMuted: voice.isMuted)
        if let pendingBound {
            // Only ever narrower: a leg the newer push doesn't open stays closed.
            let bounds = CompanionGroupLegRoute.routes(pendingBound, personMuted: voice.isMuted)
            for (id, route) in routes {
                let bound = bounds[id] ?? .closed
                routes[id] = .init(sendMicrophone: route.sendMicrophone && bound.sendMicrophone, play: route.play && bound.play)
            }
        }
        if let primaryLegID { voice.setGroupRoute(routes[primaryLegID] ?? .closed) }
        for media in legs.values {
            let route = routes[media.legID] ?? .closed
            media.peer.setMicrophoneEnabled(route.sendMicrophone && media.connected && voice.phase.holdsMicrophone && !routesHeld)
            media.peer.setRemoteAudioEnabled(route.play && media.connected && !routesHeld)
        }
    }

    /// Disables every leg's playback except `audible`'s. Only ever turns audio off; `applyRoutes` turns it on.
    private func silenceAllBut(_ audible: String?) {
        for media in legs.values where media.legID != audible { media.peer.setRemoteAudioEnabled(false) }
        if let primaryLegID, primaryLegID != audible, let route = voice.groupRoute, route.play {
            voice.setGroupRoute(.init(sendMicrophone: route.sendMicrophone, play: false))
        }
    }

    /// No fresh snapshot to trust: every added leg gets neither mic nor playback until one is applied (default off).
    private func holdRoutes() {
        routesHeld = true
        for media in legs.values {
            media.peer.setMicrophoneEnabled(false)
            media.peer.setRemoteAudioEnabled(false)
        }
    }

    /// The primary leg reconnected: added legs stay silent until the first snapshot after it.
    private func reconnected() {
        guard isGroup else { return }
        holdRoutes()
        Task { await pull() }
    }

    // MARK: Drained (the floor-holder's playback finished on this phone)

    /// Arms the drain detector when a leg takes the floor; words from it restart the quiet window.
    private func trackFloor(previous: CompanionGroupCallSnapshot?, next: CompanionGroupCallSnapshot) {
        // A turn starts when a leg becomes audible; it lasts while that leg stays audible.
        if next.audibleID != floorTurn?.legID { floorTurn = next.audibleID.map { ($0, "\($0)#\(next.seq)") } }
        // Only the interrupted turn never drains; a later turn of the same leg does.
        if let interrupted = interruptedTurn {
            if let turn = floorTurn, turn.key == interrupted.key {
                let newWords = next.transcript.contains { $0.participantID == turn.legID && !interrupted.entryIDs.contains($0.id) }
                guard newWords else { return }
                floorTurn = (turn.legID, "\(turn.legID)#\(next.seq)")
            }
            interruptedTurn = nil
        }
        guard let turn = floorTurn else {
            if drainTurn != nil { drainDetector?.cancel(); drainTurn = nil }
            return
        }
        if drainedTurnKey == turn.key { return }
        if drainTurn?.key != turn.key {
            drainTurn = turn
            drainDetector?.arm(sessionID: turn.key)
        } else if let previous {
            let before = previous.transcript.filter { $0.participantID == turn.legID }
            let after = next.transcript.filter { $0.participantID == turn.legID }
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
        guard let turn = drainTurn, turn.key == key, snapshot?.audibleID == turn.legID,
              interruptedTurn?.key != key, drainedTurnKey != key else { return }
        drainTurn = nil
        drainedTurnKey = key
        send(.drained(legID: turn.legID))
    }

    // MARK: Timers

    /// With no snapshot or keepalive for `snapshotStale`, the group is degraded (added legs held) and a full pull is
    /// asked for, retried with bounded backoff until one is applied (which re-arms this and cancels the retries).
    private func armStale() {
        staleTask?.cancel()
        let clock = clock, current = generation
        staleTask = Task { [weak self] in
            do { try await clock.sleep(CompanionGroupCall.snapshotStale) } catch { return }
            var backoff = Self.staleRetryInitial
            while true {
                // Held strongly only for one attempt, never through the backoff sleep.
                guard await self?.staleAttempt(current) == true, !Task.isCancelled else { return }
                do { try await clock.sleep(backoff) } catch { return }
                backoff = min(backoff * 2, Self.staleRetryMaximum)
            }
        }
    }

    /// One degraded attempt: hold the added legs and pull. False once the group it was for is gone.
    private func staleAttempt(_ current: Int) async -> Bool {
        guard current == generation, isGroup else { return false }
        isDegraded = true
        holdRoutes()
        await pull()
        return true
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
        controlChain?.cancel(); controlChain = nil
        voice.onGroupMicrophoneChanged = nil
        voice.onGroupReleased = nil
        voice.onGroupReconnected = nil
        transport.onSnapshot = nil
    }

    /// The 1:1 call that carries the group was released (any reason). Everything the group owns goes, once.
    private func callReleased() {
        guard isGroup || !legs.isEmpty || sheet != nil || pendingConsent != nil || joiningPeer != nil || addInFlight else { return }
        // A call the phone dropped (CallKit End, failure, unpair): the primary ends the group too, never waiting on
        // a stuck control. The old queue is dropped; the next call starts a fresh one.
        if isGroup, !endAllSent, let host = primaryHostID, let callID { endAllSent = true; sendNow(.endAll, host: host, callID: callID) }
        controlChain?.cancel(); controlChain = nil
        generation += 1
        addInFlight = false
        addAbandoned = false
        for legID in Array(legs.keys) { releaseLeg(legID) }
        joiningPeer?.close(); joiningPeer = nil
        staleTask?.cancel(); staleTask = nil
        drainDetector?.reset(); drainTurn = nil
        floorTurn = nil
        interruptedTurn = nil
        drainedTurnKey = nil
        pendingBound = nil
        routesHeld = false
        pendingConsent = nil
        sheet = nil
        selectedHostID = nil
        snapshot = nil
        callID = nil
        primaryHostID = nil
        isDegraded = false
        legProblems = [:]
        noticeAnchors = [:]
        lineNumbers = [:]
        abandonedLegIDs = []
        voice.setGroupTranscript(nil)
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
