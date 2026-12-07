import Foundation

/// An append witness made at the mutation site, never inferred from an equal-length String.
/// Replacement (including canonically equivalent UTF-8) starts a new generation. Copies of
/// a message retain the witness, so a renderer may skip intermediate transport revisions.
nonisolated struct CompanionStreamRevision: Sendable, Equatable, Hashable {
    private(set) var generation = UUID()
    private(set) var revision: UInt64 = 0
    private(set) var byteCount: Int
    private(set) var containsCR: Bool

    init(text: String) {
        byteCount = text.utf8.count
        containsCR = text.utf8.contains(13)
        CompanionStreamWork.record?(.scannedBytes(byteCount))
    }

    mutating func append(_ text: String) {
        let count = text.utf8.count
        containsCR = containsCR || text.utf8.contains(13)
        byteCount += count
        revision += 1
        CompanionStreamWork.record?(.scannedBytes(count))
    }
}
