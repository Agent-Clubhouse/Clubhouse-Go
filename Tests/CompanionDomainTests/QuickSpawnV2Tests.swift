import Foundation
import Testing
@testable import CompanionDomain
@testable import ClubhouseTransport

@Suite struct QuickSpawnV2Tests {
    @Test func quickStartControlsRequireTheDesktopDeclaration() throws {
        let fixture = try ContractFixtures.body("create-options.json")
        #expect(try CompanionCreateOptions(json: fixture).supportsQuickSpawnV2)
        guard case .object(var raw) = fixture else { throw AnnexTransportError.malformedResponse }
        raw.removeValue(forKey: "quickSpawn")
        #expect(try !CompanionCreateOptions(json: .object(raw)).supportsQuickSpawnV2)
        raw["quickSpawn"] = .object(["contractVersion": .string("2")])
        #expect(try !CompanionCreateOptions(json: .object(raw)).supportsQuickSpawnV2)
        raw["quickSpawn"] = .object(["contractVersion": .integer(3)])
        #expect(try CompanionCreateOptions(json: .object(raw)).supportsQuickSpawnV2)
    }
}

@Suite @MainActor struct QuickSpawnV2LiveTests {
    private func harness(declared: Bool) async throws -> LiveServiceHarness {
        guard case .object(var options) = try ContractFixtures.body("create-options.json") else { throw AnnexTransportError.malformedResponse }
        if !declared { options.removeValue(forKey: "quickSpawn") }
        let raw = AnnexJSON.object(options)
        return try await LiveServiceHarness.start { transport in
            await transport.addCommands(["agent.spawn", "agent.create"])
            await transport.setFeature("createOptions", .object(["version": .integer(1)]))
            await transport.setRead("createOptions", raw)
        }
    }
    @Test func declarationMustBeReadBeforeV2Submission() async throws {
        for declared in [false, true] {
            let h = try await harness(declared: declared); defer { h.stop() }
            let request = CompanionSpawnRequest(project: h.project, prompt: "Test", provider: "claude-code", model: nil,
                clientCommandID: "quick-v2", contractVersion: 2, access: .auto)
            await #expect(throws: CompanionServiceError.self) { try await h.service.spawn(request) }
            _ = try await h.service.createOptions(for: h.project)
            if declared {
                await h.transport.enqueue(.completed(.object(["id": .string("quick-created")])))
                _ = try await h.service.spawn(request)
                let sent = try #require(await h.transport.executed.last)
                let fields = try JSONDecoder().decode(AnnexJSON.self, from: sent.encoded())
                #expect(fields["contractVersion"] == .integer(2) && fields["access"] == .string("auto"))
            } else {
                await #expect(throws: CompanionServiceError.self) { try await h.service.spawn(request) }
                #expect(await h.transport.executed.isEmpty)
            }
        }
    }
    @Test func parentMustBelongToTheSelectedDesktopAndProject() async throws {
        let h = try await harness(declared: true); defer { h.stop() }
        _ = try await h.service.createOptions(for: h.project)
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.spawn(.init(project: h.project, prompt: "Test", provider: nil, model: nil,
                clientCommandID: "wrong-parent", contractVersion: 2, parentAgentID: "not-in-this-project"))
        }
        #expect(await h.transport.executed.isEmpty)
    }
}


extension QuickSpawnV2LiveTests {
    @Test func desktopCatalogQuickAgentWithoutAPromptKeepsItsIdentity() async throws {
        guard case .array(let rows) = try ContractFixtures.body("rest-catalog.json", "agents"),
              case .object(var row)? = rows.first else {
            throw AnnexTransportError.malformedResponse
        }
        row["kind"] = .string("quick"); row["prompt"] = .string(""); row["mission"] = nil
        row["id"] = .string("desktop-quick"); row["status"] = .string("running")
        let catalog = AnnexJSON.array([.object(row)])
        let h = try await LiveServiceHarness.start { transport in await transport.setAgents(catalog) }
        defer { h.stop() }
        let agent = try #require(h.host?.projects.first?.agents.first)
        #expect(agent.isQuick && agent.id.agentID == "desktop-quick")
        #expect(agent.subtitle == "Started on computer")
    }
}

extension QuickSpawnV2LiveTests {
    @Test func aReplacedConnectionCannotAdoptAnInFlightOptionsRead() async throws {
        let h = try await harness(declared: true); defer { h.stop() }
        _ = try await h.service.createOptions(for: h.project)
        await h.transport.holdNextRead("createOptions", returning: try ContractFixtures.body("create-options.json"))
        let read = Task { try await h.service.createOptions(for: h.project) }
        try await h.waitUntil { await h.transport.isReadPaused("createOptions") }
        await h.service.register(.init(host: try LiveServiceHarness.trustedHost(), alias: "Replacement", transport: h.transport))
        await h.transport.resumeRead("createOptions")
        await #expect(throws: CompanionServiceError.self) { try await read.value }
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.spawn(.init(project: h.project, prompt: "Test", provider: "claude-code", model: nil,
                clientCommandID: "old-options", contractVersion: 2, access: .auto))
        }
        #expect(await h.transport.executed.isEmpty, "Neither the cached nor the late old-owner read authorizes a create")
    }
    @Test func anAccessChoiceTheSelectedProviderDoesNotOfferNeverPosts() async throws {
        let h = try await harness(declared: true); defer { h.stop() }
        _ = try await h.service.createOptions(for: h.project)
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.spawn(.init(project: h.project, prompt: "Test", provider: "not-offered", model: nil,
                clientCommandID: "unavailable-access", contractVersion: 2, access: .auto))
        }
        #expect(await h.transport.executed.isEmpty)
    }
    @Test func anUnreadableOptionsViewCannotAuthorizeV2Creation() async throws {
        let h = try await harness(declared: true); defer { h.stop() }
        _ = try await h.service.createOptions(for: h.project)
        await h.transport.setRead("createOptions", .object([:]))
        await #expect(throws: CompanionServiceError.self) { try await h.service.createOptions(for: h.project) }
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.spawn(.init(project: h.project, prompt: "Test", provider: "claude-code", model: nil,
                clientCommandID: "unreadable-options", contractVersion: 2, access: .auto))
        }
        #expect(await h.transport.executed.isEmpty)
    }
    @Test func aValidLocalParentSuppliesTheProviderForItsOfferedAccess() async throws {
        let options = try ContractFixtures.body("create-options.json")
        let h = try await LiveServiceHarness.start { transport in
            await transport.addCommands(["agent.spawn", "agent.create"])
            await transport.setFeature("createOptions", .object(["version": .integer(1)]))
            await transport.setRead("createOptions", options)
            await transport.setAgents(.array([.object(["id": .string("agent"), "name": .string("Parent"),
                "status": .string("sleeping"), "orchestrator": .string("claude-code")])]))
        }
        defer { h.stop() }
        _ = try await h.service.createOptions(for: h.project)
        await h.transport.enqueue(.completed(.object(["id": .string("quick-child")])))
        _ = try await h.service.spawn(.init(project: h.project, prompt: "Test parent", provider: nil, model: nil,
            clientCommandID: "valid-parent", contractVersion: 2, access: .auto, parentAgentID: "agent"))
        let posts = await h.transport.executed
        let command = try #require(posts.first)
        let fields = try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())
        #expect(posts.count == 1 && fields["contractVersion"] == .integer(2))
        #expect(fields["parentAgentId"] == .string("agent") && fields["access"] == .string("auto"))
        #expect(fields["orchestrator"] == nil, "An inherited parent provider is not replaced with a guessed explicit override")
    }
}


extension QuickSpawnV2LiveTests {
    @Test func aReloadInFlightRetiresThePreviousQuickStartAuthority() async throws {
        let h = try await harness(declared: true); defer { h.stop() }
        _ = try await h.service.createOptions(for: h.project)
        await h.transport.holdNextRead("createOptions", returning: try ContractFixtures.body("create-options.json"))
        let read = Task { try await h.service.createOptions(for: h.project) }
        try await h.waitUntil { await h.transport.isReadPaused("createOptions") }
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.spawn(.init(project: h.project, prompt: "Wait for options", provider: "claude-code", model: nil,
                clientCommandID: "in-flight-options", contractVersion: 2, access: .auto))
        }
        #expect(await h.transport.executed.isEmpty)
        await h.transport.resumeRead("createOptions")
        _ = try await read.value
        await h.transport.enqueue(.completed(.object(["id": .string("quick-current")])))
        _ = try await h.service.spawn(.init(project: h.project, prompt: "Current options", provider: "claude-code", model: nil,
            clientCommandID: "current-options", contractVersion: 2, access: .auto))
        #expect(await h.transport.executed.count == 1)
    }

    @Test func aLateOlderReadCannotRestoreAuthorityAfterANewerFailedRead() async throws {
        let h = try await harness(declared: true); defer { h.stop() }
        _ = try await h.service.createOptions(for: h.project)
        await h.transport.holdNextRead("createOptions", returning: try ContractFixtures.body("create-options.json"))
        let old = Task { try await h.service.createOptions(for: h.project) }
        try await h.waitUntil { await h.transport.isReadPaused("createOptions") }
        await h.transport.setRead("createOptions", .object([:]))
        await #expect(throws: CompanionServiceError.self) { try await h.service.createOptions(for: h.project) }
        await h.transport.resumeRead("createOptions")
        await #expect(throws: CompanionServiceError.self) { try await old.value }
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.spawn(.init(project: h.project, prompt: "Old options", provider: "claude-code", model: nil,
                clientCommandID: "superseded-options", contractVersion: 2, access: .auto))
        }
        #expect(await h.transport.executed.isEmpty)
    }

    @Test func aFailedReloadDoesNotReplaceTheOriginalCommandsReceiptRecovery() async throws {
        let h = try await harness(declared: true); defer { h.stop() }
        _ = try await h.service.createOptions(for: h.project)
        let request = CompanionSpawnRequest(project: h.project, prompt: "Original request", provider: "claude-code", model: nil,
            clientCommandID: "retain-original", contractVersion: 2, access: .auto)
        await h.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: request.clientCommandID)))
        await #expect(throws: CompanionServiceError.self) { try await h.service.spawn(request) }
        await h.transport.setRead("createOptions", .object([:]))
        await #expect(throws: CompanionServiceError.self) { try await h.service.createOptions(for: h.project) }
        await h.transport.enqueue(.completed(.object(["id": .string("original-created")])))
        _ = try await h.service.spawn(request)
        let commands = await h.transport.executed
        #expect(commands.count == 2 && commands[0].commandID == commands[1].commandID)
        #expect(try commands[0].encoded() == commands[1].encoded(), "Recovery passes the original command to GET-only transport recovery")
    }
}
