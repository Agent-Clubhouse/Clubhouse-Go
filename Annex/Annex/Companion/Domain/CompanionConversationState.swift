import Foundation
import Observation

/// Values the surrounding controls actually display. Assistant text and stream sequence numbers
/// do not change these values; a tool/decision, lifecycle or session change still does.
nonisolated struct CompanionConversationChrome: Equatable, Sendable {
    var isLoading: Bool
    var isLoaded: Bool
    var error: String?
    var hasEarlierMessages: Bool
    var requiresResync: Bool
    var sessionID: String?
    var itemCount: Int
    var activity: CompanionChatActivity.Snapshot
    var decisionItems: [CompanionTimelineItem]
    var latestAssistantID: String?
    var assistantStreams: [String: Bool]
    var hasDuplicateMessageIDs: Bool
    var hasStreamingAssistant: Bool { assistantStreams.values.contains(true) }

    init(_ conversation: CompanionConversation, preservingItems previous: Self? = nil) {
        isLoading = conversation.isLoading
        isLoaded = conversation.isLoaded
        error = conversation.error
        hasEarlierMessages = conversation.hasEarlierMessages
        requiresResync = conversation.requiresResync
        sessionID = conversation.sessionID
        itemCount = conversation.items.count
        activity = previous?.activity ?? .init(items: conversation.items)
        decisionItems = previous?.decisionItems ?? conversation.items.filter {
            switch $0 { case .approval, .question: true; default: false }
        }
        if let previous {
            latestAssistantID = previous.latestAssistantID
            assistantStreams = previous.assistantStreams
            hasDuplicateMessageIDs = previous.hasDuplicateMessageIDs
        } else {
            latestAssistantID = nil
            assistantStreams = [:]
            hasDuplicateMessageIDs = false
            var seen: Set<String> = []
            for case .message(let message) in conversation.items {
                if !seen.insert(message.id).inserted { hasDuplicateMessageIDs = true }
                guard message.role == .assistant else { continue }
                latestAssistantID = message.id
                assistantStreams[message.id] = message.isStreaming || assistantStreams[message.id] == true
            }
        }
    }
}

/// A stable observation identity per target. The public read API still returns immutable value
/// snapshots; views that display only controls subscribe to the smaller chrome projection.
@MainActor @Observable final class CompanionConversationState {
    // Value snapshots only; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    @ObservationIgnored private var value: CompanionConversation?
    private var revision: UInt64 = 0
    private(set) var chrome: CompanionConversationChrome
    enum TextUpdate { case delta(String), finished(String) }

    init(_ value: CompanionConversation?) {
        self.value = value
        chrome = .init(value ?? .init())
    }

    var snapshot: CompanionConversation { _ = revision; return value ?? .init() }

    func replace(with next: CompanionConversation?, textUpdate: TextUpdate?) {
        if value == nil, next == nil { return }
        if let value, let next, value.itemsRevision == next.itemsRevision,
           value.historyRevision == next.historyRevision, value.isLoading == next.isLoading,
           value.isLoaded == next.isLoaded, value.error == next.error,
           value.hasEarlierMessages == next.hasEarlierMessages, value.lastSequence == next.lastSequence,
           value.requiresResync == next.requiresResync, value.sessionID == next.sessionID { return }
        // textDelta/streamFinished can change text and streaming state, never a tool/decision.
        // A first delta that inserts a new row must still publish the changed item count.
        let keepItems = textUpdate != nil && !chrome.hasDuplicateMessageIDs && value?.items.count == next?.items.count
        var nextChrome = CompanionConversationChrome(next ?? .init(), preservingItems: keepItems ? chrome : nil)
        if keepItems, value?.itemsRevision != next?.itemsRevision {
            switch textUpdate {
            case .delta(let id) where nextChrome.assistantStreams[id] == false: nextChrome.assistantStreams[id] = true
            case .finished(let id) where nextChrome.assistantStreams[id] == true: nextChrome.assistantStreams[id] = false
            default: break
            }
        }
        value = next
        if chrome != nextChrome { chrome = nextChrome }
        revision &+= 1
    }
}
