import XCTest

/// Condition waits for hosted tests that check every 10 ms instead of on XCTNSPredicateExpectation's ~1 s timer.
///
/// `fulfillment(of: [expectation(for: NSPredicate …)], timeout:)` only re-evaluates its predicate about once a
/// second, so each wait costs ~1 s even when the condition holds a frame later. On the hosted lane that added up to
/// ~45 s for one 45-wait Unicode test, and to minutes across the bundle (#975). These helpers keep the same contract:
/// each condition must become true at least once within the timeout (it latches, like a fulfilled expectation), and
/// a timeout records a test failure and returns rather than throwing.
///
/// Checks run as main-queue timer callbacks, not as resumptions of the waiting task. A wait that polled with a 10 ms
/// `Task.sleep` failed on a hosted shard (run 48469095350); suspected cause: late `Task.sleep` resumes on loaded
/// runners spending the budget, after which the old loop failed at the deadline without checking the condition
/// again. A callback checks the real state whenever the main queue is free, and the condition is always checked
/// once more at or after the deadline before a failure is recorded. A condition that turns true only after the
/// deadline still passes if the main thread was blocked across the deadline; that is accepted.
extension XCTestCase {
    @MainActor func waitForCondition(timeout: TimeInterval, _ description: String = "condition",
                                     file: StaticString = #filePath, line: UInt = #line,
                                     _ condition: @MainActor () -> Bool) async {
        if condition() { return }
        let outcome = await withoutActuallyEscaping(condition) { condition in
            await MainQueueConditionPoll.run(timeout: timeout) { condition() }
        }
        switch outcome {
        case .met: return
        case .cancelled: XCTFail("Condition wait cancelled before its condition held", file: file, line: line)
        case .timedOut:
            XCTFail("Asynchronous wait failed: exceeded timeout of \(timeout) seconds, with unmet \(description)",
                    file: file, line: line)
        }
    }

    /// `waitForCondition` for a step the rest of the test depends on: also throws, so the test stops there.
    @MainActor func waitUntilMet(_ description: String = "condition", timeout: TimeInterval = 5,
                              file: StaticString = #filePath, line: UInt = #line,
                              _ condition: @MainActor () -> Bool) async throws {
        var held = false
        await waitForCondition(timeout: timeout, description, file: file, line: line) {
            held = held || condition()
            return held
        }
        if !held { throw ConditionNotMet(description: description) }
    }

    @MainActor func waitForConditions(timeout: TimeInterval, file: StaticString = #filePath, line: UInt = #line,
                                      all conditions: [@MainActor () -> Bool]) async {
        var met = Array(repeating: false, count: conditions.count)
        let latch = { @MainActor () -> Bool in
            for index in conditions.indices where !met[index] && conditions[index]() { met[index] = true }
            return !met.contains(false)
        }
        if latch() { return }
        switch await MainQueueConditionPoll.run(timeout: timeout, latch) {
        case .met: return
        case .cancelled: XCTFail("Condition wait cancelled before its conditions held", file: file, line: line)
        case .timedOut:
            let unmet = met.indices.filter { !met[$0] }.map(String.init).joined(separator: ", ")
            XCTFail("Asynchronous wait failed: exceeded timeout of \(timeout) seconds, with unmet conditions at index \(unmet)",
                    file: file, line: line)
        }
    }
}

/// Whether an async `condition` holds before `timeout`, checked every 10 ms, for tests that report the answer themselves.
/// The limit is generous because hosted runners stall for seconds; a wait that succeeds returns right away.
func eventually(timeout: Duration = .seconds(20), isolation: isolated (any Actor)? = #isolation,
                _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !(await condition()) {
        guard ContinuousClock.now < deadline, !Task.isCancelled else { return await condition() }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

private struct ConditionNotMet: Error { let description: String }

/// Polls a main-actor condition until it holds, the deadline passes, or the waiting task is cancelled. A one-shot
/// main-queue timer is rescheduled 10 ms after each check, so a slow check never queues the next one behind it.
/// The condition is released before `run` returns, so a non-escaping closure may be passed through
/// `withoutActuallyEscaping`.
@MainActor final class MainQueueConditionPoll {
    enum Outcome { case met, timedOut, cancelled }
    private var condition: (@MainActor () -> Bool)?
    private var outcome = Outcome.cancelled

    private init(_ condition: @escaping @MainActor () -> Bool) { self.condition = condition }

    static func run(timeout: TimeInterval, _ condition: @escaping @MainActor () -> Bool) async -> Outcome {
        let poll = MainQueueConditionPoll(condition)
        defer { poll.condition = nil }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeout * 1000)))
        let timer = DispatchSource.makeTimerSource(queue: .main)
        await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                timer.setCancelHandler { done.resume() }
                timer.setEventHandler {
                    MainActor.assumeIsolated {
                        guard let condition = poll.condition else { timer.cancel(); return }
                        if condition() {
                            poll.outcome = .met
                        } else if ContinuousClock.now >= deadline {
                            poll.outcome = .timedOut
                        } else {
                            timer.schedule(deadline: .now() + .milliseconds(10), repeating: .never, leeway: .milliseconds(2))
                            return
                        }
                        poll.condition = nil
                        timer.cancel()
                    }
                }
                timer.schedule(deadline: .now() + .milliseconds(10), repeating: .never, leeway: .milliseconds(2))
                timer.activate()
            }
        } onCancel: {
            timer.cancel()
        }
        return poll.outcome
    }
}
