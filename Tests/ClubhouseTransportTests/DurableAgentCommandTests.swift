import Testing
import Foundation
@testable import ClubhouseTransport

// agent.create / agent.update and their read routes (desktop Agent-Clubhouse/Clubhouse#2454).

private actor RouteIO: AnnexIO {
    var requests: [URLRequest] = []
    var responses: [AnnexHTTPResponse]
    init(_ responses: [String]) { self.responses = responses.map { AnnexHTTPResponse(status: 200, data: Data($0.utf8)) } }
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        requests.append(request)
        guard !responses.isEmpty else { throw AnnexTransportError.malformedResponse }
        return responses.removeFirst()
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket { throw AnnexTransportError.disconnected }
}

private func transport(_ io: RouteIO) async throws -> AnnexTransport {
    let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321), verifiedHostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
                                    verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
    let credentials = MemoryAnnexCredentialStore()
    await credentials.save(try AnnexCredential(bearerToken: "fake-token"), for: host.hostID)
    return AnnexTransport(host: host, credentials: credentials, io: io)
}

private func capabilities(commands: [String], extra: String = "") -> String {
    let list = commands.map { "\"\($0)\"" }.joined(separator: ",")
    return #"{"version":1,"epoch":"epoch1","controlAuth":"mtls-pinned-client","controlAvailable":true,"commands":[\#(list)],"idempotency":{"scope":"peer-and-epoch","maxEntries":2048,"ttlMs":3600000}\#(extra)}"#
}
private let durableFeatures = #","createOptions":{"version":1,"path":"/api/v1/mobile/projects/{projectId}/create-options"},"agentSettings":{"version":1,"path":"/api/v1/mobile/agents/{agentId}/settings"}"#

private func decoded(_ kind: AnnexCommand.Kind) throws -> AnnexJSON {
    try JSONDecoder().decode(AnnexJSON.self, from: AnnexCommand(commandID: "cmd", epoch: "e", kind: kind).encoded())
}
private func keys(_ value: AnnexJSON) -> Set<String> {
    if case .object(let fields) = value { Set(fields.keys) } else { [] }
}
private let envelope: Set<String> = ["version", "commandId", "epoch", "type"]

@Test func createEncodesOnlyTheFieldsGiven() throws {
    let minimal = try decoded(.create(.init(projectID: "p1", name: "brave-otter", color: "indigo")))
    #expect(minimal["type"]?.string == "agent.create")
    #expect(keys(minimal) == envelope.union(["projectId", "name", "color"]))

    let full = try decoded(.create(.init(projectID: "p1", name: "brave-otter", color: "teal", orchestrator: "claude-code", model: "opus",
                                         useWorktree: false, mcpIDs: ["ado", "github"], branchName: "b", branchFrom: "main", folderName: "f")))
    #expect(keys(full) == envelope.union(["projectId", "name", "color", "orchestrator", "model", "useWorktree", "mcpIds", "branchName", "branchFrom", "folderName"]))
    #expect(full["useWorktree"] == .bool(false))
    #expect(full["mcpIds"] == .array([.string("ado"), .string("github")]))
    #expect(full["projectId"]?.string == "p1" && full["color"]?.string == "teal")
}

@Test func updateEncodesChangesAndClearsWithNull() throws {
    let value = try decoded(.update(.init(agentID: "a1", emoji: .clear, model: "default", runtime: .terminal, idleSleep: .minutes(30))))
    #expect(value["type"]?.string == "agent.update")
    // Persona and Clubhouse Mode were retired on the desktop (Clubhouse #2901); the phone never sends them.
    #expect(keys(value) == envelope.union(["agentId", "emoji", "model", "runtime", "idleSleep"]))
    #expect(value["emoji"] == .null)
    #expect(value["runtime"]?.string == "terminal" && value["model"]?.string == "default")
    #expect(value["idleSleep"] == .integer(30))
    #expect(try decoded(.update(.init(agentID: "a1", idleSleep: .inherit)))["idleSleep"]?.string == "inherit")
    #expect(try decoded(.update(.init(agentID: "a1", idleSleep: .never)))["idleSleep"]?.string == "never")
    #expect(try decoded(.update(.init(agentID: "a1", emoji: .set("🦦"))))["emoji"]?.string == "🦦")
}

@Test func emptyUpdateIsRefusedBeforeSending() {
    #expect(AnnexAgentUpdate(agentID: "a1").isEmpty)
    #expect(throws: AnnexTransportError.malformedResponse) { try decoded(.update(.init(agentID: "a1"))) }
}

@Test(arguments: AnnexCommand.permissionLevels) func savedAccessEncodesExactLevels(_ level: String) throws {
    let create = try decoded(.create(.init(projectID: "p", name: "n", color: "indigo", access: level)))
    let update = try decoded(.update(.init(agentID: "a", access: level)))
    #expect(create["access"] == .string(level) && create["freeAgentMode"] == nil)
    #expect(update["access"] == .string(level) && update["freeAgentMode"] == nil)
    #expect(!AnnexAgentUpdate(agentID: "a", access: level).isEmpty)
}

@Test func invalidSavedAccessIsNotSent() {
    #expect(throws: AnnexTransportError.malformedResponse) { try decoded(.create(.init(projectID: "p", name: "n", color: "indigo", access: "bypass"))) }
    #expect(throws: AnnexTransportError.malformedResponse) { try decoded(.update(.init(agentID: "a", access: ""))) }
}

@Test func savedAccessCapabilityRequiresVersionOne() throws {
    for (extra, supported) in [("", false), (#","access":{"version":0}"#, false), (#","access":{"version":1}"#, true)] {
        let caps = try JSONDecoder().decode(AnnexCapabilities.self, from: Data(capabilities(commands: [], extra: extra).utf8))
        #expect(caps.supportsAccess == supported)
    }
}

/// Free Agent Mode is only sent when given: older desktops refuse the field (403 `free_agent_mode_not_allowed`).
@Test func freeAgentModeIsSentOnlyWhenGiven() throws {
    let commands: [AnnexCommand.Kind] = [
        .create(.init(projectID: "p", name: "n", color: "indigo", orchestrator: "o", model: "m", useWorktree: true, mcpIDs: [], branchName: "b", branchFrom: "f", folderName: "d")),
        .update(.init(agentID: "a", name: "n", color: "rose", emoji: .set("x"), orchestrator: "o", model: "m", runtime: .chat, idleSleep: .never)),
    ]
    for kind in commands {
        let data = try AnnexCommand(commandID: "c", epoch: "e", kind: kind).encoded()
        #expect(!String(decoding: data, as: UTF8.self).contains("freeAgentMode"))
    }
    #expect(try decoded(.create(.init(projectID: "p", name: "n", color: "indigo", freeAgentMode: true)))["freeAgentMode"] == .bool(true))
    #expect(try decoded(.create(.init(projectID: "p", name: "n", color: "indigo", freeAgentMode: false)))["freeAgentMode"] == .bool(false))
    let update = try decoded(.update(.init(agentID: "a", freeAgentMode: true)))
    #expect(keys(update) == envelope.union(["agentId", "freeAgentMode"]))
    #expect(update["freeAgentMode"] == .bool(true))
    #expect(!AnnexAgentUpdate(agentID: "a", freeAgentMode: false).isEmpty)
}

@Test func durableFeaturesNeedTheCommandAndVersionOne() throws {
    func caps(_ json: String) throws -> AnnexCapabilities { try JSONDecoder().decode(AnnexCapabilities.self, from: Data(json.utf8)) }
    let current = try caps(capabilities(commands: ["agent.spawn", "agent.create", "agent.update"], extra: durableFeatures))
    #expect(current.supportsAgentCreate && current.supportsAgentSettings)
    #expect(current.createOptions == .init(version: 1, path: "/api/v1/mobile/projects/{projectId}/create-options"))

    let older = try caps(capabilities(commands: ["agent.spawn"]))
    #expect(!older.supportsAgentCreate && !older.supportsAgentSettings)

    let routesOnly = try caps(capabilities(commands: ["agent.spawn"], extra: durableFeatures))
    #expect(!routesOnly.supportsAgentCreate && !routesOnly.supportsAgentSettings)

    let commandsOnly = try caps(capabilities(commands: ["agent.create", "agent.update"]))
    #expect(!commandsOnly.supportsAgentCreate && !commandsOnly.supportsAgentSettings)

    let versionZero = try caps(capabilities(commands: ["agent.create", "agent.update"],
                                            extra: #","createOptions":{"version":0},"agentSettings":{"version":0}"#))
    #expect(!versionZero.supportsAgentCreate && !versionZero.supportsAgentSettings)
}

@Test func createOptionsAndSettingsUseFixedRoutesWithEncodedIDs() async throws {
    let io = RouteIO(["{}", "{}"])
    let transport = try await transport(io)
    _ = try await transport.read(.createOptions(projectID: "proj/1"))
    _ = try await transport.read(.agentSettings(agentID: "durable 1"))
    let urls = await io.requests.compactMap(\.url?.absoluteString)
    #expect(urls == ["https://127.0.0.1:4321/api/v1/mobile/projects/proj%2F1/create-options",
                     "https://127.0.0.1:4321/api/v1/mobile/agents/durable%201/settings"])
    #expect(await io.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer fake-token" })
}

@Test func createIsRefusedLocallyWhenTheDesktopDoesNotOfferIt() async throws {
    let io = RouteIO([capabilities(commands: ["agent.spawn"])])
    let transport = try await transport(io)
    _ = try await transport.read(.capabilities)
    await #expect(throws: AnnexTransportError.unsupportedCapability("agent.create")) {
        try await transport.execute(AnnexCommand(epoch: "epoch1", kind: .create(.init(projectID: "p", name: "n", color: "indigo"))))
    }
    #expect(await io.requests.count == 1)
}

@Test func createPostsToTheCommandsRoute() async throws {
    let io = RouteIO([capabilities(commands: ["agent.create"], extra: durableFeatures),
                      #"{"version":1,"commandId":"c1","epoch":"epoch1","status":"completed","result":{"agentId":"durable_1","projectId":"p","name":"n","branch":"n/standby","worktreePath":"/w","state":"creating"}}"#])
    let transport = try await transport(io)
    _ = try await transport.read(.capabilities)
    let receipt = try await transport.execute(AnnexCommand(commandID: "c1", epoch: "epoch1", kind: .create(.init(projectID: "p", name: "n", color: "indigo"))))
    #expect(receipt.result?["state"]?.string == "creating")
    let request = try #require(await io.requests.last)
    #expect(request.httpMethod == "POST" && request.url?.path == "/api/v1/mobile/commands")
}

// Orchestration policy (`orchestration` v1, desktop #2232).

@Test func orchestrationPatchSendsOnlyTheFieldsGivenAndClearsWithNull() throws {
    let partial = try decoded(.update(.init(agentID: "a1", orchestration: .init(orchestrate: .set(true), maxHelpers: .set(3)))))
    #expect(keys(partial) == envelope.union(["agentId", "orchestration"]))
    #expect(partial["orchestration"] == .object(["orchestrate": .bool(true), "maxHelpers": .integer(3)]))

    let cleared = try decoded(.update(.init(agentID: "a1", orchestration: .init(access: .clear, control: .set("ask-everything"), maxHelpers: .clear))))
    #expect(cleared["orchestration"] == .object(["access": .null, "control": .string("ask-everything"), "maxHelpers": .null]))
    #expect(cleared["orchestration"]?["orchestrate"] == nil, "A field not given isn't sent, so it isn't cleared")

    let access = try decoded(.update(.init(agentID: "a1", orchestration: .init(access: .set("bypass"), control: .clear))))
    #expect(access["orchestration"] == .object(["access": .string("bypass"), "control": .null]))
}

@Test func emptyOrchestrationPatchIsNoChange() throws {
    #expect(AnnexOrchestrationPatch().isEmpty)
    #expect(AnnexAgentUpdate(agentID: "a1", orchestration: .init()).isEmpty, "An empty patch alone changes nothing")
    let withName = try decoded(.update(.init(agentID: "a1", name: "n", orchestration: .init())))
    #expect(withName["orchestration"] == nil, "An empty patch isn't sent: the desktop refuses an empty object")
}

/// `agent.create` refuses `null`, so cleared fields are left out, and an all-cleared patch sends nothing.
@Test func createSendsOnlySetOrchestrationFields() throws {
    let on = try decoded(.create(.init(projectID: "p", name: "n", color: "indigo", orchestration: .init(orchestrate: .set(true)))))
    #expect(on["orchestration"] == .object(["orchestrate": .bool(true)]))
    let mixed = try decoded(.create(.init(projectID: "p", name: "n", color: "indigo", orchestration: .init(orchestrate: .set(true), access: .clear))))
    #expect(mixed["orchestration"] == .object(["orchestrate": .bool(true)]))
    let none = try decoded(.create(.init(projectID: "p", name: "n", color: "indigo", orchestration: .init(access: .clear))))
    #expect(none["orchestration"] == nil)
    #expect(try decoded(.create(.init(projectID: "p", name: "n", color: "indigo")))["orchestration"] == nil)
}

@Test func orchestrationNeedsAgentUpdateAndVersionOne() throws {
    func caps(_ json: String) throws -> AnnexCapabilities { try JSONDecoder().decode(AnnexCapabilities.self, from: Data(json.utf8)) }
    let commands = ["agent.create", "agent.update"]
    #expect(try caps(capabilities(commands: commands, extra: durableFeatures + #","orchestration":{"version":1}"#)).supportsOrchestration)
    #expect(try !caps(capabilities(commands: commands, extra: durableFeatures)).supportsOrchestration, "A desktop without the block has no orchestration")
    #expect(try !caps(capabilities(commands: ["agent.spawn"], extra: #","orchestration":{"version":1}"#)).supportsOrchestration, "It needs agent.update")
    #expect(try !caps(capabilities(commands: commands, extra: #","orchestration":{"version":0}"#)).supportsOrchestration)
    let malformed = try caps(capabilities(commands: commands, extra: #","orchestration":"yes""#))
    #expect(!malformed.supportsOrchestration && malformed.orchestration == nil, "A malformed block reads as absent, not a failed document")
    let future = try caps(capabilities(commands: commands, extra: #","orchestration":{"version":2,"extra":true}"#))
    #expect(future.supportsOrchestration, "Unknown fields are ignored")
}

@Test func clearAllSendsNullOnUpdateAndNothingOnCreate() throws {
    let update = try decoded(.update(.init(agentID: "a1", orchestration: .clearAll)))
    #expect(update["orchestration"] == .null)
    #expect(!AnnexAgentUpdate(agentID: "a1", orchestration: .clearAll).isEmpty)
    #expect(try decoded(.create(.init(projectID: "p", name: "n", color: "indigo", orchestration: .clearAll)))["orchestration"] == nil)
}

@Test func managedCreateEncodesOnlyItsSelectionAndProviderOverrides() throws {
    for selection: AnnexAgentCreate.ManagedSelection in [.blank, .template("user-lead")] {
        let value = try decoded(.create(.init(projectID: "p", name: "n", color: "indigo", orchestrator: "claude-code", model: "default",
                                             freeAgentMode: false, useWorktree: false, mcpIDs: [], branchName: "", branchFrom: "", folderName: "",
                                             orchestration: .init(orchestrate: .set(false)), access: "ask", managedSelection: selection)))
        let selector = selection == .blank ? "blank" : "templateId"
        #expect(keys(value) == envelope.union(["projectId", "name", "color", "orchestrator", "model", "managed", selector]))
        #expect(value["managed"] == .bool(true))
        #expect(value["model"] == .string("default"), "Provider default is an explicit override")
    }
    let plain = try decoded(.create(.init(projectID: "p", name: "n", color: "indigo", useWorktree: false, managedSelection: .plain)))
    #expect(plain["managed"] == .bool(false) && plain["useWorktree"] == .bool(false))
}

@Test func managedCapabilityIsAdditiveAndRequiresDurableCreation() throws {
    for (extra, supported) in [("", false), (#","managedCreate":{"version":0}"#, false),
                               (#","managedCreate":{"version":1}"#, true), (#","managedCreate":"yes""#, false)] {
        let caps = try JSONDecoder().decode(AnnexCapabilities.self, from: Data(capabilities(commands: ["agent.create"], extra: durableFeatures + extra).utf8))
        #expect(caps.supportsManagedCreate == supported)
        #expect(caps.supportsAgentCreate, "Plain creation remains available")
    }
    let missingCreate = try JSONDecoder().decode(AnnexCapabilities.self, from: Data(capabilities(commands: [], extra: #","managedCreate":{"version":1}"#).utf8))
    #expect(!missingCreate.supportsManagedCreate)
}

@Test func managedCreateIsRefusedLocallyWithoutTheCapability() async throws {
    let io = RouteIO([capabilities(commands: ["agent.create"], extra: durableFeatures)])
    let transport = try await transport(io)
    _ = try await transport.read(.capabilities)
    await #expect(throws: AnnexTransportError.unsupportedCapability("managedCreate")) {
        try await transport.execute(AnnexCommand(epoch: "epoch1", kind: .create(.init(projectID: "p", name: "n", color: "indigo", managedSelection: .blank))))
    }
    #expect(await io.requests.count == 1)
}

@Test func allThirtySevenCreateFixtureReceiptsDecode() throws {
    let cases = try AnnexContract.cases("commands/agent.create.json")
    #expect(cases.count == 37)
    for item in cases {
        let body = try #require(item["response"]?["body"])
        let receipt = try body.decode(AnnexCommandReceipt.self)
        if receipt.status == .completed {
            #expect(receipt.result?["agentId"]?.string != nil)
            if item["request"]?["managed"] == .bool(true) {
                #expect(item["response"]?["status"] == .integer(200))
                #expect(receipt.result?["state"] == .string("sleeping"))
            }
        } else {
            #expect(receipt.error?.code != nil)
        }
    }
}

@Test func changingManagedSelectionWithTheSameCommandIDConflicts() async throws {
    let io = RouteIO([capabilities(commands: ["agent.create"], extra: durableFeatures + #","managedCreate":{"version":1}"#),
                      #"{"version":1,"commandId":"same","epoch":"epoch1","status":"completed","result":{"agentId":"a","state":"sleeping"}}"#])
    let transport = try await transport(io)
    _ = try await transport.read(.capabilities)
    let original = AnnexCommand(commandID: "same", epoch: "epoch1", kind: .create(.init(projectID: "p", name: "n", color: "indigo", managedSelection: .blank)))
    _ = try await transport.execute(original)
    for selection: AnnexAgentCreate.ManagedSelection in [.plain, .template("first"), .template("second")] {
        await #expect(throws: AnnexTransportError.duplicateCommandConflict) {
            try await transport.execute(AnnexCommand(commandID: "same", epoch: "epoch1", kind: .create(.init(projectID: "p", name: "n", color: "indigo", managedSelection: selection))))
        }
    }
    #expect(await io.requests.count == 2, "Changed selections never become a second create")
}

@Test func managedCreationCarriesContextOnlyOnTheManagedBranch() throws {
    for selection in [AnnexAgentCreate.ManagedSelection.blank, .template("lead")] {
        let chosen = try decoded(.create(.init(projectID: "p", name: "n", color: "indigo", managedSelection: selection, contextWindow: .set("300000"))))
        #expect(chosen["contextWindow"] == .string("300000"))
        let cleared = try decoded(.create(.init(projectID: "p", name: "n", color: "indigo", managedSelection: selection, contextWindow: .clear)))
        #expect(cleared["contextWindow"] == .null)
        let omitted = try decoded(.create(.init(projectID: "p", name: "n", color: "indigo", managedSelection: selection)))
        #expect(omitted["contextWindow"] == nil)
    }
    let plain = try decoded(.create(.init(projectID: "p", name: "n", color: "indigo", managedSelection: .plain, contextWindow: .set("300000"))))
    #expect(plain["contextWindow"] == nil)
}
