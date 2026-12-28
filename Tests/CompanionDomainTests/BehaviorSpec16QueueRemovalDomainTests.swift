import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

@MainActor private final class Spec16QueueService: CompanionService {
    var removedResult = false
    var removeCalls: [String] = []
    var historyLoads = 0

    func removeQueued(_ messageID: String, target: CompanionTarget, clientCommandID: String) async throws -> Bool {
        removeCalls.append(messageID)
        return removedResult
    }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        historyLoads += 1
        return .init(items: [], sessionID: "session-current")
    }
}

/// Domain-side bindings for Domain 16 (`paired-remote-control.json`).
@Suite @MainActor struct BehaviorSpec16QueueRemovalDomainTests {
    private static let fixtureName = "paired-remote-control.json"

    @Test func emptyQueueRemovalTriggersConversationRefreshAndRefusalCopyMatches() async throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let queueSpec = try #require(fixture["queueRemoval"])
        let requested = try #require(BehaviorSpecFixtures.stringArray(queueSpec["inputs"]?["requested"]))
        let staleID = try #require(requested.first)

        let target = CompanionTarget(hostID: "host-16", projectID: "proj-16", agentID: "agent-a")
        let queued = CompanionMessage(id: staleID, role: .user, text: "Old queued message", timestamp: Date(), queueState: .queued)
        let agent = CompanionAgent(id: target, name: "Agent", subtitle: "", status: .working, capabilities: [.chat, .removeQueued])
        let host = CompanionHost(
            id: target.hostID,
            name: "Desk",
            endpoint: "",
            connection: .connected,
            projects: [.init(id: target.projectID, name: "Project", agents: [agent])],
            controlEpoch: "ep-16"
        )
        let service = Spec16QueueService()
        service.removedResult = false
        let store = CompanionStore(service: service)
        defer { store.shutdown() }
        store.apply(.hosts([host]))
        store.apply(.timeline(target, items: [.message(queued)], sequence: 1, reset: true, sessionID: "session-current"))

        await store.removeQueuedMessage(staleID, target: target)
        #expect(service.removeCalls == [staleID])
        #expect(service.historyLoads == 1, "When the host reports it removed nothing, Go refreshes the conversation")

        // Verify error mapping for Domain 16 refusal codes.
        #expect(CompanionAgentCommandError.message(code: "session_mismatch", message: nil)?.contains("session") == true)
        #expect(CompanionAgentCommandError.message(code: "command_conflict", message: nil)?.contains("different command") == true)
        #expect(CompanionAgentCommandError.message(code: "epoch_mismatch", message: nil)?.contains("restarted") == true)
        #expect(CompanionAgentCommandError.message(code: "invalid_command", message: nil)?.contains("command") == true)
    }
}
