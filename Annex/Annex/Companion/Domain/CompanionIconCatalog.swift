import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

// Image reference ownership stays with the platform image implementation.
nonisolated extension CompanionIconCatalog {
    func applyingSnapshot(_ snapshot: AnnexEnvelope, host: String, store: CompanionIconStore) async -> Self {
        let omitted = Set(snapshot.snapshotTruncated?.omitted ?? [])
        var result = self
        if !omitted.contains("iconRefs") { result.applyReferences(snapshot.payload?["iconRefs"], host: host) }
        await store.setReferences(result.references, for: host)
        return result
    }

}
