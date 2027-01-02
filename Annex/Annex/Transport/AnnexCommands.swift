import Foundation

nonisolated public struct AnnexCommand: Sendable, Equatable {
    public enum Delivery: String, Sendable { case auto, prompt, steer, queued }
    public enum Kind: Sendable, Equatable {
        /// `attachmentIDs` name uploaded images and files; `text` may then be empty.
        case send(agentID: String, sessionID: String, text: String, delivery: Delivery = .auto, attachmentIDs: [String] = [])
        case interrupt(agentID: String, sessionID: String)
        case removeQueued(agentID: String, sessionID: String, messageIDs: [String])
        case permission(agentID: String, sessionID: String, requestID: String, optionID: String, reviewedDigest: String? = nil)
        case question(agentID: String, sessionID: String, requestID: String, answers: [String: AnnexJSON])
        case start(agentID: String, message: String? = nil, resume: Bool? = nil, expectedProvider: String? = nil, expectedSessionID: String? = nil)
        case stop(agentID: String, waitForStopped: Bool? = nil)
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
        /// Settings > Dispatcher (`dispatcher.settings` v1). The two resets carry the confirmation the settings route gave
        /// for that action, and are never retried with a new one: the person confirms again.
        case updateDispatcher(AnnexDispatcherUpdate)
        case setDispatcherModels(AnnexDispatcherModels)
        case clearDispatcherChat(expectedState: String)
        case forgetDispatcherEverything(expectedState: String)
        /// Answers a Clubhouse grant request (`grantRequests` v1): an Ask-first call or an agent's `request_grant` ask.
        /// `reviewedDigest` is the bare SHA-256 hex of the review the person saw, for a request that has one.
        case answerGrant(requestID: String, answer: GrantAnswer, updateMode: AnnexUpdateMode? = nil, reviewedDigest: String? = nil)
        case requestAppUpdate
        case checkAppUpdate
        case cancelAppUpdate(requestID: String)
        /// Clears what an agent presents (`agentArtifacts.presentation` v1), on every paired phone.
        case dismissArtifactPresentation(agentID: String, presentationID: String)
    }
    /// What `grant.answer` takes. Offer only those the request's `answers` list.
    public enum GrantAnswer: String, Sendable, Equatable, CaseIterable {
        case allowOnce = "allow_once", allowLasting = "allow_lasting", decline
    }
    /// A reasoning effort to switch to, or the provider's default (sent as `null`; needs `effortDefault`).
    public enum Effort: Sendable, Equatable {
        case set(String)
        /// The provider's own default; only offered with `effortDefault`.
        case providerDefault
    }
    public let createdAt: Date
    public let commandID: String
    public let epoch: String
    public let kind: Kind
    public init(commandID: String = UUID().uuidString, epoch: String, kind: Kind, createdAt: Date = Date()) {
        self.createdAt = createdAt
        self.commandID = commandID; self.epoch = epoch; self.kind = kind
    }
    /// Images and files named by a `chat.send`.
    public var attachmentCount: Int {
        if case .send(_, _, _, _, let ids) = kind { ids.count } else { 0 }
    }
    /// The command's `agentId`, as sent: a bare id or an `agentId@machine` address. Nil when it names no agent.
    public var agentReference: String? {
        switch kind {
        case .send(let agent, _, _, _, _), .interrupt(let agent, _), .removeQueued(let agent, _, _), .permission(let agent, _, _, _, _),
             .question(let agent, _, _, _), .start(let agent, _, _, _, _), .stop(let agent, _),
             .providerPreviewV2(let agent, _, _), .providerChangeV2(let agent, _, _, _), .providerStartV2(let agent, _, _),
             .setModel(let agent, _, _, _), .setLevel(let agent, _, _), .dismissFinishedQuick(_, let agent), .handoff(let agent, _),
             .dismissArtifactPresentation(let agent, _):
            agent
        case .update(let update): update.agentID
        case .spawn, .create, .groupCreate, .setProjectPinned, .setProjectInactive, .clearFinishedQuick, .helperApprove, .helperDecline,
             .setDispatcherEnabled, .updateDispatcher, .setDispatcherModels, .clearDispatcherChat, .forgetDispatcherEverything,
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
        case .providerPreviewV2: "agent.providerPreview"
        case .providerChangeV2: "agent.providerChange"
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
        case .updateDispatcher: "dispatcher.update"
        case .setDispatcherModels: "dispatcher.setModels"
        case .clearDispatcherChat: "dispatcher.clearChat"
        case .forgetDispatcherEverything: "dispatcher.forgetEverything"
        case .answerGrant: "grant.answer"
        case .requestAppUpdate: "app.update.request"
        case .checkAppUpdate: "app.update.check"
        case .cancelAppUpdate: "app.update.cancel"
        case .dismissArtifactPresentation: AnnexAgentArtifact.Presentation.dismissCommand
        }
    }
    /// The desktop's permission ladder, lowest first. `chat.setLevel` refuses anything else.
    public static let permissionLevels = ["plan", "ask", "auto_edit", "auto", "full_access"]
    public func encoded() throws -> Data {
        func requireText(_ value: String, max: Int = 256) throws -> AnnexJSON {
            guard !value.isEmpty, value.count <= max else { throw AnnexTransportError.malformedResponse }
            return .string(value)
        }
        func requireLevel(_ level: String) throws -> AnnexJSON {
            guard Self.permissionLevels.contains(level) else { throw AnnexTransportError.malformedResponse }
            return .string(level)
        }
        var v: [String: AnnexJSON] = [
            "version": .integer(1), "commandId": try requireText(commandID, max: 128),
            "epoch": try requireText(epoch, max: 128), "type": .string(type)
        ]
        func target(_ agent: String, _ session: String? = nil) {
            v["agentId"] = .string(agent)
            if let session { v["sessionId"] = .string(session) }
        }
        func merge(_ fields: [String: AnnexJSON]) { v.merge(fields) { _, new in new } }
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
            if let provider { v["expectedProvider"] = try requireText(provider) }
            if let session {
                guard provider != nil, resume == true else { throw AnnexTransportError.malformedResponse }
                v["expectedSessionId"] = try requireText(session)
            }
            // A strict resume cannot silently become a fresh start.
            guard provider == nil || resume != true || session != nil else { throw AnnexTransportError.malformedResponse }
            target(agent); if let message { v["message"] = .string(message) }; if let resume { v["resume"] = .bool(resume) }
        case .stop(let agent, let wait):
            target(agent); if let wait { v["waitForStopped"] = .bool(wait) }
        case .providerPreviewV2(let agent, let provider, let selection):
            target(agent); v["provider"] = try requireText(provider); merge(try selection.fields)
        case .providerChangeV2(let agent, let provider, let selection, let expectedState):
            target(agent); v["provider"] = try requireText(provider); v["expectedState"] = try requireText(expectedState)
            merge(try selection.fields)
        case .providerStartV2(let agent, let expected, let expectedState):
            target(agent); v["contractVersion"] = .integer(2); v["resume"] = .bool(false)
            v["expectedProvider"] = .string(expected.provider); v["expectedNextWake"] = try expected.json
            v["expectedState"] = try requireText(expectedState)
        case .spawn(let project, let prompt, let model, let orchestrator, let version, let access, let parent):
            guard version == nil || version == 2,
                  (access == nil && parent == nil) || version == 2 else { throw AnnexTransportError.malformedResponse }
            if let access { v["access"] = try requireLevel(access) }
            if let parent { v["parentAgentId"] = try requireText(parent) }
            if let version { v["contractVersion"] = .integer(Int64(version)) }
            v["projectId"] = .string(project); v["prompt"] = .string(prompt)
            if let model { v["model"] = .string(model) }; if let orchestrator { v["orchestrator"] = .string(orchestrator) }
        case .create(let create):
            if !create.isManaged, let access = create.access { _ = try requireLevel(access) }
            merge(create.fields)
        case .groupCreate(let create): merge(try create.fields)
        case .handoff(let agent, let intent):
            guard AnnexHandoffIntent.text(agent, max: 128) else { throw AnnexTransportError.malformedResponse }
            target(agent); merge(try intent.fields)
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
            if let access = update.access { _ = try requireLevel(access) }
            merge(update.fields)
        case .setModel(let agent, let session, let model, let effort):
            target(agent, session); v["model"] = try requireText(model)
            switch effort {
            case .set(let value)?: v["effort"] = try requireText(value, max: 64)
            case .providerDefault?: v["effort"] = .null
            case nil: break
            }
        case .setLevel(let agent, let session, let level):
            target(agent, session); v["level"] = try requireLevel(level)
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
        case .updateDispatcher(let update):
            guard update.isValid else { throw AnnexTransportError.malformedResponse }
            merge(update.fields)
        case .setDispatcherModels(let models):
            guard models.isValid else { throw AnnexTransportError.malformedResponse }
            merge(models.fields)
        case .clearDispatcherChat(let expectedState), .forgetDispatcherEverything(let expectedState):
            v["expectedState"] = try requireText(expectedState)
        case .requestAppUpdate, .checkAppUpdate: break
        case .cancelAppUpdate(let request):
            v["requestId"] = try requireText(request)
        case .dismissArtifactPresentation(let agent, let presentation):
            v["agentId"] = try requireText(agent); v["presentationId"] = try requireText(presentation)
        case .answerGrant(let request, let answer, let updateMode, let reviewedDigest):
            v["requestId"] = try requireText(request); v["answer"] = .string(answer.rawValue)
            if let updateMode {
                guard answer == .allowOnce else { throw AnnexTransportError.malformedResponse }
                v["updateMode"] = .string(updateMode.rawValue)
            }
            if let reviewedDigest {
                // Unlike `chat.permission`, there is no `sha256:` prefix.
                guard reviewedDigest.utf8.count == 64,
                      reviewedDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw AnnexTransportError.malformedResponse }
                v["reviewedDigest"] = .string(reviewedDigest)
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
                useWorktree: Bool? = nil, mcpIDs: [String]? = nil, branchName: String? = nil, branchFrom: String? = nil,
                folderName: String? = nil, orchestration: AnnexOrchestrationPatch? = nil, access: String? = nil,
                managedSelection: ManagedSelection? = nil, contextWindow: AnnexAgentUpdate.Clearable? = nil) {
        self.projectID = projectID; self.name = name; self.color = color; self.orchestrator = orchestrator; self.model = model
        self.useWorktree = useWorktree; self.mcpIDs = mcpIDs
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
    /// Saved five-level Access for the next start (`access` v1).
    public var access: String?
    public var idleSleep: IdleSleep?
    /// Changes any time, even while the agent runs. Needs a desktop that advertises `orchestration` v1.
    public var orchestration: AnnexOrchestrationPatch?
    public init(agentID: String, name: String? = nil, color: String? = nil, emoji: Clearable? = nil, orchestrator: String? = nil, model: String? = nil, contextWindow: Clearable? = nil,
                runtime: Runtime? = nil, idleSleep: IdleSleep? = nil,
                orchestration: AnnexOrchestrationPatch? = nil, access: String? = nil,
                sandbox: Clearable? = nil, approvalPolicy: Clearable? = nil, expectedState: String? = nil) {
        self.agentID = agentID; self.name = name; self.color = color; self.emoji = emoji; self.orchestrator = orchestrator
        self.model = model; self.contextWindow = contextWindow; self.runtime = runtime
        self.idleSleep = idleSleep; self.orchestration = orchestration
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
    public let fullEvents: FullEvents?
    public var supportsFullEvents: Bool { fullEvents?.isSupported == true }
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
    /// Gate guided controls on this complete capability and the advertised commands.
    public let providerControlV2: AnnexProviderApplyV2Capability?
    public let providerStartV2: AnnexProviderStartV2Capability?
    /// Missing and invalid advertisements cannot authorize provider actions.
    public let providerControlV2Advertised: Bool
    public var supportsProviderApplyV2: Bool {
        providerControlV2?.isSupported == true && ["agent.providerPreview", "agent.providerChange"].allSatisfy(commands.contains)
    }
    public var supportsProviderStartV2: Bool {
        providerStartV2?.isSupported == true && commands.contains("agent.start")
    }
    public struct RichContent: Decodable, Sendable {
        public let enabled: Bool
        public struct ZIPListing: Decodable, Sendable { public let version: Int; public let caps: AnnexZIPListingCaps }
        public let zipListing: ZIPListing?
    }
    public let agentArtifacts: AgentArtifacts?
    public var supportsAgentArtifacts: Bool { controlAvailable == true && agentArtifacts?.isSupported == true }
    public var supportsAgentArtifactComments: Bool { controlAvailable == true && agentArtifacts?.supportsComments == true }
    /// "Would like to show you something" (`agentArtifacts.presentation` v1). Without it the phone shows no bar.
    public var supportsArtifactPresentations: Bool { controlAvailable == true && agentArtifacts?.supportsPresentations == true }
    public let richContent: RichContent?
    public var supportsZIPListing: Bool { richContent?.enabled == true && richContent?.zipListing?.version == 1 && richContent?.zipListing?.caps.isSupported == true }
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
    public let commandReceipts: CommandReceipts?
    public var supportsCommandReceipts: Bool { commandReceipts?.isSupported == true }
    public struct IconRefs: Decodable, Sendable { public let version: Int }
    public let iconRefs: IconRefs?
    public let helperRouting: HelperRouting?
    public var supportsHelperRouting: Bool { helperRouting?.version == 1 }
    /// The desktop's app-wide Dispatcher agent, and whether it's on.
    public struct Dispatcher: Decodable, Sendable, Equatable {
        public static let defaultProjectID = "__dispatcher__"
        /// The desktop reports that the Dispatcher is on.
        public let enabled: Bool
        /// The desktop runs its New layout, which turning the Dispatcher on also needs. Older drafts don't say: assumed on.
        public let newLayout: Bool
        /// The project id its agent is listed under.
        public let projectID: String
        /// True while a live voice call with the Dispatcher (desktop or paired device) is starting or active (#5929).
        /// Absent or malformed values default to `false`.
        public let voiceCallActive: Bool
        public init(enabled: Bool, newLayout: Bool = true, projectID: String = Self.defaultProjectID, voiceCallActive: Bool = false) {
            self.enabled = enabled; self.newLayout = newLayout; self.projectID = projectID
            self.voiceCallActive = voiceCallActive
        }
        /// A malformed block reads as off rather than failing the whole capability document.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
            newLayout = (try? c.decode(Bool.self, forKey: .newLayout)) ?? true
            projectID = (try? c.decode(String.self, forKey: .projectId)).flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultProjectID
            voiceCallActive = (try? c.decode(Bool.self, forKey: .voiceCallActive)) ?? false
        }
        private enum CodingKeys: String, CodingKey { case enabled, newLayout, projectId, voiceCallActive }
    }
    public let dispatcher: Dispatcher?
    /// Image upload limits.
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
    public let fileAttachments: FileAttachments?
    /// Project and agent shells and attached agent terminals (`terminal` v1).
    public let terminal: Terminal?
    public var supportsTerminal: Bool { controlAvailable == true && terminal?.isUsable == true }
    /// A shell outlives a dropped connection for `graceSeconds` and can be reattached (`shellReattach` v1). Absent on
    /// desktops that end a phone's shells the moment its connection goes.
    public let shellReattach: ShellReattach?
    /// Only the version this phone knows: a higher one may mean different frames, so it takes the legacy path.
    public var supportsShellReattach: Bool { supportsTerminal && shellReattach?.version == 1 && (shellReattach?.graceSeconds ?? 0) > 0 }

    // Cheap catch-up after a break; see AnnexSync.swift.
    public let chatDelta: ChatDelta?
    public let wsResume: SocketResume?
    public let backgroundLease: BackgroundLease?
    public let progressiveSnapshot: ProgressiveSnapshot?
    public let conditionalGet: ConditionalGet?
    public let compression: Compression?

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
        pairing = optional(.pairing)
        network = optional(.network)
        agentAddress = optional(.agentAddress)
        routes = optional(.routes)
        providerControlV2 = optional(.providerControlV2)
        providerStartV2 = optional(.providerStartV2)
        providerControlV2Advertised = c.contains(.providerControlV2)
        agentArtifacts = optional(.agentArtifacts)
        richContent = optional(.richContent)
        iconRefs = optional(.iconRefs)
        commandReceipts = optional(.commandReceipts)
        helperRouting = optional(.helperRouting)
        attachments = optional(.attachments)
        fileAttachments = optional(.fileAttachments)
        terminal = optional(.terminal)
        shellReattach = optional(.shellReattach)
        dispatcher = optional(.dispatcher)
        chatDelta = optional(.chatDelta)
        wsResume = optional(.wsResume)
        backgroundLease = optional(.backgroundLease)
        progressiveSnapshot = optional(.progressiveSnapshot)
        conditionalGet = optional(.conditionalGet)
        compression = optional(.compression)
    }
    private enum CodingKeys: String, CodingKey {
        case version, epoch, controlAuth, controlAvailable, commands, fullEvents, pairing, network, agentAddress, idempotency, routes
        case providerControlV2, providerStartV2, commandReceipts, iconRefs, attachments, fileAttachments, terminal, dispatcher, helperRouting, shellReattach
        case richContent, client, agentArtifacts
        case chatDelta, wsResume, backgroundLease, progressiveSnapshot, conditionalGet, compression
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
