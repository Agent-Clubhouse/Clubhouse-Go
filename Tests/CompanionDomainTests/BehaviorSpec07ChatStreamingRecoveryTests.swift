import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

@MainActor private final class Spec07Service: CompanionService {
    var sent: [CompanionSendRequest] = []
    var answered: [String] = []
    var responded: [String] = []
    var holdsSend = false
    private var sendGate: CheckedContinuation<Void, Never>?
    var isHoldingSend: Bool { sendGate != nil }

    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt {
        sent.append(request)
        if holdsSend { await withCheckedContinuation { sendGate = $0 } }
        return .init(clientCommandID: request.clientCommandID)
    }
    func releaseSend() { sendGate?.resume(); sendGate = nil }
    func removeQueued(_ messageID: String, target: CompanionTarget, clientCommandID: String) async throws -> Bool { true }
    func answer(_ questionID: String, answers: [String: CompanionAnswer], target: CompanionTarget, clientCommandID: String) async throws {
        answered.append(questionID)
    }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {
        responded.append(approvalID)
    }
}

/// Wave 2 binding for Domain 07 (`chat-streaming-and-queuing.feature`, `chat-reconnect-recovery.feature`),
/// driving the real `CompanionChatProjector` and `CompanionStore`.
///
/// Desktop-host-only: the host's holding queue and coalescing of helper updates before publication. Go binds what the
/// phone folds from the published events.
///
/// One real drift is tracked with `withKnownIssue`: Desktop's session fold clears pending questions and permissions on
/// `session_ended`, while `CompanionChatProjector.endSession` leaves their rows `.pending`.
@Suite @MainActor struct BehaviorSpec07ChatStreamingRecoveryTests {
    private let target = CompanionTarget(hostID: "host-07", projectID: "project-07", agentID: "agent")

    private func fixture(_ key: String) throws -> (inputs: AnnexJSON, expected: AnnexJSON) {
        let entry = try #require(try BehaviorSpecFixtures.json("chat-streaming-and-recovery.json")[key])
        return (try #require(entry["inputs"]), try #require(entry["expected"]))
    }

    private func event(_ sequence: Int, _ type: String, _ data: [String: AnnexJSON] = [:],
                       session: String = "conversation") -> AnnexJSON {
        .object(["v": .integer(1), "sessionId": .string(session), "seq": .integer(Int64(sequence)),
                 "ts": .integer(Int64(sequence) * 1000), "type": .string(type), "data": .object(data)])
    }

    private func text(_ value: String) -> AnnexJSON {
        .array([.object(["type": .string("text"), "text": .string(value)])])
    }

    private func queuedSend(_ sequence: Int, _ id: String, _ body: String, joining: String? = nil) -> AnnexJSON {
        var data: [String: AnnexJSON] = ["messageId": .string(id), "delivery": .string("queued"), "content": text(body)]
        if let joining { data["queuedWith"] = .string(joining) }
        return event(sequence, "user_message", data)
    }

    private func queueState(_ sequence: Int, queued: [String], status: String? = nil, ids: [String] = [],
                            reason: String? = nil, durable: Bool? = nil) -> AnnexJSON {
        var data: [String: AnnexJSON] = ["queuedMessageIds": .array(queued.map { .string($0) })]
        if let status {
            var transition: [String: AnnexJSON] = ["status": .string(status), "messageIds": .array(ids.map { .string($0) })]
            if let reason { transition["reason"] = .string(reason) }
            if let durable { transition["durable"] = .bool(durable) }
            data["transition"] = .object(transition)
        }
        return event(sequence, "queue_state", data)
    }

    private func messages(_ items: [CompanionTimelineItem]) -> [CompanionMessage] {
        items.compactMap { if case .message(let message) = $0 { message } else { nil } }
    }

    private func pendingIDs(_ items: [CompanionTimelineItem]) -> (questions: [String], permissions: [String]) {
        var questions: [String] = [], permissions: [String] = []
        for decision in CompanionPendingDecision.pending(in: items) {
            switch decision {
            case .question(let value): questions.append(value.id)
            case .approval(let value): permissions.append(value.id)
            }
        }
        return (questions, permissions)
    }

    private func host(status: CompanionAgentStatus, capabilities: CompanionCapabilities) -> CompanionHost {
        .init(id: target.hostID, name: "Studio", endpoint: "", connection: .connected,
              projects: [.init(id: target.projectID, name: "Field Notes", agents: [
                .init(id: target, name: "Reviewer", subtitle: "", status: status, capabilities: capabilities)
              ])])
    }

    private func store(_ service: Spec07Service, status: CompanionAgentStatus = .working,
                       capabilities: CompanionCapabilities = [.chat, .steer]) -> CompanionStore {
        let store = CompanionStore(service: service)
        store.apply(.hosts([host(status: status, capabilities: capabilities)]))
        store.apply(.timeline(target, items: [], sequence: 0, reset: true, sessionID: "conversation"))
        return store
    }

    @Test func completedReplyReplacesItsStreamedDraft() throws {
        let (inputs, expected) = try fixture("reply")
        let id = try #require(inputs["messageId"]?.string)
        let chunks = try #require(BehaviorSpecFixtures.stringArray(inputs["chunks"]))
        var projector = CompanionChatProjector()
        for (index, chunk) in chunks.enumerated() {
            projector.apply(event(index + 1, "agent_message_chunk", ["messageId": .string(id), "text": .string(chunk)]))
        }
        let draft = try #require(messages(projector.items).first)
        #expect(messages(projector.items).count == 1)
        #expect(draft.text == expected["draft"]?.string && draft.isStreaming)

        projector.apply(event(chunks.count + 1, "agent_message",
                              ["messageId": .string(id), "text": .string(try #require(inputs["finalText"]?.string))]))
        #expect(messages(projector.items).map(\.id) == [id])
        #expect(messages(projector.items).first?.text == expected["completed"]?.string)
        #expect(messages(projector.items).first?.isStreaming == false)
    }

    @Test func sentMessageEchoedBeforeItsReceiptMatchesOnlyItsOwnSend() async throws {
        let (inputs, expected) = try fixture("earlyEcho")
        let body = try #require(inputs["text"]?.string)
        let commands = try #require(BehaviorSpecFixtures.stringArray(inputs["commandIds"]))
        let published = Int(try #require(inputs["publishedCommandIndex"]?.integer))
        let messageID = try #require(inputs["messageId"]?.string)
        #expect(expected["matchedCommandId"]?.string == commands[published])
        let otherDeviceCommand = try #require(expected["waitingCommandId"]?.string)

        let service = Spec07Service()
        service.holdsSend = true
        let store = store(service)
        defer { store.shutdown() }
        store.drafts[target] = body
        let sending = Task { await store.sendDraft(to: target) }
        try await waitUntil("the send to be in flight") { service.isHoldingSend }
        let mine = try #require(service.sent.first?.clientCommandID)

        // The other device's identical text arrives first: it must not stand in for this send.
        store.apply(.upsert(target, .message(.init(id: "sent-1", role: .user, text: body, clientCommandID: otherDeviceCommand)),
                            sequence: 1))
        var rows = messages(store.conversation(for: target).items)
        #expect(rows.map(\.clientCommandID).contains(mine))
        #expect(rows.first { $0.clientCommandID == mine }?.delivery == .sending)

        // My entry arrives before the receipt and replaces the optimistic bubble.
        store.apply(.upsert(target, .message(.init(id: messageID, role: .user, text: body, clientCommandID: mine)), sequence: 2))
        service.releaseSend()
        await sending.value
        rows = messages(store.conversation(for: target).items)
        #expect(rows.filter { $0.clientCommandID == mine }.map(\.id) == [messageID])
        #expect(rows.map(\.id) == ["sent-1", messageID])
        // The receipt is acceptance, not completion.
        #expect(store.agent(for: target)?.status == .working)
    }

    @Test func untaggedEchoConsumesOneSendAndOnlyWhileTheAgentIsWaking() async throws {
        let (inputs, _) = try fixture("earlyEcho")
        let body = try #require(inputs["text"]?.string)
        let untagged = CompanionTimelineItem.message(.init(id: "untagged", role: .user, text: body))

        // Running chat: identical untagged text from elsewhere leaves this send awaiting confirmation.
        for (status, consumes) in [(CompanionAgentStatus.working, false), (.sleeping, true)] {
            let service = Spec07Service()
            service.holdsSend = true
            let store = store(service, status: status, capabilities: status == .sleeping ? [.chat, .wake] : [.chat, .steer])
            defer { store.shutdown() }
            store.drafts[target] = body
            let sending = Task { await store.sendDraft(to: target) }
            try await waitUntil("the send to be in flight") { service.isHoldingSend }
            let mine = try #require(service.sent.first?.clientCommandID)
            store.apply(.upsert(target, untagged, sequence: 1))
            #expect(messages(store.conversation(for: target).items).contains { $0.clientCommandID == mine } == !consumes)
            service.releaseSend()
            await sending.value
        }

        // One echo consumes at most one of two identical pending sends.
        let first = CompanionMessage(id: "local-a", role: .user, text: body, delivery: .sending, clientCommandID: "a")
        let second = CompanionMessage(id: "local-b", role: .user, text: body, delivery: .uncertain("Reply lost"), clientCommandID: "b")
        let consumed = try #require(CompanionStore.echoMatchID(for: first, in: [untagged]))
        #expect(!CompanionStore.echoes(second, in: [untagged], excluding: [consumed]))
        let failed = CompanionMessage(id: "local-c", role: .user, text: body, delivery: .failed("Refused"), clientCommandID: "c")
        #expect(!CompanionStore.echoes(failed, in: [untagged]))
    }

    @Test func heldHelperUpdatesArriveAsOneNumberedMessageInOrder() throws {
        let (inputs, expected) = try fixture("helperUpdates")
        let texts = try #require(BehaviorSpecFixtures.stringArray(inputs["texts"]))
        var projector = CompanionChatProjector()
        for (index, body) in texts.enumerated() {
            projector.apply(queuedSend(index + 1, "update-\(index)", body, joining: index == 0 ? nil : "update-0"))
        }
        let rows = messages(projector.items)
        #expect(rows.map(\.id) == ["update-0"])
        #expect(rows.first?.text == expected["text"]?.string)
    }

    @Test func removingAHeldMessageLeavesTheOtherQueuedAndNeverResurrectsIt() throws {
        let (inputs, expected) = try fixture("queueRemoval")
        let ids = try #require(BehaviorSpecFixtures.stringArray(inputs["messageIds"]))
        let removed = try #require(inputs["removedId"]?.string)
        let remaining = try #require(BehaviorSpecFixtures.stringArray(expected["remainingIds"]))
        var projector = CompanionChatProjector()
        for (index, id) in ids.enumerated() { projector.apply(queuedSend(index + 1, id, id)) }
        projector.apply(queueState(3, queued: ids))
        #expect(messages(projector.items).map(\.queueState) == ids.map { _ in .queued })

        projector.apply(queueState(4, queued: remaining, status: "removed", ids: [removed]))
        #expect(messages(projector.items).map(\.id) == remaining)
        #expect(projector.queuedMessageIDs == Set(remaining))

        // Stale membership and a late copy of the send cannot bring the removed row back.
        projector.apply(queueState(5, queued: ids))
        projector.apply(queuedSend(6, removed, removed))
        #expect(messages(projector.items).map(\.id) == remaining)
        #expect(!projector.queuedMessageIDs.contains(removed))

        projector.apply(queueState(7, queued: [], status: "delivered", ids: remaining))
        let delivered = messages(projector.items).filter { $0.queueState == .delivered }.map(\.id)
        #expect(delivered == BehaviorSpecFixtures.stringArray(expected["deliveredIds"]))
        #expect(projector.queuedMessageIDs.isEmpty)
    }

    @Test func dispatchKeepsOneEntryAndUnknownDeliveryIsFencedApartFromFailure() throws {
        let (inputs, _) = try fixture("queueRemoval")
        let id = try #require(BehaviorSpecFixtures.stringArray(inputs["messageIds"])?.first)

        var projector = CompanionChatProjector()
        projector.apply(queuedSend(1, id, id))
        projector.apply(queueState(2, queued: [id]))
        projector.apply(queueState(3, queued: [], status: "dispatching", ids: [id]))
        #expect(messages(projector.items).map(\.queueState) == [.dispatching])
        #expect(projector.queuedMessageIDs.isEmpty)
        projector.apply(queueState(4, queued: [], status: "delivered", ids: [id]))
        #expect(messages(projector.items).map(\.queueState) == [.delivered])

        var unknown = CompanionChatProjector()
        unknown.apply(queuedSend(1, id, id))
        unknown.apply(queueState(2, queued: [], status: "failed", ids: [id], reason: "delivery_unknown", durable: false))
        #expect(messages(unknown.items).map(\.queueState) == [.deliveryUnknown(durable: false)])
        unknown.apply(queueState(3, queued: [], status: "delivered", ids: [id]))
        unknown.apply(queueState(4, queued: [], status: "failed", ids: [id]))
        unknown.apply(queueState(5, queued: [id]))
        unknown.apply(queueState(6, queued: [], status: "removed", ids: [id]))
        #expect(messages(unknown.items).map(\.queueState) == [.deliveryUnknown(durable: false)])
        unknown.apply(queueState(7, queued: [], status: "delivery_unknown", ids: [id], durable: true))
        unknown.apply(queueState(8, queued: [], status: "delivery_unknown", ids: [id], durable: false))
        #expect(messages(unknown.items).map(\.queueState) == [.deliveryUnknown(durable: true)])

        var definite = CompanionChatProjector()
        definite.apply(queuedSend(1, id, id))
        definite.apply(queueState(2, queued: [], status: "failed", ids: [id]))
        definite.apply(queueState(3, queued: [], status: "delivered", ids: [id]))
        #expect(messages(definite.items).map(\.queueState) == [.failed])
    }

    @Test func onlyALocalSessionEndFailureCanBeReconciledByALateDelivery() {
        var abandoned = CompanionChatProjector()
        abandoned.apply(queuedSend(1, "held", "held"))
        abandoned.apply(queueState(2, queued: ["held"]))
        abandoned.apply(event(3, "session_ended", ["reason": .string("stopped")]))
        #expect(messages(abandoned.items).map(\.queueState) == [.failed])
        abandoned.apply(queueState(4, queued: [], status: "delivered", ids: ["held"]))
        #expect(messages(abandoned.items).map(\.queueState) == [.delivered])

        var confirmed = CompanionChatProjector()
        confirmed.apply(queuedSend(1, "held", "held"))
        confirmed.apply(event(2, "session_ended", ["reason": .string("stopped")]))
        confirmed.apply(queueState(3, queued: [], status: "failed", ids: ["held"]))
        confirmed.apply(queueState(4, queued: [], status: "delivered", ids: ["held"]))
        #expect(messages(confirmed.items).map(\.queueState) == [.failed])
    }

    @Test func interruptingATurnStopsStreamingAndKeepsTheWrittenText() throws {
        let (inputs, expected) = try fixture("interruptedReply")
        var projector = CompanionChatProjector()
        projector.apply(event(1, "turn_started", ["trigger": .string("prompt")]))
        projector.apply(event(2, "agent_message_chunk", [
            "messageId": .string(try #require(inputs["messageId"]?.string)),
            "text": .string(try #require(inputs["text"]?.string))]))
        #expect(projector.status == .working)
        projector.apply(event(3, "turn_ended", ["stopReason": .string("cancelled")]))
        let reply = try #require(messages(projector.items).first)
        #expect(reply.text == expected["text"]?.string)
        #expect(reply.isStreaming == BehaviorSpecFixtures.bool(expected["streaming"]))
        #expect(projector.turnStartedAt == nil && projector.status == .idle)
        #expect(projector.sessionID == "conversation" && projector.isAwake, "The same conversation accepts another message")
    }

    @Test func liveReplyAndRecoveredHistoryEntryAppearOnce() async throws {
        let (inputs, expected) = try fixture("duplicateReply")
        let ids = try #require(BehaviorSpecFixtures.stringArray(inputs["replyIds"]))
        let texts = try #require(BehaviorSpecFixtures.stringArray(inputs["texts"]))
        let replies = zip(ids, texts).enumerated().map { index, reply in
            event(index + 1, "agent_message", ["messageId": .string(reply.0), "text": .string(reply.1)])
        }
        var live = CompanionChatProjector()
        live.apply(replies[0])
        let recovered = await live.appending([.object(["events": .array(replies), "state": .string("idle")])])
        #expect(messages(recovered.items).map(\.text) == BehaviorSpecFixtures.stringArray(expected["texts"]))

        // The store's history replacement over the live row also leaves one copy.
        let store = store(Spec07Service())
        defer { store.shutdown() }
        store.apply(.upsert(target, live.items[0], sequence: 1))
        store.apply(.timeline(target, items: recovered.items, sequence: 2, reset: false, sessionID: "conversation"))
        #expect(messages(store.conversation(for: target).items).map(\.text) == texts)
    }

    @Test func pendingQuestionOlderThanTheRecoveredPageStaysAnswerableUntilResolved() async throws {
        let (inputs, expected) = try fixture("pendingQuestion")
        let ids = try #require(BehaviorSpecFixtures.stringArray(inputs["questionIds"]))
        let answered = try #require(inputs["answeredId"]?.string)
        let limit = Int(try #require(inputs["pageLimit"]?.integer))
        let latest = try #require(inputs["latestReply"]?.string)
        func question(_ sequence: Int, _ id: String) -> AnnexJSON {
            event(sequence, "question", ["requestId": .string(id), "questions": .array([
                .object(["id": .string(id), "prompt": .string("Which \(id)?"), "allowFreeText": .bool(true)])])])
        }
        let history = ids.enumerated().map { question($0.offset + 1, $0.element) }
            + [event(3, "question_resolved", ["requestId": .string(answered)]),
               event(4, "agent_message", ["messageId": .string("latest"), "text": .string(latest)])]
        let unanswered = history.prefix(ids.count).filter { $0["data"]?["requestId"]?.string != answered }
        let snapshot = AnnexJSON.object([
            "sessionId": .string("conversation"), "events": .array(Array(history.suffix(limit))),
            "pendingQuestions": .array(Array(unanswered)), "state": .string("waiting_input")])
        var recovered = await CompanionChatProjector.replaying(snapshot)
        #expect(pendingIDs(recovered.items).questions == BehaviorSpecFixtures.stringArray(expected["pendingIds"]))
        #expect(messages(recovered.items).last?.text == expected["latestReply"]?.string)
        #expect(recovered.status == .waiting)

        let remaining = try #require(pendingIDs(recovered.items).questions.first)
        recovered.apply(event(5, "question_resolved", ["requestId": .string(remaining)]))
        #expect(pendingIDs(recovered.items).questions.isEmpty)
    }

    @Test func endingASessionLeavesNeitherInteractionAnswerable() async throws {
        let (inputs, expected) = try fixture("endedSession")
        let questionID = try #require(inputs["questionId"]?.string)
        let permissionID = try #require(inputs["permissionId"]?.string)
        let events = [
            event(1, "question", ["requestId": .string(questionID), "questions": .array([
                .object(["id": .string(questionID), "prompt": .string("Which region?"), "allowFreeText": .bool(true)])])]),
            event(2, "permission_request", ["requestId": .string(permissionID), "title": .string("Review plan"),
                                            "options": .array([.object(["optionId": .string("once"), "label": .string("Allow"),
                                                                        "kind": .string("allow_once")])])])]
        var projector = CompanionChatProjector()
        for value in events { projector.apply(value) }
        #expect(pendingIDs(projector.items).questions == [questionID])
        #expect(pendingIDs(projector.items).permissions == [permissionID])
        let recovered = await CompanionChatProjector.replaying(.object([
            "sessionId": .string("conversation"), "readOnly": .bool(true), "state": .string("sleeping"),
            "events": .array(events + [event(3, "session_ended", ["reason": .string("stopped")])])]))
        #expect(!recovered.isAwake)

        // Go-observable safety: the ended agent's catalog offers no answer or approve capability, so nothing is sent.
        let service = Spec07Service()
        let store = store(service, status: .stopped, capabilities: [.chat, .wake])
        defer { store.shutdown() }
        store.apply(.timeline(target, items: recovered.items, sequence: 3, reset: true, sessionID: "conversation"))
        for item in store.conversation(for: target).items {
            switch item {
            case .question(let question):
                await store.answer(question, answers: [questionID: .text("eu")], target: target)
            case .approval(let approval):
                let option = try #require(approval.options.first)
                #expect(await store.respond(approval, option: option, target: target) != .attempted)
            default: break
            }
        }
        #expect(service.answered.isEmpty && service.responded.isEmpty)

        let pending = pendingIDs(recovered.items)
        withKnownIssue("Real Desktop/Go drift: session_ended leaves question and permission rows pending in CompanionChatProjector") {
            #expect(pending.questions == BehaviorSpecFixtures.stringArray(expected["pendingQuestionIds"]))
            #expect(pending.permissions == BehaviorSpecFixtures.stringArray(expected["pendingPermissionIds"]))
        }
    }
}
