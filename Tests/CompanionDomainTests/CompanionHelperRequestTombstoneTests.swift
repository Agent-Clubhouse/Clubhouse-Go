import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

private let baseNow = Date(timeIntervalSince1970: 1_800_000_000)

private func makeAgent(_ id: String, hostID: String = "mac") -> CompanionAgent {
    .init(id: .init(hostID: hostID, projectID: "p1", agentID: id), name: id.capitalized, subtitle: "", status: .idle)
}

private func makeStart(
    _ id: String = "hstart_1",
    hostID: String = "mac",
    expiresAt: Date? = baseNow.addingTimeInterval(3600)
) -> CompanionHelperRequest {
    .init(
        id: id,
        hostID: hostID,
        projectID: "p1",
        kind: .start,
        requesterID: "planner",
        requesterName: "Planner",
        helperName: "impl-\(id)",
        requestedAt: baseNow.addingTimeInterval(-60),
        expiresAt: expiresAt,
        summary: "Wants to start \(id)",
        task: "Do work"
    )
}

private func makeDispose(
    _ id: String = "hdispose_1",
    hostID: String = "mac",
    expiresAt: Date? = nil
) -> CompanionHelperRequest {
    .init(
        id: id,
        hostID: hostID,
        projectID: "p1",
        kind: .dispose,
        requesterID: "planner",
        requesterName: "Planner",
        helperID: "docs",
        helperName: "Docs",
        requestedAt: baseNow.addingTimeInterval(-60),
        expiresAt: expiresAt,
        summary: "Planner asked to dispose docs.",
        dispose: .init()
    )
}

@MainActor private final class TombstoneRecordingService: CompanionService {
    var answers: [(id: String, approve: Bool, force: Bool)] = []
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory { .init(items: []) }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func reconnect(hostID: String) async {}
    func answerHelperRequest(_ request: CompanionHelperRequest, approve: Bool, force: Bool, clientCommandID: String) async throws {
        answers.append((request.id, approve, force))
    }
}

@MainActor private func makeHost(
    id: String = "mac",
    connection: CompanionConnection = .connected,
    epoch: String = "epoch-1",
    requests: [CompanionHelperRequest] = []
) -> CompanionHost {
    var host = CompanionHost(
        id: id,
        name: id,
        endpoint: "",
        connection: connection,
        projects: [.init(id: "p1", name: "P1", agents: [makeAgent("planner", hostID: id), makeAgent("docs", hostID: id)])]
    )
    host.canControl = true
    host.controlEpoch = epoch
    host.helperRequests = requests
    return host
}

private func snapshotHelperJSON(
    id: String,
    kind: String = "start",
    expiresAt: Date?
) -> AnnexJSON {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var object: [String: AnnexJSON] = [
        "requestId": .string(id),
        "kind": .string(kind),
        "projectId": .string("p1"),
        "requester": .object(["agentId": .string("planner"), "name": .string("Planner")]),
        "helper": .object(kind == "dispose" ? ["agentId": .string("docs"), "name": .string("Docs")] : ["agentId": .null, "name": .string("impl-\(id)")]),
        "requestedAt": .string(formatter.string(from: baseNow.addingTimeInterval(-60))),
        "expiresAt": expiresAt.map { .string(formatter.string(from: $0)) } ?? .null,
        "summary": .string("Request \(id)"),
    ]
    if kind == "dispose" {
        object["dispose"] = .object(["uncommittedFiles": .integer(0), "unpushedCommits": .integer(0), "workAtRisk": .bool(false), "canDispose": .bool(true)])
    } else {
        object["start"] = .object(["task": .string("Do work")])
    }
    return .object(object)
}

@Suite struct CompanionConsumedHelperRequestsTests {
    @Test func recordsLooksUpAndIsolatesRemovalByExactHostID() {
        var tombstones = CompanionConsumedHelperRequests()
        let macRequest = makeStart("r1", hostID: "mac")
        let prefixCollision = makeStart("r1", hostID: "mac:sub")
        let otherHost = makeStart("r1", hostID: "mini")
        #expect(tombstones.isEmpty)
        tombstones.record(macRequest, at: baseNow)
        tombstones.record(prefixCollision, at: baseNow)
        tombstones.record(otherHost, at: baseNow)
        #expect(tombstones.count == 3)
        #expect(tombstones.count(hostID: "mac") == 1)
        #expect(tombstones.count(hostID: "mac:sub") == 1)
        #expect(tombstones.contains(macRequest.requestKey))
        #expect(tombstones.contains(macRequest, at: baseNow))

        tombstones.remove(hostID: "mac")
        #expect(!tombstones.contains(macRequest.requestKey))
        #expect(tombstones.contains(prefixCollision.requestKey), "Prefix-sharing host IDs stay isolated")
        #expect(tombstones.contains(otherHost.requestKey))
        #expect(tombstones.count == 2)
    }

    @Test func prunesExpiredEntriesOnlyAfterClockSkewMargin() {
        var tombstones = CompanionConsumedHelperRequests(clockSkewMargin: 300, retention: 3600, maxPerHost: 256)
        let expiry = baseNow.addingTimeInterval(600)
        let request = makeStart("expiring", expiresAt: expiry)
        tombstones.record(request, at: baseNow)

        tombstones.prune(at: expiry)
        #expect(tombstones.contains(request.requestKey), "Still kept at exact expiry for skew margin")

        tombstones.prune(at: expiry.addingTimeInterval(299))
        #expect(tombstones.contains(request.requestKey))
        #expect(tombstones.contains(request, at: expiry.addingTimeInterval(300)) == false)

        tombstones.prune(at: expiry.addingTimeInterval(300))
        #expect(tombstones.isEmpty)

        // Already past expiry + margin on record is not stored at all.
        let ancient = makeStart("ancient", expiresAt: baseNow.addingTimeInterval(-301))
        tombstones.record(ancient, at: baseNow)
        #expect(tombstones.isEmpty)
    }

    @Test func prunesNilExpiryEntriesAfterRetentionHorizon() {
        var tombstones = CompanionConsumedHelperRequests(clockSkewMargin: 300, retention: 3600, maxPerHost: 256)
        let request = makeDispose("no-expiry", expiresAt: nil)
        tombstones.record(request, at: baseNow)

        tombstones.prune(at: baseNow.addingTimeInterval(3599))
        #expect(tombstones.contains(request.requestKey))
        #expect(tombstones.contains(request, at: baseNow.addingTimeInterval(3600)) == false)

        tombstones.prune(at: baseNow.addingTimeInterval(3600))
        #expect(tombstones.isEmpty)
    }

    @Test func duplicateRecordKeepsOriginalRecordedAtAndConservativeExpiry() {
        var tombstones = CompanionConsumedHelperRequests(clockSkewMargin: 300, retention: 3600, maxPerHost: 256)
        let earlier = makeStart("dup", expiresAt: baseNow.addingTimeInterval(600))
        let later = makeStart("dup", expiresAt: baseNow.addingTimeInterval(1200))
        tombstones.record(earlier, at: baseNow)
        tombstones.record(later, at: baseNow.addingTimeInterval(100))
        tombstones.prune(at: baseNow.addingTimeInterval(1000))
        #expect(tombstones.contains(earlier.requestKey), "Longer expiry is retained")
        tombstones.prune(at: baseNow.addingTimeInterval(1500))
        #expect(tombstones.isEmpty)

        let noExpiry = makeStart("dup-nil", expiresAt: nil)
        let withExpiry = makeStart("dup-nil", expiresAt: baseNow.addingTimeInterval(600))
        tombstones.record(noExpiry, at: baseNow)
        tombstones.record(withExpiry, at: baseNow.addingTimeInterval(2000))
        #expect(tombstones.count == 1)
        tombstones.prune(at: baseNow.addingTimeInterval(3599))
        #expect(tombstones.contains(noExpiry.requestKey), "Nil expiry keeps retention from first record")
        tombstones.prune(at: baseNow.addingTimeInterval(3600))
        #expect(tombstones.isEmpty)
    }

    @Test func enforcesHardPerHostCapEvictingOldestFirstWithoutAffectingOtherHosts() {
        var tombstones = CompanionConsumedHelperRequests(clockSkewMargin: 300, retention: 3600, maxPerHost: 256)
        let other = makeStart("other", hostID: "mini", expiresAt: baseNow.addingTimeInterval(7200))
        tombstones.record(other, at: baseNow)

        for index in 0..<400 {
            let request = makeStart("r\(index)", hostID: "mac", expiresAt: baseNow.addingTimeInterval(7200))
            tombstones.record(request, at: baseNow.addingTimeInterval(Double(index)))
        }
        #expect(tombstones.count(hostID: "mac") == 256)
        #expect(tombstones.count(hostID: "mini") == 1)
        #expect(tombstones.count == 257)
        #expect(!tombstones.contains("mac:r0"))
        #expect(!tombstones.contains("mac:r143"))
        #expect(tombstones.contains("mac:r144"))
        #expect(tombstones.contains("mac:r399"))
        #expect(tombstones.contains(other.requestKey))
    }

    @Test func capEvictionPrefersAlreadyExpiredEntriesBeforeOlderLiveEntries() {
        var tombstones = CompanionConsumedHelperRequests(clockSkewMargin: 300, retention: 3600, maxPerHost: 3)
        // Oldest entry is still live; newer entries are already expired but still inside the 300s skew margin.
        let oldestLive = makeStart("live-old", expiresAt: baseNow.addingTimeInterval(3600))
        let expiredLater = makeStart("expired-later", expiresAt: baseNow.addingTimeInterval(20))
        let expiredSoonest = makeStart("expired-soonest", expiresAt: baseNow.addingTimeInterval(10))
        tombstones.record(oldestLive, at: baseNow)
        tombstones.record(expiredLater, at: baseNow.addingTimeInterval(5))
        tombstones.record(expiredSoonest, at: baseNow.addingTimeInterval(10))

        let incoming = makeStart("live-new", expiresAt: baseNow.addingTimeInterval(3600))
        tombstones.record(incoming, at: baseNow.addingTimeInterval(30))
        #expect(tombstones.count == 3)
        #expect(tombstones.contains(oldestLive.requestKey), "Live entry must survive ahead of expired entries")
        #expect(!tombstones.contains(expiredSoonest.requestKey), "Earliest-expiring expired entry is evicted first")
        #expect(tombstones.contains(expiredLater.requestKey))
        #expect(tombstones.contains(incoming.requestKey))
    }

    @Test(arguments: [(false, true), (true, false)])
    func mixingNilAndTwentyFourHourExpiryNeverShortensRetention(requestHasExpiry: Bool, listedHasExpiry: Bool) {
        let dayExpiry = baseNow.addingTimeInterval(86_400)
        var tombstones = CompanionConsumedHelperRequests(clockSkewMargin: 300, retention: 3600, maxPerHost: 256)
        let request = makeStart("day-listed", expiresAt: requestHasExpiry ? dayExpiry : nil)
        let listed = makeStart("day-listed", expiresAt: listedHasExpiry ? dayExpiry : nil)
        tombstones.record(request, listed: listed, at: baseNow)

        // Must survive past 60m + 1s and up to dayExpiry + 299s, then prune at dayExpiry + 300s.
        tombstones.prune(at: baseNow.addingTimeInterval(3601))
        #expect(tombstones.contains(request.requestKey))
        tombstones.prune(at: dayExpiry.addingTimeInterval(299))
        #expect(tombstones.contains(request.requestKey))
        tombstones.prune(at: dayExpiry.addingTimeInterval(300))
        #expect(tombstones.isEmpty)

        // Same invariant across duplicate record calls in either order.
        tombstones.record(request, at: baseNow)
        tombstones.record(listed, at: baseNow.addingTimeInterval(100))
        tombstones.prune(at: baseNow.addingTimeInterval(3601))
        #expect(tombstones.contains(request.requestKey))
        tombstones.prune(at: dayExpiry.addingTimeInterval(299))
        #expect(tombstones.contains(request.requestKey))
        tombstones.prune(at: dayExpiry.addingTimeInterval(300))
        #expect(tombstones.isEmpty)
    }

    @Test func duplicateNilExpiryRecordDoesNotExtendRetentionPastFirstRecord() {
        var tombstones = CompanionConsumedHelperRequests(clockSkewMargin: 300, retention: 3600, maxPerHost: 256)
        let request = makeDispose("dup-nil-same", expiresAt: nil)
        tombstones.record(request, at: baseNow)
        tombstones.record(request, at: baseNow.addingTimeInterval(2000))
        tombstones.prune(at: baseNow.addingTimeInterval(3599))
        #expect(tombstones.contains(request.requestKey))
        tombstones.prune(at: baseNow.addingTimeInterval(3600))
        #expect(tombstones.isEmpty)
    }

    @Test func zeroMaxPerHostStoresNothing() {
        var tombstones = CompanionConsumedHelperRequests(maxPerHost: 0)
        tombstones.record(makeStart("r1"), at: baseNow)
        #expect(tombstones.isEmpty)
    }
}

@MainActor @Suite struct CompanionHelperRequestTombstoneStoreTests {
    @Test func prunedExpiredTombstoneStillBlocksStaleHostReportInStore() async {
        let clock = AnnexManualClock(origin: baseNow)
        let service = TombstoneRecordingService()
        let store = CompanionStore(service: service, clock: clock.clock)
        let request = makeStart("exp_1", expiresAt: baseNow.addingTimeInterval(3600))
        let staleHost = makeHost(requests: [request])
        store.apply(.hosts([staleHost]))

        await store.answer(request, approve: true)
        #expect(service.answers.count == 1)
        #expect(store.hosts[0].helperRequests.isEmpty)

        // Advance past expiresAt (3600s) + default clockSkewMargin (300s) so the tombstone prunes.
        clock.advance(by: .seconds(3900))
        store.apply(.hosts([staleHost]))

        // Raw list carrying the stale request proves the tombstone was pruned, while expiry blocks it everywhere.
        #expect(store.hosts[0].helperRequests == [request])
        #expect(store.attentionItems(now: clock.now).isEmpty)
        #expect(store.needsYouBadgeCount == 0)
        #expect(!store.canAnswer(request))
        await store.answer(request, approve: true)
        #expect(service.answers.count == 1)
    }

    @Test func consumedRequestSurvivesEmptyListReconnectAndEpochChangeWithinBound() async {
        let clock = AnnexManualClock(origin: baseNow)
        let service = TombstoneRecordingService()
        let store = CompanionStore(service: service, clock: clock.clock)
        let request = makeStart("keep_1", expiresAt: baseNow.addingTimeInterval(3600))
        let staleHost = makeHost(epoch: "epoch-1", requests: [request])
        store.apply(.hosts([staleHost]))

        await store.answer(request, approve: true)
        #expect(service.answers.count == 1)

        // Empty list, offline reconnect cycle, and desktop epoch change must not drop the tombstone (#1237).
        store.apply(.hosts([makeHost(epoch: "epoch-1", requests: [])]))
        store.apply(.hosts([makeHost(connection: .offline, epoch: "epoch-1", requests: [])]))
        store.apply(.hosts([makeHost(connection: .connecting, epoch: "epoch-2", requests: [])]))
        store.apply(.hosts([makeHost(connection: .synchronizing, epoch: "epoch-2", requests: [])]))
        clock.advance(by: .seconds(1800))
        store.apply(.hosts([makeHost(connection: .connected, epoch: "epoch-2", requests: [request])]))

        #expect(store.hosts[0].helperRequests.isEmpty)
        #expect(store.attentionItems(now: clock.now).isEmpty)
        #expect(!store.canAnswer(request))
        await store.answer(request, approve: true)
        #expect(service.answers.count == 1)
    }

    @Test func forgetClearsTombstonesOnlyForThatHost() async {
        let clock = AnnexManualClock(origin: baseNow)
        let service = TombstoneRecordingService()
        let store = CompanionStore(service: service, clock: clock.clock)
        let macRequest = makeStart("shared", hostID: "mac", expiresAt: baseNow.addingTimeInterval(3600))
        let miniRequest = makeStart("shared", hostID: "mini", expiresAt: baseNow.addingTimeInterval(3600))
        let macHost = makeHost(id: "mac", requests: [macRequest])
        let miniHost = makeHost(id: "mini", requests: [miniRequest])
        store.apply(.hosts([macHost, miniHost]))

        await store.answer(macRequest, approve: true)
        await store.answer(miniRequest, approve: true)
        #expect(service.answers.count == 2)

        store.discardUnsent(hostID: "mac")
        store.apply(.hosts([macHost, miniHost]))
        #expect(store.hosts.first { $0.id == "mac" }?.helperRequests == [macRequest])
        #expect(store.hosts.first { $0.id == "mini" }?.helperRequests.isEmpty == true)
    }

    @Test func consumingWithEarlierCopyStillProtectsLongerListedExpiry() async {
        let clock = AnnexManualClock(origin: baseNow)
        let service = TombstoneRecordingService()
        let store = CompanionStore(service: service, clock: clock.clock)
        let listed = makeStart("mismatch", expiresAt: baseNow.addingTimeInterval(1800))
        let earlierCopy = makeStart("mismatch", expiresAt: baseNow.addingTimeInterval(600))
        let staleHost = makeHost(requests: [listed])
        store.apply(.hosts([staleHost]))

        await store.answer(earlierCopy, approve: true)
        #expect(service.answers.count == 1)

        // Past earlierCopy.expiresAt + skewMargin (900s), but before listed.expiresAt (1800s).
        clock.advance(by: .seconds(1000))
        store.apply(.hosts([staleHost]))
        #expect(store.hosts[0].helperRequests.isEmpty)
        #expect(!store.canAnswer(listed))
    }

    @Test(arguments: [true, false])
    func mixingNilAndTwentyFourHourExpiryNeverShortensRetentionInStore(requestHasExpiry: Bool) async {
        let dayExpiry = baseNow.addingTimeInterval(86_400)
        let clock = AnnexManualClock(origin: baseNow)
        let service = TombstoneRecordingService()
        let store = CompanionStore(service: service, clock: clock.clock)
        let request = makeStart("day-mix", expiresAt: requestHasExpiry ? dayExpiry : nil)
        let listed = makeStart("day-mix", expiresAt: requestHasExpiry ? nil : dayExpiry)
        let staleHost = makeHost(requests: [listed])
        store.apply(.hosts([staleHost]))

        await store.answer(request, approve: true)
        #expect(service.answers.count == 1)

        // Past 60m + 1s: tombstone must still block stale host reports.
        clock.advance(by: .seconds(3601))
        store.apply(.hosts([staleHost]))
        #expect(store.hosts[0].helperRequests.isEmpty)
        #expect(!store.canAnswer(listed))

        // Still kept at dayExpiry + 299s.
        clock.advance(by: .seconds(86_400 + 299 - 3601))
        store.apply(.hosts([staleHost]))
        #expect(store.hosts[0].helperRequests.isEmpty)
        #expect(!store.canAnswer(listed))

        // Pruned at dayExpiry + 300s (and when the listed copy carries dayExpiry, expiry still blocks it).
        clock.advance(by: .seconds(1))
        store.apply(.hosts([staleHost]))
        #expect(store.hosts[0].helperRequests == [listed])
        if !requestHasExpiry {
            #expect(store.attentionItems(now: clock.now).isEmpty)
            #expect(!store.canAnswer(listed))
        }
    }
}

@MainActor @Suite struct CompanionHelperRequestTombstoneServiceTests {
    private func startHarness(clock: AnnexManualClock) async throws -> LiveServiceHarness {
        try await LiveServiceHarness.start(
            configure: { transport in
                await transport.setFeature("helperRequests", .object(["version": .integer(1)]))
                await transport.addCommands(["helper.approve", "helper.decline"])
            },
            prepare: { service in
                service.helperRequestClock = clock.clock
            }
        )
    }

    @Test func prunedTombstoneAfterExpiryStillRejectsDirectAnswerInLiveService() async throws {
        let clock = AnnexManualClock(origin: baseNow)
        let h = try await startHarness(clock: clock)
        defer { h.stop() }
        let expiry = baseNow.addingTimeInterval(600)
        let payload = snapshotHelperJSON(id: "hstart_exp", expiresAt: expiry)
        await h.transport.emit(h.snapshotEvent(["helperRequests": .array([payload])]))
        try await h.waitUntil { h.host?.helperRequests.first?.id == "hstart_exp" }
        let request = try #require(h.host?.helperRequests.first)

        await h.transport.enqueue(.completed())
        try await h.service.answerHelperRequest(request, approve: true, force: false, clientCommandID: "c1")
        try await h.waitUntil { h.host?.helperRequests.isEmpty == true }

        // Within bound: stale snapshot is filtered out and direct answer is rejected as already answered.
        clock.advance(by: .seconds(600))
        await h.transport.emit(h.snapshotEvent(["helperRequests": .array([payload])]))
        try await h.refreshCatalog()
        #expect(h.host?.helperRequests.isEmpty == true)
        #expect(await serviceErrorText {
            try await h.service.answerHelperRequest(request, approve: true, force: false, clientCommandID: "c2")
        } == "This helper request has already been answered.")
        #expect(await h.transport.executed.count == 1)

        // Past expiry + clockSkewMargin (600 + 300): tombstone is pruned on snapshot, yet expiry still rejects answering.
        clock.advance(by: .seconds(300))
        await h.transport.emit(h.snapshotEvent(["helperRequests": .array([payload])]))
        try await h.waitUntil { h.host?.helperRequests.first?.id == "hstart_exp" }
        #expect(await serviceErrorText {
            try await h.service.answerHelperRequest(request, approve: true, force: false, clientCommandID: "c3")
        } == "This helper request has expired.")
        #expect(await h.transport.executed.count == 1)
    }

    @Test func consumedNilExpiryRequestRemainsBlockedWithinRetentionAcrossEmptySnapshot() async throws {
        let clock = AnnexManualClock(origin: baseNow)
        let h = try await startHarness(clock: clock)
        defer { h.stop() }
        let payload = snapshotHelperJSON(id: "hdispose_live", kind: "dispose", expiresAt: nil)
        await h.transport.emit(h.snapshotEvent(["helperRequests": .array([payload])]))
        try await h.waitUntil { h.host?.helperRequests.first?.id == "hdispose_live" }
        let request = try #require(h.host?.helperRequests.first)

        await h.transport.enqueue(.completed())
        try await h.service.answerHelperRequest(request, approve: false, force: false, clientCommandID: "c1")
        try await h.waitUntil { h.host?.helperRequests.isEmpty == true }

        // Empty snapshot + reconnect + stale snapshot within the 60-minute retention window.
        await h.transport.emit(h.snapshotEvent(["helperRequests": .array([])]))
        await h.transport.emit(.connection(.connected))
        clock.advance(by: .seconds(1800))
        await h.transport.emit(h.snapshotEvent(["helperRequests": .array([payload])]))
        try await h.refreshCatalog()
        #expect(h.host?.helperRequests.isEmpty == true)
        #expect(await serviceErrorText {
            try await h.service.answerHelperRequest(request, approve: false, force: false, clientCommandID: "c2")
        } == "This helper request has already been answered.")
        #expect(await h.transport.executed.count == 1)
    }

    @Test func directAnswerRejectsExpiredListedRequestEvenIfCallerCopyHasNoExpiry() async throws {
        let clock = AnnexManualClock(origin: baseNow)
        let h = try await startHarness(clock: clock)
        defer { h.stop() }
        let payload = snapshotHelperJSON(id: "hstart_stale", expiresAt: baseNow.addingTimeInterval(-1))
        await h.transport.emit(h.snapshotEvent(["helperRequests": .array([payload])]))
        try await h.waitUntil { h.host?.helperRequests.first?.id == "hstart_stale" }

        let forgedCopy = makeStart("hstart_stale", hostID: LiveServiceHarness.hostID, expiresAt: nil)
        #expect(await serviceErrorText {
            try await h.service.answerHelperRequest(forgedCopy, approve: true, force: false, clientCommandID: "c1")
        } == "This helper request has expired.")
        #expect(await h.transport.executed.isEmpty)
    }

    @Test(arguments: [true, false])
    func mixingNilAndTwentyFourHourExpiryNeverShortensRetentionInLiveService(callerHasExpiry: Bool) async throws {
        let dayExpiry = baseNow.addingTimeInterval(86_400)
        let clock = AnnexManualClock(origin: baseNow)
        let h = try await startHarness(clock: clock)
        defer { h.stop() }
        let payload = snapshotHelperJSON(id: "hstart_day_mix", expiresAt: callerHasExpiry ? nil : dayExpiry)
        await h.transport.emit(h.snapshotEvent(["helperRequests": .array([payload])]))
        try await h.waitUntil { h.host?.helperRequests.first?.id == "hstart_day_mix" }
        let listed = try #require(h.host?.helperRequests.first)
        let callerCopy = makeStart("hstart_day_mix", hostID: LiveServiceHarness.hostID, expiresAt: callerHasExpiry ? dayExpiry : nil)

        await h.transport.enqueue(.completed())
        try await h.service.answerHelperRequest(callerCopy, approve: true, force: false, clientCommandID: "c1")
        try await h.waitUntil { h.host?.helperRequests.isEmpty == true }

        // Past 60m + 1s: still filtered out and rejected as already answered.
        clock.advance(by: .seconds(3601))
        await h.transport.emit(h.snapshotEvent(["helperRequests": .array([payload])]))
        try await h.refreshCatalog()
        #expect(h.host?.helperRequests.isEmpty == true)
        #expect(await serviceErrorText {
            try await h.service.answerHelperRequest(listed, approve: true, force: false, clientCommandID: "c2")
        } == "This helper request has already been answered.")
        #expect(await h.transport.executed.count == 1)

        // Still kept at dayExpiry + 299s.
        clock.advance(by: .seconds(86_400 + 299 - 3601))
        await h.transport.emit(h.snapshotEvent(["helperRequests": .array([payload])]))
        try await h.refreshCatalog()
        #expect(h.host?.helperRequests.isEmpty == true)

        // Pruned at dayExpiry + 300s.
        clock.advance(by: .seconds(1))
        await h.transport.emit(h.snapshotEvent(["helperRequests": .array([payload])]))
        try await h.waitUntil { h.host?.helperRequests.first?.id == "hstart_day_mix" }
        if !callerHasExpiry {
            #expect(await serviceErrorText {
                try await h.service.answerHelperRequest(listed, approve: true, force: false, clientCommandID: "c3")
            } == "This helper request has expired.")
        }
        #expect(await h.transport.executed.count == 1)
    }
}
