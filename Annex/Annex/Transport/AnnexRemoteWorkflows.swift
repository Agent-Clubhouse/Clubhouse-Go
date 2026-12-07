import Foundation

nonisolated public struct AnnexHandoffCapability: Decodable, Sendable {
    public let version: Int
    public let capability: String
    public let enabled: Bool
    public let listPath: String
    public let targetsPath: String
    public let commandPath: String
    public let commands: [String]
    public let pageSize: Int
    public let refresh: String
    public let targetsAdvisory: Bool
    public var isSupported: Bool {
        version == 1 && capability == "mobile-handoffs-v1" && enabled &&
        listPath == "/api/v1/mobile/agents/{agentId}/handoffs" &&
        targetsPath == "/api/v1/mobile/agents/{agentId}/handoff-targets" &&
        commandPath == "/api/v1/mobile/commands" && pageSize == 50 && refresh == "poll" && targetsAdvisory &&
        ["handoff.offer", "handoff.respond", "handoff.cancel"].allSatisfy(commands.contains)
    }
}

nonisolated public struct AnnexGroupCreateCapability: Decodable, Sendable {
    public let version: Int
    public let capability: String
    public let command: String
    public let submitPath: String
    public let outcomePath: String
    public let pairedDesktopOnly: Bool
    public let resultOnGetOnly: Bool
    public var isSupported: Bool {
        version == 1 && capability == "human-group-create-v1" && command == "group.create" &&
        submitPath == "/api/v1/mobile/commands?receiptVersion=1" &&
        outcomePath == "/api/v1/mobile/command-receipt?epoch={epoch}&commandId={commandId}" &&
        pairedDesktopOnly && resultOnGetOnly
    }
}

nonisolated public struct AnnexGroupRolesCapability: Decodable, Sendable {
    public let version: Int
    public let capability: String
    public let path: String
    public let outcomePath: String
    public let methods: [String]
    public let outcomeMethod: String
    public let phoneAllowed: Bool
    public let localDesktopOnly: Bool
    public var isSupported: Bool {
        version == 1 && capability == "human-group-roles-v1" && phoneAllowed && localDesktopOnly &&
        path == "/api/v1/group-projects/{groupProjectId}/roles" &&
        outcomePath == "/api/v1/group-projects/{groupProjectId}/roles/operations/{operation}" &&
        Set(methods) == ["GET", "POST"] && outcomeMethod == "GET"
    }
}

nonisolated public struct AnnexGroupCreate: Sendable, Equatable {
    public enum Reach: String, Sendable { case local, network }
    public let name: String
    public let projectID: String?
    public let reach: Reach
    public let autoJoin: Bool
    public let includeLinkedComputers: Bool
    public init(name: String, projectID: String? = nil, reach: Reach = .local, autoJoin: Bool = true, includeLinkedComputers: Bool = false) {
        self.name = name; self.projectID = projectID; self.reach = reach
        self.autoJoin = autoJoin; self.includeLinkedComputers = includeLinkedComputers
    }
    var fields: [String: AnnexJSON] {
        get throws {
            guard Self.text(name), name.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count <= 100,
                  projectID.map(Self.text) != false else { throw AnnexTransportError.malformedResponse }
            var scope: [String: AnnexJSON] = ["level": .string(projectID == nil ? "app" : "project"), "reach": .string(reach.rawValue)]
            if let projectID { scope["projectId"] = .string(projectID) }
            return ["name": .string(name), "scope": .object(scope), "membership": .object([
                "autoJoin": .bool(autoJoin), "includeLinkedComputers": .bool(includeLinkedComputers)
            ])]
        }
    }
    private static func text(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf16.count <= 256 &&
        value.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 }
    }
}

nonisolated public enum AnnexHandoffIntent: Sendable, Equatable {
    public enum Mode: String, Sendable { case branch, worktree }
    case offer(to: String, task: String, brief: String, mode: Mode)
    case respond(id: String, accept: Bool, reason: String? = nil, targetAgent: String? = nil, targetProject: String? = nil)
    case cancel(id: String, reason: String? = nil)
    public var commandType: String {
        switch self { case .offer: "handoff.offer"; case .respond: "handoff.respond"; case .cancel: "handoff.cancel" }
    }
    var fields: [String: AnnexJSON] {
        get throws {
            switch self {
            case .offer(let to, let task, let brief, let mode):
                guard Self.text(to, max: 256), Self.text(task, max: 256), Self.text(brief, max: 16000) else { throw AnnexTransportError.malformedResponse }
                return ["to": .string(to), "task": .string(task), "brief": .string(brief), "mode": .string(mode.rawValue)]
            case .respond(let id, let accept, let reason, let agent, let project):
                guard Self.validID(id), reason.map({ Self.text($0, max: 512) }) != false,
                      agent.map({ Self.text($0, max: 256) }) != false, project.map({ Self.text($0, max: 4096) }) != false,
                      accept || (agent == nil && project == nil), project == nil || agent == "new_helper",
                      agent != "new_helper" || project != nil else { throw AnnexTransportError.malformedResponse }
                var value: [String: AnnexJSON] = ["id": .string(id), "accept": .bool(accept)]
                if let reason { value["reason"] = .string(reason) }
                if let agent { value["target_agent"] = .string(agent) }
                if let project { value["target_project"] = .string(project) }
                return value
            case .cancel(let id, let reason):
                guard Self.validID(id), reason.map({ Self.text($0, max: 512) }) != false else { throw AnnexTransportError.malformedResponse }
                var value: [String: AnnexJSON] = ["id": .string(id)]
                if let reason { value["reason"] = .string(reason) }
                return value
            }
        }
    }
    static func text(_ value: String, max: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf16.count <= max && !value.contains("\0")
    }
    public static func validID(_ value: String) -> Bool {
        guard value.utf8.count == 36, value == value.lowercased(), UUID(uuidString: value) != nil else { return false }
        let bytes = Array(value.utf8)
        return (49...56).contains(bytes[14]) && [56, 57, 97, 98].contains(bytes[19])
    }
}

nonisolated public struct AnnexGroupRoleChange: Sendable, Equatable {
    public enum Role: String, Sendable, CaseIterable { case lead, admin }
    public enum Mode: String, Sendable, CaseIterable { case allow, ask, off }
    public let operation: String
    public let groupID: String
    public let agentID: String
    public let role: Role
    public let mode: Mode
    public let revision: String
    public init(operation: String, groupID: String, agentID: String, role: Role, mode: Mode, revision: String) {
        self.operation = operation; self.groupID = groupID; self.agentID = agentID
        self.role = role; self.mode = mode; self.revision = revision
    }
    public var json: AnnexJSON {
        get throws {
            guard Self.validOperationID(operation), Self.validText(groupID), Self.validText(agentID), Self.validRevision(revision) else {
                throw AnnexTransportError.malformedResponse
            }
            return .object(["version": .integer(1), "operation": .string(operation), "groupProjectId": .string(groupID),
                "agentId": .string(agentID), "role": .string(role.rawValue), "mode": .string(mode.rawValue), "revision": .string(revision)])
        }
    }
    public static func validRevision(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    public static func validOperationID(_ value: String) -> Bool {
        value.utf8.count == 36 && value == value.lowercased() && UUID(uuidString: value) != nil
    }
    private static func validText(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf16.count <= 256 &&
        value.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 }
    }
}
