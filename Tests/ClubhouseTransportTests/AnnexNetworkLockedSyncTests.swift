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
    init(_ desktop: AnnexClientIdentity) { self.desktop = desktop }
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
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
    func setFault(_ status: OSStatus?) { faultStatus = status }
    private func check() throws {
        if let faultStatus {
            faultHits += 1
            throw AnnexTransportError.persistenceFailed(faultStatus)
        }
    }
    func loadAll() async throws -> [AnnexSavedPairing] { try check(); return await base.loadAll() }
    func save(_ pairing: AnnexSavedPairing) async throws { try check(); await base.save(pairing) }
    func remove(hostID: String) async throws { try check(); await base.remove(hostID: hostID) }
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

@Test func deferredSyncReappliesOnceAndSurfacesPersistentUnlockedFailure() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()
    await pairings.setFault(errSecInteractionNotAllowed)

    let revokeB = lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)])
    _ = try await registry.reconcileNetwork(revokeB, from: a.fingerprint, deferWhenLocked: true)
    #expect(await registry.hasDeferredNetworkSync())

    // Still failing during unlock re-apply: surfaces immediately and is NOT re-deferred.
    await #expect(throws: AnnexTransportError.persistenceFailed(errSecInteractionNotAllowed)) {
        try await registry.reapplyDeferredNetworkSync()
    }
    #expect(await !registry.hasDeferredNetworkSync())
    #expect(try await !registry.reapplyDeferredNetworkSync())
}

@Test func unlockedAndNonLockErrorsStillThrowImmediately() async throws {
    let (registry, pairings, a, b, _) = try await makeTwoDesktopNetwork()

    // Unlocked (deferWhenLocked: false): even -25308 throws immediately.
    await pairings.setFault(errSecInteractionNotAllowed)
    await #expect(throws: AnnexTransportError.persistenceFailed(errSecInteractionNotAllowed)) {
        try await registry.reconcileNetwork(lockedSnapshot([a, b]), from: a.fingerprint, deferWhenLocked: false)
    }
    #expect(await !registry.hasDeferredNetworkSync())

    // Locked background, but non-lock Keychain error (errSecIO): never deferred.
    await pairings.setFault(errSecIO)
    await #expect(throws: AnnexTransportError.persistenceFailed(errSecIO)) {
        try await registry.reconcileNetwork(lockedSnapshot([a, b]), from: a.fingerprint, deferWhenLocked: true)
    }
    #expect(await !registry.hasDeferredNetworkSync())

    // Identity mismatch while locked: never deferred.
    await pairings.setFault(nil)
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

    // Even when deferWhenLocked is true and the error code is -25308, a credential-store failure MUST fail closed.
    await #expect(throws: AnnexTransportError.persistenceFailed(errSecInteractionNotAllowed)) {
        try await registry.reconcileNetwork(lockedSnapshot([a], removals: [lockedRemoval(b.fingerprint)]), from: a.fingerprint, deferWhenLocked: true)
    }
    #expect(await !registry.hasDeferredNetworkSync())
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
