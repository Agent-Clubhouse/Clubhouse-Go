import Foundation
import Security

// Network views and refusals on the registry's executor: `AnnexDeferredNetworkSync` holds what waits,
// `AnnexTransportRegistry.applyNetwork` applies one view.
extension AnnexTransportRegistry {
    static var maximumDeferredRemovals: Int { AnnexDeferredNetworkSync.maximumRemovals }

    /// Called (on the registry's executor, without waiting) when a deferred sync should be
    /// re-applied without waiting for the next unlock or foreground.
    public func setDeferredNetworkRetryHandler(_ handler: (@Sendable () -> Void)?) {
        deferred.retryHandler = handler
    }
    /// Asked when saving a network sync fails with -25308: the phone can lock after a sync started.
    public func setPhoneLockedCheck(_ check: @escaping @Sendable () async -> Bool) { isPhoneLocked = check }
    public func hasDeferredNetworkSync() -> Bool { !deferred.isEmpty }
    func deferredNetworkRemovalCount() -> Int { deferred.removalCount }

    /// What `deferred` needs to know about the hosts held right now.
    func deferredHosts() -> AnnexDeferredNetworkSync.Hosts {
        AnnexDeferredNetworkSync.Hosts(incarnations: registrations.mapValues(\.pairingIncarnation), networked: Set(networkStates.keys),
                                       isAuthorized: { self.networkAuthorized($0) }, known: {
            var known = Set(self.registrations.keys.map { $0.lowercased() })
            for state in self.networkStates.values { known.formUnion((state.observations ?? [:]).keys.map { $0.lowercased() }) }
            return known.union(self.phoneFingerprints().values.map { $0.lowercased() })
        })
    }
    private func waitForActiveNetworkSyncs() async {
        while deferred.isSyncing { await withCheckedContinuation { deferred.addWaiter($0) } }
    }
    private func holdsNetworkHost(_ hostID: String, _ incarnation: UUID) -> Bool {
        registrations[hostID]?.pairingIncarnation == incarnation && networkStates[hostID] != nil
    }

    /// Only views delivered through an authenticated, pinned network host can add
    /// trust. A stale view can never undo a saved removal, including after restart.
    /// When `deferWhenLocked` is true, or the phone has locked since, a pairing-store `errSecInteractionNotAllowed` (-25308)
    /// is coalesced per host/pairing-incarnation (preserving all valid removals) and deferred
    /// for a re-apply on unlock/foreground. Any other storage failure is thrown, and the view is
    /// still kept for that retry. An apply interrupted by another registry operation is kept
    /// and retried too. Returns `false` when skipped, deferred or interrupted.
    @discardableResult
    public func reconcileNetwork(_ snapshot: AnnexNetworkSnapshot, from hostID: String, deferWhenLocked: Bool = false) async throws -> Bool {
        guard snapshot.version == 1, snapshot.joined,
              let incarnation = registrations[hostID]?.pairingIncarnation,
              networkStates[hostID] != nil, networkAuthorized(hostID) else { return false }
        // It answered, so a pending introduction with it is worth trying now.
        introducer.clearDelay(hostID)
        guard deferred.enqueue(AnnexDeferredNetworkSync.QueuedView(hostID: hostID, snapshot: snapshot, incarnation: incarnation, deferWhenLocked: deferWhenLocked)) else { return true }
        defer { deferred.finishQueue() }
        var anyApplied = false
        var firstError: Error?
        // Every queued view is applied or kept; one failure never discards the views queued behind it.
        while let item = deferred.nextView() {
            guard holdsNetworkHost(item.hostID, item.incarnation) else {
                deferred.foldOrphanedRemovals(item.snapshot, from: item.incarnation, hosts: deferredHosts())
                continue
            }
            guard networkAuthorized(item.hostID) else {
                if deferred[item.hostID] != nil || !item.snapshot.removals.isEmpty {
                    deferred.deferView(item.snapshot, from: item.hostID, incarnation: item.incarnation, hosts: deferredHosts())
                }
                continue
            }
            let effective = deferred.merged(with: item.snapshot, hostID: item.hostID, incarnation: item.incarnation)
            let applyRevision = revision
            do {
                if try await applyNetwork(effective, from: item.hostID, deferWhenLocked: true) {
                    deferred.clear(hostID: item.hostID, incarnation: item.incarnation, applied: effective, hosts: deferredHosts())
                    anyApplied = true
                } else {
                    // Interrupted (another operation changed the registry) or not authorized:
                    // keep the whole view, including any earlier deferred one. An interruption
                    // is retried now; anything else waits for the next trigger.
                    deferred.deferView(effective, from: item.hostID, incarnation: item.incarnation, hosts: deferredHosts())
                    if revision != applyRevision { deferred.requestRetry() }
                }
            } catch is LockedPairingStoreError {
                deferred.deferView(effective, from: item.hostID, incarnation: item.incarnation, hosts: deferredHosts())
                let error = await lockedStoreError(deferWhenLocked: item.deferWhenLocked)
                if firstError == nil { firstError = error }
            } catch {
                if Self.isStorageFailure(error) {
                    deferred.deferView(effective, from: item.hostID, incarnation: item.incarnation, hosts: deferredHosts())
                } else {
                    // The view is rejected (for example a member's pin conflicts), but its
                    // revocations, and any deferred or folded ones merged into it, still apply.
                    // Without members the retry cannot fail the same way.
                    let removals = AnnexDeferredNetworkSync.validRemovals(effective)
                    if !removals.isEmpty {
                        deferred.retain(hostID: item.hostID, incarnation: item.incarnation, snapshot: AnnexDeferredNetworkSync.removalsOnly(removals),
                                        refusal: false, hosts: deferredHosts())
                        deferred.requestRetry()
                    }
                }
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
        return anyApplied
    }

    /// Re-applies deferred network syncs after protected data becomes available or the app returns
    /// to the foreground. Each entry is applied exclusively. A storage failure keeps the entry for
    /// the next trigger and is thrown; it is never retried inside the same call. An entry kept
    /// because its apply was interrupted, or revocations folded from a source that was removed or
    /// replaced meanwhile, are served by another pass in the same call (bounded); anything still
    /// left asks the retry handler. A busy host keeps its entry until its hold clears.
    /// Also returns `true` once after a background introduction applied a view, so the app syncs its hosts.
    @discardableResult
    public func reapplyDeferredNetworkSync() async throws -> Bool {
        await waitForActiveNetworkSyncs()
        guard deferred.beginReapply() else { return false }
        var failed = true
        defer { deferred.endReapply(failed: failed) }
        var processedAny = false
        var rejected: Error?
        for _ in 0..<AnnexDeferredNetworkSync.maximumReapplyPasses {
            deferred.beginPass()
            await waitForActiveNetworkSyncs()
            guard !deferred.isEmpty else { break }
            do {
                if try await reapplyDeferredNetworkPass() { processedAny = true }
            } catch {
                // A storage failure keeps its entries for the next trigger. A rejected view kept
                // only its revocations, which the next pass can still apply.
                if Self.isStorageFailure(error) { throw error }
                processedAny = true
                if rejected == nil { rejected = error }
            }
            guard deferred.retryRequested else { break }
        }
        if let rejected { throw rejected }
        failed = false
        if introducer.takeAppliedViews() { processedAny = true }
        return processedAny
    }
    private func reapplyDeferredNetworkPass() async throws -> Bool {
        let pending = deferred.takeEntries()
        var processedAny = false
        var firstError: Error?
        for hostID in pending.keys.sorted() {
            guard let entry = pending[hostID] else { continue }
            // Lead the sync so this entry is never queued behind, and discarded with, another one.
            await waitForActiveNetworkSyncs()
            guard holdsNetworkHost(hostID, entry.incarnation) else {
                // Removed (possibly by an earlier entry in this pass) or replaced: its members no
                // longer apply, but its revocations do.
                deferred.foldOrphanedRemovals(entry.snapshot, from: entry.incarnation, hosts: deferredHosts())
                continue
            }
            guard networkAuthorized(hostID) else {
                deferred.retain(hostID: hostID, incarnation: entry.incarnation, snapshot: entry.snapshot, refusal: entry.refusal, hosts: deferredHosts())
                continue
            }
            processedAny = true
            if let snapshot = entry.snapshot {
                do { _ = try await reconcileNetwork(snapshot, from: hostID, deferWhenLocked: false) }
                catch { firstError = Self.surfaced(firstError, error) }
            }
            if entry.refusal {
                await waitForActiveNetworkSyncs()
                guard holdsNetworkHost(hostID, entry.incarnation) else { continue }
                guard networkAuthorized(hostID) else {
                    deferred.retain(hostID: hostID, incarnation: entry.incarnation, snapshot: nil, refusal: true, hosts: deferredHosts())
                    continue
                }
                do { _ = try await networkPeerNotPaired(hostID: hostID, deferWhenLocked: false) }
                catch { firstError = Self.surfaced(firstError, error) }
            }
        }
        if let firstError { throw firstError }
        return processedAny
    }
    /// The first error, except that a storage failure wins so the call stops for the next trigger.
    private static func surfaced(_ current: Error?, _ error: Error) -> Error {
        guard let current else { return error }
        return isStorageFailure(error) && !isStorageFailure(current) ? error : current
    }
    /// Locked pairing store, or any storage failure: the sync is kept so its removals are not lost.
    private static func isStorageFailure(_ error: Error) -> Bool {
        if error is LockedPairingStoreError { return true }
        if case AnnexTransportError.persistenceFailed = error { return true }
        return false
    }

    /// A refusal is conclusive only when every network desktop refuses. An
    /// unreachable/offline desktop is never counted as a refusal.
    @discardableResult
    public func networkPeerNotPaired(hostID: String, deferWhenLocked: Bool = false) async throws -> Bool {
        // Pending, unapproved or busy desktops neither refuse nor hold the network open.
        guard let incarnation = registrations[hostID]?.pairingIncarnation,
              networkStates[hostID] != nil, networkAuthorized(hostID) else { return false }
        deferred.beginSync()
        defer { deferred.endSync() }
        networkRefusals.insert(hostID)
        let members = networkStates.keys.filter(approvedNetworkHost)
        // Leave only when no approved desktop is held by another operation; a later refusal retries.
        guard Set(members).isSubset(of: networkRefusals), members.allSatisfy(networkAuthorized) else { return true }
        do {
            try await forgetNetwork(deferWhenLocked: true)
            return true
        } catch {
            // Kept so the leave is retried rather than lost; surfaced unless the store was only locked.
            if Self.isStorageFailure(error) {
                deferred.deferRefusal(hostID: hostID, incarnation: incarnation, refusing: networkRefusals, hosts: deferredHosts())
            }
            guard error is LockedPairingStoreError else { throw error }
            if let error = await lockedStoreError(deferWhenLocked: deferWhenLocked) { throw error }
            return false
        }
    }
    /// The error to show for a locked pairing store: none if the phone was locked when the sync arrived or is now.
    private func lockedStoreError(deferWhenLocked: Bool) async -> AnnexTransportError? {
        if deferWhenLocked { return nil }
        return await isPhoneLocked() ? nil : .persistenceFailed(errSecInteractionNotAllowed)
    }

    func forgetNetwork(deferWhenLocked: Bool) async throws {
        revision = UUID()
        // A pairing waiting for confirmation that joins this network is cancelled; one
        // already confirmed keeps its desktop pairing without the network.
        // Every change to pendingPairings happens here without suspending; transports close afterwards.
        let pairingsLeft = networkStates.values.map(\.pairing)
        var dropped: [any AnnexTransporting] = []
        for (id, pending) in pendingPairings {
            guard let network = pending.network, pairingsLeft.contains(network.pairing) || network.needsIntroduction else { continue }
            if pending.confirmation?.cancel() != false {
                pendingPairings.removeValue(forKey: id)
                dropped.append(pending.registration.transport)
            } else {
                var stripped = pending
                stripped.network = nil
                stripped.record?.network = nil
                stripped.registration.contentPermissionScope = nil
                pendingPairings[id] = stripped
            }
        }
        for transport in dropped { await transport.disconnect() }
        // Persist a local leave marker first, so interruption partway through
        // erasing several saved records cannot restore the rest on launch.
        for id in Array(networkStates.keys) {
            guard networkStates[id] != nil, let identity = identities[id] else { continue }
            let phone = try identity.fingerprint
            try await commitNetworkState(for: id, deferWhenLocked: deferWhenLocked) {
                $0.removals = AnnexNetworkReconciler.leavingRemovals($0, hostID: id, phone: phone)
            }
        }
        for id in Array(networkStates.keys) { try await removeRegistration(hostID: id, deferWhenLocked: deferWhenLocked) }
        deferred.networkLeft()
    }

    /// An approved registration, regardless of whether it is momentarily busy.
    private func approvedNetworkHost(_ hostID: String) -> Bool {
        guard let registration = registrations[hostID] else { return false }
        guard let decisionID = registration.invitationID else { return true }
        return registration.invitationApproved && invitationConfirmations[hostID]?.id == decisionID
    }
}
