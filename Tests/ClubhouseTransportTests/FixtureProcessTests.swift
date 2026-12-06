#if os(macOS)
import Darwin
import Foundation
import Testing

@Test func fixtureProcessCanStopAfterItAlreadyExited() async throws {
    let fixture = try FixtureProcess(executableURL: URL(fileURLWithPath: "/usr/bin/true"), arguments: [])
    try await fixture.stopping {
        try #require(await fixture.exited(within: .seconds(2)))
        await fixture.stop()
        try #require(!fixture.process.isRunning)
        #expect(fixture.process.terminationStatus == 0)
    }
}

@Test func fixtureProcessKillsAChildThatIgnoresTermination() async throws {
    let fixture = try FixtureProcess(arguments: [
        "node", "-e",
        "process.on('SIGTERM', () => {}); process.stdout.write('ready\\n'); setInterval(() => {}, 1000);"
    ])
    try await fixture.stopping {
        #expect(try await fixture.read(upToCount: 6) == Data("ready\n".utf8))
        let started = ContinuousClock.now
        await fixture.stop(gracePeriod: .milliseconds(50))
        #expect(ContinuousClock.now - started < .seconds(3))
        try #require(!fixture.process.isRunning)
        #expect(fixture.process.terminationReason == .uncaughtSignal)
        #expect(fixture.process.terminationStatus == SIGKILL)
    }
}

/// Stopping fixtures must not hold cooperative-pool threads while they shut down: a pool only as wide as the runner's cores
/// stalls every other test, including ones that measure their own deadlines. One fixture per core ignores SIGTERM and exits
/// only once a probe, which needs a pool thread, has run. If the stops held the pool, the probe could run only after their
/// grace period, when SIGKILL had already ended them. The oracle is the order of events, not a duration.
/// Width limit: one fixture per active processor saturates the pool only if the pool is no wider than that. At default width
/// a regression is caught only then; under LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 (width 1) it is always caught.
@Test(.timeLimit(.minutes(2))) func stoppingFixturesLeavesTheCooperativePoolFree() async throws {
    final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func append(_ event: String) { lock.withLock { list.append(event) } }
        var all: [String] { lock.withLock { list } }
    }
    let release = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-release-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: release) }
    let script = "trap '' TERM; echo ready; while [ ! -e \"$0\" ]; do sleep 0.05; done"
    var fixtures: [FixtureProcess] = []
    do {
        for _ in 0..<ProcessInfo.processInfo.activeProcessorCount {
            fixtures.append(try FixtureProcess(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script, release.path]))
        }
        for fixture in fixtures { #expect(try await fixture.readLine() == Data("ready".utf8)) }
    } catch {
        for fixture in fixtures { await fixture.stop() }
        throw error
    }
    let events = Events()
    await withTaskGroup(of: Void.self) { group in
        for fixture in fixtures {
            group.addTask {
                await fixture.stop(gracePeriod: .seconds(30))
                events.append("stopped")
            }
        }
        group.addTask {
            events.append("probe")
            FileManager.default.createFile(atPath: release.path, contents: nil)
        }
    }
    #expect(events.all.first == "probe", "A stop held the pool until its grace period ended: \(events.all)")
    for fixture in fixtures {
        #expect(fixture.process.terminationReason == .exit && fixture.process.terminationStatus == 0, "Ended by SIGKILL, not by the release")
    }
}

/// A body that throws still stops its fixture, and a stop whose task is cancelled mid-grace still sends SIGKILL after the
/// grace period and reaps the exit: cancellation never cuts cleanup short.
@Test(.timeLimit(.minutes(1))) func stoppingSurvivesAThrowAndACancellationMidGrace() async throws {
    struct Thrown: Error {}
    let thrown = try FixtureProcess(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "echo ready; exec /bin/sleep 30"])
    await #expect(throws: Thrown.self) {
        try await thrown.stopping {
            #expect(try await thrown.readLine() == Data("ready".utf8))
            throw Thrown()
        }
    }
    #expect(!thrown.process.isRunning)
    withKnownIssue("Fixture process timing can change thrown-body SIGTERM classification on CI (#961)", isIntermittent: true) {
        #expect(thrown.process.terminationReason == .uncaughtSignal && thrown.process.terminationStatus == SIGTERM)
    }

    let ignoring = try FixtureProcess(executableURL: URL(fileURLWithPath: "/bin/sh"),
                                      arguments: ["-c", "trap '' TERM; echo ready; while :; do sleep 0.05; done"])
    #expect(try await ignoring.readLine() == Data("ready".utf8))
    let stopping = Task { await ignoring.stop(gracePeriod: .milliseconds(200)) }
    try await Task.sleep(for: .milliseconds(50))
    stopping.cancel()
    await stopping.value
    #expect(!ignoring.process.isRunning && ignoring.process.terminationReason == .uncaughtSignal && ignoring.process.terminationStatus == SIGKILL)
}
#endif
