import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Only small references survive a snapshot. Protocol negotiation can replace this inline adapter
/// without changing the store, row identity, or sender resolver.
nonisolated struct CompanionIconCatalog: Codable, Sendable, Equatable {
    var projects: [String: CompanionIconReference] = [:]
    var agents: [String: CompanionIconReference] = [:]

    var references: Set<CompanionIconReference> { Set(projects.values).union(agents.values) }


    static func omissionNotice(_ snapshot: AnnexEnvelope, usesReferences: Bool) -> String? {
        let usedFields: Set<String> = usesReferences ? ["iconRefs"] : ["agentIcons", "projectIcons"]
        guard snapshot.snapshotTruncated?.omitted.contains(where: usedFields.contains) == true else { return nil }
        return "Some images were left out of the latest desktop update to keep it small. Previously loaded images are kept when available."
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
