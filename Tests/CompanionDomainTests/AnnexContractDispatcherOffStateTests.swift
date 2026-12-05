import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// The two off states the current desktop declares, through each metadata surface.
@MainActor @Suite(.serialized) struct AnnexContractDispatcherOffStateTests {
    enum Source: String, CaseIterable { case snapshot, change, capabilities }
    private let target = CompanionTarget(hostID: LiveServiceHarness.hostID, projectID: "__dispatcher__", agentID: "durable_dispatcher")
    private func fixture(_ state: String, source: Source) throws -> AnnexJSON {
        let key = source == .change ? "dispatcher:changed" : source.rawValue
        return try #require(ContractFixtures.json("dispatcher-off-states.json")["states"]?[state]?[key])
    }
    private func applyFixture(_ state: String, via source: Source, to harness: LiveServiceHarness) async throws {
        try await apply(fixture(state, source: source), via: source, to: harness, capabilities: fixture(state, source: .capabilities))
    }
    private func start(pending: Bool = false) async throws -> LiveServiceHarness {
        guard case .object(var fields) = try fixture("switchedOff", source: .capabilities) else { throw AnnexTransportError.malformedResponse }
        fields["enabled"] = .bool(true)
        for key in ["offReason", "running", "status", "detail", "commandsWhileOff"] { fields.removeValue(forKey: key) }
        let on = AnnexJSON.object(fields)
        let harness = try await LiveServiceHarness.start(configure: { transport in
            await transport.setFeature("dispatcher", on)
            await transport.addCommands(["dispatcher.setEnabled", "agent.stop", "agent.update"])
        })
        await harness.transport.emit(harness.snapshotEvent(["dispatcher": on]))
        try await harness.waitUntil { harness.store.agent(for: target) != nil }
        var events: [AnnexJSON] = []
        if pending {
            events = [LiveServiceHarness.chatEvent("d1", sequence: 2, type: "permission_request", data: [
                "requestId": .string("perm-1"), "toolName": .string("Bash"), "title": .string("Run ls"),
                "options": .array([.object(["optionId": .string("allow"), "label": .string("Allow"), "kind": .string("allow_once")])]),
            ])]
        }
        await harness.transport.setRead("chat", LiveServiceHarness.chatSnapshot(session: "d1", events: events, fields: [
            "state": .string(pending ? "waiting_permission" : "idle"),
            "capabilities": .object(["interrupt": .bool(true), "steer": .bool(true), "questions": .bool(true), "queue": .string("client")]),
        ]))
        await harness.store.load(target)
        harness.store.selection = target
        return harness
    }
    private func apply(_ value: AnnexJSON, via source: Source, to harness: LiveServiceHarness, capabilities: AnnexJSON? = nil) async throws {
        var feature = capabilities ?? value
        if capabilities == nil, case .object(var fields) = value {
            fields["version"] = .integer(1)
            fields["newLayout"] = value["newLayout"] ?? .bool(harness.host?.dispatcher?.newLayout ?? true)
            feature = .object(fields)
        }
        await harness.transport.setFeature("dispatcher", feature)
        switch source {
        case .snapshot: await harness.transport.emit(harness.snapshotEvent(["dispatcher": value]))
        case .change: await harness.transport.emit(.message(.init(type: "dispatcher:changed", payload: value)))
        case .capabilities: try await harness.refreshCatalog()
        }
        try await harness.waitUntil { harness.host?.dispatcher?.enabled == value["enabled"].boolValue }
    }
    @Test func recordedStatesAgreeAcrossAllSurfacesAndRoutesDecode() throws {
        for state in ["switchedOff", "classicLayout"] {
            let snapshot = try fixture(state, source: .snapshot)
            for source in Source.allCases {
                let value = try fixture(state, source: source)
                for field in ["enabled", "offReason", "running", "status", "detail", "commandsWhileOff", "agent"] {
                    #expect(value[field] == snapshot[field], "\(state), \(source.rawValue), \(field)")
                }
                #expect(value["status"] == value["agent"]?["status"])
                #expect(["running", "sleeping"].contains(value["status"]?.string ?? ""))
            }
            #expect(try fixture(state, source: .change)["agentId"] == .null)
        }
    }
    @Test func recordedOffRoutesRefuseWritesAndHistoryReads() throws {
        let cases = try ContractFixtures.cases("dispatcher-off-routes.json")
        #expect(Set(cases.compactMap { $0["state"]?.string }) == ["switchedOff", "classicLayout"])
        for item in cases {
            let request = try #require(item["request"])
            let response = try #require(item["response"])
            switch response["status"]?.integer {
            case 200:
                #expect(request["type"]?.string == "dispatcher.setEnabled" && request["enabled"] == .bool(false))
                #expect(response["status_"]?.string == "completed")
            case 404:
                #expect(request["method"]?.string == "GET")
                #expect(["/api/v1/mobile/agents/durable_dispatcher/chat", "/api/v1/mobile/agents/durable_dispatcher/chat/sessions"].contains(request["path"]?.string ?? ""))
            case 409:
                let code = try #require(response["error"]?["code"]?.string)
                let message = try #require(response["error"]?["message"]?.string)
                #expect(["dispatcher_off", "dispatcher_layout_off"].contains(code))
                let shown = CompanionLiveService.rejectionMessage(.init(code: code, message: message))
                #expect(shown == (code == "dispatcher_layout_off" ? message : "The Dispatcher is turned off on the desktop. Turn it on first."))
                if code == "dispatcher_layout_off" {
                    #expect(item["state"]?.string == "classicLayout")
                    #expect(request["type"]?.string == "dispatcher.setEnabled" && request["enabled"] == .bool(true))
                } else { #expect(request["agentId"]?.string == "durable_dispatcher") }
            default: Issue.record("Unexpected current off-route response")
            }
        }
    }

    @Test func switchedOffOffersEnableWhileClassicLayoutBlocksIt() async throws {
        let harness = try await start(); defer { harness.stop() }
        try await applyFixture("switchedOff", via: .snapshot, to: harness)
        #expect(harness.host?.dispatcher?.turnOnBlocker == nil)
        let accepted = try #require(ContractFixtures.cases("commands/dispatcher.setEnabled.json").first { $0["name"]?.string == "accepted" })
        let acceptedBody = try #require(accepted["response"]?["body"])
        await harness.transport.enqueue(.receipt(try acceptedBody.decode(AnnexCommandReceipt.self)))
        await harness.store.setDispatcher(enabled: true, hostID: target.hostID)
        try await harness.waitUntil { harness.host?.dispatcher?.enabled == true }
        #expect(harness.host?.dispatcher?.isLoading == true, "The current receipt still waits for the agent snapshot")
        #expect(await harness.transport.executed.map(\.type) == ["dispatcher.setEnabled"])
        try await applyFixture("classicLayout", via: .capabilities, to: harness)
        #expect(harness.host?.dispatcher?.turnOnBlocker == CompanionDispatcher.layoutOffNote)
        await harness.store.setDispatcher(enabled: true, hostID: target.hostID)
        #expect(await harness.transport.executed.count == 1, "Classic layout does not offer enable")
    }
    @Test func aRetainedRecordWithoutFlagsCannotTurnItselfOn() async throws {
        let harness = try await start()
        defer { harness.stop() }
        try await applyFixture("switchedOff", via: .snapshot, to: harness)
        await harness.transport.emit(harness.snapshotEvent(["dispatcher": .object([
            "agent": .object(["id": .string(target.agentID), "name": .string("Dispatcher"), "status": .string("sleeping")]),
        ])]))
        try await harness.refreshCatalog()
        #expect(harness.store.agent(for: target) == nil && harness.host?.dispatcher?.enabled == false)
    }

    @Test(arguments: Source.allCases, ["future_reason", "mcp_off"])
    func disabledRecordsIgnoreUnknownAndRetiredOffReasons(source: Source, reason: String) async throws {
        let harness = try await start()
        defer { harness.stop() }
        guard case .object(var disabled) = try fixture("switchedOff", source: .snapshot) else { throw AnnexTransportError.malformedResponse }
        disabled["enabled"] = .bool(false)
        disabled["offReason"] = .string(reason)
        disabled["running"] = .bool(true)
        disabled["commandsWhileOff"] = .array([.string("chat.send"), .string("agent.start")])
        try await apply(.object(disabled), via: source, to: harness)
        try await harness.refreshCatalog()
        #expect(harness.host?.dispatcher?.enabled == false && harness.host?.dispatcher?.liveAgent == nil)
        #expect(harness.store.agent(for: target) == nil && !harness.store.conversation(for: target).isLoaded)
        var navigation = CompanionNavigation(lastTab: .dispatcher)
        navigation.update(hosts: harness.store.hosts)
        #expect(!navigation.tabs.contains(.dispatcher))
        #expect(await harness.transport.executed.isEmpty)
    }

    @Test func retiredExtraKeysDoNotChangeTheCurrentDispatcherState() async throws {
        let harness = try await start(); defer { harness.stop() }
        guard case .object(var current) = try fixture("switchedOff", source: .snapshot) else { throw AnnexTransportError.malformedResponse }
        current["enabled"] = .bool(true)
        current["flagOn"] = .bool(false)
        current["mcpEnabled"] = .bool(false)
        current["mcpReportOnly"] = .bool(true)
        current["offReason"] = .string("mcp_off")
        await harness.transport.emit(harness.snapshotEvent(["dispatcher": .object(current)]))
        try await harness.waitUntil { harness.host?.dispatcher?.enabled == true && harness.store.agent(for: target) != nil }
        #expect(harness.host?.dispatcher?.turnOnBlocker == nil)
        #expect(await harness.transport.executed.isEmpty)
    }

    @Test func enableRefusalCodesKeepTheirDistinctDesktopMessages() throws {
        #expect(CompanionAgentCommandError.message(code: "dispatcher_layout_off", message: nil) == CompanionDispatcher.layoutOffNote)
        #expect(CompanionAgentCommandError.message(code: "dispatcher_layout_off", message: "Desktop-specific layout reason.") == "Desktop-specific layout reason.")
        for item in try ContractFixtures.cases("commands/dispatcher.setEnabled.json") {
            let body = try #require(item["response"]?["body"])
            let decoded = try body.decode(AnnexCommandReceipt.self)
            if decoded.status == .rejected {
                #expect(CompanionLiveService.receiptError(decoded)?.localizedDescription == body["error"]?["message"]?.string)
            }
        }
    }
    @Test(arguments: Source.allCases) func knownNonMCPReasonsStillRemoveTheAgent(source: Source) async throws {
        for state in ["switchedOff", "classicLayout"] {
            let harness = try await start()
            defer { harness.stop() }
            try await applyFixture(state, via: source, to: harness)
            try await harness.waitUntil { harness.store.agent(for: target) == nil }
            #expect(!harness.store.conversation(for: target).isLoaded)
            var navigation = CompanionNavigation(lastTab: .dispatcher)
            navigation.update(hosts: harness.store.hosts)
            #expect(!navigation.tabs.contains(.dispatcher))
        }
    }

    @Test(arguments: ["switched_off", "classic_layout"]) func otherOffReasonsDoNotKeepHistoryRoutes(reason: String) async throws {
        let harness = try await start()
        defer { harness.stop() }
        try await applyFixture(reason == "classic_layout" ? "classicLayout" : "switchedOff", via: .snapshot, to: harness)
        await harness.transport.failRead("chat", .rejected(status: 404, code: "agent_not_found"))
        await harness.transport.failRead("chatSessions", .rejected(status: 404, code: "agent_not_found"))
        #expect(await serviceErrorText { _ = try await harness.service.history(for: target) } != nil)
        #expect(await serviceErrorText { _ = try await harness.service.sessions(for: target) } != nil)
        #expect(harness.store.agent(for: target) == nil && !harness.store.conversation(for: target).isLoaded)
    }
}
