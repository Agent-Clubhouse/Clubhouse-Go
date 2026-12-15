import XCTest
import SwiftUI
import ClubhouseTransport
@testable import ClubhouseGo

@MainActor final class CompanionPerformanceTests: XCTestCase {
    func testRunLoopStallAndBackgroundPause() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionTarget(hostID: "fixture", projectID: "fixture", agentID: "fixture")
        await CompanionPerformance.activate(true)
        let prepared = await CompanionPerformance.open(target)
        let counter = try XCTUnwrap(prepared)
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
        counter.redraw(.chat)
        XCTAssertTrue(CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).isEmpty)
    }

    func testSamplingIsArmedOutsideBodiesAndGoesDormantAfterCapture() async throws {
        CompanionPerformanceRunLoop.setActive(false)
        CompanionPerformanceSampler.stop()
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionTarget(hostID: "sample", projectID: "sample", agentID: "sample")
        await CompanionPerformance.activate(true)
        let prepared = await CompanionPerformance.open(target)
        let counter = try XCTUnwrap(prepared)
        CompanionPerformance.visibleTarget = target
        CompanionPerformanceSampler.prepare(store: store)
        CompanionPerformanceSampler.interval = .milliseconds(20)
        CompanionPerformanceSampler.tolerance = .zero
        defer {
            CompanionPerformanceSampler.stop()
            CompanionPerformanceSampler.interval = .seconds(10)
            CompanionPerformanceSampler.tolerance = .seconds(5)
            CompanionPerformance.visibleTarget = nil
            store.stop()
        }
        _ = CompanionPerformance.drain(store: store, lowPower: false, thermal: 0)
        CompanionPerformanceSampler.armIfNeeded()
        XCTAssertFalse(CompanionPerformanceSampler.hasTimer)
        counter.redraw(.chat)
        XCTAssertFalse(CompanionPerformanceSampler.hasTimer, "A body bump must not allocate or arm a task")
        CompanionPerformanceSampler.armIfNeeded()
        XCTAssertTrue(CompanionPerformanceSampler.hasTimer)
        for _ in 0..<100 {
            if !CompanionPerformanceSampler.hasTimer { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(CompanionPerformanceSampler.hasTimer)
        XCTAssertFalse(counter.hasActivity)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(CompanionPerformanceSampler.hasTimer)
        counter.redraw(.chat)
        XCTAssertFalse(CompanionPerformanceSampler.hasTimer)
        CompanionPerformanceSampler.armIfNeeded()
        XCTAssertTrue(CompanionPerformanceSampler.hasTimer, "First redraw after capture must arm the next interval")
        CompanionPerformance.visibleTarget = nil
        CompanionPerformanceSampler.stop()
        counter.redraw(.chat)
        CompanionPerformanceSampler.armIfNeeded()
        XCTAssertFalse(CompanionPerformanceSampler.hasTimer)
        await CompanionPerformance.activate(false)
    }

    func testSaltSegmentsAndReplacementsHaveExplicitProtection() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let log = AnnexPerformanceLog(directory: directory)
        _ = try await log.salt()
        var record = AnnexPerformanceRecord()
        record.stalls = (0..<20).map { _ in .init(milliseconds: 200, screen: .chat) }
        for _ in 0..<400 { try await log.append([record]) }
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let raw = try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey]
            let protection = (raw as? FileProtectionType)?.rawValue ?? (raw as? String)
            XCTAssertEqual(protection, FileProtectionType.completeUntilFirstUserAuthentication.rawValue)
        }
        try await log.clear()
    }

    func testStreamingMainThreadCPUBudgetOnAndOff() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionTarget(hostID: "fixture", projectID: "fixture", agentID: "fixture")
        await CompanionPerformance.activate(true)
        let prepared = await CompanionPerformance.open(target)
        let counter = try XCTUnwrap(prepared)
        CompanionPerformance.visibleTarget = target
        defer { CompanionPerformanceSampler.stop(); CompanionPerformance.enabled = true; CompanionPerformance.visibleTarget = nil; store.stop() }
        XCTAssertTrue(Thread.isMainThread)
        let iterations = 2_000
        func cpu() -> Double {
            var time = timespec()
            XCTAssertEqual(clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time), 0)
            return Double(time.tv_sec) * 1_000 + Double(time.tv_nsec) / 1_000_000
        }
        func sample(_ enabled: Bool) -> Double {
            CompanionPerformanceSampler.stop()
            CompanionPerformanceSampler.prepare(store: store)
            CompanionPerformance.enabled = enabled
            store.apply(.timeline(target, items: (0..<200).map {
                .message(.init(id: "history-\($0)", role: .assistant, text: "Completed fixture."))
            } + [.message(.init(id: "stream", role: .assistant, text: "", isStreaming: true))], sequence: 1, reset: true))
            let start = cpu()
            for i in 0..<iterations {
                CompanionPerformance.incoming(target: target, kind: .textDelta)
                store.apply(.textDelta(target, messageID: "stream", text: " chunk", sequence: i + 2))
                counter.redraw(.card)
                counter.redraw(.transcript)
                CompanionPerformanceSampler.armIfNeeded()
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
