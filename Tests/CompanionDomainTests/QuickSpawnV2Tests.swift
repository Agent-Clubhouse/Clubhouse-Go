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
            await transport.setFeature("agentCreate", .object(["version": .integer(1)]))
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
