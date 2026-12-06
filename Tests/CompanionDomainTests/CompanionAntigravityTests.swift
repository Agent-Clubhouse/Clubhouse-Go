import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@Suite @MainActor struct CompanionAntigravityTests {
    @Test func providerChoicesNameAntigravityWithoutDroppingDynamicProvidersOrCopilot() {
        let options = CompanionAgentOptions(json: .object(["orchestrators": .array([
            .object(["id": .string("antigravity-cli"), "chat": .bool(true)]),
            .object(["id": .string("copilot-cli"), "displayName": .string("Copilot CLI")]),
            .object(["id": .string("sample-provider"), "displayName": .string("Sample custom provider")])
        ])]))
        #expect(options.orchestrators.map(\.id) == ["antigravity-cli", "copilot-cli", "sample-provider"])
        #expect(options.orchestrators[0].displayName == "Antigravity CLI")
        #expect(options.orchestrators[0].shortName == "Antigravity")
        #expect(options.orchestrators[0].chat)
        #expect(options.orchestrators[1].displayName == "Copilot CLI")
        #expect(options.orchestrators[2].displayName == "Sample custom provider")
    }

    @Test func agentDetailsNamesAntigravityWhenTheProviderCatalogIsAbsent() {
        var agent = CompanionPreviewService.hosts(now: .now)[0].projects[0].agents[0]
        agent.orchestrator = "antigravity-cli"
        let details = CompanionAgentDetails(agent: agent)
        #expect(details.runsOn == "Antigravity CLI")
    }
    @Test func nativeSessionHistorySupportOverridesOnlyTheProviderFallback() {
        var agent = CompanionPreviewService.hosts(now: .now)[0].projects[0].agents[0]
        agent.orchestrator = "antigravity-cli"
        #expect(agent.nativeSessionHistoryUnavailable)
        #expect(agent.nativeSessionHistoryMessage?.contains("Clubhouse chat records") == true)
        agent.sessionHistory = .supported
        #expect(!agent.nativeSessionHistoryUnavailable)
        agent.orchestrator = "sample-provider"
        agent.sessionHistory = .unsupported
        #expect(agent.nativeSessionHistoryUnavailable)
        agent.sessionHistory = nil
        #expect(!agent.nativeSessionHistoryUnavailable)
    }

    @Test func desktopCustomLabelsStillWinAndUnknownChoicesSurvive() {
        #expect(CompanionProviderIdentity.label("antigravity-cli", reported: "Other") == "Antigravity CLI")
        #expect(CompanionProviderIdentity.label("antigravity-cli", reported: "Sample agy install") == "Sample agy install")
        #expect(CompanionProviderIdentity.label("sample-provider", reported: "Sample custom CLI") == "Sample custom CLI")
        #expect(CompanionProviderIdentity.label("sample-provider", reported: "  \n\t ") == "sample-provider")
        #expect(CompanionProviderIdentity.label("sample-provider", reported: "") == "sample-provider")
    }
    @Test func ordinaryPreviewDoesNotInventRecordedChatsOrCLISnapshots() async {
        let preview = CompanionPreviewService()
        do {
            _ = try await preview.sessions(for: CompanionPreviewService.target)
            Issue.record("Ordinary preview must not invent Antigravity archive records")
        } catch CompanionServiceError.unavailable(let message) {
            #expect(message == "This computer does not support conversation archives yet.")
        } catch { Issue.record("Unexpected sessions error: \(error)") }
        do {
            _ = try preview.archive(for: CompanionPreviewService.target, sessionID: "sample-chat-record")
            Issue.record("Ordinary preview must not open the fictional archive")
        } catch CompanionServiceError.unavailable(let message) {
            #expect(message == "This computer does not support conversation archives yet.")
        } catch { Issue.record("Unexpected archive error: \(error)") }
        do {
            _ = try await preview.agentBuffer(for: CompanionPreviewService.target)
            Issue.record("Ordinary preview must not invent a CLI buffer")
        } catch CompanionServiceError.unavailable(let message) {
            #expect(message == "This desktop does not offer a CLI snapshot.")
        } catch { Issue.record("Unexpected buffer error: \(error)") }
    }

    @Test func autoRoutingKeepsResolvedAntigravityModelAndEffort() throws {
        let route = try #require(CompanionHelperRoutingDecision(json: .object([
            "mode": .string("auto"), "reason": .string("capacity"),
            "resolved": .object(["provider": .string("antigravity-cli"), "model": .string("sample-model"), "effort": .string("xhigh")])
        ])))
        #expect(route.selection.provider == "antigravity-cli")
        #expect(route.selection.model == "sample-model" && route.selection.effort == "xhigh")
        #expect(route.selection.summary == "Antigravity CLI · sample-model · xhigh effort")
    }
    @Test func sampleACPAndTerminalMetadataRemainDistinct() {
        let hosts = CompanionPreviewService.hosts(now: .now)
        let chat = CompanionAntigravityPreview.applying(to: hosts, enabled: true, terminal: false)
        let terminal = CompanionAntigravityPreview.applying(to: hosts, enabled: true, terminal: true)
        #expect(chat[0].agent(for: CompanionPreviewService.target)?.executionMode == "chat")
        #expect(terminal[0].agent(for: CompanionPreviewService.target)?.usesReadOnlyAgentBuffer == true)
        #expect(terminal[0].agent(for: CompanionPreviewService.target)?.nativeSessionHistoryUnavailable == true)
        #expect(CompanionAntigravityPreview.applying(to: terminal, enabled: true, terminal: true)[0].providers.filter { $0.id == "antigravity-cli" }.count == 1)
        #expect(hosts[0].agent(for: CompanionPreviewService.target)?.name == chat[0].agent(for: CompanionPreviewService.target)?.name)
    }

}

@Suite @MainActor struct CompanionAntigravityLiveTests {
    @Test(arguments: ["unsupported", "supported", "missing", "future-value"])
    func desktopHistoryFlagAndFallbackLeaveClubhouseChatReadable(_ signal: String) async throws {
        let h = try await LiveServiceHarness.start(configure: { transport in
            var entry: [String: AnnexJSON] = ["id": .string("agent"), "name": .string("Sample Antigravity"),
                "status": .string("idle"), "executionMode": .string("chat"), "orchestrator": .string("antigravity-cli")]
            if signal != "missing" { entry["sessionHistory"] = .string(signal) }
            await transport.setAgents(.array([.object(entry)]))
        })
        defer { h.stop() }
        let agent = try #require(h.store.agent(for: h.target))
        #expect(agent.nativeSessionHistoryUnavailable == (signal != "supported"))
        #expect(agent.sessionHistory?.rawValue == (["supported", "unsupported"].contains(signal) ? signal : nil))
        #expect(!agent.usesReadOnlyAgentBuffer, "ACP chat keeps its chat transport")
        await h.transport.setRead("chat", LiveServiceHarness.chatSnapshot())
        let history = try await h.service.history(for: h.target)
        #expect(!history.items.isEmpty, "Unsupported native history must not hide Clubhouse's recorded chat")
        await h.transport.setRead("chatSessions", .object(["sessions": .array([.object(["sessionId": .string("sample-record"), "title": .string("Saved Clubhouse record")])])]))
        let records = try await h.service.sessions(for: h.target)
        #expect(records.map(\.id) == ["sample-record"], "Native-history support must not gate recorded chat archives")
        _ = try await h.service.send(.init(target: h.target, text: "Sample follow up", clientCommandID: "agy-chat", isSteering: false))
        let commands = await h.transport.executed
        #expect(commands.last?.type == "chat.send")
        #expect(await h.transport.bufferReads.isEmpty)
    }

    @Test(arguments: ["snapshot", "rest"])
    func optionalHistorySupportDecodesDesktop4696Shapes(_ source: String) async throws {
        let directory = ContractFixtures.directory.deletingLastPathComponent().appendingPathComponent("ProviderHistoryContract")
        let snapshot = try JSONDecoder().decode(AnnexJSON.self, from: Data(contentsOf: directory.appendingPathComponent("snapshot.json")))
        let rest = try JSONDecoder().decode(AnnexJSON.self, from: Data(contentsOf: directory.appendingPathComponent("rest-catalog.json")))
        let projects = try #require(rest["projects"]?["response"]?["body"])
        let rows = try #require(rest["agents"]?["response"]?["body"])
        let h = try await LiveServiceHarness.start(configure: { transport in
            if source == "rest" {
                await transport.setProjects(projects)
                await transport.setAgents(rows)
            }
        })
        defer { h.stop() }
        let expected: [AnnexJSON]
        if source == "snapshot" {
            let payload = try #require(snapshot["frame"]?["payload"])
            await h.transport.emit(.message(.init(type: "snapshot", payload: payload)))
            expected = payload["agents"]?["proj_app"].arrayValue ?? []
            try await h.waitUntil { h.host?.projects.contains(where: { $0.id == "proj_app" }) == true }
        } else { expected = Optional(rows).arrayValue }
        #expect(!expected.isEmpty)
        for row in expected {
            let id = try #require(row["id"]?.string)
            let target = CompanionTarget(hostID: LiveServiceHarness.hostID, projectID: "proj_app", agentID: id)
            let agent = try #require(h.store.agent(for: target))
            #expect(agent.sessionHistory?.rawValue == row["sessionHistory"]?.string)
            #expect(agent.orchestrator == row["orchestrator"]?.string)
        }
    }

    @Test func chatRuntimeCannotReadThePTYBuffer() async throws {
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setAgents(.array([.object(["id": .string("agent"), "name": .string("Sample ACP"),
                "status": .string("running"), "executionMode": .string("chat"), "orchestrator": .string("antigravity-cli")])]))
        })
        defer { h.stop() }
        do {
            _ = try await h.service.agentBuffer(for: h.target)
            Issue.record("ACP chat must not call the terminal-buffer route")
        } catch CompanionServiceError.unavailable(let message) {
            #expect(message == "Reconnect to the agent's terminal on your computer.")
        }
        #expect(await h.transport.bufferReads.isEmpty)
    }

    @Test func terminalBufferFailuresHaveReadableRecoveryMessages() async throws {
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setAgents(.array([.object(["id": .string("agent"), "name": .string("Sample Antigravity"),
                "status": .string("running"), "executionMode": .string("pty"), "orchestrator": .string("antigravity-cli")])]))
        })
        defer { h.stop() }
        await h.transport.failNextRead("agentBuffer", .disconnected)
        do {
            _ = try await h.store.agentBuffer(for: h.target)
            Issue.record("A failed buffer read must throw a readable error")
        } catch CompanionServiceError.unavailable(let message) {
            #expect(message == "The computer is offline. Reconnect to continue.")
        } catch {
            Issue.record("Expected CompanionServiceError.unavailable, got \(error)")
        }
        #expect(await h.transport.bufferReads == [h.target.agentID])
    }

    @Test func terminalReadsTheExistingBufferAndACPDoesNot() async throws {
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setAgents(.array([.object(["id": .string("agent"), "name": .string("Sample Antigravity"),
                "status": .string("running"), "executionMode": .string("pty"), "orchestrator": .string("antigravity-cli")])]))
        })
        defer { h.stop() }
        #expect(h.store.agent(for: h.target)?.usesReadOnlyAgentBuffer == true)
        let buffer = try await h.store.agentBuffer(for: h.target)
        #expect(buffer.sequence == 7)
        #expect(CompanionAgentBufferPresentation(buffer).text.contains("Sample Antigravity terminal"))
        #expect(await h.transport.bufferReads == [h.target.agentID])
    }
}
