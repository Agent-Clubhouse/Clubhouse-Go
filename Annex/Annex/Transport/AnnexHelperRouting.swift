import Foundation

/// Revisioned helper routing writes. UI gates scopes and modes using the capability.
nonisolated public struct AnnexHelperRoutingUpdate: Decodable, Sendable, Equatable {
    public struct Cell: Decodable, Sendable, Equatable {
        public var provider: String
        public var difficulty: String
        public var model: String
        public var effort: String?
        public init(provider: String, difficulty: String, model: String, effort: String?) {
            self.provider = provider; self.difficulty = difficulty; self.model = model; self.effort = effort
        }
        var json: AnnexJSON { .object(["provider": .string(provider), "difficulty": .string(difficulty), "model": .string(model), "effort": effort.map(AnnexJSON.string) ?? .null]) }
    }
    public struct Reset: Decodable, Sendable, Equatable {
        public var provider: String?
        public var difficulty: String?
        public init(provider: String? = nil, difficulty: String? = nil) { self.provider = provider; self.difficulty = difficulty }
        var json: AnnexJSON {
            var fields: [String: AnnexJSON] = [:]
            if let provider { fields["provider"] = .string(provider) }
            if let difficulty { fields["difficulty"] = .string(difficulty) }
            return .object(fields)
        }
    }
    public enum AutoValue: Decodable, Sendable, Equatable {
        case enabled(Bool), off, inherit
        public init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if value.decodeNil() { self = .inherit }
            else if let enabled = try? value.decode(Bool.self) { self = .enabled(enabled) }
            else if try value.decode(String.self) == "off" { self = .off }
            else { throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unknown Auto setting") }
        }
        var json: AnnexJSON { switch self { case .enabled(let value): .bool(value); case .off: .string("off"); case .inherit: .null } }
    }
    /// Closed v1 schema: whole percentage points retained for the two measured providers.
    public struct AutoBudgetPolicy: Decodable, Sendable, Equatable {
        public var version: Int = 1
        public var enabled: Bool
        public var reserves: [String: Int]
        public init(enabled: Bool, reserves: [String: Int]) { self.enabled = enabled; self.reserves = reserves }
        public init(from decoder: Decoder) throws {
            let raw = try AnnexJSON(from: decoder)
            guard case .object(let fields) = raw, Set(fields.keys) == Set(["version", "enabled", "reserves"]),
                  raw["version"] == .integer(1), case .bool(let enabled)? = raw["enabled"],
                  case .object(let values)? = raw["reserves"] else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid Auto budget policy"))
            }
            let reserves = values.compactMapValues { $0.integer.flatMap(Int.init(exactly:)) }
            self.init(enabled: enabled, reserves: reserves)
            guard reserves.count == values.count, isValid else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid Auto budget reserves"))
            }
        }
        public var isValid: Bool {
            version == 1 && Set(reserves.keys) == Set(["claude-code", "codex-cli"])
                && reserves.values.allSatisfy { (0...100).contains($0) }
        }
        var json: AnnexJSON { .object(["version": .integer(Int64(version)), "enabled": .bool(enabled),
            "reserves": .object(reserves.mapValues { .integer(Int64($0)) })]) }
    }
    public var autoBudgetPolicy: AutoBudgetPolicy?
    public var projectId: String?
    public var auto: AutoValue?
    public var copilotAuto: Bool?
    public var revision: String
    public var scope: String
    public var cells: [Cell]?
    public var reset: Reset?
    public init(revision: String, scope: String = "app", cells: [Cell]? = nil, reset: Reset? = nil, projectId: String? = nil, auto: AutoValue? = nil, copilotAuto: Bool? = nil, autoBudgetPolicy: AutoBudgetPolicy? = nil) {
        self.projectId = projectId; self.auto = auto
        self.copilotAuto = copilotAuto; self.autoBudgetPolicy = autoBudgetPolicy
        self.revision = revision; self.scope = scope; self.cells = cells; self.reset = reset
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        revision = try c.decode(String.self, forKey: .revision)
        scope = try c.decode(String.self, forKey: .scope)
        cells = try c.decodeIfPresent([Cell].self, forKey: .cells)
        reset = try c.decodeIfPresent(Reset.self, forKey: .reset)
        projectId = try c.decodeIfPresent(String.self, forKey: .projectId)
        auto = c.contains(.auto) ? try c.decode(AutoValue.self, forKey: .auto) : nil
        copilotAuto = try c.decodeIfPresent(Bool.self, forKey: .copilotAuto)
        autoBudgetPolicy = try c.decodeIfPresent(AutoBudgetPolicy.self, forKey: .autoBudgetPolicy)
    }
    private enum CodingKeys: String, CodingKey { case revision, scope, cells, reset, projectId, auto, copilotAuto, autoBudgetPolicy }
    var fields: [String: AnnexJSON] {
        var fields: [String: AnnexJSON] = ["revision": .string(revision), "scope": .string(scope)]
        if let projectId { fields["projectId"] = .string(projectId) }
        if let auto { fields["auto"] = auto.json }
        if let copilotAuto { fields["copilotAuto"] = .bool(copilotAuto) }
        if let autoBudgetPolicy { fields["autoBudgetPolicy"] = autoBudgetPolicy.json }
        if let cells { fields["cells"] = .array(cells.map(\.json)) }
        if let reset { fields["reset"] = reset.json }
        return fields
    }
}

extension AnnexCapabilities {
    nonisolated public struct HelperRouting: Decodable, Sendable, Equatable {
        public let version: Int
        public let path: String
        public let modes: [String]
        public let scopes: [String]
        public let quota: Bool
        public let commands: [String]
        public let difficulties: [String]
        public let levels: [String]?
        public let presetProviders: [String]?
        public let autoCandidates: [String]?
        public let lastResortCandidates: [String]?
        public let copilotAuto: Bool?
        public var presetLevels: [String] { levels ?? difficulties }
        public let reasons: [String]
        public let fallbacks: [String]
        public let cellStates: [String]
        public let autoOffReasons: [String]?
        public let skipped: [String]?
        public let quotaStates: [String]?
        public let unknownReasons: [String]?
        public let quotaSources: [String]?
        public var canUpdate: Bool { version == 1 && commands.contains("helperRouting.update") && (canEditPresets || modes.contains("auto")) }
        public var supportsPresets: Bool { version == 1 && modes.contains("preset") }
        public var canEditPresets: Bool { supportsPresets && scopes.contains("app") && commands.contains("helperRouting.update") }
    }
}
