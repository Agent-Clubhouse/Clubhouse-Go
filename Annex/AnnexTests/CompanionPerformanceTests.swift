import XCTest
import SwiftUI
import ClubhouseTransport
@testable import ClubhouseGo

@MainActor final class CompanionPerformanceTests: XCTestCase {
    func testRunLoopStallAndBackgroundPause() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionTarget(hostID: "fixture", projectID: "fixture", agentID: "fixture")
        await CompanionPerformance.activate(true)
        CompanionPerformance.visibleTarget = target
        CompanionPerformance.currentScreen = .chat
        CompanionPerformanceRunLoop.setActive(true)
        defer {
            CompanionPerformanceRunLoop.setActive(false)
            CompanionPerformance.visibleTarget = nil
            store.stop()
        }
        XCTAssertTrue(CompanionPerformanceRunLoop.isActive)
        // Deliberately block once in a main queue turn to exercise the production observer.
        DispatchQueue.main.async { Thread.sleep(forTimeInterval: 0.15) }
        try await Task.sleep(for: .milliseconds(350))
        let records = CompanionPerformance.drain(store: store, lowPower: false, thermal: 0)
        XCTAssertTrue(records.flatMap(\.stalls).contains { $0.durationMilliseconds >= 100 && $0.screen == .chat })
        CompanionPerformanceRunLoop.setActive(false)
        await CompanionPerformance.activate(false)
        XCTAssertFalse(CompanionPerformanceRunLoop.isActive)
        CompanionPerformance.redraw(.chat, target: target)
        XCTAssertTrue(CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).isEmpty)
    }

    func testStreamingMainThreadCPUBudgetOnAndOff() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionTarget(hostID: "fixture", projectID: "fixture", agentID: "fixture")
        await CompanionPerformance.activate(true)
        CompanionPerformance.visibleTarget = target
        defer { CompanionPerformance.enabled = true; CompanionPerformance.visibleTarget = nil; store.stop() }
        XCTAssertTrue(Thread.isMainThread)
        let iterations = 2_000
        func cpu() -> Double {
            var time = timespec()
            XCTAssertEqual(clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time), 0)
            return Double(time.tv_sec) * 1_000 + Double(time.tv_nsec) / 1_000_000
        }
        func sample(_ enabled: Bool) -> Double {
            CompanionPerformance.enabled = enabled
            store.apply(.timeline(target, items: (0..<200).map {
                .message(.init(id: "history-\($0)", role: .assistant, text: "Completed fixture."))
            } + [.message(.init(id: "stream", role: .assistant, text: "", isStreaming: true))], sequence: 1, reset: true))
            let start = cpu()
            for i in 0..<iterations {
                CompanionPerformance.incoming(target: target, kind: .textDelta)
                store.apply(.textDelta(target, messageID: "stream", text: " chunk", sequence: i + 2))
                CompanionPerformance.redraw(.card, target: target)
                CompanionPerformance.redraw(.transcript, target: target)
                if i % 600 == 599 { _ = CompanionPerformance.drain(store: store, lowPower: false, thermal: 0) }
            }
            return cpu() - start
        }
        var off: [Double] = [], on: [Double] = []
        for _ in 0..<5 { off.append(sample(false)); on.append(sample(true)) }
        let baseline = off.sorted()[2], logging = on.sorted()[2]
        let addedPerSecond = max(0, logging - baseline) / Double(iterations) * 60
        print("PERF_STREAM_CPU iterations=\(iterations) offMs=\(baseline) onMs=\(logging) addedMainMsPerSecondAt60Events=\(addedPerSecond)")
        XCTAssertLessThan(addedPerSecond, 10, "Logging must use less than 1% of one main thread at 60 events/second")
        await CompanionPerformance.activate(false)
    }
}
