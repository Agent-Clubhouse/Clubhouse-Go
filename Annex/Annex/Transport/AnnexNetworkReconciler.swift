import Foundation

/// The rules that decide which computers a network view adds, updates or ends, as values only: no
/// suspension, storage or actor. `AnnexTransportRegistry` supplies what it holds and applies the result.
nonisolated struct AnnexNetworkReconciler: Sendable {
    /// The computer the view came from, and its state before the view.
    let source: String
    let own: AnnexNetworkState
    /// This phone's fingerprint as `source` knows it.
    let phone: String
    /// Every network computer held, including ones another operation is changing.
    let states: [String: AnnexNetworkState]
    /// The computers that contribute evidence and receive the merged result: approved, and held by no other operation.
    let approved: Set<String>
    /// The certificate pin of every paired computer, in the network or not.
    let pins: [String: AnnexCertificatePin]

    /// The view ends this phone's own pairing. Leaving takes nothing else from it (#3107), especially new hosts.
    func leavesNetwork(_ view: AnnexNetworkSnapshot) -> Bool {
        // One malformed tombstone cannot suppress another valid revocation.
        view.removals.contains {
            $0.isValid && $0.fingerprint.lowercased() == phone && $0.ends(pairingID: own.pairing.id, joinedAt: own.pairing.joinedAt)
        }
    }

    /// Resolves the view against everything held. Throws when it contradicts a paired computer's pin.
    func merge(_ view: AnnexNetworkSnapshot) throws -> Merge {
        let contributing = states.filter { approved.contains($0.key) }
        // This view is judged by the whole journal; only what is saved is bounded (`Plan.removals`).
        let journal = AnnexNetworkRemoval.journal(contributing.values.flatMap(\.removals) + view.removals.filter(\.isValid))
        let ended = AnnexRemovalIndex(journal)
        var observations = Self.observations(in: contributing)
        for (id, state) in contributing {
            if let pin = pins[id]?.sha256 { Self.observeSavedState(state, hostID: id, pin: pin, into: &observations) }
        }
        let previousObservations = observations
        // Ended unknown epochs cannot pin a future legitimate certificate.
        Self.prune(&observations, endedBy: ended)
        // Resolve each desktop's generation from the whole view before deleting
        // anything. A later pairing beats an old tombstone, even for the sender.
        var members: [String: AnnexNetworkMember] = [:]
        for member in view.members where member.kind == "desktop" {
            let id = member.fingerprint.lowercased()
            guard !ended.ends(id, pairingID: member.pairingId, joinedAt: member.joinedAt) else { continue }
            let state = states[id]
            if let existing = pins[id] {
                // Another member cannot upgrade one-to-one trust or replace a pin.
                guard state != nil else { continue }
                guard (try? AnnexCertificatePin(sha256: member.certFingerprint)) == existing else {
                    throw AnnexTransportError.identityMismatch
                }
            }
            guard AnnexNetworkObservation.validHostID(id), member.pairingId != "", member.hasValidRouteHints,
                  let pin = try? member.validatedCertificatePin(),
                  let candidate = AnnexNetworkObservation(certFingerprint: pin.sha256, pairing: AnnexNetworkPairing(id: member.pairingId ?? "", joinedAt: member.joinedAt)) else { continue }
            if let previous = observations[id], previous.certFingerprint != pin.sha256 { continue }
            // Refuse only new unknown trust when full. Known generations and
            // removals continue to advance, even in an oversized incoming view.
            if state == nil, observations[id] == nil, observations.count >= AnnexNetworkObservation.maximumCount { continue }
            let winning = AnnexNetworkObservation.winning(candidate, over: observations[id])
            observations[id] = winning
            members[id] = member.keepingPairing(id: winning.pairing.id.isEmpty ? nil : winning.pairing.id, joinedAt: winning.pairing.joinedAt)
        }
        // Use the winning self stamp: a legitimately rejoined pinned sender P2
        // makes its P1 removal stale, exactly as for every other known desktop.
        let sourceStamp = observations[source]?.pairing ?? previousObservations[source]?.pairing ?? own.stamp
        if let sourceStamp, ended.ends(source, sourceStamp) {
            // A removed source can update known desktops, but cannot establish
            // even addressless ordering trust for a previously unknown desktop.
            for id in members.keys.sorted() where states[id] == nil {
                observations[id] = previousObservations[id]
                members.removeValue(forKey: id)
            }
        }
        Self.prune(&observations, endedBy: ended)
        return Merge(pairing: own.pairing, approved: approved, pins: pins, listed: view.members.map { $0.fingerprint.lowercased() },
                     journal: journal, ended: ended, observations: observations, previousObservations: previousObservations, members: members)
    }

    /// A resolved view whose evidence is not bounded yet.
    struct Merge: Sendable {
        fileprivate let pairing: AnnexNetworkPairing
        fileprivate let approved: Set<String>
        fileprivate let pins: [String: AnnexCertificatePin]
        fileprivate let listed: [String]
        fileprivate let journal: [AnnexNetworkRemoval]
        fileprivate let ended: AnnexRemovalIndex
        fileprivate let observations: [String: AnnexNetworkObservation]
        fileprivate let previousObservations: [String: AnnexNetworkObservation]
        fileprivate let members: [String: AnnexNetworkMember]

        /// The union exceeds the bound: save every computer's own stamp (`stamping`) before `plan` reduces it.
        var needsStampsFirst: Bool { observations.count > AnnexNetworkObservation.maximumCount }
        func stamping(_ state: inout AnnexNetworkState, hostID: String) {
            AnnexNetworkReconciler.applyObservation(observations[hostID], pin: pins[hostID]?.sha256, to: &state)
        }
        /// `states` and `phones` (see `retainedRemovals`) are those held now, after any stamps were saved.
        func plan(states: [String: AnnexNetworkState], phones: [String: String]) -> Plan {
            let bounded = AnnexNetworkReconciler.bounded(observations, knownHosts: approved)
            return Plan(pairing: pairing, pins: pins, ended: ended,
                        removals: AnnexNetworkReconciler.retainedRemovals(journal, states: states, phones: phones, observations: previousObservations, listed: listed),
                        observations: bounded, members: members.filter { approved.contains($0.key) || bounded[$0.key] != nil })
        }
    }

    /// What to save, end and add. Hosts are applied one at a time, so each rule takes that host's current state.
    struct Plan: Sendable {
        struct Addition: Sendable {
            let host: TrustedAnnexHost, member: AnnexNetworkMember, state: AnnexNetworkState
        }
        fileprivate let pairing: AnnexNetworkPairing
        fileprivate let pins: [String: AnnexCertificatePin]
        fileprivate let ended: AnnexRemovalIndex
        /// The bounded journal and evidence every computer's record gets.
        let removals: [AnnexNetworkRemoval]
        let observations: [String: AnnexNetworkObservation]
        /// Members the view may add or update, with their winning pairing stamps.
        let members: [String: AnnexNetworkMember]

        /// The winning stamp and journal change together, before anything is deleted: an interrupted
        /// write must not restore the old generation with its tombstone.
        func updating(_ state: inout AnnexNetworkState, hostID: String) {
            if let member = members[hostID] {
                state.member = member
                if let pairingID = member.pairingId { state.serverPairing = AnnexNetworkPairing(id: pairingID, joinedAt: member.joinedAt) }
            }
            state.removals = removals
            state.observations = observations
            AnnexNetworkReconciler.applyObservation(observations[hostID], pin: pins[hostID]?.sha256, to: &state)
        }
        func removes(_ hostID: String, state: AnnexNetworkState) -> Bool {
            let stamp = members[hostID].map(\.stamp) ?? state.stamp
            return stamp.map { ended.ends(hostID, $0) } == true
        }
        /// Malformed records are ignored individually; never create an unpinned
        /// transport, even when an authenticated member supplied it.
        func addition(_ hostID: String) -> Addition? {
            guard let member = members[hostID], let host = try? member.trustedHost() else { return nil }
            let state = AnnexNetworkState(pairing: pairing, serverPairing: member.pairingId.map { AnnexNetworkPairing(id: $0, joinedAt: member.joinedAt) },
                                          member: member, learned: true, removals: removals, needsIntroduction: false, observations: observations)
            return Addition(host: host, member: member, state: state)
        }
    }
}

/// Saved records read back after a restart, which may have been written by an interrupted merge.
nonisolated extension AnnexNetworkReconciler {
    struct Restoration: Sendable {
        /// Decisions use the whole journal; only what is saved (`removals`) is bounded.
        private let ended: AnnexRemovalIndex
        private let removals: [AnnexNetworkRemoval]
        private let observations: [String: AnnexNetworkObservation]
        private let boundedObservations: [String: AnnexNetworkObservation]

        /// `phones`: see `retainedRemovals`.
        init(_ saved: [(hostID: String, pin: AnnexCertificatePin, state: AnnexNetworkState?)], phones: [String: String]) {
            let journal = AnnexNetworkRemoval.journal(saved.compactMap(\.state).flatMap(\.removals))
            let states = Dictionary(saved.compactMap { item in item.state.map { (item.hostID, $0) } }, uniquingKeysWith: { first, _ in first })
            var observations = AnnexNetworkReconciler.observations(in: states)
            for item in saved { AnnexNetworkReconciler.observeSavedState(item.state, hostID: item.hostID, pin: item.pin.sha256, into: &observations) }
            ended = AnnexRemovalIndex(journal)
            removals = AnnexNetworkReconciler.retainedRemovals(journal, states: states, phones: phones, observations: observations)
            AnnexNetworkReconciler.prune(&observations, endedBy: ended)
            self.observations = observations
            boundedObservations = AnnexNetworkReconciler.bounded(observations, knownHosts: Set(states.keys))
        }
        /// Divergent interrupted saves may have a larger union. First persist every known host's winner
        /// (`stamping`) while keeping each original map/journal intact. Only then may bounded replication
        /// (`updating`) drop any excess evidence; interruption cannot strand an old own stamp.
        var needsStampsFirst: Bool { observations.count > AnnexNetworkObservation.maximumCount }
        func stamping(_ state: AnnexNetworkState, hostID: String, pin: AnnexCertificatePin) -> AnnexNetworkState {
            var state = state
            AnnexNetworkReconciler.applyObservation(observations[hostID], pin: pin.sha256, to: &state)
            return state
        }
        func updating(_ state: AnnexNetworkState, hostID: String, pin: AnnexCertificatePin) -> AnnexNetworkState {
            var state = state
            state.removals = removals
            state.observations = boundedObservations
            AnnexNetworkReconciler.applyObservation(boundedObservations[hostID], pin: pin.sha256, to: &state)
            return state
        }
        /// Either side of the pairing ended: this phone's own, or the computer's.
        func ends(_ hostID: String, state: AnnexNetworkState, phone: String) -> Bool {
            if ended.ends(phone, pairingID: state.pairing.id, joinedAt: state.pairing.joinedAt) { return true }
            guard let joinedAt = state.member?.joinedAt ?? state.serverPairing?.joinedAt else { return false }
            return ended.ends(hostID, pairingID: state.member?.pairingId ?? state.serverPairing?.id, joinedAt: joinedAt)
        }
    }

    /// The first state of a computer being paired, carrying what the `approved` ones already know.
    static func joining(_ hostID: String, pin: AnnexCertificatePin, pairing: AnnexNetworkPairing, serverPairing: AnnexNetworkPairing?,
                        approved: [String: AnnexNetworkState], phones: [String: String], needsIntroduction: Bool) -> AnnexNetworkState {
        let known = observations(in: approved)
        let removals = retainedRemovals(AnnexNetworkRemoval.journal(approved.values.flatMap(\.removals)), states: approved, phones: phones, observations: known)
        // An explicit approved pairing can establish a new certificate pin.
        var evidence = known
        evidence.removeValue(forKey: hostID)
        if let serverPairing { evidence[hostID] = AnnexNetworkObservation(certFingerprint: pin.sha256, pairing: serverPairing) }
        return AnnexNetworkState(pairing: pairing, serverPairing: serverPairing, member: nil, learned: false, removals: removals, needsIntroduction: needsIntroduction,
                                 observations: bounded(evidence, knownHosts: Set(approved.keys).union([hostID])))
    }
    /// Whether there is room for evidence about `hostID`.
    static func canJoin(_ hostID: String, approved: [String: AnnexNetworkState]) -> Bool {
        let evidence = observations(in: approved)
        return evidence[hostID] != nil || evidence.count < AnnexNetworkObservation.maximumCount
    }
    /// The journal of a computer whose network this phone is leaving. The added marker ends this
    /// phone's own pairing, so the bound always keeps it.
    static func leavingRemovals(_ state: AnnexNetworkState, hostID: String, phone: String) -> [AnnexNetworkRemoval] {
        let marker = AnnexNetworkRemoval(fingerprint: phone, removedAt: state.pairing.joinedAt, pairingId: state.pairing.id, joinedAt: state.pairing.joinedAt)
        guard !state.removals.contains(marker) else { return state.removals }
        return retainedRemovals(state.removals + [marker], states: [hostID: state], phones: [hostID: phone], observations: state.observations ?? [:])
    }

    fileprivate static func observations(in states: [String: AnnexNetworkState]) -> [String: AnnexNetworkObservation] {
        var result: [String: AnnexNetworkObservation] = [:]
        for id in states.keys.sorted() {
            for (hostID, observation) in states[id]?.observations ?? [:] {
                result[hostID] = .winning(observation, over: result[hostID])
            }
        }
        return result
    }
    fileprivate static func observeSavedState(_ state: AnnexNetworkState?, hostID: String, pin: String,
                                              into observations: inout [String: AnnexNetworkObservation]) {
        guard let state, AnnexNetworkObservation.validHostID(hostID) else { return }
        // Supplemental evidence cannot override an already approved pin.
        if let previous = observations[hostID], previous.certFingerprint != pin { observations.removeValue(forKey: hostID) }
        guard let stamp = state.stamp, let observation = AnnexNetworkObservation(certFingerprint: pin, pairing: stamp) else { return }
        observations[hostID] = .winning(observation, over: observations[hostID])
    }
    fileprivate static func bounded(_ observations: [String: AnnexNetworkObservation], knownHosts: Set<String>) -> [String: AnnexNetworkObservation] {
        let keys = observations.keys.sorted { lhs, rhs in
            if knownHosts.contains(lhs) != knownHosts.contains(rhs) { return knownHosts.contains(lhs) }
            return lhs < rhs
        }
        return Dictionary(uniqueKeysWithValues: keys.prefix(AnnexNetworkObservation.maximumCount).compactMap { id in observations[id].map { (id, $0) } })
    }
    fileprivate static func applyObservation(_ observation: AnnexNetworkObservation?, pin: String?, to state: inout AnnexNetworkState) {
        guard let observation, observation.certFingerprint == pin else { return }
        state.serverPairing = observation.pairing
        if let member = state.member {
            state.member = member.keepingPairing(id: observation.pairing.id.isEmpty ? nil : observation.pairing.id, joinedAt: observation.pairing.joinedAt)
        }
    }
    fileprivate static func prune(_ observations: inout [String: AnnexNetworkObservation], endedBy ended: AnnexRemovalIndex) {
        observations = observations.filter { id, observation in !ended.ends(id, observation.pairing) }
    }
    /// What a saved record keeps of `journal` (see `AnnexNetworkRemoval.retained`). `phones` holds this phone's
    /// fingerprint per computer. `observations` are those from before `journal` ended any; `listed` are the
    /// desktops a view being applied names.
    private static func retainedRemovals(_ journal: [AnnexNetworkRemoval], states: [String: AnnexNetworkState], phones: [String: String],
                                         observations: [String: AnnexNetworkObservation], listed: [String] = []) -> [AnnexNetworkRemoval] {
        guard journal.count > AnnexNetworkRemoval.maximumSavedCount else { return journal }
        var held: [String: [AnnexNetworkPairing]] = [:]
        for (id, state) in states {
            held[id, default: []] += [state.member?.stamp, state.serverPairing, observations[id]?.pairing].compactMap { $0 }
            if let phone = phones[id] { held[phone.lowercased(), default: []].append(state.pairing) }
        }
        return AnnexNetworkRemoval.retained(journal, held: held, known: Set(held.keys).union(observations.keys).union(listed))
    }
}

private nonisolated extension AnnexNetworkMember {
    var stamp: AnnexNetworkPairing { AnnexNetworkPairing(id: pairingId ?? "", joinedAt: joinedAt) }
}
private nonisolated extension AnnexNetworkState {
    /// The computer's own pairing stamp: its member record's, else the one from pairing.
    var stamp: AnnexNetworkPairing? { member?.stamp ?? serverPairing }
}
