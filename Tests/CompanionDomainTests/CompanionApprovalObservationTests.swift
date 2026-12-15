import Foundation
import Observation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

@MainActor private final class ApprovalObservationService: CompanionService {
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory { .init(items: []) }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func reconnect(hostID: String) async {}
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {}
    func answer(_ questionID: String, answers: [String: CompanionAnswer], target: CompanionTarget, clientCommandID: String) async throws {}
}

@Suite @MainActor struct CompanionApprovalObservationTests {
    private static func makeReference(sessionID: String, sequence: Int64, requestID: String) -> CompanionEventReference {
        let json: AnnexJSON = .object([
            "type": .string("permission_request"),
            "sessionId": .string(sessionID),
            "seq": .integer(sequence),
            "data": .object(["requestId": .string(requestID)])
        ])
        return CompanionEventReference(event: json)!
    }

    private static func makeFixture() -> (store: CompanionStore, target: CompanionTarget, approval: CompanionApproval) {
        let store = CompanionStore(service: ApprovalObservationService())
        let target = CompanionTarget(hostID: "obs-host", projectID: "obs-project", agentID: "obs-agent")
        let agent = CompanionAgent(id: target, name: "Worker", subtitle: "Running tools", status: .approval,
                                   capabilities: [.chat, .approve, .answer, .cancel])
        let host = CompanionHost(id: "obs-host", name: "Workstation", endpoint: "", connection: .connected,
                                 projects: [.init(id: "obs-project", name: "App", agents: [agent])],
                                 hasLoadedCatalog: true)
        store.apply(.hosts([host]))
        let ref = makeReference(sessionID: "sess-1", sequence: 501, requestID: "req-1")
        let approval = CompanionApproval(id: "req-1", toolName: "Bash", summary: "Run test suite",
                                         options: [
                                             .init(id: "allow", label: "Allow once", kind: .allowOnce),
                                             .init(id: "deny", label: "Deny", kind: .rejectOnce)
                                         ],
                                         eventReference: ref)
        var items: [CompanionTimelineItem] = (0..<500).map { i in
            if i.isMultiple(of: 2) {
                return .tool(.init(id: "tool-\(i)", name: "Read", summary: "Read file \(i)", output: "ok", state: .completed, kind: .read))
            }
            return .message(.init(id: "msg-\(i)", role: .assistant, text: "Step \(i) complete."))
        }
        items.append(.approval(approval))
        items.append(.message(.init(id: "live-stream", role: .assistant, text: "Working", isStreaming: true)))
        store.apply(.timeline(target, items: items, sequence: 502, reset: true, sessionID: "sess-1"))
        return (store, target, approval)
    }

    @Test func canApproveDoesNotObserveStreamingChunksOrToolUpdates() async {
        let (store, target, approval) = Self.makeFixture()
        defer { store.shutdown() }
        #expect(store.canApprove(approval, target: target))

        await confirmation("Streaming chunks and tool updates must not invalidate canApprove", expectedCount: 0) { changed in
            withObservationTracking {
                _ = store.canApprove(approval, target: target)
            } onChange: {
                changed()
            }
            for i in 0..<50 {
                store.apply(.textDelta(target, messageID: "live-stream", text: " chunk\(i)", sequence: 503 + i))
            }
            store.apply(.upsert(target, .tool(.init(id: "tool-live", name: "Bash", summary: "Build", output: nil, state: .running, kind: .execute)), sequence: 600))
            store.apply(.upsert(target, .tool(.init(id: "tool-live", name: "Bash", summary: "Build", output: "done", state: .completed, kind: .execute)), sequence: 601))
        }

        // Positive control: mutating the approval resolution still invalidates canApprove.
        await confirmation("Approval resolution change still invalidates canApprove", expectedCount: 1) { changed in
            withObservationTracking {
                _ = store.canApprove(approval, target: target)
            } onChange: {
                changed()
            }
            var resolved = approval
            resolved.resolution = .allowed
            store.apply(.upsert(target, .approval(resolved), sequence: 602))
        }
        #expect(!store.canApprove(approval, target: target))
    }

    @Test func attentionItemsDoesNotObserveStreamingChunksOrToolUpdates() async {
        let (store, target, approval) = Self.makeFixture()
        defer { store.shutdown() }
        #expect(store.attentionItems().first?.kind == .approval(approval))

        await confirmation("Streaming chunks and tool updates must not invalidate attentionItems", expectedCount: 0) { changed in
            withObservationTracking {
                _ = store.attentionItems()
            } onChange: {
                changed()
            }
            for i in 0..<50 {
                store.apply(.textDelta(target, messageID: "live-stream", text: " delta\(i)", sequence: 503 + i))
            }
            store.apply(.upsert(target, .tool(.init(id: "tool-live", name: "Read", summary: "Read", output: "ok", state: .completed, kind: .read)), sequence: 600))
        }

        // Positive control: updating the approval metadata still invalidates attentionItems.
        await confirmation("Decision update still invalidates attentionItems", expectedCount: 1) { changed in
            withObservationTracking {
                _ = store.attentionItems()
            } onChange: {
                changed()
            }
            var updated = approval
            updated.summary = "Updated command"
            store.apply(.upsert(target, .approval(updated), sequence: 601))
        }
        #expect(store.attentionItems().first?.cardHeadline != nil)
    }
}
