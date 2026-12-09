import XCTest

/// Condition waits for hosted tests that check every 10 ms instead of on XCTNSPredicateExpectation's ~1 s timer.
///
/// `fulfillment(of: [expectation(for: NSPredicate …)], timeout:)` only re-evaluates its predicate about once a
/// second, so each wait costs ~1 s even when the condition holds a frame later. On the hosted lane that added up to
/// ~45 s for one 45-wait Unicode test, and to minutes across the bundle (#975). These helpers keep the same contract:
/// each condition must become true at least once within the timeout (it latches, like a fulfilled expectation), and
/// a timeout records a test failure and returns rather than throwing.
extension XCTestCase {
    @MainActor func waitForCondition(timeout: TimeInterval, _ description: String = "condition",
                                     file: StaticString = #filePath, line: UInt = #line,
                                     _ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeout * 1000)))
        while !condition() {
            guard await pause(file: file, line: line) else { return }
            guard ContinuousClock.now < deadline else {
                XCTFail("Asynchronous wait failed: exceeded timeout of \(timeout) seconds, with unmet \(description)",
                        file: file, line: line)
                return
            }
        }
    }

    @MainActor func waitForConditions(timeout: TimeInterval, file: StaticString = #filePath, line: UInt = #line,
                                      all conditions: [@MainActor () -> Bool]) async {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeout * 1000)))
        var met = Array(repeating: false, count: conditions.count)
        while true {
            for index in conditions.indices where !met[index] && conditions[index]() { met[index] = true }
            if !met.contains(false) { return }
            if ContinuousClock.now >= deadline { break }
            guard await pause(file: file, line: line) else { return }
        }
        let unmet = met.indices.filter { !met[$0] }.map(String.init).joined(separator: ", ")
        XCTFail("Asynchronous wait failed: exceeded timeout of \(timeout) seconds, with unmet conditions at index \(unmet)",
                file: file, line: line)
    }

    /// One 10 ms polling pause; false (after recording a failure) when the test's task was cancelled.
    @MainActor private func pause(file: StaticString, line: UInt) async -> Bool {
        do {
            try await Task.sleep(for: .milliseconds(10)) // Condition polling only; never repeats an action.
            return true
        } catch {
            XCTFail("Condition wait cancelled before its condition held", file: file, line: line)
            return false
        }
    }
}
