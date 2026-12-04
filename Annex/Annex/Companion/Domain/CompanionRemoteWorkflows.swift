import Foundation
import ClubhouseTransport

private enum RemoteWorkflowJSON {
    static func object(_ value: AnnexJSON?, keys: Set<String>? = nil) throws -> [String: AnnexJSON] {
        guard case .object(let fields)? = value, keys.map({ Set(fields.keys).isSubset(of: $0) }) != false else {
            throw AnnexTransportError.malformedResponse
        }
        return fields
    }
    static func text(_ value: AnnexJSON?, max: Int = 256) throws -> String {
        guard let text = value?.string, !text.isEmpty, text.utf16.count <= max, !text.contains("\0") else { throw AnnexTransportError.malformedResponse }
        return text
    }
    static func bool(_ value: AnnexJSON?) throws -> Bool {
        guard case .bool(let bool)? = value else { throw AnnexTransportError.malformedResponse }; return bool
    }
    static func number(_ value: AnnexJSON?) throws -> Int64 {
        guard case .integer(let value)? = value, value >= 0, value <= 9_007_199_254_740_991 else { throw AnnexTransportError.malformedResponse }
        return value
    }
    static func array(_ value: AnnexJSON?, max: Int) throws -> [AnnexJSON] {
        guard case .array(let array)? = value, array.count <= max else { throw AnnexTransportError.malformedResponse }; return array
    }
    static func handoffHeader(_ json: AnnexJSON, agentID: String, epoch: String) throws -> [String: AnnexJSON] {
        let fields = try object(json)
        guard fields["version"] == .integer(1), fields["agentId"] == .string(agentID), fields["epoch"] == .string(epoch) else {
            throw AnnexTransportError.malformedResponse
        }
        return fields
    }
}

struct CompanionHandoffPage: Sendable, Equatable {
    struct Address: Sendable, Equatable {
        let machine: String
        let agentID: String?
        init(_ json: AnnexJSON?) throws {
            let fields = try RemoteWorkflowJSON.object(json)
            let machine = try RemoteWorkflowJSON.text(fields["machine"])
            guard AnnexAgentAddress.isMachineFingerprint(machine) else { throw AnnexTransportError.malformedResponse }
            self.machine = machine.lowercased()
            if let id = fields["agentId"] { agentID = try RemoteWorkflowJSON.text(id, max: 128) }
            else { guard fields["via"] == .string("dispatcher") else { throw AnnexTransportError.malformedResponse }; agentID = nil }
        }
    }
    struct Transfer: Sendable, Equatable {
        let fileCount: Int64
        let totalBytes: Int64
        init(_ json: AnnexJSON?) throws {
            let fields = try RemoteWorkflowJSON.object(json)
            fileCount = try RemoteWorkflowJSON.number(fields["fileCount"])
            totalBytes = try RemoteWorkflowJSON.number(fields["totalBytes"])
        }
    }
    struct Review: Sendable, Equatable {
        struct Limits: Sendable, Equatable { let totalBytes: Int64; let perFileBytes: Int64; let maxFiles: Int64 }
        let limits: Limits
        let secretExceptionCount: Int64
        init(_ json: AnnexJSON) throws {
            let fields = try RemoteWorkflowJSON.object(json)
            let limits = try RemoteWorkflowJSON.object(fields["limits"])
            self.limits = try .init(totalBytes: RemoteWorkflowJSON.number(limits["totalBytes"]),
                perFileBytes: RemoteWorkflowJSON.number(limits["perFileBytes"]), maxFiles: RemoteWorkflowJSON.number(limits["maxFiles"]))
            let exceptions = try RemoteWorkflowJSON.object(fields["secretExceptions"])
            guard exceptions["reviewOnDesktop"] == .bool(true) else { throw AnnexTransportError.malformedResponse }
            secretExceptionCount = try RemoteWorkflowJSON.number(exceptions["count"])
        }
    }
    struct Row: Identifiable, Sendable, Equatable {
        enum Direction: String, Sendable { case incoming, outgoing }
        enum State: String, Sendable { case offered, accepted, transferring, verifying, applying, applied, declined, cancelled, failed }
        let id: String
        let direction: Direction
        let from: Address
        let to: Address
        let counterpart: Address
        let title: String
        let brief: String
        let mode: AnnexHandoffIntent.Mode
        let state: State
        let cancellationPending: Bool
        let blockers: [String]
        let transfer: Transfer?
        let createdAt: Int64
        let updatedAt: Int64
        init(_ json: AnnexJSON) throws {
            let fields = try RemoteWorkflowJSON.object(json)
            id = try RemoteWorkflowJSON.text(fields["id"])
            guard AnnexHandoffIntent.validID(id), let direction = fields["direction"]?.string.flatMap(Direction.init(rawValue:)),
                  let state = fields["state"]?.string.flatMap(State.init(rawValue:)),
                  let mode = fields["mode"]?.string.flatMap(AnnexHandoffIntent.Mode.init(rawValue:)) else { throw AnnexTransportError.malformedResponse }
            self.direction = direction; self.state = state; self.mode = mode
            from = try Address(fields["from"]); to = try Address(fields["to"]); counterpart = try Address(fields["counterpart"])
            let task = try RemoteWorkflowJSON.object(fields["task"])
            title = try RemoteWorkflowJSON.text(task["title"], max: 256); brief = try RemoteWorkflowJSON.text(task["brief"], max: 16000)
            cancellationPending = try RemoteWorkflowJSON.bool(fields["cancellation_pending"])
            blockers = try RemoteWorkflowJSON.array(fields["blockers"], max: 16).map { value in
                guard value == .string("size_limit") else { throw AnnexTransportError.malformedResponse }; return "size_limit"
            }
            transfer = try fields["transfer"].map(Transfer.init)
            createdAt = try RemoteWorkflowJSON.number(fields["createdAt"]); updatedAt = try RemoteWorkflowJSON.number(fields["updatedAt"])
        }
    }
    let revision: String
    let rows: [Row]
    let nextCursor: String?
    let review: Review?
    init(json: AnnexJSON, agentID: String, epoch: String) throws {
        let fields = try RemoteWorkflowJSON.handoffHeader(json, agentID: agentID, epoch: epoch)
        revision = try RemoteWorkflowJSON.text(fields["revision"])
        rows = try RemoteWorkflowJSON.array(fields["handoffs"], max: 50).map(Row.init)
        guard Set(rows.map(\.id)).count == rows.count else { throw AnnexTransportError.malformedResponse }
        nextCursor = try fields["nextCursor"].map { try RemoteWorkflowJSON.text($0, max: 4096) }
        review = try fields["review"].map(Review.init)
    }
}

struct CompanionHandoffTargets: Sendable, Equatable {
    struct Choice: Identifiable, Sendable, Equatable {
        var id: String { value }
        let value: String
        let label: String
        let available: Bool
        let requiresApproval: Bool
        let reason: String?
        init(_ json: AnnexJSON, limit: Int) throws {
            let fields = try RemoteWorkflowJSON.object(json)
            value = try RemoteWorkflowJSON.text(fields["value"], max: limit)
            label = try RemoteWorkflowJSON.text(fields["label"], max: 4096)
            available = try RemoteWorkflowJSON.bool(fields["available"])
            requiresApproval = try RemoteWorkflowJSON.bool(fields["requiresApproval"])
            reason = try fields["reason"].map { try RemoteWorkflowJSON.text($0) }
        }
    }
    let revision: String
    let offers: [Choice]
    let agents: [Choice]
    let projects: [Choice]
    init(json: AnnexJSON, agentID: String, epoch: String, responseID: String?) throws {
        let fields = try RemoteWorkflowJSON.handoffHeader(json, agentID: agentID, epoch: epoch)
        revision = try RemoteWorkflowJSON.text(fields["revision"])
        func choices(_ value: AnnexJSON?, limit: Int) throws -> [Choice] {
            let choices = try RemoteWorkflowJSON.array(value, max: 1000).map { try Choice($0, limit: limit) }
            guard Set(choices.map(\.value)).count == choices.count else { throw AnnexTransportError.malformedResponse }
            return choices
        }
        offers = try choices(fields["offers"], limit: 256)
        if let responseID {
            let response = try RemoteWorkflowJSON.object(fields["response"])
            guard response["id"] == .string(responseID) else { throw AnnexTransportError.malformedResponse }
            agents = try choices(response["agents"], limit: 256); projects = try choices(response["projects"], limit: 4096)
        } else {
            guard fields["response"] == nil else { throw AnnexTransportError.malformedResponse }
            agents = []; projects = []
        }
    }
}

struct CompanionHandoffToolResult: Sendable, Equatable {
    let isError: Bool
    let messages: [String]
    init(json: AnnexJSON) throws {
        let fields = try RemoteWorkflowJSON.object(json)
        isError = try fields["isError"].map(RemoteWorkflowJSON.bool) ?? false
        messages = try RemoteWorkflowJSON.array(fields["content"], max: 100).map { value in
            let block = try RemoteWorkflowJSON.object(value)
            guard block["type"] == .string("text") else { throw AnnexTransportError.malformedResponse }
            return try RemoteWorkflowJSON.text(block["text"], max: 65536)
        }
    }
}

struct CompanionGroupRolesView: Sendable, Equatable {
    typealias Mode = AnnexGroupRoleChange.Mode
    struct Own: Sendable, Equatable { let deliver: Mode; let wake: Mode; let actions: Mode }
    struct Holder: Identifiable, Sendable, Equatable {
        var id: String { agentID }
        let agentID: String
        let lead: Mode
        let admin: Mode
    }
    let revision: String
    let groupID: String
    let own: Own
    let holders: [Holder]
    init(json: AnnexJSON, groupID: String) throws {
        let fields = try RemoteWorkflowJSON.object(json, keys: ["version", "capability", "revision", "groupProjectId", "own", "holders"])
        guard fields["version"] == .integer(1), fields["capability"] == .string("human-group-roles-v1"),
              fields["groupProjectId"] == .string(groupID) else { throw AnnexTransportError.malformedResponse }
        revision = try RemoteWorkflowJSON.text(fields["revision"])
        guard AnnexGroupRoleChange.validRevision(revision) else { throw AnnexTransportError.malformedResponse }
        self.groupID = groupID
        func mode(_ value: AnnexJSON?) throws -> Mode {
            guard let mode = value?.string.flatMap(Mode.init(rawValue:)) else { throw AnnexTransportError.malformedResponse }; return mode
        }
        let own = try RemoteWorkflowJSON.object(fields["own"], keys: ["deliver", "wake", "actions"])
        self.own = try .init(deliver: mode(own["deliver"]), wake: mode(own["wake"]), actions: mode(own["actions"]))
        guard self.own.deliver != .ask, self.own.wake != .ask, self.own.actions != .ask else { throw AnnexTransportError.malformedResponse }
        holders = try RemoteWorkflowJSON.array(fields["holders"], max: 1000).map { json in
            let holder = try RemoteWorkflowJSON.object(json, keys: ["agentId", "lead", "admin"])
            return try .init(agentID: RemoteWorkflowJSON.text(holder["agentId"]), lead: mode(holder["lead"]), admin: mode(holder["admin"]))
        }
        guard Set(holders.map(\.id)).count == holders.count else { throw AnnexTransportError.malformedResponse }
    }
}

struct CompanionGroupRoleOutcome: Sendable, Equatable {
    enum State: String, Sendable { case pending, settled }
    struct Observed: Sendable, Equatable { let lead: AnnexGroupRoleChange.Mode; let admin: AnnexGroupRoleChange.Mode; let revision: String }
    let state: State
    let applied: Bool?
    let error: String?
    let observed: Observed?
    init(json: AnnexJSON, original: AnnexGroupRoleChange) throws {
        let fields = try RemoteWorkflowJSON.object(json, keys: ["version", "operation", "change", "state", "applied", "error", "observed"])
        guard fields["version"] == .integer(1), fields["operation"] == .string(original.operation),
              fields["change"] == (try original.json), let state = fields["state"]?.string.flatMap(State.init(rawValue:)) else {
            throw AnnexTransportError.malformedResponse
        }
        self.state = state
        if fields["applied"] == .null { applied = nil } else { applied = try RemoteWorkflowJSON.bool(fields["applied"]) }
        error = try fields["error"].map { value in
            let code = try RemoteWorkflowJSON.text(value)
            guard code.hasPrefix("group_roles_"), code.utf8.count > 12, code.utf8.allSatisfy({ (97...122).contains($0) || $0 == 95 }) else { throw AnnexTransportError.malformedResponse }
            return code
        }
        observed = try fields["observed"].map { value in
            let view = try RemoteWorkflowJSON.object(value, keys: ["lead", "admin", "revision"])
            guard let lead = view["lead"]?.string.flatMap(AnnexGroupRoleChange.Mode.init(rawValue:)),
                  let admin = view["admin"]?.string.flatMap(AnnexGroupRoleChange.Mode.init(rawValue:)) else { throw AnnexTransportError.malformedResponse }
            return try .init(lead: lead, admin: admin, revision: RemoteWorkflowJSON.text(view["revision"]))
        }
        if applied == true {
            guard state == .settled, let observed, (original.role == .lead ? observed.lead : observed.admin) == original.mode else {
                throw AnnexTransportError.malformedResponse
            }
        }
    }
}

struct CompanionGroupTarget: Sendable, Equatable, Hashable { let hostID: String; let groupID: String }
struct CompanionGroupProject: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let projectID: String?
    let reach: AnnexGroupCreate.Reach?
    let isNativeHost: Bool
    init(json: AnnexJSON, hostID: String) throws {
        let fields = try RemoteWorkflowJSON.object(json)
        id = try RemoteWorkflowJSON.text(fields["id"])
        name = try RemoteWorkflowJSON.text(fields["name"], max: 4096)
        let scope = fields["scope"]
        let level = scope?["level"]?.string
        projectID = scope?["projectId"]?.string
        reach = scope?["reach"]?.string.flatMap(AnnexGroupCreate.Reach.init(rawValue:))
        let knownScope = reach != nil && (level == "app" && projectID == nil || level == "project" && projectID?.isEmpty == false)
        let nativeHost = fields["host"]?["machine"] == .null || fields["host"]?["machine"]?.string?.lowercased() == hostID.lowercased()
        let network = fields["network"]
        let nativeNetwork = network == nil || (network?["role"] == .string("host") && network?["state"] == .string("online"))
        isNativeHost = knownScope && nativeHost && nativeNetwork
    }
}
struct CompanionRemoteReadWitness: Sendable, Equatable {
    let id: UUID
    let epoch: String
    let transportID: UUID
    let revision: String
}
struct CompanionGroupRoleRead: Sendable, Equatable {
    let target: CompanionGroupTarget
    let view: CompanionGroupRolesView
    let witness: CompanionRemoteReadWitness
}
struct CompanionGroupRoleResult: Sendable, Equatable {
    let outcome: CompanionGroupRoleOutcome
    let current: CompanionGroupRoleRead?
}

struct CompanionHandoffListRead: Sendable, Equatable {
    let target: CompanionTarget
    let page: CompanionHandoffPage
    let witness: CompanionRemoteReadWitness
    let restarted: Bool
}
struct CompanionHandoffChoicesRead: Sendable, Equatable {
    let target: CompanionTarget
    let responseID: String?
    let choices: CompanionHandoffTargets
    let witness: CompanionRemoteReadWitness
}
struct CompanionGroupCreateResult: Sendable, Equatable {
    let groupID: String
    let name: String
    init(json: AnnexJSON, original: AnnexGroupCreate) throws {
        let fields = try RemoteWorkflowJSON.object(json, keys: ["version", "groupProjectId", "name", "scope"])
        guard fields["version"] == .integer(1) else { throw AnnexTransportError.malformedResponse }
        groupID = try RemoteWorkflowJSON.text(fields["groupProjectId"])
        name = try RemoteWorkflowJSON.text(fields["name"], max: 100)
        let scope = try RemoteWorkflowJSON.object(fields["scope"], keys: ["level", "projectId", "reach"])
        guard name == original.name.trimmingCharacters(in: .whitespacesAndNewlines),
              scope["level"] == .string(original.projectID == nil ? "app" : "project"),
              scope["projectId"] == original.projectID.map(AnnexJSON.string), scope["reach"] == .string(original.reach.rawValue) else {
            throw AnnexTransportError.malformedResponse
        }
    }
}

enum CompanionRemoteWorkflow: Hashable, Sendable {
    case handoff(CompanionTarget), groupCreate(String), groupRole(CompanionGroupTarget)
    var hostID: String {
        switch self { case .handoff(let target): target.hostID; case .groupCreate(let host): host; case .groupRole(let target): target.hostID }
    }
}
