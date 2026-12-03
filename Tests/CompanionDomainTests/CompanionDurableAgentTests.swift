import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

// Durable agents from the phone: create (#131) and settings (#132).

private func json(_ text: String) throws -> AnnexJSON { try JSONDecoder().decode(AnnexJSON.self, from: Data(text.utf8)) }

// These keep an older desktop's personas and editable persona: decoding tolerates them, and the phone ignores them
// because the desktop retired both (Clubhouse #2901).
private let optionsJSON = #"""
{"version":1,"epoch":"e","projectId":"p1",
 "orchestrators":[
  {"id":"claude-code","displayName":"Claude Code","shortName":"CC","available":true,"permissions":true,"chat":true,"models":[{"id":"default","label":"Default"},{"id":"opus","label":"Opus"}]},
  {"id":"codex","displayName":"Codex","shortName":"CX","badge":"Beta","available":false,"unavailableReason":"codex not found on PATH","permissions":false,"chat":false,"models":[]}],
 "personas":[{"id":"qa","name":"QA","source":"builtin"}],
 "colors":[{"id":"indigo","label":"Indigo","hex":"#6366f1"},{"id":"teal","label":"Teal","hex":"#14b8a6"}],
 "mcp":{"catalog":[{"id":"ado","name":"Azure DevOps","description":"Work items"},{"id":"gh","name":"GitHub"}],"defaults":["ado"]},
 "isGitRepo":true,"suggestedName":"brave-otter",
 "defaults":{"orchestrator":"claude-code","color":"indigo","model":"default","useWorktree":true},
 "freeAgentMode":{"allowed":false}}
"""#

private func settingsJSON(sleeping: Bool, state: String? = nil, idle: String = "\"inherit\"", runtimeEditable: String = "sleeping", options: Bool = true) -> String {
    let optionsField = options ? ##","options":{"orchestrators":[{"id":"claude-code","displayName":"Claude Code","shortName":"CC","available":true,"permissions":true,"chat":true,"models":[{"id":"default","label":"Default"},{"id":"opus","label":"Opus"}]}],"personas":[{"id":"qa","name":"QA","source":"builtin"}],"colors":[{"id":"indigo","label":"Indigo","hex":"#6366f1"}],"idleSleep":{"minutes":[15,30,60,240],"appMinutes":30}}"## : ""
    return #"""
    {"agentId":"durable_1","projectId":"p1","state":"\#(state ?? (sleeping ? "sleeping" : "running"))","sleeping":\#(sleeping),
     "settings":{
      "name":{"value":"brave-otter","editable":"sleeping"},
      "color":{"value":"indigo","editable":"sleeping"},
      "emoji":{"value":null,"editable":"sleeping"},
      "hasImageIcon":false,
      "orchestrator":{"value":null,"resolved":"claude-code","editable":"sleeping"},
      "model":{"value":"opus","editable":"sleeping"},
      "runtime":{"value":"default","resolved":"chat","editable":"\#(runtimeEditable)"},
      "persona":{"value":"qa","editable":"sleeping"},
      "clubhouseMode":{"value":null,"projectEnabled":false,"editable":"never"},
      "freeAgentMode":{"value":true,"editable":"never"},
      "idleSleep":{"value":\#(idle),"minutes":30,"source":"app","applies":true,"editable":"always"}}\#(optionsField)}
    """#
}

@Suite struct CompanionDurableAgentDecodingTests {
    @Test func savedAccessUsesDesktopChoicesAndDefault() throws {
        let options = try CompanionCreateOptions(json: ContractFixtures.body("create-options.json"))
        #expect(options.defaultAccess == .ask)
        #expect(options.accessChoices(for: "claude-code").map(\.id) == CompanionPermissionLevel.allCases)
        #expect(options.accessChoices(for: "codex-cli").map(\.id) == [.ask])
        #expect(options.accessChoices(for: "unknown").isEmpty)
        #expect(options.options.accessLevels.first?.description == "Reads and plans. Makes no changes.")
        let settings = try CompanionAgentSettings(json: ContractFixtures.body("agent-settings-running.json"))
        let access = try #require(settings.access)
        #expect(access.value == .ask && access.startsAt == .ask && access.defaultLevel == .ask)
        #expect(access.choices == options.accessChoices(for: "claude-code"))
        #expect(!access.canEdit(sleeping: false) && access.canEdit(sleeping: true))
        #expect(access.applicationSummary(live: .auto) == "Auto now, starts at Ask first")
        #expect(access.applicationSummary(live: .ask) == "Ask first now")
        #expect(access.applicationSummary(live: nil) == "Ask first")
        #expect(CompanionSavedAccess.applicationNote.contains("next start"))
    }

    @Test func savedAccessKeepsAnUnavailableLevelAndReportsActualStart() {
        var access = CompanionSavedAccess(value: .auto, editable: .sleeping,
                                          choices: [.init(id: .ask, label: "Ask first", description: "Asks")],
                                          startsAt: .ask, defaultLevel: .ask)
        #expect(access.selectedLabel == "Auto (not available for this CLI)")
        #expect(access.applicationSummary(live: nil) == "Auto saved, starts at Ask first")
        #expect(access.applicationSummary(live: .fullAccess) == "Full access now, starts at Ask first (Auto saved)")
        access.editable = .always
        #expect(access.canEdit(sleeping: false))
        access.editable = .never
        #expect(!access.canEdit(sleeping: true))
    }

    @Test func savedAndLiveAccessStaySeparate() {
        var agent = CompanionAgent(id: .init(hostID: "h", projectID: "p", agentID: "a"), name: "a", subtitle: "", status: .idle)
        agent.access = .plan
        agent.freeAgentMode = true
        #expect(agent.displayedChatAccess == .plan)
        #expect(CompanionAgentDetails(agent: agent).access == "Plan")
        agent.chatControls = .init(level: .autoEdit)
        #expect(agent.access == .plan && agent.displayedChatAccess == .autoEdit)
        #expect(CompanionAgentDetails(agent: agent).access == "Auto-accept edits now, starts at Plan")
        agent.chatControls = .init()
        #expect(agent.displayedChatAccess == .plan, "An unreported live level must not invent Ask first")
    }

    @Test func savedAccessUpdateUsesTheExactLevel() {
        let update = AnnexAgentUpdate(agentID: "a", change: .init(access: .fullAccess))
        #expect(update.access == "full_access" && update.freeAgentMode == nil && !update.isEmpty)
        #expect(CompanionAgentCommandError.message(code: "access_unavailable", message: "This CLI cannot start in Auto.") == "This CLI cannot start in Auto.")
    }

    @Test func endedSessionsUseSavedAccessDespiteRetainedLiveFacts() {
        var agent = CompanionAgent(id: .init(hostID: "h", projectID: "p", agentID: "a"), name: "a", subtitle: "", status: .idle)
        agent.access = .plan
        agent.session = .init(level: "full_access")
        #expect(agent.liveAccess == .fullAccess)
        for status in [CompanionAgentStatus.sleeping, .stopped, .completed, .failed] {
            agent.status = status
            #expect(agent.liveAccess == nil && agent.displayedChatAccess == .plan)
            #expect(CompanionAgentDetails(agent: agent).access == "Plan")
        }
        agent.status = .idle
        agent.isSleepingOnDesktop = true
        agent.chatControls = .init(level: .auto)
        #expect(agent.liveAccess == nil && agent.displayedChatAccess == .plan)
        agent.isSleepingOnDesktop = false
        #expect(agent.liveAccess == .auto)
    }

    @Test func createOptionsDecodeTheNewAgentForm() throws {
        let options = try CompanionCreateOptions(json: json(optionsJSON))
        #expect(options.options.orchestrators.map(\.id) == ["claude-code", "codex"])
        let codex = try #require(options.options.orchestrator("codex"))
        #expect(!codex.available && codex.badge == "Beta" && !codex.chat)
        #expect(codex.warning == "codex not found on PATH")
        #expect(options.options.orchestrator("claude-code")?.warning == nil)
        // A CLI with no model list still offers the provider default.
        #expect(options.options.models(for: "codex").map(\.id) == ["default"])
        #expect(options.options.models(for: "claude-code", keeping: "my-model").map(\.id) == ["default", "opus", "my-model"])
        // A long live list stays whole and in order, with a current model it doesn't name kept at the end, once.
        let many = (1...60).map { CompanionModelOption(id: "m\($0)", label: "Model \($0)") }
        let long = CompanionAgentOptions(orchestrators: [.init(id: "x", displayName: "X", shortName: "X", available: true, permissions: true, chat: true, models: many)])
        #expect(long.models(for: "x", keeping: "m7").map(\.id) == many.map(\.id))
        #expect(long.models(for: "x", keeping: "retired").count == 61 && long.models(for: "x", keeping: "retired").last?.label == "retired")
        #expect(long.models(for: "x").count > CompanionAgentOptions.menuModelLimit)
        #expect(options.options.colors.first?.rgb == CompanionRGB(red: 0x63 / 255.0, green: 0x66 / 255.0, blue: 0xf1 / 255.0))
        #expect(options.mcpCatalog.map(\.id) == ["ado", "gh"] && options.mcpDefaults == ["ado"])
        #expect(options.isGitRepo && options.suggestedName == "brave-otter")
        #expect(options.defaultOrchestrator == "claude-code" && options.defaultColor == "indigo" && options.defaultModel == "default" && options.defaultUseWorktree)
    }

    @Test func createOptionsWithoutAFormAreRefused() throws {
        #expect(throws: AnnexTransportError.malformedResponse) { try CompanionCreateOptions(json: json(#"{"error":"nope"}"#)) }
    }

    @Test func settingsDecodeValuesEditabilityAndOptions() throws {
        let settings = try CompanionAgentSettings(json: json(settingsJSON(sleeping: true)))
        #expect(settings.state == "sleeping" && settings.sleeping)
        #expect(settings.name == .init(value: "brave-otter", editable: .sleeping))
        #expect(settings.emoji.value == nil && settings.orchestrator.value == nil && settings.resolvedOrchestrator == "claude-code")
        #expect(settings.orchestratorName == "Claude Code" && settings.modelLabel == "Opus")
        #expect(settings.runtime.value == "default" && settings.resolvedRuntime == "chat")
        #expect(settings.freeAgentMode == .init(value: true, editable: .never))
        #expect(settings.idleSleep == .init(value: .inherit, editable: .always))
        #expect(settings.idleSleepMinutes == [15, 30, 60, 240] && settings.appIdleMinutes == 30)
        #expect(settings.autoSleepSummary == "Sleeps after 30 min")
    }

    @Test func idleSleepValuesDecodeAsTheDesktopNormalizesThem() throws {
        #expect(try CompanionAgentSettings(json: json(settingsJSON(sleeping: true, idle: "\"never\""))).idleSleep.value == .never)
        #expect(try CompanionAgentSettings(json: json(settingsJSON(sleeping: true, idle: "240"))).idleSleep.value == .minutes(240))
        #expect(try CompanionAgentSettings(json: json(settingsJSON(sleeping: true, idle: "-5"))).idleSleep.value == .inherit)
        #expect(try CompanionAgentSettings(json: json(settingsJSON(sleeping: true, idle: "\"soon\""))).idleSleep.value == .inherit)
    }

    @Test func updateResultKeepsTheOptionsOnScreen() throws {
        let shown = try CompanionAgentSettings(json: json(settingsJSON(sleeping: true)))
        let result = try CompanionAgentSettings(json: json(settingsJSON(sleeping: true, idle: "60", options: false)))
        #expect(result.options.orchestrators.isEmpty)
        let merged = result.keepingOptions(of: shown)
        #expect(merged.options == shown.options && merged.idleSleep.value == .minutes(60))
    }

    @Test func settingsWithoutANameAreRefused() throws {
        #expect(throws: AnnexTransportError.malformedResponse) { try CompanionAgentSettings(json: json(#"{"state":"sleeping","settings":{}}"#)) }
    }

    @Test func missingEditabilityReadsAsNever() throws {
        let settings = try CompanionAgentSettings(json: json(#"{"state":"sleeping","sleeping":true,"settings":{"name":{"value":"n"}}}"#))
        #expect(settings.name.editable == .never && !settings.name.canEdit(sleeping: true))
        #expect(settings.freeAgentMode.editable == .never)
    }
}

@Suite struct CompanionDurableAgentRulesTests {
    @Test func lockedOnlyWhenSleepingOnlyAndAwake() {
        let always = CompanionSetting(value: 1, editable: .always)
        let sleeping = CompanionSetting(value: 1, editable: .sleeping)
        let never = CompanionSetting(value: 1, editable: .never)
        #expect(!always.isLocked(sleeping: false) && always.canEdit(sleeping: false) && always.canEdit(sleeping: true))
        #expect(sleeping.isLocked(sleeping: false) && !sleeping.canEdit(sleeping: false))
        #expect(!sleeping.isLocked(sleeping: true) && sleeping.canEdit(sleeping: true))
        #expect(!never.isLocked(sleeping: false) && !never.canEdit(sleeping: true))
    }

    @Test func awakeAgentShowsTheLockedHintAndKeepsAutoSleepEditable() throws {
        let awake = try CompanionAgentSettings(json: json(settingsJSON(sleeping: false)))
        #expect(awake.hasLockedSettings)
        #expect(awake.model.isLocked(sleeping: awake.sleeping))
        #expect(awake.idleSleep.canEdit(sleeping: awake.sleeping))
        #expect(!awake.freeAgentMode.canEdit(sleeping: awake.sleeping))
        let asleep = try CompanionAgentSettings(json: json(settingsJSON(sleeping: true)))
        #expect(!asleep.hasLockedSettings)
        // A failed agent can change its spawn settings too.
        let failed = try CompanionAgentSettings(json: json(settingsJSON(sleeping: true, state: "failed")))
        #expect(failed.model.canEdit(sleeping: failed.sleeping))
    }

    @Test func autoSleepUsesTheDesktopsWords() {
        #expect(CompanionIdleSleep.format(30) == "30 min" && CompanionIdleSleep.format(240) == "4 h" && CompanionIdleSleep.format(90) == "90 min")
        #expect(CompanionIdleSleep.format(0) == "Never")
        #expect(CompanionIdleSleep.minutes(30).summary(appMinutes: 15) == "Sleeps after 30 min")
        #expect(CompanionIdleSleep.never.summary(appMinutes: 15) == "Never sleeps")
        #expect(CompanionIdleSleep.inherit.summary(appMinutes: 60) == "Sleeps after 1 h")
        #expect(CompanionIdleSleep.inherit.summary(appMinutes: 0) == "Never sleeps")
        #expect(CompanionIdleSleep.inherit.label(appMinutes: 30) == "App default (30 min)")
        #expect(CompanionIdleSleep.minutes(60).label(appMinutes: 30) == "After 1 h idle")
        #expect(CompanionIdleSleep.never.label(appMinutes: 30) == "Never")
        #expect(CompanionIdleSleep.inherit.source(appMinutes: 30) == "App default: 30 min")
        #expect(CompanionIdleSleep.never.source(appMinutes: 30) == "Set for this agent. App default: 30 min")
        #expect(CompanionIdleSleep.choices(minutes: [15, 30, 60, 240], current: .minutes(45))
                == [.inherit, .minutes(15), .minutes(30), .minutes(45), .minutes(60), .minutes(240), .never])
    }

    @Test(arguments: [
        ("brave-otter", nil),
        ("agent_2", nil),
        ("", "Enter a name for the agent."),
        ("-otter", "Start the agent name with a letter, digit or _."),
        (".otter", "Start the agent name with a letter, digit or _."),
        ("a..b", "Remove the \"..\" from the agent name."),
        ("brave otter", "Use only letters, digits, - and _ in the agent name."),
        ("brave/otter", "Use only letters, digits, - and _ in the agent name."),
        ("otterß", "Use only letters, digits, - and _ in the agent name."),
        ("CON", "\"CON\" is reserved on Windows, so choose another agent name."),
        ("lpt1", "\"lpt1\" is reserved on Windows, so choose another agent name."),
        (String(repeating: "a", count: 65), "Keep the agent name to 64 characters or fewer."),
    ] as [(String, String?)])
    func namesAreCheckedAsTheDesktopDoes(name: String, problem: String?) {
        #expect(CompanionAgentName.problem(name) == problem)
    }

    @Test func randomNamesAreValid() {
        for _ in 0..<50 {
            let name = CompanionAgentName.random()
            #expect(CompanionAgentName.problem(name) == nil && name.contains("-"))
        }
    }

    @Test func refusalsBranchOnCode() {
        #expect(CompanionAgentCommandError.message(code: "invalid_name", message: "Use only letters, digits, - and _ in the agent name.") == "Use only letters, digits, - and _ in the agent name.")
        #expect(CompanionAgentCommandError.message(code: "create_refused", message: "Branch brave-otter/standby already exists") == "Branch brave-otter/standby already exists")
        #expect(CompanionAgentCommandError.message(code: "agent_running", message: "Sleep the agent to change these") == "Sleep the agent to change these")
        // Without a sentence the message is just the code; never show that.
        #expect(CompanionAgentCommandError.message(code: "invalid_color", message: "invalid_color") == "Choose one of the colours offered.")
        #expect(CompanionAgentCommandError.message(code: "invalid_branch_name", message: "invalid_branch_name") == "Choose a different branch name.")
        #expect(CompanionAgentCommandError.message(code: "agent_running", message: "agent_running") == "Sleep the agent to change these")
        #expect(CompanionAgentCommandError.message(code: "free_agent_mode_not_allowed", message: "anything") == "Free Agent Mode can only be changed on the desktop.")
        #expect(CompanionAgentCommandError.message(code: "agent_creating", message: "agent_creating")?.contains("still being set up") == true)
        #expect(CompanionAgentCommandError.message(code: "busy", message: "Try later") == nil)
    }

    @Test func liveRejectionsKeepOtherMessagesAsBefore() {
        #expect(CompanionLiveService.rejectionMessage(.init(code: "busy", message: "Try later")) == "Try later")
        #expect(CompanionLiveService.rejectionMessage(.init(code: "invalid_color", message: "invalid_color")) == "Choose one of the colours offered.")
        #expect(CompanionLiveService.rejectionMessage(nil) == "The desktop rejected this command.")
    }

    @Test func settingsChangeConvertsToAnUpdate() {
        let update = AnnexAgentUpdate(agentID: "a", change: .init(emoji: .clear, model: "default", runtime: "terminal", idleSleep: .minutes(15)))
        #expect(update == AnnexAgentUpdate(agentID: "a", emoji: .clear, model: "default", runtime: .terminal, idleSleep: .minutes(15)))
        #expect(CompanionSettingsChange().isEmpty && !CompanionSettingsChange(freeAgentMode: false).isEmpty)
    }
}

// MARK: - Live service

private actor DurableTransport: AnnexTransporting {
    private var continuation: AsyncThrowingStream<AnnexTransportEvent, Error>.Continuation?
    let commands: [String]
    let durable: Bool
    let freeAgentMode: Bool
    let access: Bool
    let managed: Bool
    let context: Bool
    private(set) var executed: [AnnexCommand] = []
    private(set) var reads: [String] = []
    var receipt: AnnexJSON = .null
    init(durable: Bool, freeAgentMode: Bool = false, access: Bool = false, managed: Bool = false, context: Bool = false) {
        self.managed = managed
        self.context = context
        self.durable = durable
        self.freeAgentMode = freeAgentMode
        self.access = access
        commands = durable ? ["agent.spawn", "agent.start", "agent.create", "agent.update"] : ["agent.spawn", "agent.start"]
    }
    func setReceipt(_ value: AnnexJSON) { receipt = value }
    func events() -> AsyncThrowingStream<AnnexTransportEvent, Error> {
        let pair = AsyncThrowingStream<AnnexTransportEvent, Error>.makeStream()
        continuation = pair.continuation
        return pair.stream
    }
    func connect() { continuation?.yield(.connection(.connected)) }
    func disconnect() {}
    func read(_ route: AnnexReadRoute) async throws -> AnnexJSON {
        switch route {
        case .capabilities:
            var caps: [String: AnnexJSON] = ["version": .integer(1), "epoch": .string("epoch"), "controlAuth": .string("mtls-pinned-client"), "controlAvailable": .bool(true),
                                             "idempotency": .object(["scope": .string("peer-and-epoch"), "maxEntries": .integer(256), "ttlMs": .integer(60000)]),
                                             "commands": .array(commands.map(AnnexJSON.string))]
            if freeAgentMode { caps["permissions"] = .object(["version": .integer(1), "freeAgentMode": .bool(true)]) }
            if managed { caps["managedCreate"] = .object(["version": .integer(1)]) }
            if context { caps["contextWindow"] = .object(["version": .integer(1)]) }
            if access { caps["access"] = .object(["version": .integer(1)]) }
            if durable {
                caps["createOptions"] = .object(["version": .integer(1), "path": .string("/api/v1/mobile/projects/{projectId}/create-options")])
                caps["agentSettings"] = .object(["version": .integer(1), "path": .string("/api/v1/mobile/agents/{agentId}/settings")])
            }
            return .object(caps)
        case .projects: return .array([.object(["id": .string("p1"), "name": .string("Project")])])
        case .agents:
            return .array([.object(["id": .string("durable_1"), "name": .string("brave-otter"), "kind": .string("durable"), "status": .string("sleeping")])])
        case .createOptions(let project): reads.append("options:\(project)"); return try json(optionsJSON)
        case .agentSettings(let agent): reads.append("settings:\(agent)"); return try json(settingsJSON(sleeping: true))
        default: throw AnnexTransportError.unsupportedCapability("fixture")
        }
    }
    func execute(_ command: AnnexCommand) throws -> AnnexCommandReceipt {
        executed.append(command)
        return try receipt.decode(AnnexCommandReceipt.self)
    }
}

@Suite @MainActor struct CompanionDurableAgentLiveTests {
    private let hostID = "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef"
    private var project: CompanionProjectTarget { .init(hostID: hostID, projectID: "p1") }
    private var agent: CompanionTarget { .init(hostID: hostID, projectID: "p1", agentID: "durable_1") }

    private func setup(_ transport: DurableTransport) async throws -> (CompanionLiveService, CompanionStore) {
        let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 8443), verifiedHostID: hostID,
                                        verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "01", count: 32)))
        let service = CompanionLiveService()
        let store = CompanionStore(service: service)
        store.start()
        await service.register(.init(host: host, alias: "Fixture", transport: transport))
        for _ in 0..<200 where store.hosts.first?.connection != .connected { try await Task.sleep(for: .milliseconds(5)) }
        try #require(store.hosts.first?.connection == .connected)
        return (service, store)
    }

    @Test func olderDesktopsOfferQuickAgentsOnly() async throws {
        let (service, store) = try await setup(DurableTransport(durable: false))
        defer { store.stop() }
        let host = try #require(store.hosts.first)
        #expect(host.canSpawn && !host.canCreateDurable && !host.canEditSettings)
        #expect(!store.canEditSettings(agent))
        await #expect(throws: CompanionServiceError.self) { try await service.createOptions(for: project) }
        let created = await store.create(.init(project: project, name: "brave-otter", color: "indigo", clientCommandID: "c1"))
        #expect(!created)
    }

    @Test func currentDesktopsOfferDurableCreateAndSettings() async throws {
        let transport = DurableTransport(durable: true)
        let (service, store) = try await setup(transport)
        defer { store.stop() }
        let host = try #require(store.hosts.first)
        #expect(host.canCreateDurable && host.canEditSettings)
        #expect(store.agent(for: agent)?.isQuick == false && store.canEditSettings(agent))
        let options = try await service.createOptions(for: project)
        #expect(options.suggestedName == "brave-otter")
        let settings = try await store.settings(for: agent)
        #expect(settings.name.value == "brave-otter")
        #expect(await transport.reads == ["options:p1", "settings:durable_1"])
    }

    @Test func managedCreationIsGatedWithoutChangingPlainCreation() async throws {
        let transport = DurableTransport(durable: true)
        let (service, store) = try await setup(transport)
        defer { store.stop() }
        #expect(store.hosts.first?.canCreateManaged == false)
        let request = CompanionCreateRequest(project: project, name: "brave-otter", color: "indigo", managedSelection: .blank, clientCommandID: "m1")
        #expect(await store.create(request) == false)
        await #expect(throws: CompanionServiceError.self) { try await service.create(request) }
        #expect(await transport.executed.isEmpty)
        #expect(store.hosts.first?.canCreateDurable == true)
    }

    @Test func managedCreateUsesSleepingReceiptAndOmitsPlainFields() async throws {
        let transport = DurableTransport(durable: true, managed: true)
        await transport.setReceipt(try json(#"{"version":1,"commandId":"m1","epoch":"epoch","status":"completed","result":{"agentId":"durable_1","projectId":"p1","name":"brave-otter","branch":null,"worktreePath":null,"state":"sleeping","legacyDefaults":"not_copied"}}"#))
        let (_, store) = try await setup(transport)
        defer { store.stop() }
        #expect(store.hosts.first?.canCreateManaged == true)
        let request = CompanionCreateRequest(project: project, name: "brave-otter", color: "indigo", access: .auto,
                                             useWorktree: false, mcpIDs: [], orchestrate: false, managedSelection: .template("user-lead"), clientCommandID: "m1")
        #expect(await store.create(request))
        #expect(store.selection == agent && store.justCreated == agent)
        let command = try #require(await transport.executed.first)
        let encoded = try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())
        #expect(encoded["managed"] == .bool(true) && encoded["templateId"] == .string("user-lead"))
        for key in ["useWorktree", "mcpIds", "branchName", "branchFrom", "folderName", "freeAgentMode", "access", "orchestration"] {
            #expect(encoded[key] == nil)
        }
    }

    @Test func createOpensTheNewAgent() async throws {
        let transport = DurableTransport(durable: true)
        await transport.setReceipt(try json(#"{"version":1,"commandId":"c1","epoch":"epoch","status":"completed","result":{"agentId":"durable_1","projectId":"p1","name":"brave-otter","branch":"brave-otter/standby","worktreePath":"/w","state":"creating"}}"#))
        let (_, store) = try await setup(transport)
        defer { store.stop() }
        let created = await store.create(.init(project: project, name: "brave-otter", color: "teal", orchestrator: "claude-code", useWorktree: true, mcpIDs: ["ado"], clientCommandID: "c1"))
        #expect(created)
        #expect(store.selection == agent && store.justCreated == agent)
        let command = try #require(await transport.executed.first)
        #expect(command.type == "agent.create" && command.commandID == "c1")
        guard case .create(let sent) = command.kind else { Issue.record("Expected agent.create"); return }
        #expect(sent == AnnexAgentCreate(projectID: "p1", name: "brave-otter", color: "teal", orchestrator: "claude-code", useWorktree: true, mcpIDs: ["ado"]))
    }

    @Test func accessCapabilitySendsExactCreateAndNeverFallsBackToTheBoolean() async throws {
        let transport = DurableTransport(durable: true, freeAgentMode: true, access: true)
        await transport.setReceipt(try json(#"{"version":1,"commandId":"c1","epoch":"epoch","status":"completed","result":{"agentId":"durable_1","projectId":"p1","state":"creating"}}"#))
        let (service, store) = try await setup(transport)
        defer { store.stop(); service.remove(hostID: hostID) }
        #expect(store.hosts.first?.canSetAccess == true)
        let request = CompanionCreateRequest(project: project, name: "brave-otter", color: "teal",
                                             freeAgentMode: false, access: .fullAccess, clientCommandID: "c1")
        #expect(await store.create(request))
        let command = try #require(await transport.executed.first)
        let payload = try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())
        #expect(payload["access"] == .string("full_access") && payload["freeAgentMode"] == nil)
        await #expect(throws: CompanionServiceError.self) {
            try await service.updateSettings(.init(freeAgentMode: true), target: agent, clientCommandID: "c2")
        }
        #expect(await transport.executed.count == 1)
    }

    @Test func savedAccessNeedsTheCapabilityAndUpdateSendsOnlyItsExactLevel() async throws {
        for enabled in [false, true] {
            let transport = DurableTransport(durable: true, access: enabled)
            let result = try json(settingsJSON(sleeping: true, options: false))
            await transport.setReceipt(.object(["version": .integer(1), "commandId": .string("c1"), "epoch": .string("epoch"),
                                               "status": .string("completed"), "result": result]))
            let (service, store) = try await setup(transport)
            defer { store.stop(); service.remove(hostID: hostID) }
            if enabled {
                _ = try await service.updateSettings(.init(access: .auto), target: agent, clientCommandID: "c1")
                let command = try #require(await transport.executed.first)
                guard case .update(let sent) = command.kind else { Issue.record("Expected update"); return }
                #expect(sent.access == "auto" && sent.freeAgentMode == nil)
            } else {
                await #expect(throws: CompanionServiceError.self) {
                    try await service.updateSettings(.init(access: .auto), target: agent, clientCommandID: "c1")
                }
                await #expect(throws: CompanionServiceError.self) {
                    try await service.create(.init(project: project, name: "n", color: "teal", access: .auto, clientCommandID: "c1"))
                }
                #expect(await transport.executed.isEmpty)
            }
        }
    }

    @Test func createSendsExplicitOffAndOmitsDesktopDefaultAccess() async throws {
        for value: Bool? in [false, nil] {
            let transport = DurableTransport(durable: true, freeAgentMode: true)
            await transport.setReceipt(try json(#"{"version":1,"commandId":"c1","epoch":"epoch","status":"completed","result":{"agentId":"durable_1","projectId":"p1","state":"creating"}}"#))
            let (service, store) = try await setup(transport)
            defer { store.stop(); service.remove(hostID: hostID) }
            let request = CompanionCreateRequest(project: project, name: "brave-otter", color: "teal",
                                                 freeAgentMode: value, clientCommandID: "c1")
            #expect(await store.create(request))
            let command = try #require(await transport.executed.first)
            let payload = try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())
            if let value {
                #expect(payload["freeAgentMode"] == .bool(value), "An off toggle sends false, rather than inheriting elevated Default access")
            } else {
                #expect(payload["freeAgentMode"] == nil, "Omitted Access follows the desktop default")
            }
        }
    }

    @Test func createRefusesAnInvalidWorktreeNameWithoutSending() async throws {
        let transport = DurableTransport(durable: true)
        let (_, store) = try await setup(transport)
        defer { store.stop() }
        #expect(!(await store.create(.init(project: project, name: "brave otter", color: "indigo", useWorktree: true, clientCommandID: "c1"))))
        #expect(await transport.executed.isEmpty)
    }

    @Test func refusedCreateShowsTheDesktopsReason() async throws {
        let transport = DurableTransport(durable: true)
        await transport.setReceipt(try json(#"{"version":1,"commandId":"c1","epoch":"epoch","status":"rejected","error":{"code":"create_refused","message":"Branch brave-otter/standby already exists"}}"#))
        let (_, store) = try await setup(transport)
        defer { store.stop() }
        #expect(!(await store.create(.init(project: project, name: "brave-otter", color: "indigo", clientCommandID: "c1"))))
        #expect(store.createError == "Branch brave-otter/standby already exists")
        #expect(store.uncertainCreateRequest == nil && store.justCreated == nil)
    }

    @Test func updateSendsOnlyTheChangeAndReturnsSavedSettings() async throws {
        let transport = DurableTransport(durable: true)
        let result = try json(settingsJSON(sleeping: true, idle: "60", options: false))
        await transport.setReceipt(.object(["version": .integer(1), "commandId": .string("x"), "epoch": .string("epoch"), "status": .string("completed"), "result": result]))
        let (_, store) = try await setup(transport)
        defer { store.stop() }
        let saved = try await store.updateSettings(.init(idleSleep: .minutes(60)), target: agent)
        #expect(saved.idleSleep.value == .minutes(60))
        let command = try #require(await transport.executed.first)
        guard case .update(let sent) = command.kind else { Issue.record("Expected agent.update"); return }
        #expect(sent == AnnexAgentUpdate(agentID: "durable_1", idleSleep: .minutes(60)))
    }

    @Test func runningAgentRefusalSaysToSleepIt() async throws {
        let transport = DurableTransport(durable: true)
        await transport.setReceipt(try json(#"{"version":1,"epoch":"epoch","status":"rejected","error":{"code":"agent_running","message":"Sleep the agent to change these"}}"#))
        let (_, store) = try await setup(transport)
        defer { store.stop() }
        do {
            _ = try await store.updateSettings(.init(model: "opus"), target: agent)
            Issue.record("Expected a refusal")
        } catch {
            guard case CompanionServiceError.rejected(let message) = error else { Issue.record("Expected a rejection, got \(error)"); return }
            #expect(message == "Sleep the agent to change these")
        }
    }
}

@Suite struct CompanionManagedCreateTests {
    @Test func managedOptionsDecodeDesktopTemplatesAndKeepSectionOrder() throws {
        let options = try CompanionCreateOptions(json: ContractFixtures.body("create-options.json"))
        let managed = try #require(options.managed)
        #expect(managed.defaultOn)
        #expect(managed.builtinTemplates.map(\.id) == ["builtin-template-helper"])
        #expect(managed.userTemplates.map(\.id) == ["user-lead"])
        #expect(managed.userTemplates.first?.orchestrator == "claude-code")
        #expect(managed.userTemplates.first?.model == "opus")
        #expect(managed.userTemplates.first?.access == .plan)
        #expect(!managed.templates.contains { $0.id.lowercased() == "blank" }, "Blank is supplied locally")
        #expect(try CompanionCreateOptions(json: json(optionsJSON)).managed == nil, "Older plain options remain unchanged")
        let interleaved = CompanionManagedCreateOptions(defaultOn: false, templates: [
            .init(id: "u2", name: "Second", description: "", builtin: false),
            .init(id: "b2", name: "Second builtin", description: "", builtin: true),
            .init(id: "u1", name: "First", description: "", builtin: false),
            .init(id: "b1", name: "First builtin", description: "", builtin: true)
        ])
        #expect(interleaved.builtinTemplates.map(\.id) == ["b2", "b1"])
        #expect(interleaved.userTemplates.map(\.id) == ["u2", "u1"])
        #expect(!interleaved.defaultOn)
    }

    @Test func allCreateErrorsHavePersonFacingMessages() throws {
        let fixture = try ContractFixtures.json("commands/agent.create.json")
        for item in fixture["cases"].arrayValue {
            guard let error = item["response"]?["body"]?["error"], let code = error["code"]?.string else { continue }
            let message = try #require(CompanionAgentCommandError.message(code: code, message: error["message"]?.string), "Missing mapping: \(code)")
            #expect(!message.isEmpty && message != code)
        }
        for code in ["managed_required", "invalid_managed_selection", "managed_options_conflict", "template_not_found", "command_conflict", "authorization_revoked"] {
            #expect(CompanionAgentCommandError.message(code: code, message: nil) != nil)
        }
    }
}


extension CompanionDurableAgentLiveTests {
    @Test func managedCreationContextRequiresDeclaredCapabilityAndRetainsSavedEvidence() async throws {
        for supported in [false, true] {
            let transport = DurableTransport(durable: true, managed: true, context: supported)
            let (service, store) = try await setup(transport)
            defer { store.stop() }
            await transport.setReceipt(try json(#"{"version":1,"commandId":"context-create","epoch":"epoch","status":"completed","result":{"agentId":"durable_1","projectId":"p1","state":"sleeping","contextWindow":{"savedDesired":"300000","launchRequested":null,"runtimeEffectiveTokens":null,"activation":"not_confirmed"}}}"#))
            let request = CompanionCreateRequest(project: project, name: "brave-otter", color: "indigo", managedSelection: .blank,
                contextWindow: .set("300000"), contextWindowChoice: .init(id: "300000", label: "300K"), clientCommandID: "context-create")
            if supported {
                #expect(await store.create(request))
                #expect(store.justCreatedContext?.savedLabel == "300K")
                let sent = try #require(await transport.executed.last)
                #expect(try JSONDecoder().decode(AnnexJSON.self, from: sent.encoded())["contextWindow"] == .string("300000"))
            } else {
                await #expect(throws: CompanionServiceError.self) { try await service.create(request) }
                #expect(await transport.executed.isEmpty)
            }
        }
    }
}
