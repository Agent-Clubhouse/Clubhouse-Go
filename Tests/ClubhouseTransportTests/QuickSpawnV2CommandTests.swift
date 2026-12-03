import Foundation
import Testing
@testable import ClubhouseTransport

@Suite struct QuickSpawnV2CommandTests {
    private func wire(_ kind: AnnexCommand.Kind) throws -> AnnexJSON {
        try JSONDecoder().decode(AnnexJSON.self, from: AnnexCommand(epoch: "epoch", kind: kind).encoded())
    }
    @Test func negotiatedSpawnCarriesIndependentAccessAndParent() throws {
        let sent = try wire(.spawn(projectID: "project", prompt: "Test the change", model: "opus", orchestrator: "claude-code",
            contractVersion: 2, access: "auto", parentAgentID: "parent"))
        #expect(sent["contractVersion"] == .integer(2))
        #expect(sent["access"] == .string("auto") && sent["parentAgentId"] == .string("parent"))
        #expect(sent["projectId"] == .string("project") && sent["model"] == .string("opus"))
        let omitted = try wire(.spawn(projectID: "project", prompt: "Test"))
        #expect(omitted["contractVersion"] == nil && omitted["access"] == nil && omitted["parentAgentId"] == nil)
        let independent = try wire(.spawn(projectID: "project", prompt: "Test", contractVersion: 2, parentAgentID: "parent"))
        #expect(independent["access"] == nil && independent["parentAgentId"] == .string("parent"))
    }
    @Test func extraSpawnFieldsRequireTheExplicitContractAndValidValues() throws {
        for kind: AnnexCommand.Kind in [
            .spawn(projectID: "p", prompt: "Test", access: "auto"),
            .spawn(projectID: "p", prompt: "Test", parentAgentID: "parent"),
            .spawn(projectID: "p", prompt: "Test", contractVersion: 3),
            .spawn(projectID: "p", prompt: "Test", contractVersion: 2, access: "bogus"),
            .spawn(projectID: "p", prompt: "Test", contractVersion: 2, parentAgentID: "")
        ] { #expect(throws: AnnexTransportError.malformedResponse) { try wire(kind) } }
    }
}
