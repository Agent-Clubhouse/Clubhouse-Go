import Foundation

/// Wall time and waiting for the transport and the companion store. `.live` is the system clock;
/// tests inject `AnnexManualClock` so timeouts and retry waits run without real sleeps.
public struct AnnexClock: Sendable {
    public let now: @Sendable () -> Date
    public let sleep: @Sendable (Duration) async throws -> Void
    public init(now: @escaping @Sendable () -> Date, sleep: @escaping @Sendable (Duration) async throws -> Void) {
        self.now = now; self.sleep = sleep
    }
    public static let live = AnnexClock(now: { Date() }, sleep: { try await Task.sleep(for: $0) })
}
