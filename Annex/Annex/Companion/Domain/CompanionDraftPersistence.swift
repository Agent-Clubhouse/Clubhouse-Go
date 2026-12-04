import Foundation

@MainActor protocol CompanionDraftPersistence: AnyObject {
    func load() -> [CompanionTarget: String]
    /// Immediate per-target recovery record. Nil/empty removes a draft on replay.
    func record(_ text: String?, for target: CompanionTarget)
    /// Compact the current snapshot, retiring recovery records only after it is written.
    func save(_ drafts: [CompanionTarget: String])
}
