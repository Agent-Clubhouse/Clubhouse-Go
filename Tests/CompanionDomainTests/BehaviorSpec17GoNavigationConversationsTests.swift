import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

@MainActor private final class Spec17Service: CompanionService {
    var sendCount = 0
    var responses: [String] = []
    var holdsResponse = false
    private var responseGate: CheckedContinuation<Void, Never>?
    var isHoldingResponse: Bool { responseGate != nil }

    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt {
        sendCount += 1
        return .init(clientCommandID: request.clientCommandID)
    }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {
        responses.append(approvalID)
        if holdsResponse { await withCheckedContinuation { responseGate = $0 } }
    }
    func releaseResponse() { responseGate?.resume(); responseGate = nil }
}

private struct Spec17Target {
    let target: CompanionTarget
    let computer: String
    let project: String
    let agent: String

    init(_ json: AnnexJSON) throws {
        target = .init(hostID: try #require(json["machine"]?.string), projectID: try #require(json["projectId"]?.string),
                       agentID: try #require(json["agentId"]?.string))
        computer = try #require(json["computer"]?.string)
        project = try #require(json["project"]?.string)
        agent = try #require(json["agent"]?.string)
    }
}

/// Wave 2 binding for Domain 17 (`go-navigation-and-drafts.feature`, `go-needs-you-triage.feature`), Go-only.
///
/// Search's name and project predicate lives in `CompanionSearchView`, which SwiftPM does not compile, so the
/// search cases bind the catalog that view filters and the navigation it drives. The Needs you swipe is bound
/// through the real `CompanionDecisionQueue` with the root view's commit (`store.respond(presentation:)`).
@Suite @MainActor struct BehaviorSpec17GoNavigationConversationsTests {
    private func fixture() throws -> AnnexJSON { try BehaviorSpecFixtures.json("go-navigation-and-conversations.json") }

    private func targets() throws -> [String: Spec17Target] {
        let all = try #require(try fixture()["targets"])
        let studio = try #require(all["studio"])
        let travel = try #require(all["travel"])
        return ["studio": try Spec17Target(studio), "travel": try Spec17Target(travel)]
    }

    private func pick(_ targets: [String: Spec17Target], _ key: String?) throws -> Spec17Target {
        let name = try #require(key)
        return try #require(targets[name])
    }

    private func scenario(_ group: String, _ name: String) throws -> AnnexJSON {
        try #require(try fixture()[group]?[name])
    }

    private func strings(_ value: AnnexJSON?) throws -> [String] { try #require(BehaviorSpecFixtures.stringArray(value)) }

    private func hosts(_ targets: [String: Spec17Target], status: [String: CompanionAgentStatus] = [:],
                       connection: CompanionConnection = .connected) -> [CompanionHost] {
        targets.sorted { $0.key < $1.key }.map { key, value in
            var host = CompanionHost(id: value.target.hostID, name: value.computer, endpoint: "", connection: connection,
                projects: [.init(id: value.target.projectID, name: value.project, agents: [
                    .init(id: value.target, name: value.agent, subtitle: "", status: status[key] ?? .idle,
                          capabilities: [.chat, .approve, .answer])])])
            host.canControl = true
            host.controlEpoch = "epoch-\(key)"
            return host
        }
    }

    private func reply(_ id: String) -> CompanionTimelineItem { .message(.init(id: id, role: .assistant, text: id)) }

    private func approval(_ id: String, summary: String = "Write the draft report", at seconds: TimeInterval = 1) -> CompanionApproval {
        CompanionApproval(id: id, toolName: "Write", summary: summary,
                          options: [.init(id: "once", label: "Allow", kind: .allowOnce), .init(id: "no", label: "Deny", kind: .rejectOnce)],
                          requestedAt: Date(timeIntervalSince1970: seconds))
    }

    private func question(_ id: String, at seconds: TimeInterval = 2) -> CompanionQuestion {
        .init(id: id, prompts: [.init(id: id, text: "Which one?", options: [], allowsMultiple: false, allowsFreeText: true)],
              requestedAt: Date(timeIntervalSince1970: seconds))
    }

    private func timeline(_ store: CompanionStore, _ target: CompanionTarget, _ items: [CompanionTimelineItem],
                          sequence: Int = 1, session: String = "chat") {
        store.apply(.timeline(target, items: items, sequence: sequence, reset: true, sessionID: session))
    }

    private func pending(_ store: CompanionStore, _ target: CompanionTarget) -> [String] {
        CompanionPendingDecision.pending(in: store.conversationDecisions(for: target).decisionItems).map {
            switch $0 {
            case .approval(let value): value.id
            case .question(let value): value.id
            }
        }
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
        let suite = "spec17.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    // MARK: Targets and navigation

    @Test func sameNamedAgentsStayDistinctAndTheChosenOneOpens() throws {
        let targets = try targets()
        let spec = try scenario("navigation", "searchByAgent")
        let store = CompanionStore(service: Spec17Service())
        defer { store.shutdown() }
        store.apply(.hosts(hosts(targets)))
        let matches = try strings(spec["matches"]).map { try #require(targets[$0]) }
        #expect(Set(store.allAgents.map(\.id)) == Set(matches.map(\.target)))
        #expect(store.allAgents.allSatisfy { $0.name == spec["query"]?.string })
        for match in matches { #expect(store.host(for: match.target)?.name == match.computer) }

        let chosen = try pick(targets, spec["chosen"]?.string)
        let expected = try pick(targets, spec["expectedConversation"]?.string)
        for (key, value) in targets { timeline(store, value.target, [reply(key)]) }
        var navigation = CompanionNavigation()
        navigation.select(.search)
        navigation.open(chosen.target, hosts: store.hosts)
        let visible = try #require(navigation.visibleAgent)
        #expect(visible == expected.target)
        #expect(store.conversation(for: visible).items.map(\.id) == ["message:\(try #require(spec["expectedConversation"]?.string))"])
    }

    @Test func projectMatchesStayPerComputerAndBackReturnsToTheChosenProject() throws {
        let targets = try targets()
        let spec = try scenario("navigation", "searchByProject")
        let store = CompanionStore(service: Spec17Service())
        defer { store.shutdown() }
        store.apply(.hosts(hosts(targets)))
        let entries = store.projectEntries.filter { $0.project.name == spec["query"]?.string }
        let matches = try strings(spec["matches"]).map { try #require(targets[$0]) }
        #expect(entries.count == matches.count)
        #expect(Set(entries.map(\.machineNames)) == Set(matches.map(\.computer)))

        let chosen = try pick(targets, spec["chosen"]?.string)
        let expected = try pick(targets, spec["expectedReturnProject"]?.string)
        let page = CompanionProjectTarget(hostID: chosen.target.hostID, projectID: chosen.target.projectID)
        var navigation = CompanionNavigation()
        navigation.select(.search)
        navigation.setPath([.project(page)], for: .search, hosts: store.hosts)
        navigation.open(chosen.target, hosts: store.hosts, projects: store.projectEntries)
        #expect(navigation.visibleAgent == chosen.target)
        navigation.setPath(Array((navigation.paths[.search] ?? []).dropLast()), for: .search, hosts: store.hosts)
        #expect(navigation.paths[.search] == [.project(.init(hostID: expected.target.hostID, projectID: expected.target.projectID))])
    }

    @Test func recentAgentsReopenTheSameConversationAfterRelaunch() throws {
        let targets = try targets()
        let spec = try scenario("navigation", "recentConversation")
        let last = try pick(targets, spec["lastOpened"]?.string)
        let expected = try pick(targets, spec["expectedConversation"]?.string)
        withDefaults { defaults in
            let before = CompanionPreferences(defaults: defaults, systemDeviceName: "Phone")
            before.recordOpenedAgent(try! #require(targets["studio"]).target)
            before.recordOpenedAgent(last.target)

            let after = CompanionPreferences(defaults: defaults, systemDeviceName: "Phone")
            #expect(after.recentAgents.first == expected.target)
            var navigation = CompanionNavigation()
            navigation.open(after.recentAgents[0], hosts: hosts(targets))
            #expect(navigation.visibleAgent == expected.target)
        }
    }

    // MARK: Drafts

    @Test(arguments: [false, true]) func sameNamedAgentsRecoverSeparateDraftsWithoutSending(compacted: Bool) throws {
        let targets = try targets()
        let spec = try scenario("navigation", "draftIsolation")
        try withDefaults { defaults in
            let service = Spec17Service()
            let before = CompanionStore(service: service, draftPersistence: CompanionLocalDrafts(defaults: defaults))
            for key in ["studio", "travel"] {
                before.setDraft(spec["drafts"]?[key]?.string, for: try pick(targets, key).target)
            }
            if compacted { before.flushDrafts() }

            let after = CompanionStore(service: service, draftPersistence: CompanionLocalDrafts(defaults: defaults))
            for key in ["studio", "travel"] {
                #expect(after.drafts[try #require(targets[key]).target] == spec["expectedAfterRelaunch"]?[key]?.string)
            }
            #expect(Int64(service.sendCount) == spec["expectedSendCount"]?.integer)
        }
    }

    @Test func clearedDraftStaysEmptyAfterRelaunch() throws {
        let targets = try targets()
        let spec = try scenario("navigation", "draftClear")
        let cleared = try #require(spec["cleared"]?.string)
        try withDefaults { defaults in
            let before = CompanionStore(service: Spec17Service(), draftPersistence: CompanionLocalDrafts(defaults: defaults))
            for key in ["studio", "travel"] {
                before.setDraft(spec["drafts"]?[key]?.string, for: try pick(targets, key).target)
            }
            before.flushDrafts()
            before.setDraft("", for: try #require(targets[cleared]).target)

            let after = CompanionStore(service: Spec17Service(), draftPersistence: CompanionLocalDrafts(defaults: defaults))
            #expect((after.drafts[try #require(targets[cleared]).target] ?? "").isEmpty)
            #expect(after.drafts[try #require(targets["travel"]).target] == spec["expectedAfterRelaunch"]?["travel"]?.string)
        }
    }

    @Test func reconnectRefreshesHistoryOnceAndKeepsTheDraft() async throws {
        let targets = try targets()
        let spec = try scenario("navigation", "historyRefresh")
        let fixtureTarget = try pick(targets, spec["target"]?.string).target
        let session = try #require(spec["session"]?.string)
        let projectID = fixtureTarget.projectID, agentID = fixtureTarget.agentID
        let target = CompanionTarget(hostID: LiveServiceHarness.hostID, projectID: projectID, agentID: agentID)
        func history(_ ids: [String]) -> AnnexJSON {
            LiveServiceHarness.chatSnapshot(session: session, fields: ["events": .array(ids.enumerated().map {
                LiveServiceHarness.chatEvent(session, sequence: Int64($0.offset + 1), type: "agent_message",
                                             data: ["messageId": .string($0.element), "text": .string($0.element)])
            })])
        }
        let before = history(try strings(spec["beforeDisconnect"]))
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setProjects(.array([.object(["id": .string(projectID), "name": .string("Project")])]))
            await transport.setAgents(.array([.object(["id": .string(agentID), "name": .string("Agent"),
                                                       "status": .string("idle")])]))
            await transport.setRead("chat", before)
        })
        defer { h.stop() }
        h.store.selection = target
        await h.store.load(target)
        try await h.waitUntil { h.store.conversation(for: target).isLoaded }
        h.store.setDraft(try #require(spec["draft"]?.string), for: target)

        await h.transport.setRead("chat", history(try strings(spec["desktopHistory"])))
        let reads = await h.transport.chatReads.count
        // The connection drops and comes back after the missed events can no longer be replayed.
        await h.transport.emit(.connection(.reconnecting(attempt: 1, delaySeconds: 0.5)))
        try await h.waitUntil { h.host?.connection == .reconnecting }
        await h.transport.emit(.resyncRequired(.replayGap))
        await h.transport.emit(.connection(.connected))
        let expected = try strings(spec["expectedHistory"]).map { "message:\($0)" }
        try await h.waitUntil {
            h.store.conversation(for: target).items.map(\.id) == expected && h.host?.connection == .connected
        }
        #expect(await h.transport.chatReads.count == reads + 1)
        #expect(h.store.drafts[target] == spec["expectedDraft"]?.string)
        #expect(await h.transport.executed.isEmpty)
    }

    // MARK: Needs you

    @Test func decisionsAreDistinguishedByComputerAndKind() throws {
        let targets = try targets()
        let spec = try scenario("triage", "attentionRouting")
        let requests = try #require(BehaviorSpecFixtures.array(spec["requests"]))
        let store = CompanionStore(service: Spec17Service())
        defer { store.shutdown() }
        store.apply(.hosts(hosts(targets, status: ["studio": .approval, "travel": .waiting])))
        for request in requests {
            let id = try #require(request["id"]?.string)
            let target = try pick(targets, request["target"]?.string).target
            timeline(store, target, [request["kind"]?.string == "approval" ? .approval(approval(id)) : .question(question(id))])
        }
        let items = store.attentionItems()
        #expect(items.count == requests.count)
        #expect(Set(items.map(\.hostName)) == Set(targets.values.map(\.computer)))

        let expected = try #require(spec["expectedRequest"])
        let chosen = try pick(targets, spec["chosen"]?.string)
        let item = try #require(items.first { $0.agent.id == chosen.target })
        guard case .question(let opened) = item.kind else { Issue.record("Expected a question"); return }
        #expect(opened.id == expected["id"]?.string && expected["kind"]?.string == "question")
        var navigation = CompanionNavigation()
        navigation.open(item.agent.id, hosts: store.hosts)
        #expect(navigation.visibleAgent == (try pick(targets, expected["target"]?.string)).target)
        #expect(pending(store, chosen.target) == [opened.id])
    }

    @Test func anOlderApprovalOutsideRecentHistoryIsReachableBesideTheNewerQuestion() async throws {
        let targets = try targets()
        let spec = try scenario("triage", "olderRequest")
        let target = try pick(targets, spec["target"]?.string).target
        let older = try #require(spec["olderApproval"]?.string)
        let recent = try #require(try strings(spec["recentHistory"]).first)
        func event(_ sequence: Int64, _ type: String, _ data: [String: AnnexJSON]) -> AnnexJSON {
            .object(["sessionId": .string("chat"), "seq": .integer(sequence), "ts": .integer(sequence * 1000),
                     "type": .string(type), "data": .object(data)])
        }
        let projected = await CompanionChatProjector.replaying(.object([
            "sessionId": .string("chat"), "state": .string("waiting_permission"),
            "events": .array([event(9, "question", ["requestId": .string(recent), "questions": .array([
                .object(["id": .string("q"), "prompt": .string("Which one?"), "allowFreeText": .bool(true)])])])]),
            "pendingPermissions": .array([event(2, "permission_request", ["requestId": .string(older),
                "title": .string("Review"), "options": .array([.object(["optionId": .string("once"),
                    "label": .string("Allow"), "kind": .string("allow_once")])])])])]))
        let store = CompanionStore(service: Spec17Service())
        defer { store.shutdown() }
        store.apply(.hosts(hosts(targets, status: ["studio": .approval])))
        timeline(store, target, projected.items)

        let item = try #require(store.attentionItems().first { $0.agent.id == target })
        guard case .approval(let opened) = item.kind else { Issue.record("Expected the approval card"); return }
        #expect(opened.id == spec["expectedOpenedRequest"]?.string)
        let queue = CompanionPendingDecision.pending(in: store.conversationDecisions(for: target).decisionItems)
        let selected = CompanionPendingDecision.selected(in: queue, id: "approval:\(spec["selectedRequest"]?.string ?? "")")
        guard case .approval(let chosen) = selected else { Issue.record("Expected the older approval"); return }
        #expect(chosen.id == older)
        #expect(pending(store, target) == [older, try #require(spec["expectedStillPending"]?.string)])
    }

    @Test func aSubmittedDecisionStaysVisibleUntilConfirmed() async throws {
        let targets = try targets()
        let spec = try scenario("triage", "submitting")
        let target = try #require(targets["studio"]).target
        let first = approval(try #require(spec["approval"]?.string))
        let service = Spec17Service()
        service.holdsResponse = true
        let store = CompanionStore(service: service)
        defer { store.shutdown() }
        store.apply(.hosts(hosts(targets, status: ["studio": .approval])))
        timeline(store, target, [.approval(first), .question(question(try #require(spec["question"]?.string)))])

        let sending = Task { await store.respond(first, option: first.options[0], target: target) }
        try await waitUntil("the response to be in flight") { service.isHoldingResponse }
        #expect(pending(store, target) == (try strings(spec["expectedWhileSubmitting"])))
        let waiting = CompanionPendingDecision.pending(in: store.conversationDecisions(for: target).decisionItems)
        #expect(waiting.first?.isSubmitting == true && waiting.last?.isSubmitting == false)
        service.releaseResponse()
        #expect(await sending.value == .attempted)
        #expect(pending(store, target) == (try strings(spec["expectedAfterConfirmation"])))
    }

    private func queued(_ store: CompanionStore, _ approval: CompanionApproval, _ target: CompanionTarget) -> CompanionDecisionQueue.Pending {
        let presentation = store.decisionPresentation(.approval(approval), target: target)
        return .init(approval: approval, option: approval.options[0], target: target, agentName: "Reviewer",
                     epoch: presentation.epoch, sessionID: presentation.sessionID, attemptID: presentation.attemptID,
                     scopeGeneration: presentation.scopeGeneration, connectionGeneration: presentation.connectionGeneration)
    }

    @Test func undoingASwipeSendsNothing() async throws {
        let targets = try targets()
        let spec = try scenario("triage", "undo")
        let target = try #require(targets["studio"]).target
        let request = approval(try #require(spec["request"]?.string))
        let service = Spec17Service()
        let store = CompanionStore(service: service)
        defer { store.shutdown() }
        store.apply(.hosts(hosts(targets, status: ["studio": .approval])))
        timeline(store, target, [.approval(request)])

        let clock = AnnexManualClock()
        let queue = CompanionDecisionQueue(clock: clock.clock) { await store.respond($0.presentation, option: $0.option) }
        let decision = queued(store, request, target)
        queue.schedule(decision)
        await clock.waitForSleepers()
        queue.undo(decision.id)
        clock.advance(by: .seconds(10))
        await queue.send(decision.id)
        #expect(Int64(service.responses.count) == spec["expectedSendCount"]?.integer)
        #expect(pending(store, target) == (try strings(spec["expectedPending"])))
        #expect(queue.pending.isEmpty)
    }

    @Test func aReplacedRequestIsNeverAnsweredByTheQueuedSwipe() async throws {
        let targets = try targets()
        let spec = try scenario("triage", "replacement")
        let target = try #require(targets["studio"]).target
        let id = try #require(spec["request"]?.string)
        let reviewed = approval(id, summary: try #require(spec["reviewedSummary"]?.string))
        let service = Spec17Service()
        let store = CompanionStore(service: service)
        defer { store.shutdown() }
        store.apply(.hosts(hosts(targets, status: ["studio": .approval])))
        timeline(store, target, [.approval(reviewed)])

        var outcomes: [CompanionDecisionResponseOutcome] = []
        let queue = CompanionDecisionQueue { decision in
            let outcome = await store.respond(decision.presentation, option: decision.option)
            outcomes.append(outcome)
            return outcome
        }
        let decision = queued(store, reviewed, target)
        queue.schedule(decision)
        let current = approval(id, summary: try #require(spec["currentSummary"]?.string))
        timeline(store, target, [.approval(current)], sequence: 2)
        await queue.send(decision.id)
        #expect(outcomes == [.notSent(.requestChanged)])
        #expect(Int64(service.responses.count) == spec["expectedSendCount"]?.integer)
        #expect(pending(store, target) == (try strings(spec["expectedPending"])))
        #expect(CompanionPendingDecision.pending(in: store.conversationDecisions(for: target).decisionItems) == [.approval(current)])
    }

    @Test func needsYouShowsOnlyCurrentDecisionsAfterReturningFromChat() throws {
        let targets = try targets()
        let spec = try scenario("triage", "returnFromChat")
        let ids = try strings(spec["pendingAtOpen"])
        let resolved = try #require(spec["resolvedInChat"]?.string)
        let target = try #require(targets["studio"]).target
        let store = CompanionStore(service: Spec17Service())
        defer { store.shutdown() }
        store.apply(.hosts(hosts(targets, status: ["studio": .approval])))
        var request = approval(resolved)
        timeline(store, target, [.approval(request), .question(question(ids[1]))])
        #expect(pending(store, target) == ids)

        request.resolution = .allowed
        store.apply(.upsert(target, .approval(request), sequence: 2))
        store.apply(.hosts(hosts(targets, status: ["studio": .waiting])))
        #expect(pending(store, target) == (try strings(spec["expectedOnReturn"])))
        let item = try #require(store.attentionItems().first { $0.agent.id == target })
        guard case .question(let remaining) = item.kind else { Issue.record("Expected the remaining question"); return }
        #expect([remaining.id] == (try strings(spec["expectedOnReturn"])))
    }
}
