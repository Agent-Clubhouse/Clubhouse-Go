import Foundation

nonisolated public struct AnnexCommand: Sendable, Equatable {
    public enum Delivery: String, Sendable { case auto, prompt, steer, queued }
    public enum Kind: Sendable, Equatable {
        /// `attachmentIDs` name images uploaded with `AnnexTransporting.upload`; `text` may then be empty.
        case send(agentID: String, sessionID: String, text: String, delivery: Delivery = .auto, attachmentIDs: [String] = [])
        case interrupt(agentID: String, sessionID: String)
        case removeQueued(agentID: String, sessionID: String, messageIDs: [String])
        case permission(agentID: String, sessionID: String, requestID: String, optionID: String, reviewedDigest: String? = nil)
        case question(agentID: String, sessionID: String, requestID: String, answers: [String: AnnexJSON])
        case start(agentID: String, message: String? = nil, resume: Bool? = nil, expectedProvider: String? = nil, expectedSessionID: String? = nil)
        case stop(agentID: String, waitForStopped: Bool? = nil)
        /// providerControl v1. Callers must gate these on the advertised capability.
        case providerPreview(agentID: String, provider: String)
        case providerChange(agentID: String, provider: String, expectedState: String)
        /// Separately negotiated opt-in; model/effort omissions remain omissions.
        case providerPreviewV2(agentID: String, provider: String, selection: AnnexProviderSelectionV2)
        case providerChangeV2(agentID: String, provider: String, selection: AnnexProviderSelectionV2, expectedState: String)
        case providerStartV2(agentID: String, expected: AnnexProviderNextWakeV2, expectedState: String)
        case spawn(projectID: String, prompt: String, model: String? = nil, orchestrator: String? = nil, contractVersion: Int? = nil, access: String? = nil, parentAgentID: String? = nil)
        case create(AnnexAgentCreate)
        case groupCreate(AnnexGroupCreate)
        case handoff(agentID: String, intent: AnnexHandoffIntent)
        case update(AnnexAgentUpdate)
        /// The desktop owns project pins and inactive marks when it offers `projectState`.
        case setProjectPinned(projectID: String, pinned: Bool)
        case setProjectInactive(projectID: String, inactive: Bool)
        /// The desktop owns "Finished, waiting on you" when it offers `finishedQuickAgents`.
        case dismissFinishedQuick(projectID: String, agentID: String)
        case clearFinishedQuick(projectID: String)
        /// A helper start or dispose an orchestrator asked the user to decide. `force` is the desktop's "Dispose anyway".
        case helperApprove(requestID: String, force: Bool = false)
        case helperDecline(requestID: String)
        /// The composer's model and effort menus. `effort` nil leaves it out: the desktop keeps a chosen effort the new model offers.
        case setModel(agentID: String, sessionID: String, model: String, effort: Effort? = nil)
        /// The composer's permission level menu: `plan`, `ask`, `auto_edit`, `auto` or `full_access`.
        case setLevel(agentID: String, sessionID: String, level: String)
        /// Turns the desktop's app-wide Dispatcher on or off (`dispatcher` v1). Turning it on needs the experimental flag.
        case setDispatcherEnabled(Bool)
        case updateHelperRouting(AnnexHelperRoutingUpdate)
        /// Settings > Dispatcher (`dispatcher.settings` v1). The two resets carry the confirmation the settings route gave
        /// for that action, and are never retried with a new one: the person confirms again.
        case updateDispatcher(AnnexDispatcherUpdate)
        case setDispatcherModels(AnnexDispatcherModels)
        case clearDispatcherChat(expectedState: String)
        case forgetDispatcherEverything(expectedState: String)
        /// Answers a Clubhouse grant request (`grantRequests` v1): an Ask-first call or an agent's `request_grant` ask.
        case answerGrant(requestID: String, answer: GrantAnswer, updateMode: AnnexUpdateMode? = nil)
        case requestAppUpdate
        case checkAppUpdate
        case cancelAppUpdate(requestID: String)
    }
    /// What `grant.answer` takes. Offer only those the request's `answers` list.
    public enum GrantAnswer: String, Sendable, Equatable, CaseIterable {
        case allowOnce = "allow_once", allowLasting = "allow_lasting", decline
    }
    /// A reasoning effort to switch to, or the provider's default (sent as `null`; needs `effortDefault`).
    public enum Effort: Sendable, Equatable {
        case set(String), providerDefault
    }
    public let createdAt: Date
    public let commandID: String
    public let epoch: String
    public let kind: Kind
    public init(commandID: String = UUID().uuidString, epoch: String, kind: Kind) {
        self.createdAt = Date()
        self.commandID = commandID; self.epoch = epoch; self.kind = kind
    }
    /// Images named by a `chat.send`.
    public var attachmentCount: Int {
        if case .send(_, _, _, _, let ids) = kind { ids.count } else { 0 }
    }
    /// The command's `agentId`, as sent: a bare id or an `agentId@machine` address. Nil when it names no agent.
    public var agentReference: String? {
        switch kind {
        case .send(let agent, _, _, _, _), .interrupt(let agent, _), .removeQueued(let agent, _, _), .permission(let agent, _, _, _, _),
             .question(let agent, _, _, _), .start(let agent, _, _, _, _), .stop(let agent, _), .providerPreview(let agent, _),
             .providerChange(let agent, _, _), .providerPreviewV2(let agent, _, _),
             .providerChangeV2(let agent, _, _, _), .providerStartV2(let agent, _, _), .setModel(let agent, _, _, _), .setLevel(let agent, _, _), .dismissFinishedQuick(_, let agent):
            agent
        case .handoff(let agent, _): agent
        case .update(let update): update.agentID
        case .spawn, .create, .groupCreate, .setProjectPinned, .setProjectInactive, .clearFinishedQuick, .helperApprove, .helperDecline,
             .setDispatcherEnabled, .updateHelperRouting, .updateDispatcher, .setDispatcherModels, .clearDispatcherChat, .forgetDispatcherEverything,
             .answerGrant, .requestAppUpdate, .checkAppUpdate, .cancelAppUpdate:
            nil
        }
    }
    public var type: String {
        switch kind {
        case .send: "chat.send"
        case .interrupt: "chat.interrupt"
        case .removeQueued: "chat.queue.remove"
        case .permission: "chat.permission"
        case .question: "chat.question"
        case .start, .providerStartV2: "agent.start"
        case .stop: "agent.stop"
        case .providerPreview, .providerPreviewV2: "agent.providerPreview"
        case .providerChange, .providerChangeV2: "agent.providerChange"
        case .spawn: "agent.spawn"
        case .create: "agent.create"
        case .groupCreate: "group.create"
        case .handoff(_, let intent): intent.commandType
        case .update: "agent.update"
        case .setModel: "chat.setModel"
        case .setLevel: "chat.setLevel"
        case .helperApprove: "helper.approve"
        case .helperDecline: "helper.decline"
        case .setProjectPinned: "project.setPinned"
        case .setProjectInactive: "project.setInactive"
        case .dismissFinishedQuick: "quick.dismiss"
        case .clearFinishedQuick: "quick.clear"
        case .setDispatcherEnabled: "dispatcher.setEnabled"
        case .updateHelperRouting: "helperRouting.update"
        case .updateDispatcher: "dispatcher.update"
        case .setDispatcherModels: "dispatcher.setModels"
        case .clearDispatcherChat: "dispatcher.clearChat"
        case .forgetDispatcherEverything: "dispatcher.forgetEverything"
        case .answerGrant: "grant.answer"
        case .requestAppUpdate: "app.update.request"
        case .checkAppUpdate: "app.update.check"
        case .cancelAppUpdate: "app.update.cancel"
        }
    }
    /// The desktop's permission ladder, lowest first. `chat.setLevel` refuses anything else.
    public static let permissionLevels = ["plan", "ask", "auto_edit", "auto", "full_access"]
    public func encoded() throws -> Data {
        guard !commandID.isEmpty, commandID.count <= 128, !epoch.isEmpty, epoch.count <= 128 else {
            throw AnnexTransportError.malformedResponse
        }
        var v: [String: AnnexJSON] = ["version": .integer(1), "commandId": .string(commandID), "epoch": .string(epoch), "type": .string(type)]
        func target(_ agent: String, _ session: String? = nil) {
            v["agentId"] = .string(agent)
            if let session { v["sessionId"] = .string(session) }
        }
        switch kind {
        case .send(let agent, let session, let text, let delivery, let attachments):
            target(agent, session); v["text"] = .string(text); v["delivery"] = .string(delivery.rawValue)
            // Part of the desktop's idempotency fingerprint: a retry repeats the same ids in the same order.
            if !attachments.isEmpty {
                guard attachments.count <= AnnexCapabilities.Attachments.maximumCount, Set(attachments).count == attachments.count,
                      attachments.allSatisfy({ !$0.isEmpty && $0.count <= 128 }) else { throw AnnexTransportError.malformedResponse }
                v["attachmentIds"] = .array(attachments.map(AnnexJSON.string))
            }
        case .interrupt(let agent, let session): target(agent, session)
        case .removeQueued(let agent, let session, let ids):
            target(agent, session); v["messageIds"] = .array(ids.map(AnnexJSON.string))
        case .permission(let agent, let session, let request, let option, let reviewedDigest):
            target(agent, session); v["requestId"] = .string(request); v["optionId"] = .string(option)
            if let reviewedDigest {
                guard AnnexFullEvent.isDigest(reviewedDigest) else { throw AnnexTransportError.malformedResponse }
                v["reviewedDigest"] = .string(reviewedDigest)
            }
        case .question(let agent, let session, let request, let answers):
            target(agent, session); v["requestId"] = .string(request); v["answers"] = .object(answers)
        case .start(let agent, let message, let resume, let provider, let session):
            if let provider { guard !provider.isEmpty, provider.count <= 256 else { throw AnnexTransportError.malformedResponse }; v["expectedProvider"] = .string(provider) }
            if let session {
                guard provider != nil, resume == true, !session.isEmpty, session.count <= 256 else { throw AnnexTransportError.malformedResponse }
                v["expectedSessionId"] = .string(session)
            }
            // A strict resume cannot silently become a fresh start.
            guard provider == nil || resume != true || session != nil else { throw AnnexTransportError.malformedResponse }
            target(agent); if let message { v["message"] = .string(message) }; if let resume { v["resume"] = .bool(resume) }
        case .stop(let agent, let wait):
            target(agent); if let wait { v["waitForStopped"] = .bool(wait) }
        case .providerPreview(let agent, let provider):
            guard !provider.isEmpty, provider.count <= 256 else { throw AnnexTransportError.malformedResponse }
            target(agent); v["provider"] = .string(provider)
        case .providerChange(let agent, let provider, let expectedState):
            guard !provider.isEmpty, provider.count <= 256, !expectedState.isEmpty, expectedState.count <= 256 else { throw AnnexTransportError.malformedResponse }
            target(agent); v["provider"] = .string(provider); v["expectedState"] = .string(expectedState)
        case .providerPreviewV2(let agent, let provider, let selection):
            guard !provider.isEmpty, provider.count <= 256 else { throw AnnexTransportError.malformedResponse }
            target(agent); v["provider"] = .string(provider)
            v.merge(try selection.fields) { _, new in new }
        case .providerChangeV2(let agent, let provider, let selection, let expectedState):
            guard !provider.isEmpty, provider.count <= 256, !expectedState.isEmpty, expectedState.count <= 256 else { throw AnnexTransportError.malformedResponse }
            target(agent); v["provider"] = .string(provider); v["expectedState"] = .string(expectedState)
            v.merge(try selection.fields) { _, new in new }
        case .providerStartV2(let agent, let expected, let expectedState):
            guard !expectedState.isEmpty, expectedState.count <= 256 else { throw AnnexTransportError.malformedResponse }
            target(agent); v["contractVersion"] = .integer(2); v["resume"] = .bool(false)
            v["expectedProvider"] = .string(expected.provider); v["expectedNextWake"] = try expected.json
            v["expectedState"] = .string(expectedState)
        case .spawn(let project, let prompt, let model, let orchestrator, let version, let access, let parent):
            guard version == nil || version == 2,
                  (access == nil && parent == nil) || version == 2 else { throw AnnexTransportError.malformedResponse }
            if let access {
                guard Self.permissionLevels.contains(access) else { throw AnnexTransportError.malformedResponse }
                v["access"] = .string(access)
            }
            if let parent {
                guard !parent.isEmpty, parent.count <= 256 else { throw AnnexTransportError.malformedResponse }
                v["parentAgentId"] = .string(parent)
            }
            if let version { v["contractVersion"] = .integer(Int64(version)) }
            v["projectId"] = .string(project); v["prompt"] = .string(prompt)
            if let model { v["model"] = .string(model) }; if let orchestrator { v["orchestrator"] = .string(orchestrator) }
        case .create(let create):
            if !create.isManaged, let access = create.access, !Self.permissionLevels.contains(access) { throw AnnexTransportError.malformedResponse }
            v.merge(create.fields) { _, new in new }
        case .groupCreate(let create): v.merge(try create.fields) { _, new in new }
        case .handoff(let agent, let intent):
            guard AnnexHandoffIntent.text(agent, max: 128) else { throw AnnexTransportError.malformedResponse }
            target(agent); v.merge(try intent.fields) { _, new in new }
        case .update(let update):
            if update.sandbox != nil || update.approvalPolicy != nil {
                guard let state = update.expectedState, state.utf8.count == 48,
                      state.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                    throw AnnexTransportError.malformedResponse
                }
                if case .set(let value)? = update.sandbox,
                   !["read-only", "workspace-write", "danger-full-access"].contains(value) { throw AnnexTransportError.malformedResponse }
                if case .set(let value)? = update.approvalPolicy,
                   !["untrusted", "on-request", "never"].contains(value) { throw AnnexTransportError.malformedResponse }
            } else if update.expectedState != nil { throw AnnexTransportError.malformedResponse }
            // The desktop refuses an update that changes nothing.
            guard !update.isEmpty else { throw AnnexTransportError.malformedResponse }
            if let access = update.access, !Self.permissionLevels.contains(access) { throw AnnexTransportError.malformedResponse }
            v.merge(update.fields) { _, new in new }
        case .setModel(let agent, let session, let model, let effort):
            guard !model.isEmpty, model.count <= 256 else { throw AnnexTransportError.malformedResponse }
            target(agent, session); v["model"] = .string(model)
            switch effort {
            case .set(let value)?:
                guard !value.isEmpty, value.count <= 64 else { throw AnnexTransportError.malformedResponse }
                v["effort"] = .string(value)
            case .providerDefault?: v["effort"] = .null
            case nil: break
            }
        case .setLevel(let agent, let session, let level):
            guard AnnexCommand.permissionLevels.contains(level) else { throw AnnexTransportError.malformedResponse }
            target(agent, session); v["level"] = .string(level)
        case .helperApprove(let request, let force):
            v["requestId"] = .string(request)
            if force { v["force"] = .bool(true) }
        case .helperDecline(let request): v["requestId"] = .string(request)
        case .setProjectPinned(let project, let pinned):
            v["projectId"] = .string(project); v["pinned"] = .bool(pinned)
        case .setProjectInactive(let project, let inactive):
            v["projectId"] = .string(project); v["inactive"] = .bool(inactive)
        case .dismissFinishedQuick(let project, let agent):
            v["projectId"] = .string(project); v["agentId"] = .string(agent)
        case .clearFinishedQuick(let project): v["projectId"] = .string(project)
        case .setDispatcherEnabled(let enabled): v["enabled"] = .bool(enabled)
        case .updateHelperRouting(let update):
            guard !update.revision.isEmpty, update.cells?.isEmpty == false || update.reset != nil || update.auto != nil || update.copilotAuto != nil else { throw AnnexTransportError.malformedResponse }
            v.merge(update.fields) { _, new in new }
        case .updateDispatcher(let update):
            guard update.isValid else { throw AnnexTransportError.malformedResponse }
            v.merge(update.fields) { _, new in new }
        case .setDispatcherModels(let models):
            guard models.isValid else { throw AnnexTransportError.malformedResponse }
            v.merge(models.fields) { _, new in new }
        case .clearDispatcherChat(let expectedState), .forgetDispatcherEverything(let expectedState):
            guard !expectedState.isEmpty, expectedState.count <= 256 else { throw AnnexTransportError.malformedResponse }
            v["expectedState"] = .string(expectedState)
        case .requestAppUpdate, .checkAppUpdate: break
        case .cancelAppUpdate(let request):
            guard !request.isEmpty, request.count <= 256 else { throw AnnexTransportError.malformedResponse }
            v["requestId"] = .string(request)
        case .answerGrant(let request, let answer, let updateMode):
            guard !request.isEmpty, request.count <= 256 else { throw AnnexTransportError.malformedResponse }
            v["requestId"] = .string(request); v["answer"] = .string(answer.rawValue)
            if let updateMode {
                guard answer == .allowOnce else { throw AnnexTransportError.malformedResponse }
                v["updateMode"] = .string(updateMode.rawValue)
            }
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(AnnexJSON.object(v))
    }
}

/// An agent's orchestration policy fields to change (`orchestration` v1): only the keys set are sent.
/// `clear` sends `null`, putting the field back to the default. `agent.create` takes no `null`.
nonisolated public struct AnnexOrchestrationPatch: Sendable, Equatable {
    public enum Field<Value: Sendable & Equatable>: Sendable, Equatable { case set(Value), clear }
    public var orchestrate: Field<Bool>?
    /// `same` or a launch access level (`standard`, `auto`, `bypass`).
    public var access: Field<String>?
    /// `hands-off`, `ask-before-start` or `ask-everything`.
    public var control: Field<String>?
    /// 1 to the desktop's `maxHelpersCap`.
    public var maxHelpers: Field<Int>?
    /// "Cross-project helpers": the agent may start helpers in other projects.
    public var crossProjectHelpers: Field<Bool>?
    /// "Connect to Dispatcher": the Dispatcher may message the agent. Refused (`dispatcher_off`) while the Dispatcher is off.
    public var connectToDispatcher: Field<Bool>?
    public var autoHelpers: Field<Bool>?
    /// Sends `"orchestration": null` on `agent.update`, clearing every field the agent sets. The fields above are ignored.
    public var clearsAll = false
    public init(orchestrate: Field<Bool>? = nil, access: Field<String>? = nil, control: Field<String>? = nil, maxHelpers: Field<Int>? = nil,
                crossProjectHelpers: Field<Bool>? = nil, connectToDispatcher: Field<Bool>? = nil, autoHelpers: Field<Bool>? = nil) {
        self.autoHelpers = autoHelpers
        self.orchestrate = orchestrate; self.access = access; self.control = control; self.maxHelpers = maxHelpers
        self.crossProjectHelpers = crossProjectHelpers; self.connectToDispatcher = connectToDispatcher
    }
    /// Every field back to the default.
    public static var clearAll: AnnexOrchestrationPatch { var patch = AnnexOrchestrationPatch(); patch.clearsAll = true; return patch }
    public var isEmpty: Bool { json == .object([:]) }
    var json: AnnexJSON {
        guard !clearsAll else { return .null }
        func value<T>(_ field: Field<T>, _ wrap: (T) -> AnnexJSON) -> AnnexJSON { if case .set(let v) = field { wrap(v) } else { .null } }
        var v: [String: AnnexJSON] = [:]
        if let orchestrate { v["orchestrate"] = value(orchestrate, AnnexJSON.bool) }
        if let access { v["access"] = value(access, AnnexJSON.string) }
        if let control { v["control"] = value(control, AnnexJSON.string) }
        if let maxHelpers { v["maxHelpers"] = value(maxHelpers) { .integer(Int64($0)) } }
        if let crossProjectHelpers { v["crossProjectHelpers"] = value(crossProjectHelpers, AnnexJSON.bool) }
        if let connectToDispatcher { v["connectToDispatcher"] = value(connectToDispatcher, AnnexJSON.bool) }
        if let autoHelpers { v["autoHelpers"] = value(autoHelpers, AnnexJSON.bool) }
        return .object(v)
    }
    /// The set fields only, for `agent.create`, which refuses `null`.
    var creationJSON: AnnexJSON? {
        guard !clearsAll, case .object(let fields) = json else { return nil }
        let set = fields.filter { $0.value != .null }
        return set.isEmpty ? nil : .object(set)
    }
}

/// `agent.create`: a durable agent, as the desktop's New agent page makes one. Saved Access needs `access` v1.
/// `freeAgentMode` is retained for recorded legacy requests, not used as a fallback for saved Access.
/// There is no persona: personas were retired on the desktop (Clubhouse #2901), which refuses one (409 `managed_agent`).
nonisolated public struct AnnexAgentCreate: Sendable, Equatable {
    /// Nil preserves the original plain command. `.plain` explicitly sends `managed: false`.
    public enum ManagedSelection: Sendable, Equatable {
        case plain, blank, template(String)
    }
    public var managedSelection: ManagedSelection?
    public var contextWindow: AnnexAgentUpdate.Clearable?
    public var isManaged: Bool {
        switch managedSelection { case .blank?, .template?: true; default: false }
    }
    public var projectID: String
    public var name: String
    /// A colour id from the create options, such as `indigo`.
    public var color: String
    public var orchestrator: String?
    public var model: String?
    /// Legacy wire compatibility only. Saved Access takes precedence when both fields are present.
    public var freeAgentMode: Bool?
    /// Saved five-level Access (`access` v1). Omitted follows the desktop's Default access.
    public var access: String?
    public var useWorktree: Bool?
    public var mcpIDs: [String]?
    public var branchName: String?
    public var branchFrom: String?
    public var folderName: String?
    /// Only to a desktop that advertises `orchestration` v1. Cleared fields are left out.
    public var orchestration: AnnexOrchestrationPatch?
    public init(projectID: String, name: String, color: String, orchestrator: String? = nil, model: String? = nil,
                freeAgentMode: Bool? = nil, useWorktree: Bool? = nil, mcpIDs: [String]? = nil, branchName: String? = nil, branchFrom: String? = nil,
                folderName: String? = nil, orchestration: AnnexOrchestrationPatch? = nil, access: String? = nil,
                managedSelection: ManagedSelection? = nil, contextWindow: AnnexAgentUpdate.Clearable? = nil) {
        self.projectID = projectID; self.name = name; self.color = color; self.orchestrator = orchestrator; self.model = model
        self.freeAgentMode = freeAgentMode; self.useWorktree = useWorktree; self.mcpIDs = mcpIDs
        self.branchName = branchName; self.branchFrom = branchFrom; self.folderName = folderName; self.orchestration = orchestration
        self.access = access
        self.managedSelection = managedSelection
        self.contextWindow = contextWindow
    }
    var fields: [String: AnnexJSON] {
        var v: [String: AnnexJSON] = ["projectId": .string(projectID), "name": .string(name), "color": .string(color)]
        if let orchestrator { v["orchestrator"] = .string(orchestrator) }
        if let model { v["model"] = .string(model) }
        // Managed agents get workspace, tools and Access from the desktop service. Even false/empty
        // plain fields are forbidden, so this path cannot put them on the wire.
        if isManaged, let contextWindow { v["contextWindow"] = contextWindow.json }
        switch managedSelection {
        case .blank?: v["managed"] = .bool(true); v["blank"] = .bool(true); return v
        case .template(let id)?: v["managed"] = .bool(true); v["templateId"] = .string(id); return v
        case .plain?: v["managed"] = .bool(false)
        case nil: break
        }
        if let freeAgentMode { v["freeAgentMode"] = .bool(freeAgentMode) }
        if let access { v["access"] = .string(access) }
        if let useWorktree { v["useWorktree"] = .bool(useWorktree) }
        if let mcpIDs { v["mcpIds"] = .array(mcpIDs.map(AnnexJSON.string)) }
        if let branchName { v["branchName"] = .string(branchName) }
        if let branchFrom { v["branchFrom"] = .string(branchFrom) }
        if let folderName { v["folderName"] = .string(folderName) }
        if let orchestration = orchestration?.creationJSON { v["orchestration"] = orchestration }
        return v
    }
}

/// `agent.update`: only the settings that changed. Saved Access needs `access` v1 and applies at next start.
/// Persona and Clubhouse Mode are never sent: the desktop retired both (Clubhouse #2901) and refuses them (409 `managed_agent`).
nonisolated public struct AnnexAgentUpdate: Sendable, Equatable {
    /// A value that can also be cleared, sent as `null`.
    public enum Clearable: Sendable, Equatable {
        case set(String), clear
        var json: AnnexJSON { if case .set(let value) = self { .string(value) } else { .null } }
    }
    public enum Runtime: String, Sendable { case `default`, chat, terminal }
    /// Follow the app's chat idle timeout, never sleep, or sleep after this many minutes idle.
    public enum IdleSleep: Sendable, Equatable, Hashable {
        case inherit, never, minutes(Int)
        var json: AnnexJSON {
            switch self {
            case .inherit: .string("inherit")
            case .never: .string("never")
            case .minutes(let minutes): .integer(Int64(minutes))
            }
        }
    }
    public var agentID: String
    public var sandbox: Clearable?
    public var approvalPolicy: Clearable?
    public var expectedState: String?
    public var name: String?
    public var color: String?
    public var emoji: Clearable?
    public var orchestrator: String?
    /// `"default"` clears it back to the provider default.
    public var model: String?
    /// Launch-only provider/model context override; null resets to the desktop's default.
    public var contextWindow: Clearable?
    public var runtime: Runtime?
    /// A spawn setting: the desktop refuses it while the agent is awake (409 `agent_running`).
    public var freeAgentMode: Bool?
    /// Saved five-level Access for the next start (`access` v1).
    public var access: String?
    public var idleSleep: IdleSleep?
    /// Changes any time, even while the agent runs. Needs a desktop that advertises `orchestration` v1.
    public var orchestration: AnnexOrchestrationPatch?
    public init(agentID: String, name: String? = nil, color: String? = nil, emoji: Clearable? = nil, orchestrator: String? = nil, model: String? = nil, contextWindow: Clearable? = nil,
                runtime: Runtime? = nil, freeAgentMode: Bool? = nil, idleSleep: IdleSleep? = nil,
                orchestration: AnnexOrchestrationPatch? = nil, access: String? = nil,
                sandbox: Clearable? = nil, approvalPolicy: Clearable? = nil, expectedState: String? = nil) {
        self.agentID = agentID; self.name = name; self.color = color; self.emoji = emoji; self.orchestrator = orchestrator
        self.model = model; self.contextWindow = contextWindow; self.runtime = runtime
        self.freeAgentMode = freeAgentMode; self.idleSleep = idleSleep; self.orchestration = orchestration
        self.access = access
        self.sandbox = sandbox; self.approvalPolicy = approvalPolicy; self.expectedState = expectedState
    }
    /// True when it changes nothing; the desktop needs at least one setting.
    public var isEmpty: Bool { fields.count == 1 }
    var fields: [String: AnnexJSON] {
        var v: [String: AnnexJSON] = ["agentId": .string(agentID)]
        if let name { v["name"] = .string(name) }
        if let color { v["color"] = .string(color) }
        if let emoji { v["emoji"] = emoji.json }
        if let orchestrator { v["orchestrator"] = .string(orchestrator) }
        if let model { v["model"] = .string(model) }
        if let contextWindow { v["contextWindow"] = contextWindow.json }
        if let sandbox { v["sandbox"] = sandbox.json }
        if let approvalPolicy { v["approvalPolicy"] = approvalPolicy.json }
        if let expectedState { v["expectedState"] = .string(expectedState) }
        if let runtime { v["runtime"] = .string(runtime.rawValue) }
        if let freeAgentMode { v["freeAgentMode"] = .bool(freeAgentMode) }
        if let access { v["access"] = .string(access) }
        if let idleSleep { v["idleSleep"] = idleSleep.json }
        if let orchestration, !orchestration.isEmpty { v["orchestration"] = orchestration.json }
        return v
    }
}

nonisolated public struct AnnexCommandReceipt: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable { case completed, rejected, failed }
    public struct Failure: Codable, Sendable, Equatable { public let code: String; public let message: String }
    public let version: Int
    public let commandId: String?
    public let epoch: String
    public let status: Status
    public let result: AnnexJSON?
    /// A stale helper preset write returns the fresh page alongside its refusal.
    public let revision: String?
    public let settings: AnnexJSON?
    public let error: Failure?
    /// Opt-in v2 error evidence lives at the top level, including failed/409 receipts.
    /// Absence never acknowledges persistence, creation or a safe next wake.
    /// Retain JSON before opt-in typed decoding so unrelated/legacy commands do not
    /// acquire a new provider-specific decoding failure.
    public let managedPlatform: AnnexJSON?
    public let transition: AnnexJSON?
    public let contract: AnnexJSON?
    /// The machine a `wrong_machine` refusal says the agent is on: an identity fingerprint, lowercased by `wrongMachine`.
    public let machine: String?
    /// 'completed' means dispatch completed, not that the agent's turn ended.
    public var isDispatchAcknowledged: Bool { status == .completed }
    /// The other machine a `wrong_machine` refusal names, when it names a well-formed one.
    public var wrongMachine: String? {
        guard status == .rejected, error?.code == AnnexAgentAddressCapability.wrongMachine, let machine,
              AnnexAgentAddress.isMachineFingerprint(machine) else { return nil }
        return machine.lowercased()
    }
}

nonisolated public struct AnnexCapabilities: Decodable, Sendable {
    public let client: AnnexPeerClientInfo?
    public let version: Int
    public let epoch: String
    public let controlAuth: String
    public let controlAvailable: Bool?
    public let commands: [String]
    public struct Events: Decodable, Sendable { public let queueState: String? }
    public let fullEvents: FullEvents?
    public var supportsFullEvents: Bool { fullEvents?.isSupported == true }
    public let events: Events?
    public var supportsQueueState: Bool { events?.queueState == "queue_state" }
    public struct Idempotency: Decodable, Sendable {
        public let scope: String
        public let maxEntries: Int
        public let ttlMs: Int
    }
    public struct Pairing: Decodable, Sendable { public let sessionRevokePath: String? }
    public let pairing: Pairing?
    public let network: AnnexNetworkCapability?
    public var supportsNetwork: Bool { network?.isSupported == true }
    /// Snapshots name their machine, and commands take `agentId@machine` addresses (`agentAddress` v1).
    public let agentAddress: AnnexAgentAddressCapability?
    public var supportsAgentAddress: Bool { agentAddress?.isSupported == true }
    public let idempotency: Idempotency
    /// Every address the desktop answers on, LAN first then Tailscale. A hint: each is pin-checked before use.
    public struct Routes: Decodable, Sendable, Equatable {
        public let hosts: [String]
        public let port: UInt16
        public init(hosts: [String], port: UInt16) { self.hosts = hosts; self.port = port }
        public var endpoints: [AnnexEndpoint] { hosts.compactMap { try? AnnexEndpoint.advertised(host: $0, port: port) } }
    }
    public let routes: Routes?
    /// A versioned read route the desktop offers, such as create options or agent settings.
    public struct Feature: Decodable, Sendable, Equatable {
        public let version: Int
        public let path: String?
    }
    public let managedCreate: Feature?
    public let createOptions: Feature?
    public let agentSettings: Feature?
    /// Gate guided controls on this complete capability and the advertised commands.
    public let providerControl: AnnexProviderControlCapability?
    public let providerControlV2: AnnexProviderApplyV2Capability?
    public let providerStartV2: AnnexProviderStartV2Capability?
    /// Present-but-invalid is deliberately distinct from an old host with no v2 advertisement.
    public let providerControlV2Advertised: Bool
    public var supportsProviderApplyV2: Bool {
        providerControlV2?.isSupported == true && ["agent.providerPreview", "agent.providerChange"].allSatisfy(commands.contains)
    }
    public var supportsProviderStartV2: Bool {
        providerStartV2?.isSupported == true && commands.contains("agent.start")
    }
    public var supportsProviderControl: Bool {
        providerControl?.isSupported == true && ["agent.providerPreview", "agent.providerChange", "agent.stop", "agent.start"].allSatisfy(commands.contains)
    }
    /// Every agent's live state in one read (`agentState` v1). Older desktops have no bulk read.
    public let agentState: Feature?
    public var supportsAgentState: Bool { (agentState?.version ?? 0) >= 1 }
    /// Project pins, inactive marks and the idle rule, owned by the desktop (`projectState` v1).
    public let projectState: Feature?
    /// Linked copies share Pin and Inactive; commands fan out on the desktop.
    public let linkedProjectState: Feature?
    public var supportsLinkedProjectState: Bool { supportsProjectState && (linkedProjectState?.version ?? 0) >= 1 }
    public struct ProjectLinks: Decodable, Sendable {
        public let version: Int
        public let snapshotField: String
        public let event: String
        public var isSupported: Bool {
            version >= 1 && snapshotField == "projectLinks" && event == "project-links:changed"
        }
    }
    public let projectLinks: ProjectLinks?
    public var supportsProjectLinks: Bool { projectLinks?.isSupported == true }
    /// "Finished, waiting on you", owned by the desktop (`finishedQuickAgents` v1).
    public let finishedQuickAgents: Feature?
    /// Durable agents can be created (`agent.create` with create options v1). Older desktops offer quick agents only.
    public var supportsManagedCreate: Bool { supportsAgentCreate && (managedCreate?.version ?? 0) >= 1 }
    public var supportsAgentCreate: Bool { commands.contains("agent.create") && (createOptions?.version ?? 0) >= 1 }
    /// An agent's settings can be read and changed (`agent.update` with agent settings v1).
    public var supportsAgentSettings: Bool { commands.contains("agent.update") && (agentSettings?.version ?? 0) >= 1 }
    /// The composer's model, effort and level controls (`chatControls` v1). Absent on older desktops.
    public let chatControls: Feature?
    /// The canonical saved Access level, separate from the running chat level.
    public let access: Feature?
    public var supportsAccess: Bool { (access?.version ?? 0) >= 1 }
    public var supportsModelSwitch: Bool { commands.contains("chat.setModel") && (chatControls?.version ?? 0) >= 1 }
    public var supportsLevelSwitch: Bool { commands.contains("chat.setLevel") && (chatControls?.version ?? 0) >= 1 }
    /// The composer's `/` menu: the chat snapshot's `slashCommands` and `commands_available` events (`slashCommands` v1).
    public let slashCommands: Feature?
    /// What a chat link names, and a folder's listing (`chatLinks` v1). Older desktops only read files through `/content`.
    public struct RichContent: Decodable, Sendable {
        public let enabled: Bool
        public struct ZIPListing: Decodable, Sendable { public let version: Int; public let caps: AnnexZIPListingCaps }
        public let zipListing: ZIPListing?
    }
    public let richContent: RichContent?
    public var supportsZIPListing: Bool { richContent?.enabled == true && richContent?.zipListing?.version == 1 && richContent?.zipListing?.caps.isSupported == true }
    public let chatLinks: Feature?
    public let chatStat: Feature?
    public var supportsChatStat: Bool { (chatStat?.version ?? 0) >= 1 && chatStat?.path == "/api/v1/mobile/agents/{agentId}/stat" }
    public var supportsChatLinks: Bool { (chatLinks?.version ?? 0) >= 1 }
    public var supportsSlashCommands: Bool { commands.contains("chat.send") && (slashCommands?.version ?? 0) >= 1 }
    /// What a paired phone may do with permissions. Older desktops have no block: one-off approvals only, and no Free Agent Mode.
    public struct Permissions: Decodable, Sendable, Equatable {
        public let version: Int
        /// `chat.permission` answers `allow_session`, `allow_always` and `reject_always`.
        public let persistentApprovals: Bool
        /// `agent.create` and `agent.update` take `freeAgentMode`.
        public let freeAgentMode: Bool
        public init(version: Int = 1, persistentApprovals: Bool, freeAgentMode: Bool) {
            self.version = version; self.persistentApprovals = persistentApprovals; self.freeAgentMode = freeAgentMode
        }
        /// A malformed block grants nothing rather than failing the whole capability document.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = (try? c.decode(Int.self, forKey: .version)) ?? 0
            persistentApprovals = (try? c.decode(Bool.self, forKey: .persistentApprovals)) ?? false
            freeAgentMode = (try? c.decode(Bool.self, forKey: .freeAgentMode)) ?? false
        }
        private enum CodingKeys: String, CodingKey { case version, persistentApprovals, freeAgentMode }
    }
    public struct CommandReceipts: Decodable, Sendable {
        public let version: Int
        public let path: String
        public let submitPath: String
        public let pendingStatus: Int
        public var isSupported: Bool {
            version == 1 && pendingStatus == 202
                && path == "/api/v1/mobile/command-receipt?epoch={epoch}&commandId={commandId}"
                && submitPath == "/api/v1/mobile/commands?receiptVersion=1"
        }
    }
    public let handoffs: AnnexHandoffCapability?
    public let groupCreate: AnnexGroupCreateCapability?
    public let groupRoles: AnnexGroupRolesCapability?
    public var supportsHandoffs: Bool {
        controlAvailable == true && handoffs?.isSupported == true &&
        ["handoff.offer", "handoff.respond", "handoff.cancel"].allSatisfy(commands.contains)
    }
    public var supportsGroupCreate: Bool {
        controlAvailable == true && groupCreate?.isSupported == true && supportsCommandReceipts && commands.contains("group.create")
    }
    public var supportsGroupRoles: Bool { controlAvailable == true && groupRoles?.isSupported == true }
    public let commandReceipts: CommandReceipts?
    public var supportsCommandReceipts: Bool { commandReceipts?.isSupported == true }
    public struct IconRefs: Decodable, Sendable { public let version: Int }
    public let iconRefs: IconRefs?
    public struct SnapshotTruncation: Decodable, Sendable {
        public let version: Int
        public let canvasPaths: [String: String]
    }
    public let snapshotTruncation: SnapshotTruncation?
    public let permissions: Permissions?
    /// Agents' orchestration policy in the catalog and settings, and `orchestration` on `agent.create` and `agent.update` (`orchestration` v1).
    public let orchestration: Feature?
    public let contextWindow: Feature?
    public let helperRouting: HelperRouting?
    public var supportsHelperRouting: Bool { helperRouting?.version == 1 }
    public var supportsHelperRoutingUpdate: Bool { supportsHelperRouting && helperRouting?.canUpdate == true && commands.contains("helperRouting.update") }
    public var supportsContextWindow: Bool { commands.contains("agent.update") && contextWindow?.version == 1 }
    public var supportsOrchestration: Bool { commands.contains("agent.update") && (orchestration?.version ?? 0) >= 1 }
    public var supportsPersistentApprovals: Bool { commands.contains("chat.permission") && (permissions?.version ?? 0) >= 1 && permissions?.persistentApprovals == true }
    public var supportsFreeAgentMode: Bool { (permissions?.version ?? 0) >= 1 && permissions?.freeAgentMode == true }
    /// Helper starts and disposes waiting on the user, in the snapshot's `helperRequests`.
    public let helperRequests: Feature?
    /// Helper requests are listed and can be answered (`helper.approve` and `helper.decline` with helper requests v1).
    public var supportsHelperRequests: Bool {
        commands.contains("helper.approve") && commands.contains("helper.decline") && (helperRequests?.version ?? 0) >= 1
    }
    /// Clubhouse grant requests waiting on the user, in the snapshot's `grantRequests`, with their events.
    public struct GrantRequests: Decodable, Sendable, Equatable {
        public let version: Int
        public let snapshotField: String
        public let answers: [String]
        public let commands: [String]
        public init(version: Int = 1, snapshotField: String = "grantRequests", answers: [String] = AnnexCommand.GrantAnswer.allCases.map(\.rawValue),
                    commands: [String] = ["grant.answer"]) {
            self.version = version; self.snapshotField = snapshotField; self.answers = answers; self.commands = commands
        }
        /// A malformed block reads as off rather than failing the whole capability document.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = (try? c.decode(Int.self, forKey: .version)) ?? 0
            snapshotField = (try? c.decode(String.self, forKey: .snapshotField)) ?? "grantRequests"
            answers = (try? c.decode([String].self, forKey: .answers)) ?? []
            commands = (try? c.decode([String].self, forKey: .commands)) ?? []
        }
        private enum CodingKeys: String, CodingKey { case version, snapshotField, answers, commands }
    }
    public let grantRequests: GrantRequests?
    public let appUpdate: AnnexAppUpdateCapability?
    public var supportsAppUpdate: Bool {
        appUpdate?.isSupported == true && supportsGrantRequests
            && commands.contains("app.update.request") && commands.contains("app.update.cancel")
    }
    public var supportsAppUpdateCheck: Bool {
        supportsAppUpdate && appUpdate?.commands.contains("app.update.check") == true && commands.contains("app.update.check")
    }
    /// Grant requests are listed and can be answered (`grant.answer` with grant requests v1).
    public var supportsGrantRequests: Bool { commands.contains("grant.answer") && (grantRequests?.version ?? 0) >= 1 }
    /// Finished quick agents are shared with the desktop. Older desktops leave the list on the phone.
    public var supportsFinishedQuickAgents: Bool {
        commands.contains("quick.dismiss") && commands.contains("quick.clear") && (finishedQuickAgents?.version ?? 0) >= 1
    }
    /// Pins and inactive marks are shared with the desktop. Older desktops leave them on the phone.
    public var supportsProjectState: Bool {
        commands.contains("project.setPinned") && commands.contains("project.setInactive") && (projectState?.version ?? 0) >= 1
    }
    /// The desktop's app-wide Dispatcher agent (`dispatcher` v1). Absent on older desktops: no Dispatcher anywhere.
    public struct Dispatcher: Decodable, Sendable, Equatable {
        public static let defaultProjectID = "__dispatcher__"
        public let version: Int
        /// The Dispatcher's switch is on (and, on older desktops, the experimental flag too).
        public let enabled: Bool
        /// Always true on current desktops, where the flag graduated and the Clubhouse MCP always runs (Clubhouse #2901).
        /// Older desktops sent false for the experimental flag being off or the Clubhouse MCP being off at app level.
        public let flagOn: Bool
        /// The desktop runs its New layout, which turning the Dispatcher on also needs. Older drafts don't say: assumed on.
        public let newLayout: Bool
        /// The project id its agent is listed under.
        public let projectID: String
        /// Settings > Dispatcher's route and commands (`settings` v1). Absent on desktops before Clubhouse #3206.
        public let settings: Feature?
        public struct Presence: Decodable, Sendable, Equatable {
            public let version: Int
            public let snapshotField: String
            public let event: String
            public var isSupported: Bool {
                version == 1 && snapshotField == "dispatcherPresence" && event == "dispatcher:presence"
            }
        }
        public let presence: Presence?
        public init(version: Int = 1, enabled: Bool, flagOn: Bool, newLayout: Bool = true, projectID: String = Self.defaultProjectID, settings: Feature? = nil) {
            self.version = version; self.enabled = enabled; self.flagOn = flagOn; self.newLayout = newLayout; self.projectID = projectID
            self.settings = settings
            self.presence = nil
        }
        /// A malformed block reads as off rather than failing the whole capability document.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = (try? c.decode(Int.self, forKey: .version)) ?? 0
            enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
            flagOn = (try? c.decode(Bool.self, forKey: .flagOn)) ?? false
            newLayout = (try? c.decode(Bool.self, forKey: .newLayout)) ?? true
            projectID = (try? c.decode(String.self, forKey: .projectId)).flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultProjectID
            settings = (try? c.decodeIfPresent(Feature.self, forKey: .settings)) ?? nil
            presence = (try? c.decodeIfPresent(Presence.self, forKey: .presence)) ?? nil
        }
        private enum CodingKeys: String, CodingKey { case version, enabled, flagOn, newLayout, projectId, settings, presence }
    }
    public let dispatcher: Dispatcher?
    public var supportsDispatcher: Bool { (dispatcher?.version ?? 0) >= 1 }
    public var supportsDispatcherPresence: Bool { dispatcher?.presence?.isSupported == true }
    /// The phone can turn the Dispatcher on and off (`dispatcher.setEnabled`).
    public var supportsDispatcherToggle: Bool { supportsDispatcher && commands.contains("dispatcher.setEnabled") }
    /// Image upload limits. Absent on desktops that can't take images: send text only.
    public struct Attachments: Decodable, Sendable, Equatable {
        public static let maximumCount = 10
        public let version: Int
        public let imageTypes: [String]
        public let maxImageBytes: Int
        public let maxCount: Int
        public init(version: Int = 1, imageTypes: [String], maxImageBytes: Int, maxCount: Int) {
            self.version = version; self.imageTypes = imageTypes; self.maxImageBytes = maxImageBytes; self.maxCount = maxCount
        }
        /// A malformed block reads as unusable rather than failing the whole capability document.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = (try? c.decode(Int.self, forKey: .version)) ?? 0
            imageTypes = (try? c.decode([String].self, forKey: .imageTypes)) ?? []
            maxImageBytes = (try? c.decode(Int.self, forKey: .maxImageBytes)) ?? 0
            maxCount = min(Self.maximumCount, (try? c.decode(Int.self, forKey: .maxCount)) ?? 0)
        }
        private enum CodingKeys: String, CodingKey { case version, imageTypes, maxImageBytes, maxCount }
        public var isUsable: Bool { version == 1 && maxImageBytes > 0 && maxCount > 0 && !imageTypes.isEmpty }
    }
    public let attachments: Attachments?
    /// Project and agent shells and attached agent terminals (`terminal` v1). Absent on older desktops.
    public let terminal: Terminal?
    public var supportsTerminal: Bool { controlAvailable == true && terminal?.isUsable == true }
    /// A shell outlives a dropped connection for `graceSeconds` and can be reattached (`shellReattach` v1). Absent on
    /// desktops that end a phone's shells the moment its connection goes.
    public let shellReattach: ShellReattach?
    /// Only the version this phone knows: a higher one may mean different frames, so it takes the legacy path.
    public var supportsShellReattach: Bool { supportsTerminal && shellReattach?.version == 1 && (shellReattach?.graceSeconds ?? 0) > 0 }

    /// The core fields are required. An optional block the phone can't read (the wrong type, a missing version)
    /// reads as absent, so that feature is off, rather than failing the whole document and the host with it.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        epoch = try c.decode(String.self, forKey: .epoch)
        controlAuth = try c.decode(String.self, forKey: .controlAuth)
        commands = try c.decode([String].self, forKey: .commands)
        idempotency = try c.decode(Idempotency.self, forKey: .idempotency)
        func optional<T: Decodable>(_ key: CodingKeys) -> T? { (try? c.decodeIfPresent(T.self, forKey: key)) ?? nil }
        client = optional(.client)
        controlAvailable = optional(.controlAvailable)
        fullEvents = optional(.fullEvents)
        events = optional(.events)
        pairing = optional(.pairing)
        network = optional(.network)
        agentAddress = optional(.agentAddress)
        routes = optional(.routes)
        managedCreate = optional(.managedCreate)
        createOptions = optional(.createOptions)
        agentSettings = optional(.agentSettings)
        providerControl = optional(.providerControl)
        providerControlV2 = optional(.providerControlV2)
        providerStartV2 = optional(.providerStartV2)
        providerControlV2Advertised = c.contains(.providerControlV2)
        agentState = optional(.agentState)
        projectState = optional(.projectState)
        linkedProjectState = optional(.linkedProjectState)
        projectLinks = optional(.projectLinks)
        finishedQuickAgents = optional(.finishedQuickAgents)
        chatControls = optional(.chatControls)
        access = optional(.access)
        slashCommands = optional(.slashCommands)
        chatLinks = optional(.chatLinks)
        richContent = optional(.richContent)
        chatStat = optional(.chatStat)
        iconRefs = optional(.iconRefs)
        commandReceipts = optional(.commandReceipts)
        handoffs = optional(.handoffs); groupCreate = optional(.groupCreate); groupRoles = optional(.groupRoles)
        snapshotTruncation = optional(.snapshotTruncation)
        permissions = optional(.permissions)
        orchestration = optional(.orchestration)
        contextWindow = optional(.contextWindow)
        helperRouting = optional(.helperRouting)
        helperRequests = optional(.helperRequests)
        grantRequests = optional(.grantRequests)
        appUpdate = optional(.appUpdate)
        attachments = optional(.attachments)
        terminal = optional(.terminal)
        shellReattach = optional(.shellReattach)
        dispatcher = optional(.dispatcher)
    }
    private enum CodingKeys: String, CodingKey {
        case version, epoch, controlAuth, controlAvailable, commands, events, fullEvents, pairing, network, agentAddress, idempotency, routes, createOptions, agentSettings, agentState, providerControl, providerControlV2, providerStartV2
        case commandReceipts, iconRefs, projectState, finishedQuickAgents, chatControls, access, chatLinks, chatStat, slashCommands, permissions, helperRequests, attachments, terminal, orchestration, contextWindow, dispatcher, helperRouting, shellReattach
        case handoffs, groupCreate, groupRoles
        case richContent, client, grantRequests, appUpdate, snapshotTruncation, projectLinks, managedCreate, linkedProjectState
    }
}

/// The desktop's reply to an image upload. The id is bound to this phone and agent, and expires.
nonisolated public struct AnnexAttachmentUpload: Decodable, Sendable, Equatable {
    public let version: Int
    public let attachmentId: String
    public let mimeType: String
    public let bytes: Int
    public let width: Int?
    public let height: Int?
}
