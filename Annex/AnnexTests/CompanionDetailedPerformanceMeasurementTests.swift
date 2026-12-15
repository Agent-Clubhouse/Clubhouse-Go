import XCTest
import SwiftUI
import ClubhouseTransport
@testable import ClubhouseGo

/// Paired observations of the real mounted chat. This reports the default-on
/// gate's evidence; it never weakens correctness tests to force a cost verdict.
@MainActor final class CompanionDetailedPerformanceMeasurementTests: XCTestCase {
    private enum Mode: String { case off, base, detailed, noFrames, noPump, noStallCPU, noKeyboard }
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
    private func sample(_ mode: Mode, repetition: Int, keyboardOnly: Bool = false) async throws {
        CompanionPerformanceRunLoop.setActive(false); CompanionPerformanceSampler.stop()
        await CompanionDetailedPerformance.setEnabled(false, remember: false)
        CompanionDetailedPerformance.testingSuppressedRecorders = switch mode {
        case .noFrames: [.frames]
        case .noPump: [.pump]
        case .noStallCPU: [.stallCPU]
        case .noKeyboard: [.keyboard]
        default: []
        }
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
        if mode != .off && mode != .base { await CompanionDetailedPerformance.setEnabled(true, remember: false) }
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
            let keyboardCPU = cpu(), keyboardWall = DispatchTime.now().uptimeNanoseconds
            measuring = true
            XCTAssertTrue(input.becomeFirstResponder())
            try await Task.sleep(for: .milliseconds(350))
            measuring = false
            let keyboardElapsed = Double(DispatchTime.now().uptimeNanoseconds - keyboardWall) / 1_000_000_000
            XCTAssertFalse(frameGaps.isEmpty)
            let firstKeyboardCallback = try XCTUnwrap(keyboardFirstCallback)
            print("DIAGNOSTICS_KEYBOARD mode=\(mode.rawValue) repetition=\(repetition) seconds=\(keyboardElapsed) mainMs=\(cpu() - keyboardCPU) firstCallbackMs=\(firstKeyboardCallback) callbacks=\(frameGaps.count) p95GapMs=\(percentile(frameGaps, 0.95)) maxGapMs=\(frameGaps.max() ?? 0) gapsOver50=\(frameGaps.filter { $0 > 50 }.count)")
            if mode == .noFrames { XCTAssertFalse(CompanionDetailedPerformance.frameObservationRequested) }
            if mode == .noPump { XCTAssertFalse(CompanionDetailedPerformance.testingScheduledCapture) }
            if mode == .noStallCPU { XCTAssertFalse(CompanionDetailedPerformance.stallCPUTrackingEnabled) }
            if mode == .noKeyboard {
                XCTAssertFalse(CompanionDetailedPerformance.testingRecords.contains { value in
                    if case .presentation = value.payload { return true }; return false
                })
            }
            if !keyboardOnly {
                let scroll = try XCTUnwrap(transcriptScroll(in: window))
                frameGaps = []; typingLatency = []; scrollLatency = []; previousFrame = nil
                typingStart = nil; scrollStart = nil; measuring = true
                let start = DispatchTime.now().uptimeNanoseconds, mainStart = cpu()
                let processStart = CompanionDetailedPerformance.processUsage()
                let updates = 240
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
                    envelope.performanceReceipt = AnnexDetailedPerformanceAdmission.receipt(bytes: wire.count, receivedNanoseconds: received)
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
                    store.apply(applied)
                    if index.isMultiple(of: 6) { typingStart = DispatchTime.now().uptimeNanoseconds; input.insertText("x") }
                    if index.isMultiple(of: 10) {
                        scrollStart = DispatchTime.now().uptimeNanoseconds
                        let maximum = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                        let offset = index.isMultiple(of: 20) ? max(-scroll.adjustedContentInset.top, maximum - 90) : maximum
                        scroll.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
                    }
                }
                try await Task.sleep(for: .milliseconds(100))
                let mainMs = cpu() - mainStart, elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
                let processEnd = CompanionDetailedPerformance.processUsage()
                measuring = false
                XCTAssertGreaterThan(frameGaps.count, 120, "Measure actual display callbacks during the mounted workload")
                XCTAssertGreaterThan(typingLatency.count, 20)
                XCTAssertGreaterThan(scrollLatency.count, 10)
                XCTAssertEqual(input.text.count, 40)
                let processUs = (processEnd.user + processEnd.system) - min(processEnd.user + processEnd.system, processStart.user + processStart.system)
                print("DIAGNOSTICS_PAIRED mode=\(mode.rawValue) repetition=\(repetition) updates=\(updates) seconds=\(elapsed) mainMs=\(mainMs) mainMsPerSecond=\(mainMs / elapsed) processMsPerSecond=\(Double(processUs) / 1_000 / elapsed) callbacks=\(frameGaps.count) p95GapMs=\(percentile(frameGaps, 0.95)) maxGapMs=\(frameGaps.max() ?? 0) gapsOver50=\(frameGaps.filter { $0 > 50 }.count) typingP95Ms=\(percentile(typingLatency, 0.95)) scrollP95Ms=\(percentile(scrollLatency, 0.95))")
            }
        } catch {
            measuring = false; link.invalidate(); window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
            await finish(store); throw error
        }
        link.invalidate(); window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
        await finish(store)
    }
    private func finish(_ store: CompanionStore) async {
        CompanionPerformanceRunLoop.setActive(false); CompanionPerformanceSampler.stop()
        await CompanionDetailedPerformance.setEnabled(false, remember: false)
        await CompanionDetailedPerformance.activate(false, store: store)
        CompanionPerformance.visibleTarget = nil
        await CompanionPerformance.activate(false)
        CompanionPerformance.enabled = true
        store.stop()
        CompanionDetailedPerformance.testingSuppressedRecorders = []
    }
    /// Experimental branch only: preserve the cold control as a separate row,
    /// then compare four warm reversed-order rounds without changing the PR.
    func testKeyboardRecorderAblation() async throws {
        AnnexTelemetry.shared.setEnabled(false)
        try await CompanionPerformance.clearAll()
        try await sample(.off, repetition: -1, keyboardOnly: true)
        let modes: [Mode] = [.base, .detailed, .noFrames, .noPump, .noStallCPU, .noKeyboard]
        for repetition in 0..<4 {
            let order = repetition.isMultiple(of: 2) ? modes : Array(modes.reversed())
            for mode in order { try await sample(mode, repetition: repetition, keyboardOnly: true) }
        }
        try await CompanionPerformance.clearAll()
    }
    func testPairedKeyboardOnlyMeasurements() async throws {
        AnnexTelemetry.shared.setEnabled(false)
        try await CompanionPerformance.clearAll()
        for repetition in 0..<4 {
            let order: [Mode] = repetition.isMultiple(of: 2) ? [.base, .detailed] : [.detailed, .base]
            for mode in order { try await sample(mode, repetition: repetition, keyboardOnly: true) }
        }
        try await CompanionPerformance.clearAll()
    }
    func testPairedMountedStreamingTypingAndScrollMeasurements() async throws {
        AnnexTelemetry.shared.setEnabled(false)
        try await CompanionPerformance.clearAll()
        // Reverse each pair to expose thermal/order drift rather than treating
        // one unusually smooth run as the default-on gate. Base mode keeps the
        // independently shipped logger on: these are detailed-off/on pairs.
        // Two fully-off controls separately show the complete logging cost.
        for repetition in 0..<4 {
            let order: [Mode] = repetition.isMultiple(of: 2) ? [.base, .detailed] : [.detailed, .base]
            for mode in order { try await sample(mode, repetition: repetition) }
        }
        try await sample(.off, repetition: 0)
        try await sample(.off, repetition: 1)
        try await CompanionPerformance.clearAll()
    }
}
