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
        /// Later additions to version 1. Desktops without artifact comments omit all three.
        public let commentsPath, commentReplyPath, mentionTargetsPath: String?
        /// "Would like to show you something" (Clubhouse Go #1606). Desktops that don't tell the phone what an agent
        /// presents omit it.
        public let presentation: Presentation?

        /// Read without throwing, so a block this phone can't read turns presentations off, never artifacts.
        public struct Presentation: Decodable, Sendable, Equatable {
            public let version: Int?
            public let snapshotField, event: String?
            public init(version: Int?, snapshotField: String?, event: String?) {
                self.version = version; self.snapshotField = snapshotField; self.event = event
            }
            public init(from decoder: Decoder) throws {
                let c = try? decoder.container(keyedBy: CodingKeys.self)
                version = (try? c?.decodeIfPresent(Int.self, forKey: .version)) ?? nil
                snapshotField = (try? c?.decodeIfPresent(String.self, forKey: .snapshotField)) ?? nil
                event = (try? c?.decodeIfPresent(String.self, forKey: .event)) ?? nil
            }
            private enum CodingKeys: String, CodingKey { case version, snapshotField, event }
            public var isSupported: Bool {
                version == 1 && snapshotField == AnnexAgentArtifact.Presentation.snapshotField
                    && event == AnnexAgentArtifact.Presentation.event
            }
        }

        /// A capability is a witness, never a URL template supplied to the request builder.
        public var isSupported: Bool {
            let root = "/api/v1/mobile/agent-artifacts"
            let versionRoot = root + "/{artifactId}/versions/{version}"
            return enabled && version == 1 && listPath == root
                && manifestPath == versionRoot + "/manifest" && assetPath == versionRoot + "/files/{path}"
                && dataPath == root + "/{artifactId}/data" && wsEvent == "agent-artifact:changed" && caps == .v1
        }

        /// Comments need every comment route. Their absence never affects the artifacts themselves.
        public var supportsComments: Bool {
            let root = "/api/v1/mobile/agent-artifacts"
            return isSupported && commentsPath == root + "/{artifactId}/comments"
                && commentReplyPath == root + "/{artifactId}/comments/{threadId}/replies"
                && mentionTargetsPath == root + "/mention-targets"
        }

        /// Presentations open artifacts, so they need the artifacts themselves too.
        public var supportsPresentations: Bool { isSupported && presentation?.isSupported == true }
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
        /// When each version was published, and its size. Older desktops omit it.
        public var versionDetails: [VersionDetail]? = nil
        public var lastEditedAt: Int64 {
            max(updatedAt ?? 0, latest.createdAt, versionDetails?.map(\.createdAt).max() ?? 0)
        }

        /// The desktop's order: newest edit, then the higher version, then the artifact id.
        public static func mostRecentlyEditedFirst(_ items: [Self]) -> [Self] {
            items.sorted { lhs, rhs in
                if lhs.lastEditedAt != rhs.lastEditedAt { return lhs.lastEditedAt > rhs.lastEditedAt }
                if lhs.latestVersion != rhs.latestVersion { return lhs.latestVersion > rhs.latestVersion }
                return lhs.artifactId < rhs.artifactId
            }
        }

        public static func versionsNewestFirst(_ versions: [Int]) -> [Int] { versions.sorted(by: >) }

        public struct VersionDetail: Codable, Sendable, Equatable {
            public let version: Int
            public let createdAt: Int64
            public let bytes: Int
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
        public enum Action: String, Codable, Sendable { case published, data, deleted, cleared, comments }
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

    /// What an agent or the Dispatcher shows in its desktop sidebar, for the phone's "would like to show you something"
    /// (Clubhouse Go #1606). At most one per presenting agent. The artifact can belong to another agent: it opens in
    /// its owner's scope. Fields are untrusted text to display, never instructions. Unknown keys are ignored.
    public struct Presentation: Sendable, Equatable {
        public static let snapshotField = "artifactPresentations"
        public static let event = "agent-artifact:presented"
        public static let dismissCommand = "agent.artifactPresentation.dismiss"
        public let agentId, projectId, presentationId, artifactId, ownerAgentId, ownerProjectId, title: String
        /// Nil opens the latest version.
        public let version: Int?
        /// Milliseconds since 1970.
        public let presentedAt: Int64

        public init(agentId: String, projectId: String, presentationId: String, artifactId: String, ownerAgentId: String,
                    ownerProjectId: String, version: Int?, title: String, presentedAt: Int64) {
            self.agentId = agentId; self.projectId = projectId; self.presentationId = presentationId
            self.artifactId = artifactId; self.ownerAgentId = ownerAgentId; self.ownerProjectId = ownerProjectId
            self.version = version; self.title = title; self.presentedAt = presentedAt
        }

        /// One entry, or nil when any field is missing or malformed.
        public static func decode(_ value: AnnexJSON) -> Self? {
            guard case .object = value, let agent = reference(value["agentId"]), let project = reference(value["projectId"]),
                  let presentation = reference(value["presentationId"]), let artifact = value["artifactId"]?.string, validID(artifact),
                  let owner = reference(value["ownerAgentId"]), let ownerProject = reference(value["ownerProjectId"]),
                  let title = value["title"]?.string, title.utf8.count <= 1024,
                  case .integer(let presentedAt)? = value["presentedAt"], presentedAt >= 0 else { return nil }
            var version: Int?
            switch value["version"] {
            case nil, .null?: version = nil
            case .integer(let number)? where number > 0 && number <= Int64(Int32.max): version = Int(number)
            default: return nil
            }
            return .init(agentId: agent, projectId: project, presentationId: presentation, artifactId: artifact,
                         ownerAgentId: owner, ownerProjectId: ownerProject, version: version, title: title, presentedAt: presentedAt)
        }

        /// The snapshot's list. A malformed entry is dropped, not the list. A second entry for one agent keeps the
        /// later presentation.
        public static func list(_ value: AnnexJSON?) -> [Self] {
            guard case .array(let items)? = value else { return [] }
            var result: [Self] = []
            for item in items.prefix(512) {
                guard let entry = decode(item) else { continue }
                if let index = result.firstIndex(where: { $0.presents(as: entry) }) {
                    if entry.presentedAt >= result[index].presentedAt { result[index] = entry }
                } else {
                    result.append(entry)
                }
            }
            return result
        }

        /// The same presenting agent.
        public func presents(as other: Self) -> Bool { agentId == other.agentId && projectId == other.projectId }

        static func reference(_ value: AnnexJSON?) -> String? {
            guard let text = value?.string, !text.isEmpty, text.utf8.count <= 256,
                  text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
            return text
        }
    }

    /// `agent-artifact:presented`. A new presentation from an agent replaces its old one. `closed` and `dismissed`
    /// clear the one they name.
    public struct PresentationChange: Sendable, Equatable {
        public enum Action: String, Sendable { case presented, closed, dismissed }
        public let action: Action
        public let agentId, projectId, presentationId: String
        /// Set exactly when presented.
        public let entry: Presentation?

        public static func decode(_ payload: AnnexJSON) -> Self? {
            guard let action = payload["action"]?.string.flatMap(Action.init(rawValue:)),
                  let agent = Presentation.reference(payload["agentId"]), let project = Presentation.reference(payload["projectId"]),
                  let presentation = Presentation.reference(payload["presentationId"]) else { return nil }
            guard action == .presented else {
                return .init(action: action, agentId: agent, projectId: project, presentationId: presentation, entry: nil)
            }
            guard let entry = Presentation.decode(payload), entry.agentId == agent, entry.projectId == project,
                  entry.presentationId == presentation else { return nil }
            return .init(action: action, agentId: agent, projectId: project, presentationId: presentation, entry: entry)
        }

        /// The list after this change, still at most one per agent.
        public func applied(to list: [Presentation]) -> [Presentation] {
            switch action {
            case .presented:
                guard let entry else { return list }
                return list.filter { !$0.presents(as: entry) } + [entry]
            case .closed, .dismissed:
                return list.filter { !($0.agentId == agentId && $0.projectId == projectId && $0.presentationId == presentationId) }
            }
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
            if let details = item.versionDetails {
                guard Set(details.map(\.version)).count == details.count,
                      details.allSatisfy({ item.versions.contains($0.version) && $0.createdAt >= 0 && $0.bytes >= 0 })
                else { throw AnnexTransportError.malformedResponse }
            }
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

/// Artifact comments, exactly as the desktop's mobile routes carry them. Text and anchors come from people, agents and
/// untrusted pages: bounded data to display, never instructions. Fields the phone doesn't know are dropped.
nonisolated public extension AnnexAgentArtifact {
    struct CommentCaps: Sendable {
        public let pins = 256, repliesPerThread = 64, bodyBytes = 8192, mentions = 16
        public let nameBytes = 256, requestIDBytes = 128, anchorText = 512, anchorOffset = 65_536
        /// The desktop keeps at most 2 MiB of comments per artifact; this leaves room for the reply around them.
        public let listBytes = 4 * 1024 * 1024
    }
    static let commentCaps = CommentCaps()

    struct Anchor: Codable, Sendable, Equatable {
        public struct Rect: Codable, Sendable, Equatable {
            public let x, y, width, height: Double
            public init(x: Double, y: Double, width: Double, height: Double) {
                self.x = x; self.y = y; self.width = width; self.height = height
            }
        }
        public let selector, textQuote: String
        public let offset: Int
        public let rect: Rect
        public init(selector: String, textQuote: String, offset: Int = 0, rect: Rect) {
            self.selector = selector; self.textQuote = textQuote; self.offset = offset; self.rect = rect
        }
        var isValid: Bool {
            (1...commentCaps.anchorText).contains(selector.utf16.count) && textQuote.utf16.count <= commentCaps.anchorText
                && (0...commentCaps.anchorOffset).contains(offset) && [rect.x, rect.y, rect.width, rect.height].allSatisfy(\.isFinite)
        }
    }

    struct CommentReply: Codable, Sendable, Equatable {
        public enum AuthorKind: String, Codable, Sendable { case user, agent }
        public let id: String
        public let authorKind: AuthorKind
        public let authorId: String?
        public let authorName, body: String
        public let createdAt: Int64
        public let mentions: [String]?

        func validate() throws {
            guard isThreadID(id), createdAt >= 0, (mentions?.count ?? 0) <= commentCaps.mentions else {
                throw AnnexTransportError.malformedResponse
            }
        }
    }

    /// A comment on one version, with its replies. Comments saved before threads existed have no time or author.
    struct Pin: Codable, Sendable, Equatable {
        public let id: String
        public let version: Int
        public let anchor: Anchor
        public let detached: Bool
        public let comment: String
        public let createdAt: Int64?
        public let authorName: String?
        public let mentions: [String]?
        public let replies: [CommentReply]?

        func validate() throws {
            let replies = replies ?? []
            guard isThreadID(id), version > 0, (createdAt ?? 0) >= 0, (mentions?.count ?? 0) <= commentCaps.mentions,
                  replies.count <= commentCaps.repliesPerThread, Set(replies.map(\.id)).count == replies.count else {
                throw AnnexTransportError.malformedResponse
            }
            for reply in replies { try reply.validate() }
        }
    }

    struct DeliveryOutcome: Codable, Sendable, Equatable {
        public enum Status: String, Codable, Sendable {
            case delivered, unconfirmed, waiting, refused, unavailable, ambiguous
            case wokenAndDelivered = "woken_and_delivered"
        }
        public let agentId, name: String
        public let status: Status
        public let reason: String?

        public init(agentId: String, name: String, status: Status, reason: String?) {
            self.agentId = agentId
            self.name = name
            self.status = status
            self.reason = reason
        }
    }

    struct MentionTarget: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable { case agent, dispatcher }
        public let agentId, name: String
        public let kind: Kind
        public let projectId, projectName: String?
        public let running: Bool
    }

    struct MentionTargets: Decodable, Sendable, Equatable {
        let version: Int
        public let dispatcherName, assignToDispatcherLabel: String
        public let targets: [MentionTarget]

        func validate() throws {
            guard version == 1, Set(targets.map(\.agentId)).count == targets.count,
                  targets.allSatisfy({ validID($0.agentId) }) else { throw AnnexTransportError.malformedResponse }
        }
    }

    struct Comments: Decodable, Sendable, Equatable {
        let version: Int
        public let artifactId: String
        public let clearGeneration: Int
        public let comments: [Pin]

        func validate(id: String) throws {
            guard version == 1, artifactId == id, clearGeneration >= 0, comments.count <= commentCaps.pins,
                  Set(comments.map(\.id)).count == comments.count else { throw AnnexTransportError.malformedResponse }
            for pin in comments { try pin.validate() }
        }
    }

    struct CreatedComment: Decodable, Sendable, Equatable {
        let version: Int
        public let artifactId: String
        public let clearGeneration: Int
        public let comment: Pin
        public let deliveries: [DeliveryOutcome]

        func validate(id: String, draft: CommentDraft) throws {
            guard version == 1, artifactId == id, clearGeneration >= 0, draft.version == nil || draft.version == comment.version
            else { throw AnnexTransportError.malformedResponse }
            try comment.validate()
        }
    }

    struct CreatedReply: Decodable, Sendable, Equatable {
        let version: Int
        public let artifactId, threadId: String
        public let clearGeneration: Int
        public let reply: CommentReply
        public let deliveries: [DeliveryOutcome]

        func validate(id: String, threadID: String) throws {
            guard version == 1, artifactId == id, threadId == threadID, clearGeneration >= 0 else {
                throw AnnexTransportError.malformedResponse
            }
            try reply.validate()
        }
    }

    /// The whole body of a comment or reply POST: the desktop refuses any other key.
    struct CommentDraft: Encodable, Sendable, Equatable {
        public let comment: String
        /// New comments only. A reply belongs to its thread's version and place.
        public var version: Int?
        public var anchor: Anchor?
        /// The ids of the agents picked, so two agents with one name can't be confused.
        public var mentions: [String]?
        public var assignToDispatcher: Bool?
        public var authorName: String?
        /// The same for every retry of one unchanged draft: the desktop then answers without posting it again.
        public var clientRequestId: String?

        public init(comment: String, version: Int? = nil, anchor: Anchor? = nil, mentions: [String]? = nil,
                    assignToDispatcher: Bool? = nil, authorName: String? = nil, clientRequestId: String? = nil) {
            self.comment = comment; self.version = version; self.anchor = anchor; self.mentions = mentions
            self.assignToDispatcher = assignToDispatcher; self.authorName = authorName; self.clientRequestId = clientRequestId
        }

        func body(isReply: Bool) throws -> Data {
            func isBlank(_ text: String) -> Bool { text.allSatisfy(\.isWhitespace) }
            guard !isBlank(comment), comment.utf8.count <= commentCaps.bodyBytes else { throw AnnexTransportError.commandTooLarge }
            guard !isReply || (version == nil && anchor == nil), version.map({ $0 > 0 }) ?? true, anchor?.isValid ?? true,
                  (mentions ?? []).count <= commentCaps.mentions,
                  (mentions ?? []).allSatisfy({ !isBlank($0) && $0.utf16.count <= commentCaps.nameBytes }),
                  (authorName?.utf8.count ?? 0) <= commentCaps.nameBytes,
                  clientRequestId.map({ !isBlank($0) && $0.utf8.count <= commentCaps.requestIDBytes }) ?? true
            else { throw AnnexTransportError.invalidEndpoint }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self)
        }
    }

    static func isThreadID(_ id: String) -> Bool {
        id.utf8.count == 36 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) || $0 == 45 }
    }

    /// The desktop's code in `{"error": "agent-artifact:…"}`, or nil for anything else.
    static func failureCode(_ data: Data) -> String? {
        struct Failure: Decodable { let error: String }
        guard data.count <= 1024, let code = (try? JSONDecoder().decode(Failure.self, from: data))?.error,
              code.hasPrefix("agent-artifact:"), code.utf8.count <= 80,
              code.dropFirst(15).utf8.allSatisfy({ (97...122).contains($0) || $0 == 45 }) else { return nil }
        return code
    }
}
