import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@Suite struct CompanionSettingsContractTests {
    @Test func helperIdentityComesFromTheSettingsRouteAndIsNotRetainedAfterHandoff() throws {
        let helper = try CompanionAgentSettings(json: ContractFixtures.body("agent-settings-helper.json"))
        #expect(helper.parentAgentID == "durable_chat")
        #expect(helper.orchestration?.connectToDispatcher == false)
        #expect(helper.name.editable == .always && helper.model.editable == .sleeping)
        guard case .object(var handedOffBody) = try ContractFixtures.body("agent-settings-running.json") else { return }
        handedOffBody.removeValue(forKey: "options") // agent.update results omit options, so merging is required.
        let topLevel = try CompanionAgentSettings(json: .object(handedOffBody))
        #expect(topLevel.parentAgentID == nil)
        let merged = topLevel.keepingOptions(of: helper)
        #expect(merged.options == helper.options)
        #expect(merged.parentAgentID == nil, "Handoff removes helper identity; it isn't an option to retain")
        guard case .object(var body) = try ContractFixtures.body("agent-settings-helper.json") else { return }
        for value in [AnnexJSON.null, .bool(true), .integer(42), .array([])] {
            body["parentAgentId"] = value
            #expect(try CompanionAgentSettings(json: .object(body)).parentAgentID == nil)
        }
    }




    @Test func retiredOrchestrationMetadataIsIgnoredWithoutLosingEffectiveValues() throws {
        for oldValue in [AnnexJSON.bool(true), .bool(false), .null, .string("true"), .integer(1)] {
            let policy = try #require(CompanionOrchestration(json: .object([
                "orchestrate": .bool(true), "access": .string("same"),
                "mcpEnabled": oldValue, "mcpReportOnly": oldValue,
                "sources": .object(["orchestrate": .string("agent"), "access": .string("persona")])
            ])))
            #expect(policy.orchestrate && policy.access == "same")
            #expect(policy.sources["orchestrate"] == .agent && policy.sources["access"] == nil)
        }
    }

    @Test func cliSessionWarningDefaultsFalseAndUsesTheDesktopSentence() throws {
        let original = try ContractFixtures.body("agent-settings.json")
        for (raw, expected) in [(AnnexJSON.bool(true), true), (.bool(false), false), (.null, false), (.string("true"), false)] {
            guard case .object(var body) = original, case .object(var settings)? = body["settings"],
                  case .object(var cli)? = settings["orchestrator"] else { Issue.record("Missing fixture settings"); return }
            cli["changeStartsNewSession"] = raw
            settings["orchestrator"] = .object(cli); body["settings"] = .object(settings)
            let decoded = try CompanionAgentSettings(json: .object(body))
            #expect(decoded.changeStartsNewSession == expected)
            #expect(decoded.orchestratorChangeWarning(to: "codex-cli", agentName: "Juniper") == (expected
                    ? "Juniper starts a new session on Codex the next time it wakes. Its current conversation can't move to another CLI." : nil))
            #expect(decoded.orchestratorChangeWarning(to: decoded.resolvedOrchestrator, agentName: "Juniper") == nil)
            cli.removeValue(forKey: "changeStartsNewSession")
            settings["orchestrator"] = .object(cli); body["settings"] = .object(settings)
            #expect(try CompanionAgentSettings(json: .object(body)).changeStartsNewSession == false)
        }
    }


    @Test func patchesNeverCarryUntouchedOrchestrationFields() throws {
        let changes: [(CompanionOrchestrationChange, String, AnnexJSON)] = [
            (.init(orchestrate: .set(false)), "orchestrate", .bool(false)),
            (.init(access: .set("auto")), "access", .string("auto")),
            (.init(control: .clear), "control", .null),
            (.init(maxHelpers: .set(2)), "maxHelpers", .integer(2)),
            (.init(crossProjectHelpers: .set(true)), "crossProjectHelpers", .bool(true)),
            (.init(connectToDispatcher: .set(false)), "connectToDispatcher", .bool(false)),
        ]
        for (change, key, value) in changes {
            // Unset connection follows orchestrate, even with the Dispatcher off. Never echo the resolved policy.
            let policy = CompanionOrchestration(orchestrate: true, connectToDispatcher: true, sources: ["connectToDispatcher": .default])
            #expect(change.applied(to: policy).connectToDispatcher == (key == "connectToDispatcher" ? false : true))
            let command = AnnexCommand(commandID: "c", epoch: "e", kind: .update(.init(agentID: "a", change: .init(orchestration: change))))
            let sent = try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())
            #expect(sent["orchestration"] == .object([key: value]))
        }
        let command = AnnexCommand(commandID: "c", epoch: "e", kind: .update(.init(agentID: "a", change: .init(orchestrator: "codex-cli"))))
        let sent = try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())
        #expect(sent == .object(["version": .integer(1), "commandId": .string("c"), "epoch": .string("e"),
                                "type": .string("agent.update"), "agentId": .string("a"), "orchestrator": .string("codex-cli")]))
    }

}

@MainActor @Suite struct CompanionSettingsContractLiveTests {
    private func start() async throws -> LiveServiceHarness {
        try await LiveServiceHarness.start { transport in
            await transport.addCommands(["agent.create", "agent.update"])
            await transport.setFeature("agentSettings", .object(["version": .integer(1)]))
            await transport.setFeature("createOptions", .object(["version": .integer(1)]))
            await transport.setFeature("orchestration", .object(["version": .integer(1)]))
        }
    }

    @Test func desktopResultWinsWhenAHelperCannotConnect() async throws {
        let harness = try await start()
        defer { harness.stop() }
        guard case .object(var result) = try ContractFixtures.body("agent-settings-helper.json") else { return }
        // The returned effective value wins over the requested value.
        await harness.transport.enqueue(.completed(.object(result)))
        let saved = try await harness.store.updateSettings(.init(orchestration: .init(connectToDispatcher: .set(true))), target: harness.target)
        var previous = saved
        previous.orchestration?.connectToDispatcher = true
        #expect(saved.keepingOptions(of: previous).orchestration?.connectToDispatcher == false,
                "The sheet uses the returned policy; it must not apply true over it")
        guard case .update(let sent)? = await harness.transport.executed.first?.kind else { Issue.record("Missing update"); return }
        #expect(sent.orchestration == .init(connectToDispatcher: .set(true)))
    }

    @Test func snapshotAfterSessionResetRemovesResumeWithoutNewStateCode() async throws {
        let harness = try await start()
        defer { harness.stop() }
        func snapshot(_ hasSession: Bool) -> AnnexTransportEvent {
            harness.snapshotEvent(["agents": .object(["project": .array([.object([
                "id": .string("agent"), "name": .string("Agent"), "kind": .string("durable"), "status": .string("sleeping"), "hasSession": .bool(hasSession)
            ])])])])
        }
        await harness.transport.emit(snapshot(true))
        try await harness.waitUntil { harness.store.agent(for: harness.target)?.hasSession == true }
        #expect(harness.store.wakeChoices(for: harness.target).count == 2)
        // An independently initiated desktop reset still updates wake choices.
        // Generic provider updates are no longer a mobile path to session reset.
        await harness.transport.emit(snapshot(false))
        try await harness.waitUntil { harness.store.agent(for: harness.target)?.hasSession == false }
        #expect(harness.store.wakeChoices(for: harness.target) == [.newSession])
    }



}
