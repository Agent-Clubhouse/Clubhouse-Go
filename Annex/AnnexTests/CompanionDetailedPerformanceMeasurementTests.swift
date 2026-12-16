import XCTest
import SwiftUI
import ClubhouseTransport
@testable import ClubhouseGo

/// Normal hosted coverage verifies identical mounted work, persisted records and privacy.
/// Quiet-Mac opt-in methods retain callback sufficiency and CPU/frame comparisons.
@MainActor final class CompanionDetailedPerformanceMeasurementTests: XCTestCase {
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

    private enum Mode: String { case off, base, detailed }
    private struct Workload: Equatable, Sendable {
        let updates: Int
        let typingActions: Int
        let scrollActions: Int
        let draftCharacters: Int
        let streamCharacters: Int
    }
    private var displayCallbacks = 0
    private var measuring = false
    private var previousFrame: UInt64?
    private var frameGaps: [Double] = []
    private var typingStart: UInt64?
    private var scrollStart: UInt64?
    private var typingLatency: [Double] = []
    private var scrollLatency: [Double] = []
    private var keyboardStart: UInt64?
    private var keyboardFirstCallback: Double?
    @objc private func frame(_ link: CADisplayLink) {
        guard measuring else { return }
        displayCallbacks += 1
        let now = DispatchTime.now().uptimeNanoseconds
        if let previousFrame { frameGaps.append(Double(now - previousFrame) / 1_000_000) }
        previousFrame = now
        if let start = keyboardStart { keyboardFirstCallback = Double(now - start) / 1_000_000; keyboardStart = nil }
        if let start = typingStart { typingLatency.append(Double(now - start) / 1_000_000); typingStart = nil }
        if let start = scrollStart { scrollLatency.append(Double(now - start) / 1_000_000); scrollStart = nil }
    }
    private func cpu() -> Double {
        var value = timespec()
        XCTAssertEqual(clock_gettime(CLOCK_THREAD_CPUTIME_ID, &value), 0)
        return Double(value.tv_sec) * 1_000 + Double(value.tv_nsec) / 1_000_000
    }
    private func percentile(_ values: [Double], _ fraction: Double) -> Double {
        let sorted = values.sorted()
        return sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * fraction))]
    }
    private func nativeInput(in view: UIView) -> UITextView? {
        (view as? UITextView) ?? view.subviews.lazy.compactMap { self.nativeInput(in: $0) }.first
    }
    private func transcriptScroll(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView, !(scroll is UITextView), scroll.contentSize.height > scroll.bounds.height + 50 { return scroll }
        return view.subviews.lazy.compactMap { self.transcriptScroll(in: $0) }.first
    }
    private func event(sequence: Int64) -> AnnexJSON {
        .object(["v": .integer(2), "sessionId": .string("measurement-session"), "seq": .integer(sequence),
            "type": .string("agent_message_chunk"), "data": .object(["messageId": .string("stream"), "text": .string(" measured chunk")])])
    }
    @discardableResult private func sample(_ mode: Mode, repetition: Int, keyboardOnly: Bool = false, quietMeasurements: Bool = false) async throws -> Workload? {
        var workload: Workload?
        CompanionPerformanceRunLoop.setActive(false); CompanionPerformanceSampler.stop()
        await CompanionDetailedPerformance.setEnabled(false, remember: false)
        let store = CompanionStore(service: CompanionPreviewService(showsDispatcher: true))
        await CompanionDetailedPerformance.activate(false, store: store)
        let target = CompanionPreviewService.dispatcherTarget
        var hosts = CompanionPreviewService.hosts(now: .now, dispatcher: true)
        let hostIndex = try XCTUnwrap(hosts.firstIndex { $0.id == target.hostID })
        let template = try XCTUnwrap(hosts[hostIndex].projects.first?.agents.first)
        for index in 0..<80 {
            var agent = template
            agent.id = CompanionTarget(hostID: target.hostID, projectID: template.id.projectID, agentID: "measurement-bystander-\(index)")
            hosts[hostIndex].projects[0].agents.append(agent)
        }
        store.apply(.hosts(hosts))
        await store.load(target)
        store.setDraft("", for: target)
        let agent = try XCTUnwrap(store.agent(for: target))
        var projector = CompanionChatProjector(); projector.sessionID = "measurement-session"
        for index in 0..<200 {
            projector.upsert(.message(.init(id: "settled-\(index)", role: .assistant,
                text: "Completed **formatted** fixture with a short `code` span.\n\nSecond paragraph.")))
        }
        projector.upsert(.message(.init(id: "stream", role: .assistant, text: "Streaming", isStreaming: true)))
        store.apply(.timeline(target, items: projector.items, sequence: 1, reset: true, sessionID: projector.sessionID))
        CompanionPerformance.enabled = mode != .off
        await CompanionPerformance.activate(true)
        CompanionPerformance.visibleTarget = target; CompanionPerformance.currentScreen = .chat
        CompanionPerformanceSampler.prepare(store: store)
        await CompanionDetailedPerformance.activate(true, store: store)
        if mode == .detailed { await CompanionDetailedPerformance.setEnabled(true, remember: false) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active).companionPerformanceKeyboard())
        window.makeKeyAndVisible()
        let link = CADisplayLink(target: self, selector: #selector(frame(_:)))
        link.add(to: .main, forMode: .common)
        do {
            try await Task.sleep(for: .milliseconds(350))
            let input = try XCTUnwrap(nativeInput(in: window))
            if input.isFirstResponder { input.resignFirstResponder(); try await Task.sleep(for: .milliseconds(350)) }
            CompanionPerformanceRunLoop.setActive(mode != .off)
            frameGaps = []; typingLatency = []; scrollLatency = []
            previousFrame = DispatchTime.now().uptimeNanoseconds; keyboardStart = previousFrame; keyboardFirstCallback = nil
            let keyboardCPU = quietMeasurements ? cpu() : 0, keyboardWall = DispatchTime.now().uptimeNanoseconds
            measuring = true
            XCTAssertTrue(input.becomeFirstResponder())
            try await Task.sleep(for: .milliseconds(350))
            measuring = false
            let keyboardElapsed = Double(DispatchTime.now().uptimeNanoseconds - keyboardWall) / 1_000_000_000
            XCTAssertFalse(frameGaps.isEmpty)
            let firstKeyboardCallback = try XCTUnwrap(keyboardFirstCallback)
            if quietMeasurements { print("DIAGNOSTICS_KEYBOARD mode=\(mode.rawValue) repetition=\(repetition) seconds=\(keyboardElapsed) mainMs=\(cpu() - keyboardCPU) firstCallbackMs=\(firstKeyboardCallback) callbacks=\(frameGaps.count) p95GapMs=\(percentile(frameGaps, 0.95)) maxGapMs=\(frameGaps.max() ?? 0) gapsOver50=\(frameGaps.filter { $0 > 50 }.count)") }
            if !keyboardOnly {
                let scroll = try XCTUnwrap(transcriptScroll(in: window))
                displayCallbacks = 0
                frameGaps = []; typingLatency = []; scrollLatency = []; previousFrame = nil
                typingStart = nil; scrollStart = nil; measuring = true
                let start = DispatchTime.now().uptimeNanoseconds, mainStart = quietMeasurements ? cpu() : 0
                let processStart = quietMeasurements ? CompanionDetailedPerformance.processUsage() : nil
                let updates = 240
                var appliedUpdates = 0, typingActions = 0, scrollActions = 0
                // Absolute pacing avoids silently lowering the input rate when a
                // mode takes longer. Lagged iterations catch up and remain observable.
                for index in 0..<updates {
                    let due = start + UInt64(index) * 1_000_000_000 / 60
                    let now = DispatchTime.now().uptimeNanoseconds
                    if due > now { try await Task.sleep(for: .nanoseconds(Int64(due - now))) }
                    let wire = try JSONEncoder().encode(AnnexEnvelope(type: "chat:event", payload: .object([
                        "agentId": .string(target.agentID), "event": event(sequence: Int64(index + 2))])))
                    let received = DispatchTime.now().uptimeNanoseconds
                    var envelope = try JSONDecoder().decode(AnnexEnvelope.self, from: wire)
                    envelope.performanceReceipt = CompanionDetailedPerformance.testTransportAdmission?.receipt(bytes: wire.count, receivedNanoseconds: received)
                    // Match LiveService's eligible-message target resolution. The
                    // autoclosure must not allocate/scan this 80-agent catalog off.
                    let update = CompanionDetailedPerformance.beginUpdate(envelope,
                        target: store.hosts.first { $0.id == target.hostID }?.allAgents.first { $0.id.agentID == target.agentID }?.id)
                    let projection = CompanionDetailedPerformance.begin(), baseProjection = CompanionPerformance.begin()
                    let incoming = try XCTUnwrap(envelope.payload?["event"])
                    projector.apply(incoming)
                    CompanionDetailedPerformance.measuredProjection(since: projection, target: target, receipt: envelope.performanceReceipt?.ordinal)
                    CompanionPerformance.end(.wireProjection, target: target, since: baseProjection)
                    CompanionDetailedPerformance.expectApplication(envelope.performanceReceipt?.ordinal)
                    let applied = projector.liveUpdate(for: incoming, target: target, previousSessionID: projector.sessionID).recordingPerformance(envelope.performanceReceipt)
                    CompanionDetailedPerformance.endUpdate(update)
                    CompanionPerformance.incoming(target: target, kind: .textDelta)
                    store.apply(applied); appliedUpdates += 1
                    if index.isMultiple(of: 6) { typingStart = DispatchTime.now().uptimeNanoseconds; input.insertText("x"); typingActions += 1 }
                    if index.isMultiple(of: 10) {
                        scrollStart = DispatchTime.now().uptimeNanoseconds
                        let maximum = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                        let offset = index.isMultiple(of: 20) ? max(-scroll.adjustedContentInset.top, maximum - 90) : maximum
                        scroll.setContentOffset(CGPoint(x: 0, y: offset), animated: false); scrollActions += 1
                    }
                }
                try await Task.sleep(for: .milliseconds(100))
                let mainMs = quietMeasurements ? cpu() - mainStart : 0, elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
                let processEnd = quietMeasurements ? CompanionDetailedPerformance.processUsage() : nil
                measuring = false
                XCTAssertGreaterThan(displayCallbacks, 0, "The mounted workload must receive display callbacks")
                XCTAssertFalse(typingLatency.isEmpty)
                XCTAssertFalse(scrollLatency.isEmpty)
                XCTAssertEqual(appliedUpdates, 240)
                XCTAssertEqual(typingActions, 40)
                XCTAssertEqual(scrollActions, 24)
                XCTAssertEqual(input.text.count, 40)
                let stream = try XCTUnwrap(store.conversation(for: target).items.compactMap { item -> String? in
                    if case .message(let message) = item, message.id == "stream" { return message.text }; return nil
                }.first)
                XCTAssertEqual(stream, "Streaming" + String(repeating: " measured chunk", count: updates))
                workload = Workload(updates: appliedUpdates, typingActions: typingActions, scrollActions: scrollActions,
                                    draftCharacters: input.text.count, streamCharacters: stream.count)
                if quietMeasurements {
                    XCTAssertGreaterThan(frameGaps.count, 120, "Measure actual display callbacks during the mounted workload")
                    XCTAssertGreaterThan(typingLatency.count, 20)
                    XCTAssertGreaterThan(scrollLatency.count, 10)
                }
                if quietMeasurements, let processStart, let processEnd {
                    let processUs = (processEnd.user + processEnd.system) - min(processEnd.user + processEnd.system, processStart.user + processStart.system)
                    print("DIAGNOSTICS_PAIRED mode=\(mode.rawValue) repetition=\(repetition) updates=\(updates) seconds=\(elapsed) mainMs=\(mainMs) mainMsPerSecond=\(mainMs / elapsed) processMsPerSecond=\(Double(processUs) / 1_000 / elapsed) callbacks=\(frameGaps.count) p95GapMs=\(percentile(frameGaps, 0.95)) maxGapMs=\(frameGaps.max() ?? 0) gapsOver50=\(frameGaps.filter { $0 > 50 }.count) typingP95Ms=\(percentile(typingLatency, 0.95)) scrollP95Ms=\(percentile(scrollLatency, 0.95))")
                }
            }
        } catch {
            measuring = false; link.invalidate(); window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
            await finish(store); throw error
        }
        link.invalidate(); window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
        await finish(store)
        return workload
    }
    private func verifyStoredRecordsAndPrivacy() async throws {
        let snapshot = try await CompanionPerformance.baseLog.localSnapshot()
        let log = CompanionPerformance.detailedLog
        let artifact = try await log.export(base: snapshot, fence: AnnexDiagnosticsCaptureFence.capture())
        do {
            let counts = try await Task.detached {
                let handle = try FileHandle(forReadingFrom: artifact.file)
                defer { try? handle.close() }
                let limit = try handle.seekToEnd()
                var offset: UInt64 = 0, records: UInt64 = 0, updates = 0, privateBytes = false
                let forbidden = ["preview-studio", "durable_dispatcher", "measurement-session", "measurement-bystander-",
                                 "settled-", "Completed **formatted** fixture", " measured chunk"]
                while let header = try AnnexDiagnosticsChunkCodec.header(handle: handle, offset: offset, limit: limit, kind: .exported) {
                    let plain = try AnnexDiagnosticsChunkCodec.decode(header, handle: handle)
                    for value in forbidden where plain.range(of: Data(value.utf8)) != nil { privateBytes = true }
                    try AnnexDiagnosticsRecordCodec.lines(plain) { line in
                        if case .record(let record) = try JSONDecoder().decode(AnnexDiagnosticsExportLine.self, from: line) {
                            records += 1
                            if record.source == .detailed, case .update = record.payload { updates += 1 }
                        }
                    }
                    offset = header.endOffset
                }
                guard offset == limit else { throw AnnexDiagnosticsFailure.corrupt }
                return (records, updates, privateBytes)
            }.value
            XCTAssertGreaterThan(counts.0, 0, "The paired correctness workload must persist records")
            XCTAssertEqual(counts.0, artifact.records)
            XCTAssertGreaterThan(counts.1, 0, "Persist actual incoming update records, not only lifecycle metadata")
            XCTAssertFalse(counts.2, "Decoded export must omit fixture content and raw identifiers")
            try await log.release(artifact.lease)
        } catch {
            try? await log.release(artifact.lease)
            throw error
        }
    }
    private func finish(_ store: CompanionStore) async {
        CompanionPerformanceRunLoop.setActive(false); CompanionPerformanceSampler.stop()
        await CompanionDetailedPerformance.setEnabled(false, remember: false)
        await CompanionDetailedPerformance.activate(false, store: store)
        CompanionPerformance.visibleTarget = nil
        await CompanionPerformance.activate(false)
        CompanionPerformance.enabled = true
        store.stop()
    }
    func testPairedKeyboardOnlyMeasurements() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CLUBHOUSE_DEEP_PERFORMANCE_MEASUREMENTS"] == "1", "Opt-in quiet-Mac measurements; use the diagnostics measurement runner")
        AnnexTelemetry.shared.setEnabled(false)
        try await CompanionPerformance.clearAll()
        // Keep cold UIKit and first recorder preparation separate from the
        // four warm pairs. These control rows remain in the reported evidence.
        for mode in [Mode.off, .base, .detailed] {
            try await sample(mode, repetition: -1, keyboardOnly: true, quietMeasurements: true)
        }
        for repetition in 0..<4 {
            let order: [Mode] = repetition.isMultiple(of: 2) ? [.base, .detailed] : [.detailed, .base]
            for mode in order { try await sample(mode, repetition: repetition, keyboardOnly: true, quietMeasurements: true) }
        }
        try await CompanionPerformance.clearAll()
    }
    func testPairedMountedStreamingTypingAndScrollMeasurements() async throws {
        AnnexTelemetry.shared.setEnabled(false)
        try await CompanionPerformance.clearAll()
        do {
            let off = try await sample(.base, repetition: 0)
            let on = try await sample(.detailed, repetition: 0)
            XCTAssertEqual(try XCTUnwrap(off), try XCTUnwrap(on), "Both modes must apply the identical update/typing/scroll workload")
            try await verifyStoredRecordsAndPrivacy()
            try await CompanionPerformance.clearAll()
        } catch {
            try? await CompanionPerformance.clearAll()
            throw error
        }
    }
    func testQuietMacPairedMountedMeasurements() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CLUBHOUSE_DEEP_PERFORMANCE_MEASUREMENTS"] == "1", "Opt-in quiet-Mac measurements; use the diagnostics measurement runner")
        AnnexTelemetry.shared.setEnabled(false)
        try await CompanionPerformance.clearAll()
        // Reverse each pair to expose thermal/order drift rather than treating
        // one unusually smooth run as the default-on gate. Base mode keeps the
        // independently shipped logger on: these are detailed-off/on pairs.
        // Two fully-off controls separately show the complete logging cost.
        for repetition in 0..<4 {
            let order: [Mode] = repetition.isMultiple(of: 2) ? [.base, .detailed] : [.detailed, .base]
            for mode in order { try await sample(mode, repetition: repetition, quietMeasurements: true) }
        }
        try await sample(.off, repetition: 0, quietMeasurements: true)
        try await sample(.off, repetition: 1, quietMeasurements: true)
        try await CompanionPerformance.clearAll()
    }
}
