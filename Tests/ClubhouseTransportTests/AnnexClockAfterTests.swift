import Testing
import AnnexTestSupport
import ClubhouseTransport

/// `AnnexClock.after` is the shared delayed action behind the draft debounce, the terminal throttles and the deadlines.
@MainActor struct AnnexClockAfterTests {
    @Test func runsOnceWhenTheDelayHasPassed() async {
        let manual = AnnexManualClock()
        var runs = 0
        let task = manual.clock.after(.milliseconds(500)) { runs += 1 }
        await manual.waitForSleepers()
        manual.advance(by: .milliseconds(499))
        #expect(runs == 0 && manual.sleeperCount == 1)
        manual.advance(by: .milliseconds(1))
        await task.value
        #expect(runs == 1)
    }

    @Test func cancellingTheTaskDropsTheAction() async {
        let manual = AnnexManualClock()
        var runs = 0
        let unstarted = manual.clock.after(.seconds(1)) { runs += 1 }
        unstarted.cancel()
        await unstarted.value

        let waiting = manual.clock.after(.seconds(1)) { runs += 1 }
        await manual.waitForSleepers()
        waiting.cancel()
        await waiting.value

        // Cancelled after the wait ended but before the task resumed: a debounce replaced at the last moment.
        let due = manual.clock.after(.seconds(1)) { runs += 1 }
        await manual.waitForSleepers()
        manual.advance(by: .seconds(1))
        due.cancel()
        await due.value
        #expect(runs == 0 && manual.sleeperCount == 0)
    }
}
