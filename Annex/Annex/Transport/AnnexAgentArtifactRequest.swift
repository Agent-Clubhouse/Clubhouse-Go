import Foundation

nonisolated public extension AnnexAgentArtifact {
    enum Request: Sendable {
        case list(agentID: String?, projectID: String?)
        case manifest(id: String, version: Int)
        case asset(id: String, version: Int, digest: String, entry: Manifest.Entry, ifNoneMatch: String? = nil)
        case data(id: String, operation: Operation)
        case mentionTargets
        case comments(id: String)
        case createComment(id: String, draft: CommentDraft)
        case reply(id: String, threadID: String, draft: CommentDraft)

        /// These need `supportsAgentArtifactComments`, not only artifacts.
        var usesComments: Bool {
            switch self {
            case .list, .manifest, .asset, .data: false
            case .mentionTargets, .comments, .createComment, .reply: true
            }
        }

        struct Route {
            var path = ["api", "v1", "mobile", "agent-artifacts"]
            var query: [URLQueryItem] = []
            var etag: String?
            var body: Data?
            var maximumBytes = 2 * 1024 * 1024
            var asset = false
        }

        func route() throws -> Route {
            var route = Route()
            switch self {
            case .list(let agent, let project):
                for (key, value) in [("agentId", agent), ("projectId", project)] {
                    if let value {
                        guard !value.isEmpty, value.utf8.count <= 1024 else { throw AnnexTransportError.invalidEndpoint }
                        route.query.append(.init(name: key, value: value))
                    }
                }
            case .manifest(let id, let version):
                guard validID(id), version > 0 else { throw AnnexTransportError.invalidEndpoint }
                route.path += [id, "versions", String(version), "manifest"]
            case .asset(let id, let version, let digest, let file, let etag):
                guard validID(id), version > 0, isDigest(digest), isDigest(file.digest),
                      (0...caps.snapshotBytes).contains(file.bytes), let mime = mimeType(file.name),
                      matches(file.contentType, mime: mime) else { throw AnnexTransportError.invalidEndpoint }
                if let etag {
                    guard (1...256).contains(etag.utf8.count), etag.utf8.allSatisfy({ (33...126).contains($0) }) else {
                        throw AnnexTransportError.invalidEndpoint
                    }
                    route.etag = etag
                }
                route.path += [id, "versions", String(version), "files"] + file.name.components(separatedBy: "/")
                route.query = [.init(name: "digest", value: digest)]
                // Leave room for a small typed 4xx error even for a tiny file. Verify exact size before use.
                route.maximumBytes = max(1024, file.bytes)
                route.asset = true
            case .data(let id, let operation):
                guard validID(id) else { throw AnnexTransportError.invalidEndpoint }
                route.path += [id, "data"]
                route.body = try operation.body()
                route.maximumBytes = caps.envelopeBytes
            case .mentionTargets:
                route.path.append("mention-targets")
            case .comments(let id):
                guard validID(id) else { throw AnnexTransportError.invalidEndpoint }
                route.path += [id, "comments"]
                route.maximumBytes = commentCaps.listBytes
            case .createComment(let id, let draft):
                guard validID(id) else { throw AnnexTransportError.invalidEndpoint }
                route.path += [id, "comments"]
                route.body = try draft.body(isReply: false)
                route.maximumBytes = caps.envelopeBytes
            case .reply(let id, let threadID, let draft):
                guard validID(id), isThreadID(threadID) else { throw AnnexTransportError.invalidEndpoint }
                route.path += [id, "comments", threadID, "replies"]
                route.body = try draft.body(isReply: true)
                route.maximumBytes = caps.envelopeBytes
            }
            return route
        }

        #if canImport(CryptoKit)
        func decode(_ response: AnnexHTTPResponse) throws -> Reply {
            if response.status == 304, case .asset(_, _, _, _, .some) = self, response.data.isEmpty { return .notModified }
            guard response.status == 200 else {
                let code = failureCode(response.data)
                switch response.status {
                case 403 where !usesComments || code == nil: throw AnnexTransportError.forbidden
                case 404: throw AnnexTransportError.rejected(status: 404, code: code ?? "agent-artifact:not-found")
                case 409: throw AnnexTransportError.rejected(status: 409, code: code ?? "agent-artifact:version-mismatch")
                case 429: throw AnnexTransportError.rateLimited(code: code, retryAfterSeconds: response.retryAfter)
                default: throw AnnexTransportError.rejected(status: response.status, code: code)
                }
            }
            let bytes = response.data
            switch self {
            case .list(let agent, let project):
                return .list(try AnnexAgentArtifact.list(from: bytes, agentID: agent, projectID: project))
            case .manifest(let id, let version):
                return .manifest(try AnnexAgentArtifact.manifest(from: bytes, id: id, version: version))
            case .asset(_, _, _, let file, _):
                guard bytes.count == file.bytes, AnnexCertificatePin.digest(bytes) == file.digest,
                      let type = response.contentType, let mime = mimeType(file.name), matches(type, mime: mime)
                else { throw AnnexTransportError.malformedResponse }
                return .asset(bytes, etag: response.etag)
            case .data(_, let operation):
                return .data(try operation.reply(Operation.decodeJSON(bytes)))
            case .mentionTargets:
                let result = try JSONDecoder().decode(MentionTargets.self, from: bytes)
                try result.validate()
                return .mentionTargets(result)
            case .comments(let id):
                let result = try JSONDecoder().decode(Comments.self, from: bytes)
                try result.validate(id: id)
                return .comments(result)
            case .createComment(let id, let draft):
                let result = try JSONDecoder().decode(CreatedComment.self, from: bytes)
                try result.validate(id: id, draft: draft)
                return .createdComment(result)
            case .reply(let id, let threadID, _):
                let result = try JSONDecoder().decode(CreatedReply.self, from: bytes)
                try result.validate(id: id, threadID: threadID)
                return .createdReply(result)
            }
        }
        #endif
    }

    enum Reply: Sendable, Equatable {
        case list([Summary])
        case manifest(Manifest)
        case asset(Data, etag: String?)
        case notModified
        case data(AnnexJSON)
        case mentionTargets(MentionTargets)
        case comments(Comments)
        case createdComment(CreatedComment)
        case createdReply(CreatedReply)
    }
}
