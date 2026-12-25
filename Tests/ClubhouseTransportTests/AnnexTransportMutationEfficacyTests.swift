import Foundation
import os
import Testing
@testable import ClubhouseTransport

// High-signal behavioral tests closing mutation-testing gaps across AnnexNetworkReconciler,
// AnnexDeferredNetworkSync, AnnexBoundedDownload, and AnnexHTTPValidation (Track M1).

@Suite struct AnnexTransportMutationEfficacyTests {

    // MARK: - Shared Network Fixtures

    private static let early = "2026-11-08T10:00:00.000Z"
    private static let later = "2026-11-09T10:00:00.000Z"
    private static let latest = "2026-11-10T10:00:00.000Z"
    private static let phoneID = "phone-fingerprint"
    private static let phonePairing = AnnexNetworkPairing(id: "phone-pair", joinedAt: early)

    private static func member(
        _ identity: AnnexClientIdentity,
        pairingID: String? = "pair-1",
        joinedAt: String = early,
        hosts: [String] = ["127.0.0.1"]
    ) throws -> AnnexNetworkMember {
        AnnexNetworkMember(
            fingerprint: try identity.fingerprint,
            publicKey: identity.pairingIdentity.publicKeyBase64,
            name: "Desktop",
            icon: nil,
            color: nil,
            kind: "desktop",
            hosts: hosts,
            port: 7432,
            certFingerprint: identity.certificateFingerprint,
            certPem: "-----BEGIN CERTIFICATE-----\n" + identity.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
            online: true,
            isSelf: false,
            joinedAt: joinedAt,
            pairingId: pairingID
        )
    }

    private static func removal(
        _ id: String,
        pairingID: String? = "pair-1",
        joinedAt: String? = early,
        removedAt: String = latest
    ) -> AnnexNetworkRemoval {
        AnnexNetworkRemoval(fingerprint: id, removedAt: removedAt, pairingId: pairingID, joinedAt: joinedAt)
    }

    private static func view(
        _ members: [AnnexNetworkMember] = [],
        removals: [AnnexNetworkRemoval] = []
    ) -> AnnexNetworkSnapshot {
        AnnexNetworkSnapshot(version: 1, joined: true, members: members, removals: removals)
    }

    private static func state(
        stamp: AnnexNetworkPairing? = AnnexNetworkPairing(id: "pair-1", joinedAt: early),
        member: AnnexNetworkMember? = nil,
        removals: [AnnexNetworkRemoval] = [],
        observations: [String: AnnexNetworkObservation] = [:]
    ) -> AnnexNetworkState {
        AnnexNetworkState(
            pairing: phonePairing,
            serverPairing: stamp,
            member: member,
            learned: false,
            removals: removals,
            needsIntroduction: false,
            observations: observations
        )
    }

    private static func syntheticHostID(_ index: Int) -> String {
        let hex = Array(String(format: "%032x", index + 1))
        return stride(from: 0, to: 32, by: 2).map { String(hex[$0...($0 + 1)]) }.joined(separator: ":")
    }

    private static func syntheticObservation(
        cert: String = String(repeating: "a", count: 64),
        pairing: AnnexNetworkPairing = AnnexNetworkPairing(id: "other", joinedAt: early)
    ) throws -> AnnexNetworkObservation {
        try #require(AnnexNetworkObservation(certFingerprint: cert, pairing: pairing))
    }

    private struct ReconcilerFixture {
        let source, peer, unknown: AnnexClientIdentity
        let sourceID, peerID, unknownID: String
        var states: [String: AnnexNetworkState]
        var pins: [String: AnnexCertificatePin]

        init() throws {
            source = try .ephemeral()
            peer = try .ephemeral()
            unknown = try .ephemeral()
            sourceID = try source.fingerprint
            peerID = try peer.fingerprint
            unknownID = try unknown.fingerprint
            states = [sourceID: AnnexTransportMutationEfficacyTests.state(), peerID: AnnexTransportMutationEfficacyTests.state()]
            pins = [
                sourceID: try AnnexCertificatePin(sha256: source.certificateFingerprint),
                peerID: try AnnexCertificatePin(sha256: peer.certificateFingerprint)
            ]
        }

        var reconciler: AnnexNetworkReconciler {
            get throws {
                AnnexNetworkReconciler(
                    source: sourceID,
                    own: try #require(states[sourceID]),
                    phone: AnnexTransportMutationEfficacyTests.phoneID,
                    states: states,
                    approved: Set(states.keys),
                    pins: pins
                )
            }
        }

        func plan(_ snapshot: AnnexNetworkSnapshot) throws -> AnnexNetworkReconciler.Plan {
            try reconciler.merge(snapshot).plan(states: states, phones: states.mapValues { _ in AnnexTransportMutationEfficacyTests.phoneID })
        }
    }

    // MARK: - AnnexNetworkReconciler

    @Test func emptyStringPairingIDIsRejectedUnlikeLegacyUnstampedNil() throws {
        let fixture = try ReconcilerFixture()
        let emptyIDMember = try Self.member(fixture.unknown, pairingID: "")
        let rejectedPlan = try fixture.plan(Self.view([emptyIDMember]))
        #expect(rejectedPlan.members[fixture.unknownID] == nil)
        #expect(rejectedPlan.addition(fixture.unknownID) == nil)
        #expect(rejectedPlan.observations[fixture.unknownID] == nil)

        let unstampedMember = try Self.member(fixture.unknown, pairingID: nil)
        let acceptedPlan = try fixture.plan(Self.view([unstampedMember]))
        #expect(acceptedPlan.observations[fixture.unknownID]?.pairing == AnnexNetworkPairing(id: "", joinedAt: Self.early))
        #expect(acceptedPlan.addition(fixture.unknownID) != nil)
    }

    @Test func fullObservationsStillAdvanceAlreadyObservedUnknownDesktop() throws {
        var fixture = try ReconcilerFixture()
        let existingUnknown = try #require(AnnexNetworkObservation(
            certFingerprint: fixture.unknown.certificateFingerprint,
            pairing: AnnexNetworkPairing(id: "pair-1", joinedAt: Self.early)
        ))
        // 2 paired hosts + 1 already-observed unknown + (maximumCount - 3) fillers = exactly maximumCount.
        var evidence = try Dictionary(uniqueKeysWithValues: (0..<(AnnexNetworkObservation.maximumCount - 3)).map {
            (Self.syntheticHostID($0), try Self.syntheticObservation())
        })
        evidence[fixture.unknownID] = existingUnknown
        fixture.states[fixture.sourceID] = Self.state(observations: evidence)

        let advanced = try Self.member(fixture.unknown, pairingID: "pair-2", joinedAt: Self.later)
        let merge = try fixture.reconciler.merge(Self.view([advanced]))
        #expect(!merge.needsStampsFirst)
        let plan = merge.plan(states: fixture.states, phones: [:])
        #expect(plan.observations.count == AnnexNetworkObservation.maximumCount)
        #expect(plan.observations[fixture.unknownID]?.pairing == AnnexNetworkPairing(id: "pair-2", joinedAt: Self.later))
        #expect(plan.members[fixture.unknownID]?.pairingId == "pair-2")
    }

    @Test func removedSourceCannotPromotePreviouslyObservedUnknownDesktop() throws {
        var fixture = try ReconcilerFixture()
        let prior = try #require(AnnexNetworkObservation(
            certFingerprint: fixture.unknown.certificateFingerprint,
            pairing: AnnexNetworkPairing(id: "pair-1", joinedAt: Self.early)
        ))
        fixture.states[fixture.sourceID] = Self.state(observations: [fixture.unknownID: prior])

        let promoted = try Self.member(fixture.unknown, pairingID: "pair-2", joinedAt: Self.later, hosts: ["127.0.0.1"])
        let plan = try fixture.plan(Self.view([promoted], removals: [Self.removal(fixture.sourceID)]))
        #expect(plan.members[fixture.unknownID] == nil)
        #expect(plan.addition(fixture.unknownID) == nil)
        #expect(plan.observations[fixture.unknownID] == prior)
    }

    @Test func removedSourceRollbackPrunesEndedPriorUnknownObservation() throws {
        var fixture = try ReconcilerFixture()
        let prior = try #require(AnnexNetworkObservation(
            certFingerprint: fixture.unknown.certificateFingerprint,
            pairing: AnnexNetworkPairing(id: "pair-1", joinedAt: Self.early)
        ))
        fixture.states[fixture.sourceID] = Self.state(observations: [fixture.unknownID: prior])

        // Removed source lists a newer pairing for unknown, while the journal ends both source and unknown's old pairing.
        let newerUnknown = try Self.member(fixture.unknown, pairingID: "pair-2", joinedAt: Self.later)
        let plan = try fixture.plan(Self.view(
            [newerUnknown],
            removals: [Self.removal(fixture.sourceID), Self.removal(fixture.unknownID, pairingID: "pair-1", joinedAt: Self.early)]
        ))
        #expect(plan.members[fixture.unknownID] == nil)
        #expect(plan.addition(fixture.unknownID) == nil)
        #expect(plan.observations[fixture.unknownID] == nil)
    }

    @Test func planUpdatingAppliesMergedObservationStampWhenMemberNotListed() throws {
        var fixture = try ReconcilerFixture()
        let newerStamp = AnnexNetworkPairing(id: "pair-2", joinedAt: Self.later)
        let peerObs = try #require(AnnexNetworkObservation(
            certFingerprint: fixture.peer.certificateFingerprint,
            pairing: newerStamp
        ))
        fixture.states[fixture.sourceID] = Self.state(observations: [fixture.peerID: peerObs])
        let oldMember = try Self.member(fixture.peer, pairingID: "pair-1", joinedAt: Self.early)
        fixture.states[fixture.peerID] = Self.state(stamp: AnnexNetworkPairing(id: "pair-1", joinedAt: Self.early), member: oldMember)

        let plan = try fixture.plan(Self.view())
        var updatedPeer = try #require(fixture.states[fixture.peerID])
        plan.updating(&updatedPeer, hostID: fixture.peerID)
        #expect(updatedPeer.serverPairing == newerStamp)
        #expect(updatedPeer.member?.pairingId == "pair-2")
        #expect(updatedPeer.member?.joinedAt == Self.later)
    }

    @Test func restorationNeedsStampsFirstOnlyStrictlyAboveMaximumCount() throws {
        let fixture = try ReconcilerFixture()
        let sourcePin = try #require(fixture.pins[fixture.sourceID])
        let exactOthers = try Dictionary(uniqueKeysWithValues: (0..<(AnnexNetworkObservation.maximumCount - 1)).map {
            (Self.syntheticHostID($0), try Self.syntheticObservation())
        })
        let atBound = AnnexNetworkReconciler.Restoration(
            [(fixture.sourceID, sourcePin, Self.state(observations: exactOthers))],
            phones: [:]
        )
        #expect(!atBound.needsStampsFirst)

        let overOthers = try Dictionary(uniqueKeysWithValues: (0..<AnnexNetworkObservation.maximumCount).map {
            (Self.syntheticHostID($0), try Self.syntheticObservation())
        })
        let overBound = AnnexNetworkReconciler.Restoration(
            [(fixture.sourceID, sourcePin, Self.state(observations: overOthers))],
            phones: [:]
        )
        #expect(overBound.needsStampsFirst)
    }

    @Test func restorationDoesNotEndHostWithoutServerStampWhenPhoneNotRemoved() throws {
        let fixture = try ReconcilerFixture()
        let sourcePin = try #require(fixture.pins[fixture.sourceID])
        let unstamped = Self.state(stamp: nil, member: nil, removals: [Self.removal(fixture.sourceID)])
        let restored = AnnexNetworkReconciler.Restoration([(fixture.sourceID, sourcePin, unstamped)], phones: [:])
        #expect(!restored.ends(fixture.sourceID, state: unstamped, phone: Self.phoneID))
    }

    @Test func joiningWithoutServerPairingClearsOldEvidenceAndMarksNotLearned() throws {
        let fixture = try ReconcilerFixture()
        let approved = [fixture.sourceID: Self.state(observations: [
            fixture.peerID: try Self.syntheticObservation(),
            Self.syntheticHostID(1): try Self.syntheticObservation()
        ])]
        let pin = try #require(fixture.pins[fixture.peerID])

        let withoutStamp = AnnexNetworkReconciler.joining(
            fixture.peerID,
            pin: pin,
            pairing: Self.phonePairing,
            serverPairing: nil,
            approved: approved,
            phones: [:],
            needsIntroduction: false
        )
        #expect(!withoutStamp.learned)
        #expect(withoutStamp.serverPairing == nil)
        #expect(withoutStamp.observations?[fixture.peerID] == nil)
        #expect(withoutStamp.observations?[Self.syntheticHostID(1)] != nil)

        let withStamp = AnnexNetworkReconciler.joining(
            fixture.peerID,
            pin: pin,
            pairing: Self.phonePairing,
            serverPairing: AnnexNetworkPairing(id: "pair-5", joinedAt: Self.later),
            approved: approved,
            phones: [:],
            needsIntroduction: true
        )
        #expect(!withStamp.learned)
    }

    @Test func supplementalObservationWithConflictingPinCannotOverrideApprovedHost() throws {
        var fixture = try ReconcilerFixture()
        let conflictingNewer = try Self.syntheticObservation(
            cert: String(repeating: "f", count: 64),
            pairing: AnnexNetworkPairing(id: "pair-9", joinedAt: Self.latest)
        )
        fixture.states[fixture.sourceID] = Self.state(observations: [fixture.peerID: conflictingNewer])

        let plan = try fixture.plan(Self.view())
        #expect(plan.observations[fixture.peerID]?.certFingerprint == fixture.peer.certificateFingerprint)
        #expect(plan.observations[fixture.peerID]?.pairing == AnnexNetworkPairing(id: "pair-1", joinedAt: Self.early))

        // Even when the approved host has no stamp yet, conflicting supplemental evidence is dropped.
        fixture.states[fixture.peerID] = Self.state(stamp: nil, member: nil)
        let unstampedPlan = try fixture.plan(Self.view())
        #expect(unstampedPlan.observations[fixture.peerID] == nil)
    }

    @Test func boundedSavedJournalPrioritizesRemovalsOfListedMembers() throws {
        let fixture = try ReconcilerFixture()
        let limit = AnnexNetworkRemoval.maximumSavedCount
        let newerUnlisted = (0..<(limit + 20)).map {
            Self.removal(Self.syntheticHostID($0), removedAt: "2026-12-01T10:00:00.000Z")
        }
        let olderListedRemoval = Self.removal(
            fixture.unknownID,
            pairingID: "pair-0",
            joinedAt: "2026-11-01T10:00:00.000Z",
            removedAt: Self.early
        )
        let listedUnknown = try Self.member(fixture.unknown, pairingID: "pair-1", joinedAt: Self.later)
        let plan = try fixture.plan(Self.view([listedUnknown], removals: newerUnlisted + [olderListedRemoval]))
        #expect(plan.removals.count == limit)
        #expect(plan.removals.contains(olderListedRemoval))
    }

    // MARK: - AnnexDeferredNetworkSync

    private static let deferredJoined = "2026-11-08T10:00:00.000Z"

    private static func deferredRemoval(_ id: String, removedAt: String = deferredJoined) -> AnnexNetworkRemoval {
        AnnexNetworkRemoval(fingerprint: id, removedAt: removedAt, pairingId: "pair", joinedAt: deferredJoined)
    }

    private static func deferredAnswer(_ removals: [AnnexNetworkRemoval] = [], name: String = "Desktop") -> AnnexNetworkSnapshot {
        let member = AnnexNetworkMember(
            fingerprint: "a", publicKey: nil, name: name, icon: nil, color: nil,
            kind: "desktop", hosts: [], port: nil, certFingerprint: "", certPem: nil,
            online: nil, isSelf: true, joinedAt: deferredJoined, pairingId: "pair"
        )
        return AnnexNetworkSnapshot(version: 1, joined: true, members: [member], removals: removals)
    }

    private static func deferredHosts(
        _ incarnations: [String: UUID],
        known: @escaping () -> Set<String> = { [] }
    ) -> AnnexDeferredNetworkSync.Hosts {
        AnnexDeferredNetworkSync.Hosts(
            incarnations: incarnations,
            networked: Set(incarnations.keys),
            isAuthorized: { _ in true },
            known: known
        )
    }

    @Test func finishQueueDiscardsRemainingUnconsumedQueuedViews() {
        let first = UUID()
        var deferred = AnnexDeferredNetworkSync()
        func queued(_ hostID: String) -> AnnexDeferredNetworkSync.QueuedView {
            AnnexDeferredNetworkSync.QueuedView(hostID: hostID, snapshot: Self.deferredAnswer(), incarnation: first, deferWhenLocked: false)
        }
        let leads = deferred.enqueue(queued("a"))
        let joins = deferred.enqueue(queued("b"))
        let firstView = deferred.nextView()
        #expect(leads)
        #expect(!joins)
        #expect(firstView?.hostID == "a")
        // Stop draining early (e.g., error or leave): remaining queued views must not leak into the next pass.
        deferred.finishQueue()
        let remaining = deferred.nextView()
        #expect(!deferred.isSyncing)
        #expect(remaining == nil)
    }

    private actor SyncWaiterHarness {
        private var deferred = AnnexDeferredNetworkSync()
        private var waiterRegistered = false
        private var registrationWaiter: CheckedContinuation<Void, Never>?

        func beginSync() { deferred.beginSync() }
        func endSync() { deferred.endSync() }
        func isSyncing() -> Bool { deferred.isSyncing }

        func waitUntilIdle() async {
            await withCheckedContinuation { continuation in
                deferred.addWaiter(continuation)
                waiterRegistered = true
                registrationWaiter?.resume()
                registrationWaiter = nil
            }
        }

        func awaitWaiterRegistration() async {
            guard !waiterRegistered else { return }
            await withCheckedContinuation { registrationWaiter = $0 }
        }
    }

    @Test func waitersResumeOnlyWhenAllActiveSyncsComplete() async {
        let harness = SyncWaiterHarness()
        await harness.beginSync()
        await harness.beginSync()

        let resumed = OSAllocatedUnfairLock(initialState: false)
        let waiter = Task {
            await harness.waitUntilIdle()
            resumed.withLock { $0 = true }
        }
        await harness.awaitWaiterRegistration()

        // Ending one of two overlapping syncs must keep waiters suspended.
        await harness.endSync()
        for _ in 0..<20 { await Task.yield() }
        #expect(await harness.isSyncing())
        #expect(!resumed.withLock { $0 })

        // Ending the last sync resumes the waiter.
        await harness.endSync()
        await waiter.value
        #expect(await !harness.isSyncing())
        #expect(resumed.withLock { $0 })
    }

    @Test func beginPassClearsRetryRequestSoFinishedReapplyDoesNotLoop() {
        let first = UUID()
        let asked = OSAllocatedUnfairLock(initialState: 0)
        var deferred = AnnexDeferredNetworkSync()
        deferred.retryHandler = { asked.withLock { $0 += 1 } }

        deferred.deferView(Self.deferredAnswer(), from: "a", incarnation: first, hosts: Self.deferredHosts(["a": first]))
        deferred.requestRetry()
        #expect(asked.withLock { $0 } == 1)
        #expect(deferred.retryRequested)

        let started = deferred.beginReapply()
        #expect(started)
        deferred.beginPass()
        #expect(!deferred.retryRequested)
        deferred.endReapply(failed: false)
        #expect(asked.withLock { $0 } == 1)
    }

    @Test func endReapplyDoesNotScheduleRetryWhenNothingRemainsDeferred() {
        let first = UUID()
        let asked = OSAllocatedUnfairLock(initialState: 0)
        var deferred = AnnexDeferredNetworkSync()
        deferred.retryHandler = { asked.withLock { $0 += 1 } }

        deferred.deferView(Self.deferredAnswer(), from: "a", incarnation: first, hosts: Self.deferredHosts(["a": first]))
        let started = deferred.beginReapply()
        #expect(started)
        deferred.requestRetry()
        #expect(asked.withLock { $0 } == 0)

        let taken = deferred.takeEntries()
        #expect(taken.count == 1)
        #expect(deferred.isEmpty)

        deferred.endReapply(failed: false)
        #expect(asked.withLock { $0 } == 0)
    }

    @Test func orphanedViewWithoutValidRemovalsIsIgnored() {
        let first = UUID(), orphan = UUID()
        var deferred = AnnexDeferredNetworkSync()
        let hosts = Self.deferredHosts(["a": first])

        deferred.deferView(Self.deferredAnswer([]), from: "gone", incarnation: orphan, hosts: hosts)
        #expect(deferred.isEmpty)
        #expect(!deferred.retryRequested)

        let onlyMalformed = Self.deferredAnswer([Self.deferredRemoval("bad", removedAt: "not a date")])
        deferred.deferView(onlyMalformed, from: "gone", incarnation: orphan, hosts: hosts)
        #expect(deferred.isEmpty)
        #expect(!deferred.retryRequested)
    }

    @Test func networkLeftDiscardsBothDeferredEntriesAndQueuedViews() {
        let first = UUID()
        var deferred = AnnexDeferredNetworkSync()
        let queued = AnnexDeferredNetworkSync.QueuedView(hostID: "a", snapshot: Self.deferredAnswer(), incarnation: first, deferWhenLocked: false)
        let leads = deferred.enqueue(queued)
        #expect(leads)
        deferred.deferView(Self.deferredAnswer([Self.deferredRemoval("x")]), from: "a", incarnation: first, hosts: Self.deferredHosts(["a": first]))

        deferred.networkLeft()
        let remaining = deferred.nextView()
        #expect(deferred.isEmpty)
        #expect(remaining == nil)
    }

    @Test func deferredRemovalBoundAppliesStrictlyAboveMaximumRemovals() {
        let first = UUID()
        let limit = AnnexDeferredNetworkSync.maximumRemovals
        let knownReads = OSAllocatedUnfairLock(initialState: 0)
        let hosts = Self.deferredHosts(["a": first]) {
            knownReads.withLock { $0 += 1 }
            return ["known"]
        }

        // At exactly maximumRemovals: do not consult `known()` and preserve input order verbatim.
        let exact = (0..<(limit - 1)).reversed().map { Self.deferredRemoval(String(format: "%08x", $0)) } + [Self.deferredRemoval("KNOWN")]
        var atLimit = AnnexDeferredNetworkSync()
        atLimit.deferView(Self.deferredAnswer(exact), from: "a", incarnation: first, hosts: hosts)
        #expect(knownReads.withLock { $0 } == 0)
        #expect(atLimit["a"]?.snapshot?.removals == exact)

        // At maximumRemovals + 1: consult `known()` and trim to exactly maximumRemovals with known first.
        let overByOne = exact + [Self.deferredRemoval("ffffffff")]
        var overLimit = AnnexDeferredNetworkSync()
        overLimit.deferView(Self.deferredAnswer(overByOne), from: "a", incarnation: first, hosts: hosts)
        #expect(knownReads.withLock { $0 } == 1)
        #expect(overLimit["a"]?.snapshot?.removals.count == limit)
        #expect(overLimit["a"]?.snapshot?.removals.first == Self.deferredRemoval("KNOWN"))
    }

    // MARK: - AnnexBoundedDownload

    private final class DownloadProbeRegistry: @unchecked Sendable {
        struct Probe {
            var started = false
            var stopped = false
            var startWaiter: CheckedContinuation<Void, Never>?
            var stopWaiter: CheckedContinuation<Void, Never>?
        }

        static let shared = DownloadProbeRegistry()
        private let lock = OSAllocatedUnfairLock(initialState: [String: Probe]())

        func register(_ id: String) {
            lock.withLock { $0[id] = Probe() }
        }

        func unregister(_ id: String) {
            lock.withLock { _ = $0.removeValue(forKey: id) }
        }

        func markStarted(_ id: String) {
            let waiter: CheckedContinuation<Void, Never>? = lock.withLock { probes in
                probes[id]?.started = true
                let w = probes[id]?.startWaiter
                probes[id]?.startWaiter = nil
                return w
            }
            waiter?.resume()
        }

        func markStopped(_ id: String) {
            let waiter: CheckedContinuation<Void, Never>? = lock.withLock { probes in
                probes[id]?.stopped = true
                let w = probes[id]?.stopWaiter
                probes[id]?.stopWaiter = nil
                return w
            }
            waiter?.resume()
        }

        func isStopped(_ id: String) -> Bool {
            lock.withLock { $0[id]?.stopped == true }
        }

        func waitStarted(_ id: String, timeout: Duration = .seconds(1)) async -> Bool {
            if lock.withLock({ $0[id]?.started == true }) { return true }
            return await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    await withCheckedContinuation { continuation in
                        let ready = self.lock.withLock { probes -> Bool in
                            if probes[id]?.started == true { return true }
                            probes[id]?.startWaiter = continuation
                            return false
                        }
                        if ready { continuation.resume() }
                    }
                    return true
                }
                group.addTask {
                    try? await Task.sleep(for: timeout)
                    return false
                }
                let result = await group.next() ?? false
                group.cancelAll()
                let leftover: CheckedContinuation<Void, Never>? = self.lock.withLock { probes in
                    let w = probes[id]?.startWaiter
                    probes[id]?.startWaiter = nil
                    return w
                }
                leftover?.resume()
                return result
            }
        }

        func waitStopped(_ id: String, timeout: Duration = .seconds(1)) async -> Bool {
            if isStopped(id) { return true }
            return await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    await withCheckedContinuation { continuation in
                        let ready = self.lock.withLock { probes -> Bool in
                            if probes[id]?.stopped == true { return true }
                            probes[id]?.stopWaiter = continuation
                            return false
                        }
                        if ready { continuation.resume() }
                    }
                    return true
                }
                group.addTask {
                    try? await Task.sleep(for: timeout)
                    return false
                }
                let result = await group.next() ?? false
                group.cancelAll()
                // Resume any lingering waiter so continuation never leaks on timeout.
                let leftover: CheckedContinuation<Void, Never>? = self.lock.withLock { probes in
                    let w = probes[id]?.stopWaiter
                    probes[id]?.stopWaiter = nil
                    return w
                }
                leftover?.resume()
                return result
            }
        }
    }

    private final class EfficacyDownloadServer: URLProtocol, @unchecked Sendable {
        private let stoppedFlag = OSAllocatedUnfairLock(initialState: false)
        private var token: String?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func stopLoading() {
            stoppedFlag.withLock { $0 = true }
            if let token { DownloadProbeRegistry.shared.markStopped(token) }
        }

        override func startLoading() {
            guard let url = request.url, let client else { return }
            let parts = Array(url.pathComponents.dropFirst())
            func response(_ headers: [String: String] = [:]) -> HTTPURLResponse {
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
            }

            switch parts.first {
            case "stall":
                let id = parts[1]
                token = id
                DownloadProbeRegistry.shared.markStarted(id)

            case "declared-only":
                let declared = parts[1]
                client.urlProtocol(self, didReceive: response(["Content-Length": declared]), cacheStoragePolicy: .notAllowed)
                client.urlProtocolDidFinishLoading(self)

            case "fail-after-partial":
                client.urlProtocol(self, didReceive: response(), cacheStoragePolicy: .notAllowed)
                client.urlProtocol(self, didLoad: Data(repeating: 9, count: 16))
                client.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))

            default:
                client.urlProtocol(self, didFailWithError: URLError(.badURL))
            }
        }
    }

    private func makeEfficacySession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EfficacyDownloadServer.self]
        return URLSession(configuration: config)
    }

    @Test func cancellingDownloadCancelsUnderlyingURLSessionTask() async throws {
        let token = UUID().uuidString
        DownloadProbeRegistry.shared.register(token)
        defer { DownloadProbeRegistry.shared.unregister(token) }

        let session = makeEfficacySession()
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "https://efficacy.test/stall/\(token)"))

        let pending = Task {
            try await AnnexBoundedDownload(maximumBytes: 100).perform(URLRequest(url: url), in: session)
        }
        let started = await DownloadProbeRegistry.shared.waitStarted(token, timeout: .seconds(1))
        #expect(started)
        pending.cancel()
        await #expect(throws: CancellationError.self) { try await pending.value }
        // Must cancel the URLSessionDataTask directly, before session.invalidateAndCancel() runs.
        let stopped = await DownloadProbeRegistry.shared.waitStopped(token, timeout: .seconds(1))
        #expect(stopped)
    }

    @Test func declaredContentLengthOverLimitFailsBeforeAnyBodyArrives() async throws {
        let session = makeEfficacySession()
        defer { session.invalidateAndCancel() }

        let atLimitURL = try #require(URL(string: "https://efficacy.test/declared-only/100"))
        let (emptyAtLimit, response) = try await AnnexBoundedDownload(maximumBytes: 100).perform(URLRequest(url: atLimitURL), in: session)
        #expect(response.statusCode == 200 && emptyAtLimit.isEmpty)

        // Exact off-by-one declared Content-Length (101 > 100) with 0 body bytes must still fail fast.
        let overByOneURL = try #require(URL(string: "https://efficacy.test/declared-only/101"))
        await #expect(throws: AnnexTransportError.responseTooLarge) {
            try await AnnexBoundedDownload(maximumBytes: 100).perform(URLRequest(url: overByOneURL), in: session)
        }

        let farOverURL = try #require(URL(string: "https://efficacy.test/declared-only/10000"))
        await #expect(throws: AnnexTransportError.responseTooLarge) {
            try await AnnexBoundedDownload(maximumBytes: 100).perform(URLRequest(url: farOverURL), in: session)
        }
    }

    @Test func multiChunkStreamExceedingLimitAcrossSeparateDeliveriesIsRefused() async throws {
        let session = makeEfficacySession()
        defer { session.invalidateAndCancel() }

        func deliverChunks(_ chunks: [Data], limit: Int) async throws -> (result: Result<(Data, HTTPURLResponse), Error>, stopped: Bool) {
            let token = UUID().uuidString
            DownloadProbeRegistry.shared.register(token)
            defer { DownloadProbeRegistry.shared.unregister(token) }

            let url = try #require(URL(string: "https://efficacy.test/stall/\(token)"))
            let download = AnnexBoundedDownload(maximumBytes: limit)
            let pending = Task { try await download.perform(URLRequest(url: url), in: session) }
            let started = await DownloadProbeRegistry.shared.waitStarted(token, timeout: .seconds(1))
            guard started else {
                pending.cancel()
                return (.failure(CancellationError()), false)
            }

            let dummyTask = session.dataTask(with: url)
            let http200 = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
            let disposition = OSAllocatedUnfairLock<URLSession.ResponseDisposition?>(initialState: nil)
            download.urlSession(session, dataTask: dummyTask, didReceive: http200) { value in
                disposition.withLock { $0 = value }
            }
            #expect(disposition.withLock { $0 } == .allow)
            for chunk in chunks {
                download.urlSession(session, dataTask: dummyTask, didReceive: chunk)
            }
            download.urlSession(session, task: dummyTask, didCompleteWithError: nil)

            let outcome: Result<(Data, HTTPURLResponse), Error>
            do {
                outcome = .success(try await pending.value)
            } catch {
                outcome = .failure(error)
            }
            let stopped = await DownloadProbeRegistry.shared.waitStopped(token, timeout: .seconds(1))
            return (outcome, stopped)
        }

        // Two separate deliveries summing to exactly the limit succeed in order.
        let chunkA = Data(repeating: 1, count: 60)
        let chunkB = Data(repeating: 2, count: 40)
        let exact = try await deliverChunks([chunkA, chunkB], limit: 100)
        let (exactBody, exactResponse) = try exact.result.get()
        #expect(exactResponse.statusCode == 200)
        #expect(exactBody == chunkA + chunkB)

        // Two separate deliveries each <= 100 bytes but summing to 110 > 100 must fail and stop the task.
        let over = try await deliverChunks([Data(repeating: 1, count: 60), Data(repeating: 2, count: 50)], limit: 100)
        #expect(throws: AnnexTransportError.responseTooLarge) { _ = try over.result.get() }
        #expect(over.stopped)
    }

    @Test func transportErrorAfterHeadersAndPartialBodyFails() async throws {
        let session = makeEfficacySession()
        defer { session.invalidateAndCancel() }

        let url = try #require(URL(string: "https://efficacy.test/fail-after-partial"))
        do {
            _ = try await AnnexBoundedDownload(maximumBytes: 100).perform(URLRequest(url: url), in: session)
            Issue.record("Expected transport error instead of partial success")
        } catch let error as URLError {
            #expect(error.code == .networkConnectionLost)
        }
    }

    // MARK: - AnnexHTTPValidation

    @Test func notFoundPromotionAppliesOnlyToHTTP404() {
        let payload = Data(#"{"code":"not_found","error":"content_unavailable"}"#.utf8)
        #expect(AnnexHTTPValidation.error(.init(status: 404, data: payload)) == .rejected(status: 404, code: "not_found"))
        #expect(AnnexHTTPValidation.error(.init(status: 500, data: payload)) == .rejected(status: 500, code: "content_unavailable"))
        #expect(AnnexHTTPValidation.error(.init(status: 409, data: payload)) == .rejected(status: 409, code: "content_unavailable"))
    }

    @Test func machineCodeSanitizationEnforcesLengthDigitsAndASCIIBoundaries() {
        let code80 = String(repeating: "a", count: 80)
        let code81 = String(repeating: "a", count: 81)
        let cases: [(code: String, expected: String?)] = [
            (code80, code80),
            (code81, nil),
            ("v2_error_503", "v2_error_503"),
            ("err_é", nil),
            ("ошибка", nil)
        ]
        for item in cases {
            let body = Data(#"{"error":"\#(item.code)"}"#.utf8)
            #expect(AnnexHTTPValidation.error(.init(status: 503, data: body)) == .rejected(status: 503, code: item.expected))
        }
    }

    @Test func rateLimitedSanitizesUnsafeMachineCodeAndPreservesRetryAfter() {
        let unsafe = Data(#"{"error":"unsafe code: drop me"}"#.utf8)
        #expect(AnnexHTTPValidation.error(.init(status: 429, data: unsafe, retryAfter: 15))
            == .rateLimited(code: nil, retryAfterSeconds: 15))

        let overlong = Data(#"{"error":"\#(String(repeating: "z", count: 81))"}"#.utf8)
        #expect(AnnexHTTPValidation.error(.init(status: 429, data: overlong, retryAfter: 7))
            == .rateLimited(code: nil, retryAfterSeconds: 7))

        let safe = Data(#"{"error":"burst_limit_2"}"#.utf8)
        #expect(AnnexHTTPValidation.error(.init(status: 429, data: safe, retryAfter: 3))
            == .rateLimited(code: "burst_limit_2", retryAfterSeconds: 3))
    }

    @Test func messageEchoingRefusedUnsafeCodeIsSuppressed() {
        let echoed = Data(#"{"error":"unsafe code: echo","message":"unsafe code: echo"}"#.utf8)
        #expect(AnnexHTTPValidation.error(.init(status: 503, data: echoed))
            == .rejected(status: 503, code: nil, message: nil))

        let distinct = Data(#"{"error":"unsafe code: echo","message":"Human readable explanation"}"#.utf8)
        #expect(AnnexHTTPValidation.error(.init(status: 503, data: distinct))
            == .rejected(status: 503, code: nil, message: "Human readable explanation"))
    }
}
