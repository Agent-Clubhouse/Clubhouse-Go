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

    init(_ chrome: CompanionConversationChrome) {
        sessionID = chrome.sessionID
        isLoading = chrome.isLoading
        requiresResync = chrome.requiresResync
        error = chrome.error
        decisionItems = chrome.decisionItems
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
    var nextBeforeSequence: Int64?
    var isLoadingEarlier: Bool
    var earlierError: String?
    var requiresResync: Bool
    var sessionID: String?
    var itemCount: Int
    var activity: CompanionChatActivity.Snapshot
    var decisionItems: [CompanionTimelineItem]
    var latestAssistantID: String?
    var assistantStreams: [String: Bool]
    var hasDuplicateMessageIDs: Bool
    var hasStreamingAssistant: Bool { assistantStreams.values.contains(true) }
    /// An older page can join this chat now, without a retry.
    var canLoadEarlierInline: Bool {
        hasEarlierMessages && nextBeforeSequence != nil && !isLoadingEarlier && earlierError == nil
            && itemCount < CompanionConversation.maximumInlineItems
    }
    /// A failed page can be asked for again. Past the limit, or with nowhere to read from, the archive has the rest.
    var canRetryEarlier: Bool {
        earlierError != nil && hasEarlierMessages && nextBeforeSequence != nil && itemCount < CompanionConversation.maximumInlineItems
    }
    func hasSamePaging(as conversation: CompanionConversation) -> Bool {
        hasEarlierMessages == conversation.hasEarlierMessages && nextBeforeSequence == conversation.nextBeforeSequence
            && isLoadingEarlier == conversation.isLoadingEarlier && earlierError == conversation.earlierError
    }

    init(_ conversation: CompanionConversation, preservingItems previous: Self? = nil) {
        isLoading = conversation.isLoading
        isLoaded = conversation.isLoaded
        error = conversation.error
        hasEarlierMessages = conversation.hasEarlierMessages
        nextBeforeSequence = conversation.nextBeforeSequence
        isLoadingEarlier = conversation.isLoadingEarlier
        earlierError = conversation.earlierError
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
    var isMessageOnly: Bool {
        switch self {
        case .delta, .finished, .reply: true
        case .tool: false
        }
    }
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
    private struct SnapshotMeta {
        let itemsRevision: UUID
        let historyRevision: UUID
        let isLoading: Bool
        let isLoaded: Bool
        let error: String?
        let hasEarlierMessages: Bool
        let lastSequence: Int?
        let requiresResync: Bool
        let sessionID: String?
        let itemCount: Int

        init(_ conversation: CompanionConversation) {
            itemsRevision = conversation.itemsRevision
            historyRevision = conversation.historyRevision
            isLoading = conversation.isLoading
            isLoaded = conversation.isLoaded
            error = conversation.error
            hasEarlierMessages = conversation.hasEarlierMessages
            lastSequence = conversation.lastSequence
            requiresResync = conversation.requiresResync
            sessionID = conversation.sessionID
            itemCount = conversation.items.count
        }
    }
    /// Scalar metadata only (never retaining `CompanionConversation.items`) so in-place streaming mutations on
    /// `CompanionStore.conversations` stay uniquely referenced and avoid O(N) Array copy-on-write per chunk.
    @ObservationIgnored private var meta: SnapshotMeta?
    private var revision: UInt64 = 0
    /// Bumps on structural transcript changes (appends, finish/start streaming, tools, approvals, loads),
    /// staying quiet across in-place streaming text deltas so the transcript waits for the single
    /// off-main markdown receipt pass instead of projecting twice per chunk (Refs #1252).
    private var structuralRevision: UInt64 = 0
    private(set) var chrome: CompanionConversationChrome
    /// Observed apart from `chrome` and `revision` so approval/question controls stay idle during streaming and tool runs.
    private(set) var decisionState: CompanionConversationDecisionState
    /// The newest message time here, observed apart from the history: ordering a list by activity is not redone for
    /// every streamed chunk, which keeps its message's time (#838).
    private(set) var latestMessageAt: Date?
    /// File paths extracted from completed tool outputs, keyed by tool ID.
    /// Backed by `@ObservationIgnored` storage and published via `withMutation` so canonically equal
    /// but UTF-8 byte-different path updates (e.g. NFC -> NFD) still notify observers instead of
    /// being dropped by `@Observable`'s synthesized `Equatable` setter (Refs #1229, #1239).
    @ObservationIgnored private var storedCompletedToolFilePaths: [String: [String]] = [:]
    var completedToolFilePaths: [String: [String]] {
        access(keyPath: \.completedToolFilePaths)
        return storedCompletedToolFilePaths
    }
    @ObservationIgnored private var completedToolOutputs: [String: String] = [:]
    @ObservationIgnored private var completedToolFileImages: [String: [String]] = [:]
    @ObservationIgnored private var hasDuplicateToolIDs: Bool = false
    /// A change to one message's text/streaming state or a single tool upsert.
    enum NarrowUpdate { case delta(String), finished(String), reply(String, streaming: Bool), tool(CompanionTool) }

    init(_ value: CompanionConversation?) {
        self.meta = value.map(SnapshotMeta.init)
        let initialChrome = CompanionConversationChrome(value ?? .init())
        chrome = initialChrome
        decisionState = .init(initialChrome)
        latestMessageAt = value.flatMap { Self.latestMessageTime(in: $0.items) }
        reconcileCompletedToolFilePaths(in: value?.items ?? [])
    }

    private static func latestMessageTime(in items: [CompanionTimelineItem]) -> Date? {
        items.compactMap { if case .message(let message) = $0 { message.timestamp } else { nil } }.max()
    }

    /// File references extracted from a single completed tool's output and any `.file` entries in `tool.images`.
    nonisolated static func completedFilePaths(for tool: CompanionTool) -> [String] {
        guard tool.state == .completed else { return [] }
        let hasFileImage = tool.images.contains { if case .file = $0 { true } else { false } }
        guard !(tool.output ?? "").isEmpty || hasFileImage else { return [] }
        CompanionStreamWork.record?(.completedToolPathScan)
        return CompanionContentReference.references(in: .tool(tool)).compactMap { reference in
            guard case .file(let path) = reference else { return nil }
            return path
        }
    }

    private nonisolated static func fileImagePaths(in tool: CompanionTool) -> [String] {
        guard !tool.images.isEmpty else { return [] }
        return tool.images.compactMap { reference in
            guard case .file(let path) = reference else { return nil }
            return path
        }
    }

    var liveRevision: UInt64 { revision }
    func observeSnapshot() { _ = revision }
    func observeTranscriptSnapshot() { _ = structuralRevision }

    func replace(with next: CompanionConversation?, update: NarrowUpdate?,
                 previousMessage: (index: Int, message: CompanionMessage)? = nil) {
        if meta == nil, next == nil { return }
        if let meta, let next, meta.itemsRevision == next.itemsRevision,
           meta.historyRevision == next.historyRevision, meta.isLoading == next.isLoading,
           meta.isLoaded == next.isLoaded, meta.error == next.error,
           chrome.hasSamePaging(as: next), meta.lastSequence == next.lastSequence,
           meta.requiresResync == next.requiresResync, meta.sessionID == next.sessionID { return }
        var nextChrome: CompanionConversationChrome
        var nextLatest = latestMessageAt
        var rebuiltDecisions = false
        let itemsUnchanged = meta != nil && next != nil && meta?.itemsRevision == next?.itemsRevision
        if itemsUnchanged, let next {
            // Sequence, load and error writes leave the history alone.
            nextChrome = .init(next, preservingItems: chrome)
        } else if let meta, let next, let update, update.isMessageOnly, !chrome.hasDuplicateMessageIDs,
                  next.items.count == meta.itemCount || (next.items.count == meta.itemCount + 1 && update.canAppend) {
            // A first delta that inserts a new row falls through, so the full projection reads it.
            let appended = next.items.count != meta.itemCount
            nextChrome = .init(next, preservingItems: chrome)
            switch update {
            case .delta(let id) where nextChrome.assistantStreams[id] == false: nextChrome.assistantStreams[id] = true
            case .finished(let id) where nextChrome.assistantStreams[id] == true: nextChrome.assistantStreams[id] = false
            case .reply(let id, let streaming):
                if appended { nextChrome.latestAssistantID = id }
                if let message = next.lastMessage(withID: id) {
                    nextLatest = [nextLatest, message.timestamp].compactMap { $0 }.max()
                }
                if nextChrome.assistantStreams[id] != streaming { nextChrome.assistantStreams[id] = streaming }
            default: break
            }
        } else if case .tool? = update, meta != nil, let next {
            // One tool changes the count and the current tool; messages, approvals and questions stay as they were.
            nextChrome = .init(next, preservingItems: chrome)
            nextChrome.activity = .init(items: next.items, approvals: chrome.activity.approvals)
        } else {
            nextChrome = .init(next ?? .init())
            // Only a full projection can replace the decision array. Narrow updates keep its exact bytes.
            rebuiltDecisions = true
            nextLatest = next.flatMap { Self.latestMessageTime(in: $0.items) }
        }
        if !itemsUnchanged {
            if let update, update.isMessageOnly {
                // Message text/streaming mutations never add, remove or modify tool items.
            } else if case .tool(let tool)? = update, let meta, let next, !hasDuplicateToolIDs,
                      next.items.count == meta.itemCount || next.items.count == meta.itemCount + 1 {
                updateCompletedToolFilePaths(for: tool)
            } else {
                reconcileCompletedToolFilePaths(in: next?.items ?? [])
            }
        }
        let sameMetadata = meta != nil && next != nil
            && meta?.historyRevision == next?.historyRevision
            && meta?.isLoading == next?.isLoading
            && meta?.isLoaded == next?.isLoaded
            && meta?.error == next?.error
            && next.map { chrome.hasSamePaging(as: $0) } == true
            && meta?.requiresResync == next?.requiresResync
            && meta?.sessionID == next?.sessionID
        let isInPlaceStreamingUpdate: Bool
        if sameMetadata, let meta, let next, !chrome.hasDuplicateMessageIDs, next.items.count == meta.itemCount,
           nextChrome == chrome, nextLatest == latestMessageAt {
            if itemsUnchanged {
                isInPlaceStreamingUpdate = true
            } else {
                let candidateID: String? = switch update {
                case .delta(let id)? where chrome.assistantStreams[id] == true: id
                case .reply(let id, true)? where chrome.assistantStreams[id] == true: id
                default: nil
                }
                if let candidateID,
                   let previous = previousMessage, previous.message.id == candidateID,
                   let updated = next.lastMessageEntry(withID: candidateID),
                   previous.index == updated.index,
                   previous.message.isSameLineageTextOnlyAppend(to: updated.message) {
                    isInPlaceStreamingUpdate = true
                } else {
                    isInPlaceStreamingUpdate = false
                }
            }
        } else {
            isInPlaceStreamingUpdate = false
        }
        meta = next.map(SnapshotMeta.init)
        // `@Observable` skips notifications for canonically equal values, so a respelled (NFC/NFD)
        // approval or question is published with an explicit mutation (Refs #1287).
        let sameDecisionText = !rebuiltDecisions || Self.sameDecisionText(chrome.decisionItems, nextChrome.decisionItems)
        if chrome != nextChrome { chrome = nextChrome }
        else if !sameDecisionText { withMutation(keyPath: \.chrome) { chrome = nextChrome } }
        if nextChrome.sessionID != decisionState.sessionID
            || nextChrome.isLoading != decisionState.isLoading
            || nextChrome.requiresResync != decisionState.requiresResync
            || nextChrome.error != decisionState.error
            || (rebuiltDecisions && nextChrome.decisionItems != decisionState.decisionItems) {
            decisionState = .init(nextChrome)
        } else if !sameDecisionText {
            withMutation(keyPath: \.decisionState) {
                decisionState = CompanionConversationDecisionState(nextChrome)
            }
        }
        if latestMessageAt != nextLatest { latestMessageAt = nextLatest }
        revision &+= 1
        if !isInPlaceStreamingUpdate { structuralRevision &+= 1 }
    }

    static func sameDecisionText(_ lhs: [CompanionTimelineItem], _ rhs: [CompanionTimelineItem]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { $0.hasRawEqualFileInputs(to: $1) }
    }

    nonisolated static func sameUTF8Paths(_ lhs: [String]?, _ rhs: [String]?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { CompanionRawPath.sameUTF8($0, $1) }
    }

    nonisolated static func sameUTF8PathMap(_ lhs: [String: [String]], _ rhs: [String: [String]]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return lhs.allSatisfy { key, value in sameUTF8Paths(value, rhs[key]) }
    }

    private func updateCompletedToolFilePaths(for tool: CompanionTool) {
        guard tool.state == .completed else {
            completedToolOutputs.removeValue(forKey: tool.id)
            completedToolFileImages.removeValue(forKey: tool.id)
            if storedCompletedToolFilePaths[tool.id] != nil {
                withMutation(keyPath: \.completedToolFilePaths) {
                    _ = storedCompletedToolFilePaths.removeValue(forKey: tool.id)
                }
            }
            return
        }
        let output = tool.output ?? ""
        let fileImages = Self.fileImagePaths(in: tool)
        if let existingOutput = completedToolOutputs[tool.id],
           CompanionRawPath.sameUTF8(existingOutput, output),
           Self.sameUTF8Paths(completedToolFileImages[tool.id] ?? [], fileImages) {
            return
        }
        completedToolOutputs[tool.id] = output
        if fileImages.isEmpty { completedToolFileImages.removeValue(forKey: tool.id) }
        else { completedToolFileImages[tool.id] = fileImages }
        let paths = Self.completedFilePaths(for: tool)
        if paths.isEmpty {
            if storedCompletedToolFilePaths[tool.id] != nil {
                withMutation(keyPath: \.completedToolFilePaths) {
                    _ = storedCompletedToolFilePaths.removeValue(forKey: tool.id)
                }
            }
        } else if !Self.sameUTF8Paths(storedCompletedToolFilePaths[tool.id], paths) {
            withMutation(keyPath: \.completedToolFilePaths) {
                storedCompletedToolFilePaths[tool.id] = paths
            }
        }
    }

    private func reconcileCompletedToolFilePaths(in items: [CompanionTimelineItem]) {
        let canReuseCache = !hasDuplicateToolIDs
        var nextOutputs: [String: String] = [:]
        var nextFileImages: [String: [String]] = [:]
        var nextPaths: [String: [String]] = [:]
        var seenToolIDs: Set<String> = []
        var seenCompletedToolIDs: Set<String> = []
        var duplicates = false
        for item in items {
            guard case .tool(let tool) = item else { continue }
            if !seenToolIDs.insert(tool.id).inserted { duplicates = true }
            guard tool.state == .completed else {
                // A later non-completed entry for a duplicate tool ID leaves any earlier completed entry alone.
                continue
            }
            let firstCompletedForID = seenCompletedToolIDs.insert(tool.id).inserted
            let output = tool.output ?? ""
            let fileImages = Self.fileImagePaths(in: tool)
            if canReuseCache, firstCompletedForID,
               let existingOutput = completedToolOutputs[tool.id],
               CompanionRawPath.sameUTF8(existingOutput, output),
               Self.sameUTF8Paths(completedToolFileImages[tool.id] ?? [], fileImages) {
                nextOutputs[tool.id] = existingOutput
                if !fileImages.isEmpty { nextFileImages[tool.id] = fileImages }
                if let existingPaths = storedCompletedToolFilePaths[tool.id] {
                    nextPaths[tool.id] = existingPaths
                }
            } else {
                nextOutputs[tool.id] = output
                if fileImages.isEmpty { nextFileImages.removeValue(forKey: tool.id) }
                else { nextFileImages[tool.id] = fileImages }
                let paths = Self.completedFilePaths(for: tool)
                if !paths.isEmpty { nextPaths[tool.id] = paths }
            }
        }
        hasDuplicateToolIDs = duplicates
        // Never retain per-ID input caches when duplicate tool IDs were present: a later reload
        // removing one occurrence must not reuse another occurrence's cached paths.
        completedToolOutputs = duplicates ? [:] : nextOutputs
        completedToolFileImages = duplicates ? [:] : nextFileImages
        if !Self.sameUTF8PathMap(storedCompletedToolFilePaths, nextPaths) {
            withMutation(keyPath: \.completedToolFilePaths) {
                storedCompletedToolFilePaths = nextPaths
            }
        }
    }
}
