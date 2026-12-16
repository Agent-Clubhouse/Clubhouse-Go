import Foundation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

@MainActor @Suite(.serialized) struct CompanionPerformanceTests {
    /// The worker is created outside the fixture's task-local recorder scope.
    private struct ForeignMainActorWork {
        private struct Request: Sendable {
            let recorderHooks: Bool
            let completion: CheckedContinuation<Void, Never>
        }
        private let requests: AsyncStream<Request>.Continuation
        private let worker: Task<(hosts: Int, counterAdmissions: Int), Never>
        init() {
            let (stream, requests) = AsyncStream.makeStream(of: Request.self)
            self.requests = requests
            worker = Task { @MainActor in
                let store = CompanionStore(service: CompanionPreviewService())
                let target = CompanionTarget(hostID: "foreign-host", projectID: "foreign-project", agentID: "foreign-agent")
                defer { store.stop() }
                var writes = 0, counterAdmissions = 0
                for await request in stream {
                    store.apply(.hosts([])); writes += 1
                    if request.recorderHooks {
                        if await CompanionPerformance.open(target) != nil { counterAdmissions += 1 }
                        CompanionPerformance.incoming(target: target, kind: .textDelta)
                        CompanionPerformance.synchronousActivity(.snapshotApply, since: DispatchTime.now().uptimeNanoseconds - 150_000_000)
                        CompanionPerformance.stall(milliseconds: 999)
                    }
                    request.completion.resume()
                }
                return (writes, counterAdmissions)
            }
        }
        func apply(recorderHooks: Bool = false) async {
            await withCheckedContinuation { requests.yield(.init(recorderHooks: recorderHooks, completion: $0)) }
        }
        func finish() async {
            requests.finish()
            let result = await worker.value
            print("PERF_RECORDER_ISOLATION foreignHosts=\(result.hosts) foreignCounterAdmissions=\(result.counterAdmissions)")
            #expect(result.hosts > 0)
            #expect(result.counterAdmissions == 0)
        }
    }

    private func withOwnIngress(_ operation: @MainActor (AnnexPerformanceIngress, ForeignMainActorWork) async throws -> Void) async rethrows {
        let foreign = ForeignMainActorWork()
        do {
            try await CompanionPerformance.withTestRecordingScope {
                let previous = CompanionPerformance.testWorkspaceIngress
                let previousEnabled = CompanionPerformance.enabled
                let previousTransport = CompanionDetailedPerformance.testTransportAdmission
                let transport = AnnexDetailedPerformanceAdmission.TestFixture()
                CompanionDetailedPerformance.testTransportAdmission = transport
                let ingress = AnnexPerformanceIngress()
                CompanionPerformance.testWorkspaceIngress = ingress
                defer {
                    ingress.setActive(false); transport.setActive(false)
                    CompanionDetailedPerformance.testTransportAdmission = previousTransport
                    CompanionPerformance.testWorkspaceIngress = previous
                    CompanionPerformance.enabled = previousEnabled
                }
                do {
                    try await operation(ingress, foreign)
                    await CompanionPerformance.activate(false)
                    await foreign.apply()
                } catch {
                    await CompanionPerformance.activate(false)
                    await foreign.apply()
                    throw error
                }
            }
            await foreign.finish()
        } catch {
            await foreign.finish()
            throw error
        }
    }

    private func withIsolatedLogs(_ body: @MainActor (ForeignMainActorWork) async throws -> Void) async throws {
        try await withOwnIngress { _, interloper in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let base = AnnexPerformanceLog(directory: directory.appendingPathComponent("base"))
            let detailed = AnnexDetailedPerformanceLog(directory: directory.appendingPathComponent("deep"))
            CompanionPerformance.enabled = true
            CompanionPerformance.useTestingLogs(base: base, detailed: detailed)
            @MainActor func cleanup() async {
                await CompanionPerformance.activate(false)
                await interloper.apply()
                try? await CompanionPerformance.clearAll()
                await interloper.apply()
                CompanionPerformance.useTestingLogs(base: nil, detailed: nil)
                try? FileManager.default.removeItem(at: directory)
            }
            do {
                try await CompanionPerformance.clearAll()
                await interloper.apply()
                try await body(interloper)
            } catch { await cleanup(); throw error }
            await cleanup()
        }
    }

    private func writeForeignSnapshotInParallel() async {
        await withCheckedContinuation { (written: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                AnnexPerformanceIngress.shared.snapshotDecoded(bytes: 48, nanoseconds: 1_000)
                written.resume()
            }
        }
    }

    @Test func parallelTransportWorkspaceCannotContaminateOwnedQuietOrDisabledChecks() async throws {
        try await withOwnIngress { ingress, interloper in
        await interloper.apply()
            let store = CompanionStore(service: CompanionPreviewService())
            defer { store.stop(); AnnexPerformanceIngress.shared.setActive(false) }
            await CompanionPerformance.activate(true)
            await interloper.apply()
            _ = CompanionPerformance.drain(store: store, lowPower: false, thermal: 0)
            AnnexPerformanceIngress.shared.setActive(true)
            await writeForeignSnapshotInParallel()
            await interloper.apply()
            let quiet = CompanionPerformance.drain(store: store, lowPower: false, thermal: 0)
            print("PERF_INGRESS_ISOLATION quietRecords=\(quiet.count) workspaceSnapshots=\(quiet.compactMap(\.workspace).reduce(0) { $0 + $1.snapshotCount }) workspaceBytes=\(quiet.compactMap(\.workspace).reduce(0) { $0 + $1.snapshotBytes })")
            try #require(quiet.isEmpty)
            let foreign = AnnexPerformanceIngress.shared.drain()
            #expect(foreign.snapshotCount >= 1 && foreign.snapshotBytes >= 48)

            // Own workspace activity is still required exactly, never filtered away.
            ingress.snapshotDecoded(bytes: 96, nanoseconds: 2_000)
            ingress.snapshotApplied(nanoseconds: 3_000)
            ingress.catalogRebuilt(nanoseconds: 4_000)
            ingress.restRefresh()
            let records = CompanionPerformance.drain(store: store, lowPower: false, thermal: 0)
            try #require(records.count == 1)
            let own = try #require(records.first?.workspace)
            #expect(own.snapshotCount == 1 && own.snapshotBytes == 96)
            #expect(own.decode.count == 1 && own.decode.totalMicroseconds == 2)
            #expect(own.apply.count == 1 && own.apply.totalMicroseconds == 3)
            #expect(own.catalog.count == 1 && own.catalog.totalMicroseconds == 4)
            #expect(own.restRefreshCount == 1)
            #expect(CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).isEmpty)
            await CompanionPerformance.activate(false)
            await interloper.apply()
            ingress.snapshotDecoded(bytes: 96, nanoseconds: 1)
            ingress.snapshotApplied(nanoseconds: 1); ingress.catalogRebuilt(nanoseconds: 1); ingress.restRefresh()
            #expect(CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).isEmpty)
            #expect(ingress.drain().isEmpty)
        }
    }

    @Test func intervalCountsQuietLoopsAndBackgroundPausesWithoutContent() async throws {
        try await withIsolatedLogs { interloper in
        await interloper.apply()
            let store = CompanionStore(service: CompanionPreviewService())
            let target = CompanionTarget(hostID: "HOST_SECRET_912", projectID: "PROJECT_PRIVATE", agentID: "AGENT_SECRET_312")
            let secrets = ["CHAT_PRIVATE_493", "TOOL_PRIVATE_942", "FILE_PRIVATE.swift", "/PRIVATE_PATH", "https://PRIVATE.invalid", "USER_PRIVATE", "PROJECT_PRIVATE", "TOKEN_PRIVATE"]
            let items: [CompanionTimelineItem] = [
                .message(.init(id: "MESSAGE_PRIVATE", role: .assistant, text: secrets.joined(separator: " "), isStreaming: true)),
                .tool(.init(id: "TOOL_ID_PRIVATE", name: secrets[2], summary: secrets[3], output: secrets[1], state: .running)),
                .approval(.init(id: "APPROVAL_PRIVATE", toolName: secrets[2], summary: secrets[3])),
                .question(.init(id: "QUESTION_PRIVATE", prompts: []))
            ]
            store.apply(.timeline(target, items: items, sequence: 1, reset: true))
            await CompanionPerformance.activate(true)
            await interloper.apply()
            let counter = try #require(await CompanionPerformance.open(target))
            await interloper.apply()
            CompanionPerformance.visibleTarget = target
            CompanionPerformance.currentScreen = .chat
            defer { CompanionPerformance.visibleTarget = nil; store.stop() }
            for _ in 0..<7 { counter.redraw(.transcript) }
            CompanionPerformance.incoming(target: target, kind: .textDelta)
            CompanionPerformance.synchronousActivity(.snapshotApply, since: DispatchTime.now().uptimeNanoseconds - 150_000_000)
            CompanionPerformance.stall(milliseconds: 150)
            CompanionPerformance.resetActivity()
            CompanionPerformance.stall(milliseconds: 120)
            let record = try #require(CompanionPerformance.drain(store: store, lowPower: true, thermal: 2).first)
            #expect(record.redraws[1] == 7 && record.events[4] == 1)
            #expect(record.state.transcriptItems == 4 && record.state.toolOutputs == 1)
            #expect(record.state.toolOutputBytes == secrets[1].utf8.count)
            #expect(record.state.approvalPending && record.state.questionPending && record.state.streaming)
            #expect(record.stalls.first?.durationMilliseconds == 150 && record.stalls.first?.activity == .snapshotApply)
            #expect(record.stalls.last?.activity == .unknown)
            let encoded = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
            for text in secrets + [target.hostID, target.agentID, "MESSAGE_PRIVATE", "TOOL_ID_PRIVATE", "APPROVAL_PRIVATE", "QUESTION_PRIVATE"] { #expect(!encoded.contains(text)) }
            #expect(CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).isEmpty)
            await CompanionPerformance.activate(false)
            await interloper.apply()
            counter.redraw(.chat)
            CompanionPerformance.incoming(target: target, kind: .textDelta)
            CompanionPerformance.stall(milliseconds: 300)
            #expect(CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).isEmpty)
            await CompanionPerformance.activate(true)
            await interloper.apply()
            #expect(CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).isEmpty)
            await CompanionPerformance.activate(false)
            await interloper.apply()
        }
    }

    @Test func projectionOfAnUnopenedChatCannotPrepareACounterInsideBody() async throws {
        try await withIsolatedLogs { interloper in
        await interloper.apply()
            let store = CompanionStore(service: CompanionPreviewService())
            let a = CompanionTarget(hostID: "projection-host", projectID: "project", agentID: "open-a")
            let b = CompanionTarget(hostID: "projection-host", projectID: "project", agentID: "unopened-b")
            await CompanionPerformance.activate(true)
            await interloper.apply()
            _ = try #require(await CompanionPerformance.open(a))
            await interloper.apply()
            _ = CompanionPerformance.drain(store: store, lowPower: false, thermal: 0)
            _ = store.timelineRows(for: b)
            _ = store.transcriptTimelineRows(for: b)
            _ = store.transcriptTimelineRows(for: b, performanceCounter: nil)
            #expect(CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).isEmpty)
            let prepared = try #require(await CompanionPerformance.open(b))
            await interloper.apply()
            _ = store.transcriptTimelineRows(for: b, performanceCounter: prepared)
            let record = try #require(CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).first)
            #expect(record.work[AnnexPerformanceRecord.Work.transcriptProjection.rawValue].count == 1)
            await CompanionPerformance.activate(false)
            await interloper.apply()
            store.stop()
        }
    }

    @Test func firstRedrawAfterCaptureAndClearUsesFreshPreparedState() async throws {
        try await withIsolatedLogs { interloper in
        await interloper.apply()
            let store = CompanionStore(service: CompanionPreviewService())
            let target = CompanionTarget(hostID: "clear-host", projectID: "clear-project", agentID: "clear-agent")
            await CompanionPerformance.activate(true)
            await interloper.apply()
            let original = try #require(await CompanionPerformance.open(target))
            await interloper.apply()
            original.redraw(.card)
            let before = try #require(CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).first)
            original.redraw(.card)
            let afterDrain = try #require(CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).first)
            #expect(afterDrain.redraws[3] == 1 && before.redraws[3] == 1 && before.chat == afterDrain.chat)
            original.redraw(.card)
            let stale = CompanionPerformance.capture(store: store, lowPower: false, thermal: 0)
            try await CompanionPerformance.clearAll()
            await interloper.apply()
            try await CompanionPerformance.persist(stale)
            await interloper.apply()
            #expect(try await CompanionPerformance.baseLog.export().isEmpty)
            await interloper.apply()
            original.redraw(.card)
            _ = store.transcriptTimelineRows(for: target, performanceCounter: original)
            #expect(original.take() == nil)
            let fresh = try #require(await CompanionPerformance.open(target))
            await interloper.apply()
            fresh.redraw(.card)
            let afterClear = try #require(CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).first)
            #expect(afterClear.redraws[3] == 1 && afterClear.chat != before.chat)
            await CompanionPerformance.activate(false)
            await interloper.apply()
            store.stop()
        }
    }

    @Test func streamingCounterBudgetOnAndOff() async throws {
        try await withIsolatedLogs { interloper in
        await interloper.apply()
            await CompanionPerformance.activate(true)
            await interloper.apply()
            let target = CompanionTarget(hostID: "benchmark-host", projectID: "benchmark-project", agentID: "benchmark-agent")
            let counter = try #require(await CompanionPerformance.open(target))
            await interloper.apply()
            let iterations = 20_000
            @MainActor func sample(enabled: Bool) -> Double {
                CompanionPerformance.enabled = enabled
                let start = DispatchTime.now().uptimeNanoseconds
                for _ in 0..<iterations {
                    let started = CompanionPerformance.begin()
                    CompanionPerformance.incoming(target: target, kind: .textDelta)
                    counter.redraw(.transcript)
                    counter.redraw(.card)
                    CompanionPerformance.end(.eventApplication, target: target, since: started)
                }
                return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            }
            var off: [Double] = [], on: [Double] = []
            for _ in 0..<5 { off.append(sample(enabled: false)); on.append(sample(enabled: true)) }
            let offMs = off.sorted()[2], onMs = on.sorted()[2]
            let addedMsPerSecondAt60Events = max(0, onMs - offMs) / Double(iterations) * 60
            print("PERF_COUNTER_BUDGET iterations=\(iterations) offMs=\(offMs) onMs=\(onMs) addedMainMsPerSecondAt60Events=\(addedMsPerSecondAt60Events)")
            #expect(addedMsPerSecondAt60Events < 10)
            CompanionPerformance.enabled = true
            await CompanionPerformance.activate(false)
            await interloper.apply()
        }
    }
    @Test func unrelatedTasksCannotAdmitCountersChangeActivityOrRecordStalls() async throws {
        try await withIsolatedLogs { interloper in
            let store = CompanionStore(service: CompanionPreviewService())
            let target = CompanionTarget(hostID: "owned-host", projectID: "owned-project", agentID: "owned-agent")
            defer { CompanionPerformance.visibleTarget = nil; store.stop() }
            await CompanionPerformance.activate(true)
            await interloper.apply()
            let counter = try #require(await CompanionPerformance.open(target))
            await interloper.apply()
            CompanionPerformance.visibleTarget = target
            _ = CompanionPerformance.drain(store: store, lowPower: false, thermal: 0)
            await interloper.apply(recorderHooks: true)
            #expect(CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).isEmpty)
            #expect(CompanionPerformance.stallActivity == .unknown)
            counter.redraw(.chat)
            CompanionPerformance.incoming(target: target, kind: .textDelta)
            CompanionPerformance.stall(milliseconds: 125)
            let records = CompanionPerformance.drain(store: store, lowPower: false, thermal: 0)
            try #require(records.count == 1)
            #expect(records[0].redraws[0] == 1 && records[0].events[4] == 1)
            #expect(records[0].stalls.count == 1 && records[0].stalls[0].durationMilliseconds == 125)
        }
    }

    private func withDetailedCapture(
        _ body: @MainActor (CompanionStore, CompanionTarget, AnnexPerformanceCounter, AnnexDetailedPerformanceAdmission.TestFixture) async throws -> Void
    ) async throws {
        try await withIsolatedLogs { _ in
            let store = CompanionStore(service: CompanionPreviewService())
            store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
            let target = CompanionPreviewService.target
            let transport = try #require(CompanionDetailedPerformance.testTransportAdmission)
            @MainActor func teardown() async {
                await CompanionDetailedPerformance.setEnabled(false, remember: false)
                await CompanionDetailedPerformance.activate(false, store: store)
                CompanionPerformance.visibleTarget = nil
                await CompanionPerformance.activate(false)
                store.stop()
            }
            do {
                await CompanionDetailedPerformance.setEnabled(false, remember: false)
                await CompanionDetailedPerformance.activate(false, store: store)
                await CompanionPerformance.activate(true)
                let counter = try #require(await CompanionPerformance.open(target))
                CompanionPerformance.visibleTarget = target
                CompanionPerformance.currentScreen = .chat
                await CompanionDetailedPerformance.activate(true, store: store)
                await CompanionDetailedPerformance.setEnabled(true, remember: false)
                #expect(CompanionDetailedPerformance.ready)
                try await body(store, target, counter, transport)
            } catch {
                await teardown()
                throw error
            }
            await teardown()
        }
    }

    @Test func detailedPerformanceLifecyclePreparationActivationClearAndResourceSampling() async throws {
        try await withDetailedCapture { store, target, counter, transport in
            let other = CompanionTarget(hostID: target.hostID, projectID: target.projectID, agentID: "other-agent")
            // Label cache evicts non-visible targets once >128 targets are observed while retaining visibleTarget.
            for index in 0..<132 {
                let extra = CompanionTarget(hostID: "evict-host", projectID: "evict-proj", agentID: "agent-\(index)")
                CompanionDetailedPerformance.emit(.lifecycle(.chatOpened, nil), target: extra)
            }
            // Visible-chat switches flush pending inputs/presentations and emit close/open lifecycle records.
            CompanionDetailedPerformance.input(.typing)
            CompanionDetailedPerformance.input(.scroll)
            CompanionDetailedPerformance.keyboard(.keyboardBegin)
            CompanionDetailedPerformance.willChangeVisibleChat(to: other)
            CompanionPerformance.visibleTarget = other
            CompanionDetailedPerformance.openedVisibleChat(other)
            CompanionDetailedPerformance.willChangeVisibleChat(to: target)
            CompanionPerformance.visibleTarget = target
            CompanionDetailedPerformance.openedVisibleChat(target)

            let lifecycleBeforeFlush = CompanionDetailedPerformance.testingRecords.compactMap { value -> AnnexDetailedPerformanceRecord.Lifecycle? in
                if case .lifecycle(let kind, _) = value.payload { return kind }
                return nil
            }
            #expect(lifecycleBeforeFlush.contains(.chatClosed))
            #expect(lifecycleBeforeFlush.contains(.chatOpened))

            // Exercise two 1 s scheduled capture turns so sampleResources covers both baseline capture and CPU delta.
            await CompanionDetailedPerformance.flush(forceCoalesced: true)
            for _ in 0..<2 {
                counter.redraw(.transcript)
                CompanionDetailedPerformance.observeRedrawActivity()
                CompanionDetailedPerformance.armIfNeeded()
                #expect(CompanionDetailedPerformance.testingScheduledCapture)
                let deadline = ContinuousClock.now + .seconds(5)
                while CompanionDetailedPerformance.testingScheduledCapture && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(50))
                }
                #expect(!CompanionDetailedPerformance.testingScheduledCapture)
            }
            let hasStoredSegments = try await CompanionPerformance.detailedLog.hasStoredSegments()
            #expect(hasStoredSegments)

            // Direct processUsage and mainCPU read Darwin process metrics without crashing.
            let usage = CompanionDetailedPerformance.processUsage()
            #expect(usage.cpuKnown && usage.memoryKnown)
            #expect(CompanionDetailedPerformance.mainCPU() > 0)

            // Cancelled activation cannot revive background capture; Clear fences pre-clear spans and receipts.
            let beforeBackground = CompanionDetailedPerformance.begin()
            await CompanionDetailedPerformance.activate(false, store: store)
            #expect(!CompanionDetailedPerformance.foreground && !CompanionDetailedPerformance.ready)
            let cancelled = Task { @MainActor in await CompanionDetailedPerformance.activate(true, store: store) }
            cancelled.cancel()
            await cancelled.value
            #expect(!CompanionDetailedPerformance.foreground)
            CompanionDetailedPerformance.work(.eventApply, since: beforeBackground, target: target)
            #expect(!CompanionDetailedPerformance.hasPendingRecords)

            await CompanionDetailedPerformance.activate(true, store: store)
            let staleSpan = CompanionDetailedPerformance.begin()
            var staleEnvelope = AnnexEnvelope(type: "snapshot")
            staleEnvelope.performanceReceipt = transport.receipt(bytes: 512, receivedNanoseconds: DispatchTime.now().uptimeNanoseconds)
            try await CompanionPerformance.clearAll()
            let hasSegmentsAfterClear = try await CompanionPerformance.detailedLog.hasStoredSegments()
            #expect(!hasSegmentsAfterClear)
            CompanionDetailedPerformance.work(.eventApply, since: staleSpan, target: target)
            #expect(CompanionDetailedPerformance.beginUpdate(staleEnvelope, target: target) == nil)
            await CompanionDetailedPerformance.setEnabled(false, remember: false)
            #expect(!CompanionDetailedPerformance.enabled)
            let savedDefault = UserDefaults.standard.object(forKey: CompanionDetailedPerformance.preference)
            if savedDefault == nil {
                await CompanionDetailedPerformance.configure(store: store)
                #expect(CompanionDetailedPerformance.enabled == CompanionDetailedPerformance.defaultEnabled)
            }
        }
    }

    @Test func detailedPerformanceUpdatesChunkPositionsPhaseJoinsAndEventReceipts() async throws {
        try await withDetailedCapture { store, target, _, transport in
            let receipt = try #require(transport.receipt(bytes: 256, receivedNanoseconds: DispatchTime.now().uptimeNanoseconds))
            // Verify CompanionEvent.recordingPerformance and performanceReceipt across all carried cases + default.
            let timelineEvent = CompanionEvent.timeline(target, items: [], sequence: 1, reset: true, sessionID: "s1").recordingPerformance(receipt)
            let upsertEvent = CompanionEvent.upsert(target, .message(.init(id: "m1", role: .assistant, text: "hi")), sequence: 2).recordingPerformance(receipt)
            let deltaEvent = CompanionEvent.textDelta(target, messageID: "m1", text: "!", sequence: 3).recordingPerformance(receipt)
            let finishedEvent = CompanionEvent.streamFinished(target, messageID: "m1", sequence: 4).recordingPerformance(receipt)
            let hostsEvent = CompanionEvent.hosts([]).recordingPerformance(receipt)
            #expect(timelineEvent.performanceReceipt?.ordinal == receipt.ordinal)
            #expect(upsertEvent.performanceReceipt?.ordinal == receipt.ordinal)
            #expect(deltaEvent.performanceReceipt?.ordinal == receipt.ordinal)
            #expect(finishedEvent.performanceReceipt?.ordinal == receipt.ordinal)
            #expect(hostsEvent.performanceReceipt == nil)
            #expect(CompanionEvent.hosts([]).recordingPerformance(nil).performanceReceipt == nil)

            // Exercise all chunkPosition transitions: turn_started -> firstAfterObservedTurnStart -> laterChunk -> turn_ended -> firstObservedChunk + untracked.
            @MainActor func recordEnvelope(type: String, eventType: String?, for target: CompanionTarget?) -> (AnnexEnvelope, CompanionDetailedPerformance.Update?) {
                var envelope = AnnexEnvelope(
                    type: type,
                    payload: eventType.map { .object(["event": .object(["type": .string($0)])]) }
                )
                envelope.performanceReceipt = transport.receipt(bytes: 128, receivedNanoseconds: DispatchTime.now().uptimeNanoseconds)
                let update = CompanionDetailedPerformance.beginUpdate(envelope, target: target)
                return (envelope, update)
            }

            let (_, turnStart) = recordEnvelope(type: "chat:event", eventType: "turn_started", for: target)
            #expect(turnStart?.value.chunkPosition == .notChunk)
            CompanionDetailedPerformance.endUpdate(turnStart)

            let (firstEnv, firstUpdate) = recordEnvelope(type: "chat:event", eventType: "agent_message_chunk", for: target)
            #expect(firstUpdate?.value.chunkPosition == .firstAfterObservedTurnStart)
            let projSpan = CompanionDetailedPerformance.begin()
            CompanionDetailedPerformance.measuredProjection(since: projSpan, target: target, receipt: firstEnv.performanceReceipt?.ordinal)
            CompanionDetailedPerformance.expectApplication(firstEnv.performanceReceipt?.ordinal)
            CompanionDetailedPerformance.endUpdate(firstUpdate)
            // Direct application joins the buffered update record.
            let applySpan = CompanionDetailedPerformance.begin()
            CompanionDetailedPerformance.applied(
                CompanionEvent.textDelta(target, messageID: "m1", text: "a", sequence: 1).recordingPerformance(firstEnv.performanceReceipt),
                since: applySpan
            )

            // Second chunk in same turn is laterChunk; fallback measuredProjection with nil receipt records standalone work.
            let (_, laterUpdate) = recordEnvelope(type: "chat:event", eventType: "agent_message_chunk", for: target)
            #expect(laterUpdate?.value.chunkPosition == .laterChunk)
            let unmatchedProj = CompanionDetailedPerformance.begin()
            CompanionDetailedPerformance.measuredProjection(since: unmatchedProj, target: target, receipt: nil)
            CompanionDetailedPerformance.endUpdate(laterUpdate)

            // turn_ended followed by a new chunk yields firstObservedChunk and interrupts the prior pendingStream.
            let (_, turnEnd) = recordEnvelope(type: "chat:event", eventType: "turn_ended", for: target)
            #expect(turnEnd?.value.chunkPosition == .notChunk)
            CompanionDetailedPerformance.endUpdate(turnEnd)

            let (_, resumedUpdate) = recordEnvelope(type: "chat:event", eventType: "agent_message_chunk", for: target)
            #expect(resumedUpdate?.value.chunkPosition == .firstObservedChunk)
            CompanionDetailedPerformance.endUpdate(resumedUpdate)

            // Untracked target chunk + snapshot update + snapshotApplied.
            let (_, untracked) = recordEnvelope(type: "chat:event", eventType: "agent_message_chunk", for: nil)
            #expect(untracked?.value.chunkPosition == .untrackedChunk)
            CompanionDetailedPerformance.endUpdate(untracked)

            let (snapEnv, snapUpdate) = recordEnvelope(type: "snapshot", eventType: nil, for: nil)
            CompanionDetailedPerformance.snapshotApplied(snapUpdate, nanoseconds: 2_500_000)
            CompanionDetailedPerformance.endUpdate(snapUpdate)

            // Untracked application (no receipt) records .unmatched; late application after flush records .latePhase.
            let unmatchedApply = CompanionDetailedPerformance.begin()
            CompanionDetailedPerformance.applied(.upsert(target, .message(.init(id: "m2", role: .assistant, text: "u")), sequence: 5), since: unmatchedApply)
            let preFlushRecords = CompanionDetailedPerformance.testingRecords
            #expect(preFlushRecords.contains { if case .presentation(let p) = $0.payload { p.kind == .streamInterrupted } else { false } })
            #expect(preFlushRecords.contains { if case .work(let w) = $0.payload { w.delivery == .unmatched } else { false } })
            let encoded = String(decoding: try JSONEncoder().encode(preFlushRecords), as: UTF8.self)
            #expect(!encoded.contains(target.hostID) && !encoded.contains(target.agentID))

            await CompanionDetailedPerformance.flush(forceCoalesced: true)
            let lateSpan = CompanionDetailedPerformance.begin()
            CompanionDetailedPerformance.applied(
                CompanionEvent.streamFinished(target, messageID: "m1", sequence: 6).recordingPerformance(snapEnv.performanceReceipt),
                since: lateSpan
            )
            let postFlushRecords = CompanionDetailedPerformance.testingRecords
            #expect(postFlushRecords.contains { if case .work(let w) = $0.payload { w.delivery == .latePhase } else { false } })
            _ = store
        }
    }

    @Test func detailedPerformanceKeyboardScrollTypingFramesCoalescingAndStalls() async throws {
        try await withDetailedCapture { _, target, _, transport in
            // Arm a first stream chunk so frame() completes both pendingKeyboard and pendingStream.
            var chunkEnvelope = AnnexEnvelope(type: "chat:event", payload: .object(["event": .object(["type": .string("agent_message_chunk")])]))
            chunkEnvelope.performanceReceipt = transport.receipt(bytes: 64, receivedNanoseconds: DispatchTime.now().uptimeNanoseconds)
            let update = CompanionDetailedPerformance.beginUpdate(chunkEnvelope, target: target)
            CompanionDetailedPerformance.endUpdate(update)

            CompanionDetailedPerformance.keyboard(.keyboardBegin)
            // A second keyboardBegin before the first frame interrupts the prior pendingKeyboard.
            CompanionDetailedPerformance.keyboard(.keyboardBegin)
            #expect(CompanionDetailedPerformance.frameObservationRequested)

            CompanionDetailedPerformance.input(.typing)
            CompanionDetailedPerformance.input(.typing)
            CompanionDetailedPerformance.input(.scroll)
            CompanionDetailedPerformance.input(.scroll)
            let now = DispatchTime.now().uptimeNanoseconds + 20_000_000
            CompanionDetailedPerformance.frame(now: now, previous: now - 16_667_000, expectedMicroseconds: 16_667)

            CompanionDetailedPerformance.keyboard(.keyboardSettled)
            CompanionDetailedPerformance.keyboard(.keyboardBegin)
            CompanionDetailedPerformance.keyboard(.keyboardHidden)
            CompanionDetailedPerformance.keyboard(.keyboardFirstCallback) // ignored default branch

            // Short coalescing window withholds low-value records until forced or >= 10 s elapsed.
            CompanionDetailedPerformance.flushCoalesced(now: now, force: false)
            CompanionDetailedPerformance.flushCoalesced(now: .max, force: false)

            // Activity attribution & resetActivity across triggers, plus stall recording.
            CompanionDetailedPerformance.noteActivity(.snapshotApply, nanoseconds: 150_000_000)
            CompanionDetailedPerformance.stall(.init(milliseconds: 180, screen: .chat, activity: .snapshotApply), mainThreadMicroseconds: 42_000)
            CompanionDetailedPerformance.keyboard(.keyboardBegin)
            CompanionDetailedPerformance.resetActivity()
            CompanionDetailedPerformance.keyboard(.keyboardHidden)
            CompanionDetailedPerformance.resetActivity()

            let records = CompanionDetailedPerformance.testingRecords
            let presentationKinds = records.compactMap { value -> AnnexDetailedPerformanceRecord.PresentationKind? in
                if case .presentation(let p) = value.payload { return p.kind }
                return nil
            }
            #expect(presentationKinds.contains(.keyboardBegin))
            #expect(presentationKinds.contains(.keyboardInterrupted))
            #expect(presentationKinds.contains(.keyboardFirstCallback))
            #expect(presentationKinds.contains(.firstStreamCallback))
            #expect(presentationKinds.contains(.keyboardSettled))
            #expect(presentationKinds.contains(.keyboardHidden))
            #expect(records.contains { if case .frames(let f) = $0.payload { f.callbacks == 1 } else { false } })
            #expect(records.contains { if case .interaction(let i) = $0.payload { i.kind == .typing && i.count == 1 && i.coalescedInputs == 1 } else { false } })
            #expect(records.contains { if case .interaction(let i) = $0.payload { i.kind == .scroll && i.count == 1 && i.coalescedInputs == 1 } else { false } })
            #expect(records.contains { if case .stall(let s) = $0.payload { s.activity == .snapshotApply && s.observedTrigger == .workspaceUpdate && s.mainThreadMicroseconds == 42_000 } else { false } })
        }
    }

    @Test func detailedPerformanceConnectionStatesRefreshIntervalsAndOverflow() async throws {
        try await withDetailedCapture { _, _, _, transport in
            // Connection states and finiteMilliseconds edge values.
            #expect(CompanionDetailedPerformance.finiteMilliseconds(-1) == 0)
            #expect(CompanionDetailedPerformance.finiteMilliseconds(.nan) == 0)
            #expect(CompanionDetailedPerformance.finiteMilliseconds(.infinity) == 0)
            #expect(CompanionDetailedPerformance.finiteMilliseconds(1.25) == 1_250)
            #expect(CompanionDetailedPerformance.finiteMilliseconds(1e12) == UInt64(UInt32.max))

            CompanionDetailedPerformance.connection(.connecting)
            CompanionDetailedPerformance.connection(.connected)
            CompanionDetailedPerformance.connection(.disconnected)
            CompanionDetailedPerformance.connection(.suspended)
            CompanionDetailedPerformance.connection(.reconnecting(attempt: 2, delaySeconds: 1.5))
            CompanionDetailedPerformance.connection(.retrying(attempt: 3, delaySeconds: 2.0, error: .unauthorized))
            CompanionDetailedPerformance.connection(.failed(.invalidEndpoint))

            let span = CompanionDetailedPerformance.begin()
            CompanionDetailedPerformance.refresh(.reconnect, .started)
            CompanionDetailedPerformance.refresh(.fullCatalog, .completed, delayMilliseconds: 250, since: span)

            var intervalRecord = AnnexPerformanceRecord()
            intervalRecord.screen = .chat
            CompanionDetailedPerformance.interval(intervalRecord)

            // Transport network records drain into takeCapture/flush alongside main-buffer records.
            let netScope = try #require(transport.beginNetwork(.catalog))
            transport.finishNetwork(netScope, phase: .completed, bytes: 128)
            #expect(CompanionDetailedPerformance.hasPendingRecords)

            let beforeOverflow = CompanionDetailedPerformance.testingRecords
            let networkPhases = beforeOverflow.compactMap { value -> AnnexDetailedPerformanceRecord.Phase? in
                if case .network(let n) = value.payload { return n.phase }
                return nil
            }
            #expect(networkPhases.contains(.started))
            #expect(networkPhases.contains(.completed))
            #expect(networkPhases.contains(.cancelled))
            #expect(networkPhases.contains(.scheduled))
            #expect(networkPhases.contains(.failed))
            #expect(beforeOverflow.contains { if case .refresh(let r) = $0.payload { r.reason == .fullCatalog && r.delayMilliseconds == 250 } else { false } })
            #expect(beforeOverflow.contains { if case .interval = $0.payload { true } else { false } })

            // Saturate main buffer (>224 records) so takeCapture emits an explicit .overflow record on flush.
            for _ in 0..<260 {
                CompanionDetailedPerformance.refresh(.safety, .completed)
            }
            await CompanionDetailedPerformance.flush(forceCoalesced: true)
            #expect(!CompanionDetailedPerformance.hasPendingRecords)
            let hasOverflowSegments = try await CompanionPerformance.detailedLog.hasStoredSegments()
            #expect(hasOverflowSegments)
        }
    }

    @Test func basePerformanceMetadataActivityRecoveryAndAppStallCap() async throws {
        try await withIsolatedLogs { interloper in
            let store = CompanionStore(service: CompanionPreviewService())
            defer { CompanionPerformance.visibleTarget = nil; store.stop() }
            let baseTarget = CompanionTarget(hostID: "meta-host", projectID: "meta-proj", agentID: "meta-agent")
            let providers: [(String?, Bool, Bool, AnnexPerformanceRecord.AgentKind, AnnexPerformanceRecord.Provider)] = [
                ("codex", true, false, .dispatcher, .codex),
                ("codex-cli", false, true, .quick, .codex),
                ("claude-code", false, false, .durable, .claude),
                ("copilot-cli", false, false, .durable, .copilot),
                ("gemini-cli", false, false, .durable, .gemini),
                ("antigravity-cli", false, false, .durable, .antigravity),
                ("custom-unknown", false, false, .durable, .unknown),
            ]
            for (orchestrator, isDispatcher, isQuick, expectedKind, expectedProvider) in providers {
                var agent = CompanionAgent(id: baseTarget, name: "A", subtitle: "", status: .idle)
                agent.isDispatcher = isDispatcher
                agent.isQuick = isQuick
                agent.orchestrator = orchestrator
                let meta = CompanionPerformance.metadata(agent: agent)
                #expect(meta.0 == expectedKind && meta.1 == expectedProvider)
            }

            // Cover notice and voiceCall branches in CompanionPerformance.state(items:).
            let stateSummary = CompanionPerformance.state(items: [
                .notice(id: "n1", text: "hello notice"),
            ])
            #expect(stateSummary.transcriptItems == 1 && stateSummary.transcriptBytes == "hello notice".utf8.count)

            await CompanionPerformance.recoverStorageIfNeeded()
            await CompanionPerformance.activate(true)
            await interloper.apply()

            // Exercise all synchronousActivity mappings, applied default branch, appRecord stall cap (>20), and hasActivity.
            let old = DispatchTime.now().uptimeNanoseconds - 150_000_000
            for act: AnnexPerformanceRecord.Activity in [.snapshotApply, .eventApply, .transcriptProjection, .layout, .unknown] {
                _ = CompanionPerformance.synchronousActivity(act, since: old)
            }
            CompanionPerformance.applied(.hosts([]), since: CompanionPerformance.begin())
            for _ in 0..<25 {
                CompanionPerformance.stall(milliseconds: 120)
            }
            #expect(CompanionPerformance.hasActivity)
            let drained = CompanionPerformance.drain(store: store, lowPower: false, thermal: 99)
            try #require(drained.count == 1)
            #expect(drained[0].stalls.count == 20 && drained[0].droppedStalls == 5 && drained[0].state.thermal == -1)

            // Counter cache evicts non-visible entries past 32 open targets, and pauseImmediately clears foreground.
            for index in 0..<35 {
                let t = CompanionTarget(hostID: "cap-host", projectID: "cap-proj", agentID: "a-\(index)")
                _ = await CompanionPerformance.open(t)
            }
            CompanionPerformance.pauseImmediately()
            #expect(!CompanionPerformance.foreground)
        }
    }

}
