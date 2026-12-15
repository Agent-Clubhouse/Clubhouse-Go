import Foundation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

@MainActor @Suite(.serialized) struct CompanionPerformanceTests {
    @Test func intervalCountsQuietLoopsAndBackgroundPausesWithoutContent() async throws {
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
        CompanionPerformance.visibleTarget = target
        CompanionPerformance.currentScreen = .chat
        defer { CompanionPerformance.visibleTarget = nil; store.stop() }
        for _ in 0..<7 { CompanionPerformance.redraw(.transcript, target: target) }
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
        let quiet = try #require(CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).first)
        #expect(quiet.redraws.allSatisfy { $0 == 0 } && quiet.events.allSatisfy { $0 == 0 })
        await CompanionPerformance.activate(false)
        CompanionPerformance.redraw(.chat, target: target)
        CompanionPerformance.incoming(target: target, kind: .textDelta)
        CompanionPerformance.stall(milliseconds: 300)
        #expect(CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).isEmpty)
        await CompanionPerformance.activate(true)
        let resumed = try #require(CompanionPerformance.drain(store: store, lowPower: false, thermal: 0).first)
        #expect(resumed.redraws.allSatisfy { $0 == 0 } && resumed.stalls.isEmpty && resumed.intervalMilliseconds < 500)
        await CompanionPerformance.activate(false)
    }

    @Test func streamingCounterBudgetOnAndOff() async {
        await CompanionPerformance.activate(true)
        let target = CompanionTarget(hostID: "benchmark-host", projectID: "benchmark-project", agentID: "benchmark-agent")
        let iterations = 20_000
        func sample(enabled: Bool) -> Double {
            CompanionPerformance.enabled = enabled
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<iterations {
                let started = CompanionPerformance.begin()
                CompanionPerformance.incoming(target: target, kind: .textDelta)
                CompanionPerformance.redraw(.transcript, target: target)
                CompanionPerformance.redraw(.card, target: target)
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
    }
}
