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

}
