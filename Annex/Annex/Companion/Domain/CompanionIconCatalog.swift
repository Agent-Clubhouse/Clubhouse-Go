import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// The current desktop sends only small, versioned icon references to the live catalog.
nonisolated struct CompanionIconCatalog: Codable, Sendable, Equatable {
    var projects: [String: CompanionIconReference] = [:]
    var agents: [String: CompanionIconReference] = [:]

    var references: Set<CompanionIconReference> { Set(projects.values).union(agents.values) }

    func applyingSnapshot(_ snapshot: AnnexEnvelope, host: String, store: CompanionIconStore) async -> Self {
        let omitted = Set(snapshot.snapshotTruncated?.omitted ?? [])
        var result = self
        if !omitted.contains("iconRefs") { result.applyReferences(snapshot.payload?["iconRefs"], host: host) }
        await store.setReferences(result.references, for: host)
        return result
    }

    static func omissionNotice(_ snapshot: AnnexEnvelope) -> String? {
        guard snapshot.snapshotTruncated?.omitted.contains("iconRefs") == true else { return nil }
        return "Some images were left out of the latest computer update to keep it small. Previously loaded images are kept when available."
    }

    /// Only object submaps establish absence. Missing/null/invalid maps are unknown.
    mutating func applyReferences(_ value: AnnexJSON?, host: String) {
        if case .object(let entries)? = value?["projects"] {
            projects = entries.reduce(into: [:]) { result, entry in
                if !entry.key.isEmpty, let metadata = CompanionIconMetadata(entry.value) { result[entry.key] = .init(host: host, kind: .project, id: entry.key, version: entry.value["version"]!.string!, metadata: metadata) }
            }
        }
        if case .object(let entries)? = value?["agents"] {
            agents = entries.reduce(into: [:]) { result, entry in
                if !entry.key.isEmpty, let metadata = CompanionIconMetadata(entry.value) { result[entry.key] = .init(host: host, kind: .agent, id: entry.key, version: entry.value["version"]!.string!, metadata: metadata) }
            }
        }
    }

}
