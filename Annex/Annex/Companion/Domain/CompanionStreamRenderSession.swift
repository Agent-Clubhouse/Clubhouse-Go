import Foundation

/// One visible timeline owns one session. Parsing owns only Sendable values and never
/// occupies MainActor or takes the synchronous archive cache's lock. The nonisolated
/// mailbox coalesces updates even while cmark runs, rather than retaining a Task/source
/// for every transport event behind the actor's executor.
actor CompanionStreamRenderSession {
    private var queue: CompanionDeferredMarkdown.Queue
    // Actor-isolated frame pacing: elapsed time and the wait use one ContinuousClock, not the shared clock.
    private let clock = ContinuousClock()
    private let origin: ContinuousClock.Instant
    private nonisolated let inbox = CompanionStreamRenderInbox()
    private var worker: Task<Void, Never>?
    private var continuation: AsyncStream<CompanionDeferredMarkdown.Presentation>.Continuation?
    private var closed = false

    init(budget: CompanionDeferredMarkdown.Queue.Budget = .init()) {
        queue = .init(budget: budget)
        origin = clock.now
    }

    func updates() -> AsyncStream<CompanionDeferredMarkdown.Presentation> {
        let (stream, continuation) = AsyncStream<CompanionDeferredMarkdown.Presentation>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard !closed, self.continuation == nil else { continuation.finish(); return stream }
        self.continuation = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.close() } }
        return stream
    }

    nonisolated func submit(_ inputs: [CompanionDeferredMarkdown.Input], sequence: UInt64) {
        if inbox.offer(inputs, sequence: sequence) {
            Task { await wake() }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true; inbox.close()
        worker?.cancel(); worker = nil
        continuation?.finish(); continuation = nil
        queue.submit([], sequence: .max)
    }

    private var elapsed: Duration { origin.duration(to: clock.now) }

    private func wake() {
        guard !closed, worker == nil else { return }
        worker = Task { [weak self] in
            guard let self else { return }
            await self.drain()
        }
    }

    private func absorb() {
        guard let submission = inbox.take() else { return }
        let before = queue.snapshots.mapValues(\.key)
        let ids = queue.presentation.requestedIDs
        queue.submit(submission.inputs, sequence: submission.sequence)
        if before != queue.snapshots.mapValues(\.key) || ids != queue.presentation.requestedIDs {
            continuation?.yield(queue.presentation)
        }
    }

    private func drain() async {
        defer { worker = nil }
        while !closed, !Task.isCancelled {
            absorb()
            guard let delay = queue.delay(at: elapsed) else {
                if inbox.releaseIfEmpty() { return }
                continue
            }
            if delay > .zero {
                do { try await clock.sleep(for: delay) }
                catch { return }
            }
            guard !closed, !Task.isCancelled else { return }
            absorb()
            let rendered = queue.renderNext(at: elapsed) != nil
            // A source replacement/removal queued during cmark must be applied before
            // publication. An older append prefix remains valid and can make progress.
            await Task.yield()
            guard !closed, !Task.isCancelled else { return }
            absorb()
            if rendered { continuation?.yield(queue.presentation) }
        }
    }
}

/// Pure values, a lock and scheduling flags. No caller, task, continuation or UI owner
/// is retained. There is at most one not-yet-consumed submission, irrespective of parse
/// latency. Sequence admission also rejects late SwiftUI lifecycle submissions.
nonisolated final class CompanionStreamRenderInbox: @unchecked Sendable {
    nonisolated deinit {}
    struct Submission: Sendable {
        var inputs: [CompanionDeferredMarkdown.Input]
        var sequence: UInt64
    }
    private let lock: NSLock = NSLock()
    private var latest: Submission?
    private var sequence: UInt64?
    private var scheduled: Bool = false
    private var closed: Bool = false

    func offer(_ inputs: [CompanionDeferredMarkdown.Input], sequence: UInt64) -> Bool {
        lock.withLock {
            guard !closed, self.sequence.map({ sequence >= $0 }) ?? true else { return false }
            self.sequence = sequence
            latest = .init(inputs: inputs, sequence: sequence)
            guard !scheduled else { return false }
            scheduled = true
            return true
        }
    }

    func take() -> Submission? { lock.withLock { defer { latest = nil }; return latest } }
    func releaseIfEmpty() -> Bool {
        lock.withLock {
            guard latest == nil else { return false }
            scheduled = false
            return true
        }
    }
    func close() { lock.withLock { closed = true; latest = nil; scheduled = false } }
}
