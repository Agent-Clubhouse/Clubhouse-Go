import Foundation
import os
import Testing
@testable import ClubhouseTransport

// The deferred network-sync queue (#1353) on values alone: no registry, store or HTTP.

private let joined = "2026-11-08T10:00:00.000Z"
private let first = UUID(), second = UUID(), replaced = UUID()

private func removal(_ id: String, removedAt: String = joined) -> AnnexNetworkRemoval {
    AnnexNetworkRemoval(fingerprint: id, removedAt: removedAt, pairingId: "pair", joinedAt: joined)
}
/// A host's own answer always lists a member; the record itself does not matter here.
private func answer(_ removals: [AnnexNetworkRemoval] = [], name: String = "Desktop") -> AnnexNetworkSnapshot {
    let member = AnnexNetworkMember(fingerprint: "a", publicKey: nil, name: name, icon: nil, color: nil, kind: "desktop", hosts: [], port: nil,
                                    certFingerprint: "", certPem: nil, online: nil, isSelf: true, joinedAt: joined, pairingId: "pair")
    return AnnexNetworkSnapshot(version: 1, joined: true, members: [member], removals: removals)
}
private func folded(_ removals: [AnnexNetworkRemoval]) -> AnnexNetworkSnapshot { AnnexDeferredNetworkSync.removalsOnly(removals) }
private func hosts(_ incarnations: [String: UUID] = ["a": first, "b": second], networked: Set<String>? = nil, busy: Set<String> = [],
                   known: Set<String> = []) -> AnnexDeferredNetworkSync.Hosts {
    AnnexDeferredNetworkSync.Hosts(incarnations: incarnations, networked: networked ?? Set(incarnations.keys), isAuthorized: { !busy.contains($0) }, known: { known })
}

@Test func laterViewsReplaceMembersAndKeepEveryValidRemoval() {
    var deferred = AnnexDeferredNetworkSync()
    let malformed = removal("x", removedAt: "not a date")
    deferred.deferView(answer([removal("x"), malformed], name: "Old"), from: "a", incarnation: first, hosts: hosts())
    deferred.deferView(answer([removal("y"), removal("x")], name: "New"), from: "a", incarnation: first, hosts: hosts())
    #expect(deferred["a"] == .init(incarnation: first, snapshot: answer([removal("x"), removal("y")], name: "New"), refusal: false))
    // The next live view takes the deferred removals with it; the entry stays until that view is applied.
    #expect(deferred.merged(with: answer([removal("z")], name: "Live"), hostID: "a", incarnation: first)
        == answer([removal("x"), removal("y"), removal("z")], name: "Live"))
    #expect(!deferred.isEmpty)
}

@Test func aRetainedOlderSyncNeverOverridesANewerDeferredView() {
    var deferred = AnnexDeferredNetworkSync()
    deferred.deferView(answer([removal("y")], name: "New"), from: "a", incarnation: first, hosts: hosts())
    deferred.retain(hostID: "a", incarnation: first, snapshot: answer([removal("x")], name: "Old"), refusal: true, hosts: hosts())
    #expect(deferred["a"] == .init(incarnation: first, snapshot: answer([removal("x"), removal("y")], name: "New"), refusal: true))
}

@Test func onlyAnAnswerFromTheHostEndsItsRefusal() {
    var deferred = AnnexDeferredNetworkSync()
    deferred.deferRefusal(hostID: "a", incarnation: first, refusing: ["a"], hosts: hosts())
    deferred.deferView(folded([removal("x")]), from: "a", incarnation: first, hosts: hosts())
    #expect(deferred["a"]?.refusal == true)
    deferred.deferView(answer(), from: "a", incarnation: first, hosts: hosts())
    #expect(deferred["a"]?.refusal == false)
}

@Test func anInterruptedLeaveMovesToAnotherDesktopThatRefused() {
    var deferred = AnnexDeferredNetworkSync()
    deferred.deferRefusal(hostID: "a", incarnation: first, refusing: [], hosts: hosts(["b": second]))
    #expect(deferred.isEmpty)
    deferred.deferRefusal(hostID: "a", incarnation: first, refusing: ["b"], hosts: hosts(["b": second]))
    #expect(deferred["b"] == .init(incarnation: second, snapshot: nil, refusal: true))
}

@Test func aReplacedPairingKeepsOnlyRevocationsAndARepairKeepsNothing() {
    for repaired in [false, true] {
        for path in 0..<3 {
            var deferred = AnnexDeferredNetworkSync()
            deferred.deferView(answer([removal("x")], name: "Old"), from: "a", incarnation: replaced, hosts: hosts(["a": replaced]))
            if repaired {
                deferred.hostRepaired("a", replacing: replaced)
                // A view still being applied for the old pairing comes back after the re-pair.
                deferred.deferView(answer([removal("x")], name: "Old"), from: "a", incarnation: replaced, hosts: hosts())
                #expect(deferred.isEmpty)
            }
            let kept = repaired ? [] : [removal("x")]
            switch path {
            case 0:
                #expect(deferred.merged(with: answer(name: "New"), hostID: "a", incarnation: first) == answer(kept, name: "New"))
                #expect(deferred.isEmpty)
            case 1:
                deferred.deferView(answer(name: "New"), from: "a", incarnation: first, hosts: hosts())
                #expect(deferred["a"]?.snapshot == answer(kept, name: "New"))
            default:
                deferred.deferRefusal(hostID: "a", incarnation: first, refusing: [], hosts: hosts())
                #expect(deferred["a"]?.snapshot == (kept.isEmpty ? nil : folded(kept)))
            }
        }
    }
}

@Test func repairedIncarnationsAreRememberedUpToTheLimit() {
    var deferred = AnnexDeferredNetworkSync()
    let repaired = (0...AnnexDeferredNetworkSync.maximumRepairedIncarnations).map { _ in UUID() }
    for incarnation in repaired { deferred.hostRepaired("a", replacing: incarnation) }
    deferred.foldOrphanedRemovals(folded([removal("x")]), from: repaired[1], hosts: hosts())
    #expect(deferred.isEmpty)
    // Only the oldest was forgotten.
    deferred.foldOrphanedRemovals(folded([removal("x")]), from: repaired[0], hosts: hosts())
    #expect(!deferred.isEmpty)
}

@Test func orphanedRemovalsFoldOntoADesktopThatCanApplyThem() {
    let cases: [(hosts: AnnexDeferredNetworkSync.Hosts, target: String?)] = [
        (hosts(), "a"),
        (hosts(busy: ["a"]), "b"),
        (hosts(busy: ["a", "b"]), "a"),
        (hosts(networked: ["b"]), "b"),
        (hosts(networked: []), nil)
    ]
    for (held, target) in cases {
        var deferred = AnnexDeferredNetworkSync()
        deferred.deferView(answer([removal("x"), removal("bad", removedAt: "not a date")]), from: "gone", incarnation: replaced, hosts: held)
        // Its members are dropped, so folding adds no trust.
        #expect(deferred.takeEntries().mapValues(\.snapshot) == target.map { [$0: folded([removal("x")])] } ?? [:])
        #expect(deferred.retryRequested == (target != nil))
    }
}

@Test func removingAHostHandsItsRevocationsOver() {
    var deferred = AnnexDeferredNetworkSync()
    deferred.deferView(answer([removal("x")]), from: "a", incarnation: first, hosts: hosts())
    deferred.hostRemoved("a", hosts: hosts(["b": second]))
    #expect(deferred["a"] == nil && deferred["b"]?.snapshot == folded([removal("x")]))
    deferred.networkLeft()
    #expect(deferred.isEmpty)
}

@Test func clearingKeepsWhatTheAppliedViewDidNotInclude() {
    let x = removal("x"), y = removal("y")
    // (deferred removals, refusal, applied view) -> what stays
    let cases: [(deferred: [AnnexNetworkRemoval], refusal: Bool, applied: AnnexNetworkSnapshot, remaining: AnnexDeferredNetworkSync.Entry?)] = [
        ([x], false, answer([x]), nil),
        ([x], true, answer([x]), nil),
        ([x, y], true, answer([x]), .init(incarnation: first, snapshot: folded([y]), refusal: false)),
        ([x], true, folded([x]), .init(incarnation: first, snapshot: nil, refusal: true)),
        ([x, y], true, folded([x]), .init(incarnation: first, snapshot: folded([y]), refusal: true)),
        ([x], false, folded([x]), nil)
    ]
    for item in cases {
        var deferred = AnnexDeferredNetworkSync()
        deferred.retain(hostID: "a", incarnation: first, snapshot: folded(item.deferred), refusal: item.refusal, hosts: hosts())
        deferred.clear(hostID: "a", incarnation: second, applied: item.applied, hosts: hosts())
        #expect(deferred.removalCount == item.deferred.count, "another pairing's view clears nothing")
        deferred.clear(hostID: "a", incarnation: first, applied: item.applied, hosts: hosts())
        #expect(deferred["a"] == item.remaining)
        #expect(deferred.retryRequested == (item.remaining != nil))
    }
}

@Test func theDeferredUnionIsBoundedAndKeepsKnownComputersFirst() {
    var deferred = AnnexDeferredNetworkSync()
    let limit = AnnexDeferredNetworkSync.maximumRemovals
    let unknown = (0..<(limit + 10)).map { removal(String(format: "%08x", $0)) }
    deferred.deferView(answer(unknown.reversed() + [removal("KNOWN")]), from: "a", incarnation: first, hosts: hosts(known: ["known"]))
    #expect(deferred["a"]?.snapshot?.removals == [removal("KNOWN")] + unknown.prefix(limit - 1))
    #expect(deferred["a"]?.snapshot?.members.count == 1)
}

@Test func oneCallAppliesTheWholeQueueInOrder() {
    var deferred = AnnexDeferredNetworkSync()
    func queued(_ hostID: String) -> AnnexDeferredNetworkSync.QueuedView {
        AnnexDeferredNetworkSync.QueuedView(hostID: hostID, snapshot: answer(), incarnation: first, deferWhenLocked: false)
    }
    let leads = deferred.enqueue(queued("a")), joins = deferred.enqueue(queued("b"))
    #expect(leads && !joins && deferred.isSyncing)
    #expect(deferred.nextView()?.hostID == "a")
    #expect(deferred.nextView()?.hostID == "b")
    #expect(deferred.nextView() == nil)
    deferred.finishQueue()
    #expect(!deferred.isSyncing)
    let leadsAgain = deferred.enqueue(queued("c"))
    #expect(leadsAgain)
}

@Test func deferredBurstDoesNotLetRepeatedOrInvalidRemovalsEvictAValidOne() {
    var deferred = AnnexDeferredNetworkSync()
    let limit = AnnexDeferredNetworkSync.maximumRemovals
    let repeated = Array(repeating: removal("a"), count: limit)
    let invalid = (0..<limit).map { removal("b\($0)", removedAt: "invalid") }
    deferred.deferView(answer(repeated + invalid + [removal("z")]), from: "a", incarnation: first, hosts: hosts())
    #expect(deferred.removalCount == 2)
    #expect(deferred["a"]?.snapshot?.removals.last == removal("z"))
}

@Test func deferredQueueDropsRepairedViewsBeforeTheIncarnationLimit() {
    var deferred = AnnexDeferredNetworkSync()
    _ = deferred.enqueue(.init(hostID: "a", snapshot: answer([removal("old")]), incarnation: first, deferWhenLocked: true))
    _ = deferred.enqueue(.init(hostID: "b", snapshot: answer(), incarnation: second, deferWhenLocked: true))
    deferred.hostRepaired("a", replacing: first)
    for _ in 0..<AnnexDeferredNetworkSync.maximumRepairedIncarnations { deferred.hostRepaired("a", replacing: UUID()) }
    #expect(deferred.nextView()?.hostID == "b")
    #expect(deferred.nextView() == nil)
    deferred.finishQueue()
    #expect(!deferred.isSyncing)
}

@Test func retriesAskTheHandlerOnlyOutsideARunningReapply() {
    let asked = OSAllocatedUnfairLock(initialState: 0)
    var deferred = AnnexDeferredNetworkSync()
    deferred.retryHandler = { asked.withLock { $0 += 1 } }
    deferred.deferView(answer(), from: "a", incarnation: first, hosts: hosts())
    deferred.holdsCleared(["b"])
    #expect(asked.withLock { $0 } == 0)
    deferred.holdsCleared(["a"])
    #expect(asked.withLock { $0 } == 1)
    let begins = deferred.beginReapply()
    deferred.beginPass()
    let nested = deferred.beginReapply()
    #expect(begins && !nested && deferred.retryRequested, "a second call asks the first for another pass")
    deferred.requestRetry()
    #expect(asked.withLock { $0 } == 1)
    // Work left at the end asks again, unless the call failed: its caller already knows.
    deferred.endReapply(failed: true)
    #expect(asked.withLock { $0 } == 1)
    _ = deferred.beginReapply()
    deferred.endReapply(failed: false)
    #expect(asked.withLock { $0 } == 2)
}
