import Foundation

/// Scoped work counters for deterministic performance regressions. No source text is captured.
nonisolated enum CompanionStreamWork {
    enum Event: Sendable {
        case parsedBytes(Int), scannedBytes(Int), messageIDComparison, fallback
        /// Timeline items walked, and conversations re-read, by a store write.
        case historyItemsRead(Int), conversationSync
        /// A completed tool's output scanned for content file paths.
        case completedToolPathScan
    }
    @TaskLocal static var record: (@Sendable (Event) -> Void)? = nil
}

/// Synchronous parse accounting. The observer is TaskLocal and never escapes this call;
/// the meter owns only a lock and an integer, including when tests collect concurrent jobs.
nonisolated final class CompanionStreamByteMeter: @unchecked Sendable {
    nonisolated deinit {}
    private let lock: NSLock = NSLock()
    private var bytes: Int = 0
    func record(_ event: CompanionStreamWork.Event) {
        switch event {
        case .parsedBytes(let count), .scannedBytes(let count): lock.withLock { bytes += count }
        default: break
        }
    }
    var total: Int { lock.withLock { bytes } }
}
