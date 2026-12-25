import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

// The desktop composer's level, model and effort pills (`Composer.tsx` `LevelPill`, `ModelPill`, `EffortPill`), from the
// chat snapshot's `chatControls` and the session's own events. See `docs/mobile-control-v1.md` → Chat controls.

/// Clubhouse's five-level permission ladder, lowest first. Each driver maps these to its own modes (`levelNames`).
nonisolated enum CompanionPermissionLevel: String, CaseIterable, Sendable, Comparable {
    case plan, ask, autoEdit = "auto_edit", auto, fullAccess = "full_access"

    /// The desktop's `PERMISSION_LEVEL_LABELS`.
    var label: String {
        switch self {
        case .plan: "Plan"
        case .ask: "Ask first"
        case .autoEdit: "Auto-accept edits"
        case .auto: "Auto"
        case .fullAccess: "Full access"
        }
    }
    /// The desktop's `LEVEL_DESCRIPTIONS`.
    var detail: String {
        switch self {
        case .plan: "Reads and plans, changes nothing"
        case .ask: "Asks before edits and commands"
        case .autoEdit: "Edits files, asks before commands"
        case .auto: "Decides what needs approval"
        case .fullAccess: "No prompts"
        }
    }
    var symbol: String {
        switch self {
        case .plan: "list.bullet.clipboard"
        case .ask: "hand.raised"
        case .autoEdit: "pencil"
        case .auto: "sparkles"
        case .fullAccess: "exclamationmark.shield"
        }
    }
    /// Auto and Full access stop asking first, so the phone confirms a move up to them.
    func needsConfirmation(from current: Self) -> Bool { self > current && self >= .auto }

    private var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

extension CompanionAgent {
    var liveAccess: CompanionPermissionLevel? {
        guard isRunning, isSleepingOnDesktop != true else { return nil }
        return chatControls?.level ?? session?.level.flatMap(CompanionPermissionLevel.init(rawValue:))
    }
    /// Only chat uses the live level. Catalog rows use the saved launch level.
    var displayedChatAccess: CompanionPermissionLevel? { liveAccess ?? access }

    func modelDifference(from settings: CompanionAgentSettings?) -> CompanionModelDifference? {
        guard isRunning, isSleepingOnDesktop != true, let settings, !settings.sleeping,
              !settings.notHonored.contains("model"), orchestrator == settings.resolvedOrchestrator else { return nil }
        let sessionLabel = settings.options.models(for: settings.resolvedOrchestrator)
            .first { $0.id == chatControls?.model }?.label
        return chatControls?.modelDifference(savedModel: settings.model.value, savedLabel: settings.modelLabel, sessionLabel: sessionLabel)
    }
}

nonisolated struct CompanionModelDifference: Sendable, Equatable {
    var sessionLabel: String
    var savedLabel: String
}

/// When a model or effort change takes effect (`ChatCapabilities.modelSwitch` / `effortSwitch`).
nonisolated enum CompanionSwitchTiming: String, Sendable {
    case live, perTurn = "per_turn", restart, none
    init(wire: String?) { self = wire.flatMap(Self.init(rawValue:)) ?? .none }
    fileprivate var phrase: String? {
        switch self {
        case .perTurn: "from the next message"
        case .restart: "the next time the agent starts"
        case .live, .none: nil
        }
    }
}

/// A model the session can switch to (`ChatModelOption`).
nonisolated struct CompanionChatModel: Identifiable, Sendable, Equatable {
    var id: String
    var label: String
    var description: String?
    var costHint: String?
}

/// What to send as the effort with `chat.setModel`.
typealias CompanionEffortChoice = AnnexCommand.Effort

/// Read-only context facts reported by the live session, separate from the saved launch setting and phone history.
nonisolated struct CompanionChatContext: Sendable, Equatable {
    var effectiveTokens: Int?
    var compactAtTokens: Int?
    var reservedTokens: Int?
    var note: String?

    var detailLines: [String] {
        [effectiveTokens.map { "Effective context: \($0.formatted()) tokens" },
         compactAtTokens.map { "Auto-compaction at: \($0.formatted()) tokens" },
         reservedTokens.map { "Reserved: \($0.formatted()) tokens" }].compactMap { $0 }
    }

    var summary: String { detailLines.joined(separator: " · ") }
}

/// A live session's model, effort and level, and what the phone may switch them to.
nonisolated struct CompanionChatControls: Sendable, Equatable {
    var model: String?
    /// The model this run started with, folded as the desktop folds it.
    var startModel: String?
    /// The run's start is known but not its model yet: the next model reported is the one it started with.
    /// False once the phone may have missed an event, so a later model is never taken for the first.
    var awaitingStartModel = false
    /// The session runs the provider's default model and hasn't named it yet ("Default model").
    var modelUnknown = false
    var effort: String?
    /// `effort` is the level the provider picked, not one chosen in the session.
    var effortIsDefault = false
    /// False until the session reports its effort: the effort chip waits rather than flashing "Default effort".
    var effortReported = false
    var level: CompanionPermissionLevel?
    var models: [CompanionChatModel] = []
    /// The current model's efforts.
    var efforts: [String] = []
    /// The provider's own name for each level, shown under Clubhouse's.
    var levelNames: [CompanionPermissionLevel: String] = [:]
    var liveLevels: [CompanionPermissionLevel] = []
    var modelSwitch: CompanionSwitchTiming = .none
    var effortSwitch: CompanionSwitchTiming = .none
    var effortDefault = false
    /// The model changed from the phone and the new model's efforts haven't arrived (`session_info.efforts`) yet.
    var awaitingEfforts = false
    var context: CompanionChatContext?

    /// A null level reads as Ask first, as on the desktop.
    var currentLevel: CompanionPermissionLevel { level ?? .ask }
    /// The current level plus the live ones, in ladder order. The current level stays listed even if it can't be re-entered.
    var levels: [CompanionPermissionLevel] {
        CompanionPermissionLevel.allCases.filter { $0 == currentLevel || liveLevels.contains($0) }
    }
    var canChangeLevel: Bool { levels.contains { $0 != currentLevel } }

    var showsModelMenu: Bool { !models.isEmpty && modelSwitch != .none }
    /// The efforts to offer: none while a new model's list is on its way.
    var offeredEfforts: [String] { awaitingEfforts ? [] : efforts }
    var showsEffortMenu: Bool { !offeredEfforts.isEmpty && effortSwitch != .none && model != nil }
    /// Hidden until the session reports its effort, and when the model has none.
    var showsEffortChip: Bool { effortReported && !awaitingEfforts && (!efforts.isEmpty || effort != nil) }

    /// The model chip: its listed name, the id, or "Default model" while the provider hasn't named it. Nil hides the chip.
    var modelLabel: String? {
        if let model { return models.first { CompanionRawPath.sameUTF8($0.id, model) }?.label ?? model }
        return modelUnknown ? "Default model" : nil
    }

    /// Match the desktop's sessionModelLine, retaining proven catalog differences for saved edits and older desktops.
    func modelDifference(savedModel: String?, savedLabel: String? = nil, sessionLabel: String? = nil) -> CompanionModelDifference? {
        guard let model, !model.isEmpty, model != savedModel else { return nil }
        let session = models.first { $0.id == model }
        let saved = models.first { $0.id == savedModel }
        let movedFromStart = startModel.map { !$0.isEmpty && $0 != model } ?? false
        let catalogDifference = model != savedModel && model != "default" && savedModel != "default"
            && session != nil && saved != nil
        guard movedFromStart || catalogDifference else { return nil }
        let sessionLabel = session?.label ?? sessionLabel ?? model
        let savedID = savedModel.flatMap { !$0.isEmpty && $0 != "default" ? $0 : nil }
        let nextLabel = savedID.map { saved?.label ?? savedLabel ?? $0 } ?? "Default model"
        // nowAndNextStart omits the next-start line when both display labels name the same model.
        guard sessionLabel != nextLabel else { return nil }
        return .init(sessionLabel: sessionLabel, savedLabel: nextLabel)
    }
    /// "High effort", "High effort (default)" or "Default effort".
    var effortLabel: String {
        guard let effort else { return "Default effort" }
        return "\(Self.effortWord(effort)) effort\(effortIsDefault ? " (default)" : "")"
    }
    /// The "Default" row is checked while the provider's default applies.
    var isOnDefaultEffort: Bool { effort == nil || effortIsDefault }
    /// The checked effort: none while on the default and a Default row is offered, else the level that applies.
    var chosenEffort: String? { isOnDefaultEffort && effortDefault ? nil : effort }
    /// Switching model keeps a chosen effort the list still offers; a default one follows the new model's default.
    var keptEffort: CompanionEffortChoice? {
        guard let effort, !effortIsDefault, efforts.contains(where: { CompanionRawPath.sameUTF8($0, effort) }) else { return nil }
        return .set(effort)
    }
    /// "Applies from the next message.", as under the desktop's menus. Nil when changes apply at once.
    var switchNote: String? { Self.switchNote(model: modelSwitch, effort: effortSwitch) }

    /// Sentence case, as the desktop's `effortWord`: "xhigh" is "Extra high"; others are capitalised.
    static func effortWord(_ effort: String) -> String {
        if effort == "xhigh" { return "Extra high" }
        return effort.prefix(1).uppercased() + effort.dropFirst()
    }

    /// The desktop's `switchNote` (`shared/chat/capabilities.ts`): one sentence when both apply alike.
    static func switchNote(model: CompanionSwitchTiming, effort: CompanionSwitchTiming) -> String? {
        let modelPhrase = model.phrase, effortPhrase = effort.phrase
        if model == effort || effort == .none { return modelPhrase.map { "Applies \($0)." } }
        if model == .none { return effortPhrase.map { "Effort applies \($0)." } }
        guard modelPhrase != nil || effortPhrase != nil else { return nil }
        let parts = [modelPhrase.map { "Model changes apply \($0)" } ?? "Model changes apply now",
                     effortPhrase.map { "effort changes \($0)" } ?? "effort changes now"]
        return parts.joined(separator: "; ") + "."
    }
}

nonisolated extension CompanionChatModel: Hashable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        CompanionRawPath.sameUTF8(lhs.id, rhs.id)
            && lhs.label == rhs.label
            && lhs.description == rhs.description
            && lhs.costHint == rhs.costHint
    }

    func hash(into hasher: inout Hasher) {
        CompanionRawPath.hashUTF8(id, into: &hasher)
        hasher.combine(label)
        hasher.combine(description)
        hasher.combine(costHint)
    }
}

nonisolated extension CompanionChatControls {
    static func == (lhs: Self, rhs: Self) -> Bool {
        CompanionRawPath.sameUTF8(lhs.model, rhs.model)
            && CompanionRawPath.sameUTF8(lhs.startModel, rhs.startModel)
            && lhs.awaitingStartModel == rhs.awaitingStartModel
            && lhs.modelUnknown == rhs.modelUnknown
            && CompanionRawPath.sameUTF8(lhs.effort, rhs.effort)
            && lhs.effortIsDefault == rhs.effortIsDefault
            && lhs.effortReported == rhs.effortReported
            && lhs.level == rhs.level
            && lhs.models == rhs.models
            && CompanionRawPath.sameUTF8(lhs.efforts, rhs.efforts)
            && lhs.levelNames == rhs.levelNames
            && lhs.liveLevels == rhs.liveLevels
            && lhs.modelSwitch == rhs.modelSwitch
            && lhs.effortSwitch == rhs.effortSwitch
            && lhs.effortDefault == rhs.effortDefault
            && lhs.awaitingEfforts == rhs.awaitingEfforts
            && lhs.context == rhs.context
    }
}

/// What to tell the person when the desktop refuses a chat control or a permission command. Branches on `code`.
enum CompanionChatControlError {
    static func message(code: String) -> String? {
        switch code {
        case "model_switch_not_supported": "This agent can't change model mid-session."
        case "unknown_model": "That model isn't offered for this session any more."
        case "effort_switch_not_supported": "This agent can't change effort mid-session."
        case "effort_default_not_supported": "This agent can't go back to the default effort."
        case "unknown_effort": "That effort isn't offered for this model."
        case "level_not_live": "This agent can't switch to that permission level mid-session."
        case "level_switch_not_supported": "This agent can't change permission level mid-session."
        case "persistent_approval_not_supported": "Choose this on your computer. It doesn't take lasting approvals from a device."
        default: nil
        }
    }
}
