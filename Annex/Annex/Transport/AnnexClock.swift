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

/// A clock that only moves when `advance(by:)` is called. Sleepers wake in deadline order once time
/// passes their deadline; a cancelled sleeper throws `CancellationError` like `Task.sleep`.
public nonisolated final class AnnexManualClock: @unchecked Sendable {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    private struct Sleeper { let deadline: Duration; let continuation: CheckedContinuation<Void, Error> }
    private let lock = NSLock()
    private let origin: Date
    private var elapsed: Duration = .zero
    private var sleepers: [UUID: Sleeper] = [:]
    private var cancelled: Set<UUID> = []
    private var waiters: [(isReady: () -> Bool, continuation: CheckedContinuation<Void, Never>)] = []

    public init(origin: Date = Date()) { self.origin = origin }

    public var clock: AnnexClock { AnnexClock(now: { [self] in now }, sleep: { @concurrent [self] in try await sleep(for: $0) },
                                               monotonicNow: { [self] in now.timeIntervalSinceReferenceDate }) }

    public var now: Date {
        lock.withLock { origin.addingTimeInterval(Self.seconds(elapsed)) }
    }
    /// Sleeps not yet woken or cancelled.
    public var sleeperCount: Int { lock.withLock { sleepers.count } }

    /// Returns once at least `count` sleepers are waiting, so a test advances only after the code under test has started its wait.
    public func waitForSleepers(_ count: Int = 1) async {
        await wait { self.sleepers.count >= count }
    }

    /// Returns once a sleeper due exactly `delay` from now is waiting. A count can be met by other waits (a heartbeat,
    /// a deadline); this names the one the test means to fire.
    public func waitForSleeper(due delay: Duration) async {
        await wait { self.sleepers.values.contains { $0.deadline == self.elapsed + delay } }
    }

    /// `isReady` runs under `lock`.
    private func wait(until isReady: @escaping () -> Bool) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock {
                if isReady() { return true }
                waiters.append((isReady, continuation)); return false
            }
            if ready { continuation.resume() }
        }
    }

    public func advance(by duration: Duration) {
        let due: [Sleeper] = lock.withLock {
            elapsed += duration
            let due = sleepers.filter { $0.value.deadline <= elapsed }
            for id in due.keys { sleepers.removeValue(forKey: id) }
            return due.values.sorted { $0.deadline < $1.deadline }
        }
        for sleeper in due { sleeper.continuation.resume() }
    }

    private func sleep(for duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enum Outcome { case wait, wake, cancel }
                let (outcome, ready): (Outcome, [CheckedContinuation<Void, Never>]) = lock.withLock {
                    if cancelled.remove(id) != nil { return (.cancel, []) }
                    if duration <= .zero { return (.wake, []) }
                    sleepers[id] = Sleeper(deadline: elapsed + duration, continuation: continuation)
                    let ready = waiters.filter { $0.isReady() }.map(\.continuation)
                    waiters.removeAll { $0.isReady() }
                    return (.wait, ready)
                }
                for waiter in ready { waiter.resume() }
                switch outcome {
                case .wait: break
                case .wake: continuation.resume()
                case .cancel: continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let sleeper: Sleeper? = lock.withLock {
                guard let sleeper = sleepers.removeValue(forKey: id) else { cancelled.insert(id); return nil }
                return sleeper
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
