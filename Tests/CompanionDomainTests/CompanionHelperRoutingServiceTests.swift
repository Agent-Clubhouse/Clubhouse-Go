import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@MainActor @Suite struct CompanionHelperRoutingServiceTests {
    private func body(_ name: String = "bare") throws -> AnnexJSON {
        try #require(ContractFixtures.json("helper-routing.json")[name]?["response"]?["body"])
    }
    private func commandCase(_ name: String, file: String) throws -> AnnexJSON {
        try #require(ContractFixtures.cases(file).first { $0["name"]?.string == name })
    }
    private func start() async throws -> LiveServiceHarness {
        let caps = try ContractFixtures.body("capabilities.json")
        let bare = try body()
        return try await LiveServiceHarness.start(configure: { transport in
            await transport.setEpoch(caps["epoch"]?.string ?? "")
            await transport.setCommands(caps["commands"].arrayValue.compactMap(\.string))
            await transport.setFeature("helperRouting", caps["helperRouting"] ?? .null)
            await transport.setFeature("helperRequests", caps["helperRequests"] ?? .null)
            await transport.setRead("helperRouting", bare)
        })
    }
    @Test func labelsAreReadOncePerRevisionAndSnapshotAndEventInvalidate() async throws {
        let initialRevision = try #require(body()["revision"]?.string)
        let h = try await start(); defer { h.stop() }
        try await h.waitUntil { h.host?.helperRoutingRevision == initialRevision }
        #expect(h.host?.helperRoutingLabels["reason"]?["preset_on_cli"] == "From the helper settings for this difficulty")
        let reads = await h.transport.readRoutes.filter { $0.name == "helperRouting" }.count
        await h.transport.emit(h.snapshotEvent(["helperRoutingRevision": .string(initialRevision)]))
        try await h.refreshCatalog()
        #expect(await h.transport.readRoutes.filter { $0.name == "helperRouting" }.count == reads)
        let event = try #require(ContractFixtures.json("helper-routing-changed.json")["frames"].arrayValue.first).decode(AnnexEnvelope.self)
        let freshRevision = try #require(event.payload?["revision"]?.string)
        #expect(freshRevision != initialRevision)
        guard case .object(var freshFields) = try body() else { Issue.record("Expected object body"); return }
        freshFields["revision"] = .string(freshRevision)
        await h.transport.setRead("helperRouting", .object(freshFields))
        await h.transport.emit(.message(event))
        try await h.waitUntil { h.host?.helperRoutingRevision == freshRevision }
        try await h.waitUntil { await h.transport.readRoutes.filter { $0.name == "helperRouting" }.count == reads + 1 }
        await h.transport.emit(h.snapshotEvent(["helperRoutingRevision": .string(freshRevision)]))
        try await h.refreshCatalog()
        #expect(await h.transport.readRoutes.filter { $0.name == "helperRouting" }.count == reads + 1)
        let changed = try body("stalePreset")
        let changedRevision = try #require(changed["revision"]?.string)
        #expect(changedRevision != freshRevision)
        await h.transport.setRead("helperRouting", changed)
        await h.transport.emit(h.snapshotEvent(["helperRoutingRevision": .string(changedRevision)]))
        try await h.waitUntil { await h.transport.readRoutes.filter { $0.name == "helperRouting" }.count == reads + 2 }
        _ = try await h.service.helperRouting(hostID: LiveServiceHarness.hostID, projectID: "profile project", agentID: "helper/id")
        let last = await h.transport.readRoutes.last
        #expect(last?.projectID == "profile project" && last?.agentID == "helper/id")
    }
    @Test func noValidMappingIsConsumedWithMessageInEitherReceiptSnapshotOrder() async throws {
        for snapshotFirst in [false, true] {
            let h = try await start(); defer { h.stop() }
            let item = try commandCase("no_valid_mapping", file: "commands/helper.approve.json")
            let receipt = try #require(item["response"]?["body"]).decode(AnnexCommandReceipt.self)
            let requestID = try #require(item["request"]?["requestId"]?.string)
            var requests = try #require(ContractFixtures.json("snapshot-helper-requests.json")["value"])
            guard case .array(var rows) = requests, case .object(var row) = try #require(rows.first) else { Issue.record("No fixture rows"); return }
            row["requestId"] = .string(requestID)
        row["expiresAt"] = .string("2099-01-01T00:00:00.000Z"); rows = [.object(row)]; requests = .array(rows)
            await h.transport.emit(h.snapshotEvent(["helperRequests": requests]))
            try await h.waitUntil { h.host?.helperRequests.first?.id == requestID }
            let request = try #require(h.host?.helperRequests.first)
            if snapshotFirst {
                await h.transport.enqueue(.heldReceipt(receipt))
                let answer = Task { await h.store.answer(request, approve: true) }
                try await h.waitUntil { await h.transport.executed.count == 1 }
                await h.transport.emit(h.snapshotEvent(["helperRequests": .array([])]))
                try await h.waitUntil { h.host?.helperRequests.isEmpty == true }
                await h.transport.releaseCommand()
                await answer.value
                #expect(h.store.notices[.helperRequestRefused] == receipt.error?.message, "The sentence survives a snapshot that removed its card")
            } else {
                await h.transport.enqueue(.receipt(receipt))
                await h.store.answer(request, approve: true)
                #expect(h.store.notices[.helperRequestRefused] == receipt.error?.message)
                await h.transport.emit(h.snapshotEvent(["helperRequests": .array([])]))
            }
            try await h.waitUntil { h.host?.helperRequests.isEmpty == true }
            await h.store.answer(request, approve: true)
            #expect(!h.store.canAnswer(request))
            #expect(await h.transport.executed.count == 1)
        }
    }
    @Test func absentCapabilityPreventsReads() async throws {
        let h = try await LiveServiceHarness.start(); defer { h.stop() }
        #expect(h.host?.helperRouting == nil)
        #expect(await serviceErrorText { _ = try await h.service.helperRouting(hostID: LiveServiceHarness.hostID) } != nil)
        #expect(await h.transport.executed.isEmpty)
        #expect(await h.transport.readRoutes.allSatisfy { $0.name != "helperRouting" })
    }
}
