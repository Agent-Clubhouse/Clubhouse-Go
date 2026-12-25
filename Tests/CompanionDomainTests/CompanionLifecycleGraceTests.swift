import Foundation
import AnnexTestSupport
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// The background grace window: a short app switch keeps every connection, a long one closes them inside iOS's time.
@MainActor @Suite(.timeLimit(.minutes(1))) struct CompanionLifecycleGraceTests {
    /// Holds a suspension, resume or wake open until released.
    @MainActor private final class Gate {
        nonisolated deinit {}
        var isHeld = false
        private var waiter: CheckedContinuation<Void, Never>?
        func pass() async { if isHeld { await withCheckedContinuation { waiter = $0 } } }
        func release() { isHeld = false; waiter?.resume(); waiter = nil }
    }
    @MainActor private final class Fixture {
        nonisolated deinit {}
        static let grace = Duration.seconds(25)
        let log = BackgroundEventLog()
        let tasks: FakeBackgroundTasks
        let clock = AnnexManualClock()
        let suspending = Gate(), resuming = Gate(), waking = Gate()
        let lifecycle: CompanionLifecycle
        init(grace: Duration = Fixture.grace) {
            tasks = FakeBackgroundTasks(log: log)
            lifecycle = CompanionLifecycle(backgroundTasks: tasks, graceDuration: grace, clock: clock.clock) { [log, suspending, resuming] active in
                log.append(active ? "resume" : "suspend")
                await (active ? resuming : suspending).pass()
                log.append(active ? "resumed" : "suspended")
            } onGraceStart: { [log] in
                log.append("grace")
            } onWakeFromGrace: { [log, waking] in
                log.append("wake")
                await waking.pass()
                log.append(Task.isCancelled ? "wake cancelled" : "woke")
            }
        }
        var entries: [String] { log.entries }
        func expireGrace() async {
            await clock.waitForSleeper(due: Self.grace)
            clock.advance(by: Self.grace)
        }
    }

    @Test func aReturnInsideTheWindowOnlyWakes() async {
        let f = Fixture()
        f.lifecycle.update(.inactive)
        #expect(f.entries.isEmpty)
        f.lifecycle.update(.background)
        #expect(f.entries == ["begin:1", "grace"], "Both happen before update returns to the system")
        await f.clock.waitForSleeper(due: Fixture.grace)
        f.clock.advance(by: .seconds(24))
        f.lifecycle.update(.inactive)
        f.lifecycle.update(.active)
        #expect(f.entries == ["begin:1", "grace", "end:1"], "The background task ends at once")
        await f.lifecycle.settle()
        #expect(f.entries == ["begin:1", "grace", "end:1", "wake", "woke"])
        f.clock.advance(by: .seconds(100))
        await f.lifecycle.settle()
        #expect(f.entries.count == 5 && f.clock.sleeperCount == 0, "The ended window never suspends")
    }

    @Test func theWindowEndsInASuspensionInsideTheSameBackgroundTask() async {
        let f = Fixture()
        f.lifecycle.update(.background)
        await f.expireGrace()
        await f.lifecycle.settle()
        #expect(f.entries == ["begin:1", "grace", "suspend", "suspended", "end:1"])
        f.lifecycle.update(.active)
        await f.lifecycle.settle()
        #expect(f.entries.suffix(2) == ["resume", "resumed"], "A full resume, not a wake")
        #expect(f.tasks.endedExactlyOnce && f.tasks.held.isEmpty)
    }

    @Test func systemExpirySuspendsEarlyAndEndsTheTaskBeforeReturning() async {
        let f = Fixture()
        f.lifecycle.update(.background)
        await f.clock.waitForSleeper(due: Fixture.grace)
        f.tasks.expire(1)
        #expect(f.tasks.ended == [1])
        // The app returns before the suspension's task first runs: it still finishes, then a full resume.
        f.lifecycle.update(.active)
        await f.lifecycle.settle()
        #expect(f.entries == ["begin:1", "grace", "end:1", "suspend", "suspended", "resume", "resumed"])
        #expect(f.clock.sleeperCount == 0 && f.tasks.endedExactlyOnce)
    }

    @Test func aReturnDuringTheSuspensionWaitsForItThenResumesFully() async throws {
        let f = Fixture(); f.suspending.isHeld = true
        f.lifecycle.update(.background)
        await f.expireGrace()
        try await waitUntil { f.entries.last == "suspend" }
        f.lifecycle.update(.active)
        // Leaving again while nothing is connected takes the suspend path directly; there is nothing to keep.
        f.lifecycle.update(.background)
        #expect(f.entries == ["begin:1", "grace", "suspend", "begin:2"])
        f.lifecycle.update(.active)
        f.suspending.release()
        await f.lifecycle.settle()
        #expect(f.entries == ["begin:1", "grace", "suspend", "begin:2", "suspended", "end:1", "suspend", "suspended", "end:2", "resume", "resumed"])
        #expect(f.tasks.endedExactlyOnce && f.tasks.held.isEmpty)
    }

    @Test func leavingDuringAResumeFinishesItOnTheNextReturn() async throws {
        let f = Fixture()
        f.lifecycle.update(.background); await f.expireGrace(); await f.lifecycle.settle()
        f.resuming.isHeld = true
        f.lifecycle.update(.active)
        try await waitUntil { f.entries.last == "resume" }
        f.lifecycle.update(.background)
        #expect(f.entries.suffix(2) == ["begin:2", "grace"], "What already connected is kept")
        f.lifecycle.update(.active)
        f.resuming.release()
        await f.lifecycle.settle()
        #expect(f.entries.filter { $0 == "resume" }.count == 2, "The cut-short resume runs again in full")
        #expect(!f.entries.contains("wake"))
        // Complete now, so the next short switch is only a wake.
        f.lifecycle.update(.background); f.lifecycle.update(.active)
        await f.lifecycle.settle()
        #expect(f.entries.suffix(2) == ["wake", "woke"])
        #expect(f.tasks.endedExactlyOnce && f.tasks.held.isEmpty)
    }

    @Test func rapidSwitchesNeverOverlapWakesOrLeakATask() async throws {
        let f = Fixture(); f.waking.isHeld = true
        f.lifecycle.update(.background); f.lifecycle.update(.active)
        try await waitUntil { f.entries.last == "wake" }
        f.lifecycle.update(.background); f.lifecycle.update(.active)
        try await Task.sleep(for: .milliseconds(20))
        #expect(f.entries.filter { $0 == "wake" }.count == 1, "The second wake waits for the first")
        f.waking.release()
        await f.lifecycle.settle()
        #expect(f.entries.suffix(3) == ["wake cancelled", "wake", "woke"])
        #expect(!f.entries.contains("suspend"))
        #expect(f.tasks.begun == [1, 2] && f.tasks.endedExactlyOnce && f.tasks.held.isEmpty && f.clock.sleeperCount == 0)
    }

    @Test func aRefusedBackgroundTaskSuspendsAtOnce() async {
        let f = Fixture(); f.tasks.refuses = true
        f.lifecycle.update(.background)
        await f.lifecycle.settle()
        #expect(f.entries == ["suspend", "suspended"])
    }

    @Test func withoutAWindowEveryBackgroundSuspendsAsBefore() async {
        let f = Fixture(grace: .zero)
        f.lifecycle.update(.background); f.lifecycle.update(.active)
        await f.lifecycle.settle()
        #expect(f.entries == ["begin:1", "suspend", "suspended", "end:1", "resume", "resumed"])
    }

    /// Teardown and tests wait for the requested phase, which includes the rest of the window.
    @Test func settleWaitsOutTheWindow() async {
        let f = Fixture()
        f.lifecycle.update(.background)
        let settled = Task { await f.lifecycle.settle(); return f.entries }
        await f.expireGrace()
        #expect(await settled.value.contains("end:1"))
    }
}
