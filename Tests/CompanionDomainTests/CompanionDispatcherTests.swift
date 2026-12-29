import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

// The desktop's app-wide Dispatcher (`dispatcher` v1, desktop #2533): one durable agent outside every project.

private func json(_ text: String) throws -> AnnexJSON { try JSONDecoder().decode(AnnexJSON.self, from: Data(text.utf8)) }

private let dispatcherID = "durable_dispatcher"
private let dispatcherProject = "__dispatcher__"

private func dispatcherFeature(enabled: Bool = true, newLayout: Bool? = nil) -> AnnexJSON {
    var fields: [String: AnnexJSON] = ["version": .integer(1), "enabled": .bool(enabled), "projectId": .string(dispatcherProject),
                                       "snapshotField": .string("dispatcher"), "event": .string("dispatcher:changed")]
    if let newLayout { fields["newLayout"] = .bool(newLayout) }
    return .object(fields)
}

/// The snapshot's `dispatcher`, with its agent in the catalog's shape.
private func dispatcherSnapshot(name: String = "Dispatcher", status: String = "running", detailed: AnnexJSON? = nil) -> AnnexJSON {
    var agent: [String: AnnexJSON] = ["id": .string(dispatcherID), "name": .string(name), "kind": .string("durable"), "status": .string(status),
                                      "projectId": .string(dispatcherProject), "isDispatcher": .bool(true), "color": .string("cyan"),
                                      "access": .string("full_access"), "lastActivityAt": .integer(1_760_000_000_000)]
    if let detailed { agent["detailedStatus"] = detailed }
    return .object(["enabled": .bool(true), "flagOn": .bool(true), "projectId": .string(dispatcherProject), "agent": .object(agent)])
}

@MainActor private func startWithDispatcher(enabled: Bool = true) async throws -> LiveServiceHarness {
    try await LiveServiceHarness.start(configure: { transport in
        await transport.setFeature("dispatcher", dispatcherFeature(enabled: enabled))
        await transport.addCommands(["dispatcher.setEnabled", "agent.update"])
    })
}

@MainActor private func sendSnapshot(_ harness: LiveServiceHarness, dispatcher: AnnexJSON) async throws {
    await harness.transport.emit(harness.snapshotEvent(["dispatcher": dispatcher]))
}

private let fixtureHostID = "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef"
private let dispatcherTarget = CompanionTarget(hostID: fixtureHostID, projectID: dispatcherProject, agentID: dispatcherID)

// MARK: Transport

@Suite struct DispatcherTransportTests {
    private func caps(_ extra: String) throws -> AnnexCapabilities {
        try json(#"{"version":1,"epoch":"e","controlAuth":"mtls-pinned-client","client":{"version":"0.43.0"},"commands":["agent.update","dispatcher.setEnabled"],"idempotency":{"scope":"s","maxEntries":1,"ttlMs":1}\#(extra)}"#)
            .decode(AnnexCapabilities.self)
    }

    @Test func capabilityDecodes() throws {
        let on = try caps(#","dispatcher":{"version":1,"enabled":true,"flagOn":true,"newLayout":false,"projectId":"__dispatcher__","snapshotField":"dispatcher"}"#)
        #expect(on.dispatcher == .init(enabled: true, newLayout: false, projectID: "__dispatcher__"))
        let missing = try caps("")
        #expect(missing.dispatcher == nil)
    }

    @Test func aMalformedBlockReadsAsOffWithoutFailingTheDocument() throws {
        let odd = try caps(#","dispatcher":{"version":"one","enabled":"yes","projectId":""}"#)
        #expect(odd.dispatcher?.enabled == false && odd.dispatcher?.projectID == "__dispatcher__")
        #expect(odd.dispatcher?.newLayout == true, "A draft that doesn't say is taken as the New layout")
        let wrongType = try caps(#","dispatcher":"on""#)
        #expect(wrongType.dispatcher == nil)
    }

    @Test func setEnabledEncodesAsTheDesktopTakesIt() throws {
        let command = AnnexCommand(commandID: "c1", epoch: "e1", kind: .setDispatcherEnabled(true))
        #expect(command.type == "dispatcher.setEnabled")
        #expect(try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())
                == .object(["version": .integer(1), "commandId": .string("c1"), "epoch": .string("e1"), "type": .string("dispatcher.setEnabled"), "enabled": .bool(true)]))
        #expect(command.diagnosticOperation == .command)
    }

    @Test func orchestrationPatchCarriesTheNewFields() throws {
        let update = AnnexAgentUpdate(agentID: "a", orchestration: .init(crossProjectHelpers: .set(true), connectToDispatcher: .clear))
        let encoded = try JSONDecoder().decode(AnnexJSON.self, from: AnnexCommand(commandID: "c", epoch: "e", kind: .update(update)).encoded())
        #expect(encoded["orchestration"] == .object(["crossProjectHelpers": .bool(true), "connectToDispatcher": .null]))
        let create = AnnexAgentCreate(projectID: "p", name: "n", color: "c", orchestration: .init(orchestrate: .set(true), connectToDispatcher: .set(true)))
        let created = try JSONDecoder().decode(AnnexJSON.self, from: AnnexCommand(commandID: "c", epoch: "e", kind: .create(create)).encoded())
        #expect(created["orchestration"] == .object(["orchestrate": .bool(true), "connectToDispatcher": .bool(true)]))
    }
}

// MARK: Orchestration and messages

@Suite struct DispatcherDomainTests {
    @Test(arguments: [
        ("Dispatcher controller", "Dispatcher controller"),
        ("Navi", "Navi"),
        ("", "Dispatcher"),
        (" \n\t", "Dispatcher"),
        (" Dispatcher controller ", " Dispatcher controller "),
        ("Dispatcher controller 2", "Dispatcher controller 2"),
    ])
    func chatDisplayNamePreservesChosenNamesAndDefaultsOnlyBlanks(name: String, expected: String) {
        #expect(CompanionDispatcher.chatDisplayName(name) == expected)
        var agent = CompanionAgent(id: dispatcherTarget, name: name, subtitle: "", status: .idle)
        agent.isDispatcher = true
        #expect(agent.displayName == expected)
        agent.isDispatcher = false
        #expect(agent.displayName == name, "Ordinary agents and actual controller identities are not renamed")
    }

    @MainActor @Test func settingsIdentityNamesEveryChatProjectionWithoutChangingItsTarget() {
        var agent = CompanionAgent(id: dispatcherTarget, name: "Dispatcher controller", subtitle: "", status: .waiting)
        agent.isDispatcher = true
        var host = CompanionHost(id: fixtureHostID, name: "Studio", endpoint: "", connection: .connected, projects: [],
                                 dispatcher: .init(enabled: true, agent: agent))
        var settings = CompanionPreviewService.previewDispatcherSettings
        settings.agentID = dispatcherID
        settings.identity.name = "Navi"
        host.dispatcherSettings = settings
        let store = CompanionStore(service: CompanionPreviewService())
        store.hosts = [host]
        var navigation = CompanionNavigation(lastTab: .dispatcher)
        navigation.update(hosts: [host])
        #expect(navigation.dispatcherTitle(hosts: [host]) == "Navi")
        #expect(navigation.dispatcherTarget == dispatcherTarget)
        #expect(navigation.dispatcherDesktops.first?.accessibilityLabel == "Navi on Studio")
        #expect(host.agent(for: dispatcherTarget)?.name == "Navi")
        #expect(host.allAgents.first?.name == "Navi")
        #expect(store.attentionItems().first?.agent.name == "Navi")
        #expect(store.reviewEntries.first?.agent.name == "Navi")

        host.dispatcherSettings?.agentID = "another-chat"
        #expect(host.dispatcherDisplayName == "Dispatcher controller", "Settings from another agent cannot supply its name")
        host.dispatcherSettings = nil
        #expect(host.dispatcherDisplayName == "Dispatcher controller")
        host.dispatcher?.agent?.name = "Echo"
        #expect(host.dispatcherDisplayName == "Echo", "The catalog also carries chosen chat names")
    }

    @Test func controllerSendersStayDistinctFromTheChatForTypedAndOlderMessages() {
        var chat = CompanionAgent(id: dispatcherTarget, name: "Navi", subtitle: "", status: .idle)
        chat.isDispatcher = true
        let resolver = CompanionSenderResolver(agents: [chat])
        let controller = CompanionRoutedMessagePart.Sender(agentID: "durable_controller", name: "Dispatcher controller")
        #expect(resolver.avatarIdentity(for: controller)?.name == "Dispatcher controller")
        #expect(resolver.avatarIdentity(for: .init(agentID: dispatcherID, name: "Old chat name"))?.name == "Navi")
        let message = CompanionMessage(id: "controller", role: .user,
                                       text: "[FROM:Dispatcher controller] Work is ready.", source: "mcp")
        #expect(message.display == .others([.init(sender: .init(name: "Dispatcher controller"), text: "Work is ready.")]))
        #expect(message.text == "[FROM:Dispatcher controller] Work is ready.")
    }

    @MainActor @Test func anExplicitControllerChatNameSurvivesProjectionAndCachedNavigation() throws {
        var chat = CompanionAgent(id: dispatcherTarget, name: "Dispatcher controller", subtitle: "", status: .waiting)
        chat.isDispatcher = true
        var host = CompanionHost(id: fixtureHostID, name: "Studio", endpoint: "", connection: .connected, projects: [],
                                 dispatcher: .init(enabled: true, agent: chat))
        #expect(host.dispatcherDisplayName == "Dispatcher controller", "The snapshot already carries the chosen chat name")
        var settings = CompanionPreviewService.previewDispatcherSettings
        settings.agentID = dispatcherID
        settings.identity.name = "Dispatcher controller"
        host.dispatcherSettings = settings
        let agent = try #require(host.agent(for: dispatcherTarget))
        #expect(agent.name == "Dispatcher controller" && agent.displayName == "Dispatcher controller")
        let store = CompanionStore(service: CompanionPreviewService())
        store.hosts = [host]
        #expect(store.attentionItems().first?.agent.displayName == "Dispatcher controller")
        #expect(store.reviewEntries.first?.agent.displayName == "Dispatcher controller")
        #expect(CompanionSenderResolver(agents: host.allAgents).resolve(.init(agentID: dispatcherID, name: "Old name"))?.name == "Dispatcher controller")

        let desktop = try #require(CompanionDispatcherDesktop(host: host))
        let restored = try JSONDecoder().decode(CompanionDispatcherDesktop.self, from: JSONEncoder().encode(desktop))
        #expect(restored.displayName == "Dispatcher controller" && restored.target == dispatcherTarget)
        var navigation = CompanionNavigation(lastTab: .dispatcher, cached: [restored])
        navigation.update(hosts: [host])
        #expect(navigation.dispatcherTitle(hosts: [host]) == "Dispatcher controller")
    }

    @Test func policyDecodesConnectToDispatcherAndCrossProjectHelpers() throws {
        let policy = try #require(CompanionOrchestration(json: try json(#"""
        {"orchestrate":true,"crossProjectHelpers":true,"connectToDispatcher":true,"sources":{"crossProjectHelpers":"agent","connectToDispatcher":"default"}}
        """#)))
        #expect(policy.crossProjectHelpers && policy.connectToDispatcher)
        #expect(policy.sources == ["crossProjectHelpers": .agent, "connectToDispatcher": .default])
        let partial = try #require(CompanionOrchestration(json: try json(#"{"orchestrate":true,"connectToDispatcher":"yes"}"#)))
        #expect(!partial.crossProjectHelpers && !partial.connectToDispatcher, "Missing or odd fields read as off")
    }

    @Test func aChangeShowsBeforeTheDesktopAnswers() {
        let change = AnnexOrchestrationPatch(crossProjectHelpers: .set(true), connectToDispatcher: .set(true))
        let next = change.applied(to: CompanionOrchestration(orchestrate: true))
        #expect(next.crossProjectHelpers && next.connectToDispatcher && next.sources["connectToDispatcher"] == .agent)
    }

    @Test func relayedDispatcherUsesTheSharedDesktopDisplayAndKeepsCopyRaw() {
        var message = CompanionMessage(id: "m", role: .user, text: "[TASK:t] [FROM:Dispatcher] Do the thing", source: "mcp")
        #expect(message.display == .others([.init(sender: .init(name: "Dispatcher"), text: "Do the thing")]))
        #expect(message.text == "[TASK:t] [FROM:Dispatcher] Do the thing")
        message.isSteered = true
        #expect(message.metaLabels == ["Steered into the running turn"])
    }

    @Test func dispatcherNotesAndTheTurnOnBlocker() {
        #expect(CompanionDispatcher(enabled: false, newLayout: false).turnOnBlocker == CompanionDispatcher.layoutOffNote)
        #expect(CompanionDispatcher(enabled: false).turnOnBlocker == nil)
        #expect(CompanionDispatcher(enabled: true).isLoading)
        for code in ["dispatcher_off", "dispatcher_locked", "dispatcher_layout_off"] {
            #expect(CompanionAgentCommandError.message(code: code, message: code) != nil, "\(code)")
        }
        #expect(CompanionAgentCommandError.message(code: "orchestration_has_helpers", message: nil)?.contains("other projects") == true)
    }
}

// MARK: Projects audit

@Suite struct DispatcherProjectsAuditTests {
    private func host(dispatcherStatus: CompanionAgentStatus = .idle, enabled: Bool = true) -> CompanionHost {
        var agent = CompanionAgent(id: dispatcherTarget, name: "Dispatcher", subtitle: "", status: dispatcherStatus, executionMode: "pty")
        agent.isDispatcher = true
        let worker = CompanionAgent(id: .init(hostID: fixtureHostID, projectID: "project", agentID: "agent"), name: "Agent", subtitle: "", status: .idle)
        return .init(id: fixtureHostID, name: "Mac", endpoint: "", connection: .connected,
                     projects: [.init(id: "project", name: "Project", agents: [worker])],
                     terminal: .init(projectShell: true, agentShell: true, agentAttach: true),
                     dispatcher: .init(enabled: enabled, agent: agent))
    }

    @MainActor @Test func listingAgentsKeepsTheDispatcherAfterEachHostAndReturnsAValueSnapshot() throws {
        var first = host()
        let worker = first.projects[0].agents[0]
        first.projects.append(.init(id: "empty", name: "Empty", agents: []))
        var second = worker
        second.name = "Second"
        second.id.projectID = "extra"
        var duplicate = second
        duplicate.name = "Same target"
        first.projects.append(.init(id: "extra", name: "Extra", agents: [second, duplicate]))
        var other = host(enabled: false)
        other.id = "other"
        other.projects[0].agents[0].id.hostID = other.id
        other.projects[0].agents[0].name = "Other Mac"
        other.dispatcher = nil
        other.connection = .offline

        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        #expect(store.allAgents.isEmpty)
        store.apply(.hosts([first, other]))
        let dispatcher = try #require(first.dispatcherAgent)
        let expected = [worker, second, duplicate, dispatcher] + other.projects[0].agents
        let listed = store.allAgents
        store.apply(.hosts([other]))
        #expect(listed == expected)
        var single = store.allAgents
        #expect(single == other.projects[0].agents)
        try #require(single.count == 1)
        single[0].name = "Local change"
        #expect(store.allAgents.first?.name == "Other Mac")
        var alone = first
        alone.projects.removeAll()
        #expect(alone.allAgents == [dispatcher])
        alone.dispatcher?.agent = nil
        #expect(alone.allAgents.isEmpty)
    }

    @Test func theDispatcherIsAnAgentButNeverAProject() {
        let host = host()
        #expect(host.projects.map(\.id) == ["project"])
        #expect(host.allAgents.map(\.id.agentID) == ["agent", dispatcherID])
        #expect(host.agent(for: dispatcherTarget)?.isDispatcher == true)
        #expect(host.isDispatcher(dispatcherTarget) && !host.isDispatcher(.init(hostID: host.id, projectID: "project", agentID: "agent")))
        #expect(!host.isDispatcher(.init(hostID: "other", projectID: dispatcherProject, agentID: dispatcherID)))
        var off = host
        off.dispatcher?.enabled = false
        #expect(off.allAgents.count == 1 && off.agent(for: dispatcherTarget) == nil, "Turned off, its agent is gone everywhere")
    }

    @MainActor @Test func onlyTheDispatchersOwnTerminalOpens() {
        let host = host(dispatcherStatus: .working)
        #expect(CompanionTerminalAvailability.of(.agentShell(dispatcherTarget), host: host) == .hidden, "No project shell for it")
        #expect(CompanionTerminalAvailability.of(.project(.init(hostID: host.id, projectID: dispatcherProject)), host: host) == .hidden)
        #expect(CompanionTerminalAvailability.of(.agentPTY(dispatcherTarget), host: host) == .available, "Its own terminal, when it runs in one")
        #expect(CompanionTerminalSession.title(for: .agentPTY(dispatcherTarget), host: host) == "Dispatcher")
        #expect(CompanionTerminalAvailability.of(.agentShell(.init(hostID: host.id, projectID: "project", agentID: "agent")), host: host) == .available)
    }

    @MainActor @Test func storeListsItInNeedsYouAgentsAndReviewWithoutAProject() {
        let store = CompanionStore(service: CompanionPreviewService())
        store.apply(.hosts([host(dispatcherStatus: .approval)]))
        #expect(store.agent(for: dispatcherTarget)?.isDispatcher == true && store.isDispatcher(dispatcherTarget))
        let items = store.attentionItems()
        #expect(items.map(\.agent.id) == [dispatcherTarget] && items.first?.projectName == "Dispatcher")
        #expect(store.needsYouBadgeCount == 1)
        #expect(store.agentsNeedsYouFirst().first?.id == dispatcherTarget)
        #expect(store.reviewEntries.first?.projectName == "Dispatcher")
        #expect(store.projectEntries.map(\.project.id) == ["project"], "Home's projects, pins, idle rules and spawn never see it")
        #expect(store.sleepingAgents(in: .init(hostID: fixtureHostID, projectID: dispatcherProject)).isEmpty)
    }
}

// MARK: Live service

@MainActor @Suite(.serialized) struct DispatcherLiveServiceTests {
    @Test(arguments: [
        ("Dispatcher controller", "Dispatcher controller"),
        (" Navi ", " Navi "),
        ("", "Dispatcher"),
        (" \n\t", "Dispatcher"),
    ])
    func snapshotChatNameIsAuthoritativeBeforeSettingsLoad(name: String, expected: String) async throws {
        let harness = try await startWithDispatcher()
        defer { harness.stop() }
        try await sendSnapshot(harness, dispatcher: dispatcherSnapshot(name: name))
        try await harness.waitUntil { harness.host?.dispatcher?.agent != nil }
        let host = try #require(harness.host)
        #expect(host.dispatcherSettings == nil)
        #expect(host.dispatcher?.agent?.displayName == expected)
        #expect(host.dispatcherDisplayName == expected)
        var navigation = CompanionNavigation(lastTab: .dispatcher)
        navigation.update(hosts: [host])
        #expect(navigation.dispatcherTitle(hosts: [host]) == expected)
        #expect(navigation.dispatcherDesktops.first?.accessibilityLabel == "\(expected) on \(host.name)")
        #expect(navigation.dispatcherTarget == dispatcherTarget)
    }

    @Test func sendingToTheDispatcherUsesTheSnapshotsChatID() async throws {
        let harness = try await startWithDispatcher()
        defer { harness.stop() }
        try await sendSnapshot(harness, dispatcher: dispatcherSnapshot())
        try await harness.waitUntil { harness.host?.dispatcher?.agent != nil }
        var navigation = CompanionNavigation(lastTab: .dispatcher)
        navigation.update(hosts: try [#require(harness.host)])
        let target = try #require(navigation.dispatcherTarget)
        #expect(target == dispatcherTarget)
        await harness.transport.setRead("chat", LiveServiceHarness.chatSnapshot(session: "chat-session"))
        await harness.store.load(target)
        await harness.transport.enqueue(.completed(.object(["messageId": .string("sent")])))
        _ = try await harness.service.send(.init(target: target, text: "Hello", clientCommandID: "send-to-chat", isSteering: false))
        #expect(await harness.transport.executed.last?.kind == .send(agentID: dispatcherID, sessionID: "chat-session", text: "Hello", delivery: .auto))
    }

    @Test func anOlderDesktopWithoutTheCapabilityChangesNothing() async throws {
        let harness = try await LiveServiceHarness.start()
        defer { harness.stop() }
        await harness.transport.emit(harness.snapshotEvent(["dispatcher": dispatcherSnapshot()]))
        try await harness.waitUntil { harness.host?.projects.first?.agents.first?.name == "Agent" }
        try await harness.refreshCatalog()
        #expect(harness.host?.dispatcher == nil)
        #expect(harness.store.allAgents.map(\.id.agentID) == ["agent"])
    }

    @Test func theSnapshotsDispatcherBecomesItsOwnRowAndSurvivesRefreshes() async throws {
        let harness = try await startWithDispatcher()
        defer { harness.stop() }
        #expect(harness.host?.dispatcher?.isLoading == true, "On, before its agent arrives")
        try await sendSnapshot(harness, dispatcher: dispatcherSnapshot(detailed: .object(["state": .string("working"), "message": .string("Asking River")])))
        try await harness.waitUntil { harness.host?.dispatcher?.agent != nil }
        let agent = try #require(harness.store.agent(for: dispatcherTarget))
        #expect(agent.isDispatcher && agent.name == "Dispatcher" && agent.orchestration == nil && agent.access == .fullAccess)
        #expect(agent.detail?.message == "Asking River")
        #expect(harness.host?.projects.map(\.id) == ["project"], "Not a project")

        // REST refreshes never list it; the snapshot's entry stays.
        try await harness.refreshCatalog()
        #expect(harness.store.agent(for: dispatcherTarget) != nil)
    }

    @Test func itsChatAndStatusEventsReachIt() async throws {
        let harness = try await startWithDispatcher()
        defer { harness.stop() }
        try await sendSnapshot(harness, dispatcher: dispatcherSnapshot())
        try await harness.waitUntil { harness.host?.dispatcher?.agent != nil }
        await harness.transport.setRead("chat", LiveServiceHarness.chatSnapshot(session: "d1"))
        await harness.store.load(dispatcherTarget)
        #expect(harness.store.conversation(for: dispatcherTarget).isLoaded)

        await harness.transport.emit(.message(.init(type: "chat:event", payload: .object([
            "agentId": .string(dispatcherID),
            "event": LiveServiceHarness.chatEvent("d1", sequence: 2, type: "permission_request", data: [
                "requestId": .string("perm-1"), "toolName": .string("Bash"), "title": .string("Run ls"),
                "options": .array([.object(["optionId": .string("allow"), "label": .string("Allow"), "kind": .string("allow_once")])]),
            ]),
        ]))))
        try await harness.waitUntil { harness.store.agent(for: dispatcherTarget)?.status == .approval }
        #expect(harness.store.attentionItems().contains { $0.agent.id == dispatcherTarget && $0.projectName == "Dispatcher" })

        // A status change without a chat projection updates the remembered entry too.
        await harness.transport.emit(.message(.init(type: "agent:status", payload: .object(["id": .string(dispatcherID), "status": .string("sleeping")]))))
        try await harness.waitUntil { harness.store.agent(for: dispatcherTarget)?.status == .sleeping }
    }

    /// A status event without a detailed status clears the Dispatcher's, including one the snapshot's meta carried.
    @Test func aStatusWithoutDetailClearsTheDispatchersSnapshotDetail() async throws {
        let harness = try await startWithDispatcher()
        defer { harness.stop() }
        await harness.transport.emit(harness.snapshotEvent([
            "dispatcher": dispatcherSnapshot(detailed: .object(["state": .string("tool_error")])),
            "agentsMeta": .object([dispatcherID: .object(["detailedStatus": .object(["state": .string("needs_permission"), "message": .string("Allow?")])])])]))
        try await harness.waitUntil { harness.store.agent(for: dispatcherTarget)?.status == .failed }
        await harness.transport.emit(.message(.init(type: "agent:status", payload: .object(["id": .string(dispatcherID), "status": .string("running")]))))
        try await Task.sleep(for: .milliseconds(150))
        #expect(harness.store.agent(for: dispatcherTarget)?.status == .idle, "The snapshot's tool error or permission doesn't stay")
        #expect(harness.store.agent(for: dispatcherTarget)?.detail == nil)
    }

    // MARK: Awake is not working

    private func startWithOpenDispatcherChat() async throws -> LiveServiceHarness {
        let harness = try await startWithDispatcher()
        try await sendSnapshot(harness, dispatcher: dispatcherSnapshot(detailed: .null))
        try await harness.waitUntil { harness.host?.dispatcher?.agent != nil }
        await harness.transport.setRead("chat", LiveServiceHarness.chatSnapshot(session: "d1"))
        await harness.store.load(dispatcherTarget)
        #expect(harness.store.conversation(for: dispatcherTarget).isLoaded)
        return harness
    }

    private func sendStatus(_ harness: LiveServiceHarness, detailed: AnnexJSON? = nil) async {
        var payload: [String: AnnexJSON] = ["agentId": .string(dispatcherID), "status": .string("running")]
        if let detailed { payload["detailedStatus"] = detailed }
        await harness.transport.emit(.message(.init(type: "agent:status", payload: .object(payload))))
    }

    /// Frames are handled in order: once this message shows, the frames sent before it have been applied.
    private func flush(_ harness: LiveServiceHarness, sequence: Int64) async throws {
        await harness.transport.emit(.message(.init(type: "chat:event", payload: .object([
            "agentId": .string(dispatcherID),
            "event": LiveServiceHarness.chatEvent("d1", sequence: sequence, type: "user_message",
                                                  data: ["messageId": .string("flush\(sequence)"), "text": .string("flush")]),
        ]))))
        try await harness.waitUntil { harness.store.conversation(for: dispatcherTarget).items.contains { $0.id == "message:flush\(sequence)" } }
    }

    private func startTurn(_ harness: LiveServiceHarness) async throws {
        await harness.transport.emit(.message(.init(type: "chat:event", payload: .object([
            "agentId": .string(dispatcherID),
            "event": .object(["sessionId": .string("d1"), "seq": .integer(2), "type": .string("turn_started"),
                              "ts": .integer(1_760_000_000_000), "data": .object([:])]),
        ]))))
        try await harness.waitUntil { harness.store.agent(for: dispatcherTarget)?.status == .working }
        #expect(harness.store.agent(for: dispatcherTarget)?.turnStartedAt != nil)
    }

    /// The desktop drops a finished turn's "Idle" detail after 30 s and keeps reporting the agent as `running`.
    @Test func anIdleDispatcherIsIdleBeforeAndAfterACatalogRebuild() async throws {
        let harness = try await startWithDispatcher()
        defer { harness.stop() }
        try await sendSnapshot(harness, dispatcher: dispatcherSnapshot(detailed: .null))
        try await harness.waitUntil { harness.host?.dispatcher?.agent != nil }
        #expect(harness.store.agent(for: dispatcherTarget)?.status == .idle)
        try await harness.refreshCatalog()
        #expect(harness.store.agent(for: dispatcherTarget)?.status == .idle)
    }

    @Test func anAwakeSignalLeavesAnIdleChatIdle() async throws {
        let harness = try await startWithOpenDispatcherChat()
        defer { harness.stop() }
        #expect(harness.store.agent(for: dispatcherTarget)?.status == .idle)
        await sendStatus(harness)
        try await flush(harness, sequence: 2)
        #expect(harness.store.agent(for: dispatcherTarget)?.status == .idle)
    }

    @Test(arguments: [nil, AnnexJSON.null]) func anAwakeSignalLeavesAWorkingChatWorking(detailed: AnnexJSON?) async throws {
        let harness = try await startWithOpenDispatcherChat()
        defer { harness.stop() }
        try await startTurn(harness)
        await sendStatus(harness, detailed: detailed)
        try await flush(harness, sequence: 3)
        #expect(harness.store.agent(for: dispatcherTarget)?.status == .working)
        #expect(harness.store.agent(for: dispatcherTarget)?.turnStartedAt != nil)
    }

    @Test func anAwakeSignalClearsAToolError() async throws {
        let harness = try await startWithOpenDispatcherChat()
        defer { harness.stop() }
        await sendStatus(harness, detailed: .object(["state": .string("tool_error"), "message": .string("Bash failed")]))
        try await harness.waitUntil { harness.store.agent(for: dispatcherTarget)?.status == .failed }
        await sendStatus(harness)
        try await harness.waitUntil { harness.store.agent(for: dispatcherTarget)?.status == .idle }
        try await flush(harness, sequence: 2)
        #expect(harness.store.agent(for: dispatcherTarget)?.status == .idle)
        #expect(harness.store.agent(for: dispatcherTarget)?.detail == nil)
    }

    @Test func anIdleDetailEndsTheTurnAndItsClock() async throws {
        let harness = try await startWithOpenDispatcherChat()
        defer { harness.stop() }
        try await startTurn(harness)
        await sendStatus(harness, detailed: .object(["state": .string("idle"), "message": .string("Idle")]))
        try await harness.waitUntil { harness.store.agent(for: dispatcherTarget)?.status == .idle }
        try await flush(harness, sequence: 3)
        #expect(harness.store.agent(for: dispatcherTarget)?.status == .idle)
        #expect(harness.store.agent(for: dispatcherTarget)?.turnStartedAt == nil)
    }

    @Test(arguments: [true, false]) func aStoppedDispatcherRechecksWakePermissionWithoutReopening(canStart: Bool) async throws {
        let harness = try await startWithDispatcher()
        defer { harness.stop() }
        try await sendSnapshot(harness, dispatcher: dispatcherSnapshot())
        try await harness.waitUntil { harness.host?.dispatcher?.agent != nil }
        await harness.transport.setRead("chat", LiveServiceHarness.chatSnapshot(session: "d1"))
        await harness.store.load(dispatcherTarget)
        #expect(!harness.store.canWake(dispatcherTarget))
        let reads = await harness.transport.readRoutes.filter { $0.name == "chatHistory" }.count
        await harness.transport.setRead("chatHistory", .object(["sessionId": .null, "state": .string("sleeping"),
            "readOnly": .bool(true), "canStart": .bool(canStart), "events": .array([])]))
        await harness.transport.emit(.message(.init(type: "chat:event", payload: .object([
            "agentId": .string(dispatcherID),
            "event": LiveServiceHarness.chatEvent("d1", sequence: 2, type: "session_ended", data: ["reason": .string("stopped")]),
        ]))))
        await harness.transport.emit(.message(.init(type: "agent:status", payload: .object([
            "id": .string(dispatcherID), "kind": .string("durable"), "status": .string("sleeping"), "detailedStatus": .null]))))
        try await harness.waitUntil { await harness.transport.readRoutes.filter { $0.name == "chatHistory" }.count > reads }
        if canStart { try await harness.waitUntil { harness.store.canWake(dispatcherTarget) } }
        #expect(harness.store.canWake(dispatcherTarget) == canStart, "Wake requires the desktop's current permission")
        #expect(harness.store.conversation(for: dispatcherTarget).isLoaded, "The conversation stays open")
    }

    @Test func turnedOffItsRowAndChatGoAndLaterEventsAreDropped() async throws {
        let harness = try await startWithDispatcher()
        defer { harness.stop() }
        try await sendSnapshot(harness, dispatcher: dispatcherSnapshot())
        try await harness.waitUntil { harness.host?.dispatcher?.agent != nil }
        await harness.transport.setRead("chat", LiveServiceHarness.chatSnapshot(session: "d1"))
        await harness.store.load(dispatcherTarget)

        await harness.transport.setFeature("dispatcher", dispatcherFeature(enabled: false))
        await harness.transport.emit(.message(.init(type: "dispatcher:changed", payload: .object([
            "enabled": .bool(false), "flagOn": .bool(true), "agentId": .null]), seq: 10)))
        try await harness.waitUntil { harness.host?.dispatcher?.enabled == false }
        #expect(harness.host?.dispatcher?.agent == nil && harness.store.agent(for: dispatcherTarget) == nil)
        #expect(!harness.store.conversation(for: dispatcherTarget).isLoaded, "Its open chat is dropped")
        #expect(harness.store.isDispatcher(dispatcherTarget), "An open chat still knows it was the Dispatcher's, to say it's off")

        await harness.transport.emit(.message(.init(type: "chat:event", payload: .object([
            "agentId": .string(dispatcherID),
            "event": LiveServiceHarness.chatEvent("d1", sequence: 3, type: "agent_message", data: ["messageId": .string("late"), "text": .string("Late")]),
        ]))))
        try await harness.refreshCatalog()
        #expect(harness.store.conversation(for: dispatcherTarget).items.isEmpty)
    }

    @Test func turningItOnSendsTheCommandAndRefusalsExplainThemselves() async throws {
        let harness = try await startWithDispatcher(enabled: false)
        defer { harness.stop() }
        #expect(harness.host?.dispatcher?.enabled == false && harness.host?.dispatcher?.turnOnBlocker == nil)
        await harness.transport.setFeature("dispatcher", dispatcherFeature(enabled: true))
        await harness.transport.enqueue(.completed(.object(["enabled": .bool(true), "flagOn": .bool(true), "agentId": .string(dispatcherID)])))
        await harness.store.setDispatcher(enabled: true, hostID: LiveServiceHarness.hostID)
        #expect(await harness.transport.executed.map(\.kind) == [.setDispatcherEnabled(true)])
        try await harness.waitUntil { harness.host?.dispatcher?.isLoading == true }
        #expect(!harness.store.notices.contains { if case .dispatcher = $0 { true } else { false } })

        await harness.transport.enqueue(.rejected(code: "dispatcher_layout_off", message: "dispatcher_layout_off"))
        await harness.store.setDispatcher(enabled: false, hostID: LiveServiceHarness.hostID)
        #expect(harness.store.notices[.dispatcher(hostID: LiveServiceHarness.hostID)] == CompanionDispatcher.layoutOffNote)
    }

    @Test func turnedBackOnTheNextSnapshotBringsItsAgent() async throws {
        let harness = try await startWithDispatcher(enabled: false)
        defer { harness.stop() }
        await harness.transport.setFeature("dispatcher", dispatcherFeature(enabled: true))
        await harness.transport.emit(.message(.init(type: "dispatcher:changed", payload: .object([
            "enabled": .bool(true), "flagOn": .bool(true), "agentId": .string(dispatcherID)]))))
        try await harness.waitUntil { harness.host?.dispatcher?.isLoading == true }
        try await sendSnapshot(harness, dispatcher: dispatcherSnapshot())
        try await harness.waitUntil { harness.store.agent(for: dispatcherTarget) != nil }
    }
}
