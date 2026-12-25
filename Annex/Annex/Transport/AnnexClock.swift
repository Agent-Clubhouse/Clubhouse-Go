import Foundation

/// Wall time, monotonic deadlines and waiting for the transport and the companion store. `.live` is the system clock;
/// tests inject `AnnexManualClock` so timeouts and retry waits run without real sleeps.
/// Explicitly `nonisolated` so targets compiled with default MainActor isolation never synthesize a
/// MainActor-isolated struct thunk around `sleep` (which miscompiles 128-bit `Duration` arguments in Swift 6.2.0).
/// `sleep` is explicitly `@concurrent`. Under approachable concurrency a bare async function type means
/// `nonisolated(nonsending)`: the caller skips its own hop back and trusts the callee to return on the caller's actor.
/// Xcode 26.5 compiled `AnnexManualClock.clock`'s closure as `@concurrent` and stored it in that field without a
/// conversion thunk, so MainActor callers got a corrupted `Duration` and resumed off the main thread (#1019).
/// With `@concurrent` every caller hops back to its own actor after the call.
public nonisolated struct AnnexClock: Sendable {
    public let now: @Sendable () -> Date
    public let sleep: @concurrent @Sendable (Duration) async throws -> Void
    public let monotonicNow: @Sendable () -> TimeInterval
    public init(now: @escaping @Sendable () -> Date, sleep: @escaping @concurrent @Sendable (Duration) async throws -> Void,
                monotonicNow: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now; self.sleep = sleep; self.monotonicNow = monotonicNow
    }
    public static let live = AnnexClock(now: { Date() }, sleep: { @concurrent in try await Task.sleep(for: $0) })
}

extension AnnexClock {
    /// The delayed main-actor action behind debounces, throttles and deadlines: runs `action` after `delay` unless the
    /// returned task is cancelled first. Cancel and replace the task to debounce; keep the pending one to throttle.
    @MainActor @discardableResult
    public func after(_ delay: Duration, perform action: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        Task {
            do { try Task.checkCancellation(); try await sleep(delay) } catch { return }
            guard !Task.isCancelled else { return }
            await action()
        }
    }
}
