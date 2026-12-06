import Foundation
import Observation
import Testing
@testable import CompanionDomain

@MainActor struct CompanionConversationObservationTests {
    private let a = CompanionTarget(hostID: "host", projectID: "project", agentID: "a")
    private let b = CompanionTarget(hostID: "host", projectID: "project", agentID: "b")

    @Test func targetAndChromeObservationsIgnoreUnrelatedStreamText() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        store.apply(.upsert(a, .message(.init(id: "a-reply", role: .assistant, text: "A", isStreaming: true)), sequence: 1))
        store.apply(.upsert(b, .message(.init(id: "b-reply", role: .assistant, text: "B", isStreaming: true)), sequence: 1))
        let aChanges = ConversationInvalidations(), bChanges = ConversationInvalidations(), chromeChanges = ConversationInvalidations()
        withObservationTracking { _ = store.conversation(for: a) } onChange: { aChanges.record() }
        withObservationTracking { _ = store.conversation(for: b) } onChange: { bChanges.record() }
        withObservationTracking { _ = store.conversationChrome(for: a) } onChange: { chromeChanges.record() }
        store.apply(.textDelta(b, messageID: "b-reply", text: " chunk", sequence: 2))
        #expect(aChanges.count == 0 && chromeChanges.count == 0)
        #expect(bChanges.count == 1)
        let frozen = store.conversation(for: a)
        store.apply(.textDelta(a, messageID: "a-reply", text: " chunk", sequence: 2))
        #expect(aChanges.count == 1 && chromeChanges.count == 0)
        guard case .message(let before) = frozen.items[0], case .message(let after) = store.conversation(for: a).items[0] else {
            Issue.record("Expected frozen/current message snapshots"); return
        }
        #expect(before.text == "A" && after.text == "A chunk")
    }

    @Test func projectedControlsMatchFullSnapshotsAcrossStreamAndReplacementEvents() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let events: [CompanionEvent] = [
            .textDelta(a, messageID: "one", text: "First", sequence: 1),
            .textDelta(a, messageID: "two", text: "Second", sequence: 2),
            .textDelta(a, messageID: "one", text: " e\u{301}", sequence: 3),
            .streamFinished(a, messageID: "one", sequence: 4),
            .streamFinished(a, messageID: "absent", sequence: 5),
            .streamFinished(a, messageID: "two", sequence: 6),
            .textDelta(a, messageID: "two", text: " resumed", sequence: 7),
            .timeline(a, items: [.message(.init(id: "replaced", role: .assistant, text: "New session"))], sequence: 1, reset: true, sessionID: "new")
        ]
        for event in events {
            store.apply(event)
            #expect(store.conversationChrome(for: a) == CompanionConversationChrome(store.conversation(for: a)))
        }
        let changes = ConversationInvalidations()
        withObservationTracking { _ = store.conversationChrome(for: a) } onChange: { changes.record() }
        store.apply(.resyncRequired(hostID: a.hostID))
        #expect(changes.count == 1)
        #expect(store.conversationChrome(for: a).requiresResync)
    }

    @Test func toolAndDecisionChangesStillReachTheActivityProjection() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let tool = CompanionTool(id: "tool", name: "mcp__clubhouse__read", summary: "Read", state: .running)
        store.apply(.upsert(a, .tool(tool), sequence: 1))
        let changes = ConversationInvalidations()
        withObservationTracking { _ = store.conversationChrome(for: a) } onChange: { changes.record() }
        store.apply(.upsert(a, .message(.init(id: "user", role: .user, text: "Next turn")), sequence: 2))
        #expect(changes.count == 1)
        #expect(store.conversationChrome(for: a).activity.currentToolName == nil)
        let decisionChanges = ConversationInvalidations()
        withObservationTracking { _ = store.conversationChrome(for: a) } onChange: { decisionChanges.record() }
        let approval = CompanionApproval(id: "approval", toolName: "Command", summary: "Run", options: [])
        store.apply(.upsert(a, .approval(approval), sequence: 3))
        #expect(decisionChanges.count == 1)
        #expect(store.conversationChrome(for: a).decisionItems == [.approval(approval)])
        for status in [CompanionAgentStatus.working, .approval, .waiting, .idle] {
            #expect(CompanionChatActivity.line(status: status, turnStartedAt: nil, snapshot: store.conversationChrome(for: a).activity)
                == CompanionChatActivity.line(status: status, turnStartedAt: nil, items: store.conversation(for: a).items))
        }
    }

    @Test func duplicateMessageIDsUseTheFullProjectionForCorrectStreamingState() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        store.apply(.timeline(a, items: [
            .message(.init(id: "duplicate", role: .assistant, text: "First", isStreaming: true)),
            .message(.init(id: "duplicate", role: .assistant, text: "Second", isStreaming: true))
        ], sequence: 1, reset: true, sessionID: "duplicate"))
        store.apply(.streamFinished(a, messageID: "duplicate", sequence: 2))
        #expect(store.conversationChrome(for: a).hasStreamingAssistant, "Finishing the first duplicate must not hide another streaming entry")
        #expect(store.conversationChrome(for: a) == CompanionConversationChrome(store.conversation(for: a)))
    }
}

private final class ConversationInvalidations: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func record() { lock.withLock { value += 1 } }
}
