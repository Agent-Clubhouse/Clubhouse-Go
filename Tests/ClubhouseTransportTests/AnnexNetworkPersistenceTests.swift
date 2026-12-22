import AnnexTestSupport
import Foundation
import Testing
@testable import ClubhouseTransport

// Pairing-store work per network view, and the bound on the saved removal journal (#1350).

private let baseDate = "2026-11-08T10:00:00.000Z"

private func desktopMember(_ identity: AnnexClientIdentity, name: String) throws -> AnnexNetworkMember {
    .init(fingerprint: try identity.fingerprint, publicKey: identity.pairingIdentity.publicKeyBase64, name: name,
          icon: "computer", color: "indigo", kind: "desktop", hosts: ["127.0.0.1"], port: 7432,
          certFingerprint: identity.certificateFingerprint,
          certPem: "-----BEGIN CERTIFICATE-----\n" + identity.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
          online: true, isSelf: false, joinedAt: baseDate, pairingId: "desktop-pair")
}
private func view(_ members: [AnnexNetworkMember], removals: [AnnexNetworkRemoval] = []) -> AnnexNetworkSnapshot {
    .init(version: 1, joined: true, members: members, removals: removals)
}
private func ending(_ id: String, removedAt: String = "2026-11-08T12:00:00.000Z", pairingID: String? = "desktop-pair", joinedAt: String? = baseDate) -> AnnexNetworkRemoval {
    .init(fingerprint: id, removedAt: removedAt, pairingId: pairingID, joinedAt: joinedAt)
}
private func unknownID(_ index: Int) -> String { String(format: "%064x", index + 1) }
/// Increasing with `index`; every value is later than the pairing being removed.
private func time(_ index: Int, year: Int = 2026) -> String {
    String(format: "%04d-12-%02dT%02d:%02d:%02d.000Z", year, 1 + index / 86_400, index / 3_600 % 24, index / 60 % 60, index % 60)
}

private actor PairingIO: AnnexIO {
    let desktop: AnnexClientIdentity
    init(_ desktop: AnnexClientIdentity) { self.desktop = desktop }
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        guard request.url?.path == "/pair" else { return .init(status: 404, data: Data()) }
        let body = try JSONDecoder().decode(AnnexJSON.self, from: request.httpBody!)
        func pairing(_ id: String) -> AnnexJSON { .object(["id": .string(id), "joinedAt": .string(baseDate)]) }
        let fields: [String: AnnexJSON] = [
            "token": .string("test-only"), "alias": .string("Desktop"), "publicKey": .string(desktop.pairingIdentity.publicKeyBase64),
            "fingerprint": .string(try desktop.fingerprint), "tlsCertificateFingerprint": .string(desktop.certificateFingerprint),
            "mobileProtocolVersion": .integer(1), "pairingMode": body["pairingMode"]!, "network": .integer(1),
            "pairing": pairing("phone-pair"), "serverPairing": pairing("desktop-pair")
        ]
        return .init(status: 200, data: try JSONEncoder().encode(AnnexJSON.object(fields)))
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket { throw AnnexTransportError.disconnected }
}

/// Counts every access, and can fail saves or hold one before it writes.
private actor CountingPairingStore: AnnexPairingStore {
    struct Counts: Equatable { var loadAll = 0, load: [String] = [], save: [String] = [], remove: [String] = [] }
    private var records: [String: AnnexSavedPairing] = [:]
    private var counts = Counts()
    private var saveFails = false
    private var heldHost: String?
    private var held: CheckedContinuation<Void, Never>?
    private var holdWaiter: CheckedContinuation<Void, Never>?
    func takeCounts() -> Counts { defer { counts = Counts() }; return counts }
    func setSaveFails(_ value: Bool) { saveFails = value }
    func holdNextSave(of hostID: String) { heldHost = hostID }
    func waitUntilHeld() async { if held == nil { await withCheckedContinuation { holdWaiter = $0 } } }
    func releaseSave() { held?.resume(); held = nil }
    func record(_ hostID: String) -> AnnexSavedPairing? { records[hostID] }
    func all() -> [AnnexSavedPairing] { Array(records.values) }
    func put(_ pairing: AnnexSavedPairing) { records[pairing.host.hostID] = pairing }

    func loadAll() -> [AnnexSavedPairing] { counts.loadAll += 1; return Array(records.values) }
    func load(hostID: String) -> AnnexSavedPairing? { counts.load.append(hostID); return records[hostID] }
    func save(_ pairing: AnnexSavedPairing) async throws {
        counts.save.append(pairing.host.hostID)
        if saveFails { throw AnnexTransportError.persistenceFailed(-1) }
        if heldHost == pairing.host.hostID {
            heldHost = nil
            await withCheckedContinuation { held = $0; holdWaiter?.resume(); holdWaiter = nil }
        }
        records[pairing.host.hostID] = pairing
    }
    func remove(hostID: String) { counts.remove.append(hostID); records.removeValue(forKey: hostID) }
}

/// `count` desktops in fingerprint order, paired through the first; the store's counts start at zero.
private func countedNetwork(_ count: Int) async throws -> (registry: AnnexTransportRegistry, store: CountingPairingStore, members: [AnnexNetworkMember], phone: AnnexClientIdentity) {
    let phone = try AnnexClientIdentity.ephemeral()
    var ios: [String: PairingIO] = [:]
    var members: [AnnexNetworkMember] = []
    for index in 0..<count {
        let identity = try AnnexClientIdentity.ephemeral()
        let member = try desktopMember(identity, name: "Desktop \(index)")
        members.append(member); ios[member.fingerprint] = PairingIO(identity)
    }
    members.sort { $0.fingerprint < $1.fingerprint }
    let routed = ios, store = CountingPairingStore()
    let registry = AnnexTransportRegistry(credentials: MemoryAnnexCredentialStore(), pairings: store, pairingIO: { host, _ in routed[host.hostID]! })
    try await registry.pair(host: members[0].trustedHost(), pin: "123456", alias: "Phone", clientIdentity: phone, persistence: .persistent)
    try await registry.reconcileNetwork(view(members), from: members[0].fingerprint)
    #expect(await registry.all().count == count)
    _ = await store.takeCounts()
    return (registry, store, members, phone)
}

@Test func anUnchangedViewNeverTouchesThePairingStore() async throws {
    let (registry, store, members, _) = try await countedNetwork(5)
    for source in members {
        #expect(try await registry.reconcileNetwork(view(members), from: source.fingerprint))
    }
    #expect(await store.takeCounts() == .init())
}

@Test func anUnchangedViewAfterARestartNeedsOnlyTheRestoreLoad() async throws {
    let (_, store, members, _) = try await countedNetwork(3)
    let restored = AnnexTransportRegistry(pairings: store)
    #expect(try await restored.restoreSaved().count == 3)
    #expect(try await restored.reconcileNetwork(view(members), from: members[1].fingerprint))
    #expect(await store.takeCounts() == .init(loadAll: 1))
}

@Test func aChangedViewReadsAndWritesEachRecordOnce() async throws {
    let (registry, store, members, _) = try await countedNetwork(5)
    let changed = view(members, removals: [ending(unknownID(0))])
    #expect(try await registry.reconcileNetwork(changed, from: members[0].fingerprint))
    let ids = members.map(\.fingerprint)
    let counts = await store.takeCounts()
    #expect(counts.loadAll == 0)
    #expect(counts.load.sorted() == ids && counts.save.sorted() == ids)
    #expect(counts.remove.isEmpty)
    #expect(await store.all().allSatisfy { $0.network?.removals == [ending(unknownID(0))] })
    #expect(try await registry.reconcileNetwork(changed, from: members[0].fingerprint))
    #expect(await store.takeCounts() == .init())
}

@Test func aFailedSaveIsWrittenAgainByTheSameView() async throws {
    let (registry, store, members, _) = try await countedNetwork(2)
    let changed = view(members, removals: [ending(unknownID(0))])
    await store.setSaveFails(true)
    await #expect(throws: AnnexTransportError.persistenceFailed(-1)) {
        try await registry.reconcileNetwork(changed, from: members[0].fingerprint)
    }
    #expect(await store.all().allSatisfy { $0.network?.removals.isEmpty == true })
    await store.setSaveFails(false)
    #expect(try await registry.reconcileNetwork(changed, from: members[0].fingerprint))
    #expect(await store.all().allSatisfy { $0.network?.removals == [ending(unknownID(0))] })
    #expect(await store.takeCounts().loadAll == 0)
}

@Test func movingAndLearningRoutesKeepTheSavedStateKnown() async throws {
    let (registry, store, members, _) = try await countedNetwork(3)
    let id = members[1].fingerprint
    _ = try await registry.relocate(hostID: id, to: AnnexEndpoint(host: "127.0.0.2", port: 7432))
    try await registry.learnRoutes(hostID: id, [AnnexEndpoint.advertised(host: "127.0.0.1", port: 7432), AnnexEndpoint.advertised(host: "learned.tail1234.ts.net", port: 7432)])
    #expect(await store.takeCounts() == .init(load: [id, id], save: [id, id]))
    #expect(try await registry.reconcileNetwork(view(members), from: members[0].fingerprint))
    #expect(await store.takeCounts() == .init())
}

/// Which of two overlapping writes landed last is unknown, so the next view reads that record again.
@Test(.timeLimit(.minutes(1))) func aRecordWrittenByOverlappingSavesIsReadAgain() async throws {
    let (registry, store, members, _) = try await countedNetwork(2)
    let id = members[0].fingerprint
    let changed = view(members, removals: [ending(unknownID(0))])
    await store.holdNextSave(of: id)
    let saving = Task { try await registry.reconcileNetwork(changed, from: id) }
    await store.waitUntilHeld()
    _ = try await registry.relocate(hostID: id, to: AnnexEndpoint(host: "127.0.0.2", port: 7432))
    await store.releaseSave()
    #expect(try await saving.value == false)
    _ = await store.takeCounts()
    #expect(try await registry.reconcileNetwork(changed, from: id))
    #expect(await store.takeCounts().load.contains(id))
    #expect(await store.all().allSatisfy { $0.network?.removals == [ending(unknownID(0))] })
}

// MARK: Saved removal journal

@Test func theSavedJournalIsBoundedAndKeepsEveryRevocationThatStillMatters() async throws {
    let limit = AnnexNetworkRemoval.maximumSavedCount
    let (registry, store, members, _) = try await countedNetwork(3)
    let revoked = members[2].fingerprint
    // The revocation is the oldest entry; everything else is newer and about unknown computers.
    let flood = (0..<(limit + 500)).map { ending(unknownID($0), removedAt: time($0), joinedAt: time($0)) }
    let large = view(Array(members.prefix(2)), removals: flood + [ending(revoked, removedAt: baseDate)])
    #expect(try await registry.reconcileNetwork(large, from: members[0].fingerprint))
    #expect(await registry.transport(for: revoked) == nil)
    #expect(await store.record(revoked) == nil)
    let kept = Set([ending(revoked, removedAt: baseDate)] + flood.suffix(limit - 1))
    for member in members.prefix(2) {
        let journal = try #require(await store.record(member.fingerprint)?.network?.removals)
        #expect(journal.count == limit)
        #expect(Set(journal) == kept)
    }
}

@Test func anOversizedViewAppliedAgainWritesNothing() async throws {
    let (registry, store, members, _) = try await countedNetwork(3)
    let flood = (0..<(AnnexNetworkRemoval.maximumSavedCount + 200)).map { ending(unknownID($0), removedAt: time($0), joinedAt: time($0)) }
    #expect(try await registry.reconcileNetwork(view(members, removals: flood), from: members[0].fingerprint))
    _ = await store.takeCounts()
    #expect(try await registry.reconcileNetwork(view(members, removals: flood.reversed()), from: members[1].fingerprint))
    #expect(await store.takeCounts() == .init())
}

@Test func restoringAnOversizedJournalHonorsAllOfItAndSavesABoundedOne() async throws {
    let limit = AnnexNetworkRemoval.maximumSavedCount
    let (_, store, members, _) = try await countedNetwork(3)
    let revoked = members[2].fingerprint
    // As saved by a version without the bound, by a process that stopped before erasing the revoked computer.
    var first = try #require(await store.record(members[0].fingerprint))
    first.network?.removals = [ending(revoked, removedAt: baseDate)] + (0..<(limit + 100)).map { ending(unknownID($0), removedAt: time($0), joinedAt: time($0)) }
    await store.put(first)
    let restored = AnnexTransportRegistry(pairings: store)
    #expect(try await restored.restoreSaved().map(\.host.hostID).sorted() == members.prefix(2).map(\.fingerprint))
    #expect(await store.record(revoked) == nil)
    for record in await store.all() {
        #expect(record.network?.removals.count == limit)
        #expect(record.network?.removals.contains(ending(revoked, removedAt: baseDate)) == true)
    }
}

@Test func aJournalWithinTheLimitIsReturnedUnchanged() {
    let journal = [ending("b"), ending("a")]
    #expect(AnnexNetworkRemoval.retained(journal, held: [:], known: [], limit: 2) == journal)
}

@Test func retentionPrefersHeldPairingsThenEachComputersNewestThenKnownThenNewer() {
    let held = AnnexNetworkPairing(id: "held", joinedAt: baseDate)
    let endsHeld = ending("held", removedAt: time(0, year: 2020), pairingID: "held")
    // Names the held computer, but an older pairing of it.
    let olderPairing = ending("held", removedAt: time(1), pairingID: "old", joinedAt: time(0, year: 2019))
    let known = ending("known", removedAt: time(2))
    let newest = ending("other", removedAt: time(9)), second = ending("other", removedAt: time(8), pairingID: "second")
    let older = ending("another", removedAt: time(3))
    let order = [endsHeld, known, olderPairing, newest, older, second]
    for limit in 1..<order.count {
        let kept = AnnexNetworkRemoval.retained(order.reversed(), held: ["held": [held]], known: ["held", "known"], limit: limit)
        #expect(Set(kept) == Set(order.prefix(limit)), "limit \(limit)")
    }
}

@Test func retentionBreaksEqualTimesTheSameWayInAnyOrderAndEvictsAgain() {
    // One removal time throughout: a later pairing wins, then the lower fingerprint.
    let removals = (0..<40).map { ending(unknownID($0), joinedAt: $0 == 39 ? time(5) : baseDate) }
    func retained(_ input: [AnnexNetworkRemoval]) -> [AnnexNetworkRemoval] {
        AnnexNetworkRemoval.retained(AnnexNetworkRemoval.unique(input), held: [:], known: [], limit: 10)
    }
    let kept = retained(removals)
    #expect(Set(kept) == Set(removals.prefix(9) + [removals[39]]))
    #expect(retained(removals.reversed()) == kept)
    #expect(retained(kept + removals) == kept)
}

@Test func deduplicationKeepsSeparatePairingsOfOneComputer() {
    let first = ending("a", pairingID: "1"), second = ending("a", pairingID: "2")
    #expect(AnnexNetworkRemoval.unique([second, first, second, first]) == [second, first])
}

// MARK: Dates

@Test func sharedDateParsersMatchANewFormatterAndAreSafeConcurrently() async {
    let texts = [baseDate, "2026-11-08T10:00:00Z", "2026-11-08T10:00:00.5Z", "2026-11-08T10:00:00.123456Z", "2026-11-08T12:00:00+02:00",
                 "2026-11-08T12:00:00.250+02:00", "2026-11-08", "", "not a date", "2026-13-40T99:00:00Z"]
    let expected = texts.map { text -> Date? in
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
    #expect(expected.prefix(6).allSatisfy { $0 != nil })
    await withTaskGroup(of: Bool.self) { group in
        for _ in 0..<8 {
            group.addTask { (0..<50).allSatisfy { _ in texts.map(AnnexNetworkRemoval.date) == expected } }
        }
        for await matches in group { #expect(matches) }
    }
}
