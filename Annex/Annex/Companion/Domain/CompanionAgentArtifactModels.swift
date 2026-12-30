import Foundation
import ClubhouseTransport

/// The only input to the scheme handler. No transport, filesystem URL, cookie store or credential.
nonisolated struct CompanionAgentArtifactSnapshot: Sendable {
    let manifest: AnnexAgentArtifact.Manifest
    let files: [String: Data]
    let declaresRemoteContent: Bool

    init(manifest: AnnexAgentArtifact.Manifest, files: [String: Data]) throws {
        try manifest.validate(id: manifest.artifactId, version: manifest.version)
        guard files.count == manifest.entries.count else { throw AnnexTransportError.malformedResponse }
        for entry in manifest.entries {
            guard let bytes = files[entry.name], bytes.count == entry.bytes, AnnexCertificatePin.digest(bytes) == entry.digest else {
                throw AnnexTransportError.malformedResponse
            }
        }
        declaresRemoteContent = files.contains { name, bytes in
            ["html", "js", "mjs", "css"].contains((name as NSString).pathExtension)
                && CompanionAgentArtifactPolicy.containsRemoteURL(bytes)
        }
        self.manifest = manifest
        self.files = files
    }

    @concurrent static func verified(_ manifest: AnnexAgentArtifact.Manifest, _ files: [String: Data]) async throws -> Self {
        try Task.checkCancellation()
        return try Self(manifest: manifest, files: files)
    }

    static func title(_ raw: String) -> String {
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty || UUID(uuidString: title) != nil ? "Untitled Artifact" : title
    }
}

@MainActor extension CompanionStore {
    func agentArtifacts(_ scope: CompanionAgentArtifactScope) async throws -> [AnnexAgentArtifact.Summary] {
        let target = scope.target
        guard case .list(let summaries) = try await agentArtifact(.list(agentID: target.agentID, projectID: target.projectID), scope: scope),
              summaries.allSatisfy({ $0.agentId == target.agentID && $0.projectId == target.projectID }) else {
            throw AnnexTransportError.malformedResponse
        }
        return AnnexAgentArtifact.Summary.mostRecentlyEditedFirst(summaries)
    }

    /// Complete verification before mounting. WebKit never causes a REST asset request, even on cache misses.
    func agentArtifactSnapshot(_ scope: CompanionAgentArtifactScope, id: String, version: Int,
                               expectedDigest: String?) async throws -> CompanionAgentArtifactSnapshot {
        guard case .manifest(let manifest) = try await agentArtifact(.manifest(id: id, version: version), scope: scope),
              manifest.agentId == scope.target.agentID, manifest.projectId == scope.target.projectID,
              expectedDigest == nil || manifest.digest == expectedDigest else { throw AnnexTransportError.malformedResponse }
        try manifest.validate(id: id, version: version)
        let files = try await withThrowingTaskGroup(of: (String, Data).self) { group in
            var result: [String: Data] = [:]
            for (index, file) in manifest.entries.enumerated() {
                // At most four pinned downloads at once, including when a snapshot contains 500 files.
                try Task.checkCancellation()
                group.addTask { [self] in
                    let request = AnnexAgentArtifact.Request.asset(id: id, version: version, digest: manifest.digest, entry: file)
                    guard case .asset(let data, _) = try await agentArtifact(request, scope: scope) else {
                        throw AnnexTransportError.malformedResponse
                    }
                    return (file.name, data)
                }
                if index >= 3, let (name, data) = try await group.next() {
                    result[name] = data
                }
            }
            for try await (name, data) in group { result[name] = data }
            return result
        }
        return try await .verified(manifest, files)
    }

    func agentArtifactData(_ operation: AnnexAgentArtifact.Operation, scope: CompanionAgentArtifactScope, id: String) async throws -> AnnexJSON {
        _ = try operation.body()
        guard case .data(let value) = try await agentArtifact(.data(id: id, operation: operation), scope: scope) else {
            throw AnnexTransportError.malformedResponse
        }
        return try operation.reply(value)
    }
}

/// Publication changes the available choices. Only an explicit selection changes a running page.
nonisolated struct CompanionAgentArtifactSelection: Sendable {
    let id: String
    private(set) var title: String
    private(set) var versions: [Int]
    private(set) var version: Int
    private(set) var digest: String?
    private(set) var latest: Int
    private(set) var deleted = false
    private(set) var offer: Int?
    private var latestDigest: String

    init(_ item: AnnexAgentArtifact.Summary) {
        id = item.id
        title = CompanionAgentArtifactSnapshot.title(item.title)
        versions = AnnexAgentArtifact.Summary.versionsNewestFirst(item.versions)
        version = item.latestVersion
        latest = item.latestVersion
        digest = item.latest.digest
        latestDigest = item.latest.digest
    }

    mutating func select(_ new: Int) {
        guard !deleted, versions.contains(new) else { return }
        version = new
        digest = new == latest ? latestDigest : nil
        if new == latest { offer = nil }
    }

    mutating func receive(_ change: AnnexAgentArtifact.Change) {
        guard !deleted, id == change.artifactId else { return }
        switch change.action {
        case .deleted:
            deleted = true
            offer = nil
        case .published:
            guard change.version == change.latestVersion, change.latestVersion > latest else { return }
            title = CompanionAgentArtifactSnapshot.title(change.title)
            latest = change.latestVersion
            latestDigest = change.digest
            versions = AnnexAgentArtifact.Summary.versionsNewestFirst(change.versions)
            offer = latest
        case .data, .cleared, .comments: break
        }
    }
}
