import Foundation

nonisolated public extension AnnexCapabilities {
    struct AgentArtifacts: Decodable, Sendable {
        public struct Caps: Codable, Equatable, Sendable {
            public let snapshotBytes, files, pathBytes, keyBytes, valueBytes, envelopeBytes, storeBytes, keys: Int
            public static let v1 = Self(snapshotBytes: 33_554_432, files: 500, pathBytes: 240,
                                       keyBytes: 256, valueBytes: 262_144, envelopeBytes: 524_288,
                                       storeBytes: 5_242_880, keys: 1024)
        }
        public let version: Int
        public let enabled: Bool
        public let listPath, manifestPath, assetPath, dataPath, wsEvent: String
        public let caps: Caps

        /// A capability is a witness, never a URL template supplied to the request builder.
        public var isSupported: Bool {
            let root = "/api/v1/mobile/agent-artifacts"
            let versionRoot = root + "/{artifactId}/versions/{version}"
            return enabled && version == 1 && listPath == root
                && manifestPath == versionRoot + "/manifest" && assetPath == versionRoot + "/files/{path}"
                && dataPath == root + "/{artifactId}/data" && wsEvent == "agent-artifact:changed" && caps == .v1
        }
    }
}

nonisolated public enum AnnexAgentArtifact {
    public static let caps = AnnexCapabilities.AgentArtifacts.Caps.v1
    public static let entry = "index.html"

    public struct Summary: Codable, Sendable, Equatable, Identifiable {
        public var id: String { artifactId }
        public let artifactId, agentId, projectId, title: String
        public let versions: [Int]
        public let latestVersion: Int
        public let latest: Latest
        /// The last edit of any kind, when the desktop reports one. v1 payloads omit it.
        public var updatedAt: Int64? = nil
        public var lastEditedAt: Int64 { max(updatedAt ?? latest.createdAt, latest.createdAt) }

        public static func mostRecentlyEditedFirst(_ items: [Self]) -> [Self] {
            items.sorted { lhs, rhs in
                if lhs.lastEditedAt != rhs.lastEditedAt { return lhs.lastEditedAt > rhs.lastEditedAt }
                if lhs.latest.createdAt != rhs.latest.createdAt { return lhs.latest.createdAt > rhs.latest.createdAt }
                return lhs.artifactId < rhs.artifactId
            }
        }

        /// Moves an artifact whose worksheet just changed to the top without another listing request.
        /// Ordered by event arrival, so clock differences between the phone and the desktop don't matter.
        public static func applying(_ change: Change, to items: [Self]) -> [Self] {
            guard change.action == .data || change.action == .cleared,
                  let index = items.firstIndex(where: { $0.artifactId == change.artifactId }) else { return items }
            let newest = items.map(\.lastEditedAt).max() ?? 0
            var items = items
            if items[index].lastEditedAt < newest || items.filter({ $0.lastEditedAt == newest }).count > 1 {
                items[index].updatedAt = newest < .max ? newest + 1 : newest
            }
            return mostRecentlyEditedFirst(items)
        }

        /// A fresh listing from a desktop that omits `updatedAt` keeps the edits seen while it was open.
        public static func refreshing(_ items: [Self], with fresh: [Self]) -> [Self] {
            let known = Dictionary(items.map { ($0.artifactId, $0.updatedAt) }, uniquingKeysWith: { first, _ in first })
            return mostRecentlyEditedFirst(fresh.map { item in
                var item = item
                item.updatedAt = item.updatedAt ?? known[item.artifactId] ?? nil
                return item
            })
        }

        public struct Latest: Codable, Sendable, Equatable {
            public let version: Int
            public let title: String
            public let createdAt: Int64
            public let bytes, fileCount: Int
            public let entryFile, digest: String
        }
    }

    public struct Manifest: Codable, Sendable, Equatable {
        public let artifactId, agentId, projectId, title: String
        public let version: Int
        public let createdAt: Int64
        public let digest: String
        public let bytes: Int
        public let entryFile: String
        public let dataRevision, clearGeneration: Int
        public let entries: [Entry]
        public struct Entry: Codable, Sendable, Equatable {
            public let name: String
            public let bytes: Int
            public let digest, contentType: String
        }

        public func validate(id: String, version requested: Int) throws {
            guard artifactId == id, validID(id), version == requested, version > 0,
                  !agentId.isEmpty, !projectId.isEmpty, isDigest(digest), entryFile == entry,
                  dataRevision >= 0, clearGeneration >= 0, (1...caps.snapshotBytes).contains(bytes),
                  (1...caps.files).contains(entries.count) else { throw AnnexTransportError.malformedResponse }
            var names = Set<String>(), remaining = bytes
            for file in entries {
                guard let mime = mimeType(file.name), matches(file.contentType, mime: mime),
                      names.insert(file.name).inserted, isDigest(file.digest), (0...remaining).contains(file.bytes),
                      file.name != entry || file.bytes > 0 else { throw AnnexTransportError.malformedResponse }
                remaining -= file.bytes
            }
            guard remaining == 0, names.contains(entry) else { throw AnnexTransportError.malformedResponse }
        }
    }

    public struct Change: Codable, Sendable, Equatable {
        public enum Action: String, Codable, Sendable { case published, data, deleted, cleared }
        public let action: Action
        public let artifactId, agentId, projectId, title: String
        public let version, latestVersion: Int
        public let versions: [Int]
        public let digest: String
        public let bytes, fileCount: Int
        public let createdAt: Int64
        public let dataRevision, clearGeneration: Int

        public static func decode(_ payload: AnnexJSON) -> Self? {
            guard let value = try? payload.decode(Self.self), validID(value.artifactId),
                  !value.agentId.isEmpty, !value.projectId.isEmpty,
                  value.dataRevision >= 0, value.clearGeneration >= 0,
                  value.action == .deleted || (validVersions(value.versions, latest: value.latestVersion)
                    && value.versions.contains(value.version) && isDigest(value.digest)
                    && (1...caps.files).contains(value.fileCount) && (1...caps.snapshotBytes).contains(value.bytes))
            else { return nil }
            return value
        }
    }

    static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 256 && id != "." && id != ".."
            && id.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) && !"/\\%:?#".unicodeScalars.contains($0) }
    }

    private static func validVersions(_ versions: [Int], latest: Int) -> Bool {
        versions.max() == latest && versions.allSatisfy { $0 > 0 } && Set(versions).count == versions.count
    }

    /// Identical allowlist at manifest admission, REST and WebKit. SVG is allowed inline only.
    public static func mimeType(_ name: String) -> String? {
        guard (1...caps.pathBytes).contains(name.utf8.count) else { return nil }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 16 else { return nil }
        for part in parts {
            guard !part.isEmpty, part.first != ".", part.last != ".",
                  part.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                      || (48...57).contains($0) || [45, 46, 95].contains($0) }) else { return nil }
            let stem = part.prefix { $0 != "." }.lowercased()
            if ["con", "prn", "aux", "nul"].contains(stem) { return nil }
            if stem.count == 4, stem.last?.isNumber == true, ["com", "lpt"].contains(String(stem.prefix(3))) { return nil }
        }
        guard let leaf = parts.last, let dot = leaf.lastIndex(of: ".") else { return nil }
        switch leaf[leaf.index(after: dot)...] {
        case "html" where name == entry: return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "ico": return "image/x-icon"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        default: return nil
        }
    }

    static func matches(_ value: String, mime: String) -> Bool {
        let type = value.lowercased().replacingOccurrences(of: " ", with: "")
        return type == mime.replacingOccurrences(of: " ", with: "") || type == mime.prefix { $0 != ";" }
    }

    private struct Listing: Decodable { let version: Int; let artifacts: [Summary] }
    private struct Version: Decodable { let version: Int; let manifest: Manifest }

    public static func list(from data: Data, agentID: String?, projectID: String?) throws -> [Summary] {
        let result = try JSONDecoder().decode(Listing.self, from: data)
        guard result.version == 1 else { throw AnnexTransportError.malformedResponse }
        var seen = Set<String>()
        for item in result.artifacts {
            let latest = item.latest
            guard validID(item.id), seen.insert(item.id).inserted, !item.agentId.isEmpty, !item.projectId.isEmpty,
                  agentID == nil || agentID == item.agentId, projectID == nil || projectID == item.projectId,
                  validVersions(item.versions, latest: item.latestVersion), latest.version == item.latestVersion,
                  latest.entryFile == entry, isDigest(latest.digest), (1...caps.files).contains(latest.fileCount),
                  (1...caps.snapshotBytes).contains(latest.bytes) else { throw AnnexTransportError.malformedResponse }
        }
        return result.artifacts
    }

    public static func manifest(from data: Data, id: String, version: Int) throws -> Manifest {
        let result = try JSONDecoder().decode(Version.self, from: data)
        guard result.version == 1 else { throw AnnexTransportError.malformedResponse }
        try result.manifest.validate(id: id, version: version)
        return result.manifest
    }
}
