import AnnexTestSupport
import Foundation
import Security
import Testing
@testable import ClubhouseTransport

private let lockedSyncDate = "2026-11-08T10:00:00.000Z"
private let lockedSyncPhonePairing = AnnexNetworkPairing(id: "phone-pair", joinedAt: lockedSyncDate)

private func lockedMember(_ identity: AnnexClientIdentity, name: String = "Desktop", pairingID: String? = "desktop-pair",
                          joinedAt: String = lockedSyncDate, isSelf: Bool = false) throws -> AnnexNetworkMember {
    .init(fingerprint: try identity.fingerprint, publicKey: identity.pairingIdentity.publicKeyBase64, name: name,
          icon: "computer", color: "indigo", kind: "desktop", hosts: ["127.0.0.1"], port: 7432,
          certFingerprint: identity.certificateFingerprint,
          certPem: "-----BEGIN CERTIFICATE-----\n" + identity.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
          online: isSelf, isSelf: isSelf, joinedAt: joinedAt, pairingId: pairingID)
}

private func lockedSnapshot(_ members: [AnnexNetworkMember], removals: [AnnexNetworkRemoval] = []) -> AnnexNetworkSnapshot {
    .init(version: 1, joined: true, members: members, removals: removals)
}

private func lockedRemoval(_ id: String, pairingID: String? = "desktop-pair", joinedAt: String? = lockedSyncDate) -> AnnexNetworkRemoval {
    .init(fingerprint: id, removedAt: "2026-11-08T12:00:00.000Z", pairingId: pairingID, joinedAt: joinedAt)
}

private actor LockedSyncIO: AnnexIO {
    let desktop: AnnexClientIdentity
    var serverPairing = AnnexNetworkPairing(id: "desktop-pair", joinedAt: lockedSyncDate)
    /// Answers introductions with this view once it is set.
    private var view: AnnexNetworkSnapshot?
    private(set) var posts = 0
    init(_ desktop: AnnexClientIdentity) { self.desktop = desktop }
    func setView(_ value: AnnexNetworkSnapshot) { view = value }
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        if let view, request.url?.path != "/pair" {
            guard request.httpMethod == "POST" else { return .init(status: 200, data: try JSONEncoder().encode(view)) }
            posts += 1
            return .init(status: 200, data: Data(#"{"added":[],"skipped":[]}"#.utf8))
        }
        guard request.url?.path == "/pair" else { return .init(status: 404, data: Data()) }
        let body = try JSONDecoder().decode(AnnexJSON.self, from: request.httpBody!)
        var fields: [String: AnnexJSON] = [
            "token": .string("test-only"),
            "alias": .string("Desktop"),
            "publicKey": .string(desktop.pairingIdentity.publicKeyBase64),
            "fingerprint": .string(try desktop.fingerprint),
            "tlsCertificateFingerprint": .string(desktop.certificateFingerprint),
            "mobileProtocolVersion": .integer(1),
            "pairingMode": body["pairingMode"]!
        ]
        if body["network"] == .integer(1) {
            fields["network"] = .integer(1)
            fields["pairing"] = try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(lockedSyncPhonePairing))
            fields["serverPairing"] = try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(serverPairing))
        }
        return .init(status: 200, data: try JSONEncoder().encode(AnnexJSON.object(fields)))
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket { throw AnnexTransportError.disconnected }
}

private actor FaultablePairingStore: AnnexPairingStore {
    private let base = MemoryAnnexPairingStore()
    private var faultStatus: OSStatus?
    private(set) var faultHits = 0
    private(set) var removed: [String] = []
    private var gateArmed = false
    private var gated: CheckedContinuation<Void, Never>?
    private var gateEntered: CheckedContinuation<Void, Never>?
    private var gateIsHeld = false
    private var removeFaultAfter: Int?
    func setFault(_ status: OSStatus?) { faultStatus = status }
    /// Removes beyond the first `count` fail as locked, as if the device locked partway through.
    func setRemoveFault(after count: Int?) { removeFaultAfter = count }
    /// The next loadAll suspends until `openGate()`.
    func armGate() { gateArmed = true }
    func waitUntilGated() async {
        if gateIsHeld { return }
        await withCheckedContinuation { gateEntered = $0 }
    }
    func openGate() { gated?.resume(); gated = nil; gateIsHeld = false }
    private func passGate() async {
        guard gateArmed else { return }
        gateArmed = false
        gateIsHeld = true
        gateEntered?.resume(); gateEntered = nil
        await withCheckedContinuation { gated = $0 }
    }
    private func check() throws {
        if let faultStatus {
            faultHits += 1
            throw AnnexTransportError.persistenceFailed(faultStatus)
        }
    }
    func loadAll() async throws -> [AnnexSavedPairing] { await passGate(); try check(); return await base.loadAll() }
    func save(_ pairing: AnnexSavedPairing) async throws { try check(); await base.save(pairing) }
    func remove(hostID: String) async throws {
        try check()
        if let removeFaultAfter, removed.count >= removeFaultAfter {
            faultHits += 1
            throw AnnexTransportError.persistenceFailed(errSecInteractionNotAllowed)
        }
        removed.append(hostID); await base.remove(hostID: hostID)
    }
    func snapshotAll() async -> [AnnexSavedPairing] { await base.loadAll() }
}

private actor FaultableCredentialStore: AnnexCredentialStore {
    private let base = MemoryAnnexCredentialStore()
    private var failRemoveStatus: OSStatus?
    private var failSaveStatus: OSStatus?
    func setFailRemove(_ status: OSStatus?) { failRemoveStatus = status }
    func setFailSave(_ status: OSStatus?) { failSaveStatus = status }
    func credential(for hostID: String) async -> AnnexCredential? { await base.credential(for: hostID) }
    func save(_ credential: AnnexCredential, for hostID: String) async throws {
        if let failSaveStatus { throw AnnexTransportError.persistenceFailed(failSaveStatus) }
        await base.save(credential, for: hostID)
    }
    func remove(for hostID: String) async throws {
        if let failRemoveStatus { throw AnnexTransportError.persistenceFailed(failRemoveStatus) }
        await base.remove(for: hostID)
    }
}

private func makeTwoDesktopNetwork(pairings: FaultablePairingStore = FaultablePairingStore(),
                                   credentials: any AnnexCredentialStore = MemoryAnnexCredentialStore()) async throws -> (
    registry: AnnexTransportRegistry,
    pairings: FaultablePairingStore,
    a: AnnexNetworkMember,
    b: AnnexNetworkMember,
    phone: AnnexClientIdentity
) {
    let phone = try AnnexClientIdentity.ephemeral()
    let idA = try AnnexClientIdentity.ephemeral()
    let idB = try AnnexClientIdentity.ephemeral()
    let a = try lockedMember(idA, name: "Studio", isSelf: true)
    let b = try lockedMember(idB, name: "Travel", isSelf: false)
    let ioA = LockedSyncIO(idA), ioB = LockedSyncIO(idB)
    let registry = AnnexTransportRegistry(credentials: credentials, pairings: pairings, pairingIO: { host, _ in
        host.hostID == a.fingerprint ? ioA : ioB
    })
    try await registry.pair(host: a.trustedHost(), pin: "123456", alias: "Phone", clientIdentity: phone, persistence: .persistent)
    try await registry.reconcileNetwork(lockedSnapshot([a, b]), from: a.fingerprint)
    #expect(await registry.all().count == 2)
    return (registry, pairings, a, b, phone)
}

@Test func lockedPairingStoreDeferralCoalescesAndPreservesRevocationsAcrossSnapshots() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    await pairings.setFault(errSecInteractionNotAllowed)

    // Snapshot 1 revokes B while locked: deferred, no throw, persist-before-delete keeps B until unlock.
    let revokeB = lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)])
    let appliedFirst = try await registry.reconcileNetwork(revokeB, from: a.fingerprint, deferWhenLocked: true)
    #expect(!appliedFirst)
    #expect(await registry.hasDeferredNetworkSync())
    #expect(await registry.transport(for: b.fingerprint) != nil)

    // Snapshot 2 arrives from A while still locked WITHOUT repeating B's removal: coalescing must preserve S1's removal.
    let laterWithoutRemoval = lockedSnapshot([a, b], removals: [])
    let appliedSecond = try await registry.reconcileNetwork(laterWithoutRemoval, from: a.fingerprint, deferWhenLocked: true)
    #expect(!appliedSecond)
    #expect(await registry.hasDeferredNetworkSync())

    // Unlock: a single re-apply persists the journal and removes B.
    await pairings.setFault(nil)
    let reapplied = try await registry.reapplyDeferredNetworkSync()
    #expect(reapplied)
    #expect(await !registry.hasDeferredNetworkSync())
    #expect(await registry.transport(for: b.fingerprint) == nil)
    #expect(await registry.all().map(\.host.hostID) == [a.fingerprint])
    let savedA = await pairings.snapshotAll().first { $0.host.hostID == a.fingerprint }
    #expect(savedA?.network?.removals.contains(lockedRemoval(b.fingerprint)) == true)

    // Re-apply is once-only.
    #expect(try await !registry.reapplyDeferredNetworkSync())
}

@Test func deferredSyncDropsWhenSupersededByRepair() async throws {
    let (registry, pairings, a, b, phone) = try await makeTwoDesktopNetwork()
    await pairings.setFault(errSecInteractionNotAllowed)

    let revokeB = lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)])
    _ = try await registry.reconcileNetwork(revokeB, from: a.fingerprint, deferWhenLocked: true)
    #expect(await registry.hasDeferredNetworkSync())

    // Unlock and re-pair A (new pairing incarnation): old incarnation's deferred snapshot must be dropped.
    await pairings.setFault(nil)
    try await registry.pair(host: a.trustedHost(), pin: "123456", alias: "Phone", clientIdentity: phone, persistence: .persistent)
    #expect(await !registry.hasDeferredNetworkSync())
    #expect(try await !registry.reapplyDeferredNetworkSync())
    #expect(await registry.transport(for: b.fingerprint) != nil)
}

@Test func failedReapplySurfacesAndKeepsRevocationForNextTrigger() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    await pairings.setFault(errSecInteractionNotAllowed)

    let revokeB = lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)])
    _ = try await registry.reconcileNetwork(revokeB, from: a.fingerprint, deferWhenLocked: true)
    #expect(await registry.hasDeferredNetworkSync())

    // Still failing during the unlock re-apply: thrown, tried once in this call, and kept (not dropped).
    let hitsBefore = await pairings.faultHits
    await #expect(throws: AnnexTransportError.persistenceFailed(errSecInteractionNotAllowed)) {
        try await registry.reapplyDeferredNetworkSync()
    }
    #expect(await pairings.faultHits == hitsBefore + 1)
    #expect(await registry.hasDeferredNetworkSync())
    #expect(await registry.transport(for: b.fingerprint) != nil)

    // A later snapshot without the removal (still failing) keeps the union.
    await #expect(throws: AnnexTransportError.persistenceFailed(errSecInteractionNotAllowed)) {
        try await registry.reconcileNetwork(lockedSnapshot([a, b]), from: a.fingerprint)
    }

    // The next trigger applies the kept revocation exactly once.
    await pairings.setFault(nil)
    #expect(try await registry.reapplyDeferredNetworkSync())
    #expect(await registry.transport(for: b.fingerprint) == nil)
    #expect(await pairings.removed == [b.fingerprint])
    #expect(await !registry.hasDeferredNetworkSync())
    #expect(try await !registry.reapplyDeferredNetworkSync())
}

@Test func unlockedAndNonLockErrorsStillThrowImmediately() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    // Not saved yet: an unchanged view needs no store access, so it has nothing to fail (#1350).
    let changed = lockedSnapshot([a, b], removals: [lockedRemoval(String(repeating: "c", count: 64))])

    // Unlocked (deferWhenLocked: false): even -25308 throws immediately (kept only for a retry).
    await pairings.setFault(errSecInteractionNotAllowed)
    await #expect(throws: AnnexTransportError.persistenceFailed(errSecInteractionNotAllowed)) {
        try await registry.reconcileNetwork(changed, from: a.fingerprint, deferWhenLocked: false)
    }

    // Locked, but a non-lock Keychain error (errSecIO): thrown, never silent.
    await pairings.setFault(errSecIO)
    await #expect(throws: AnnexTransportError.persistenceFailed(errSecIO)) {
        try await registry.reconcileNetwork(changed, from: a.fingerprint, deferWhenLocked: true)
    }

    // A successful view clears what was kept.
    await pairings.setFault(nil)
    try await registry.reconcileNetwork(lockedSnapshot([a, b]), from: a.fingerprint)
    #expect(await !registry.hasDeferredNetworkSync())

    // Identity mismatch while locked: never deferred.
    let rogue = try AnnexClientIdentity.ephemeral()
    let alteredB = AnnexNetworkMember(
        fingerprint: b.fingerprint, publicKey: b.publicKey, name: b.name, icon: b.icon, color: b.color,
        kind: b.kind, hosts: b.hosts, port: b.port, certFingerprint: rogue.certificateFingerprint,
        certPem: "-----BEGIN CERTIFICATE-----\n" + rogue.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
        online: true, isSelf: false, joinedAt: b.joinedAt, pairingId: b.pairingId)
    await #expect(throws: AnnexTransportError.identityMismatch) {
        try await registry.reconcileNetwork(lockedSnapshot([a, alteredB]), from: a.fingerprint, deferWhenLocked: true)
    }
    #expect(await !registry.hasDeferredNetworkSync())
}

@Test func credentialStoreInteractionNotAllowedAlwaysFailsClosed() async throws {
    let credentials = FaultableCredentialStore()
    let (registry, _, a, b, _) = try await makeTwoDesktopNetwork(credentials: credentials)
    await credentials.setFailRemove(errSecInteractionNotAllowed)

    // Even when deferWhenLocked is true and the error code is -25308, a credential-store failure MUST fail closed:
    // it throws (never a silent deferral), and the revocation is kept for a retry rather than lost.
    await #expect(throws: AnnexTransportError.persistenceFailed(errSecInteractionNotAllowed)) {
        try await registry.reconcileNetwork(lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)]), from: a.fingerprint, deferWhenLocked: true)
    }
    await credentials.setFailRemove(nil)
    #expect(try await registry.reapplyDeferredNetworkSync())
    #expect(await registry.transport(for: b.fingerprint) == nil)
    #expect(await registry.all().map(\.host.hostID) == [a.fingerprint])
}

@Test func credentialSaveInteractionNotAllowedAlwaysThrowsAndKeepsTheRetry() async throws {
    let credentials = FaultableCredentialStore()
    let (registry, _, a, b, _) = try await makeTwoDesktopNetwork(credentials: credentials)
    let c = try lockedMember(AnnexClientIdentity.ephemeral(), name: "Office")
    await credentials.setFailSave(errSecInteractionNotAllowed)
    await #expect(throws: AnnexTransportError.persistenceFailed(errSecInteractionNotAllowed)) {
        try await registry.reconcileNetwork(lockedSnapshot([a, b, c]), from: a.fingerprint, deferWhenLocked: true)
    }
    #expect(await registry.transport(for: c.fingerprint) == nil)
    #expect(await registry.hasDeferredNetworkSync())

    await credentials.setFailSave(nil)
    #expect(try await registry.reapplyDeferredNetworkSync())
    #expect(await registry.transport(for: c.fingerprint) != nil)
    #expect(await !registry.hasDeferredNetworkSync())
}

private actor PhoneLock {
    private(set) var isLocked = false
    func set(_ locked: Bool) { isLocked = locked }
}

@Test(arguments: [false, true]) func lockingDuringASyncOrItsRetryKeepsItWithoutAnError(isRetry: Bool) async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    let phone = PhoneLock()
    await registry.setPhoneLockedCheck { await phone.isLocked }
    let revokeB = lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)])
    if isRetry {
        await pairings.setFault(errSecInteractionNotAllowed)
        _ = try await registry.reconcileNetwork(revokeB, from: a.fingerprint, deferWhenLocked: true)
        await pairings.setFault(nil)
    }
    // Unlocked when it starts, locked by the time it reaches the store.
    await pairings.armGate()
    let sync = Task {
        if isRetry { _ = try await registry.reapplyDeferredNetworkSync() }
        else { _ = try await registry.reconcileNetwork(revokeB, from: a.fingerprint, deferWhenLocked: false) }
    }
    await pairings.waitUntilGated()
    await phone.set(true)
    await pairings.setFault(errSecInteractionNotAllowed)
    await pairings.openGate()
    try await sync.value
    #expect(await registry.hasDeferredNetworkSync())
    #expect(await registry.transport(for: b.fingerprint) != nil)

    await pairings.setFault(nil)
    await phone.set(false)
    #expect(try await registry.reapplyDeferredNetworkSync())
    #expect(await registry.transport(for: b.fingerprint) == nil)
    #expect(await !registry.hasDeferredNetworkSync())
}

@Test func lockingWhileLeavingTheNetworkKeepsTheLeaveWithoutAnError() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    let phone = PhoneLock()
    await registry.setPhoneLockedCheck { await phone.isLocked }
    #expect(try await registry.networkPeerNotPaired(hostID: a.fingerprint))
    await pairings.armGate()
    let leaving = Task { try await registry.networkPeerNotPaired(hostID: b.fingerprint) }
    await pairings.waitUntilGated()
    await phone.set(true)
    await pairings.setFault(errSecInteractionNotAllowed)
    await pairings.openGate()
    #expect(try await !leaving.value)
    #expect(await registry.hasDeferredNetworkSync())

    await pairings.setFault(nil)
    await phone.set(false)
    #expect(try await registry.reapplyDeferredNetworkSync())
    #expect(await registry.all().isEmpty)
}

/// The phone must not vouch for a computer while a view that may remove it is still waiting to be applied.
@Test(arguments: [false, true]) func lockingDuringAnIntroductionPostsNothingUntilTheViewsAreApplied(removesNewcomer: Bool) async throws {
    let idA = try AnnexClientIdentity.ephemeral(), idB = try AnnexClientIdentity.ephemeral()
    let a = try lockedMember(idA, name: "Studio", isSelf: true), b = try lockedMember(idB, name: "Travel", isSelf: true)
    let ioA = LockedSyncIO(idA), ioB = LockedSyncIO(idB)
    let pairings = FaultablePairingStore(), phone = PhoneLock()
    let registry = AnnexTransportRegistry(credentials: MemoryAnnexCredentialStore(), pairings: pairings, pairingIO: { host, _ in
        host.hostID == a.fingerprint ? ioA : ioB
    })
    await registry.setPhoneLockedCheck { await phone.isLocked }
    try await registry.pair(host: a.trustedHost(), pin: "123456", alias: "Phone", clientIdentity: try AnnexClientIdentity.ephemeral(), persistence: .persistent)
    try await registry.pair(host: b.trustedHost(), pin: "123456", alias: "Phone", persistence: .persistent)
    // Either way there is something to save: an unchanged view needs no store access.
    let removed = removesNewcomer ? b.fingerprint : String(repeating: "c", count: 64)
    await ioA.setView(lockedSnapshot([a], removals: [lockedRemoval(removed)]))
    await ioB.setView(lockedSnapshot([b]))
    func isPending() async -> Bool? { await pairings.snapshotAll().first { $0.host.hostID == b.fingerprint }?.network?.needsIntroduction }
    #expect(await isPending() == true)

    await pairings.armGate()
    let introduction = Task { await registry.performNetworkIntroductions() }
    await pairings.waitUntilGated()
    await phone.set(true)
    await pairings.setFault(errSecInteractionNotAllowed)
    await pairings.openGate()
    _ = await introduction.value
    #expect(await ioA.posts == 0)
    #expect(await ioB.posts == 0)
    #expect(await isPending() == true)
    #expect(await registry.hasDeferredNetworkSync())

    await pairings.setFault(nil)
    await phone.set(false)
    #expect(try await registry.reapplyDeferredNetworkSync())
    await registry.performNetworkIntroductions()
    #expect(await ioA.posts == (removesNewcomer ? 0 : 1))
    #expect(await ioB.posts == (removesNewcomer ? 0 : 1))
    #expect(await isPending() == (removesNewcomer ? nil : false))
}

/// Only the pairing store counts as locked; a credential store that fails the same way is still an error.
@Test func aLockedPhoneNeverHidesACredentialStoreError() async throws {
    let credentials = FaultableCredentialStore()
    let (registry, _, a, b, _) = try await makeTwoDesktopNetwork(credentials: credentials)
    await registry.setPhoneLockedCheck { true }
    await credentials.setFailRemove(errSecInteractionNotAllowed)
    await #expect(throws: AnnexTransportError.persistenceFailed(errSecInteractionNotAllowed)) {
        try await registry.reconcileNetwork(lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)]), from: a.fingerprint)
    }
}

@Test func deferredNetworkPeerNotPairedReappliesAtUnlock() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    await pairings.setFault(errSecInteractionNotAllowed)

    #expect(try await registry.networkPeerNotPaired(hostID: a.fingerprint, deferWhenLocked: true))
    #expect(try await !registry.networkPeerNotPaired(hostID: b.fingerprint, deferWhenLocked: true))
    #expect(await registry.hasDeferredNetworkSync())
    #expect(await registry.all().count == 2)

    await pairings.setFault(nil)
    #expect(try await registry.reapplyDeferredNetworkSync())
    #expect(await registry.all().isEmpty)
    #expect(await !registry.hasDeferredNetworkSync())
}


@Test func deferredSyncOfARemovedSourceKeepsOnlyItsRevocations() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    let c = try lockedMember(AnnexClientIdentity.ephemeral(), name: "Office")
    await pairings.setFault(errSecInteractionNotAllowed)
    _ = try await registry.reconcileNetwork(lockedSnapshot([a, b, c], removals: [lockedRemoval(b.fingerprint)]), from: b.fingerprint, deferWhenLocked: true)
    #expect(await registry.hasDeferredNetworkSync())
    await pairings.setFault(nil)
    try await registry.remove(hostID: b.fingerprint)
    // B's revocations move to a desktop still in the network; its members (C) do not.
    #expect(await registry.hasDeferredNetworkSync())
    #expect(try await registry.reapplyDeferredNetworkSync())
    #expect(await registry.transport(for: b.fingerprint) == nil)
    #expect(await registry.transport(for: c.fingerprint) == nil)
    let savedA = await pairings.snapshotAll().first { $0.host.hostID == a.fingerprint }
    #expect(savedA?.network?.removals.contains(lockedRemoval(b.fingerprint)) == true)
    #expect(await !registry.hasDeferredNetworkSync())
    #expect(try await !registry.reapplyDeferredNetworkSync())
}

/// A refusal deferred while locked is stale once the same desktop answers with a view;
/// re-applying it at unlock must not leave the network.
@Test func deferredRefusalIsSupersededByLaterViewFromSameHost() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    await pairings.setFault(errSecInteractionNotAllowed)
    _ = try await registry.networkPeerNotPaired(hostID: a.fingerprint, deferWhenLocked: true)
    #expect(try await !registry.networkPeerNotPaired(hostID: b.fingerprint, deferWhenLocked: true))
    #expect(await registry.hasDeferredNetworkSync())

    await pairings.setFault(nil)
    #expect(try await registry.reconcileNetwork(lockedSnapshot([a, b]), from: b.fingerprint))
    #expect(await !registry.hasDeferredNetworkSync())
    #expect(try await !registry.reapplyDeferredNetworkSync())
    #expect(await registry.all().count == 2)
}

/// Unlock re-apply racing a new snapshot already applying: the re-apply waits, the new view absorbs the
/// deferred removals, and the revocation is applied exactly once.
@Test func reapplyRacingInFlightSnapshotAppliesRevocationOnce() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    await pairings.setFault(errSecInteractionNotAllowed)
    _ = try await registry.reconcileNetwork(lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)]), from: a.fingerprint, deferWhenLocked: true)
    await pairings.setFault(nil)

    await pairings.armGate()
    async let live = registry.reconcileNetwork(lockedSnapshot([a, b]), from: a.fingerprint)
    await pairings.waitUntilGated()
    async let reapplied = registry.reapplyDeferredNetworkSync()
    for _ in 0..<50 { await Task.yield() }
    await pairings.openGate()
    #expect(try await live)
    _ = try await reapplied
    #expect(await registry.transport(for: b.fingerprint) == nil)
    #expect(await pairings.removed == [b.fingerprint])
    #expect(await !registry.hasDeferredNetworkSync())
}

/// A new snapshot arriving while the unlock re-apply is applying is queued behind it, not lost,
/// and the drained revocation is not applied twice.
@Test func snapshotArrivingDuringReapplyIsQueuedAndRevocationAppliedOnce() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    await pairings.setFault(errSecInteractionNotAllowed)
    _ = try await registry.reconcileNetwork(lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)]), from: a.fingerprint, deferWhenLocked: true)
    await pairings.setFault(nil)

    await pairings.armGate()
    async let reapplied = registry.reapplyDeferredNetworkSync()
    await pairings.waitUntilGated()
    // Arrives mid re-apply, still carrying the removal (as a desktop's journal does).
    #expect(try await registry.reconcileNetwork(lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)]), from: a.fingerprint))
    await pairings.openGate()
    #expect(try await reapplied)
    #expect(await registry.transport(for: b.fingerprint) == nil)
    #expect(await pairings.removed == [b.fingerprint])
    #expect(await !registry.hasDeferredNetworkSync())
    #expect(try await !registry.reapplyDeferredNetworkSync())
}

/// The unlock re-apply fails while another snapshot carrying the removal is queued behind it:
/// neither the drained revocation nor the queued view may be discarded.
@Test func failingReapplyDoesNotDiscardQueuedRevocation() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    let revokeB = lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)])
    await pairings.setFault(errSecInteractionNotAllowed)
    _ = try await registry.reconcileNetwork(revokeB, from: a.fingerprint, deferWhenLocked: true)
    await pairings.setFault(nil)

    await pairings.armGate()
    async let reapplied = registry.reapplyDeferredNetworkSync()
    await pairings.waitUntilGated()
    await pairings.setFault(errSecIO)
    #expect(try await registry.reconcileNetwork(revokeB, from: a.fingerprint))
    await pairings.openGate()
    var reapplyError: AnnexTransportError?
    do { _ = try await reapplied } catch { reapplyError = error as? AnnexTransportError }
    #expect(reapplyError == .persistenceFailed(errSecIO))
    #expect(await registry.hasDeferredNetworkSync())
    #expect(await registry.transport(for: b.fingerprint) != nil)

    await pairings.setFault(nil)
    #expect(try await registry.reapplyDeferredNetworkSync())
    #expect(await registry.transport(for: b.fingerprint) == nil)
    #expect(await pairings.removed == [b.fingerprint])
}

@Test(.timeLimit(.minutes(1))) func repairDuringReapplyDiscardsTheOldPairingIncarnation() async throws {
    let (registry, pairings, a, b, phone) = try await makeTwoDesktopNetwork()
    let original = try #require(await registry.all().first { $0.host.hostID == a.fingerprint })
    await pairings.setFault(errSecInteractionNotAllowed)
    _ = try await registry.reconcileNetwork(lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)]), from: a.fingerprint, deferWhenLocked: true)
    await pairings.setFault(nil)

    await pairings.armGate()
    async let reapplied = registry.reapplyDeferredNetworkSync()
    await pairings.waitUntilGated()
    let replacement = try await registry.pair(host: a.trustedHost(), pin: "123456", alias: "Phone", clientIdentity: phone, persistence: .persistent)
    await pairings.openGate()
    _ = try await reapplied
    #expect(replacement.pairingIncarnation != original.pairingIncarnation)
    #expect(await registry.all().first { $0.host.hostID == a.fingerprint }?.transportID == replacement.transportID)
    #expect(await registry.transport(for: b.fingerprint) != nil)
    #expect(await !registry.hasDeferredNetworkSync())
    #expect(try await !registry.reapplyDeferredNetworkSync())
}

@Test(.timeLimit(.minutes(1))) func forgetDuringReapplyDoesNotRestoreTheSource() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    await pairings.setFault(errSecInteractionNotAllowed)
    _ = try await registry.reconcileNetwork(lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)]), from: a.fingerprint, deferWhenLocked: true)
    await pairings.setFault(nil)

    await pairings.armGate()
    async let reapplied = registry.reapplyDeferredNetworkSync()
    await pairings.waitUntilGated()
    try await registry.remove(hostID: a.fingerprint)
    await pairings.openGate()
    _ = try await reapplied
    #expect(await registry.transport(for: a.fingerprint) == nil)
    #expect(await pairings.snapshotAll().allSatisfy { $0.host.hostID != a.fingerprint })
    // The removed source's members are gone with it, but its revocation of B still applies.
    #expect(await registry.transport(for: b.fingerprint) == nil)
    #expect(await registry.all().isEmpty)
    #expect(await !registry.hasDeferredNetworkSync())
    #expect(try await !registry.reapplyDeferredNetworkSync())
}

@Test(.timeLimit(.minutes(1))) func routeChangeDuringReapplyKeepsTheUnappliedRevocation() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    let original = try #require(await registry.all().first { $0.host.hostID == a.fingerprint })
    await pairings.setFault(errSecInteractionNotAllowed)
    _ = try await registry.reconcileNetwork(lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)]), from: a.fingerprint, deferWhenLocked: true)
    await pairings.setFault(nil)

    await pairings.armGate()
    async let reapplied = registry.reapplyDeferredNetworkSync()
    await pairings.waitUntilGated()
    let relocated = try await registry.relocate(hostID: a.fingerprint, to: AnnexEndpoint(host: "127.0.0.2", port: 7432))
    await pairings.openGate()
    // The interrupted pass keeps the view and the same call applies it in another pass.
    #expect(try await reapplied)
    #expect(relocated.pairingIncarnation == original.pairingIncarnation)
    #expect(await registry.transport(for: b.fingerprint) == nil)
    #expect(await pairings.removed == [b.fingerprint])
    #expect(await !registry.hasDeferredNetworkSync())
    #expect(try await !registry.reapplyDeferredNetworkSync())
}

@Test(.timeLimit(.minutes(1))) func restoreDuringReapplyKeepsAndAppliesTheRevocation() async throws {
    let (registry, pairings, a, b, phone) = try await makeTwoDesktopNetwork()
    let original = try #require(await registry.all().first { $0.host.hostID == a.fingerprint })
    await pairings.setFault(errSecInteractionNotAllowed)
    _ = try await registry.reconcileNetwork(lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)]), from: a.fingerprint, deferWhenLocked: true)
    await pairings.setFault(nil)

    await pairings.armGate()
    async let reapplied = registry.reapplyDeferredNetworkSync()
    await pairings.waitUntilGated()
    // Restore replaces the registration (new incarnation) without a re-pair.
    let restored = try await registry.restore(host: a.trustedHost(), alias: "Phone", clientIdentity: phone)
    await pairings.openGate()
    _ = try await reapplied
    #expect(restored.pairingIncarnation != original.pairingIncarnation)
    #expect(await registry.transport(for: b.fingerprint) == nil)
    #expect(await pairings.removed == [b.fingerprint])
    #expect(await !registry.hasDeferredNetworkSync())
}

/// A network of `count` desktops, paired through the lowest fingerprint; returned in fingerprint order.
private func makeDesktopNetwork(count: Int, pairings: FaultablePairingStore = FaultablePairingStore()) async throws -> (
    registry: AnnexTransportRegistry, pairings: FaultablePairingStore, members: [AnnexNetworkMember]
) {
    let phone = try AnnexClientIdentity.ephemeral()
    var identities: [String: AnnexClientIdentity] = [:]
    var members: [AnnexNetworkMember] = []
    for index in 0..<count {
        let identity = try AnnexClientIdentity.ephemeral()
        let member = try lockedMember(identity, name: "Desktop \(index)")
        identities[member.fingerprint] = identity
        members.append(member)
    }
    members.sort { $0.fingerprint < $1.fingerprint }
    var ios: [String: LockedSyncIO] = [:]
    for (id, identity) in identities { ios[id] = LockedSyncIO(identity) }
    let routed = ios
    let registry = AnnexTransportRegistry(credentials: MemoryAnnexCredentialStore(), pairings: pairings, pairingIO: { host, _ in routed[host.hostID]! })
    let first = members[0]
    try await registry.pair(host: first.trustedHost(), pin: "123456", alias: "Phone", clientIdentity: phone, persistence: .persistent)
    try await registry.reconcileNetwork(lockedSnapshot(members), from: first.fingerprint)
    #expect(await registry.all().count == count)
    return (registry, pairings, members)
}

private func registeredIDs(_ registry: AnnexTransportRegistry) async -> [String] {
    await registry.all().map(\.host.hostID).sorted()
}

// Drain order: the first entry (lowest ID) removes the second entry's source. The second
// entry's own revocation must still apply. Fails on the drop-on-skip drain.
@Test func drainKeepsRevocationsOfASourceRemovedByAnEarlierEntry() async throws {
    let (registry, pairings, m) = try await makeDesktopNetwork(count: 3)
    let (x, y, z) = (m[0], m[1], m[2])
    await pairings.setFault(errSecInteractionNotAllowed)
    _ = try await registry.reconcileNetwork(lockedSnapshot([x, z], removals: [lockedRemoval(y.fingerprint)]), from: x.fingerprint, deferWhenLocked: true)
    _ = try await registry.reconcileNetwork(lockedSnapshot([x, y], removals: [lockedRemoval(z.fingerprint)]), from: y.fingerprint, deferWhenLocked: true)
    #expect(await registeredIDs(registry) == [x, y, z].map(\.fingerprint))
    await pairings.setFault(nil)

    #expect(try await registry.reapplyDeferredNetworkSync())
    #expect(await registeredIDs(registry) == [x.fingerprint])
    #expect(Set(await pairings.removed) == [y.fingerprint, z.fingerprint])
    #expect(await !registry.hasDeferredNetworkSync())
    #expect(try await !registry.reapplyDeferredNetworkSync())
}

// The opposite order: the second entry removes the first entry's source.
@Test func drainKeepsRevocationsOfASourceRemovedByALaterEntry() async throws {
    let (registry, pairings, m) = try await makeDesktopNetwork(count: 3)
    let (x, y, z) = (m[0], m[1], m[2])
    await pairings.setFault(errSecInteractionNotAllowed)
    _ = try await registry.reconcileNetwork(lockedSnapshot([x, y], removals: [lockedRemoval(z.fingerprint)]), from: x.fingerprint, deferWhenLocked: true)
    _ = try await registry.reconcileNetwork(lockedSnapshot([y, z], removals: [lockedRemoval(x.fingerprint)]), from: y.fingerprint, deferWhenLocked: true)
    await pairings.setFault(nil)

    #expect(try await registry.reapplyDeferredNetworkSync())
    #expect(await registeredIDs(registry) == [y.fingerprint])
    #expect(Set(await pairings.removed) == [x.fingerprint, z.fingerprint])
    #expect(await !registry.hasDeferredNetworkSync())
}

@Test func deferredRevocationsFromSeveralSourcesAllApply() async throws {
    let (registry, pairings, m) = try await makeDesktopNetwork(count: 4)
    let (w, x, y, z) = (m[0], m[1], m[2], m[3])
    await pairings.setFault(errSecInteractionNotAllowed)
    _ = try await registry.reconcileNetwork(lockedSnapshot([w, x, z], removals: [lockedRemoval(y.fingerprint)]), from: w.fingerprint, deferWhenLocked: true)
    _ = try await registry.reconcileNetwork(lockedSnapshot([w, x, y], removals: [lockedRemoval(z.fingerprint)]), from: x.fingerprint, deferWhenLocked: true)
    // Later views from both sources omit their removals; the union keeps them.
    _ = try await registry.reconcileNetwork(lockedSnapshot([w, x, y, z]), from: w.fingerprint, deferWhenLocked: true)
    _ = try await registry.reconcileNetwork(lockedSnapshot([w, x, y, z]), from: x.fingerprint, deferWhenLocked: true)
    #expect(await registeredIDs(registry).count == 4)
    await pairings.setFault(nil)

    #expect(try await registry.reapplyDeferredNetworkSync())
    #expect(await registeredIDs(registry) == [w.fingerprint, x.fingerprint])
    #expect(Set(await pairings.removed) == [y.fingerprint, z.fingerprint])
    #expect(await !registry.hasDeferredNetworkSync())
}

@Test func oversizedDeferredUnionIsBoundedAndKeepsKnownRevocations() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    let unknown = (0..<(AnnexTransportRegistry.maximumDeferredRemovals + 64)).map { lockedRemoval(String(format: "%064x", $0 + 1)) }
    await pairings.setFault(errSecInteractionNotAllowed)
    _ = try await registry.reconcileNetwork(lockedSnapshot([a], removals: unknown + [lockedRemoval(b.fingerprint)]), from: a.fingerprint, deferWhenLocked: true)
    #expect(await registry.deferredNetworkRemovalCount() == AnnexTransportRegistry.maximumDeferredRemovals)
    await pairings.setFault(nil)

    #expect(try await registry.reapplyDeferredNetworkSync())
    #expect(await registry.transport(for: b.fingerprint) == nil)
    #expect(await !registry.hasDeferredNetworkSync())
}

@Test func lockedLeaveInterruptedAfterRemovingTheRefusingDesktopIsKept() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    #expect(try await registry.networkPeerNotPaired(hostID: b.fingerprint, deferWhenLocked: true))
    // The leave removes one desktop, then the device locks before the second removal.
    await pairings.setRemoveFault(after: 1)
    #expect(try await !registry.networkPeerNotPaired(hostID: a.fingerprint, deferWhenLocked: true))
    #expect(await registry.all().count == 1)
    #expect(await registry.hasDeferredNetworkSync())

    await pairings.setRemoveFault(after: nil)
    #expect(try await registry.reapplyDeferredNetworkSync())
    #expect(await registry.all().isEmpty)
    #expect(await pairings.snapshotAll().isEmpty)
    #expect(await !registry.hasDeferredNetworkSync())
}

// Security-review acceptance repros (#1053): failed on the pre-fix drain.
private func secrevThreeDesktops() async throws -> (AnnexTransportRegistry, FaultablePairingStore, [AnnexNetworkMember]) {
    let phone = try AnnexClientIdentity.ephemeral()
    var ids = [try AnnexClientIdentity.ephemeral(), try AnnexClientIdentity.ephemeral(), try AnnexClientIdentity.ephemeral()]
    ids.sort { (try! $0.fingerprint) < (try! $1.fingerprint) }
    let m = try ids.enumerated().map { try lockedMember($0.element, name: "D\($0.offset)", isSelf: $0.offset == 0) }
    let ios = ids.map { LockedSyncIO($0) }
    let pairings = FaultablePairingStore()
    let registry = AnnexTransportRegistry(credentials: MemoryAnnexCredentialStore(), pairings: pairings, pairingIO: { host, _ in
        ios[m.firstIndex { $0.fingerprint == host.hostID }!]
    })
    try await registry.pair(host: m[0].trustedHost(), pin: "123456", alias: "Phone", clientIdentity: phone, persistence: .persistent)
    try await registry.reconcileNetwork(lockedSnapshot(m), from: m[0].fingerprint)
    #expect(await registry.all().count == 3)
    return (registry, pairings, m)
}

/// Control: the same two views applied live in arrival order remove both m1 and m2.
@Test func secrevControlLiveOrderRemovesBoth() async throws {
    let (registry, _, m) = try await secrevThreeDesktops()
    try await registry.reconcileNetwork(lockedSnapshot([m[0], m[1]], removals: [lockedRemoval(m[2].fingerprint)]), from: m[1].fingerprint)
    try await registry.reconcileNetwork(lockedSnapshot([m[0], m[2]], removals: [lockedRemoval(m[1].fingerprint)]), from: m[0].fingerprint)
    #expect(await registry.transport(for: m[1].fingerprint) == nil)
    #expect(await registry.transport(for: m[2].fingerprint) == nil)
}

/// P2-2: deferred while locked, drained in sorted order: m0's entry removes m1 first, m1's entry is skipped.
@Test func secrevDrainOrderLosesRemovalFromRemovedSource() async throws {
    let (registry, pairings, m) = try await secrevThreeDesktops()
    await pairings.setFault(errSecInteractionNotAllowed)
    _ = try await registry.reconcileNetwork(lockedSnapshot([m[0], m[1]], removals: [lockedRemoval(m[2].fingerprint)]), from: m[1].fingerprint, deferWhenLocked: true)
    _ = try await registry.reconcileNetwork(lockedSnapshot([m[0], m[2]], removals: [lockedRemoval(m[1].fingerprint)]), from: m[0].fingerprint, deferWhenLocked: true)
    await pairings.setFault(nil)
    _ = try await registry.reapplyDeferredNetworkSync()
    #expect(await registry.transport(for: m[1].fingerprint) == nil)
    #expect(await registry.transport(for: m[2].fingerprint) == nil, "SECREV P2-2: m1's deferred removal of m2 was lost")
}

/// P2-1: a relocate during the unlock drain bumps the revision; applyNetwork returns early and the union is cleared.
@Test func secrevRevisionInterruptedDrainLosesRevocation() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    await pairings.setFault(errSecInteractionNotAllowed)
    _ = try await registry.reconcileNetwork(lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)]), from: a.fingerprint, deferWhenLocked: true)
    await pairings.setFault(nil)
    await pairings.armGate()
    async let reapplied = registry.reapplyDeferredNetworkSync()
    await pairings.waitUntilGated()
    _ = try await registry.relocate(hostID: a.fingerprint, to: AnnexEndpoint.advertised(host: "other.tail1234.ts.net", port: 7432))
    await pairings.openGate()
    _ = try? await reapplied
    let bGone = await registry.transport(for: b.fingerprint) == nil
    let kept = await registry.hasDeferredNetworkSync()
    #expect(bGone || kept, "SECREV P2-1: revocation neither applied nor kept after an interrupted drain")
}

@Test(.timeLimit(.minutes(1))) func foldedRevocationsPreferADesktopThatCanApplyThemNow() async throws {
    let (registry, pairings, m) = try await makeDesktopNetwork(count: 3)
    let (x, y, z) = (m[0], m[1], m[2])
    await pairings.setFault(errSecInteractionNotAllowed)
    _ = try await registry.reconcileNetwork(lockedSnapshot([x, y], removals: [lockedRemoval(z.fingerprint)]), from: y.fingerprint, deferWhenLocked: true)
    await pairings.setFault(nil)

    // X (the lowest ID) is held by a relocation when Y is removed, so Y's revocation goes to Z.
    await pairings.armGate()
    async let relocated = registry.relocate(hostID: x.fingerprint, to: AnnexEndpoint(host: "127.0.0.2", port: 7432))
    await pairings.waitUntilGated()
    try await registry.remove(hostID: y.fingerprint)
    #expect(try await registry.reapplyDeferredNetworkSync())
    #expect(await registry.transport(for: z.fingerprint) == nil)
    #expect(await !registry.hasDeferredNetworkSync())
    await pairings.openGate()
    _ = try await relocated
    #expect(await registeredIDs(registry) == [x.fingerprint])
}

@Test func revocationInAViewRejectedForAPinConflictStillApplies() async throws {
    let (registry, _, m) = try await makeDesktopNetwork(count: 3)
    let (x, y, z) = (m[0], m[1], m[2])
    let rogue = try AnnexClientIdentity.ephemeral()
    let conflictingY = AnnexNetworkMember(
        fingerprint: y.fingerprint, publicKey: y.publicKey, name: y.name, icon: y.icon, color: y.color,
        kind: y.kind, hosts: y.hosts, port: y.port, certFingerprint: rogue.certificateFingerprint,
        certPem: "-----BEGIN CERTIFICATE-----\n" + rogue.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
        online: true, isSelf: false, joinedAt: y.joinedAt, pairingId: y.pairingId)
    await #expect(throws: AnnexTransportError.identityMismatch) {
        try await registry.reconcileNetwork(lockedSnapshot([x, conflictingY], removals: [lockedRemoval(z.fingerprint)]), from: x.fingerprint)
    }
    // The view's members are rejected; its revocation is kept and applies on retry.
    #expect(await registry.hasDeferredNetworkSync())
    #expect(try await registry.reapplyDeferredNetworkSync())
    #expect(await registeredIDs(registry) == [x.fingerprint, y.fingerprint])
    #expect(await !registry.hasDeferredNetworkSync())
}

// MARK: Retry handler (not in the pre-fix API)

@Test(.timeLimit(.minutes(1))) func syncKeptWhileItsHostIsBusyRetriesWhenTheHoldClears() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    let (retries, retry) = AsyncStream<Void>.makeStream()
    await registry.setDeferredNetworkRetryHandler { retry.yield() }
    var retryRequests = retries.makeAsyncIterator()
    await pairings.setFault(errSecInteractionNotAllowed)
    _ = try await registry.reconcileNetwork(lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)]), from: a.fingerprint, deferWhenLocked: true)
    await pairings.setFault(nil)

    // A relocation holds A while the unlock re-apply runs: the entry is kept, not applied or lost.
    await pairings.armGate()
    async let relocated = registry.relocate(hostID: a.fingerprint, to: AnnexEndpoint(host: "127.0.0.2", port: 7432))
    await pairings.waitUntilGated()
    #expect(try await !registry.reapplyDeferredNetworkSync())
    #expect(await registry.hasDeferredNetworkSync())
    #expect(await registry.transport(for: b.fingerprint) != nil)

    // Releasing the hold asks for a retry, which applies the revocation.
    await pairings.openGate()
    _ = try await relocated
    #expect(await retryRequests.next() != nil)
    #expect(try await registry.reapplyDeferredNetworkSync())
    #expect(await registry.transport(for: b.fingerprint) == nil)
    #expect(await !registry.hasDeferredNetworkSync())
}

@Test(.timeLimit(.minutes(1))) func liveApplyInterruptedByRelocateKeepsTheRevocationAndAsksForRetry() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    let (retries, retry) = AsyncStream<Void>.makeStream()
    await registry.setDeferredNetworkRetryHandler { retry.yield() }
    var retryRequests = retries.makeAsyncIterator()

    await pairings.armGate()
    async let applied = registry.reconcileNetwork(lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)]), from: a.fingerprint)
    await pairings.waitUntilGated()
    _ = try await registry.relocate(hostID: a.fingerprint, to: AnnexEndpoint(host: "127.0.0.2", port: 7432))
    await pairings.openGate()
    #expect(try await !applied)
    #expect(await registry.transport(for: b.fingerprint) != nil)
    #expect(await registry.hasDeferredNetworkSync())
    #expect(await retryRequests.next() != nil)

    #expect(try await registry.reapplyDeferredNetworkSync())
    #expect(await registry.transport(for: b.fingerprint) == nil)
    #expect(await !registry.hasDeferredNetworkSync())
}
