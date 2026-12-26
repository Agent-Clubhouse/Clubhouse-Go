import Testing
@testable import CompanionDomain

/// Use real elapsed time even when the call is running on a frozen manual clock.
struct VoiceGroupTimeout: Error, CustomStringConvertible {
    let step: String
    let sourceLocation: SourceLocation
    var description: String { "Timed out waiting for \(step) at \(sourceLocation)" }
}

/// Only synchronous predicates here. An async predicate could itself stall past the deadline.
@MainActor func waitForGroup(_ step: String, timeout: Duration = .seconds(10),
                             sourceLocation: SourceLocation = #_sourceLocation, until ready: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    try Task.checkCancellation()
    while !ready() {
        guard ContinuousClock.now < deadline else { throw VoiceGroupTimeout(step: step, sourceLocation: sourceLocation) }
        try await Task.sleep(for: .milliseconds(1))
    }
}

/// Race a suspending operation against a real deadline. A task group would still join an unresponsive
/// loser on exit. The stream also wakes on parent cancellation, and we cancel both tasks on every exit.
@MainActor func groupStep<Value: Sendable>(
    _ step: String, timeout: Duration = .seconds(10), sourceLocation: SourceLocation = #_sourceLocation,
    _ operation: @escaping @MainActor () async throws -> Value
) async throws -> Value {
    try Task.checkCancellation()
    let (stream, result) = AsyncThrowingStream<Value, Error>.makeStream()
    let deadline = ContinuousClock.now + timeout
    let work = Task {
        do {
            try Task.checkCancellation()
            result.yield(try await operation())
            result.finish()
        } catch { result.finish(throwing: error) }
    }
    let timer = Task {
        try await Task.sleep(until: deadline, clock: .continuous)
        result.finish(throwing: VoiceGroupTimeout(step: step, sourceLocation: sourceLocation))
    }
    defer { work.cancel(); timer.cancel(); result.finish() }
    var iterator = stream.makeAsyncIterator()
    guard let value = try await iterator.next() else { throw CancellationError() }
    try Task.checkCancellation()
    return value
}

@MainActor extension CompanionGroupCallController {
    func beginTestAdd() async throws {
        try await groupStep("group hosts") { await self.beginAdd() }
    }

    func reviewTestAdd() async throws {
        try await groupStep("group prepare-add consent") { await self.review() }
    }

    func confirmTestAdd(_ consent: CompanionGroupCallConsentRequest) async throws {
        try await groupStep("group addParticipant answer for \(consent.id)") { await self.addParticipant(consent: consent) }
    }
}
