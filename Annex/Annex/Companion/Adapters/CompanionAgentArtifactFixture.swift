#if canImport(CryptoKit)
import Foundation
import ClubhouseTransport

/// In-memory demo. Snapshot, file and worksheet shapes use the same validators as live traffic.
@MainActor struct CompanionAgentArtifactFixture {
    typealias A = AnnexAgentArtifact
    let registration = UUID()
    private var sheets: [String: Sheet] = [:]
    private var editions = ["tides": 2, "orbit": 1]
    var schedulesPublication = true
    /// When each version was published, and each artifact's last edit of any kind. Tide Almanac is the newer one.
    private var published: [String: [Int: Int64]] = [
        "tides": [1: Self.epoch + 60_000, 2: Self.epoch + 180_000], "orbit": [1: Self.epoch + 120_000]
    ]
    private var edited: [String: Int64] = [:]
    private var clock = Self.epoch + 600_000
    static let epoch: Int64 = 1_798_261_000_000

    private mutating func tick() -> Int64 {
        clock += 60_000
        return clock
    }

    /// Comments show their age, so they use the real time, and never repeat one.
    private var lastComment: Int64 = 0
    private mutating func commentTime() -> Int64 {
        lastComment = max(lastComment + 1, Int64(Date().timeIntervalSince1970 * 1000))
        return lastComment
    }

    // Comments, all in memory.
    private var threads: [String: [CompanionArtifactThread]] = [:]
    var supportsComments = true
    /// Tests and the failure preview: how many posts to refuse before one works.
    var failingPosts = 0
    /// The missed delivery preview: Cedar isn't told about the next post.
    var missesNextDelivery = false
    /// The failure preview: a Tide Almanac version that can’t be read.
    var unreadableVersion: Int?
    /// Dispatcher-chat tests: serve artifacts for the sample Dispatcher as well as River.
    var supportsDispatcher = false
    /// Background-refresh failure tests: how many `.list` calls fail after the first load.
    var failingListRefreshes = 0
    /// Periodic-refresh tests: whether the background refresh loop has already started.
    var periodicRefreshStarted = false
    private var hasListed = false

    /// River presenting Tide Almanac's first version in its sidebar (`--companion-preview-artifact-presented`), or, with
    /// `missing`, an artifact it has since deleted (`--companion-preview-artifact-presented-missing`).
    static func presentation(version: Int? = 1, missing: Bool = false) -> CompanionArtifactPresentation {
        let target = CompanionPreviewService.target
        return .init(hostID: target.hostID, entry: .init(
            agentId: target.agentID, projectId: target.projectID,
            presentationId: missing ? "preview-presentation-retired" : "preview-presentation-tides", artifactId: missing ? "retired" : "tides",
            ownerAgentId: target.agentID, ownerProjectId: target.projectID, version: version,
            title: missing ? "Retired Chart" : "Tide Almanac", presentedAt: epoch + 660_000))
    }

    func scope(_ target: CompanionTarget) -> CompanionAgentArtifactScope? {
        guard target == CompanionPreviewService.target
            || (supportsDispatcher && target == CompanionPreviewService.dispatcherTarget) else { return nil }
        return .init(target: target, transportID: registration, epoch: "preview")
    }

    private struct Sheet {
        struct Row {
            let key: String
            let value: AnnexJSON?
            let revision: Int64
            let byteCount: Int
        }
        var rows: [Data: Row] = [:]
        var storedBytes = 0
        var revision: Int64 = 0
        var generation: Int64 = 0

        mutating func perform(_ operation: A.Operation) throws -> AnnexJSON {
            _ = try operation.body()
            var result: [String: AnnexJSON] = [:]
            switch operation {
            case .list(let prefix, let cursor, let limit):
                let ordered = rows.values.filter {
                    $0.key.utf16.starts(with: prefix.utf16) && cursor.utf16.lexicographicallyPrecedes($0.key.utf16)
                }.sorted { $0.key.utf16.lexicographicallyPrecedes($1.key.utf16) }
                let page = ordered.prefix(limit)
                result["keys"] = .array(page.map {
                    .object(["key": .string($0.key), "revision": .integer($0.revision), "deleted": .bool($0.value == nil)])
                })
                result["cursor"] = ordered.count > limit ? page.last.map { .string($0.key) } : .null
            case .get(let key), .set(let key, _), .delete(let key):
                let index = Data(key.utf8)
                if operation != .get(key) {
                    let value: AnnexJSON? = if case .set(_, let value) = operation { value } else { nil }
                    let size = index.count + (try value.map { try A.Operation.encode($0).count } ?? 0)
                    let updated = storedBytes - (rows[index]?.byteCount ?? 0) + size
                    guard rows[index] != nil || rows.count < A.caps.keys, updated <= A.caps.storeBytes else {
                        throw AnnexTransportError.commandTooLarge
                    }
                    revision += 1
                    rows[index] = Row(key: key, value: value, revision: revision, byteCount: size)
                    storedBytes = updated
                }
                result["value"] = rows[index]?.value ?? .null
                result["exists"] = .bool(rows[index]?.value != nil)
                result["revision"] = .integer(rows[index]?.revision ?? 0)
            }
            result["dataRevision"] = .integer(revision)
            result["clearGeneration"] = .integer(generation)
            return try operation.reply(.object(result))
        }
    }

    static func files(id: String, version: Int) -> [String: Data] {
        if id == "orbit" { return ["index.html": Data(orbit.utf8)] }
        let station = ["Cannon Beach", "Cape Kiwanda", "Pacific City"][max(1, min(3, version)) - 1]
        return [
            "index.html": Data(tides.utf8), "styles.css": Data(styles.utf8), "app.js": Data(script.utf8),
            "data.json": Data(#"{"station":"\#(station)","height":[1.8,2.4,2.8,3.1,2.9,2.4,1.6,0.9,0.5,0.3,0.5,0.9,1.5,2.0,2.4,2.6,2.5,2.2,1.6,1.0,0.6,0.4,0.6,1.1,1.8]}"#.utf8)
        ]
    }

    static func manifest(id: String, version: Int, files: [String: Data], revision: Int64 = 0, generation: Int64 = 0,
                         createdAt: Int64 = epoch, target: CompanionTarget = CompanionPreviewService.target) throws -> A.Manifest {
        let entries: [AnnexJSON] = try files.keys.sorted().map { name in
            guard let type = A.mimeType(name), let data = files[name] else { throw AnnexTransportError.invalidEndpoint }
            return .object(["name": .string(name), "contentType": .string(type), "bytes": .integer(Int64(data.count)),
                            "digest": .string(AnnexCertificatePin.digest(data))])
        }
        let digest = AnnexCertificatePin.digest(Data(entries.compactMap { $0["digest"]?.string }.joined().utf8))
        let json: AnnexJSON = .object([
            "artifactId": .string(id), "agentId": .string(target.agentID), "projectId": .string(target.projectID),
            "title": .string(id == "orbit" ? "Orbit Studio" : "Tide Almanac"), "version": .integer(Int64(version)),
            "createdAt": .integer(createdAt), "entryFile": .string(A.entry), "digest": .string(digest),
            "bytes": .integer(Int64(files.values.reduce(0) { $0 + $1.count })), "entries": .array(entries),
            "dataRevision": .integer(revision), "clearGeneration": .integer(generation)
        ])
        return try json.decode(A.Manifest.self)
    }

    private func metadata(_ id: String, version: Int, target: CompanionTarget = CompanionPreviewService.target) throws -> [String: AnnexJSON] {
        let files = Self.files(id: id, version: version)
        let manifest = try Self.manifest(id: id, version: version, files: files, revision: sheets[id]?.revision ?? 0,
                                         generation: sheets[id]?.generation ?? 0,
                                         createdAt: published[id]?[version] ?? Self.epoch, target: target)
        guard case .object(var fields) = try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(manifest))
        else { throw AnnexTransportError.malformedResponse }
        fields.removeValue(forKey: "entries")
        fields["fileCount"] = .integer(Int64(files.count))
        fields["latestVersion"] = .integer(Int64(version))
        fields["versions"] = .array((1...version).map { .integer(Int64($0)) })
        return fields
    }

    mutating func change(_ id: String, action: A.Change.Action, target: CompanionTarget = CompanionPreviewService.target) throws -> A.Change {
        guard var version = editions[id] else { throw AnnexTransportError.invalidEndpoint }
        if action == .published { version += 1; editions[id] = version }
        if action != .deleted, action != .comments {
            let now = tick()
            edited[id] = now
            if action == .published { published[id, default: [:]][version] = now }
        }
        if action == .deleted { editions.removeValue(forKey: id) }
        if action == .cleared {
            sheets[id, default: Sheet()].rows.removeAll()
            sheets[id, default: Sheet()].storedBytes = 0
            sheets[id, default: Sheet()].revision += 1
            sheets[id, default: Sheet()].generation += 1
            threads[id] = nil
        }
        var fields = try metadata(id, version: version, target: target)
        fields["action"] = .string(action.rawValue)
        guard let change = A.Change.decode(.object(fields)) else { throw AnnexTransportError.malformedResponse }
        return change
    }

    mutating func request(_ request: A.Request, target: CompanionTarget = CompanionPreviewService.target) throws -> (A.Reply, A.Change?) {
        switch request {
        case .list(let agent, let project):
            if hasListed, failingListRefreshes > 0 {
                failingListRefreshes -= 1
                throw AnnexTransportError.disconnected
            }
            hasListed = true
            let rows: [AnnexJSON] = try ["tides","orbit"].compactMap { id in
                guard let version = editions[id] else { return nil }
                var fields = try metadata(id, version: version, target: target)
                fields["latest"] = .object(fields)
                fields["updatedAt"] = edited[id].map { .integer($0) }
                return .object(fields)
            }
            let data = try A.Operation.encode(.object(["version": .integer(1), "artifacts": .array(rows)]))
            return (.list(try A.list(from: data, agentID: agent, projectID: project)), nil)
        case .manifest(let id, let version):
            guard version > 0, version <= (editions[id] ?? 0), id != "tides" || version != unreadableVersion else { throw AnnexTransportError.invalidEndpoint }
            let manifest = try Self.manifest(id: id, version: version, files: Self.files(id: id, version: version),
                                             revision: sheets[id]?.revision ?? 0, generation: sheets[id]?.generation ?? 0,
                                             createdAt: published[id]?[version] ?? Self.epoch, target: target)
            return (.manifest(manifest), nil)
        case .asset(let id, let version, let digest, let entry, let etag):
            let files = Self.files(id: id, version: version)
            let manifest = try Self.manifest(id: id, version: version, files: files, target: target)
            guard version > 0, version <= (editions[id] ?? 0), manifest.digest == digest,
                  manifest.entries.contains(entry), let bytes = files[entry.name] else { throw AnnexTransportError.malformedResponse }
            let validator = "\"\(entry.digest)\""
            return (etag == validator ? .notModified : .asset(bytes, etag: validator), nil)
        case .data(let id, let operation):
            guard editions[id] != nil else { throw AnnexTransportError.invalidEndpoint }
            let old = sheets[id]?.revision ?? 0
            let reply = try sheets[id, default: Sheet()].perform(operation)
            return (.data(reply), old == sheets[id]?.revision ? nil : try change(id, action: .data, target: target))
        case .mentionTargets, .comments, .createComment, .reply:
            // The sample computer answers these through `comments(_:)`.
            throw AnnexTransportError.unsupportedCapability("agentArtifactComments")
        }
    }

    // MARK: Comments

    mutating func comments(_ request: CompanionArtifactCommentRequest) throws -> CompanionArtifactCommentResult {
        guard supportsComments else { throw AnnexTransportError.unsupportedCapability("agentArtifactComments") }
        let artifact = request.artifactID
        guard let latest = editions[artifact] else { throw AnnexTransportError.invalidEndpoint }
        try request.validate()
        if case .list = request { return .threads(threads[artifact] ?? []) }
        if failingPosts > 0 { failingPosts -= 1; throw AnnexTransportError.disconnected }
        switch request {
        case .list: return .threads([])
        case .create(let id, _, let version, let anchor, let body):
            guard (1...latest).contains(version) else { throw AnnexTransportError.invalidEndpoint }
            if let existing = threads[artifact]?.first(where: { $0.id == id }) { return .posted(.init(entry: .thread(existing))) }
            let thread = CompanionArtifactThread(id: id, artifactID: artifact, version: version, anchor: anchor, author: .user,
                                                 text: body.text, mentions: body.mentions,
                                                 assignedToDispatcher: body.assignedToDispatcher, createdAt: commentTime(), replies: [])
            threads[artifact, default: []].append(thread)
            return .posted(.init(entry: .thread(thread), deliveries: deliveries()))
        case .reply(let id, _, let threadID, let body):
            let reply = try append(.init(id: id, author: .user, text: body.text, mentions: body.mentions, createdAt: commentTime()),
                                   to: threadID, artifactID: artifact)
            return .posted(.init(entry: .reply(reply, threadID: threadID), deliveries: deliveries()))
        }
    }

    private mutating func deliveries() -> [A.DeliveryOutcome] {
        defer { missesNextDelivery = false }
        return missesNextDelivery ? [.init(agentId: "cedar", name: "Cedar", status: .waiting, reason: "agent-artifact:agent-waiting")] : []
    }

    /// The reply as stored: the first one wins when it is sent again.
    private mutating func append(_ reply: CompanionArtifactReply, to threadID: String, artifactID: String) throws -> CompanionArtifactReply {
        guard let index = threads[artifactID]?.firstIndex(where: { $0.id == threadID }) else { throw AnnexTransportError.invalidEndpoint }
        if let existing = threads[artifactID]?[index].replies.first(where: { $0.id == reply.id }) { return existing }
        threads[artifactID]?[index].replies.append(reply)
        return reply
    }

    /// The agents a desktop would hand this post to: everyone mentioned, the Dispatcher when assigned, else the artifact's agent.
    static func responders(to request: CompanionArtifactCommentRequest, dispatcher: String) -> [CompanionArtifactCommentAuthor] {
        let body: CompanionArtifactCommentText
        switch request {
        case .list: return []
        case .create(_, _, _, _, let text), .reply(_, _, _, let text): body = text
        }
        var authors = body.mentions.map { CompanionArtifactCommentAuthor(kind: .agent, agentID: $0.agentID, name: $0.name) }
        if body.assignedToDispatcher { authors.append(.init(kind: .dispatcher, name: dispatcher)) }
        return authors.isEmpty ? [.init(kind: .agent, agentID: CompanionPreviewService.target.agentID, name: "River")] : authors
    }

    /// One simulated answer inside the thread. `requestID` keeps a retried post from being answered twice.
    mutating func answer(threadID: String, artifactID: String, requestID: String, by author: CompanionArtifactCommentAuthor) throws {
        let text = author.kind == .dispatcher ? "I’ll find the right agent for this and report back here."
            : "Thanks, I’m looking at this now."
        _ = try append(.init(id: "\(requestID)-\(author.agentID ?? "dispatcher")", author: author, text: text, mentions: [], createdAt: commentTime()),
                       to: threadID, artifactID: artifactID)
    }
}
#endif
