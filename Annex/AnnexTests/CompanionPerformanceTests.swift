import XCTest
import SwiftUI
import ClubhouseTransport
@testable import ClubhouseGo

/// Only the recorder uses these gates; unrelated transport callbacks keep their process-wide gates.
@MainActor struct CompanionPerformanceTestAdmissions {
    private let previousWorkspace = CompanionPerformance.testWorkspaceIngress
    private let previousTransport = CompanionDetailedPerformance.testTransportAdmission
    private let previousEnabled = CompanionPerformance.enabled
    private let workspace = AnnexPerformanceIngress()
    private let transport = AnnexDetailedPerformanceAdmission.TestFixture()
    init() {
        CompanionPerformance.testWorkspaceIngress = workspace
        CompanionDetailedPerformance.testTransportAdmission = transport
    }
    func close() async {
        CompanionPerformanceRunLoop.setActive(false); CompanionPerformanceSampler.stop()
        await CompanionDetailedPerformance.setEnabled(false, remember: false)
        await CompanionPerformance.activate(false)
        workspace.setActive(false); transport.setActive(false)
        CompanionPerformance.testWorkspaceIngress = previousWorkspace
        CompanionDetailedPerformance.testTransportAdmission = previousTransport
        CompanionPerformance.enabled = previousEnabled
    }
}

@MainActor final class CompanionPerformanceTests: XCTestCase {
    private var admissions: CompanionPerformanceTestAdmissions?
    override func setUp() async throws {
        try await super.setUp()
        admissions = CompanionPerformanceTestAdmissions()
    }
    override func tearDown() async throws {
        await admissions?.close()
        admissions = nil
        try await super.tearDown()
    }

    /// Synchronous on purpose: this is a real main-thread block, not an async delay.
    private func blockMainThread() -> Double {
        XCTAssertTrue(Thread.isMainThread)
        let start = DispatchTime.now().uptimeNanoseconds
        Thread.sleep(forTimeInterval: 0.15)
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    func testRunLoopStallAndBackgroundPause() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionTarget(hostID: "fixture", projectID: "fixture", agentID: "fixture")
        await CompanionPerformance.activate(true)
        let prepared = await CompanionPerformance.open(target)
        let counter = try XCTUnwrap(prepared)
        CompanionPerformance.visibleTarget = target
        CompanionPerformance.currentScreen = .chat
        CompanionPerformanceSampler.stop()
        CompanionPerformanceRunLoop.setActive(true)
        defer {
            CompanionPerformanceSampler.stop()
            CompanionPerformanceRunLoop.setActive(false)
            CompanionPerformance.visibleTarget = nil
            store.stop()
        }
        XCTAssertTrue(CompanionPerformanceRunLoop.isActive)
        // Regression: a block in the installation turn precedes any afterWaiting callback.
        let firstBlockedMs = blockMainThread()
        try await Task.sleep(for: .milliseconds(60))
        let first = CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).flatMap(\.stalls)
        let firstRecorded = try XCTUnwrap(first.first { $0.screen == .chat && Double($0.durationMilliseconds) >= firstBlockedMs - 5 })
        XCTAssertLessThan(Double(firstRecorded.durationMilliseconds), firstBlockedMs + 250)
        CompanionPerformanceSampler.stop()
        // A later wake must also capture a main-queue block through the production observer.
        let laterBlockedMs = await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume(returning: self.blockMainThread()) }
        }
        try await Task.sleep(for: .milliseconds(60))
        let later = CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).flatMap(\.stalls)
        let laterRecorded = try XCTUnwrap(later.first { $0.screen == .chat && Double($0.durationMilliseconds) >= laterBlockedMs - 5 })
        XCTAssertLessThan(Double(laterRecorded.durationMilliseconds), laterBlockedMs + 250)
        CompanionPerformanceSampler.stop()
        CompanionPerformanceRunLoop.setActive(false)
        await CompanionPerformance.activate(false)
        XCTAssertFalse(CompanionPerformanceRunLoop.isActive)
        _ = blockMainThread()
        counter.redraw(.chat)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).isEmpty)
        await CompanionPerformance.activate(true)
        let resumed = CompanionPerformance.drain(store: store, lowPower: false, thermal: 0)
        XCTAssertTrue(resumed.isEmpty, "Background work must not reappear after foregrounding")
        print("PERF_STALL_PROBE firstBlockedMs=\(firstBlockedMs) firstRecordedMs=\(firstRecorded.durationMilliseconds) laterBlockedMs=\(laterBlockedMs) laterRecordedMs=\(laterRecorded.durationMilliseconds) backgroundRecords=0 resumedRecords=\(resumed.count)")
        await CompanionPerformance.activate(false)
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
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("logger")
        let control = root.appendingPathComponent("control")
        // Independent, ordinary Foundation control; all control disk writes stay off main.
        let controlProtection = try await Task.detached {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data([1]).write(to: control, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: control.path)
            let raw = try FileManager.default.attributesOfItem(atPath: control.path)[.protectionKey]
            return (raw as? FileProtectionType)?.rawValue ?? (raw as? String)
        }.value
        // These are the exact values consumed by every production write/protect call,
        // including salt, existing files, and atomic rotation/replacement files.
        XCTAssertEqual(AnnexPerformanceFilePolicy.protectionClass, .completeUntilFirstUserAuthentication)
        XCTAssertTrue(AnnexPerformanceFilePolicy.writingOptions.contains(.atomic))
        XCTAssertTrue(AnnexPerformanceFilePolicy.writingOptions.contains(.completeFileProtectionUntilFirstUserAuthentication))
        let log = AnnexPerformanceLog(directory: directory)
        _ = try await log.salt()
        var record = AnnexPerformanceRecord()
        record.stalls = (0..<20).map { _ in .init(milliseconds: 200, screen: .chat) }
        for _ in 0..<400 { try await log.append([record]) }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 5, "Salt and all four segments must have been created/replaced")
        let attributes = try ([directory] + files).map { url -> String? in
            let raw = try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey]
            return (raw as? FileProtectionType)?.rawValue ?? (raw as? String)
        }
        if let controlProtection {
            XCTAssertEqual(controlProtection, FileProtectionType.completeUntilFirstUserAuthentication.rawValue)
            for value in attributes { XCTAssertEqual(value, controlProtection) }
        } else {
            #if targetEnvironment(simulator)
            // Simulator metadata may be absent for files but present for a directory.
            // Any attribute it does report must still agree with the requested class.
            for value in attributes.compactMap({ $0 }) {
                XCTAssertEqual(value, FileProtectionType.completeUntilFirstUserAuthentication.rawValue)
            }
            #else
            XCTFail("A device must report the protection class of the protected control")
            #endif
        }
        print("PERF_PROTECTION_PROBE controlReported=\(controlProtection != nil) loggerAttributesReported=\(attributes.compactMap { $0 }.count) requestedUntilFirstAuth=true requestedAtomic=true saltAndSegments=\(files.count)")
        try await log.clear()
        try await Task.detached { try FileManager.default.removeItem(at: root) }.value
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
