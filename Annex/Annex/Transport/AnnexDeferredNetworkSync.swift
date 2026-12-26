import Foundation

/// Network views and refusals waiting to be applied: the queue behind the one being applied now, and
/// those kept for a later retry because storage was unavailable or another operation held the host.
/// Values only; `AnnexTransportRegistry` owns it, passes in what it holds, and does the applying.
nonisolated struct AnnexDeferredNetworkSync: Sendable {
    /// Bounds the in-memory union of deferred removals per host (see `boundedRemovals`).
    static let maximumRemovals = 1024
    static let maximumReapplyPasses = 4
    static let maximumRepairedIncarnations = 64

    struct Entry: Sendable, Equatable {
        let incarnation: UUID
        var snapshot: AnnexNetworkSnapshot?
        var refusal: Bool
    }
    struct QueuedView: Sendable {
        let hostID: String
        let snapshot: AnnexNetworkSnapshot
        let incarnation: UUID
        let deferWhenLocked: Bool
    }
    /// What the registry holds at the moment of a call.
    struct Hosts {
        /// The pairing incarnation of every registered host.
        let incarnations: [String: UUID]
        /// Hosts with a network state.
        let networked: Set<String>
        let isAuthorized: (String) -> Bool
        /// Lowercase fingerprints this phone holds, has observed, or is; read only when over the bound.
        let known: () -> Set<String>

        /// Only the pairing incarnation a view came from may hold it.
        func holds(_ hostID: String, _ incarnation: UUID) -> Bool {
            incarnations[hostID] == incarnation && networked.contains(hostID)
        }
    }

    private var entries: [String: Entry] = [:]
    /// Pairing incarnations replaced by a re-pair; their deferred views are dropped, not folded.
    private var repairedIncarnations: [UUID] = []
    private var queue: [QueuedView] = []
    private var applyingQueue = false
    private var activeSyncs = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var reapplying = false
    private(set) var retryRequested = false
    /// Called without waiting when a deferred sync should be re-applied without waiting for the next
    /// unlock or foreground.
    var retryHandler: (@Sendable () -> Void)?

    var isEmpty: Bool { entries.isEmpty }
    var removalCount: Int { entries.values.reduce(0) { $0 + ($1.snapshot?.removals.count ?? 0) } }
    subscript(hostID: String) -> Entry? { entries[hostID] }
}

// Snapshots.
nonisolated extension AnnexDeferredNetworkSync {
    static func coalesce(previous: AnnexNetworkSnapshot?, latest: AnnexNetworkSnapshot) -> AnnexNetworkSnapshot {
        guard let previous else { return latest }
        let removals = AnnexNetworkRemoval.unique(previous.removals.filter(\.isValid) + latest.removals)
        return AnnexNetworkSnapshot(version: latest.version, joined: latest.joined, members: latest.members, removals: removals)
    }
    static func validRemovals(_ snapshot: AnnexNetworkSnapshot?) -> [AnnexNetworkRemoval] {
        AnnexNetworkRemoval.unique((snapshot?.removals ?? []).filter(\.isValid))
    }
    /// A desktop's own view always lists it; a view without members is only revocations folded
    /// locally, so it is not an answer from the host and leaves its refusal state alone.
    static func isAnswer(_ snapshot: AnnexNetworkSnapshot) -> Bool { !snapshot.members.isEmpty }
    /// Carries revocations only: no member, so it can never add or update trust.
    static func removalsOnly(_ removals: [AnnexNetworkRemoval]) -> AnnexNetworkSnapshot {
        AnnexNetworkSnapshot(version: 1, joined: true, members: [], removals: removals)
    }
}

// The queue behind the view being applied, and the syncs others wait for.
nonisolated extension AnnexDeferredNetworkSync {
    /// Returns whether the caller applies the queue; otherwise the call already doing so will.
    mutating func enqueue(_ view: QueuedView) -> Bool {
        queue.append(view)
        guard !applyingQueue else { return false }
        applyingQueue = true
        beginSync()
        return true
    }
    mutating func nextView() -> QueuedView? { queue.isEmpty ? nil : queue.removeFirst() }
    mutating func finishQueue() {
        applyingQueue = false
        queue.removeAll()
        endSync()
    }
    var isSyncing: Bool { activeSyncs > 0 }
    mutating func beginSync() { activeSyncs += 1 }
    mutating func endSync() {
        activeSyncs -= 1
        guard activeSyncs == 0 else { return }
        let resumed = waiters
        waiters.removeAll()
        for waiter in resumed { waiter.resume() }
    }
    mutating func addWaiter(_ waiter: CheckedContinuation<Void, Never>) { waiters.append(waiter) }
}

// Retries.
nonisolated extension AnnexDeferredNetworkSync {
    /// Asks for another re-apply pass: inside a running re-apply it is served by that call;
    /// otherwise the app's retry handler schedules one (it re-applies only while unlocked).
    mutating func requestRetry() {
        retryRequested = true
        guard !reapplying else { return }
        retryHandler?()
    }
    /// A sync kept because its host was busy is retried once the hold clears.
    mutating func holdsCleared(_ hostIDs: Set<String>) {
        if hostIDs.contains(where: { entries[$0] != nil }) { requestRetry() }
    }
    /// Returns false, leaving a request for another pass, when a re-apply is already running.
    mutating func beginReapply() -> Bool {
        guard !reapplying else {
            retryRequested = true
            return false
        }
        reapplying = true
        return true
    }
    mutating func beginPass() { retryRequested = false }
    /// A failed call already surfaced; its entries wait for the next unlock or foreground.
    mutating func endReapply(failed: Bool) {
        reapplying = false
        if !failed, retryRequested, !entries.isEmpty { retryHandler?() }
    }
    mutating func takeEntries() -> [String: Entry] {
        let taken = entries
        entries.removeAll()
        return taken
    }
}

// Keeping, merging and dropping entries.
nonisolated extension AnnexDeferredNetworkSync {
    /// `snapshot` with what is deferred for its host merged in.
    mutating func merged(with snapshot: AnnexNetworkSnapshot, hostID: String, incarnation: UUID) -> AnnexNetworkSnapshot {
        guard let existing = entries[hostID] else { return snapshot }
        guard existing.incarnation == incarnation else {
            // An older pairing's view: only its revocations still apply.
            entries.removeValue(forKey: hostID)
            guard !repairedIncarnations.contains(existing.incarnation) else { return snapshot }
            return Self.coalesce(previous: Self.removalsOnly(Self.validRemovals(existing.snapshot)), latest: snapshot)
        }
        return Self.coalesce(previous: existing.snapshot, latest: snapshot)
    }
    /// The applied view already included the deferred one, and the host answered, so an older
    /// deferred refusal from it is stale too. Removals deferred to this host while the view was
    /// being applied (folded from another source) were not part of it and stay for another pass.
    mutating func clear(hostID: String, incarnation: UUID, applied: AnnexNetworkSnapshot, hosts: Hosts) {
        guard var existing = entries[hostID], existing.incarnation == incarnation else { return }
        let appliedRemovals = Set(applied.removals)
        let remaining = Self.validRemovals(existing.snapshot).filter { !appliedRemovals.contains($0) }
        let isAnswer = Self.isAnswer(applied)
        guard !remaining.isEmpty || (existing.refusal && !isAnswer) else {
            entries.removeValue(forKey: hostID)
            return
        }
        existing.snapshot = remaining.isEmpty ? nil : Self.removalsOnly(remaining)
        if isAnswer { existing.refusal = false }
        set(existing, for: hostID, hosts: hosts)
        requestRetry()
    }
    /// Keeps a view that was not applied, newer than anything already deferred for its host.
    mutating func deferView(_ snapshot: AnnexNetworkSnapshot, from hostID: String, incarnation: UUID, hosts: Hosts) {
        guard hosts.holds(hostID, incarnation) else {
            foldOrphanedRemovals(snapshot, from: incarnation, hosts: hosts)
            return
        }
        if var existing = entries[hostID], existing.incarnation == incarnation {
            existing.snapshot = Self.coalesce(previous: existing.snapshot, latest: snapshot)
            // The host answered with a view after its refusal, so that refusal is stale.
            if Self.isAnswer(snapshot) { existing.refusal = false }
            set(existing, for: hostID, hosts: hosts)
        } else {
            replaceStaleEntry(hostID: hostID, incarnation: incarnation, snapshot: snapshot, refusal: false, hosts: hosts)
        }
    }
    /// Keeps a refusal whose leave was not completed. `refusing` are the hosts that have refused.
    mutating func deferRefusal(hostID: String, incarnation: UUID, refusing: Set<String>, hosts: Hosts) {
        guard hosts.holds(hostID, incarnation) else {
            // A leave interrupted after removing the refusing desktop is kept on another desktop
            // that had also refused, so the rest of the leave is retried rather than lost.
            if let other = hosts.networked.sorted().first(where: { hosts.incarnations[$0] != nil && refusing.contains($0) }),
               let otherIncarnation = hosts.incarnations[other] {
                retain(hostID: other, incarnation: otherIncarnation, snapshot: nil, refusal: true, hosts: hosts)
            }
            return
        }
        retain(hostID: hostID, incarnation: incarnation, snapshot: nil, refusal: true, hosts: hosts)
    }
    /// Keeps a sync for a later retry, older than anything already deferred for its host. A host that is
    /// momentarily busy (for example relocating) keeps it, and is retried when the hold clears.
    mutating func retain(hostID: String, incarnation: UUID, snapshot: AnnexNetworkSnapshot?, refusal: Bool, hosts: Hosts) {
        guard hosts.holds(hostID, incarnation) else {
            foldOrphanedRemovals(snapshot, from: incarnation, hosts: hosts)
            return
        }
        guard var existing = entries[hostID], existing.incarnation == incarnation else {
            replaceStaleEntry(hostID: hostID, incarnation: incarnation, snapshot: snapshot, refusal: refusal, hosts: hosts)
            return
        }
        if let snapshot {
            existing.snapshot = existing.snapshot.map { Self.coalesce(previous: snapshot, latest: $0) } ?? snapshot
        }
        existing.refusal = existing.refusal || refusal
        set(existing, for: hostID, hosts: hosts)
    }
    /// A view whose source can no longer hold it (removed, or its registration replaced without a
    /// re-pair, for example by restore) keeps its valid revocations on a desktop still in this
    /// network. Removals are self-scoped by fingerprint and pairing stamp, and members are
    /// dropped, so this adds no trust. A re-pair discards the old pairing's view. After leaving
    /// the network there is no such desktop and nothing is left to revoke.
    mutating func foldOrphanedRemovals(_ snapshot: AnnexNetworkSnapshot?, from incarnation: UUID, hosts: Hosts) {
        let removals = Self.validRemovals(snapshot)
        // Prefer a desktop that can apply them now; a busy or unapproved one keeps them until it can.
        let candidates = hosts.networked.sorted().filter { hosts.incarnations[$0] != nil }
        guard !removals.isEmpty, !repairedIncarnations.contains(incarnation),
              let target = candidates.first(where: hosts.isAuthorized) ?? candidates.first,
              let targetIncarnation = hosts.incarnations[target] else { return }
        retain(hostID: target, incarnation: targetIncarnation, snapshot: Self.removalsOnly(removals), refusal: false, hosts: hosts)
        requestRetry()
    }
    /// The host is gone (`hosts` no longer has it); its pending revocations stay with a desktop still in the network.
    mutating func hostRemoved(_ hostID: String, hosts: Hosts) {
        if let entry = entries.removeValue(forKey: hostID) { foldOrphanedRemovals(entry.snapshot, from: entry.incarnation, hosts: hosts) }
    }
    /// A deliberate re-pair supersedes everything the old pairing deferred, including views
    /// still being applied for it.
    mutating func hostRepaired(_ hostID: String, replacing incarnation: UUID?) {
        entries.removeValue(forKey: hostID)
        guard let incarnation else { return }
        // A blocked apply can outlive the bounded record of repairs below. Drop its queued successors now.
        queue.removeAll { $0.incarnation == incarnation && $0.hostID == hostID }
        repairedIncarnations.append(incarnation)
        if repairedIncarnations.count > Self.maximumRepairedIncarnations {
            repairedIncarnations.removeFirst(repairedIncarnations.count - Self.maximumRepairedIncarnations)
        }
    }
    /// The phone left the network: nothing queued or deferred applies any more.
    mutating func networkLeft() {
        queue.removeAll()
        entries.removeAll()
    }

    /// Takes over the revocations of an entry left by an older pairing of the same host, so
    /// replacing it never drops them. Members of the older view are not kept.
    private mutating func replaceStaleEntry(hostID: String, incarnation: UUID, snapshot: AnnexNetworkSnapshot?, refusal: Bool, hosts: Hosts) {
        var snapshot = snapshot
        if let stale = entries.removeValue(forKey: hostID), !repairedIncarnations.contains(stale.incarnation) {
            let removals = Self.validRemovals(stale.snapshot)
            if !removals.isEmpty {
                let older = Self.removalsOnly(removals)
                snapshot = snapshot.map { Self.coalesce(previous: older, latest: $0) } ?? older
            }
        }
        set(Entry(incarnation: incarnation, snapshot: snapshot, refusal: refusal), for: hostID, hosts: hosts)
    }
    private mutating func set(_ entry: Entry, for hostID: String, hosts: Hosts) {
        var entry = entry
        if let snapshot = entry.snapshot, snapshot.removals.count > Self.maximumRemovals {
            entry.snapshot = AnnexNetworkSnapshot(version: snapshot.version, joined: snapshot.joined, members: snapshot.members,
                                                  removals: Self.boundedRemovals(snapshot.removals, known: hosts.known()))
        }
        entries[hostID] = entry
    }
    /// Keeps the in-memory union bounded. Removals that can end a pairing this phone holds or
    /// has observed (or its own leave) are kept first; the rest fill the remaining room in a
    /// stable order. Saved journals have their own bound (`AnnexNetworkRemoval.retained`).
    private static func boundedRemovals(_ removals: [AnnexNetworkRemoval], known: Set<String>) -> [AnnexNetworkRemoval] {
        // A first deferred view hasn't been coalesced yet. Repeated or invalid entries must not cost a slot.
        let valid = AnnexNetworkRemoval.unique(removals).filter(\.isValid)
        let actionable = valid.filter { known.contains($0.fingerprint.lowercased()) }
        let rest = valid.filter { !known.contains($0.fingerprint.lowercased()) }.sorted(by: AnnexNetworkRemoval.precedes)
        return Array((actionable + rest).prefix(maximumRemovals))
    }
}
