import Foundation
import Testing
@testable import CompanionDomain
@testable import ClubhouseTransport

@Suite @MainActor struct CompanionGroupCreateServiceTests {
    private var request: AnnexGroupCreate { .init(name: "Phone planning", projectID: "project") }
    private func result() -> AnnexJSON {
        .object(["version": .integer(1), "groupProjectId": .string("created"), "name": .string("Phone planning"),
            "scope": .object(["level": .string("project"), "projectId": .string("project"), "reach": .string("local")])])
    }
    private func harness() async throws -> LiveServiceHarness {
        let caps = try ContractFixtures.body("capabilities.json")
        return try await LiveServiceHarness.start { transport in
            await transport.setCapability("groupCreate", caps["groupCreate"] ?? .null)
            await transport.setCapability("commandReceipts", caps["commandReceipts"] ?? .null)
            await transport.addCommands(["group.create"])
        }
    }

    @Test func openingTheGroupCatalogNeverCreatesAGroup() async throws {
        let h = try await harness(); defer { h.stop() }
        #expect(h.host?.canCreateGroups == true)
        #expect(await h.transport.executed.isEmpty)
    }

    @Test func aLostGroupCreateReplyUsesOnlyItsOriginalReceipt() async throws {
        let h = try await harness(); defer { h.stop() }
        await h.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: "create")))
        await #expect(throws: CompanionServiceError.self) { try await h.service.createGroup(request, hostID: LiveServiceHarness.hostID, clientCommandID: "create") }
        await h.transport.enqueueRecovery(.completed(result()))
        let created = try await h.service.checkGroupCreate(hostID: LiveServiceHarness.hostID, clientCommandID: "create")
        #expect(created.groupID == "created" && created.name == "Phone planning")
        #expect(await h.transport.executed.count == 1)
        #expect(await h.transport.recovered.map(\.commandID) == ["create"])
    }

    @Test func aPendingCreateBlocksAnotherSaveAndNeverChangesTheOriginalIntent() async throws {
        let h = try await harness(); defer { h.stop() }
        await h.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: "original")))
        await #expect(throws: CompanionServiceError.self) { try await h.service.createGroup(request, hostID: LiveServiceHarness.hostID, clientCommandID: "original") }
        for id in ["another", "original"] {
            await #expect(throws: CompanionServiceError.self) {
                try await h.service.createGroup(.init(name: "Other"), hostID: LiveServiceHarness.hostID, clientCommandID: id)
            }
        }
        #expect(await h.transport.executed.count == 1)
        #expect(await h.transport.recovered.isEmpty)
    }

    @Test func anUnknownProjectCannotBecomeAnArbitraryCreateScope() async throws {
        let h = try await harness(); defer { h.stop() }
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.createGroup(.init(name: "Group", projectID: "not-registered"), hostID: LiveServiceHarness.hostID, clientCommandID: "bad")
        }
        #expect(await h.transport.executed.isEmpty)
    }

    @Test func aMismatchedOrMalformedCreateResultNeverConfirmsCreation() async throws {
        for damaged in [AnnexJSON.object([:]), .object(["version": .integer(1), "groupProjectId": .string("created"), "name": .string("Other"), "scope": .object(["level": .string("app"), "reach": .string("local")])])] {
            let h = try await harness(); defer { h.stop() }
            await h.transport.enqueue(.completed(damaged))
            await #expect(throws: CompanionServiceError.self) { try await h.service.createGroup(request, hostID: LiveServiceHarness.hostID, clientCommandID: "bad-result") }
            await #expect(throws: CompanionServiceError.self) {
                try await h.service.createGroup(request, hostID: LiveServiceHarness.hostID, clientCommandID: "another-create")
            }
            #expect(await h.transport.executed.count == 1)
        }
    }

    @Test func moreThan256ConfirmedHumanSavesDoNotExhaustTheWorkflowCache() async throws {
        let h = try await harness(); defer { h.stop() }
        for index in 0..<260 {
            await h.transport.enqueue(.completed(result()))
            #expect(try await h.service.createGroup(request, hostID: LiveServiceHarness.hostID, clientCommandID: "create-\(index)").groupID == "created")
        }
        #expect(await h.transport.executed.count == 260)
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.createGroup(request, hostID: LiveServiceHarness.hostID, clientCommandID: "create-0")
        }
        #expect(await h.transport.executed.count == 260, "An evicted original ID must never be POSTed again")
    }

    @Test func aNewEpochCannotRecoverAnOldGroupCreateOnTheNewDesktop() async throws {
        let h = try await harness(); defer { h.stop() }
        await h.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: "old")))
        await #expect(throws: CompanionServiceError.self) { try await h.service.createGroup(request, hostID: LiveServiceHarness.hostID, clientCommandID: "old") }
        await h.transport.setEpoch("new-epoch"); try await h.refreshCatalog()
        await #expect(throws: CompanionServiceError.self) { try await h.service.checkGroupCreate(hostID: LiveServiceHarness.hostID, clientCommandID: "old") }
        #expect(await h.transport.executed.count == 1)
        #expect(await h.transport.recovered.isEmpty)
    }
    @Test(arguments: ["id", "epoch", "version"])
    func aMismatchedReceiptCannotReleaseTheOriginalCreate(damage: String) async throws {
        let h = try await harness(); defer { h.stop() }
        var fields: [String: AnnexJSON] = ["version": .integer(1), "epoch": .string("epoch"), "commandId": .string("original"), "status": .string("completed"), "result": result()]
        if damage == "id" { fields["commandId"] = .string("another") }
        if damage == "epoch" { fields["epoch"] = .string("another") }
        if damage == "version" { fields["version"] = .integer(2) }
        await h.transport.enqueue(.receipt(try AnnexJSON.object(fields).decode(AnnexCommandReceipt.self)))
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.createGroup(request, hostID: LiveServiceHarness.hostID, clientCommandID: "original")
        }
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.createGroup(request, hostID: LiveServiceHarness.hostID, clientCommandID: "another")
        }
        #expect(await h.transport.executed.count == 1)
        #expect(await h.transport.recovered.isEmpty)
    }

    @Test(arguments: [AnnexTransportError.commandNotSent, .credentialMissing, .unsupportedCapability("groupCreate"), .commandTooLarge, .invalidEndpoint])
    func aProvenLocalRefusalRetiresTheUnsentCreateReservation(error: AnnexTransportError) async throws {
        let h = try await harness(); defer { h.stop() }
        await h.transport.enqueue(.thrown(error))
        #expect(await serviceErrorKind { _ = try await h.service.createGroup(request, hostID: LiveServiceHarness.hostID, clientCommandID: "not-sent") } == .rejected)
        #expect(await h.transport.recovered.isEmpty)
        await h.transport.enqueue(.completed(result()))
        #expect(try await h.service.createGroup(request, hostID: LiveServiceHarness.hostID, clientCommandID: "human-save").groupID == "created")
        #expect(await h.transport.executed.map(\.commandID) == ["not-sent", "human-save"])
    }

}
