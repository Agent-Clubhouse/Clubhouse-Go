import XCTest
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

@MainActor final class CompanionDetailedPerformanceTests: XCTestCase {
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

    private func blockMainThread() -> UInt64 {
        let start = DispatchTime.now().uptimeNanoseconds
        Thread.sleep(forTimeInterval: 0.15)
        return DispatchTime.now().uptimeNanoseconds - start
    }
    private func withCapture(_ body: @MainActor (CompanionStore, CompanionTarget, AnnexPerformanceCounter) async throws -> Void) async throws {
        CompanionPerformanceRunLoop.setActive(false); CompanionPerformanceSampler.stop()
        await CompanionDetailedPerformance.setEnabled(false, remember: false)
        let store = CompanionStore(service: CompanionPreviewService())
        await CompanionDetailedPerformance.activate(false, store: store)
        try await CompanionPerformance.clearAll()
        let target = CompanionPreviewService.target
        CompanionPerformance.enabled = true
        await CompanionPerformance.activate(true)
        let prepared = await CompanionPerformance.open(target)
        let counter = try XCTUnwrap(prepared)
        CompanionPerformance.visibleTarget = target; CompanionPerformance.currentScreen = .chat
        await CompanionDetailedPerformance.activate(true, store: store)
        await CompanionDetailedPerformance.setEnabled(true, remember: false)
        XCTAssertTrue(CompanionDetailedPerformance.ready)
        do { try await body(store, target, counter) }
        catch { await cleanup(store); throw error }
        await cleanup(store)
    }
    private func cleanup(_ store: CompanionStore) async {
        CompanionPerformanceRunLoop.setActive(false); CompanionPerformanceSampler.stop()
        await CompanionDetailedPerformance.setEnabled(false, remember: false)
        await CompanionDetailedPerformance.activate(false, store: store)
        CompanionPerformance.visibleTarget = nil
        await CompanionPerformance.activate(false)
        try? await CompanionPerformance.clearAll()
        store.stop()
    }
    func testSamplesDoNotRearmAndFirstRedrawAfterDrainWakesOutsideBody() async throws {
        try await withCapture { _, _, counter in
            AnnexDetailedPerformanceAdmission.configure(session: .random(), generation: .random(), originNanoseconds: DispatchTime.now().uptimeNanoseconds)
            AnnexDetailedPerformanceAdmission.setActive(true)
            defer { AnnexDetailedPerformanceAdmission.setActive(false) }
            let foreignWritten = await Task.detached {
                let scope = AnnexDetailedPerformanceAdmission.beginNetwork(.catalog)
                AnnexDetailedPerformanceAdmission.finishNetwork(scope, phase: .completed, bytes: 48)
                return scope != nil
            }.value
            XCTAssertTrue(foreignWritten)
            XCTAssertTrue(AnnexDetailedPerformanceAdmission.hasTransportActivity)
            try await Task.sleep(for: .milliseconds(1_500))
            XCTAssertFalse(CompanionDetailedPerformance.testingScheduledCapture)
            XCTAssertFalse(CompanionDetailedPerformance.hasPendingRecords)
            XCTAssertFalse(CompanionDetailedPerformance.frameObservationRequested)
            let before = CompanionDetailedPerformance.testingActivity
            try await Task.sleep(for: .milliseconds(250))
            CompanionDetailedPerformance.armIfNeeded()
            XCTAssertEqual(CompanionDetailedPerformance.testingActivity, before)
            XCTAssertFalse(CompanionDetailedPerformance.testingScheduledCapture)
            counter.redraw(.transcript)
            XCTAssertEqual(CompanionDetailedPerformance.testingActivity, before, "Body counters only mutate prepared scalars")
            CompanionDetailedPerformance.observeRedrawActivity()
            XCTAssertGreaterThan(CompanionDetailedPerformance.testingActivity, before)
            CompanionDetailedPerformance.armIfNeeded()
            XCTAssertTrue(CompanionDetailedPerformance.testingScheduledCapture)
            XCTAssertTrue(CompanionDetailedPerformance.frameObservationRequested)
            let observed = CompanionDetailedPerformance.testingActivity
            CompanionDetailedPerformance.observeRedrawActivity()
            XCTAssertEqual(CompanionDetailedPerformance.testingActivity, observed, "One redraw revision cannot self-rearm")
            try await Task.sleep(for: .milliseconds(1_500))
            XCTAssertFalse(CompanionDetailedPerformance.testingScheduledCapture)
            XCTAssertFalse(CompanionDetailedPerformance.hasPendingRecords)
            counter.redraw(.footer)
            CompanionDetailedPerformance.observeRedrawActivity()
            XCTAssertGreaterThan(CompanionDetailedPerformance.testingActivity, observed)
            await CompanionDetailedPerformance.flush()
            CompanionDetailedPerformance.keyboard(.keyboardBegin)
            XCTAssertTrue(CompanionDetailedPerformance.frameObservationRequested, "Keyboard begins before any edit or stream and wakes a dormant observer")
            let activity = CompanionDetailedPerformance.testingActivity
            try await Task.sleep(for: .milliseconds(120))
            CompanionDetailedPerformance.frame(now: DispatchTime.now().uptimeNanoseconds, previous: nil, expectedMicroseconds: 16_667)
            let keyboard = CompanionDetailedPerformance.testingRecords.compactMap { value -> AnnexDetailedPerformanceRecord.Presentation? in
                if case .presentation(let presentation) = value.payload { return presentation }; return nil
            }
            XCTAssertTrue(keyboard.contains { $0.kind == .keyboardBegin })
            let first = try XCTUnwrap(keyboard.first { $0.kind == .keyboardFirstCallback })
            XCTAssertEqual(first.observation, .measured)
            XCTAssertGreaterThanOrEqual(first.elapsedMicroseconds, 115_000, "A first callback after dormancy must retain the begin-to-frame delay")
            XCTAssertEqual(CompanionDetailedPerformance.testingActivity, activity, "A frame-derived measurement is not new activity")
            CompanionDetailedPerformance.keyboard(.keyboardSettled)
            let now = DispatchTime.now().uptimeNanoseconds
            CompanionDetailedPerformance.input(.typing)
            CompanionDetailedPerformance.frame(now: now + 16_667_000, previous: now, expectedMicroseconds: 16_667)
            CompanionDetailedPerformance.flushCoalesced()
            XCTAssertFalse(CompanionDetailedPerformance.testingRecords.contains { if case .frames = $0.payload { true } else { false } }, "Short captures keep low-value callbacks in scalar aggregates")
            let beforeDrain = CompanionDetailedPerformance.testingActivity
            CompanionDetailedPerformance.flushCoalesced(now: .max)
            let frames: [AnnexDetailedPerformanceRecord.Frames] = CompanionDetailedPerformance.testingRecords.compactMap { if case .frames(let frames) = $0.payload { frames } else { nil } }
            XCTAssertEqual(frames.first?.callbacks, 1)
            XCTAssertEqual(frames.first?.maxGapMicroseconds, 16_667)
            XCTAssertEqual(CompanionDetailedPerformance.testingActivity, beforeDrain, "Coalesced drains cannot create external activity")
            // Foreign activity must remain outside this capture, while own activity is never filtered.
            XCTAssertTrue(AnnexDetailedPerformanceAdmission.hasTransportActivity)
            let foreign = AnnexDetailedPerformanceAdmission.drainTransport()
            XCTAssertTrue(foreign.records.contains { if case .network(let value) = $0.payload { value.endpoint == .catalog && value.bytes == 48 } else { false } })
            await CompanionDetailedPerformance.flush()
            XCTAssertFalse(CompanionDetailedPerformance.hasPendingRecords)
            let owned = try XCTUnwrap(CompanionDetailedPerformance.testTransportAdmission)
            let scope = try XCTUnwrap(owned.beginNetwork(.history))
            owned.finishNetwork(scope, phase: .completed, bytes: 96)
            XCTAssertTrue(CompanionDetailedPerformance.hasPendingRecords)
            let ownRecords = owned.drainTransport()
            XCTAssertEqual(ownRecords.records.count, 1)
            XCTAssertTrue(ownRecords.dropped.isEmpty)
            XCTAssertTrue(ownRecords.records.allSatisfy { if case .network(let value) = $0.payload { value.endpoint == .history && value.bytes == 96 } else { false } })
            XCTAssertFalse(CompanionDetailedPerformance.hasPendingRecords)
        }
    }
    func testProjectionAndStorePhasesJoinExactLocalReceiptsWithoutPrivateText() async throws {
        try await withCapture { store, target, _ in
            var projector = CompanionChatProjector()
            let event: AnnexJSON = .object(["v": .integer(2), "sessionId": .string("PRIVATE_SESSION_9481"),
                "seq": .integer(1), "type": .string("agent_message_chunk"), "data": .object([
                    "messageId": .string("PRIVATE_MESSAGE_7319"), "text": .string("PRIVATE_CHAT_TEXT_8234")])])
            @MainActor func incoming() throws -> CompanionEvent {
                var envelope = AnnexEnvelope(type: "chat:event", payload: .object(["agentId": .string(target.agentID), "event": event]))
                envelope.performanceReceipt = CompanionDetailedPerformance.testTransportAdmission?.receipt(bytes: 420, receivedNanoseconds: DispatchTime.now().uptimeNanoseconds)
                let update = CompanionDetailedPerformance.beginUpdate(envelope, target: target)
                let scope = CompanionDetailedPerformance.begin(), previousSession = projector.sessionID
                projector.apply(event)
                CompanionDetailedPerformance.measuredProjection(since: scope, target: target, receipt: envelope.performanceReceipt?.ordinal)
                CompanionDetailedPerformance.expectApplication(envelope.performanceReceipt?.ordinal)
                let projected = projector.liveUpdate(for: event, target: target, previousSessionID: previousSession)
                    .recordingPerformance(envelope.performanceReceipt)
                CompanionDetailedPerformance.endUpdate(update)
                return projected
            }
            let first = try incoming(), duplicateSequence = try incoming()
            XCTAssertNotEqual(first.performanceReceipt?.ordinal, duplicateSequence.performanceReceipt?.ordinal)
            // An untagged history reconciliation may have the same server seq.
            // Reordered direct applications must still join their own receipt,
            // never a server-key dictionary entry or a guessed FIFO position.
            store.apply(.timeline(target, items: projector.items, sequence: 1, reset: true, sessionID: projector.sessionID))
            store.apply(duplicateSequence); store.apply(first)
            let records = CompanionDetailedPerformance.testingRecords
            let updates = records.compactMap { value -> AnnexDetailedPerformanceRecord.Update? in
                if case .update(let update) = value.payload { return update }; return nil
            }
            XCTAssertEqual(updates.count, 2)
            XCTAssertEqual(updates.first { $0.receipt == first.performanceReceipt?.ordinal }?.chunkPosition, .firstObservedChunk)
            XCTAssertEqual(updates.first { $0.receipt == duplicateSequence.performanceReceipt?.ordinal }?.chunkPosition, .laterChunk)
            for delivery in [first, duplicateSequence] {
                let joined = try XCTUnwrap(updates.first { $0.receipt == delivery.performanceReceipt?.ordinal })
                XCTAssertTrue(joined.applicationExpected)
                XCTAssertEqual(joined.projectionObservation, .measured)
                XCTAssertEqual(joined.applicationObservation, .measured)
                XCTAssertEqual(joined.projection.count, 1); XCTAssertEqual(joined.application.count, 1)
            }
            let unmatched = records.filter { if case .work(let work) = $0.payload { work.delivery == .unmatched } else { false } }
            XCTAssertEqual(unmatched.count, 1, "The separate untagged history reconciliation stays explicitly unmatched")
            XCTAssertFalse(records.contains { if case .work(let work) = $0.payload { work.delivery == .latePhase } else { false } })
            let bytes = try JSONEncoder().encode(records)
            for fixture in ["PRIVATE_SESSION_9481", "PRIVATE_MESSAGE_7319", "PRIVATE_CHAT_TEXT_8234", target.hostID, target.projectID, target.agentID] where !fixture.isEmpty {
                XCTAssertNil(bytes.range(of: Data(fixture.utf8)))
            }
        }
    }
    func testBackgroundAndClearRejectOldScopesInputsAndPreparedRedrawHandles() async throws {
        try await withCapture { store, target, oldCounter in
            var targetResolutions = 0
            @MainActor func resolveTarget() -> CompanionTarget? { targetResolutions += 1; return target }
            let withoutReceipt = AnnexEnvelope(type: "chat:event")
            XCTAssertNil(CompanionDetailedPerformance.beginUpdate(withoutReceipt, target: resolveTarget()))
            XCTAssertEqual(targetResolutions, 0, "Missing receipt admission must precede catalog/target lookup")
            let beforeBackground = CompanionDetailedPerformance.begin()
            await CompanionDetailedPerformance.activate(false, store: store)
            await CompanionDetailedPerformance.setEnabled(false, remember: false)
            XCTAssertNil(CompanionDetailedPerformance.beginUpdate(withoutReceipt, target: resolveTarget()))
            XCTAssertEqual(targetResolutions, 0, "Disabled capture never resolves a target")
            await CompanionDetailedPerformance.setEnabled(true, remember: false)
            CompanionDetailedPerformance.work(.eventApply, since: beforeBackground, target: target)
            CompanionDetailedPerformance.input(.typing)
            CompanionDetailedPerformance.armIfNeeded()
            XCTAssertFalse(CompanionDetailedPerformance.testingScheduledCapture)
            XCTAssertFalse(CompanionDetailedPerformance.hasPendingRecords)
            XCTAssertFalse(CompanionDetailedPerformance.frameObservationRequested)
            let abandonedActivation = Task { @MainActor in await CompanionDetailedPerformance.activate(true, store: store) }
            abandonedActivation.cancel(); await abandonedActivation.value
            XCTAssertFalse(CompanionDetailedPerformance.foreground, "A cancelled scene task cannot revive background capture")
            await CompanionDetailedPerformance.activate(true, store: store)
            let beforeClear = CompanionDetailedPerformance.begin()
            var oldEnvelope = AnnexEnvelope(type: "snapshot")
            oldEnvelope.performanceReceipt = CompanionDetailedPerformance.testTransportAdmission?.receipt(bytes: 1_700_000, receivedNanoseconds: DispatchTime.now().uptimeNanoseconds)
            let oldFence = AnnexDiagnosticsCaptureFence.capture()
            try await CompanionPerformance.clearAll()
            XCTAssertFalse(AnnexDiagnosticsCaptureFence.isCurrent(oldFence))
            CompanionDetailedPerformance.work(.eventApply, since: beforeClear, target: target)
            XCTAssertNil(CompanionDetailedPerformance.beginUpdate(oldEnvelope, target: resolveTarget()), "Queued pre-Clear receipts cannot be relabeled into the new identity epoch")
            XCTAssertEqual(targetResolutions, 0, "A stale pre-Clear receipt cannot resolve its target")
            var admitted = AnnexEnvelope(type: "chat:event")
            admitted.performanceReceipt = CompanionDetailedPerformance.testTransportAdmission?.receipt(bytes: 42, receivedNanoseconds: DispatchTime.now().uptimeNanoseconds)
            let update = CompanionDetailedPerformance.beginUpdate(admitted, target: resolveTarget())
            XCTAssertNotNil(update); XCTAssertEqual(targetResolutions, 1)
            CompanionDetailedPerformance.endUpdate(update)
            oldCounter.redraw(.chat)
            CompanionDetailedPerformance.observeRedrawActivity()
            XCTAssertFalse(oldCounter.hasActivity)
            XCTAssertFalse(CompanionDetailedPerformance.testingRecords.contains { if case .work = $0.payload { true } else { false } })
            let current = await CompanionPerformance.open(target)
            let newCounter = try XCTUnwrap(current)
            XCTAssertFalse(newCounter === oldCounter)
            let activity = CompanionDetailedPerformance.testingActivity
            newCounter.redraw(.chat)
            CompanionDetailedPerformance.observeRedrawActivity()
            XCTAssertGreaterThan(CompanionDetailedPerformance.testingActivity, activity, "First redraw after Clear must use a fresh prepared handle")
        }
    }
    func testRecoveredStallCarriesHonestActivityAndMainCPUWithoutBackgroundRecords() async throws {
        try await withCapture { store, _, _ in
            CompanionPerformanceRunLoop.setActive(true)
            let measured = self.blockMainThread()
            CompanionDetailedPerformance.noteActivity(.snapshotApply, nanoseconds: measured)
            try await Task.sleep(for: .milliseconds(50))
            let inputActivities: [AnnexDetailedPerformanceRecord.Activity] = [.scroll, .input]
            for activity in inputActivities {
                CompanionDetailedPerformance.input(activity == .scroll ? .scroll : .typing)
                let duration = self.blockMainThread()
                CompanionDetailedPerformance.noteActivity(activity, nanoseconds: duration)
                try await Task.sleep(for: .milliseconds(50))
            }
            CompanionPerformanceRunLoop.setActive(false)
            let stallRecords = CompanionDetailedPerformance.testingRecords.filter { if case .stall = $0.payload { true } else { false } }
            XCTAssertEqual(stallRecords.count, 3, "Input/frame coalescing must never coalesce actual run-loop stalls")
            let stalls = CompanionDetailedPerformance.testingRecords.compactMap { value -> AnnexDetailedPerformanceRecord.Stall? in
                if case .stall(let stall) = value.payload { return stall }; return nil
            }
            let stall = try XCTUnwrap(stalls.first)
            XCTAssertGreaterThanOrEqual(stall.durationMilliseconds, 145)
            XCTAssertLessThan(stall.durationMilliseconds, 400)
            XCTAssertEqual(stall.activity, .snapshotApply)
            XCTAssertEqual(stall.observedTrigger, .workspaceUpdate)
            XCTAssertEqual(stalls.map(\.activity), [.snapshotApply, .scroll, .input])
            XCTAssertEqual(Set(stalls.map(\.startMilliseconds)).count, 3, "Every stall retains its own start time")
            XCTAssertTrue(stalls.allSatisfy { (145..<400).contains($0.durationMilliseconds) })
            let cpu = try XCTUnwrap(stall.mainThreadMicroseconds)
            XCTAssertLessThan(cpu, 80_000, "Sleeping blocks the main thread without burning a full core")
            await CompanionDetailedPerformance.activate(false, store: store)
            _ = self.blockMainThread()
            XCTAssertFalse(CompanionDetailedPerformance.hasPendingRecords)
            print("DIAGNOSTICS_STALL blockedMs=\(measured / 1_000_000) recordedMs=\(stall.durationMilliseconds) mainCPUus=\(cpu) individualStalls=\(stalls.count) activities=snapshotApply,scroll,input backgroundRecords=0")
        }
    }
}
