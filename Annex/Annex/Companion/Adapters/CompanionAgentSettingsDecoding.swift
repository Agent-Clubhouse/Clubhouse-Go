import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Wire shapes for create options and agent settings (`docs/mobile-control-v1.md` → Durable agents).
/// A setting the desktop leaves out reads as `never`, so the phone never offers an edit it can't make.
/// `personas`, `persona` and `clubhouseMode` are not read: the desktop retired them (Clubhouse #2901) and keeps the keys
/// only for older phones. An older desktop that still offers them is ignored, as the current desktop line has moved on.
extension CompanionAgentOptions {
    init(json: AnnexJSON?) {
        orchestrators = json?["orchestrators"].arrayValue.compactMap { value -> CompanionOrchestratorOption? in
            guard let id = value["id"]?.string else { return nil }
            let models = value.labeledOptions("models") { id, label, model in
                CompanionModelOption(id: id, label: label, contextWindow: .init(creationJSON: model["contextWindow"]))
            }
            let levels = value["accessLevels"].arrayValue.compactMap { $0.raw(CompanionPermissionLevel.self) }
            return .init(id: id, displayName: CompanionProviderIdentity.label(id, reported: value["displayName"]?.string), shortName: CompanionProviderIdentity.label(id, reported: value["shortName"]?.string, short: true),
                         badge: value["badge"]?.string, available: value["available"]?.boolOrNil ?? true,
                         unavailableReason: value["unavailableReason"]?.string, permissions: value["permissions"].boolValue,
                         chat: value["chat"].boolValue, models: models,
                         accessLevels: levels)
        } ?? []
        colors = json?.labeledOptions("colors") { id, label, value in
            .init(id: id, label: label, hex: value["hex"]?.string ?? "")
        } ?? []
        accessLevels = CompanionAccessChoice.decode(json?["accessLevels"])
    }
}

extension CompanionCreateOptions {
    init(json: AnnexJSON) throws {
        guard case .object = json, !json["orchestrators"].arrayValue.isEmpty || json["defaults"] != nil else {
            throw AnnexTransportError.malformedResponse
        }
        options = CompanionAgentOptions(json: json)
        if let block = json["managed"], let defaultOn = block["defaultOn"]?.boolOrNil {
            let templates = block["templates"].arrayValue.compactMap { row -> CompanionManagedTemplate? in
                guard let id = row["id"]?.string, let name = row["name"]?.string,
                      let description = row["description"]?.string, let builtin = row["builtin"]?.boolOrNil else { return nil }
                return .init(id: id, name: name, description: description, builtin: builtin,
                             orchestrator: row["orchestrator"]?.string, model: row["model"]?.string,
                             access: row["access"]?.raw(), contextWindow: row["contextWindow"]?.string)
            }
            managed = .init(defaultOn: defaultOn, templates: templates)
        }
        let mcp = json["mcp"]
        mcpCatalog = mcp?.labeledOptions("catalog", labelKey: "name") { id, name, value in
            .init(id: id, name: name, description: value["description"]?.string)
        } ?? []
        if case .array(let values)? = mcp?["defaults"] {
            mcpDefaults = values.compactMap(\.string)
            mcpDefaultsReported = mcpDefaults.count == values.count
        } else { mcpDefaultsReported = false }
        isGitRepo = json["isGitRepo"].boolValue
        suggestedName = json["suggestedName"]?.string ?? ""
        let defaults = json["defaults"]
        defaultOrchestrator = defaults?["orchestrator"]?.string ?? options.orchestrators.first?.id
        defaultColor = defaults?["color"]?.string ?? options.colors.first?.id ?? "indigo"
        defaultModel = defaults?["model"]?.string ?? "default"
        defaultUseWorktree = defaults?["useWorktree"]?.boolOrNil ?? isGitRepo
        defaultAccess = defaults?["access"]?.raw()
        quickSpawnContractVersion = json["quickSpawn"]?["contractVersion"]?.exactInt
    }
}

extension CompanionAgentSettings {
    /// A settings read, or an `agent.update` result (which has no `options`; see `keepingOptions(of:)`).
    init(json: AnnexJSON) throws {
        guard let settings = json["settings"], let name = settings["name"]?["value"]?.string else { throw AnnexTransportError.malformedResponse }
        func setting<T: Sendable & Equatable>(_ key: String, _ value: T) -> CompanionSetting<T> {
            .init(value: value, editable: settings[key]?["editable"]?.raw() ?? .never)
        }
        func string(_ key: String) -> String? { settings[key]?["value"]?.string }
        state = json["state"]?.string ?? "sleeping"
        sleeping = json["sleeping"].boolValue
        self.name = setting("name", name)
        color = setting("color", string("color") ?? "indigo")
        emoji = setting("emoji", string("emoji"))
        hasImageIcon = settings["hasImageIcon"].boolValue
        orchestrator = setting("orchestrator", string("orchestrator"))
        resolvedOrchestrator = settings["orchestrator"]?["resolved"]?.string ?? orchestrator.value ?? ""
        changeStartsNewSession = settings["orchestrator"]?["changeStartsNewSession"]?.boolOrNil ?? false
        model = setting("model", string("model") ?? "default")
        contextWindow = CompanionContextWindow(json: settings["contextWindow"])
        contextWindowReset = CompanionContextWindowReset(json: json["contextWindowReset"])
        executionPolicy = CompanionExecutionPolicy(json: json)
        runtime = setting("runtime", string("runtime") ?? "default")
        resolvedRuntime = settings["runtime"]?["resolved"]?.string ?? "chat"
        if let saved = settings["access"] {
            guard let value: CompanionPermissionLevel = saved["value"]?.raw(),
                  let startsAt: CompanionPermissionLevel = saved["startsAt"]?.raw(),
                  let defaultLevel: CompanionPermissionLevel = saved["default"]?.raw(),
                  let accessEditable: CompanionSettingEditable = saved["editable"]?.raw(),
                  saved["applies"]?.string == "next_start" else { throw AnnexTransportError.malformedResponse }
            access = .init(value: value, editable: accessEditable, choices: CompanionAccessChoice.decode(saved["choices"]),
                           startsAt: startsAt, defaultLevel: defaultLevel)
        }
        let idle = settings["idleSleep"]
        idleSleep = setting("idleSleep", Self.idleSleep(idle?["value"]))
        idleSleepApplies = idle?["applies"]?.boolOrNil ?? true
        if let options = json["options"] {
            self.options = CompanionAgentOptions(json: options)
            let minutes = options["idleSleep"]?["minutes"].arrayValue.compactMap(\.exactInt) ?? []
            idleSleepMinutes = minutes.isEmpty ? [15, 30, 60, 240] : minutes
            appIdleMinutes = options["idleSleep"]?["appMinutes"]?.integer.map(Int.init) ?? 30
        }
        if let details = json["details"], case .object = details { workspace = CompanionAgentWorkspace(json: details) }
        orchestration = CompanionOrchestration(json: json["orchestration"])
        parentAgentID = json["parentAgentId"]?.string
        routing = CompanionHelperRoutingDecision(json: json["routing"])
        notHonored = Set(json["notHonored"].arrayValue.compactMap { $0["setting"]?.string })
    }

    /// `"inherit"`, `"never"` or a number of minutes; anything else inherits, as the desktop's `normalizeIdleSleep`.
    static func idleSleep(_ value: AnnexJSON?) -> CompanionIdleSleep {
        switch value {
        case .string("never"): .never
        default: if let minutes = value?.int, minutes > 0 { .minutes(minutes) } else { .inherit }
        }
    }
}

extension CompanionContextWindow {
    /// Create-options describes choices without a saved agent value or edit lifecycle.
    init?(creationJSON: AnnexJSON?) {
        guard case .object(var fields)? = creationJSON else { return nil }
        fields["value"] = .null
        fields["editable"] = .string("always")
        self.init(json: .object(fields))
    }

    /// A small wire seam: no provider/model IDs, inferred capacities or locally invented choices.
    init?(json: AnnexJSON?) {
        guard let json, case .object = json,
              let rawValue = json["value"], rawValue == .null || rawValue.nonEmptyString != nil,
              let editable: CompanionSettingEditable = json["editable"]?.raw(),
              let configurable = json["configurable"]?.boolOrNil,
              case .array(let offered)? = json["choices"],
              case .array(let applies)? = json["applies"], applies.allSatisfy({ $0.string != nil }),
              json.validOptionalStrings(["kind", "label", "description", "defaultLabel", "costNote", "state", "reason", "notice"]),
              json.validPositiveInts(["defaultTokens", "maxTokens"]) else { return nil }
        var choices: [Choice] = [], seen: Set<String> = []
        for choice in offered {
            guard let id = choice["id"]?.nonEmptyString, seen.insert(id).inserted,
                  choice.validOptionalStrings(["label"]), choice.validPositiveInts(["tokens"]) else { return nil }
            choices.append(.init(id: id, label: choice["label"]?.nonEmptyString ?? id, tokens: choice["tokens"]?.exactInt))
        }
        self.init(value: rawValue.string, editable: editable, configurable: configurable,
                  kind: json["kind"]?.raw(), label: json["label"]?.nonEmptyString, description: json["description"]?.nonEmptyString,
                  defaultLabel: json["defaultLabel"]?.nonEmptyString, choices: choices,
                  defaultTokens: json["defaultTokens"]?.exactInt, maxTokens: json["maxTokens"]?.exactInt,
                  costNote: json["costNote"]?.nonEmptyString, applies: applies.compactMap { $0.raw() },
                  state: json["state"]?.raw(), reason: json["reason"]?.nonEmptyString, notice: json["notice"]?.nonEmptyString)
    }
}

extension CompanionContextWindowReset {
    init?(json: AnnexJSON?) {
        guard let json, case .object = json, json.validOptionalStrings(["previous", "reason"]) else { return nil }
        self.init(previous: json["previous"]?.string, reason: json["reason"]?.string)
    }
}

extension CompanionOrchestration {
    /// The catalog's and settings route's `orchestration` (`orchestration` v1). Nil when it isn't an object; a field
    /// that's missing or of the wrong type reads as the desktop's default, and unknown fields are ignored.
    init?(json: AnnexJSON?) {
        guard let json, case .object = json else { return nil }
        func strings(_ key: String) -> [String]? {
            let values = json[key].arrayValue.compactMap(\.string)
            return values.isEmpty ? nil : values
        }
        orchestrate = json["orchestrate"]?.boolOrNil ?? false
        access = json["access"]?.string ?? "same"
        control = json["control"]?.string ?? "hands-off"
        maxHelpersCap = json["maxHelpersCap"]?.int.flatMap { $0 > 0 ? $0 : nil } ?? 20
        maxHelpers = json["maxHelpers"]?.int.flatMap { $0 > 0 ? $0 : nil } ?? min(5, maxHelpersCap)
        crossProjectHelpers = json["crossProjectHelpers"]?.boolOrNil ?? false
        connectToDispatcher = json["connectToDispatcher"]?.boolOrNil ?? false
        autoHelpers = json["autoHelpers"]?.boolOrNil
        autoHelpersEffective = json["autoHelpersEffective"]?.boolOrNil
        controls = strings("controls") ?? Self.defaultControls
        accessLevels = strings("accessLevels") ?? Self.defaultAccessLevels
        if case .object(let sources)? = json["sources"] {
            self.sources = sources.compactMapValues { $0.raw() }
        }
    }
}

extension CompanionAgentWorkspace {
    /// The settings route's `details` (#157). Anything missing or of the wrong type is left out.
    init(json: AnnexJSON) {
        branch = json["branch"]?.nonEmptyString
        worktreePath = json["worktreePath"]?.nonEmptyString
        worktree = json["worktree"]?.nonEmptyString ?? worktreePath
        mcpIDs = json["mcpIds"].arrayValue.compactMap(\.string)
        if let changes = json["changes"], case .object = changes {
            func count(_ key: String) -> Int? { changes[key]?.integer.map { max(0, Int($0)) } }
            self.changes = .init(available: changes["available"]?.boolOrNil ?? true, base: changes["base"]?.string, noBase: changes["noBase"].boolValue,
                                 files: count("files") ?? 0, additions: count("additions") ?? 0, deletions: count("deletions") ?? 0,
                                 ahead: count("ahead"), uncommitted: count("uncommitted"))
        }
    }
}

extension AnnexAgentUpdate {
    init(agentID: String, change: CompanionSettingsChange) {
        self.init(agentID: agentID, name: change.name, color: change.color, emoji: change.emoji, orchestrator: change.orchestrator,
                  model: change.model, contextWindow: change.contextWindow, runtime: change.runtime.flatMap(Runtime.init(rawValue:)),
                  idleSleep: change.idleSleep, orchestration: change.orchestration, access: change.access?.rawValue,
                  sandbox: change.sandbox, approvalPolicy: change.approvalPolicy, expectedState: change.expectedState)
    }
}

extension CompanionAccessChoice {
    static func decode(_ json: AnnexJSON?) -> [Self] {
        json.arrayValue.compactMap { choice in
            guard let id: CompanionPermissionLevel = choice["id"]?.raw(),
                  let label = choice["label"]?.string,
                  let description = choice["description"]?.string else { return nil }
            return .init(id: id, label: label, description: description)
        }
    }
}

extension AnnexJSON {
    /// Agent and Dispatcher option lists keep the desktop's order and fall back to the ID for a missing label.
    nonisolated func labeledOptions<Option>(_ key: String, labelKey: String = "label", _ build: (String, String, AnnexJSON) -> Option) -> [Option] {
        self[key].arrayValue.compactMap { row in
            guard let id = row["id"]?.string else { return nil }
            return build(id, row[labelKey]?.string ?? id, row)
        }
    }

    nonisolated var boolOrNil: Bool? { if case .bool(let value) = self { value } else { nil } }
    nonisolated var nonEmptyString: String? { string.flatMap { $0.isEmpty ? nil : $0 } }
    fileprivate nonisolated var exactInt: Int? { integer.flatMap(Int.init(exactly:)) }
    fileprivate nonisolated func raw<T: RawRepresentable>(_ type: T.Type = T.self) -> T? where T.RawValue == String { string.flatMap(T.init(rawValue:)) }
    fileprivate nonisolated func validOptionalStrings(_ keys: [String]) -> Bool { keys.allSatisfy { self[$0].map { $0 == .null || $0.string != nil } ?? true } }
    fileprivate nonisolated func validPositiveInts(_ keys: [String]) -> Bool { keys.allSatisfy { self[$0].map { $0 == .null || ($0.integer ?? 0) > 0 } ?? true } }
}

extension CompanionCreatedContext {
    init?(json: AnnexJSON?, choice: CompanionContextWindow.Choice? = nil) {
        guard let json, let saved = json["savedDesired"], saved == .null || saved.nonEmptyString != nil,
              let activation = json["activation"]?.nonEmptyString else { return nil }
        savedDesired = saved.string
        savedLabel = choice?.id == saved.string ? (choice?.label ?? "Default") : (saved.string ?? "Default")
        launchRequested = json["launchRequested"]?.string
        runtimeEffectiveTokens = json["runtimeEffectiveTokens"]?.exactInt
        self.activation = activation
    }
}

extension CompanionExecutionPolicy {
    init?(json: AnnexJSON) {
        guard json["isDispatcher"]?.boolOrNil != true, json["sleeping"]?.boolOrNil != nil,
              let epoch = json["epoch"]?.nonEmptyString,
              let metadata = json["executionPolicy"], metadata["version"] == .integer(1),
              metadata["provider"] == .string("codex-cli"),
              json["settings"]?["orchestrator"]?["resolved"] == .string("codex-cli"),
              let runtime = metadata["runtime"]?.nonEmptyString,
              json["settings"]?["runtime"]?["resolved"]?.string == runtime,
              let expected = metadata["expectedState"]?.string, expected.utf8.count == 48,
              expected.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        func axis<Value: RawRepresentable & Sendable & Equatable>(_ key: String, _ type: Value.Type) -> CompanionSetting<Value?>? where Value.RawValue == String {
            guard let field = json["settings"]?[key], let value = field["value"],
                  let editable: CompanionSettingEditable = field["editable"]?.raw() else { return nil }
            if value == .null { return .init(value: nil, editable: editable) }
            return value.raw(Value.self).map { .init(value: $0, editable: editable) }
        }
        guard let sandbox = axis("sandbox", Sandbox.self), let approval = axis("approvalPolicy", ApprovalPolicy.self) else { return nil }
        self.init(epoch: epoch, expectedState: expected, provider: "codex-cli", runtime: runtime,
                  cliVersion: metadata["cliVersion"]?.string, sandbox: sandbox, approvalPolicy: approval)
    }
}
