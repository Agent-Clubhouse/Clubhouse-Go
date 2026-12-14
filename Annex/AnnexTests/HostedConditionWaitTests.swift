import XCTest

/// The hosted condition waits' own contract (#975): check once more at the deadline, fail at the bound, fail on
/// cancellation without checking afterwards, and latch each of several conditions.
@MainActor final class HostedConditionWaitTests: XCTestCase {
    func testConditionIsCheckedOnceMoreAtTheDeadline() async {
        let calls = CallCounter()
        // Already past a zero bound after the first check: only the deadline check can see it hold.
        await waitForCondition(timeout: 0, "second call") { calls.count += 1; return calls.count == 2 }
        XCTAssertEqual(calls.count, 2)
    }

    func testConditionThatNeverHoldsFailsAtTheBound() async {
        expectFailure(containing: "exceeded timeout of 0.0 seconds, with unmet never")
        let calls = CallCounter()
        await waitForCondition(timeout: 0, "never") { calls.count += 1; return false }
        XCTAssertEqual(calls.count, 2, "The immediate check and one deadline check")
    }

    func testCancelledWaitFailsAndStopsChecking() async {
        expectFailure(containing: "Condition wait cancelled before its condition held")
        let calls = CallCounter()
        let waiting = Task { @MainActor in await self.waitForCondition(timeout: 5, "cancelled") { calls.count += 1; return false } }
        await waitForCondition(timeout: 5, "polling started") { calls.count > 1 }
        waiting.cancel()
        await waiting.value
        let callsAtReturn = calls.count
        // Let several 10 ms checks' worth of main-queue ticks pass, observed by another wait rather than a sleep.
        let ticks = CallCounter()
        await waitForCondition(timeout: 5, "five ticks") { ticks.count += 1; return ticks.count > 5 }
        XCTAssertEqual(calls.count, callsAtReturn, "A cancelled wait must not check its condition again")
    }

    func testEachConditionLatchesOnItsOwnCall() async {
        let first = CallCounter(), second = CallCounter()
        // The first holds only on its second call, the second only from its fourth.
        await waitForConditions(timeout: 5, all: [{ first.count += 1; return first.count == 2 },
                                                  { second.count += 1; return second.count >= 4 }])
        XCTAssertEqual(first.count, 2, "A met condition is latched and not checked again")
        XCTAssertEqual(second.count, 4)
    }

    private func expectFailure(containing message: String) {
        let options = XCTExpectedFailure.Options()
        options.isStrict = true
        options.issueMatcher = { $0.compactDescription.contains(message) }
        XCTExpectFailure("The wait must record: \(message)", options: options)
    }
}

@MainActor private final class CallCounter { var count = 0 }
