import Foundation

nonisolated public extension AnnexAgentArtifact {
    /// This is the entire worksheet vocabulary. Identity, paths and headers are never decoded from a guest.
    enum Operation: Equatable, Sendable {
        case get(String)
        case set(String, AnnexJSON)
        case delete(String)
        case list(prefix: String = "", cursor: String = "", limit: Int = 128)

        private static var invalid: AnnexTransportError { .malformedResponse }

        private static func key(_ key: String, empty: Bool = false) -> Bool {
            (empty || !key.isEmpty) && key.utf8.count <= caps.keyBytes
        }

        private static func validate(_ json: AnnexJSON, depth: Int = 0) throws {
            switch json {
            case .object(let fields):
                guard depth < 32 else { throw invalid }
                for child in fields.values { try validate(child, depth: depth + 1) }
            case .array(let array):
                guard depth < 32 else { throw invalid }
                for child in array { try validate(child, depth: depth + 1) }
            case .number(let number): guard number.isFinite else { throw invalid }
            default: break
            }
        }

        private static func checkValue(_ value: AnnexJSON) throws {
            try validate(value)
            guard try encode(value).count <= caps.valueBytes else { throw AnnexTransportError.commandTooLarge }
        }

        public static func encode(_ json: AnnexJSON) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            return try encoder.encode(json)
        }

        /// Bound nesting before invoking the recursive Codable decoder, including unknown fields.
        public static func decodeJSON(_ data: Data) throws -> AnnexJSON {
            guard data.count <= caps.envelopeBytes, String(data: data, encoding: .utf8) != nil,
                  !data.contains(0) else { throw invalid }
            var quoted = false, escaped = false, depth = 0
            for byte in data {
                if escaped { escaped = false }
                else if quoted && byte == 92 { escaped = true }
                else if byte == 34 { quoted.toggle() }
                else if !quoted && (byte == 91 || byte == 123) {
                    depth += 1
                    guard depth <= 34 else { throw invalid }
                } else if !quoted && (byte == 93 || byte == 125) { depth -= 1 }
            }
            return try JSONDecoder().decode(AnnexJSON.self, from: data)
        }

        public init(guest json: AnnexJSON) throws {
            guard case .object(let fields) = json else { throw Self.invalid }
            switch fields["op"]?.string {
            case "get", "delete":
                guard fields.count == 2, let key = fields["key"]?.string else { throw Self.invalid }
                self = fields["op"] == .string("get") ? .get(key) : .delete(key)
            case "set":
                guard fields.count == 3, let key = fields["key"]?.string, let value = fields["value"] else { throw Self.invalid }
                self = .set(key, value)
            case "list":
                guard Set(fields.keys).isSubset(of: ["op", "prefix", "cursor", "limit"]),
                      let prefix = fields["prefix"]?.string, let cursor = (fields["cursor"] ?? .string("")).string,
                      let limit = (fields["limit"] ?? .integer(128)).integer.flatMap(Int.init(exactly:)) else { throw Self.invalid }
                self = .list(prefix: prefix, cursor: cursor, limit: limit)
            default: throw Self.invalid
            }
            _ = try body()
        }

        public func body() throws -> Data {
            let fields: [String: AnnexJSON]
            switch self {
            case .get(let key), .delete(let key):
                guard Self.key(key) else { throw Self.invalid }
                fields = ["op": .string(self == .get(key) ? "get" : "delete"), "key": .string(key)]
            case .set(let key, let value):
                guard Self.key(key) else { throw Self.invalid }
                try Self.checkValue(value)
                fields = ["op": .string("set"), "key": .string(key), "value": value]
            case .list(let prefix, let cursor, let limit):
                guard Self.key(prefix, empty: true), Self.key(cursor, empty: true), (1...128).contains(limit) else { throw Self.invalid }
                fields = ["op": .string("list"), "prefix": .string(prefix), "cursor": .string(cursor), "limit": .integer(Int64(limit))]
            }
            let data = try Self.encode(.object(["operation": .object(fields)]))
            guard data.count <= caps.envelopeBytes else { throw AnnexTransportError.commandTooLarge }
            return data
        }

        /// Project only worksheet fields. In particular, never forward a server envelope, diagnostic or error.
        public func reply(_ json: AnnexJSON) throws -> AnnexJSON {
            func revision(_ field: AnnexJSON?) throws -> AnnexJSON {
                guard let number = field?.integer, (0...9_007_199_254_740_991).contains(number) else { throw Self.invalid }
                return .integer(number)
            }
            var result = ["dataRevision": try revision(json["dataRevision"]), "clearGeneration": try revision(json["clearGeneration"])]
            switch self {
            case .list(let prefix, let cursor, let limit):
                guard case .array(let keys) = json["keys"], keys.count <= limit, let next = json["cursor"] else { throw Self.invalid }
                var previous = cursor
                let rows: [AnnexJSON] = try keys.map { item in
                    guard let key = item["key"]?.string, Self.key(key), key.utf16.starts(with: prefix.utf16),
                          previous.utf16.lexicographicallyPrecedes(key.utf16), case .bool(let deleted) = item["deleted"]
                    else { throw Self.invalid }
                    previous = key
                    return .object(["key": .string(key), "revision": try revision(item["revision"]), "deleted": .bool(deleted)])
                }
                guard next == .null || (!rows.isEmpty && next.string?.utf8.elementsEqual(previous.utf8) == true) else { throw Self.invalid }
                result["cursor"] = next
                result["keys"] = .array(rows)
            default:
                guard case .bool(let exists) = json["exists"], let value = json["value"] else { throw Self.invalid }
                try Self.checkValue(value)
                result["exists"] = .bool(exists)
                result["value"] = value
                result["revision"] = try revision(json["revision"])
            }
            return .object(result)
        }
    }
}
