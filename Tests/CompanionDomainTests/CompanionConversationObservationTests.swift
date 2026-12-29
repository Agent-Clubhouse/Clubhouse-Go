import Foundation
import Observation
import Testing
@testable import CompanionDomain

@MainActor struct CompanionConversationObservationTests {
    private let a = CompanionTarget(hostID: "host", projectID: "project", agentID: "a")
    private let b = CompanionTarget(hostID: "host", projectID: "project", agentID: "b")

    @Test func orderingByActivityIgnoresStreamedChunksButSeesANewerMessage() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let agents = [a, b].map { CompanionAgent(id: $0, name: $0.agentID, subtitle: "", status: .working) }
        let project = CompanionProject(id: "project", name: "Project", agents: agents)
        store.apply(.hosts([.init(id: "host", name: "Mac", endpoint: "", connection: .connected, projects: [project])]))
        let early = Date(timeIntervalSince1970: 100), later = Date(timeIntervalSince1970: 200)
        store.apply(.upsert(a, .message(.init(id: "a-reply", role: .assistant, text: "A", timestamp: early, isStreaming: true)), sequence: 1))
        store.apply(.upsert(b, .message(.init(id: "b-reply", role: .assistant, text: "B", timestamp: later, isStreaming: true)), sequence: 1))
        func order() -> [String] {
            CompanionAgentTree.build(agents, sort: .recent, lastActivity: store.lastActivity(of:)).all.map(\.agent.name)
        }
        let changes = ConversationInvalidations()
        // What the project page sorts by, and what Search lists.
        withObservationTracking { _ = order(); _ = store.agentsNeedsYouFirst() } onChange: { changes.record() }
        store.apply(.textDelta(a, messageID: "a-reply", text: " chunk", sequence: 2))
        store.apply(.upsert(a, .message(.init(id: "a-reply", role: .assistant, text: "A chunk more", timestamp: early, isStreaming: true)), sequence: 3))
        store.apply(.streamFinished(a, messageID: "a-reply", sequence: 4))
        #expect(changes.count == 0)
        #expect(order() == ["b", "a"])
        store.apply(.upsert(a, .message(.init(id: "a-next", role: .assistant, text: "Done", timestamp: Date(timeIntervalSince1970: 300))), sequence: 5))
        #expect(changes.count == 1)
        #expect(order() == ["a", "b"])
        // A reset drops back to what the history holds now.
        store.apply(.timeline(a, items: [.message(.init(id: "old", role: .user, text: "Earlier", timestamp: early))], sequence: 6, reset: true))
        #expect(store.lastActivity(of: agents[0]) == early)
    }

    /// NFC and NFD spellings are `==` to Swift, but copy and selection must see the new bytes (#1287).
    @Test func respelledDisplayTextIsNeverTreatedAsUnchanged() {
        let nfc = "caf\u{00E9}", nfd = "cafe\u{0301}"
        #expect(nfc == nfd && !nfc.utf8.elementsEqual(nfd.utf8))
        #expect(CompanionExactKey(value: nfc) != CompanionExactKey(value: nfd))
        #expect(CompanionExactKey(value: AttributedString(nfc)) != CompanionExactKey(value: AttributedString(nfd)))
        #expect(CompanionExactKey(value: AttributedString(nfc)) == CompanionExactKey(value: AttributedString(nfc)))
        func differs(_ make: (String) -> CompanionTimelineItem, sourceLocation: SourceLocation = #_sourceLocation) {
            let before = make(nfc), after = make(nfd)
            #expect(before == after, sourceLocation: sourceLocation)
            #expect(!before.hasRawEqualFileInputs(to: after), sourceLocation: sourceLocation)
            #expect(before.hasRawEqualFileInputs(to: make(nfc)), sourceLocation: sourceLocation)
        }
        differs { .message(CompanionMessage(id: "m", role: .user, text: $0)) }
        differs { .message(CompanionMessage(id: "m", role: .user, text: "x", delivery: .failed($0))) }
        differs { .tool(CompanionTool(id: "t", name: "Run", summary: $0, state: .completed)) }
        differs { .tool(CompanionTool(id: "t", name: $0, summary: "", state: .completed)) }
        differs { .tool(CompanionTool(id: "t", name: "Run", summary: "", output: $0, state: .completed)) }
        differs { .approval(CompanionApproval(id: "a", toolName: "Bash", summary: $0)) }
        differs { .approval(CompanionApproval(id: "a", toolName: "Bash", summary: "s", title: $0)) }
        differs { .approval(CompanionApproval(id: "a", toolName: "Bash", summary: "s", detail: $0)) }
        differs { .notice(id: "n", text: $0) }
    }

    @Test func respelledApprovalReachesDecisionChromeAndHomeObservers() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        func approval(_ text: String) -> CompanionTimelineItem {
            .approval(CompanionApproval(id: "ask", toolName: "Bash", summary: text, title: text, detail: text))
        }
        store.apply(.upsert(a, approval("caf\u{00E9}"), sequence: 1))
        let decisions = ConversationInvalidations(), chrome = ConversationInvalidations(), home = ConversationInvalidations()
        withObservationTracking { _ = store.conversationDecisions(for: a) } onChange: { decisions.record() }
        withObservationTracking { _ = store.conversationChrome(for: a) } onChange: { chrome.record() }
        withObservationTracking { _ = store.homeDecisionItems } onChange: { home.record() }
        store.apply(.upsert(a, approval("cafe\u{0301}"), sequence: 2))
        #expect(decisions.count == 1 && chrome.count == 1 && home.count == 1)
        for items in [store.conversationDecisions(for: a).decisionItems,
                      store.conversationChrome(for: a).decisionItems, store.homeDecisionItems[a] ?? []] {
            guard case .approval(let value)? = items.first else { Issue.record("Expected an approval"); continue }
            for text in [value.summary, value.title ?? "", value.detail ?? ""] {
                #expect(text.utf8.elementsEqual("cafe\u{0301}".utf8))
            }
        }
    }

    @Test func streamAndToolUpdatesPreserveDecisionsUntilARespelledQuestionArrives() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        func question(_ label: String) -> CompanionTimelineItem {
            .question(.init(id: "ask", prompts: [.init(id: "prompt", text: "Choose",
                options: [.init(id: "a", label: label)], allowsMultiple: false, allowsFreeText: false)]))
        }
        let original = "caf\u{00E9}", replacement = "cafe\u{0301}"
        let approval = CompanionApproval(id: "approved", toolName: "Edit", summary: "Earlier", resolution: .allowed)
        store.apply(.timeline(a, items: [.approval(approval), question(original),
            .message(.init(id: "live", role: .assistant, text: "Hello", isStreaming: true))],
            sequence: 1, reset: true, sessionID: "current"))
        let changes = ConversationInvalidations()
        withObservationTracking { _ = store.conversationDecisions(for: a) } onChange: { changes.record() }
        store.apply(.textDelta(a, messageID: "live", text: " world", sequence: 2))
        store.apply(.upsert(a, .tool(.init(id: "tool", name: "Read", summary: "", state: .running)), sequence: 3))
        store.apply(.streamFinished(a, messageID: "live", sequence: 4))
        #expect(changes.count == 0)
        #expect(store.conversationDecisions(for: a).approvalsByID[approval.id] == approval)
        store.apply(.upsert(a, question(replacement), sequence: 5))
        #expect(changes.count == 1)
        for items in [store.conversationDecisions(for: a).decisionItems, store.conversationChrome(for: a).decisionItems] {
            guard case .question(let value)? = items.last else { Issue.record("Missing question"); continue }
            #expect(value.prompts.first?.options.first?.label.utf8.elementsEqual(replacement.utf8) == true)
        }
    }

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

    @Test func streamedUpsertsKeepControlsEqualToAFullProjectionOfTheirOwnConversation() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        func reply(_ id: String, _ text: String, streaming: Bool) -> CompanionTimelineItem {
            .message(.init(id: id, role: .assistant, text: text, isStreaming: streaming))
        }
        let approval = CompanionApproval(id: "approval", toolName: "Command", summary: "Run", options: [])
        store.apply(.timeline(a, items: [.message(.init(id: "shared", role: .user, text: "Go")), .approval(approval),
            .tool(.init(id: "tool", name: "Run", summary: "Run", state: .running))], sequence: 1, reset: true, sessionID: "a"))
        store.apply(.timeline(b, items: [reply("other", "B", streaming: true)], sequence: 1, reset: true, sessionID: "b"))
        let untouched = store.conversationChrome(for: b), contexts = store.fileStatContexts[b]
        let events: [CompanionEvent] = [
            .upsert(a, reply("one", "First", streaming: true), sequence: 2),
            .upsert(a, reply("one", "First chunk", streaming: true), sequence: 3),
            .upsert(a, reply("two", "Second", streaming: true), sequence: 4),
            .upsert(a, reply("one", "First chunk", streaming: false), sequence: 5),
            .upsert(a, reply("two", "Second", streaming: false), sequence: 6),
            // An assistant message taking a user message's id changes where the current turn starts.
            .upsert(a, reply("shared", "Taken over", streaming: false), sequence: 7)
        ]
        for event in events {
            store.apply(event)
            #expect(store.conversationChrome(for: a) == CompanionConversationChrome(store.conversation(for: a)))
        }
        #expect(store.conversationChrome(for: a).latestAssistantID == "two")
        #expect(store.conversationChrome(for: b) == untouched)
        #expect(store.fileStatContexts[b] == contexts && store.fileStatContexts[a]?.sessionID == "a")
    }

    @Test func toolUpsertsKeepControlsEqualToAFullProjection() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        func tool(_ id: String, _ name: String, _ state: CompanionTool.State) -> CompanionTimelineItem {
            .tool(.init(id: id, name: name, summary: name, state: state))
        }
        let approval = CompanionApproval(id: "approval", toolName: "Command", summary: "Run", options: [])
        store.apply(.timeline(a, items: [tool("early", "Early", .running), .message(.init(id: "user", role: .user, text: "Go")),
            .approval(approval), .message(.init(id: "same", role: .assistant, text: "One", isStreaming: true)),
            .message(.init(id: "same", role: .assistant, text: "Two"))], sequence: 1, reset: true, sessionID: "a"))
        let latest = store.conversationState(for: a).latestMessageAt
        // What the activity line names after each change: the newest running tool since your last message.
        let events: [(CompanionTimelineItem, String?)] = [
            (tool("early", "Renamed", .running), nil), (tool("first", "First", .running), "First"),
            (tool("second", "Second", .running), "Second"), (tool("second", "Second", .completed), "First"),
            (tool("first", "First again", .running), "First again"), (tool("first", "First again", .failed), nil)
        ]
        for (step, event) in events.enumerated() {
            store.apply(.upsert(a, event.0, sequence: step + 2))
            let chrome = store.conversationChrome(for: a)
            #expect(chrome == CompanionConversationChrome(store.conversation(for: a)))
            #expect(chrome.activity.currentToolName == event.1)
        }
        #expect(store.conversationChrome(for: a).decisionItems == [.approval(approval)])
        #expect(store.conversationState(for: a).latestMessageAt == latest)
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
