import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Reduces the desktop's versioned rich-chat contract into native presentation.
/// `lastSequence` is session-local; Annex's global websocket sequence never enters it.
nonisolated struct CompanionChatProjector {
    var sessionID: String?
    /// Identifies the current run even when it restarts inside the same session.
    var sessionStartSequence: Int?
    var lastSequence = 0
    private(set) var items: [CompanionTimelineItem] = []
    private var itemIndices: [String: Int] = [:]
    /// Rows upserted as streaming since the last turn ended, so ending a turn doesn't scan the whole chat.
    private var streamingItemIDs: Set<String> = []
    var status: CompanionAgentStatus = .idle
    var capabilities: CompanionCapabilities = []
    var model: String?
    /// When the running turn started (`turn_started`), for the header's elapsed time.
    var turnStartedAt: Date?
    var contextUsage: CompanionContextUsage?
    /// CLI version, effort, permission level and MCP servers, for Agent details.
    var session = CompanionSessionFacts()
    var commandIDsByMessage: [String: String] = [:]
    var queueStateSequence: Int64 = 0
    var queuedMessageIDs: Set<String> = []
    /// Keep submission boundaries so a third join rebuilds the desktop's section labels, not a nested burst.
    private var queuedContentParts: [String: [[AnnexJSON]]] = [:]
    /// Old saved transcripts can predate queue_state and infer a native dispatch from turn_started.
    /// Live projections always require the current explicit queue contract.
    var allowsHistoricalQueueInference = false
    private var sessionQueue: String?
    private var runtimeOwnedMessageIDs: Set<String> = []
    /// Messages settled to `.failed` only by local session-end abandonment (not an explicit runtime terminal transition).
    private var settledBySessionEndIDs: Set<String> = []
    /// Messages explicitly removed by `queue_state(removed)` / `queue_removed` so stale membership lists never resurrect them.
    private var terminalRemovedIDs: Set<String> = []
    var queueRemovalSupported = false
    /// What this transcript heard about rows it doesn't have, because they're on an older page. `prepend` settles them.
    private var loose = LooseEnds()
    /// The composer's model, effort and level, folded from this session's events. Shown only while the session is live.
    var controls = CompanionChatControls()
    /// The sequence of the latest `session_info` that listed efforts, so a model switch can wait for the new list.
    var effortsSequence = 0
    /// The composer's `/` menu: the session's latest `commands_available`, or the snapshot's `slashCommands`.
    var slashCommands: [CompanionSlashCommand] = []

    /// Decode parts independently so a bad neighbour cannot hide a valid message. Unknown fields are additive.
    private static func routedParts(_ value: AnnexJSON?) -> [CompanionRoutedMessagePart] {
        value.arrayValue.compactMap { part in
            guard let text = part["text"]?.string else { return nil }
            var sender: CompanionRoutedMessagePart.Sender?
            // Attribution is best effort: malformed metadata must never discard a message's valid text.
            if let raw = part["sender"], let name = raw["name"]?.string,
               !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               raw["agentId"] == nil || raw["agentId"] == .null || raw["agentId"]?.string != nil {
                sender = .init(agentID: raw["agentId"]?.string, name: name)
            }
            let fromClubhouse = part["fromClubhouse"] == .bool(true)
            return .init(sender: sender, fromClubhouse: fromClubhouse, text: text)
        }
    }

    #if DEBUG
    /// Lets a test hold one load's replay open. Bound around that load only.
    @TaskLocal static var replayGate: (@Sendable () async -> Void)?
    #endif

    /// Replays a whole chat snapshot. A long chat has thousands of events, so this never runs on the main thread.
    /// The caller adds what only the live connection knows: command ids, host capabilities and buffered events.
    @concurrent static func replaying(_ snapshot: AnnexJSON) async -> Self {
        #if DEBUG
        await replayGate?()
        #endif
        var projection = Self()
        // A dead transcript describes its own queue era; today's host capability cannot govern its fallback.
        projection.allowsHistoricalQueueInference = snapshot["readOnly"].boolValue
        projection.sessionID = snapshot["sessionId"]?.string
        // Queue kind must be known before replaying turn_started from a snapshot tail.
        if let caps = snapshot["capabilities"], caps != .null { projection.updateCapabilities(caps) }
        for event in snapshot["events"].arrayValue where projection.sessionID == nil || event["sessionId"]?.string == projection.sessionID { projection.apply(event) }
        projection.settle(on: snapshot)
        return projection
    }

    /// This transcript with the events after it (`chatDelta`), also off the main thread. The last page says how the chat
    /// stands once they've all happened.
    @concurrent func appending(_ pages: [AnnexJSON]) async -> Self {
        var projection = self
        projection.allowsHistoricalQueueInference = false
        for page in pages {
            for event in page["events"].arrayValue where event["sessionId"]?.string == projection.sessionID { projection.apply(event) }
        }
        if let last = pages.last { projection.settle(on: last) }
        return projection
    }

    /// An older page on its own, also off the main thread, for `prepend`. What the desktop says of the chat now belongs to
    /// the live transcript, so only the page's events are read.
    @concurrent static func replayingEarlier(_ page: AnnexJSON, sessionID: String, before: Int64) async -> Self {
        #if DEBUG
        await replayGate?()
        #endif
        var projection = Self()
        projection.allowsHistoricalQueueInference = page["readOnly"].boolValue
        projection.sessionID = sessionID
        if let caps = page["capabilities"], caps != .null { projection.updateCapabilities(caps) }
        for event in page["events"].arrayValue where event["sessionId"]?.string == sessionID {
            if let sequence = event["seq"]?.integer, sequence < before { projection.apply(event) }
        }
        return projection
    }

    /// How the desktop says the chat stands after the events it sent.
    private mutating func settle(on snapshot: AnnexJSON) {
        for event in snapshot["pendingPermissions"].arrayValue + snapshot["pendingQuestions"].arrayValue where sessionID == nil || event["sessionId"]?.string == sessionID {
            apply(event, allowOlderPending: true)
        }
        if let caps = snapshot["capabilities"], caps != .null { updateCapabilities(caps) }
        // The desktop's own fold is authoritative; live events after it fold on top.
        if let controls = CompanionChatControls(snapshot: snapshot["chatControls"]) { self.controls = controls }
        // The desktop's list stands even when the page of events doesn't reach back to commands_available.
        if case .array? = snapshot["slashCommands"] { slashCommands = CompanionSlashCommand.list(snapshot["slashCommands"]) }
        applyQueueSnapshot(snapshot)
        status = Self.status(snapshot["state"]?.string)
        // A settled turn keeps no start time, and nothing is still streaming into it.
        if status != .working && status != .approval && status != .waiting { turnStartedAt = nil }
        if status != .working { finishStreams() }
    }

    /// Replays every event loaded so far from a saved session, also off the main thread: each earlier page replays them all.
    @concurrent static func replayingSaved(_ events: [Int64: AnnexJSON], settlingQueue: Bool) async -> Self {
        var projection = Self()
        // Saved sessions may predate queue_state; preserve their original turn-boundary rendering.
        projection.allowsHistoricalQueueInference = true
        for (_, event) in events.sorted(by: { $0.key < $1.key }) { projection.apply(event) }
        // Settle after replay, so turn boundaries and late delivery acknowledgments can still clear a row
        // before it is marked unknown.
        if settlingQueue { projection.settleQueuedMessages() }
        return projection
    }

    /// Keeps the command ids this phone matched to its own messages, for echoes that don't carry one.
    mutating func restoreCommandIDs(_ ids: [String: String]) {
        commandIDsByMessage = ids
        for (messageID, commandID) in ids {
            mutateMessage(id: messageID) { if $0.role == .user && $0.clientCommandID == nil { $0.clientCommandID = commandID } }
        }
    }

    private mutating func mutateMessage(id: String, _ body: (inout CompanionMessage) -> Void) {
        guard let index = itemIndices["message:\(id)"], case .message(var message) = items[index] else { return }
        body(&message)
        items[index] = .message(message)
    }

    private static func timestamp(_ event: AnnexJSON) -> Date? {
        event["ts"]?.integer.map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }

    mutating func apply(_ event: AnnexJSON, allowOlderPending: Bool = false) {
        guard let session = event["sessionId"]?.string,
              let sequence = event["seq"]?.integer, let type = event["type"]?.string else { return }
        if sessionID != session {
            let savedCommands = sessionID == nil ? commandIDsByMessage : [:]
            let (previousStatus, historical) = (status, allowsHistoricalQueueInference)
            self = Self()
            sessionID = session; status = previousStatus; allowsHistoricalQueueInference = historical; commandIDsByMessage = savedCommands
        }
        guard allowOlderPending || sequence > lastSequence else { return }
        lastSequence = max(lastSequence, Int(sequence))
        let data = event["data"] ?? .object([:])
        controls.apply(type: type, data: data)
        if type == "session_info", data["efforts"] != nil { effortsSequence = Int(sequence) }
        let time = Self.timestamp(event)
        switch type {
        case "session_started", "session_info":
            // Another run in the same session can follow a crash with no session_ended (or resumed flag).
            if type == "session_started" {
                sessionStartSequence = Int(sequence)
                settleQueuedMessages()
                status = .idle; turnStartedAt = nil; finishStreams()
            }
            if let caps = data["capabilities"] { updateCapabilities(caps) }
            if let model = data["model"]?.string { self.model = model }
            applySessionFacts(data)
        case "session_state":
            status = Self.status(data["state"]?.string)
            if status != .working && status != .approval && status != .waiting { turnStartedAt = nil }
        case "turn_started":
            status = .working; turnStartedAt = time ?? turnStartedAt
            if data["trigger"]?.string != "system" { loose.turnStarted = true; consumeNativeQueueHead() }
        case "turn_ended":
            turnStartedAt = nil
            // A cancelled turn leaves the session alive between turns, which the desktop shows as Done.
            status = data["stopReason"]?.string == "error" ? .failed : .idle
            finishStreams()
        case "session_ended":
            // An idle timeout puts the agent to sleep; it resumes on the next message or a wake.
            switch data["reason"]?.string { case "error": endSession(.failed); case "idle_timeout": endSession(.sleeping); default: endSession(.stopped) }
        case "user_message":
            applyUserMessage(data, time: time)
        case "queue_state":
            guard sequence > queueStateSequence else { return }
            queueStateSequence = sequence
            let incomingQueued = Set(data["queuedMessageIds"].arrayValue.compactMap(\.string))
            let transition = data["transition"]
            let transitionIDs = Set((transition?["messageIds"]).arrayValue.compactMap(\.string))
            runtimeOwnedMessageIDs.formUnion(incomingQueued.union(transitionIDs))
            let normalized = transition.flatMap(Self.normalizeQueueTransition)
            queuedMessageIDs = incomingQueued.filter { !isTerminalQueueID($0) }
            if let state = normalized {
                if state == .removed {
                    // Removal only drops still-queued/non-terminal rows; already delivery_unknown/terminal rows remain in the timeline.
                    let removable = transitionIDs.filter { id in
                        guard let existing = message(id: id) else { return true }
                        return existing.queueState?.isTerminal != true
                    }
                    queuedMessageIDs.subtract(transitionIDs)
                    terminalRemovedIDs.formUnion(removable)
                    applyQueueMembership()
                    removeQueuedRows(removable)
                    return
                }
                applyQueueMembership()
                let queued = queuedMessageIDs
                for id in transitionIDs {
                    if message(id: id) == nil, loose.queueStates[id]?.isTerminal != true { loose.queueStates[id] = state }
                    let wasSettledBySessionEnd = settledBySessionEndIDs.contains(id)
                    var clearContent = false
                    var clearSettledMark = false
                    var removeFromQueued = false
                    mutateMessage(id: id) { message in
                        if case .deliveryUnknown(let existingDurable) = message.queueState {
                            // Fence (Desktop queue-state.ts): once delivery_unknown, ignore queued/dispatching/delivered/failed.
                            // Only another delivery_unknown gets through, and it can only upgrade unsaved -> durable.
                            if case .deliveryUnknown(let incomingDurable) = state, !existingDurable && incomingDurable {
                                message.queueState = .deliveryUnknown(durable: true)
                            }
                            clearContent = true
                            return
                        }
                        if let current = message.queueState, current.isTerminal {
                            // A row abandoned only by local session end may still be reconciled by a late explicit
                            // delivered or delivery_unknown transition, and an explicit failed transition promotes it
                            // to an authoritative failure so a later delivered cannot override it.
                            if current == .failed && wasSettledBySessionEnd {
                                if state == .delivered || state.isDeliveryUnknown {
                                    clearSettledMark = true
                                    message.queueState = state
                                } else if state == .failed {
                                    clearSettledMark = true
                                }
                            }
                            clearContent = true
                            return
                        }
                        if state.isTerminal {
                            removeFromQueued = true
                            clearSettledMark = true
                            message.queueState = state
                        } else {
                            message.queueState = queued.contains(message.id) ? .queued : state == .queued ? .submitted : state
                        }
                        clearContent = !Self.isPending(message)
                    }
                    if removeFromQueued { queuedMessageIDs.remove(id) }
                    if clearSettledMark { settledBySessionEndIDs.remove(id) }
                    if clearContent { queuedContentParts[id] = nil }
                }
                releaseCompletedQueueContent()
                return
            }
            applyQueueMembership()
            releaseCompletedQueueContent()
        case "queue_removed":
            // Legacy event remains useful for history. New queue_state/snapshot
            // watermarks prevent an older event from overriding newer membership.
            guard sequence > queueStateSequence else { return }
            queueStateSequence = sequence
            let ids = Set(data["messageIds"].arrayValue.compactMap(\.string))
            runtimeOwnedMessageIDs.formUnion(ids)
            queuedMessageIDs.subtract(ids)
            let removable = ids.filter { id in
                guard let existing = message(id: id) else { return true }
                return existing.queueState?.isTerminal != true
            }
            terminalRemovedIDs.formUnion(removable)
            removeQueuedRows(removable)
        case "agent_message_chunk", "agent_message":
            guard let messageID = data["messageId"]?.string, let text = data["text"]?.string else { return }
            let existing = message(id: messageID)
            let timestamp = existing?.timestamp ?? time, subagentID = data["subagentId"]?.string ?? existing?.subagentID
            if type == "agent_message_chunk" {
                if existing == nil { loose.replies.insert(messageID) }
                // LiveService publishes this value as an upsert, not a textDelta. Keep
                // the append witness at the actual wire mutation site across copies.
                var message = existing ?? .init(id: messageID, role: .assistant, text: "")
                message.appendStreamingText(text)
                message.role = .assistant; message.timestamp = timestamp; message.isStreaming = true; message.subagentID = subagentID
                upsert(.message(message))
            } else {
                loose.replies.remove(messageID)
                // An authoritative full message is a replacement, including changed UTF-8.
                upsert(.message(.init(id: messageID, role: .assistant, text: text, timestamp: timestamp, subagentID: subagentID)))
            }
        case "tool_call", "tool_call_update":
            guard let toolID = data["toolCallId"]?.string else { return }
            let old = tool(id: toolID), blocks = data["content"].arrayValue, rawStatus = data["status"]?.string
            let content = blocks.map { Self.contentText($0) }.joined(separator: "\n")
            let output = content.isEmpty ? data["error"]?.string ?? data["rawOutput"]?.displayText : content
            let state: CompanionTool.State = switch rawStatus {
            case "completed": .completed
            case "failed", "cancelled": .failed
            case "pending", "in_progress": .running
            default: old?.state ?? .running
            }
            // A diff or terminal output makes the call worth seeing on its own. An update without content keeps what came before.
            let changes = data["content"] == nil ? old?.hasChanges ?? false
                : blocks.contains { ["diff", "terminal"].contains($0["type"]?.string) } || (data["contentMode"]?.string == "append" && old?.hasChanges == true)
            let images: [CompanionContentReference] = data["media"] == nil ? old?.images ?? [] : data["media"].arrayValue.prefix(16).compactMap {
                $0["mediaRef"]?.string.flatMap { CompanionContentReference.validMediaReference($0) ? .image($0) : nil }
            }
            let exitCode = blocks.reversed().first { $0["type"]?.string == "terminal" && $0["exitCode"]?.integer != nil }?["exitCode"]?.integer.map(Int.init) ?? old?.exitCode
            let combined: String? = data["contentMode"]?.string == "append" ? (old?.output ?? "") + (output ?? "") : output ?? old?.output
            var cutEvents = old?.cutEvents ?? []
            if let cut = CompanionEventReference(event: event), cut.truncation != nil {
                // Keep the latest cut input and output separately, without retaining every streaming preview.
                cutEvents.removeAll { $0.event["type"] == cut.event["type"] }; cutEvents.append(cut)
            }
            let name = data["title"]?.string ?? data["toolName"]?.string ?? old?.name ?? "Tool activity"
            let summary = Self.inputSummary(data["rawInput"]) ?? old?.summary ?? ""
            let kind: CompanionTool.Kind? = data["kind"]?.string.map { CompanionTool.Kind(rawValue: $0) ?? .other } ?? old?.kind
            let location = data["locations"].arrayValue.first?["path"]?.string ?? old?.location
            let awaitsApproval = rawStatus.map { $0 == "pending" } ?? old?.awaitsApproval ?? false
            let subagentID = data["subagentId"]?.string ?? old?.subagentID
            if type == "tool_call" { loose.tools[toolID] = nil }
            else if var missing = old == nil ? LooseEnds.ToolFields.all : loose.tools[toolID] {
                if data["title"]?.string != nil || data["toolName"]?.string != nil { missing.remove(.name) }
                if Self.inputSummary(data["rawInput"]) != nil { missing.remove(.summary) }
                if rawStatus != nil { missing.remove(.state) }
                if output != nil, data["contentMode"]?.string != "append" { missing.remove(.output) }
                if data["content"] != nil, data["contentMode"]?.string != "append" { missing.remove(.changes) }
                if data["media"] != nil { missing.remove(.images) }
                loose.tools[toolID] = missing
            }
            upsert(.tool(CompanionTool(id: toolID, name: name, summary: summary, output: combined, state: state, images: images,
                                       kind: kind, location: location, hasChanges: changes, awaitsApproval: awaitsApproval,
                                       exitCode: exitCode, subagentID: subagentID, cutEvents: cutEvents)))
        case "permission_request":
            guard let approval = Self.approval(from: event) else { return }
            upsert(.approval(approval))
            status = .approval
        case "permission_resolved":
            guard let requestID = data["requestId"]?.string else { return }
            let resolution: CompanionApproval.Resolution = switch data["decision"]?.string { case "allow": .allowed; case "cancelled": .cancelled; default: .denied }
            guard let index = itemIndices["approval:\(requestID)"], case .approval(var approval) = items[index] else {
                loose.approvals[requestID] = resolution; return
            }
            approval.resolution = resolution
            items[index] = .approval(approval)
        case "question":
            guard let requestID = data["requestId"]?.string else { return }
            let suppliedPrompts = data["questions"].arrayValue
            let prompts = suppliedPrompts.compactMap { value -> CompanionQuestion.Prompt? in
                guard let id = value["id"]?.string, !id.isEmpty, let prompt = value["prompt"]?.string,
                      !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                let options = value["options"].arrayValue.compactMap { option -> CompanionQuestion.Prompt.Option? in
                    guard let id = option["id"]?.string, let label = option["label"]?.string else { return nil }
                    return .init(id: id, label: label, detail: option["description"]?.string)
                }
                return .init(id: id, text: prompt, options: options, allowsMultiple: value["multiSelect"].boolValue, allowsFreeText: value["allowFreeText"].boolValue)
            }
            upsert(.question(.init(id: requestID, prompts: prompts, hasUnreadablePrompts: prompts.count != suppliedPrompts.count,
                                  requestedAt: time))); status = .waiting
        case "question_resolved":
            guard let requestID = data["requestId"]?.string else { return }
            let resolution: CompanionQuestion.Resolution = data["cancelled"].boolValue ? .cancelled : .answered
            guard let index = itemIndices["question:\(requestID)"], case .question(var question) = items[index] else {
                loose.questions[requestID] = resolution; return
            }
            question.resolution = resolution; items[index] = .question(question)
        case "plan":
            let plan = data["entries"].arrayValue.map { entry in
                "\(entry["status"]?.string == "completed" ? "✓" : entry["status"]?.string == "in_progress" ? "→" : "○") \(entry["content"]?.string ?? "")"
            }.joined(separator: "\n")
            upsert(.message(.init(id: "plan-\(session)", role: .system, text: plan)))
        case "plan_document":
            if let text = data["markdown"]?.string {
                upsert(.message(.init(id: "plan-document-\(data["planId"]?.string ?? session)", role: .assistant, text: text, isStreaming: data["status"]?.string == "streaming")))
            }
        case "subagent":
            upsert(.notice(id: "subagent-\(data["subagentId"]?.string ?? String(sequence))",
                           text: "\(data["name"]?.string ?? "Subagent") · \(data["status"]?.string ?? "working")"))
        case "notice" where data["code"]?.string == "voice_call_summary" && data["voiceCall"]?["callId"]?.string?.isEmpty == false:
            // The desktop's card for a voice call: its summary replaces the pending card where it stands (#1033).
            let card = data["voiceCall"]
            upsert(.voiceCall(.init(callID: card?["callId"]?.string ?? "", title: card?["title"]?.string ?? data["message"]?.string ?? "Voice call",
                                    state: card?["state"]?.string ?? "pending", summary: card?["summary"]?.string)))
        case "error", "notice":
            if let message = data["message"]?.string { upsert(.notice(id: "event-\(session)-\(sequence)", text: message)) }
            // Only a fatal error the runtime won't retry stops the agent; others are notices.
            if type == "error", data["fatal"].boolValue, !data["willRetry"].boolValue { status = .failed }
        case "model_changed":
            model = data["modelId"]?.string
            self.session.effort = data["effort"]?.string
            self.session.effortIsDefault = data["effortIsDefault"].boolValue
        case "mode_changed": if let level = data["level"]?.string { self.session.level = level }
        case "usage":
            if let context = data["context"], let used = context["used"]?.integer, let size = context["size"]?.integer, used >= 0, size > 0 {
                contextUsage = .init(used: Int(used), size: Int(size), reportedAt: time)
            }
        case "commands_available":
            slashCommands = CompanionSlashCommand.list(data["commands"])
        default: break // Additive protocol events are safe to ignore.
        }
    }

    private static func userText(_ content: [AnnexJSON]) -> String {
        content.filter { $0["type"]?.string != "image" }.map { contentText($0) }.joined(separator: "\n")
    }

    /// Desktop coalesceUpdateContent: text-only submissions use blank lines; mixed blocks use block boundaries.
    private static func coalescedContent(_ parts: [[AnnexJSON]]) -> [AnnexJSON] {
        guard parts.count > 1 else { return parts.first ?? [] }
        let header = "\(parts.count) updates, oldest first:"
        func label(_ index: Int) -> String { "--- \(index + 1) of \(parts.count) ---" }
        func text(_ value: String) -> AnnexJSON { .object(["type": .string("text"), "text": .string(value)]) }
        if parts.allSatisfy({ $0.allSatisfy { $0["type"]?.string == "text" } }) {
            return [text(([header] + parts.enumerated().map { "\(label($0.offset))\n\(userText($0.element))" }).joined(separator: "\n\n"))]
        }
        return [text(header)] + parts.enumerated().flatMap { [text(label($0.offset))] + $0.element }
    }

    /// Normalizes a `queue_state.transition` payload in parity with Desktop `normalizeQueueTransition`
    /// (`src/shared/chat/queue-state.ts`): Annex wire form `{ status: "failed", reason: "delivery_unknown" }`
    /// becomes `.deliveryUnknown(durable:)`, while plain `"failed"` stays definite `.failed`.
    static func normalizeQueueTransition(_ transition: AnnexJSON) -> CompanionMessage.QueueState? {
        guard let name = transition["status"]?.string else { return nil }
        let durable = transition["durable"] != .bool(false)
        switch name {
        case "queued": return .queued
        case "dispatching": return .dispatching
        case "delivered": return .delivered
        case "failed":
            if transition["reason"]?.string == "delivery_unknown" {
                return .deliveryUnknown(durable: durable)
            }
            return .failed
        case "delivery_unknown": return .deliveryUnknown(durable: durable)
        case "removed": return .removed
        case "submitted": return .submitted
        default: return nil
        }
    }

    private func isTerminalQueueID(_ id: String) -> Bool {
        terminalRemovedIDs.contains(id) || message(id: id)?.queueState?.isTerminal == true
    }

    private static func isPending(_ message: CompanionMessage) -> Bool {
        message.role == .user && [.submitted, .queued, .dispatching].contains(message.queueState)
    }

    private mutating func applyUserMessage(_ data: AnnexJSON, time: Date?) {
        guard let messageID = data["messageId"]?.string else { return }
        let content = data["content"].arrayValue
        let text = Self.userText(content)
        let routed = Self.routedParts(data["routed"])
        let queued = data["delivery"]?.string == "queued"
        // queuedWith has meaning only for queued delivery. In particular, Annex steer events stay separate.
        let itemID = queued ? data["queuedWith"]?.string ?? messageID : messageID
        if queued, terminalRemovedIDs.contains(itemID) || terminalRemovedIDs.contains(messageID) { return }
        if let existing = message(id: itemID) {
            if existing.queueState?.isDeliveryUnknown == true { return }
            if queued, existing.queueState?.isTerminal == true { return }
        }
        settledBySessionEndIDs.remove(itemID)
        if queued, sessionQueue == "client" || data["queuedWith"]?.string != nil { runtimeOwnedMessageIDs.insert(itemID) }
        if queued, data["queuedWith"]?.string != nil, var target = message(id: itemID), Self.isPending(target) {
            let parts = (queuedContentParts[itemID] ?? [[.object(["type": .string("text"), "text": .string(target.text)])]]) + [content]
            queuedContentParts[itemID] = parts
            // Append sender parts independently of raw section labels, preserving part indices and fold state.
            target.routed = (target.routed.isEmpty ? CompanionMessageRouting.parseRoutedText(target.text) : target.routed)
                + (routed.isEmpty ? CompanionMessageRouting.parseRoutedText(text) : routed)
            target.text = Self.userText(Self.coalescedContent(parts))
            target.images += Self.userImages(content, messageID: messageID)
            loose.joins[itemID]?.append(content)
            upsert(.message(target))
            return
        }
        // The message this one joined is on an older page, until a whole copy of it arrives.
        loose.joins[itemID] = queued && itemID != messageID ? [content] : nil
        let incoming = CompanionMessage(id: itemID, role: .user, text: text, timestamp: time,
            clientCommandID: data["clientCommandId"]?.string ?? commandIDsByMessage[itemID],
            queueState: queued ? (queuedMessageIDs.contains(itemID) ? .queued : .submitted) : nil,
            source: data["source"]?.string, isSteered: data["delivery"]?.string == "steer",
            routed: routed, images: Self.userImages(content, messageID: itemID))
        // A transcript tail can start with a join; a delivered echo replaces only its own id.
        queuedContentParts[itemID] = queued ? [content] : nil
        upsert(.message(incoming))
    }

    /// Fields present replace earlier ones; absent ones keep them (`session_info`).
    mutating func applySessionFacts(_ data: AnnexJSON) {
        if let version = data["cliVersion"]?.string { session.cliVersion = version }
        if let level = data["level"]?.string { session.level = level }
        if case .object(let names)? = data["levelNames"] { session.levelNames = names.compactMapValues(\.string) }
        if case .array(let servers)? = data["mcpServers"] {
            session.mcpServers = servers.compactMap { server in
                guard let name = server["name"]?.string else { return nil }
                let status = server["status"]?.string.flatMap(CompanionMCPServer.Status.init(rawValue:)) ?? .unknown
                return CompanionMCPServer(name: name, status: status, error: status == .connected ? nil : server["error"]?.string)
            }
        }
    }

    private mutating func setCapability(_ flag: CompanionCapabilities, _ enabled: Bool) {
        if enabled { capabilities.insert(flag) } else { capabilities.remove(flag) }
    }

    /// `session_info` carries only the capabilities that changed (Claude reports them after the first prompt),
    /// so keys that are absent keep their earlier value. A new session starts from empty.
    mutating func updateCapabilities(_ value: AnnexJSON) {
        capabilities.formUnion([.chat, .approve])
        controls.applyCapabilities(value)
        for (flag, key): (CompanionCapabilities, String) in [
            (.steer, "steer"), (.cancel, "interrupt"), (.answer, "questions"), (.images, "images"), (.slashCommands, "slashCommands")
        ] {
            if case .bool(let enabled)? = value[key] { setCapability(flag, enabled) }
        }
        if let queue = value["queue"]?.string {
            sessionQueue = queue
            setCapability(.queue, queue != "none")
            queueRemovalSupported = queue == "client"
            setCapability(.removeQueued, queueRemovalSupported)
        }
    }

    mutating func applyQueueSnapshot(_ snapshot: AnnexJSON) {
        // A dead run's empty queue list must not erase pending evidence before it is settled.
        if snapshot["readOnly"].boolValue { settleQueuedMessages(); return }
        guard let sequence = snapshot["queueStateSeq"]?.integer, sequence >= queueStateSequence else { return }
        queueStateSequence = sequence
        let snapshotQueued = Set(snapshot["queuedMessageIds"].arrayValue.compactMap(\.string))
        runtimeOwnedMessageIDs.formUnion(snapshotQueued)
        queuedMessageIDs = snapshotQueued.filter { !isTerminalQueueID($0) }
        queueRemovalSupported = snapshot["queueRemovalSupported"].boolValue
        setCapability(.removeQueued, queueRemovalSupported)
        applyQueueMembership()
        releaseCompletedQueueContent()
    }

    private struct LooseEnds {
        struct ToolFields: OptionSet {
            let rawValue: Int
            static let name = Self(rawValue: 1), summary = Self(rawValue: 2), state = Self(rawValue: 4)
            static let output = Self(rawValue: 8), changes = Self(rawValue: 16), images = Self(rawValue: 32)
            static let all: Self = [.name, .summary, .state, .output, .changes, .images]
        }
        /// Replies whose first event here was a chunk, so their text may begin earlier.
        var replies: Set<String> = []
        /// What a tool's updates left unsaid, for tools whose call isn't here.
        var tools: [String: ToolFields] = [:]
        /// The parts of a queued message that joined one that isn't here.
        var joins: [String: [[AnnexJSON]]] = [:]
        var queueStates: [String: CompanionMessage.QueueState] = [:]
        var approvals: [String: CompanionApproval.Resolution] = [:]
        var questions: [String: CompanionQuestion.Resolution] = [:]
        var turnStarted = false
    }

    /// Puts an older page in front. This transcript knows what happened since, so it wins wherever both have a row, and
    /// nothing about the live chat moves: its sequence, status, queue and controls stay as they are.
    mutating func prepend(_ older: Self) -> (added: [CompanionTimelineItem], completed: [CompanionTimelineItem]) {
        guard older.sessionID == sessionID else { return ([], []) }
        var added: [CompanionTimelineItem] = [], completed: [CompanionTimelineItem] = []
        for item in older.items {
            if let index = itemIndices[item.id] {
                guard let whole = completing(items[index], from: item, older: older) else { continue }
                items[index] = whole
                completed.append(whole)
            } else if let settled = settling(item, older: older) { added.append(settled) }
        }
        items.insert(contentsOf: added, at: 0)
        rebuildIndices()
        // A row that was here already keeps only what `completing` left open.
        let addedIDs = Set(added.map(\.id))
        loose.replies.formUnion(older.loose.replies.filter { addedIDs.contains("message:\($0)") })
        loose.tools.merge(older.loose.tools.filter { addedIDs.contains("tool:\($0.key)") }) { mine, _ in mine }
        loose.joins.merge(older.loose.joins.filter { addedIDs.contains("message:\($0.key)") }) { mine, _ in mine }
        loose.queueStates.merge(older.loose.queueStates) { mine, _ in mine }
        loose.approvals.merge(older.loose.approvals) { mine, _ in mine }
        loose.questions.merge(older.loose.questions) { mine, _ in mine }
        loose.turnStarted = loose.turnStarted || older.loose.turnStarted
        terminalRemovedIDs.formUnion(older.terminalRemovedIDs)
        runtimeOwnedMessageIDs.formUnion(older.runtimeOwnedMessageIDs)
        return (added, completed)
    }

    /// A row that began on the older page and went on in this one. Nil when this copy is already whole.
    private mutating func completing(_ newer: CompanionTimelineItem, from older: CompanionTimelineItem, older page: Self) -> CompanionTimelineItem? {
        switch (newer, older) {
        case (.message(let message), .message(var first)) where message.role == .assistant:
            guard loose.replies.contains(message.id) else { return nil }
            if !page.loose.replies.contains(message.id) { loose.replies.remove(message.id) }
            first.appendStreamingText(message.text)
            first.isStreaming = message.isStreaming
            first.subagentID = message.subagentID ?? first.subagentID
            return .message(first)
        case (.message(var message), .message(let first)):
            guard let parts = loose.joins[message.id] else { return nil }
            let text: AnnexJSON = .object(["type": .string("text"), "text": .string(first.text)])
            let all = (page.loose.joins[message.id] ?? page.queuedContentParts[message.id] ?? [[text]]) + parts
            loose.joins[message.id] = page.loose.joins[message.id] == nil ? nil : all
            if queuedContentParts[message.id] != nil { queuedContentParts[message.id] = all }
            message.routed = (first.routed.isEmpty ? CompanionMessageRouting.parseRoutedText(first.text) : first.routed)
                + (message.routed.isEmpty ? CompanionMessageRouting.parseRoutedText(message.text) : message.routed)
            message.text = Self.userText(Self.coalescedContent(all))
            message.images = first.images + message.images
            message.timestamp = first.timestamp ?? message.timestamp
            return .message(message)
        case (.tool(var tool), .tool(let first)):
            guard let missing = loose.tools.removeValue(forKey: tool.id) else { return nil }
            if missing.contains(.name) { tool.name = first.name }
            if missing.contains(.summary) { tool.summary = first.summary }
            if missing.contains(.state) { tool.state = first.state; tool.awaitsApproval = first.awaitsApproval }
            if missing.contains(.output), let output = first.output { tool.output = output + (tool.output ?? "") }
            if missing.contains(.changes) { tool.hasChanges = tool.hasChanges || first.hasChanges }
            if missing.contains(.images) { tool.images = first.images }
            tool.kind = tool.kind ?? first.kind
            tool.location = tool.location ?? first.location
            tool.exitCode = tool.exitCode ?? first.exitCode
            tool.subagentID = tool.subagentID ?? first.subagentID
            let cut = tool.cutEvents
            tool.cutEvents = first.cutEvents.filter { earlier in !cut.contains { $0.event["type"] == earlier.event["type"] } } + cut
            if let still = page.loose.tools[tool.id] { loose.tools[tool.id] = still.intersection(missing) }
            return .tool(tool)
        default: return nil
        }
    }

    /// A row only the older page has, as what followed left it. Nil when it was taken back.
    private mutating func settling(_ item: CompanionTimelineItem, older page: Self) -> CompanionTimelineItem? {
        switch item {
        case .message(var message):
            if terminalRemovedIDs.contains(message.id) { return nil }
            // A reply still being written would have a later part here.
            message.isStreaming = false
            if message.role == .user, message.clientCommandID == nil { message.clientCommandID = commandIDsByMessage[message.id] }
            guard Self.isPending(message) else {
                // Only an abandoned row can still learn how it ended.
                if page.settledBySessionEndIDs.contains(message.id) {
                    if let state = loose.queueStates[message.id], state.isTerminal { message.queueState = state }
                    else { settledBySessionEndIDs.insert(message.id) }
                }
                return .message(message)
            }
            if let state = loose.queueStates[message.id] { message.queueState = state }
            else if queuedMessageIDs.contains(message.id) { message.queueState = .queued }
            else if runtimeOwnedMessageIDs.contains(message.id)
                        || (page.runtimeOwnedMessageIDs.contains(message.id) && queueStateSequence > page.queueStateSequence) { message.queueState = nil }
            else if loose.turnStarted && sessionQueue != "client" { message.queueState = nil }
            else if sessionStartSequence != nil || !isAwake {
                message.queueState = .failed
                settledBySessionEndIDs.insert(message.id)
            }
            if Self.isPending(message) { queuedContentParts[message.id] = page.queuedContentParts[message.id] }
            return .message(message)
        // Whatever is still waiting is listed with the live chat, so a request found only here is over.
        case .approval(var approval) where approval.resolution == .pending:
            approval.resolution = loose.approvals[approval.id] ?? .cancelled
            return .approval(approval)
        case .question(var question) where question.resolution == .pending:
            question.resolution = loose.questions[question.id] ?? .cancelled
            return .question(question)
        default: return item
        }
    }

    private mutating func releaseCompletedQueueContent() {
        for id in Array(queuedContentParts.keys) where message(id: id).map({ !Self.isPending($0) }) ?? true {
            queuedContentParts[id] = nil
        }
    }
    private mutating func applyQueueMembership() {
        for index in items.indices {
            if case .message(var message) = items[index] {
                if message.queueState?.isTerminal == true { continue }
                if queuedMessageIDs.contains(message.id) { message.queueState = .queued }
                else if runtimeOwnedMessageIDs.contains(message.id), [.queued, .submitted].contains(message.queueState) {
                    // The full list can recover a missed transition, but cannot prove successful delivery.
                    message.queueState = nil
                }
                items[index] = .message(message)
            }
        }
    }
    private mutating func rebuildIndices() {
        itemIndices = Dictionary(items.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { _, last in last })
    }
    private mutating func removeQueuedRows(_ ids: Set<String>) {
        items.removeAll { if case .message(let message) = $0 { return ids.contains(message.id) }; return false }
        rebuildIndices()
        for id in ids { queuedContentParts[id] = nil }
    }

    private mutating func consumeNativeQueueHead() {
        // Latest runtime queues have explicit dispatch boundaries. A client queue's first state may be in flight.
        let legacy = sessionQueue == nil && allowsHistoricalQueueInference && runtimeOwnedMessageIDs.isEmpty
        guard sessionQueue == "native" || legacy,
              let index = items.firstIndex(where: {
                  if case .message(let message) = $0 {
                      return message.queueState == .submitted && !runtimeOwnedMessageIDs.contains(message.id)
                  }
                  return false
              }), case .message(var message) = items[index] else { return }
        message.queueState = nil
        items[index] = .message(message)
        queuedContentParts[message.id] = nil
    }

    /// The run ended without a confirmed send. Native queues and in-flight sends may still have had effects;
    /// reuse the non-retryable queue-unknown state rather than claiming delivery or a safe retry.
    mutating func settleQueuedMessages() {
        queuedMessageIDs = []; queueRemovalSupported = false; capabilities.remove(.removeQueued)
        guard items.contains(where: { if case .message(let m) = $0 { return Self.isPending(m) }; return false }) else { return }
        var timeline: [CompanionTimelineItem] = []
        var waiting: [CompanionTimelineItem] = []
        for item in items {
            guard case .message(var message) = item, Self.isPending(message) else { timeline.append(item); continue }
            let sending = message.queueState == .dispatching
            message.queueState = .failed
            settledBySessionEndIDs.insert(message.id)
            queuedContentParts[message.id] = nil
            // A dispatching row already entered the timeline; rows still waiting join its end in queue order.
            if sending { timeline.append(.message(message)) } else { waiting.append(.message(message)) }
        }
        items = timeline + waiting
        rebuildIndices()
    }
    mutating func reconcile(messageID: String, commandID: String) -> CompanionTimelineItem? {
        commandIDsByMessage[messageID] = commandID
        guard var message = message(id: messageID) else { return nil }
        message.clientCommandID = commandID
        let item = CompanionTimelineItem.message(message)
        upsert(item); return item
    }
    mutating func upsert(_ item: CompanionTimelineItem) {
        if case .message(let message) = item, message.isStreaming { streamingItemIDs.insert(item.id) }
        if let index = itemIndices[item.id] { items[index] = item }
        else { itemIndices[item.id] = items.count; items.append(item) }
    }
    /// Text chunks/finals and single-tool mutations change one row in the active session.
    /// Queue, interaction and session transitions still publish a full reconciliation.
    func liveUpdate(for event: AnnexJSON, target: CompanionTarget, previousSessionID: String?) -> CompanionEvent {
        if sessionID == previousSessionID {
            let key: String? = switch event["type"]?.string {
            case "agent_message_chunk", "agent_message": event["data"]?["messageId"]?.string.map { "message:\($0)" }
            case "tool_call", "tool_call_update": event["data"]?["toolCallId"]?.string.map { "tool:\($0)" }
            default: nil
            }
            if let key, let index = itemIndices[key] { return .upsert(target, items[index], sequence: lastSequence) }
        }
        return .timeline(target, items: items, sequence: lastSequence, reset: previousSessionID != sessionID, sessionID: sessionID)
    }
    private func message(id: String) -> CompanionMessage? {
        guard let index = itemIndices["message:\(id)"], case .message(let message) = items[index] else { return nil }
        return message
    }
    private func tool(id: String) -> CompanionTool? {
        guard let index = itemIndices["tool:\(id)"], case .tool(let tool) = items[index] else { return nil }
        return tool
    }
    /// Whether the session is live as far as this projection knows: not ended, asleep or failed.
    var isAwake: Bool { [.idle, .working, .approval, .waiting].contains(status) }
    /// The session is over, from its `session_ended` or because the desktop says the agent is asleep.
    mutating func endSession(_ status: CompanionAgentStatus) {
        settleQueuedMessages()
        self.status = status
        capabilities = []; turnStartedAt = nil; finishStreams()
    }
    private mutating func finishStreams() {
        for id in streamingItemIDs {
            if let index = itemIndices[id], case .message(var message) = items[index], message.isStreaming {
                message.isStreaming = false; items[index] = .message(message)
            }
        }
        streamingItemIDs = []
    }
    /// The desktop reports chat agents as `running` for their whole session; what they're doing is in
    /// `detailedStatus.state` (`idle`, `working`, `needs_permission`, `tool_error`). Follows the desktop's
    /// `agentDot` (`agent-status.tsx`): an error or failed tool first, then a pending prompt, then the lifecycle.
    /// Awake is not busy: without a detailed status that says it's working, a running agent is idle.
    static func status(_ value: String?, detailed: AnnexJSON?) -> CompanionAgentStatus {
        let lifecycle = status(value)
        let state = detailed?["state"]?.string
        let message = detailed?["message"]?.string ?? ""
        if lifecycle == .failed || state == "tool_error" { return .failed }
        // An asleep or finished agent asks nothing: a permission request left in the payload is from before it stopped.
        if [.sleeping, .stopped, .completed].contains(lifecycle) { return lifecycle }
        if state == "waiting_input" { return .waiting }
        if state == "needs_permission" {
            // The desktop's exact rule (`chat-agent-status.ts`): a permission for `docs/questions.md` is not a question.
            let isQuestion = message == "Has a question" || detailed?["toolName"]?.string == "AskUserQuestion"
            return isQuestion ? .waiting : .approval
        }
        guard lifecycle == .working else { return lifecycle }
        // "Thinking" is the desktop's mid-turn idle (`isMidTurn`): still working.
        return state == "working" || (state == "idle" && message == "Thinking") ? .working : .idle
    }
    /// A `permission_request` event as an approval. Also read for Dispatcher helpers, whose oldest waiting request
    /// arrives in `agentState` rather than a chat (no session or sequence there, so no event reference).
    static func approval(from event: AnnexJSON) -> CompanionApproval? {
        let data = event["data"] ?? .object([:])
        guard let requestID = data["requestId"]?.string else { return nil }
        let optionKinds: [String: CompanionApprovalOption.Kind] = [
            "allow_once": .allowOnce, "reject_once": .rejectOnce, "cancel_turn": .cancelTurn,
            // Persistent changes are listed, as on the desktop, but are answered there.
            "allow_session": .allowSession, "allow_always": .allowAlways, "reject_always": .rejectAlways
        ]
        let options = data["options"].arrayValue.compactMap { value -> CompanionApprovalOption? in
            guard let id = value["optionId"]?.string, let label = value["label"]?.string else { return nil }
            let kind = value["kind"]?.string.flatMap { optionKinds[$0] } ?? .other
            return .init(id: id, label: label, kind: kind, scope: value["scope"]?.string)
        }
        let detail = data["content"].arrayValue.map { contentText($0) }.joined(separator: "\n")
        return CompanionApproval(id: requestID,
                                 toolName: data["toolName"]?.string ?? "Approval request",
                                 summary: data["description"]?.string ?? data["title"]?.string ?? "Review the requested action",
                                 title: data["title"]?.string.flatMap { $0.isEmpty ? nil : $0 },
                                 detail: detail.isEmpty ? inputSummary(data["rawInput"]) : detail,
                                 options: options, toolCallID: data["toolCallId"]?.string,
                                 eventReference: CompanionEventReference(event: event),
                                 requestedAt: timestamp(event),
                                 sourceTruncated: (data["truncated"] ?? event["truncated"]) != nil)
    }
    /// A desktop agent status (`running`, `sleeping`, `waking`, `creating`, `spawning`, `error`) or a chat
    /// session state (`starting`, `idle`, `running`, `waiting_permission`, `waiting_input`, `sleeping`, `error`).
    static func status(_ value: String?) -> CompanionAgentStatus {
        switch value {
        case "running": .working
        case "starting", "creating", "spawning", "waking": .starting
        case "waiting_permission": .approval
        case "waiting_input": .waiting
        case "error", "failed": .failed
        case "completed": .completed
        case "sleeping": .sleeping
        case "cancelled", "stopped": .stopped
        default: .idle
        }
    }
    /// A tool's input as a person would read it: the command, or the file and what goes in it, rather than raw JSON.
    static func inputSummary(_ value: AnnexJSON?) -> String? {
        guard let value else { return nil }
        if let command = value["command"]?.string { return "$ \(command)" }
        if let path = value["file_path"]?.string ?? value["path"]?.string {
            let name = (path as NSString).lastPathComponent
            if let content = (value["content"] ?? value["new_string"])?.string { return "\(name)\n\(content.prefix(400))" }
            return name
        }
        if let description = value["description"]?.string { return description }
        return value.displayText
    }
    /// Image blocks the desktop echoes in a user message. Older desktops send no `mediaRef`: those show as a placeholder.
    static func userImages(_ content: [AnnexJSON], messageID: String) -> [CompanionMessageImage] {
        content.filter { $0["type"]?.string == "image" }.prefix(CompanionImageLimits.maximumPerMessage).enumerated().map { index, block in
            let reference = block["mediaRef"]?.string.flatMap { CompanionContentReference.validMediaReference($0) ? $0 : nil }
            // Only ever a file name, even if a desktop sends more.
            let name = block["path"]?.string.map { ($0.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent }.flatMap { $0.isEmpty ? nil : String($0.prefix(120)) }
            func dimension(_ key: String) -> Int? { block[key]?.integer.flatMap { $0 > 0 && $0 < 100_000 ? Int($0) : nil } }
            return .init(id: "\(messageID)-image-\(index)", mimeType: block["mimeType"]?.string, mediaRef: reference, name: name,
                         width: dimension("width"), height: dimension("height"))
        }
    }
    private static func contentText(_ value: AnnexJSON) -> String {
        switch value["type"]?.string {
        case "text": value["text"]?.string ?? ""
        case "terminal": [value["command"]?.string, value["output"]?.string].compactMap { $0 }.joined(separator: "\n")
        case "diff": value["unifiedDiff"]?.string ?? [value["path"]?.string, value["newText"]?.string].compactMap { $0 }.joined(separator: "\n")
        case "file": "File: \(value["path"]?.string ?? "Attachment")"
        case "image": "Image attachment"
        case "resource": value["text"]?.string ?? value["uri"]?.string ?? "Resource attachment"
        default: ""
        }
    }
}

extension Optional where Wrapped == AnnexJSON {
    nonisolated var arrayValue: [AnnexJSON] { if case .array(let values) = self { values } else { [] } }
    nonisolated var boolValue: Bool { if case .bool(let value) = self { value } else { false } }
}
extension AnnexJSON {
    nonisolated var displayText: String {
        if let string { return string }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
}
