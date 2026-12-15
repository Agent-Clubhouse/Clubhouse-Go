import XCTest
import SwiftUI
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
        var msgEqCalls: [String: [Bool]] = [:]
        var transcriptEqCalls: [Bool] = []
        var settledSnapshots: [String] = []
        let oldBody = CompanionConversationBuildProbe.record
        let oldChrome = CompanionConversationBuildProbe.recordChrome
        let oldMessage = CompanionConversationBuildProbe.recordMessage
        CompanionConversationBuildProbe.record = { kind, target in
            if target == a { counts[kind == .body ? "parent" : "timeline", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordChrome = { kind, target in
            if target == a { counts[kind == .header ? "header" : "composer", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordMessage = { counts[$0, default: 0] += 1 }
        CompanionConversationBuildProbe.recordMessageEquatable = { id, eq in
            if id == "settled-0" || id == "a-stream" { msgEqCalls[id, default: []].append(eq) }
        }
        CompanionConversationBuildProbe.recordTranscriptEquatable = { target, eq in
            if target == a { transcriptEqCalls.append(eq) }
        }
        CompanionConversationBuildProbe.recordSettledSnapshot = { _, summary in
            settledSnapshots.append(summary)
        }
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionConversationBuildProbe.tracePrintChanges = false
            CompanionConversationBuildProbe.recordMessageEquatable = nil
            CompanionConversationBuildProbe.recordTranscriptEquatable = nil
            CompanionConversationBuildProbe.recordSettledSnapshot = nil
            CompanionConversationBuildProbe.record = oldBody
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordMessage = oldMessage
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
        counts = [:]
        for seq in 5_001...5_003 {
            store.apply(.textDelta(b, messageID: "b-stream", text: " x", sequence: seq))
            try await settle()
        }
        print("OBSERVATION_BODY_COUNTS phase=other-agent \(counts.sorted { $0.key < $1.key })")
        XCTAssertTrue(counts.isEmpty, "Another agent's stream must do zero transcript, composer, header or row body work: \(counts)")
        counts = [:]
        msgEqCalls = [:]
        transcriptEqCalls = []
        settledSnapshots = []
        CompanionConversationBuildProbe.tracePrintChanges = true
        store.apply(.textDelta(a, messageID: "a-stream", text: " text", sequence: 5_001))
        try await settle()
        print("OBSERVATION_BODY_COUNTS phase=own-delta \(counts.sorted { $0.key < $1.key })")
        print("DIAG_1149 phase=own-delta pid=\(ProcessInfo.processInfo.processIdentifier) transcriptEq=\(transcriptEqCalls) settled0Eq=\(msgEqCalls["settled-0"] ?? []) aStreamEq=\(msgEqCalls["a-stream"] ?? []) snapshots=\(settledSnapshots)")
        XCTAssertGreaterThan(counts["timeline", default: 0], 0, "The selected transcript's tail bookkeeping remains live")
        XCTAssertGreaterThan(counts["a-stream", default: 0], 0, "The changed row must render")
        for key in ["parent", "header", "composer"] + (0..<8).map({ "settled-\($0)" }) {
            XCTAssertEqual(counts[key, default: 0], 0, "A text chunk must not rebuild \(key)")
        }
        counts = [:]
        msgEqCalls = [:]
        transcriptEqCalls = []
        settledSnapshots = []
        store.apply(.upsert(a, .message(.init(id: "a-stream", role: .assistant,
            text: "Streaming text snapshot", isStreaming: true)), sequence: 5_002))
        try await settle()
        print("OBSERVATION_BODY_COUNTS phase=own-upsert \(counts.sorted { $0.key < $1.key })")
        print("DIAG_1149 phase=own-upsert pid=\(ProcessInfo.processInfo.processIdentifier) transcriptEq=\(transcriptEqCalls) settled0Eq=\(msgEqCalls["settled-0"] ?? []) aStreamEq=\(msgEqCalls["a-stream"] ?? []) snapshots=\(settledSnapshots)")
        XCTAssertGreaterThan(counts["a-stream", default: 0], 0, "Snapshot-style stream updates must still render")
        for key in ["parent", "header", "composer"] + (0..<8).map({ "settled-\($0)" }) {
            XCTAssertEqual(counts[key, default: 0], 0, "A text-only snapshot must not rebuild \(key)")
        }
    }
}
