import Foundation

// Durable agents from the phone: the desktop's New agent page (#131) and its Details → Settings card (#132).
// Shapes follow `docs/mobile-control-v1.md` → Durable agents.

/// When a setting can change from the phone: at any time, only while the agent sleeps, or not from a phone.
nonisolated enum CompanionSettingEditable: String, Sendable, Equatable {
    case always, sleeping, never
}

/// One setting's value and when it can change.
nonisolated struct CompanionSetting<Value: Sendable & Equatable>: Sendable, Equatable {
    var value: Value
    var editable: CompanionSettingEditable
    /// Read at spawn, so it waits for the agent to sleep: the desktop's "Sleep the agent to change these".
    func isLocked(sleeping: Bool) -> Bool { editable == .sleeping && !sleeping }
    func canEdit(sleeping: Bool) -> Bool { editable == .always || (editable == .sleeping && sleeping) }
}

/// Server-owned labels and descriptions for the shared saved/live Access ladder.
nonisolated struct CompanionAccessChoice: Identifiable, Sendable, Equatable {
    var id: CompanionPermissionLevel
    var label: String
    var description: String
}

nonisolated struct CompanionSavedAccess: Sendable, Equatable {
    var value: CompanionPermissionLevel
    var editable: CompanionSettingEditable
    var choices: [CompanionAccessChoice]
    var startsAt: CompanionPermissionLevel
    var defaultLevel: CompanionPermissionLevel

    static let applicationNote = "Applies at next start. Saving does not change the running session."
    var selectedLabel: String {
        let label = choices.first { $0.id == value }?.label ?? value.label
        return choices.contains { $0.id == value } ? label : "\(label) (not available for this CLI)"
    }
    func canEdit(sleeping: Bool) -> Bool {
        CompanionSetting(value: value, editable: editable).canEdit(sleeping: sleeping)
    }
    func applicationSummary(live: CompanionPermissionLevel?) -> String {
        if let live, live != startsAt {
            let saved = value != startsAt ? " (\(value.label) saved)" : ""
            return "\(live.label) now, starts at \(startsAt.label)\(saved)"
        }
        if value != startsAt { return "\(value.label) saved, starts at \(startsAt.label)" }
        return live.map { "\($0.label) now" } ?? value.label
    }
}

nonisolated struct CompanionModelOption: Identifiable, Sendable, Equatable, Hashable {
    var id: String
    var label: String
    var contextWindow: CompanionContextWindow? = nil
}

/// The desktop owns labels, available choices and provider/model applicability.
nonisolated struct CompanionContextWindow: Sendable, Equatable, Hashable {
    enum Kind: String, Sendable, Equatable {
        case workingWindow = "working_window", contextWindow = "context_window", tier
        var fallbackLabel: String {
            switch self {
            case .workingWindow: "Working context"
            case .contextWindow: "Context window"
            case .tier: "Context tier"
            }
        }
    }
    enum Applies: String, Sendable, Equatable { case launch, resume }
    enum State: String, Sendable, Equatable {
        case unsupported, pickModel = "pick_model", unavailable
        var fallbackReason: String {
            switch self {
            case .unsupported: "This provider doesn't support a context setting."
            case .pickModel: "Choose a model to configure its context setting."
            case .unavailable: "Context choices are unavailable. Check the provider on the desktop."
            }
        }
    }
    struct Choice: Identifiable, Sendable, Equatable, Hashable {
        var id: String
        var label: String
        var tokens: Int?
    }
    var value: String?
    var editable: CompanionSettingEditable
    var configurable: Bool
    var kind: Kind?
    var label: String?
    var description: String?
    var defaultLabel: String?
    var choices: [Choice]
    var defaultTokens: Int?
    var maxTokens: Int?
    var costNote: String?
    var applies: [Applies]
    var state: State?
    var reason: String?
    var notice: String?

    static let nextStartNote = "Applies the next time the agent starts."
    var displayLabel: String { label ?? kind?.fallbackLabel ?? "Context" }
    var displayDefaultLabel: String { defaultLabel ?? "Default" }
    var selectedLabel: String {
        guard let value else { return displayDefaultLabel }
        if isSavedNotApplied { return "\(value) (saved; not applied)" }
        return choices.first { $0.id == value }?.label ?? "\(value) (saved; not applied)"
    }
    var isSavedNotApplied: Bool {
        value.map { value in state != nil || !choices.contains { $0.id == value } } ?? false
    }
    var availabilityReason: String? {
        reason ?? state?.fallbackReason ?? (configurable ? nil : "Unavailable for this provider and model.")
    }
    var applicationNote: String {
        if applies == [.resume] { return "Applies the next time the agent resumes." }
        return Self.nextStartNote + (applies.contains(.resume) ? " Also applies when resuming a session." : "")
    }
    func canEdit(sleeping: Bool) -> Bool {
        configurable && state == nil && CompanionSetting(value: value, editable: editable).canEdit(sleeping: sleeping)
    }
    func isLocked(sleeping: Bool) -> Bool {
        configurable && state == nil && CompanionSetting(value: value, editable: editable).isLocked(sleeping: sleeping)
    }
    /// An unavailable saved choice can still be cleared while asleep, without a
    /// catalog. Awake clearing requires explicit desktop permission, never identity.
    func canReset(sleeping: Bool) -> Bool {
        value != nil && (sleeping || editable == .always)
    }
    /// Only server choices and reset can be submitted; a saved unavailable value is display-only.
    func change(to selection: String?) -> CompanionSettingsChange? {
        guard selection != value else { return nil }
        if let selection, !choices.contains(where: { $0.id == selection }) { return nil }
        return .init(contextWindow: selection.map(CompanionSettingsChange.Clearable.set) ?? .clear)
    }
}

nonisolated struct CompanionContextWindowReset: Sendable, Equatable {
    var previous: String?
    var reason: String?
    var message: String {
        ["Context setting reset to Default.", previous.map { "Previous choice: \($0)." }, reason].compactMap { $0 }.joined(separator: " ")
    }
}

/// A CLI the agent can run on ("Runs on").
nonisolated struct CompanionOrchestratorOption: Identifiable, Sendable, Equatable {
    var id: String
    var displayName: String
    var shortName: String
    var badge: String?
    /// False when the CLI isn't found. The desktop still lets you create the agent, with a warning.
    var available: Bool
    var unavailableReason: String?
    var permissions: Bool
    /// The agent can run in chat on this CLI.
    var chat: Bool
    var models: [CompanionModelOption]
    var accessLevels: [CompanionPermissionLevel] = []
    var warning: String? { available ? nil : (unavailableReason ?? "CLI not found. The agent may fail to start.") }
}

nonisolated struct CompanionColorOption: Identifiable, Sendable, Equatable {
    var id: String
    var label: String
    var hex: String
    /// The swatch colour, from `#rrggbb`.
    var rgb: CompanionRGB? {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        return .init(red: Double((value >> 16) & 0xff) / 255, green: Double((value >> 8) & 0xff) / 255, blue: Double(value & 0xff) / 255)
    }
}

nonisolated struct CompanionMCPOption: Identifiable, Sendable, Equatable {
    var id: String
    var name: String
    var description: String?
}

/// What both the New agent form and the settings sheet pick from.
nonisolated struct CompanionAgentOptions: Sendable, Equatable {
    var orchestrators: [CompanionOrchestratorOption] = []
    var colors: [CompanionColorOption] = []
    var accessLevels: [CompanionAccessChoice] = []
    func orchestrator(_ id: String?) -> CompanionOrchestratorOption? { orchestrators.first { $0.id == id } }
    /// The models for a CLI, keeping a saved custom model in the list.
    /// More models than this open as a list of their own instead of a menu.
    static let menuModelLimit = 12
    func models(for orchestrator: String?, keeping current: String? = nil) -> [CompanionModelOption] {
        var models = self.orchestrator(orchestrator)?.models ?? []
        if models.isEmpty { models = [.init(id: "default", label: "Default")] }
        if let current, !models.contains(where: { $0.id == current }) { models.append(.init(id: current, label: current)) }
        return models
    }
}

/// Only listed templates arrive from the desktop; Blank is always supplied locally.
nonisolated struct CompanionManagedTemplate: Identifiable, Sendable, Equatable {
    var id: String
    var name: String
    var description: String
    var builtin: Bool
    var orchestrator: String?
    var model: String?
    var access: CompanionPermissionLevel?
    var contextWindow: String? = nil
}

nonisolated struct CompanionManagedCreateOptions: Sendable, Equatable {
    var defaultOn: Bool
    var templates: [CompanionManagedTemplate]
    var builtinTemplates: [CompanionManagedTemplate] { templates.filter(\.builtin) }
    var userTemplates: [CompanionManagedTemplate] { templates.filter { !$0.builtin } }
}

nonisolated enum CompanionManagedSelection: Sendable, Equatable, Hashable {
    case blank, template(String)
}

/// The New agent form for one project.
nonisolated struct CompanionCreateOptions: Sendable, Equatable {
    var options: CompanionAgentOptions
    var managed: CompanionManagedCreateOptions? = nil
    var mcpCatalog: [CompanionMCPOption] = []
    var mcpDefaults: [String] = []
    /// Distinguishes a desktop's explicit empty selection from an omitted or malformed defaults field.
    var mcpDefaultsReported = true
    var isGitRepo = false
    var suggestedName = ""
    var defaultOrchestrator: String?
    var defaultColor = "indigo"
    var defaultModel = "default"
    var defaultUseWorktree = false
    /// Kept only for decoding the legacy wire contract; the UI uses saved Access.
    var freeAgentModeAllowed = false
    var defaultAccess: CompanionPermissionLevel?
    var quickSpawnContractVersion: Int?
    var supportsQuickSpawnV2: Bool { (quickSpawnContractVersion ?? 0) >= 2 }

    func accessChoices(for orchestrator: String) -> [CompanionAccessChoice] {
        let allowed = options.orchestrator(orchestrator)?.accessLevels ?? []
        return options.accessLevels.filter { allowed.contains($0.id) }
    }
}

/// An agent's own auto-sleep: follow the app's chat idle timeout, never sleep, or sleep after this many minutes idle.
nonisolated enum CompanionIdleSleep: Sendable, Equatable, Hashable {
    case inherit, never, minutes(Int)

    /// "30 min", "4 h" or "Never", as the desktop's `formatIdleMinutes`.
    static func format(_ minutes: Int) -> String {
        guard minutes > 0 else { return "Never" }
        return minutes >= 60 && minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes) min"
    }
    /// Minutes before the agent sleeps, where 0 means never.
    func resolvedMinutes(appMinutes: Int) -> Int {
        switch self {
        case .never: 0
        case .minutes(let minutes): minutes
        case .inherit: max(0, appMinutes)
        }
    }
    /// The Settings card summary: "Sleeps after 30 min" or "Never sleeps".
    func summary(appMinutes: Int) -> String {
        let minutes = resolvedMinutes(appMinutes: appMinutes)
        return minutes > 0 ? "Sleeps after \(Self.format(minutes))" : "Never sleeps"
    }
    /// The picker's option text: "App default (30 min)", "After 30 min idle", "Never".
    func label(appMinutes: Int) -> String {
        switch self {
        case .inherit: "App default (\(Self.format(max(0, appMinutes))))"
        case .never: "Never"
        case .minutes(let minutes): "After \(Self.format(minutes)) idle"
        }
    }
    /// The line under the picker: where the value comes from.
    func source(appMinutes: Int) -> String {
        let app = Self.format(max(0, appMinutes))
        return self == .inherit ? "App default: \(app)" : "Set for this agent. App default: \(app)"
    }
    /// The choices, in the desktop's order, keeping a hand-edited value that isn't in the list.
    static func choices(minutes offered: [Int], current: CompanionIdleSleep) -> [CompanionIdleSleep] {
        var minutes = offered
        if case .minutes(let value) = current, !minutes.contains(value) { minutes.append(value) }
        return [.inherit] + minutes.sorted().map(CompanionIdleSleep.minutes) + [.never]
    }
}

/// One durable agent's settings, as the desktop's Settings card shows them.
nonisolated struct CompanionAgentSettings: Sendable, Equatable {
    /// `sleeping`, `running`, `starting`, `creating` or `failed`.
    var state: String
    /// Settings marked `sleeping` can change now.
    var sleeping: Bool
    var name: CompanionSetting<String>
    var color: CompanionSetting<String>
    var emoji: CompanionSetting<String?>
    var hasImageIcon = false
    /// Nil means the project default; `resolvedOrchestrator` is what it runs on.
    var orchestrator: CompanionSetting<String?>
    var resolvedOrchestrator: String
    /// A different CLI cannot resume this agent's saved conversation. Absent on older desktops.
    var changeStartsNewSession = false
    var model: CompanionSetting<String>
    /// Absent unless the desktop supplies a usable context setting for this provider/model.
    var contextWindow: CompanionContextWindow?
    var contextWindowReset: CompanionContextWindowReset?
    var executionPolicy: CompanionExecutionPolicy? = nil
    /// `default`, `chat` or `terminal`; `resolvedRuntime` is `chat` or `terminal`.
    var runtime: CompanionSetting<String>
    var resolvedRuntime: String
    /// Legacy-only evidence when the exact saved Access is absent.
    var freeAgentMode: CompanionSetting<Bool>
    var access: CompanionSavedAccess?
    var idleSleep: CompanionSetting<CompanionIdleSleep>
    /// Only chat agents idle-sleep; the value is kept either way.
    var idleSleepApplies = true
    var options = CompanionAgentOptions()
    var idleSleepMinutes: [Int] = [15, 30, 60, 240]
    var appIdleMinutes = 30
    /// Branch, worktree, MCP servers and changes for Agent details. Nil from desktops that don't send them.
    var workspace: CompanionAgentWorkspace?
    /// The Orchestrate card's policy. Nil from desktops without `orchestration` v1.
    var orchestration: CompanionOrchestration?
    /// Helpers talk to their parent, even when the parent is in another project. Older desktops omit this.
    var parentAgentID: String?
    var routing: CompanionHelperRoutingDecision?
    /// The Dispatcher's raw settings that Settings > Dispatcher doesn't offer (`model`, `runtime`, `access`…), to hide to match.
    /// `agent.update` still takes them; the phone just doesn't show them.
    var notHonored: Set<String> = []

    /// Any setting is waiting for the agent to sleep, so the sheet shows the desktop's hint.
    var hasLockedSettings: Bool {
        [name.isLocked(sleeping: sleeping), color.isLocked(sleeping: sleeping), emoji.isLocked(sleeping: sleeping),
         orchestrator.isLocked(sleeping: sleeping), model.isLocked(sleeping: sleeping), runtime.isLocked(sleeping: sleeping),
         access.map { CompanionSetting(value: $0.value, editable: $0.editable).isLocked(sleeping: sleeping) }
            ?? freeAgentMode.isLocked(sleeping: sleeping),
         contextWindow?.isLocked(sleeping: sleeping) ?? false,
         executionPolicy?.sandbox.isLocked(sleeping: sleeping) ?? false,
         executionPolicy?.approvalPolicy.isLocked(sleeping: sleeping) ?? false].contains(true)
    }
    /// The Settings card's Auto-sleep summary.
    var autoSleepSummary: String { idleSleep.value.summary(appMinutes: appIdleMinutes) }
    var orchestratorName: String {
        let id = orchestrator.value ?? resolvedOrchestrator
        return CompanionProviderIdentity.label(id, reported: options.orchestrator(id)?.displayName)
    }
    var modelLabel: String {
        options.models(for: orchestrator.value ?? resolvedOrchestrator, keeping: model.value).first { $0.id == model.value }?.label ?? model.value
    }
    /// Warn before changing CLI when it would drop a saved session, as on the desktop.
    func orchestratorChangeWarning(to id: String, agentName: String) -> String? {
        guard changeStartsNewSession, id != (orchestrator.value ?? resolvedOrchestrator) else { return nil }
        let cli = options.orchestrator(id)?.displayName ?? id
        return "\(agentName) starts a new session on \(cli) the next time it wakes. Its current conversation can't move to another CLI."
    }
    static let lockedHint = "Sleep the agent to change these"

    /// An `agent.update` result has no option lists; keep the ones already on screen.
    func keepingOptions(of previous: CompanionAgentSettings?) -> CompanionAgentSettings {
        guard let previous, options.orchestrators.isEmpty, options.colors.isEmpty else { return self }
        var merged = self
        merged.options = previous.options
        merged.idleSleepMinutes = previous.idleSleepMinutes
        merged.appIdleMinutes = previous.appIdleMinutes
        merged.workspace = workspace ?? previous.workspace
        merged.orchestration = orchestration ?? previous.orchestration
        if merged.notHonored.isEmpty { merged.notHonored = previous.notHonored }
        return merged
    }
}

/// The settings a phone may change, sending only what changed.
nonisolated struct CompanionSettingsChange: Sendable, Equatable {
    enum Clearable: Sendable, Equatable { case set(String), clear }
    var name: String?
    var color: String?
    var emoji: Clearable?
    var orchestrator: String?
    var model: String?
    var contextWindow: Clearable?
    var runtime: String?
    /// Only to desktops that take it (`permissions.freeAgentMode`).
    var freeAgentMode: Bool?
    var access: CompanionPermissionLevel?
    var idleSleep: CompanionIdleSleep?
    /// Only to desktops that take it (`orchestration` v1).
    var orchestration: CompanionOrchestrationChange?
    var sandbox: Clearable?
    var approvalPolicy: Clearable?
    var expectedState: String?
    var executionPolicyEpoch: String?
    var isEmpty: Bool { self == .init() || self == .init(orchestration: .init()) }
}

/// A durable agent to create, as the New agent page sends it.
nonisolated struct CompanionCreateRequest: Sendable, Equatable {
    var project: CompanionProjectTarget
    var name: String
    var color: String
    var orchestrator: String?
    var model: String?
    /// Nil uses the desktop's Default access. False explicitly chooses or keeps a level below Auto.
    var freeAgentMode: Bool? = nil
    var access: CompanionPermissionLevel? = nil
    var useWorktree: Bool?
    var mcpIDs: [String]?
    /// Nil leaves it to the default. Only sent to desktops that take it (`orchestration` v1).
    var orchestrate: Bool? = nil
    var managedSelection: CompanionManagedSelection? = nil
    var contextWindow: CompanionSettingsChange.Clearable? = nil
    /// Local display metadata; never sent to the desktop. Match it against the saved result.
    var contextWindowChoice: CompanionContextWindow.Choice? = nil
    var clientCommandID: String
}

/// The desktop's independently issued settings-read evidence for Codex execution policies.
nonisolated struct CompanionExecutionPolicy: Sendable, Equatable {
    enum Sandbox: String, CaseIterable, Sendable {
        case readOnly = "read-only", workspaceWrite = "workspace-write", fullAccess = "danger-full-access"
    }
    enum ApprovalPolicy: String, CaseIterable, Sendable {
        case untrusted, onRequest = "on-request", never
    }
    var epoch: String
    var expectedState: String
    var provider: String
    var runtime: String
    var cliVersion: String?
    var sandbox: CompanionSetting<Sandbox?>
    var approvalPolicy: CompanionSetting<ApprovalPolicy?>
}

nonisolated struct CompanionExecutionPolicyDrafts: Sendable, Equatable {
    var sandbox: CompanionSettingsChange.Clearable?
    var approvalPolicy: CompanionSettingsChange.Clearable?
    /// A refused submission may stay visible, but another edit must not silently resend it.
    var requiresReview = false
    var isEmpty: Bool { sandbox == nil && approvalPolicy == nil }
    func change(using policy: CompanionExecutionPolicy) -> CompanionSettingsChange {
        guard !isEmpty else { return .init() }
        return .init(sandbox: sandbox, approvalPolicy: approvalPolicy, expectedState: policy.expectedState, executionPolicyEpoch: policy.epoch)
    }
    func needsConfirmation(using policy: CompanionExecutionPolicy) -> Bool {
        if requiresReview && !isEmpty { return true }
        if case .set("danger-full-access")? = sandbox, policy.sandbox.value != .fullAccess { return true }
        if case .set("never")? = approvalPolicy, policy.approvalPolicy.value != .never { return true }
        if case .clear? = sandbox, policy.sandbox.value != nil { return true }
        if case .clear? = approvalPolicy, policy.approvalPolicy.value != nil { return true }
        return false
    }
    func resetWarning(using policy: CompanionExecutionPolicy) -> String? {
        guard (sandbox == .clear && policy.sandbox.value != nil) ||
              (approvalPolicy == .clear && policy.approvalPolicy.value != nil) else { return nil }
        return "Default removes the saved override and follows desktop defaults, which may be broader than the current value, up to full access."
    }
    func sandboxValue(current: CompanionExecutionPolicy.Sandbox?) -> CompanionExecutionPolicy.Sandbox? {
        guard let sandbox else { return current }
        if case .set(let value) = sandbox { return .init(rawValue: value) }
        return nil
    }
    func approvalValue(current: CompanionExecutionPolicy.ApprovalPolicy?) -> CompanionExecutionPolicy.ApprovalPolicy? {
        guard let approvalPolicy else { return current }
        if case .set(let value) = approvalPolicy { return .init(rawValue: value) }
        return nil
    }
}

extension CompanionExecutionPolicy.Sandbox {
    var label: String {
        switch self { case .readOnly: "Read only"; case .workspaceWrite: "Workspace write"; case .fullAccess: "Full filesystem access" }
    }
}
extension CompanionExecutionPolicy.ApprovalPolicy {
    var label: String {
        switch self { case .untrusted: "Ask before commands"; case .onRequest: "Ask when needed"; case .never: "Never ask" }
    }
}

/// The agent's record exists; its worktree is still being made while `isCreating`.
nonisolated struct CompanionCreateReceipt: Sendable, Equatable {
    var target: CompanionTarget
    var isCreating: Bool
    var contextWindow: CompanionCreatedContext? = nil
}

/// Receipt evidence is saved intent, not proof of the next runtime's effective size.
nonisolated struct CompanionCreatedContext: Sendable, Equatable {
    var savedDesired: String?
    var savedLabel: String
    var launchRequested: String?
    var runtimeEffectiveTokens: Int?
    var activation: String
}

/// Agent names become a folder and a git branch when the agent gets its own worktree, so the phone checks
/// them as the desktop does (`agent-name.ts`).
enum CompanionAgentName {
    static let maxLength = 64

    /// Why `value` can't be an agent folder or branch name, as a sentence for the person, or nil when it can.
    static func problem(_ value: String) -> String? {
        guard !value.isEmpty else { return "Enter a name for the agent." }
        if value.count > maxLength { return "Keep the agent name to \(maxLength) characters or fewer." }
        if value.hasPrefix("-") || value.hasPrefix(".") { return "Start the agent name with a letter, digit or _." }
        if value.contains("..") { return "Remove the \"..\" from the agent name." }
        let allowed = value.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") }
        guard allowed else { return "Use only letters, digits, - and _ in the agent name." }
        if value.wholeMatch(of: /(?i)(con|prn|aux|nul|com[0-9]|lpt[0-9])/) != nil {
            return "\"\(value)\" is reserved on Windows, so choose another agent name."
        }
        return nil
    }

    /// An `adjective-animal` name, from the desktop's lists.
    static func random() -> String { "\(adjectives.randomElement()!)-\(animals.randomElement()!)" }

    private static let adjectives = [
        "swift", "brave", "calm", "bold", "keen", "wise", "fair", "true", "warm", "cool",
        "wild", "free", "glad", "kind", "sure", "rich", "deep", "soft", "loud", "bright",
        "quick", "sharp", "proud", "steady", "gentle", "clever", "mighty", "nimble", "vivid", "noble",
        "jolly", "merry", "lucky", "plucky", "witty", "crafty", "daring", "hardy", "lively", "snappy",
        "cosmic", "lunar", "solar", "rustic", "golden", "silver", "copper", "crimson", "azure", "amber",
        "silent", "patient", "earnest", "curious", "fearless", "graceful", "honest", "humble", "playful", "faithful",
        "radiant", "serene", "gallant", "valiant", "spirited", "steadfast", "cheerful", "bubbly", "dapper", "zesty",
        "fluffy", "fuzzy", "peppy", "perky", "chirpy", "bouncy", "gritty", "scrappy", "zippy", "snazzy",
        "stellar", "epic", "prime", "ultra", "mega", "hyper", "turbo", "super", "grand", "royal",
        "ancient", "mystic", "arctic", "tropic", "alpine", "coastal", "desert", "forest", "meadow", "summit",
    ]
    private static let animals = [
        "leopard", "falcon", "otter", "panda", "wolf", "eagle", "fox", "hawk", "bear", "lynx",
        "tiger", "raven", "crane", "whale", "cobra", "bison", "heron", "koala", "moose", "viper",
        "badger", "beaver", "bobcat", "condor", "coyote", "dolphin", "ferret", "gazelle", "iguana", "jackal",
        "marten", "osprey", "parrot", "pelican", "python", "rabbit", "salmon", "toucan", "walrus", "wombat",
        "alpaca", "cheetah", "corgi", "dingo", "ermine", "finch", "gecko", "hippo", "ibis", "jaguar",
        "lemur", "mantis", "newt", "ocelot", "puffin", "quail", "robin", "sloth", "stoat", "swift",
        "tapir", "urchin", "vulture", "weasel", "xerus", "yak", "zebra", "ant", "bee", "crow",
        "dove", "elk", "frog", "goat", "hare", "kiwi", "lark", "moth", "owl", "ram",
        "seal", "toad", "wasp", "wren", "crab", "deer", "duck", "gull", "mink", "mole",
        "pika", "slug", "snail", "squid", "stork", "trout", "boar", "camel", "egret", "llama",
    ]
}

/// What to tell the person when the desktop refuses `agent.create` or `agent.update`. Branches on `code`; the
/// desktop's `message` is a sentence only for the refusals it explains (invalid names, create conflicts, running).
enum CompanionAgentCommandError {
    static func message(code: String, message: String?) -> String? {
        let detail = message.flatMap { $0.isEmpty || $0 == code ? nil : $0 }
        switch code {
        case "agent_running": return detail ?? CompanionAgentSettings.lockedHint
        case "stale_state": return "The agent or its settings changed. Refresh before trying again."
        case "execution_policy_stale": return "The execution policy or this edit changed. Read the current desktop settings before saving again."
        case "session_capture_failed": return "The desktop could not save the previous session. Check the agent on the desktop before changing providers."
        case "resume_unverified", "resume_failed": return "Resume could not be verified. No fresh session was started."
        case "managed_required": return "Turn on Clubhouse managed to create from a template or Blank."
        case "invalid_managed_selection": return "Choose one template or Blank for this agent."
        case "managed_options_conflict": return "The desktop sets workspace, tools and Access for managed agents. Choose a template or Blank again."
        case "template_not_found": return "That template is no longer available. Choose Blank or reopen this sheet to load the latest templates."
        case "managed_agent": return "This setup is managed on the desktop. Change it there."
        case "provider_change_requires_preview": return CompanionProviderReason.message(code)
        case "create_refused": return detail ?? "The desktop couldn't create this agent."
        case "invalid_name": return detail ?? "Choose a different agent name."
        case "invalid_folder_name": return detail ?? "Choose a different folder name."
        case "invalid_branch_name": return detail ?? "Choose a different branch name."
        case "invalid_color": return detail ?? "Choose one of the colours offered."
        case "invalid_context_window": return "That context setting is no longer available for this model. Choose one offered by the desktop or reset to Default."
        case "free_agent_mode_not_allowed": return "Free Agent Mode can only be changed on the desktop."
        case "free_agent_mode_unavailable": return CompanionFreeAgentMode.unsupported
        case "access_unavailable": return detail ?? "That Access level isn't available for this CLI and runtime. Choose one offered by the desktop."
        case "agent_creating": return "This agent is still being set up. Try again when it's ready."
        case "orchestrator_unavailable": return "That CLI isn't enabled for this project on the desktop."
        case "runtime_unavailable": return "Chat isn't available for this agent's CLI."
        case "not_git_repo": return "This project isn't a git repository, so the agent can't have its own worktree."
        case "unknown_mcp": return "One of those MCP servers is no longer in the project's catalog."
        case "agent_not_found": return "This agent is no longer on the desktop."
        case "project_not_found": return "This project is no longer on the desktop."
        case "helper_request_not_found": return "This request was already answered, or what it would change has changed. Check Needs you again."
        case "project_pinned": return "Unpin this project before marking it inactive."
        case "project_state_unavailable": return "Your desktop is still setting up shared pins. Try again in a moment."
        case "finished_quick_agents_unavailable": return "Your desktop is still setting up its finished list. Try again in a moment."
        case "worktree_options_require_worktree": return "A folder or branch name needs the agent to have its own worktree."
        case "agent_already_running": return "This agent is already running."
        // Field checks ("maxHelpers must be…") are for developers; only a sentence is shown.
        case "invalid_orchestration": return detail.flatMap { $0.first?.isUppercase == true ? $0 : nil } ?? "The desktop couldn't accept these orchestration settings."
        case "orchestration_has_helpers": return "This agent has helpers running, maybe in other projects. Turn orchestration off on the desktop to keep or dispose of them."
        case "mcp_off": return detail ?? CompanionOrchestration.mcpRequiredHelp
        // The Dispatcher (`dispatcher` v1).
        // The desktop's sentence starts with the model id ("opus isn't a model this CLI lists."), so it isn't shown as is.
        case "invalid_model": return "That model isn't one this CLI lists. Choose another."
        case "dispatcher_off": return "The Dispatcher is turned off on the desktop. Turn it on first."
        case "dispatcher_locked": return "The desktop doesn't let you change this for the Dispatcher."
        case "dispatcher_flag_off": return detail ?? CompanionDispatcher.flagOffNote
        case "dispatcher_layout_off": return detail ?? CompanionDispatcher.layoutOffNote
        // Settings > Dispatcher (`dispatcher.settings` v1). Its sentences start with the value sent ("turbo isn't a Behavior."),
        // which the phone only offers from the desktop's own lists, so they aren't shown as is.
        case "invalid_behavior": return "That Behavior isn't one the desktop offers. Choose Light, Standard or Thorough."
        case "invalid_personality": return "The desktop couldn't use that personality. Choose a preset, or keep your own text shorter."
        case "invalid_models": return "The desktop couldn't read that model choice. Updating Clubhouse may help."
        case "models_refused": return detail ?? "The desktop didn't accept that model choice. Choose another."
        case "clear_failed": return detail ?? "The desktop couldn't clear the Dispatcher's chat. Check it on the desktop."
        // Chat commands (`docs/mobile-control-v1.md` → Commands).
        case "session_mismatch": return "This conversation moved to a new session. Refresh it and try again."
        case "not_chat": return "This agent isn't running in chat. Start it first."
        case "pending_request_not_found": return "This request was already answered or has expired."
        case "revert_in_progress": return "The desktop is restoring an earlier point in this conversation. Try again when it finishes."
        case "queue_removal_not_supported": return "This agent's queue can't be changed from your phone."
        case "images_not_supported": return CompanionAttachmentError.imagesNotSupported.errorDescription
        case "attachment_unavailable": return CompanionAttachmentError.attachmentUnavailable.errorDescription
        // Helper requests: the desktop's sentence when it sends one.
        case "helper_start_blocked": return detail ?? "Wake the orchestrator, then approve again."
        case "helper_start_refused": return detail ?? "The desktop couldn't start this helper."
        case "helper_check_failed": return detail ?? "The desktop couldn't check this helper. Decline, or check it again on the desktop."
        case "helper_work_at_risk": return detail ?? "This helper has work that disposing would lose. Dispose anyway to delete it."
        case "helper_work_changed": return detail ?? "What disposing would lose has changed. Review it and confirm again."
        case "helper_dispose_failed": return detail ?? "The desktop couldn't dispose this helper. Check it on the desktop."
        // Any command.
        case "invalid_command": return detail ?? "The desktop couldn't read this command. Updating Clubhouse may help."
        case "unsupported_version": return "This phone and your desktop speak different versions. Update Clubhouse on both."
        case "epoch_mismatch": return "The desktop restarted. Refresh and try again."
        case "command_conflict": return "The desktop already has a different command with this id. Refresh and try again."
        case "command_capacity": return "The desktop is busy. Try again in a moment."
        case "client_certificate_required": return "Pair this desktop again to control it from your phone."
        case "authorization_revoked": return "This phone's access to the desktop changed. Pair again to continue."
        case "command_failed": return "The desktop hit an error running this command. It may have partly run. Refresh to check."
        case "start_cancelled": return "The agent was stopped while it started. Refresh to check whether it's running."
        default:
            if code.hasPrefix("invalid_") { return detail ?? "The desktop couldn't accept these settings." }
            return CompanionChatControlError.message(code: code)
        }
    }
}
