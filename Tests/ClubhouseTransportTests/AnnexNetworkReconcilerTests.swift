import Foundation
import Testing
@testable import ClubhouseTransport

// The network merge rules (#1353) on values alone: no registry, store or HTTP.

private let early = "2026-11-08T10:00:00.000Z"
private let later = "2026-11-09T10:00:00.000Z"
private let latest = "2026-11-10T10:00:00.000Z"
private let phoneID = "phone-fingerprint"
private let phonePairing = AnnexNetworkPairing(id: "phone-pair", joinedAt: early)

private func member(_ identity: AnnexClientIdentity, pairingID: String? = "pair-1", joinedAt: String = early, hosts: [String] = ["127.0.0.1"]) throws -> AnnexNetworkMember {
    AnnexNetworkMember(fingerprint: try identity.fingerprint, publicKey: identity.pairingIdentity.publicKeyBase64, name: "Desktop", icon: nil, color: nil,
                       kind: "desktop", hosts: hosts, port: 7432, certFingerprint: identity.certificateFingerprint,
                       certPem: "-----BEGIN CERTIFICATE-----\n" + identity.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
                       online: true, isSelf: false, joinedAt: joinedAt, pairingId: pairingID)
}
private func removal(_ id: String, pairingID: String? = "pair-1", joinedAt: String? = early, removedAt: String = latest) -> AnnexNetworkRemoval {
    AnnexNetworkRemoval(fingerprint: id, removedAt: removedAt, pairingId: pairingID, joinedAt: joinedAt)
}
private func view(_ members: [AnnexNetworkMember] = [], removals: [AnnexNetworkRemoval] = []) -> AnnexNetworkSnapshot {
    AnnexNetworkSnapshot(version: 1, joined: true, members: members, removals: removals)
}
private func state(stamp: AnnexNetworkPairing? = AnnexNetworkPairing(id: "pair-1", joinedAt: early), member: AnnexNetworkMember? = nil,
                   removals: [AnnexNetworkRemoval] = [], observations: [String: AnnexNetworkObservation] = [:]) -> AnnexNetworkState {
    AnnexNetworkState(pairing: phonePairing, serverPairing: stamp, member: member, learned: false, removals: removals, needsIntroduction: false, observations: observations)
}
private func hostID(_ index: Int) -> String {
    let hex = Array(String(format: "%032x", index + 1))
    return stride(from: 0, to: 32, by: 2).map { String(hex[$0...($0 + 1)]) }.joined(separator: ":")
}
private func observation(_ pairing: AnnexNetworkPairing = AnnexNetworkPairing(id: "other", joinedAt: early)) throws -> AnnexNetworkObservation {
    try #require(AnnexNetworkObservation(certFingerprint: String(repeating: "a", count: 64), pairing: pairing))
}

/// A phone paired with `source` and `peer`, and an `unknown` desktop it has never seen.
private struct Network {
    let source, peer, unknown: AnnexClientIdentity
    let sourceID, peerID, unknownID: String
    var states: [String: AnnexNetworkState]
    var pins: [String: AnnexCertificatePin]
    var busy: Set<String> = []
    init() throws {
        source = try .ephemeral(); peer = try .ephemeral(); unknown = try .ephemeral()
        sourceID = try source.fingerprint; peerID = try peer.fingerprint; unknownID = try unknown.fingerprint
        states = [sourceID: state(), peerID: state()]
        pins = [sourceID: try AnnexCertificatePin(sha256: source.certificateFingerprint), peerID: try AnnexCertificatePin(sha256: peer.certificateFingerprint)]
    }
    var reconciler: AnnexNetworkReconciler {
        get throws {
            AnnexNetworkReconciler(source: sourceID, own: try #require(states[sourceID]), phone: phoneID, states: states,
                                   approved: Set(states.keys).subtracting(busy), pins: pins)
        }
    }
    func plan(_ view: AnnexNetworkSnapshot) throws -> AnnexNetworkReconciler.Plan {
        try reconciler.merge(view).plan(states: states, phones: states.mapValues { _ in phoneID })
    }
    func removed(_ plan: AnnexNetworkReconciler.Plan) -> Set<String> { Set(states.filter { plan.removes($0.key, state: $0.value) }.keys) }
    func updated(_ plan: AnnexNetworkReconciler.Plan, _ id: String) throws -> AnnexNetworkState {
        var value = try #require(states[id])
        plan.updating(&value, hostID: id)
        return value
    }
}

@Test(arguments: [
    // Only a valid removal of this phone's own pairing leaves the network.
    (removal(phoneID, pairingID: "phone-pair"), true),
    (removal(phoneID.uppercased(), pairingID: "phone-pair"), true),
    (removal(phoneID, pairingID: "older-pair", joinedAt: "2026-11-01T10:00:00.000Z"), false),
    (removal(phoneID, pairingID: "newer-pair", joinedAt: later), true),
    (removal(phoneID, pairingID: nil, joinedAt: nil), true),
    (removal(phoneID, pairingID: "phone-pair", removedAt: "not a date"), false),
    (removal(phoneID, pairingID: ""), false),
    (removal("another-phone", pairingID: "phone-pair"), false)
]) func leavingNeedsAValidRemovalOfThisPhonesPairing(_ removal: AnnexNetworkRemoval, leaves: Bool) throws {
    #expect(try Network().reconciler.leavesNetwork(view(removals: [removal])) == leaves)
}

@Test(arguments: [
    // (removal's pairing, its join time, the view's member stamp if listed, whether the peer is removed)
    ("pair-1", early, nil, true),
    ("pair-0", "2026-11-01T10:00:00.000Z", nil, false),
    ("pair-1", early, AnnexNetworkPairing(id: "pair-2", joinedAt: later), false),
    ("pair-2", later, AnnexNetworkPairing(id: "pair-2", joinedAt: later), true),
    ("pair-1", early, AnnexNetworkPairing(id: "pair-1", joinedAt: early), true)
] as [(String, String, AnnexNetworkPairing?, Bool)])
func aRemovalEndsOnlyThePairingItNames(pairingID: String, joinedAt: String, listed: AnnexNetworkPairing?, isRemoved: Bool) throws {
    let network = try Network()
    let members = try listed.map { [try member(network.peer, pairingID: $0.id, joinedAt: $0.joinedAt)] } ?? []
    let plan = try network.plan(view(members, removals: [removal(network.peerID, pairingID: pairingID, joinedAt: joinedAt)]))
    #expect(network.removed(plan) == (isRemoved ? [network.peerID] : []))
    // The removal is kept either way, and saved with the stamp it was judged against.
    let updated = try network.updated(plan, network.peerID)
    #expect(updated.removals == [removal(network.peerID, pairingID: pairingID, joinedAt: joinedAt)])
    if let listed, !isRemoved { #expect(updated.serverPairing == listed) }
}

@Test func aStaleRemovalAgainstANewerSavedPairingChangesNothing() throws {
    var network = try Network()
    let newer = AnnexNetworkPairing(id: "pair-2", joinedAt: later)
    network.states[network.peerID] = state(stamp: newer)
    let plan = try network.plan(view(removals: [removal(network.peerID)]))
    #expect(network.removed(plan).isEmpty)
    #expect(try network.updated(plan, network.peerID).serverPairing == newer)
}

@Test func aMalformedRemovalIsDroppedAndTheOthersStillApply() throws {
    let network = try Network()
    let plan = try network.plan(view(removals: [removal(network.sourceID, removedAt: "not a date"), removal(network.peerID)]))
    #expect(plan.removals == [removal(network.peerID)])
    #expect(network.removed(plan) == [network.peerID])
}

@Test func aPinConflictRejectsTheViewForNetworkHostsOnly() throws {
    var network = try Network()
    let conflicting = try member(network.peer)
    network.pins[network.peerID] = try AnnexCertificatePin(sha256: String(repeating: "b", count: 64))
    #expect(throws: AnnexTransportError.identityMismatch) { try network.plan(view([conflicting])) }
    // A pairing outside the network is neither upgraded nor a reason to reject the view.
    network.states.removeValue(forKey: network.peerID)
    let plan = try network.plan(view([conflicting]))
    #expect(plan.members.isEmpty && plan.addition(network.peerID) == nil)
    #expect(plan.observations[network.peerID] == nil)
}

@Test func anObservedPinCannotBeReplacedByAView() throws {
    var network = try Network()
    let observed = try observation()
    network.states[network.sourceID] = state(observations: [network.unknownID: observed])
    let plan = try network.plan(view([try member(network.unknown, pairingID: "pair-9", joinedAt: latest)]))
    #expect(plan.members.isEmpty)
    #expect(plan.observations[network.unknownID] == observed)
}

@Test func anUnknownDesktopIsAddedWithTheMergedEvidence() throws {
    let network = try Network()
    let old = removal(hostID(1))
    let listed = try member(network.unknown)
    let plan = try network.plan(view([listed], removals: [old]))
    let addition = try #require(plan.addition(network.unknownID))
    #expect(addition.host.hostID == network.unknownID && addition.host.certificatePin.sha256 == network.unknown.certificateFingerprint)
    #expect(addition.state == AnnexNetworkState(pairing: phonePairing, serverPairing: AnnexNetworkPairing(id: "pair-1", joinedAt: early), member: listed,
                                                learned: true, removals: [old], needsIntroduction: false, observations: plan.observations))
    #expect(Set(plan.observations.keys) == [network.sourceID, network.peerID, network.unknownID])
}

@Test func aDesktopWithoutAnAddressIsObservedButNotAdded() throws {
    let network = try Network()
    let plan = try network.plan(view([try member(network.unknown, hosts: [])]))
    #expect(plan.addition(network.unknownID) == nil)
    #expect(plan.observations[network.unknownID]?.pairing.id == "pair-1")
}

@Test func aRemovedSourceUpdatesKnownDesktopsButVouchesForNoNewOne() throws {
    let network = try Network()
    let members = [try member(network.unknown), try member(network.peer, pairingID: "pair-2", joinedAt: later)]
    let plan = try network.plan(view(members, removals: [removal(network.sourceID)]))
    #expect(network.removed(plan) == [network.sourceID])
    #expect(Set(plan.members.keys) == [network.peerID])
    #expect(plan.observations[network.unknownID] == nil)
    #expect(try network.updated(plan, network.peerID).serverPairing == AnnexNetworkPairing(id: "pair-2", joinedAt: later))
    // A source that paired again later in the same view is not removed, and still vouches.
    let rejoined = try network.plan(view(members + [try member(network.source, pairingID: "pair-2", joinedAt: later)], removals: [removal(network.sourceID)]))
    #expect(network.removed(rejoined).isEmpty && rejoined.addition(network.unknownID) != nil)
}

@Test func fullObservationsRefuseNewTrustButStillAdvanceAndEndKnownPairings() throws {
    var network = try Network()
    // The two paired desktops take the last places.
    let evidence = try Dictionary(uniqueKeysWithValues: (0..<(AnnexNetworkObservation.maximumCount - 2)).map { (hostID($0), try observation()) })
    network.states[network.sourceID] = state(observations: evidence)
    let merge = try network.reconciler.merge(view([try member(network.unknown), try member(network.peer, pairingID: "pair-2", joinedAt: later)]))
    #expect(!merge.needsStampsFirst)
    let plan = merge.plan(states: network.states, phones: [:])
    #expect(plan.addition(network.unknownID) == nil && plan.observations[network.unknownID] == nil)
    #expect(plan.observations.count == AnnexNetworkObservation.maximumCount)
    #expect(plan.observations[network.peerID]?.pairing.id == "pair-2")
    #expect(network.removed(try network.plan(view(removals: [removal(network.peerID)]))) == [network.peerID])
}

@Test func oversizedEvidenceSavesStampsFirstThenKeepsPairedDesktops() throws {
    var network = try Network()
    let evidence = try Dictionary(uniqueKeysWithValues: (0..<AnnexNetworkObservation.maximumCount).map { (hostID($0), try observation()) })
    network.states[network.sourceID] = state(observations: evidence)
    let newer = AnnexNetworkPairing(id: "pair-2", joinedAt: later)
    let merge = try network.reconciler.merge(view([try member(network.peer, pairingID: newer.id, joinedAt: newer.joinedAt)]))
    #expect(merge.needsStampsFirst)
    // The first save changes only the stamp; the journal and evidence stay until every stamp is saved.
    var stamped = try #require(network.states[network.peerID])
    merge.stamping(&stamped, hostID: network.peerID)
    #expect(stamped == state(stamp: newer))
    let plan = merge.plan(states: network.states, phones: [:])
    #expect(plan.observations.count == AnnexNetworkObservation.maximumCount)
    #expect(plan.observations[network.sourceID] != nil && plan.observations[network.peerID] != nil)
}

@Test func aBusyDesktopContributesNoEvidence() throws {
    var network = try Network()
    network.states[network.peerID] = state(removals: [removal(network.sourceID)], observations: [hostID(1): try observation()])
    network.busy = [network.peerID]
    let plan = try network.plan(view())
    #expect(plan.removals.isEmpty && network.removed(plan).isEmpty)
    #expect(Set(plan.observations.keys) == [network.sourceID])
}

@Test func theSavedJournalIsBoundedButTheViewIsJudgedByAllOfIt() throws {
    let network = try Network()
    let limit = AnnexNetworkRemoval.maximumSavedCount
    // Every unknown removal is newer than the one that ends the paired desktop.
    let unknown = (0..<(limit + 40)).map { removal(hostID($0), removedAt: "2026-12-01T10:00:00.000Z") }
    let evicted = removal(network.unknownID, removedAt: early)
    let plan = try network.plan(view([], removals: unknown + [removal(network.peerID), evicted]))
    #expect(plan.removals.count == limit)
    #expect(plan.removals.contains(removal(network.peerID)) && !plan.removals.contains(evicted))
    #expect(network.removed(plan) == [network.peerID])
    // The evicted removal still refuses the desktop it ends in this view.
    #expect(try network.plan(view([try member(network.unknown)], removals: unknown + [evicted])).addition(network.unknownID) == nil)
}

@Test func leavingAddsOneMarkerThatTheBoundKeeps() throws {
    let marker = AnnexNetworkRemoval(fingerprint: phoneID, removedAt: early, pairingId: "phone-pair", joinedAt: early)
    #expect(AnnexNetworkReconciler.leavingRemovals(state(), hostID: hostID(0), phone: phoneID) == [marker])
    #expect(AnnexNetworkReconciler.leavingRemovals(state(removals: [marker]), hostID: hostID(0), phone: phoneID) == [marker])
    let full = (0..<AnnexNetworkRemoval.maximumSavedCount).map { removal(hostID($0 + 1)) }
    let bounded = AnnexNetworkReconciler.leavingRemovals(state(removals: full), hostID: hostID(0), phone: phoneID)
    #expect(bounded.count == AnnexNetworkRemoval.maximumSavedCount && bounded.contains(marker))
}

@Test func aNewPairingReplacesOldEvidenceAboutThatDesktop() throws {
    let network = try Network()
    let approved = [network.sourceID: state(removals: [removal(hostID(2))], observations: [network.peerID: try observation(), hostID(1): try observation()])]
    let pin = try AnnexCertificatePin(sha256: network.peer.certificateFingerprint)
    let stamp = AnnexNetworkPairing(id: "pair-5", joinedAt: later)
    let joined = AnnexNetworkReconciler.joining(network.peerID, pin: pin, pairing: phonePairing, serverPairing: stamp, approved: approved, phones: [:], needsIntroduction: true)
    let expected = [network.peerID: try #require(AnnexNetworkObservation(certFingerprint: pin.sha256, pairing: stamp)), hostID(1): try observation()]
    #expect(joined.observations == expected)
    #expect(joined.removals == [removal(hostID(2))] && joined.needsIntroduction && joined.serverPairing == stamp)
    let full = [network.sourceID: state(observations: try Dictionary(uniqueKeysWithValues: (0..<AnnexNetworkObservation.maximumCount).map { (hostID($0), try observation()) }))]
    #expect(AnnexNetworkReconciler.canJoin(hostID(0), approved: full) && !AnnexNetworkReconciler.canJoin(network.peerID, approved: full))
}

@Test func restorationSpreadsAnInterruptedJournalAndEndsEitherSide() throws {
    let network = try Network()
    let sourcePin = try #require(network.pins[network.sourceID]), peerPin = try #require(network.pins[network.peerID])
    let journal = [removal(network.peerID)]
    let restored = AnnexNetworkReconciler.Restoration([(network.sourceID, sourcePin, state(removals: journal)), (network.peerID, peerPin, state()), (hostID(1), peerPin, nil)], phones: [:])
    #expect(!restored.needsStampsFirst)
    let peer = restored.updating(state(), hostID: network.peerID, pin: peerPin)
    #expect(peer.removals == journal && peer.observations.map { Set($0.keys) } == [network.sourceID])
    #expect(restored.ends(network.peerID, state: peer, phone: phoneID))
    #expect(!restored.ends(network.sourceID, state: state(), phone: phoneID))
    // A removal of this phone ends every saved pairing it made.
    let left = AnnexNetworkReconciler.Restoration([(network.sourceID, sourcePin, state(removals: [removal(phoneID, pairingID: "phone-pair")]))], phones: [:])
    #expect(left.ends(network.sourceID, state: state(), phone: phoneID))
}
