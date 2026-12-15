import Foundation
import Observation
import Testing
@testable import CompanionDomain

/// Verifies #1252: `CompanionConversationState.transcriptSnapshot` stays quiet across in-place
/// streaming text updates (while `liveRevision` / `snapshot` still fire immediately) and always
/// fires on structural transitions (append, start/finish streaming, tools, approvals, loads, clears).
@Suite @MainActor struct CompanionStreamStructuralRevisionTests {
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        func set() { lock.withLock { fired = true } }
        var value: Bool { lock.withLock { fired } }
    }

    private func track(_ read: @MainActor () -> Void, during mutate: @MainActor () -> Void) -> Bool {
        let flag = Flag()
        withObservationTracking {
            read()
        } onChange: {
            flag.set()
        }
        mutate()
        return flag.value
    }

    @Test func inPlaceStreamingUpdatesNotifyLiveRevisionWithoutWakingTranscriptSnapshot() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let target = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
        let initialTime = Date(timeIntervalSince1970: 1_765_000_000)
        let streaming = CompanionMessage(id: "m-stream", role: .assistant, text: "Hello", timestamp: initialTime, isStreaming: true)
        store.apply(.timeline(target, items: [.message(streaming)], sequence: 10, reset: true, sessionID: "s1"))

        // 1. In-place textDelta on an already-streaming message notifies liveRevision, NOT transcriptSnapshot.
        let deltaWokeTranscript = track({ _ = store.transcriptConversation(for: target) }) {
            store.apply(.textDelta(target, messageID: "m-stream", text: " world", sequence: 11))
        }
        #expect(!deltaWokeTranscript, "In-place streaming delta must not wake transcriptSnapshot")

        let deltaWokeLive = track({ _ = store.liveConversationRevision(for: target) }) {
            store.apply(.textDelta(target, messageID: "m-stream", text: "!", sequence: 12))
        }
        #expect(deltaWokeLive, "In-place streaming delta must wake liveConversationRevision")
        #expect(store.transcriptConversation(for: target).lastMessage(withID: "m-stream")?.text == "Hello world!")

        // 2. In-place streaming-to-streaming upsert with unchanged timestamp also keeps transcriptSnapshot quiet.
        let streamingUpsert = CompanionMessage(id: "m-stream", role: .assistant, text: "Hello world! More", timestamp: initialTime, isStreaming: true)
        let upsertWokeTranscript = track({ _ = store.transcriptConversation(for: target) }) {
            store.apply(.upsert(target, .message(streamingUpsert), sequence: 13))
        }
        #expect(!upsertWokeTranscript, "In-place streaming upsert must not wake transcriptSnapshot")

        // 3. Finishing streaming (isStreaming: true -> false) MUST wake transcriptSnapshot.
        let finished = CompanionMessage(id: "m-stream", role: .assistant, text: "Hello world! Final", timestamp: initialTime, isStreaming: false)
        let finishWokeTranscript = track({ _ = store.transcriptConversation(for: target) }) {
            store.apply(.upsert(target, .message(finished), sequence: 14))
        }
        #expect(finishWokeTranscript, "Finishing a streaming message must wake transcriptSnapshot")

        // 4. Appending a brand-new streaming message MUST wake transcriptSnapshot.
        let nextStream = CompanionMessage(id: "m-stream-2", role: .assistant, text: "Second", timestamp: initialTime.addingTimeInterval(5), isStreaming: true)
        let appendWokeTranscript = track({ _ = store.transcriptConversation(for: target) }) {
            store.apply(.upsert(target, .message(nextStream), sequence: 15))
        }
        #expect(appendWokeTranscript, "Appending a new streaming message must wake transcriptSnapshot")

        // 5. Tool upsert MUST wake transcriptSnapshot.
        let tool = CompanionTool(id: "t-1", name: "Bash", summary: "run", output: "ok", state: .running)
        let toolWokeTranscript = track({ _ = store.transcriptConversation(for: target) }) {
            store.apply(.upsert(target, .tool(tool), sequence: 16))
        }
        #expect(toolWokeTranscript, "Tool upsert must wake transcriptSnapshot")

        // 6. Approval upsert MUST wake transcriptSnapshot.
        let approval = CompanionApproval(id: "ap-1", toolName: "Bash", summary: "Run tests", title: "Run tests", detail: nil, resolution: .pending, options: [])
        let approvalWokeTranscript = track({ _ = store.transcriptConversation(for: target) }) {
            store.apply(.upsert(target, .approval(approval), sequence: 17))
        }
        #expect(approvalWokeTranscript, "Approval upsert must wake transcriptSnapshot")
    }
}
