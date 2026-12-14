import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@Suite @MainActor struct CompanionSleepConfirmationTests {
    static func catalog(_ status: String) -> AnnexJSON { .array([.object(["id": .string("agent"), "name": .string("Agent"), "status": .string(status), "orchestrator": .string("claude-code")])]) }
    static func capability() throws -> AnnexJSON { try #require(ContractFixtures.body("capabilities.json")["providerControlV2"]) }
    func harness(status: String = "sleeping") async throws -> LiveServiceHarness {
        let apply = try Self.capability()
        return try await LiveServiceHarness.start { transport in
            await transport.setAgents(Self.catalog(status))
            await transport.addCommands(["agent.stop", "agent.update", "agent.providerPreview", "agent.providerChange"])
            await transport.setFeature("agentSettings", .object(["version": .integer(1)]))
            await transport.setFeature("providerControlV2", apply)
        }
    }
    @Test func strictStopRequestedAloneStaysPendingAndReplaysForAcknowledgment() async throws {
        let harness = try await harness(status: "running"); defer { harness.stop() }
        await harness.transport.enqueue(.completed(.object(["agentId": .string("agent"), "stopRequested": .bool(true)])))
        await harness.store.sleepAgent(harness.target)
        await harness.transport.setAgents(Self.catalog("sleeping")); try await harness.refreshCatalog()
        #expect(harness.store.sleepRequests.contains(harness.target))
        await harness.transport.enqueue(.completed(.object(["agentId": .string("agent"), "stopRequested": .bool(true), "stopped": .bool(true), "state": .string("sleeping")])))
        await harness.store.refreshSleepState(harness.target)
        let commands = await harness.transport.executed
        #expect(commands.count == 2 && commands[0].commandID == commands[1].commandID)
        #expect(!harness.store.sleepRequests.contains(harness.target))
    }

    @Test func strictSleepWaitsForAcknowledgmentEvenWhenCatalogIsAlreadySleeping() async throws {
        let harness = try await harness(status: "running"); defer { harness.stop() }
        let receipt = try AnnexJSON.object(["version": .integer(1), "epoch": .string("epoch"), "status": .string("completed"),
            "result": .object(["agentId": .string("agent"), "stopRequested": .bool(true), "stopped": .bool(true), "state": .string("sleeping")])]).decode(AnnexCommandReceipt.self)
        await harness.transport.enqueue(.heldReceipt(receipt))
        let task = Task { await harness.store.sleepAgent(harness.target) }
        try await harness.waitUntil { await harness.transport.executed.count == 1 }
        await harness.transport.setAgents(Self.catalog("sleeping")); try await harness.refreshCatalog()
        #expect(harness.store.sleepRequests.contains(harness.target) && !harness.store.canOperate(harness.target))
        await harness.transport.releaseCommand(); await task.value
        #expect(!harness.store.sleepRequests.contains(harness.target))
        let command = try #require(await harness.transport.executed.first)
        #expect(try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())["waitForStopped"] == .bool(true))
    }

    @Test func aNewEpochAndSleepingCatalogUnlockAnUncertainSleep() async throws {
        let h = try await harness(status: "running"); defer { h.stop() }
        await h.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: "lost-sleep")))
        await h.store.sleepAgent(h.target)
        #expect(h.store.sleepRequests.contains(h.target) && !h.store.mayWake(h.target))
        let original = try #require(await h.transport.executed.first)
        await h.transport.setEpoch("replacement-epoch")
        await h.transport.setAgents(Self.catalog("sleeping"))
        try await h.refreshCatalog()
        #expect(h.host?.controlEpoch == "replacement-epoch")
        #expect(!h.store.sleepRequests.contains(h.target))
        #expect(h.store.mayWake(h.target), "A fresh sleeping catalog in the new epoch permits a human Wake")
        await h.store.refreshSleepState(h.target)
        #expect(await h.transport.executed.map(\.commandID) == [original.commandID], "Do not replay the retired epoch's stop")
    }

    @Test(arguments: [false, true])
    func aDefiniteRefusalWhileCheckingSleepClearsTheLock(unavailable: Bool) async throws {
        let h = try await harness(status: "running"); defer { h.stop() }
        await h.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: "lost-sleep")))
        await h.store.sleepAgent(h.target)
        #expect(h.store.sleepRequests.contains(h.target))
        if unavailable {
            await h.transport.setCommands(["chat.send", "agent.start", "chat.interrupt", "agent.providerPreview", "agent.providerChange"])
            try await h.refreshCatalog()
        } else {
            await h.transport.enqueue(.rejected(code: "stale_state", message: "Refused"))
        }
        await h.store.refreshSleepState(h.target)
        #expect(!h.store.sleepRequests.contains(h.target))
        #expect(h.store.canOperate(h.target), "A definite refusal cannot retain the uncertain Sleep lock")
        #expect(h.store.notices[.operation(h.target)] != nil, "Keep the refusal visible")
    }

    @Test func aLostSleepReplyStaysLockedWithinTheSameEpochEvenIfTheCatalogSleeps() async throws {
        let h = try await harness(status: "running"); defer { h.stop() }
        await h.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: "lost-sleep")))
        await h.store.sleepAgent(h.target)
        await h.transport.setAgents(Self.catalog("sleeping"))
        try await h.refreshCatalog()
        #expect(h.store.sleepRequests.contains(h.target) && !h.store.mayWake(h.target))
        await h.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: "still-lost")))
        await h.store.refreshSleepState(h.target)
        #expect(h.store.sleepRequests.contains(h.target) && !h.store.canOperate(h.target))
        let stops = await h.transport.executed
        #expect(stops.count == 2 && stops[0].commandID == stops[1].commandID)
    }

    @Test func anExpiredSleepReceiptFallsBackToFreshCatalogConfirmation() async throws {
        let h = try await harness(status: "running"); defer { h.stop() }
        await h.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: "lost-sleep")))
        await h.store.sleepAgent(h.target)
        await h.transport.setAgents(Self.catalog("sleeping"))
        await h.transport.setCapability("idempotency", .object([
            "scope": .string("client"), "maxEntries": .integer(256), "ttlMs": .integer(0)
        ]))
        try await h.refreshCatalog()
        #expect(h.store.sleepRequests.contains(h.target), "Catalog alone cannot complete a still-retained strict stop")
        await h.store.refreshSleepState(h.target)
        try await h.waitUntil { !h.store.sleepRequests.contains(h.target) }
        #expect(h.store.mayWake(h.target))
        #expect(await h.transport.executed.count == 1, "An expired stop is not submitted again")
    }

    @Test(arguments: [false, true])
    func aRetiredSleepConfirmationAndAwakeCatalogReleaseTheLock(expired: Bool) async throws {
        let h = try await harness(status: "running"); defer { h.stop() }
        await h.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: "lost-sleep")))
        await h.store.sleepAgent(h.target)
        #expect(h.store.sleepRequests.contains(h.target))
        if expired {
            await h.transport.setCapability("idempotency", .object([
                "scope": .string("client"), "maxEntries": .integer(256), "ttlMs": .integer(0)
            ]))
        } else { await h.transport.setEpoch("replacement-epoch") }
        try await h.refreshCatalog()
        if expired { await h.store.refreshSleepState(h.target) }
        #expect(h.host?.connection == .connected)
        #expect(h.store.agent(for: h.target)?.isSleepingOnDesktop == false)
        #expect(!h.store.sleepRequests.contains(h.target))
        #expect(h.store.canOperate(h.target))
        #expect(h.store.notices[.operation(h.target)] == "Sleep didn't complete; check the computer.")
        await h.store.refreshSleepState(h.target)
        #expect(await h.transport.executed.count == 1, "A catalog check never retries the retired stop")
    }
}
