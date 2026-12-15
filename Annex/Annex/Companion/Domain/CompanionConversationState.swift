import Foundation
import Observation

/// Decision-scoped projection for approval/question controls and `canApprove`.
/// Streaming text chunks, new messages, and tool updates leave this value unchanged.
nonisolated struct CompanionConversationDecisionState: Equatable, Sendable {
    var sessionID: String?
    var isLoading: Bool
    var requiresResync: Bool
    var error: String?
    var decisionItems: [CompanionTimelineItem]
    var approvalsByID: [String: CompanionApproval]

    init(sessionID: String?, isLoading: Bool, requiresResync: Bool, error: String? = nil, decisionItems: [CompanionTimelineItem]) {
        self.sessionID = sessionID
        self.isLoading = isLoading
        self.requiresResync = requiresResync
        self.error = error
        self.decisionItems = decisionItems
        var byID: [String: CompanionApproval] = [:]
        for case .approval(let approval) in decisionItems where byID[approval.id] == nil {
            byID[approval.id] = approval
        }
        approvalsByID = byID
    }
}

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
            CompanionStreamWork.record?(.historyItemsRead(conversation.items.count))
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

private extension CompanionConversationState.NarrowUpdate {
    var canAppend: Bool { if case .reply = self { true } else { false } }
}

/// The store's conversations by agent. It remembers which one a write touched, so the work that follows a write
/// reads that conversation alone. Every mutation goes through a subscript.
nonisolated struct CompanionConversations: Sendable {
    private var values: [CompanionTarget: CompanionConversation] = [:]
    private var written: CompanionTarget?
    private var wroteSeveral = false
    /// The one conversation written since `forgetWrites`. Nil when that can't be told, as for a whole new value,
    /// and then every conversation must be read again.
    var soleWrite: CompanionTarget? { wroteSeveral ? nil : written }
    mutating func forgetWrites() { written = nil; wroteSeveral = false }
    private mutating func noteWrite(_ target: CompanionTarget) {
        if let written, written != target { wroteSeveral = true }
        written = target
    }
    var keys: Dictionary<CompanionTarget, CompanionConversation>.Keys { values.keys }

    subscript(_ target: CompanionTarget) -> CompanionConversation? {
        get { values[target] }
        _modify { noteWrite(target); yield &values[target] }
    }
    subscript(_ target: CompanionTarget, default fallback: @autoclosure () -> CompanionConversation) -> CompanionConversation {
        get { values[target] ?? fallback() }
        _modify { noteWrite(target); yield &values[target, default: fallback()] }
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
    /// Observed apart from `chrome` and `revision` so approval/question controls stay idle during streaming and tool runs.
    private(set) var decisionState: CompanionConversationDecisionState
    /// The newest message time here, observed apart from the history: ordering a list by activity is not redone for
    /// every streamed chunk, which keeps its message's time (#838).
    private(set) var latestMessageAt: Date?
    /// A change to one message's text or streaming state, which leaves tools and decisions as they were.
    enum NarrowUpdate { case delta(String), finished(String), reply(String, streaming: Bool) }

    init(_ value: CompanionConversation?) {
        self.value = value
        let initialChrome = CompanionConversationChrome(value ?? .init())
        chrome = initialChrome
        decisionState = .init(sessionID: initialChrome.sessionID, isLoading: initialChrome.isLoading,
                              requiresResync: initialChrome.requiresResync, error: initialChrome.error,
                              decisionItems: initialChrome.decisionItems)
        latestMessageAt = value.flatMap { Self.latestMessageTime(in: $0.items) }
    }

    private static func latestMessageTime(in items: [CompanionTimelineItem]) -> Date? {
        items.compactMap { if case .message(let message) = $0 { message.timestamp } else { nil } }.max()
    }

    var snapshot: CompanionConversation { _ = revision; return value ?? .init() }

    func replace(with next: CompanionConversation?, update: NarrowUpdate?) {
        if value == nil, next == nil { return }
        if let value, let next, value.itemsRevision == next.itemsRevision,
           value.historyRevision == next.historyRevision, value.isLoading == next.isLoading,
           value.isLoaded == next.isLoaded, value.error == next.error,
           value.hasEarlierMessages == next.hasEarlierMessages, value.lastSequence == next.lastSequence,
           value.requiresResync == next.requiresResync, value.sessionID == next.sessionID { return }
        var nextChrome: CompanionConversationChrome
        var nextLatest = latestMessageAt
        if let value, let next, value.itemsRevision == next.itemsRevision {
            // Sequence, load and error writes leave the history alone.
            nextChrome = .init(next, preservingItems: chrome)
        } else if let value, let next, let update, !chrome.hasDuplicateMessageIDs,
                  next.items.count == value.items.count || (next.items.count == value.items.count + 1 && update.canAppend) {
            // A first delta that inserts a new row falls through, so the full projection reads it.
            let appended = next.items.count != value.items.count
            nextChrome = .init(next, preservingItems: chrome)
            switch update {
            case .delta(let id) where nextChrome.assistantStreams[id] == false: nextChrome.assistantStreams[id] = true
            case .finished(let id) where nextChrome.assistantStreams[id] == true: nextChrome.assistantStreams[id] = false
            case .reply(let id, let streaming):
                if appended { nextChrome.latestAssistantID = id }
                if case .message(let message)? = next.items.last(where: { if case .message(let message) = $0 { message.id == id } else { false } }) {
                    nextLatest = [nextLatest, message.timestamp].compactMap { $0 }.max()
                }
                if nextChrome.assistantStreams[id] != streaming { nextChrome.assistantStreams[id] = streaming }
            default: break
            }
        } else {
            nextChrome = .init(next ?? .init())
            nextLatest = next.flatMap { Self.latestMessageTime(in: $0.items) }
        }
        value = next
        if chrome != nextChrome { chrome = nextChrome }
        if nextChrome.sessionID != decisionState.sessionID
            || nextChrome.isLoading != decisionState.isLoading
            || nextChrome.requiresResync != decisionState.requiresResync
            || nextChrome.error != decisionState.error
            || nextChrome.decisionItems != decisionState.decisionItems {
            decisionState = .init(sessionID: nextChrome.sessionID, isLoading: nextChrome.isLoading,
                                  requiresResync: nextChrome.requiresResync, error: nextChrome.error,
                                  decisionItems: nextChrome.decisionItems)
        }
        if latestMessageAt != nextLatest { latestMessageAt = nextLatest }
        revision &+= 1
    }
}
