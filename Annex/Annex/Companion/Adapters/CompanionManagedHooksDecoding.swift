import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

// The managed-hook review route's closed JSON: an unknown, missing or mistyped field refuses the whole document.

private nonisolated enum HookWire {
    typealias Failure = CompanionManagedHookError
    static let maximumSafeInteger: Int64 = 9_007_199_254_740_991

    static func fields(_ value: AnnexJSON?, _ required: Set<String>, optional: Set<String> = []) throws -> [String: AnnexJSON] {
        guard case .object(let fields)? = value else { throw Failure.invalid }
        let keys = Set(fields.keys)
        guard required.isSubset(of: keys), keys.isSubset(of: required.union(optional)) else { throw Failure.invalid }
        return fields
    }
    static func check(_ condition: Bool) throws { if !condition { throw Failure.invalid } }

    static func array(_ value: AnnexJSON?, max: Int) throws -> [AnnexJSON] {
        guard case .array(let rows)? = value, rows.count <= max else { throw Failure.invalid }
        return rows
    }
    static func bool(_ value: AnnexJSON?) throws -> Bool {
        guard case .bool(let bool)? = value else { throw Failure.invalid }
        return bool
    }
    static func integer(_ value: AnnexJSON?, min: Int64 = 0, max: Int64 = maximumSafeInteger) throws -> Int {
        guard case .integer(let number)? = value, number >= min, number <= max else { throw Failure.invalid }
        return Int(number)
    }
    /// Bounded text with no other rule, as the review's own descriptive fields.
    static func text(_ value: AnnexJSON?, max: Int = 4096) throws -> String {
        guard let text = value?.string, text.utf16.count <= max else { throw Failure.invalid }
        return text
    }
    /// The same text, with hidden characters spelled out for display.
    static func shown(_ value: AnnexJSON?, max: Int = 4096) throws -> String { CompanionManagedHookText.inline(try text(value, max: max)) }
    static func shownTexts(_ value: AnnexJSON?) throws -> [String] { try array(value, max: 128).map { try shown($0) } }
    static func nullable<T>(_ value: AnnexJSON?, _ read: (AnnexJSON) throws -> T) throws -> T? {
        guard let value else { throw Failure.invalid }
        return value == .null ? nil : try read(value)
    }
    static func one<T: RawRepresentable>(_ value: AnnexJSON?) throws -> T where T.RawValue == String {
        guard let result = value?.string.flatMap(T.init(rawValue:)) else { throw Failure.invalid }
        return result
    }
    @discardableResult static func choice(_ value: AnnexJSON?, _ choices: Set<String>) throws -> String {
        guard let text = value?.string, choices.contains(text) else { throw Failure.invalid }
        return text
    }

    static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
    static func isIdentifier(_ text: String, max: Int = 128) -> Bool {
        let bytes = Array(text.utf8)
        guard let first = bytes.first, bytes.count <= max, isAlphanumeric(first),
              bytes.allSatisfy({ isAlphanumeric($0) || "_.:-".utf8.contains($0) }) else { return false }
        return text != "constructor" && text != "prototype"
    }
    static func isDigest(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    @discardableResult static func identifier(_ value: AnnexJSON?, max: Int = 128) throws -> String {
        guard let text = value?.string, isIdentifier(text, max: max) else { throw Failure.invalid }
        return text
    }
    @discardableResult static func identifiers(_ value: AnnexJSON?, max: Int = 1000) throws -> [String] {
        try array(value, max: max).map { try identifier($0) }
    }
    @discardableResult static func sha(_ value: AnnexJSON?) throws -> String {
        guard let text = value?.string, isDigest(text) else { throw Failure.invalid }
        return text
    }
    static func planDigest(_ value: AnnexJSON?) throws -> String {
        let fields = try Self.fields(value, ["version", "algorithm", "sha256"])
        try check(fields["version"] == .integer(1) && fields["algorithm"] == .string("sha256"))
        return try sha(fields["sha256"])
    }
    static func environmentNames(_ value: AnnexJSON?) throws {
        for name in try array(value, max: 128) {
            guard let bytes = name.string.map({ Array($0.utf8) }), let first = bytes.first, bytes.count <= 128,
                  first == 95 || isAlphanumeric(first) && !(48...57).contains(first),
                  bytes.allSatisfy({ $0 == 95 || isAlphanumeric($0) }) else { throw Failure.invalid }
        }
    }

    /// Printable plan text that names no absolute, home or drive path.
    static func planText(_ value: AnnexJSON?, max: Int = 128) throws -> String {
        guard let text = value?.string, !text.isEmpty, text.utf16.count <= max else { throw Failure.invalid }
        let bytes = Array(text.utf8)
        try check(!bytes.contains { $0 < 32 || $0 == 127 })
        let slash = UInt8(ascii: "/"), backslash = UInt8(ascii: "\\")
        for at in bytes.indices where at == 0 || " \"'=".utf8.contains(bytes[at - 1]) {
            let next = at + 1 < bytes.count ? bytes[at + 1] : nil
            let isSeparator = next == slash || next == backslash
            if bytes[at] == slash, next != slash { throw Failure.invalid }
            if bytes[at] == backslash, next == backslash { throw Failure.invalid }
            if bytes[at] == UInt8(ascii: "~"), isSeparator { throw Failure.invalid }
            if isAlphanumeric(bytes[at]), bytes[at] > 57, next == UInt8(ascii: ":"), at + 2 < bytes.count,
               bytes[at + 2] == slash || bytes[at + 2] == backslash { throw Failure.invalid }
        }
        return text
    }
    /// Path components, or nil unless the path is relative and stays inside its bundle.
    static func relativeComponents(_ path: String) -> [ArraySlice<UInt8>]? {
        let bytes = Array(path.utf8)
        guard !bytes.contains(where: { "\\:~".utf8.contains($0) }) else { return nil }
        let parts = bytes.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        return parts.allSatisfy { !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) } ? parts : nil
    }
    private static let reservedNames: Set<String> = Set(["con", "prn", "aux", "nul"]
        + (0...9).flatMap { ["com\($0)", "lpt\($0)"] })
    static func member(_ value: AnnexJSON?) throws {
        let path = try planText(value, max: 1024)
        // Swift compares canonically equivalent strings as equal, so compare the bytes.
        guard path.utf8.elementsEqual(path.precomposedStringWithCanonicalMapping.utf8),
              let parts = relativeComponents(path), parts.count <= 16 else { throw Failure.invalid }
        for part in parts {
            try check(part.last != UInt8(ascii: ".") && part.last != UInt8(ascii: " "))
            let stem = part.prefix { $0 != UInt8(ascii: ".") }
            try check(!reservedNames.contains(String(decoding: stem, as: UTF8.self).lowercased()))
        }
    }
    static func planFile(_ value: AnnexJSON) throws {
        let file = try Self.fields(value, ["path", "sha256", "bytes", "executable", "mode"])
        try member(file["path"]); try sha(file["sha256"])
        _ = try integer(file["bytes"], max: 5 * 1024 * 1024)
        try check(file["mode"] == .string(try bool(file["executable"]) ? "0500" : "0400"))
    }
    static func repositoryURL(_ value: AnnexJSON) throws {
        let text = try planText(value, max: 2048)
        guard let url = URLComponents(string: text), url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { throw Failure.invalid }
    }
}

// MARK: Request

nonisolated extension CompanionManagedHookRequest {
    /// The exact closed body, checked against the computer's own rules before anything is sent.
    func wireBody() throws -> Data {
        var fields: [String: AnnexJSON] = ["version": .integer(1)]
        func add(_ action: String, key: CompanionManagedHookStatus.Key) throws {
            try HookWire.check(HookWire.isIdentifier(key.pluginID) && HookWire.isIdentifier(key.constituentKey))
            fields["action"] = .string(action)
            fields["pluginId"] = .string(key.pluginID)
            fields["constituentKey"] = .string(key.constituentKey)
        }
        func add(_ action: String, pin: CompanionManagedHookPin) throws {
            try add(action, key: pin.key)
            try HookWire.check(HookWire.isIdentifier(pin.reviewID) && HookWire.isDigest(pin.expectedDigest))
            fields["reviewId"] = .string(pin.reviewID)
            fields["expectedDigest"] = .string(pin.expectedDigest)
        }
        switch self {
        case .status: fields["action"] = .string("status")
        case .propose(let key): try add("propose", key: key)
        case .review(let pin): try add("review", pin: pin)
        case .deny(let pin): try add("deny", pin: pin)
        case .revoke(let pin): try add("revoke", pin: pin)
        case .cancel(let pin): try add("cancel", pin: pin)
        case .chunk(let pin, let inspectionID, let offset):
            try add("chunk", pin: pin)
            try HookWire.check(HookWire.isIdentifier(inspectionID) && offset >= 0)
            fields["inspectionId"] = .string(inspectionID)
            fields["offset"] = .integer(Int64(offset))
        case .approve(let approval):
            try add("approve", pin: approval.pin)
            try HookWire.check(HookWire.isIdentifier(approval.inspectionID) && HookWire.isIdentifier(approval.contentProof))
            fields["inspectionId"] = .string(approval.inspectionID)
            fields["contentProof"] = .string(approval.contentProof)
        }
        let body = try JSONEncoder().encode(AnnexJSON.object(fields))
        try HookWire.check(body.count <= CompanionManagedHookLimits.requestBytes)
        return body
    }

    /// Whether this reply answers this request, for the hook it named.
    fileprivate func accepts(_ reply: CompanionManagedHookReply) -> Bool {
        switch (self, reply) {
        case (.status, .statuses), (.review, .inspection), (.chunk, .chunk): true
        case (.propose, .status(let row)), (.approve, .status(let row)), (.deny, .status(let row)),
             (.revoke, .status(let row)), (.cancel, .status(let row)): row.key == key
        default: false
        }
    }
}

// MARK: Replies

nonisolated extension CompanionManagedHookStatus {
    init(json: AnnexJSON) throws {
        let fields = try HookWire.fields(json, ["pluginId", "constituentKey", "executionPlanDigest", "state", "registration",
                                                "lastInvocation", "capability", "reason", "reviewId", "expiresAt"])
        self.init(key: CompanionManagedHookStatus.Key(pluginID: try HookWire.identifier(fields["pluginId"]),
                             constituentKey: try HookWire.identifier(fields["constituentKey"])),
                  planDigest: try HookWire.planDigest(fields["executionPlanDigest"]),
                  state: try HookWire.one(fields["state"]), registration: try HookWire.one(fields["registration"]),
                  lastInvocation: try HookWire.one(fields["lastInvocation"]), capability: try HookWire.one(fields["capability"]),
                  reason: try HookWire.one(fields["reason"]),
                  reviewID: try HookWire.nullable(fields["reviewId"]) { try HookWire.identifier($0) },
                  expiresAt: try HookWire.nullable(fields["expiresAt"]) { try Self.date($0) })
    }
    fileprivate static func date(_ value: AnnexJSON?) throws -> Date {
        Date(timeIntervalSince1970: Double(try HookWire.integer(value)) / 1000)
    }
}

nonisolated extension CompanionManagedHookReply {
    /// What the computer must say about itself. Any other value is a contract this version doesn't know.
    static let capabilities: AnnexJSON = .object([
        "version": .integer(1), "metadata": .bool(true), "contentInspection": .bool(true),
        "propose": .bool(true), "review": .bool(true), "deny": .bool(true), "revoke": .bool(true), "cancel": .bool(true),
        "approve": .string("requires_admitted_tuple"), "execution": .string("requires_admitted_tuple"),
        "portableApproval": .bool(false), "implicitMutationFallback": .bool(false),
        "path": .string("/api/v1/projects/{projectId}/agents/{agentId}/managed-hooks"),
        "chunkBytes": .integer(Int64(CompanionManagedHookLimits.chunkBytes)),
        "completeContentRequired": .bool(true), "unsupportedProductionTuples": .bool(true)
    ])

    /// Decodes a 200 reply. The reply's own `error` branch is thrown.
    init(wire data: Data) throws {
        guard data.count <= CompanionManagedHookLimits.replyBytes,
              let json = try? JSONDecoder().decode(AnnexJSON.self, from: data) else { throw CompanionManagedHookError.invalid }
        let fields = try HookWire.fields(json, ["version", "capabilities"],
                                         optional: ["statuses", "status", "inspection", "chunk", "error"])
        try HookWire.check(fields.count == 3 && fields["version"] == .integer(1) && fields["capabilities"] == Self.capabilities)
        if let rows = fields["statuses"] {
            let statuses = try HookWire.array(rows, max: CompanionManagedHookLimits.statuses).map(CompanionManagedHookStatus.init(json:))
            try HookWire.check(Set(statuses.map(\.key)).count == statuses.count)
            self = .statuses(statuses)
        } else if let row = fields["status"] {
            self = .status(try CompanionManagedHookStatus(json: row))
        } else if let value = fields["inspection"] {
            let inspection = try HookWire.fields(value, ["id", "size", "sha256", "expiresAt"])
            self = .inspection(CompanionManagedHookInspection(id: try HookWire.identifier(inspection["id"]),
                                     size: try HookWire.integer(inspection["size"], min: 1, max: Int64(CompanionManagedHookLimits.reviewBytes)),
                                     sha256: try HookWire.sha(inspection["sha256"]),
                                     expiresAt: try CompanionManagedHookStatus.date(inspection["expiresAt"])))
        } else if let value = fields["chunk"] {
            self = .chunk(try Self.decodeChunk(value))
        } else {
            switch try HookWire.choice(fields["error"], ["unsupported", "stale", "unavailable", "invalid"]) {
            case "unsupported": throw CompanionManagedHookError.unsupported
            case "stale": throw CompanionManagedHookError.stale
            case "unavailable": throw CompanionManagedHookError.unavailable
            default: throw CompanionManagedHookError.invalid
            }
        }
    }

    private static func decodeChunk(_ value: AnnexJSON) throws -> CompanionManagedHookChunk {
        let fields = try HookWire.fields(value, ["offset", "data", "nextOffset", "complete"], optional: ["contentProof"])
        let limit = Int64(CompanionManagedHookLimits.reviewBytes)
        let offset = try HookWire.integer(fields["offset"], max: limit)
        let next = try HookWire.integer(fields["nextOffset"], min: Int64(offset), max: limit)
        let complete = try HookWire.bool(fields["complete"])
        try HookWire.check(complete == (fields["contentProof"] != nil))
        guard let encoded = fields["data"]?.string, encoded.utf8.count <= (CompanionManagedHookLimits.chunkBytes + 2) / 3 * 4,
              let data = Data(base64Encoded: encoded) else { throw CompanionManagedHookError.invalid }
        return CompanionManagedHookChunk(offset: offset, data: data, nextOffset: next, isComplete: complete,
                     contentProof: complete ? try HookWire.identifier(fields["contentProof"]) : nil)
    }
}

// MARK: Review content

nonisolated extension CompanionManagedHookReview {
    /// Also prepares all displayed text, so this belongs off the main actor: a review can be megabytes long.
    init(wire data: Data) throws {
        guard let json = try? JSONDecoder().decode(AnnexJSON.self, from: data) else { throw CompanionManagedHookError.invalid }
        let fields = try HookWire.fields(json, ["finalPlan", "status", "event", "cadence", "matcher", "projectedMatcher", "nativeMapping",
            "sourceContract", "projectedInput", "projectedOutput", "command", "args", "interpreter", "timeoutSeconds", "asynchronous",
            "failure", "cwd", "envNames", "writableBindings", "restrictions", "files"])
        let status = try CompanionManagedHookStatus(json: fields["status"] ?? .null)
        let plan = try CompanionManagedHookPlan(json: fields["finalPlan"] ?? .null)
        try HookWire.check(plan.proposedDigest == status.planDigest && fields["failure"] == .string("deny"))
        let files = try HookWire.array(fields["files"], max: 1000).map(Self.file)
        try HookWire.check(Set(files.map { $0.path.lowercased() }).count == files.count)
        self.init(plan: plan, status: status, event: try HookWire.shown(fields["event"]), cadence: try HookWire.shown(fields["cadence"]),
                  matcher: try Self.matcher(fields["matcher"]),
                  projectedMatcher: try HookWire.nullable(fields["projectedMatcher"]) { try Self.matcher($0) },
                  nativeMapping: try HookWire.nullable(fields["nativeMapping"]) { try HookWire.shown($0) },
                  sourceContract: try HookWire.shown(fields["sourceContract"]), projectedInput: try HookWire.shown(fields["projectedInput"]),
                  projectedOutput: try HookWire.shown(fields["projectedOutput"]), command: CompanionManagedHookText(try HookWire.text(fields["command"])),
                  args: try HookWire.array(fields["args"], max: 128).map { CompanionManagedHookText(try HookWire.text($0)) },
                  interpreter: try HookWire.shown(fields["interpreter"]),
                  timeoutSeconds: try HookWire.integer(fields["timeoutSeconds"], min: 1, max: 60),
                  isAsynchronous: try HookWire.bool(fields["asynchronous"]),
                  cwd: try HookWire.choice(fields["cwd"], ["bundle-root", "worktree"]), envNames: try HookWire.shownTexts(fields["envNames"]),
                  writableBindings: try HookWire.shownTexts(fields["writableBindings"]), restrictions: try HookWire.shownTexts(fields["restrictions"]),
                  files: files)
    }

    private static func matcher(_ value: AnnexJSON?) throws -> CompanionManagedHookMatcher {
        let fields = try HookWire.fields(value, ["language"], optional: ["dialect", "pattern"])
        return CompanionManagedHookMatcher(language: try HookWire.choice(fields["language"], ["all", "exact", "regex"]),
                     dialect: try fields["dialect"].map { try HookWire.shown($0, max: 128) },
                     pattern: try fields["pattern"].map { try HookWire.shown($0, max: 128) })
    }

    /// Each file's digest covers its decoded bytes, so it's checked here rather than only displayed.
    private static func file(_ value: AnnexJSON) throws -> CompanionManagedHookFile {
        let fields = try HookWire.fields(value, ["path", "encoding", "content", "sha256", "executable"])
        let path = try HookWire.text(fields["path"], max: 1024)
        guard HookWire.relativeComponents(path) != nil, let source = fields["content"]?.string,
              source.utf16.count <= 8 * 1024 * 1024 else { throw CompanionManagedHookError.invalid }
        let isText = try HookWire.choice(fields["encoding"], ["utf8", "base64"]) == "utf8"
        guard let bytes = isText ? Data(source.utf8) : Data(base64Encoded: source) else { throw CompanionManagedHookError.invalid }
        let digest = try HookWire.sha(fields["sha256"])
        guard CompanionManagedHookDigest.sha256(bytes) == digest else { throw CompanionManagedHookError.contentMismatch }
        return CompanionManagedHookFile(path: path, shownPath: CompanionManagedHookText.inline(path),
                     content: isText ? .text(CompanionManagedHookText(source)) : .binary, byteCount: bytes.count, sha256: digest,
                     isExecutable: try HookWire.bool(fields["executable"]))
    }
}

nonisolated extension CompanionManagedHookPlan {
    init(json: AnnexJSON) throws {
        let plan = try HookWire.fields(json, ["version", "target", "digestContext", "provenance", "selections", "plugins", "projection",
                                              "protectedComposition", "nativeIsolation"])
        try HookWire.check(plan["version"] == .integer(1))
        let target = try HookWire.fields(plan["target"], ["provider", "runtime", "platform", "adapterVersion"])
        let provider = try HookWire.identifier(target["provider"]), runtime = try HookWire.identifier(target["runtime"])
        _ = try HookWire.integer(target["adapterVersion"], min: 1)
        let digests = try HookWire.fields(plan["digestContext"], ["previous", "proposed"])

        try Self.provenance(plan["provenance"])
        let selections = try HookWire.array(plan["selections"], max: 200).map { row in
            let row = try HookWire.fields(row, ["id", "enabled", "excludedConstituents"])
            _ = try HookWire.bool(row["enabled"]); try HookWire.identifiers(row["excludedConstituents"])
            return try HookWire.identifier(row["id"])
        }
        try HookWire.check(try HookWire.array(plan["plugins"], max: 200).map(Self.plugin) == selections)
        let isBlocked = try Self.projection(plan["projection"])
        try Self.composition(plan["protectedComposition"], provider: provider)
        try Self.isolation(plan["nativeIsolation"], runtime: runtime)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        self.init(provider: provider, runtime: runtime, platform: try HookWire.identifier(target["platform"]),
                  previousDigest: try HookWire.nullable(digests["previous"]) { try HookWire.planDigest($0) },
                  proposedDigest: try HookWire.planDigest(digests["proposed"]), isBlocked: isBlocked,
                  snapshot: CompanionManagedHookText(String(decoding: try encoder.encode(json), as: UTF8.self)))
    }

    private static func provenance(_ value: AnnexJSON?) throws {
        for row in try HookWire.array(value, max: 200) {
            let row = try HookWire.fields(row, ["pluginId", "format", "importerVersion", "manifestSha256", "sourceSnapshotSha256",
                                                "repositoryUrl", "commit"])
            try HookWire.identifier(row["pluginId"])
            try HookWire.choice(row["format"], ["claude-code", "antigravity", "clubhouse"])
            _ = try HookWire.integer(row["importerVersion"], min: 1)
            try HookWire.sha(row["manifestSha256"]); try HookWire.sha(row["sourceSnapshotSha256"])
            _ = try HookWire.nullable(row["repositoryUrl"]) { try HookWire.repositoryURL($0) }
            _ = try HookWire.nullable(row["commit"]) { try HookWire.identifier($0) }
        }
    }

    private static func plugin(_ value: AnnexJSON) throws -> String {
        let row = try HookWire.fields(value, ["id", "revision", "scope", "integrity", "constituents", "inventory"])
        let revision = try HookWire.nullable(row["revision"]) { try HookWire.integer($0, min: 1) }
        let scope = try HookWire.nullable(row["scope"]) { try HookWire.choice($0, ["app", "project"]) }
        let integrity = try HookWire.choice(row["integrity"], ["verified", "missing", "corrupt"])
        try HookWire.check(integrity != "verified" || revision != nil && scope != nil)
        for constituent in try HookWire.array(row["constituents"], max: 1000) {
            let constituent = try HookWire.fields(constituent, ["key", "kind", "assetId", "revision", "sha256"])
            try HookWire.identifier(constituent["key"]); try HookWire.identifier(constituent["assetId"])
            try HookWire.choice(constituent["kind"], ["skill", "rule", "mcp", "hook"])
            _ = try HookWire.integer(constituent["revision"], min: 1); try HookWire.sha(constituent["sha256"])
        }
        try HookWire.array(row["inventory"], max: 1000).forEach(HookWire.planFile)
        return try HookWire.identifier(row["id"])
    }

    /// Checks the projection and returns whether the computer marked it blocked.
    private static func projection(_ value: AnnexJSON?) throws -> Bool {
        let rows = 200_000
        let fields = try HookWire.fields(value, ["instructions", "skills", "mcps", "handlerOrder", "blocked", "reasonCodes"])
        try HookWire.identifiers(fields["reasonCodes"], max: rows)
        let instructions = try HookWire.fields(fields["instructions"], ["destination", "bytes", "sha256", "order"])
        try HookWire.member(instructions["destination"]); try HookWire.sha(instructions["sha256"])
        _ = try HookWire.integer(instructions["bytes"])
        for block in try HookWire.array(instructions["order"], max: rows) {
            let block = try HookWire.fields(block, ["id", "revision", "bytes", "sha256"])
            try HookWire.identifier(block["id"], max: 257); try HookWire.sha(block["sha256"])
            _ = try HookWire.integer(block["revision"], min: 1); _ = try HookWire.integer(block["bytes"])
        }
        for skill in try HookWire.array(fields["skills"], max: rows) {
            let skill = try HookWire.fields(skill, ["id", "revision", "destination", "files"])
            try HookWire.identifier(skill["id"], max: 257); try HookWire.member(skill["destination"])
            _ = try HookWire.integer(skill["revision"], min: 1)
            try HookWire.array(skill["files"], max: 1000).forEach(HookWire.planFile)
        }
        for mcp in try HookWire.array(fields["mcps"], max: rows) {
            let mcp = try HookWire.fields(mcp, ["id", "revision", "origin", "serverKey", "transport", "definitionSha256", "envNames",
                                                "selected", "excluded", "route"])
            try HookWire.identifier(mcp["id"], max: 257); try HookWire.identifier(mcp["serverKey"])
            _ = try HookWire.integer(mcp["revision"], min: 1); try HookWire.sha(mcp["definitionSha256"])
            try HookWire.choice(mcp["transport"], ["stdio", "http", "sse"]); try HookWire.environmentNames(mcp["envNames"])
            _ = try HookWire.bool(mcp["selected"]); _ = try HookWire.bool(mcp["excluded"])
            let isBundled = try HookWire.choice(mcp["origin"], ["standalone", "bundled"]) == "bundled"
            try HookWire.check(mcp["route"] == .string(isBundled ? "installation_route_disabled" : "ordinary"))
        }
        try HookWire.array(fields["handlerOrder"], max: rows).forEach(Self.handler)
        return try HookWire.bool(fields["blocked"])
    }

    private static let events: Set<String> = ["session.start", "tool.before", "tool.after", "tool.failure", "turn.stop", "session.end",
        "user.prompt", "model.before", "model.after", "permission.request", "context.after_compact", "unknown"]

    private static func handler(_ value: AnnexJSON) throws {
        let row = try HookWire.fields(value, ["pluginId", "constituentKey", "event", "nativeMapping", "sourceContract", "commandSha256",
            "argsSha256", "contractSha256", "matcher", "timeoutSeconds", "asynchronous", "cwd", "envNames", "selected", "excluded"])
        try HookWire.identifier(row["pluginId"]); try HookWire.identifier(row["constituentKey"])
        try HookWire.choice(row["event"], events)
        _ = try HookWire.nullable(row["nativeMapping"]) { try HookWire.identifier($0) }
        try HookWire.choice(row["sourceContract"], ["claude-code", "antigravity", "clubhouse", "copilot", "codex"])
        try HookWire.sha(row["commandSha256"]); try HookWire.sha(row["argsSha256"]); try HookWire.sha(row["contractSha256"])
        let matcher = try HookWire.fields(row["matcher"], ["language"], optional: ["dialect", "pattern"])
        let language = try HookWire.choice(matcher["language"], ["all", "exact", "regex"])
        if let dialect = matcher["dialect"] { _ = try HookWire.planText(dialect) }
        if let pattern = matcher["pattern"] { _ = try HookWire.planText(pattern, max: 1024) }
        try HookWire.check(language == "all" || matcher["pattern"] != nil)
        _ = try HookWire.integer(row["timeoutSeconds"], min: 1, max: 60)
        try HookWire.choice(row["cwd"], ["bundle-root", "worktree"]); try HookWire.environmentNames(row["envNames"])
        for flag in ["asynchronous", "selected", "excluded"] { _ = try HookWire.bool(row[flag]) }
    }

    private static func composition(_ value: AnnexJSON?, provider: String) throws {
        let fixed: [String: AnnexJSON] = ["provider": .string(provider), "mandatoryFirst": .bool(true), "pluginCanReplace": .bool(false),
            "pluginCanExclude": .bool(false), "pluginCanOverwriteArray": .bool(false), "callbackCredentials": .string("host-only"),
            "statusIsPermissionEnforcement": .bool(false), "failure": .string("deny"), "cleanup": .string("ownership-receipt-only")]
        let fields = try HookWire.fields(value, Set(fixed.keys).union(["version", "permissionEvent", "mandatoryHandlers"]))
        try HookWire.check(fixed.allSatisfy { fields[$0.key] == $0.value })
        try HookWire.identifier(fields["version"]); try HookWire.identifiers(fields["mandatoryHandlers"], max: 128)
        _ = try HookWire.nullable(fields["permissionEvent"]) { try HookWire.identifier($0) }
    }

    private static func isolation(_ value: AnnexJSON?, runtime: String) throws {
        try HookWire.check(value == .object(["version": .integer(1), "strategy": .string("isolate-or-refuse"),
            "reload": .string("recheck-every-launch-resume-dispatch"), "effectiveRuntime": .string(runtime),
            "hostWitness": .string("required-host-only")]))
    }
}

// MARK: Transport

nonisolated enum CompanionManagedHooksWire {
    /// One request over the computer's authenticated connection. Never retried: chunks and proofs are single-use.
    static func send(_ request: CompanionManagedHookRequest, target: CompanionTarget,
                     over transport: any AnnexTransporting) async throws -> CompanionManagedHookReply {
        let body = try request.wireBody()
        let response: AnnexHTTPResponse
        do { response = try await transport.managedHooks(projectID: target.projectID, agentID: target.agentID, body: body) }
        catch AnnexTransportError.unsupportedCapability { throw CompanionManagedHookError.unsupported }
        catch AnnexTransportError.commandNotSent, AnnexTransportError.credentialMissing, AnnexTransportError.invalidEndpoint {
            throw CompanionManagedHookError.unavailable
        } catch {
            if request.isDecision { throw CompanionManagedHookError.unconfirmed }
            if error is CancellationError { throw error }
            throw CompanionManagedHookError.unavailable
        }
        return try decode(response, for: request)
    }

    static func decode(_ response: AnnexHTTPResponse, for request: CompanionManagedHookRequest) throws -> CompanionManagedHookReply {
        let code = response.status == 200 ? nil : (try? JSONDecoder().decode(AnnexJSON.self, from: response.data))?["error"]?.string
        switch response.status {
        case 200: break
        // Access can end while the computer is acting on a decision, so its result isn't known.
        case 403 where request.isDecision && code == "authorization_revoked": throw CompanionManagedHookError.unconfirmed
        case 404, 405: throw CompanionManagedHookError.unsupported
        case 401, 403: throw CompanionManagedHookError.notAllowed
        case 400, 413: throw CompanionManagedHookError.invalid
        case 409:
            throw request != .status && code == "managed_hooks_stale_or_unsupported" ? CompanionManagedHookError.stale : .unavailable
        default: throw request.isDecision ? CompanionManagedHookError.unconfirmed : .unavailable
        }
        do {
            let reply = try CompanionManagedHookReply(wire: response.data)
            guard request.accepts(reply) else { throw CompanionManagedHookError.invalid }
            return reply
        } catch CompanionManagedHookError.invalid where request.isDecision {
            // The computer acted on it, but its answer can't be read.
            throw CompanionManagedHookError.unconfirmed
        }
    }
}
