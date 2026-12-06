import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

// Image ingestion remains on the platform's validated image implementation.
nonisolated extension CompanionIconCatalog {
    func applyingSnapshot(_ snapshot: AnnexEnvelope, usesReferences: Bool, host: String, store: CompanionIconStore) async -> Self {
        let omitted = Set(snapshot.snapshotTruncated?.omitted ?? [])
        if usesReferences {
            var result = self
            if !omitted.contains("iconRefs") { result.applyReferences(snapshot.payload?["iconRefs"], host: host) }
            await store.setReferences(result.references, for: host)
            return result
        }
        var result = await Self.inline(projects: omitted.contains("projectIcons") ? nil : snapshot.payload?["projectIcons"],
                                       agents: omitted.contains("agentIcons") ? nil : snapshot.payload?["agentIcons"],
                                       host: host, store: store)
        if omitted.contains("projectIcons") { result.projects = projects }
        if omitted.contains("agentIcons") { result.agents = agents }
        await store.setReferences(result.references, for: host)
        return result
    }

    static func inline(projects: AnnexJSON?, agents: AnnexJSON?, host: String, store: CompanionIconStore) async -> Self {
        var result = Self()
        if case .object(let values) = projects {
            for (id, value) in values {
                if let url = value.string { result.projects[id] = await store.ingest(dataURL: url, host: host, kind: .project, id: id) }
            }
        }
        if case .object(let values) = agents {
            for (id, value) in values {
                if let url = value.string { result.agents[id] = await store.ingest(dataURL: url, host: host, kind: .agent, id: id) }
            }
        }
        return result
    }
}
