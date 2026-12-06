import Foundation

/// Scoped work counters for deterministic performance regressions. No source text is captured.
nonisolated enum CompanionStreamWork {
    enum Event: Sendable { case parsedBytes(Int), scannedBytes(Int), messageIDComparison, fallback }
    @TaskLocal static var record: (@Sendable (Event) -> Void)? = nil
}
