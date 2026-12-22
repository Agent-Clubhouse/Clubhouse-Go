import Testing

/// The fixture never reached the state a test was waiting for.
struct WaitTimedOut: Error {}

/// Polls until `condition` holds. After `timeout` it fails the test at the caller's line and throws.
/// The limit is generous because a loaded runner can stall the main actor for seconds at a time (#1378);
/// a passing wait still returns within one poll of its condition.
func waitUntil(_ what: String = "the fixture condition", timeout: Duration = .seconds(30),
               sourceLocation: SourceLocation = #_sourceLocation, isolation: isolated (any Actor)? = #isolation,
               _ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !(await condition()) {
        guard ContinuousClock.now < deadline else {
            Issue.record("Timed out waiting for \(what)", sourceLocation: sourceLocation)
            throw WaitTimedOut()
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}
