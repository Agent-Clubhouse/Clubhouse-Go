import XCTest
import SwiftUI
import Observation
@testable import ClubhouseGo

/// Count real mounted bodies rather than timing the scheduler or substituting a miniature view.
@MainActor final class CompanionConversationObservationTests: XCTestCase {
    func testOtherAgentChunksDoNoVisibleChatWorkAndOwnTextKeepsChromeAndSettledRowsQuiet() async throws {
        let service = CompanionPreviewService(showsDispatcher: true)
        let store = CompanionStore(service: service)
        let a = CompanionPreviewService.dispatcherTarget
        var hosts = CompanionPreviewService.hosts(now: .now, dispatcher: true)
        for index in hosts.indices where hosts[index].dispatcher?.agent?.id == a {
            hosts[index].dispatcher?.agent?.status = .working
            hosts[index].dispatcher?.agent?.turnStartedAt = nil
        }
        store.apply(.hosts(hosts))
        let b = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id != a }?.id)
        await store.load(a)
        let agent = try XCTUnwrap(store.agent(for: a))
        let settled: [CompanionTimelineItem] = (0..<8).map {
            .message(.init(id: "settled-\($0)", role: .assistant, text: "Settled **formatted** text."))
        }
        store.apply(.timeline(a, items: settled + [.message(.init(id: "a-stream", role: .assistant, text: "Streaming", isStreaming: true))],
                              sequence: 5_000, reset: true, sessionID: "observation"))
        store.apply(.upsert(b, .message(.init(id: "b-stream", role: .assistant, text: "Other", isStreaming: true)), sequence: 5_000))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        var counts: [String: Int] = [:]
        let oldBody = CompanionConversationBuildProbe.record
        let oldChrome = CompanionConversationBuildProbe.recordChrome
        let oldMessage = CompanionConversationBuildProbe.recordMessage
        let oldTrace = CompanionConversationBuildProbe.tracePendingDecisions
        CompanionConversationBuildProbe.tracePendingDecisions = false
        CompanionConversationBuildProbe.record = { kind, target in
            if target == a { counts[kind == .body ? "parent" : "timeline", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordChrome = { kind, target in
            if target == a {
                counts[kind == .header ? "header" : "composer", default: 0] += 1
                if CompanionConversationBuildProbe.tracePendingDecisions {
                    print("LATE_FOOTER t=\(ProcessInfo.processInfo.systemUptime) tag=observationChrome kind=\(kind)")
                }
            }
        }
        CompanionConversationBuildProbe.recordMessage = { counts[$0, default: 0] += 1 }
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionConversationBuildProbe.record = oldBody
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordMessage = oldMessage
            CompanionConversationBuildProbe.tracePendingDecisions = oldTrace
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
            store.stop()
        }
        func settle() async throws {
            var last: [String: Int] = [:], quiet = 0
            for _ in 0..<150 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                if last == counts { quiet += 1 } else { quiet = 0 }
                last = counts
                if quiet >= 20 { return }
            }
            XCTFail("Mounted fixture never reached a quiet rendering boundary")
        }
        try await settle()
        for key in ["parent", "timeline", "header", "composer", "a-stream", "settled-0"] {
            XCTAssertGreaterThan(counts[key, default: 0], 0, "The actual \(key) body must have mounted")
        }
        CompanionConversationBuildProbe.tracePendingDecisions = true
        withObservationTracking { _ = store.agentState(for: a).agent } onChange: {
            print("LATE_FOOTER t=\(ProcessInfo.processInfo.systemUptime) tag=observationSliceChanged slice=agent")
        }
        withObservationTracking { _ = store.hostMetadata(for: a) } onChange: {
            print("LATE_FOOTER t=\(ProcessInfo.processInfo.systemUptime) tag=observationSliceChanged slice=host")
        }
        withObservationTracking { _ = store.conversationDecisions(for: a) } onChange: {
            print("LATE_FOOTER t=\(ProcessInfo.processInfo.systemUptime) tag=observationSliceChanged slice=decisions")
        }
        print("LATE_FOOTER t=\(ProcessInfo.processInfo.systemUptime) tag=observationSettleDone")
        counts = [:]
        for seq in 5_001...5_003 {
            print("LATE_FOOTER t=\(ProcessInfo.processInfo.systemUptime) tag=otherDelta sequence=\(seq)")
            store.apply(.textDelta(b, messageID: "b-stream", text: " x", sequence: seq))
            try await settle()
        }
        print("OBSERVATION_BODY_COUNTS phase=other-agent \(counts.sorted { $0.key < $1.key })")
        XCTAssertTrue(counts.isEmpty, "Another agent's stream must do zero transcript, composer, header or row body work: \(counts)")
        counts = [:]
        store.apply(.textDelta(a, messageID: "a-stream", text: " text", sequence: 5_001))
        try await settle()
        print("OBSERVATION_BODY_COUNTS phase=own-delta \(counts.sorted { $0.key < $1.key })")
        XCTAssertGreaterThan(counts["timeline", default: 0], 0, "The selected transcript's tail bookkeeping remains live")
        XCTAssertGreaterThan(counts["a-stream", default: 0], 0, "The changed row must render")
        for key in ["parent", "header", "composer"] + (0..<8).map({ "settled-\($0)" }) {
            XCTAssertEqual(counts[key, default: 0], 0, "A text chunk must not rebuild \(key)")
        }
        counts = [:]
        store.apply(.upsert(a, .message(.init(id: "a-stream", role: .assistant,
            text: "Streaming text snapshot", isStreaming: true)), sequence: 5_002))
        try await settle()
        print("OBSERVATION_BODY_COUNTS phase=own-upsert \(counts.sorted { $0.key < $1.key })")
        XCTAssertGreaterThan(counts["a-stream", default: 0], 0, "Snapshot-style stream updates must still render")
        for key in ["parent", "header", "composer"] + (0..<8).map({ "settled-\($0)" }) {
            XCTAssertEqual(counts[key, default: 0], 0, "A text-only snapshot must not rebuild \(key)")
        }
    }
}
