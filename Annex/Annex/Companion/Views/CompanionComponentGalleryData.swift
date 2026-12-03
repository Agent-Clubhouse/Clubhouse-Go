#if DEBUG
import SwiftUI
import ClubhouseTransport

/// In-memory only. No registry, pairing, preferences, files, or network client is constructed.
@MainActor final class CompanionGalleryService: CompanionService {
    nonisolated deinit {}
    let preview = CompanionPreviewService(showsContextWindow: true)
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        .init(items: [.message(.init(id: "sample-reply", role: .assistant, text: "Sample reply. All gallery content is fictional.")),
                      .approval(CompanionGalleryData.approval)], capabilities: [.chat, .steer, .cancel, .approve, .answer])
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { try await preview.send(request) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { try await preview.spawn(request) }
    func reconnect(hostID: String) async {}
    func settings(for target: CompanionTarget) async throws -> CompanionAgentSettings { try await preview.settings(for: target) }
    func createOptions(for project: CompanionProjectTarget) async throws -> CompanionCreateOptions { try await preview.createOptions(for: project) }
}

@MainActor enum CompanionGalleryData {
    static let target = CompanionPreviewService.target
    static let project = CompanionProjectTarget(hostID: target.hostID, projectID: target.projectID)
    static let approval = CompanionApproval(id: "sample-approval", toolName: "Test", summary: "Run the sample checks", title: "Run sample tests",
        detail: "swift test --filter SampleTests", options: [
            .init(id: "sample-allow", label: "Allow once", kind: .allowOnce),
            .init(id: "sample-deny", label: "Deny", kind: .rejectOnce)])
    static let question = CompanionQuestion(id: "sample-question", prompts: [
        .init(id: "sample-prompt", text: "Which sample should we review?", options: [
            .init(id: "sample-a", label: "Header", detail: "Review glass and contrast"),
            .init(id: "sample-b", label: "Composer", detail: "Review controls")], allowsMultiple: false, allowsFreeText: true)])
    static let tools = [CompanionTool(id: "sample-read", name: "Read", summary: "Sample.swift", output: "Sample output: 24 lines read.", state: .completed, kind: .read),
                        CompanionTool(id: "sample-search", name: "Search", summary: "sample", state: .completed, kind: .search)]
    static func hosts(status: CompanionAgentStatus = .idle) -> [CompanionHost] {
        var hosts = CompanionPreviewService.hosts(now: Date(timeIntervalSince1970: 1_800_000_000), contextWindow: true)
        for h in hosts.indices {
            hosts[h].name = "Sample desktop"
            hosts[h].canUpdateApp = true
            hosts[h].appUpdate = .init(state: .ready, currentVersion: "1.0.0", availableVersion: "1.1.0")
            for p in hosts[h].projects.indices {
                hosts[h].projects[p].name = "Sample project"
                for a in hosts[h].projects[p].agents.indices {
                    hosts[h].projects[p].agents[a].name = "Sample agent"
                    hosts[h].projects[p].agents[a].subtitle = "Sample task"
                    if hosts[h].projects[p].agents[a].id == target {
                        hosts[h].projects[p].agents[a].status = status
                        hosts[h].projects[p].agents[a].isSleepingOnDesktop = status == .sleeping
                        hosts[h].projects[p].agents[a].capabilities = status == .sleeping
                            ? [.chat, .wake] : [.chat, .steer, .cancel, .approve, .answer]
                    }
                }
            }
        }
        return hosts
    }
}
#endif
