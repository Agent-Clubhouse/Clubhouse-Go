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
        let oldBody = CompanionConversationBuildProbe.record
        let oldChrome = CompanionConversationBuildProbe.recordChrome
        let oldMessage = CompanionConversationBuildProbe.recordMessage
        let oldSettledSection = CompanionConversationBuildProbe.recordSettledSection
        CompanionConversationBuildProbe.record = { kind, target in
            if target == a { counts[kind == .body ? "parent" : "timeline", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordChrome = { kind, target in
            if target == a { counts[kind == .header ? "header" : "composer", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordMessage = { counts[$0, default: 0] += 1 }
        CompanionConversationBuildProbe.recordSettledSection = { target, _ in
            if target == a { counts["settled-section", default: 0] += 1 }
        }
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionConversationBuildProbe.record = oldBody
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordMessage = oldMessage
            CompanionConversationBuildProbe.recordSettledSection = oldSettledSection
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
        for key in ["parent", "timeline", "header", "composer", "settled-section", "a-stream", "settled-0"] {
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
        store.apply(.textDelta(a, messageID: "a-stream", text: " text", sequence: 5_001))
        try await settle()
        print("OBSERVATION_BODY_COUNTS phase=own-delta \(counts.sorted { $0.key < $1.key })")
        XCTAssertGreaterThan(counts["timeline", default: 0], 0, "The selected transcript's tail bookkeeping remains live")
        XCTAssertGreaterThan(counts["a-stream", default: 0], 0, "The changed row must render")
        for key in ["parent", "header", "composer", "settled-section"] + (0..<8).map({ "settled-\($0)" }) {
            XCTAssertEqual(counts[key, default: 0], 0, "A text chunk must not rebuild \(key)")
        }
        counts = [:]
        store.apply(.upsert(a, .message(.init(id: "a-stream", role: .assistant,
            text: "Streaming text snapshot", isStreaming: true)), sequence: 5_002))
        try await settle()
        print("OBSERVATION_BODY_COUNTS phase=own-upsert \(counts.sorted { $0.key < $1.key })")
        XCTAssertGreaterThan(counts["a-stream", default: 0], 0, "Snapshot-style stream updates must still render")
        for key in ["parent", "header", "composer", "settled-section"] + (0..<8).map({ "settled-\($0)" }) {
            XCTAssertEqual(counts[key, default: 0], 0, "A text-only snapshot must not rebuild \(key)")
        }
    }

    func testApprovalDetailsSurviveSectionBoundaryMove() async throws {
        let service = CompanionPreviewService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        let approval = CompanionApproval(id: "boundary-approval", toolName: "Bash", summary: "Completed command",
                                         title: "Review command", detail: "Details kept open while reading", resolution: .allowed, options: [])
        store.apply(.timeline(target, items: [.approval(approval)], sequence: 5_000, reset: true, sessionID: "boundary-review"))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        var disclosure: Binding<Bool>?
        var states: [Bool] = []
        let oldApprovalProbe = CompanionBoundaryExpansionProbe.recordApproval
        CompanionBoundaryExpansionProbe.recordApproval = { id, binding in
            if id == approval.id { disclosure = binding; states.append(binding.wrappedValue) }
        }
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionBoundaryExpansionProbe.recordApproval = oldApprovalProbe
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }
        func settle() async throws {
            var last = -1, quiet = 0
            for _ in 0..<150 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                if last == states.count { quiet += 1 } else { quiet = 0 }
                last = states.count
                if disclosure != nil && quiet >= 10 { return }
            }
            XCTFail("Approval did not mount and reach a quiet boundary")
        }
        try await settle()
        let binding = try XCTUnwrap(disclosure)
        binding.wrappedValue = true
        try await settle()
        XCTAssertTrue(try XCTUnwrap(disclosure).wrappedValue, "Positive control: details are open before the boundary moves")
        let before = CompanionTimelineWindow.splitSettledPrefix(CompanionTimelineEntry.entries(for: store.timelineRows(for: target)))
        XCTAssertEqual(before.tail.compactMap(\.approvalID), [approval.id])
        store.apply(.upsert(target, .message(.init(id: "boundary-stream", role: .assistant, text: "Next reply", isStreaming: true)), sequence: 5_001))
        try await settle()
        let after = CompanionTimelineWindow.splitSettledPrefix(CompanionTimelineEntry.entries(for: store.timelineRows(for: target)))
        XCTAssertEqual(after.settled.compactMap(\.approvalID), [approval.id])
        XCTAssertTrue(try XCTUnwrap(disclosure).wrappedValue, "Open approval details must survive moving from the idle tail to the settled prefix")
    }

    func testActivityAndToolGroupExpansionSurviveSectionBoundaryMove() async throws {
        let service = CompanionPreviewService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        let t1 = CompanionTool(id: "explore-1", name: "Read", summary: "A.swift", output: "contents A", state: .completed, kind: .read, location: "Sources/A.swift")
        let t2 = CompanionTool(id: "explore-2", name: "Read", summary: "B.swift", output: "contents B", state: .completed, kind: .read, location: "Sources/B.swift")
        store.apply(.timeline(target, items: [.tool(t1), .tool(t2)], sequence: 5_000, reset: true, sessionID: "boundary-tools"))

        // 1. Conversation transcript folds routine tools into `.activity(...)`: verify its expansion survives tail -> settled.
        let activityRowID = "activity:tool:\(t1.id)"
        let before = CompanionTimelineWindow.splitSettledPrefix(CompanionTimelineEntry.entries(for: store.timelineRows(for: target)))
        XCTAssertEqual(before.tail.map(\.rowID), [activityRowID])
        let activityExpansion = store.transcriptExpansion(for: target).state(key: activityRowID)
        activityExpansion.open = true

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        var groupExpanded: Binding<Bool>?
        var states: [Bool] = []
        let oldToolGroupProbe = CompanionBoundaryExpansionProbe.recordToolGroup
        CompanionBoundaryExpansionProbe.recordToolGroup = { firstID, binding in
            if firstID == t1.id { groupExpanded = binding; states.append(binding.wrappedValue) }
        }
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionBoundaryExpansionProbe.recordToolGroup = oldToolGroupProbe
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        store.apply(.upsert(target, .message(.init(id: "boundary-stream-2", role: .assistant, text: "Next reply", isStreaming: true)), sequence: 5_001))
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        let after = CompanionTimelineWindow.splitSettledPrefix(CompanionTimelineEntry.entries(for: store.timelineRows(for: target)))
        XCTAssertEqual(after.settled.map(\.rowID), [activityRowID])
        XCTAssertEqual(store.transcriptExpansion(for: target).state(key: activityRowID).open, true,
                       "Expanded activity card must survive moving from the idle tail to the settled prefix")

        // 2. Verify CompanionToolGroupCard itself preserves expansion across view recreation (section-boundary remount).
        window.rootViewController = UIHostingController(rootView: CompanionToolGroupCard(tools: [t1, t2], store: store, target: target).id("tail-ns"))
        for _ in 0..<100 where groupExpanded == nil {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        let binding = try XCTUnwrap(groupExpanded)
        binding.wrappedValue = true
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(try XCTUnwrap(groupExpanded).wrappedValue)

        groupExpanded = nil
        window.rootViewController = UIHostingController(rootView: CompanionToolGroupCard(tools: [t1, t2], store: store, target: target).id("settled-ns"))
        for _ in 0..<100 where groupExpanded == nil {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(try XCTUnwrap(groupExpanded).wrappedValue, "Expanded tool group card must survive view recreation across sections")
    }
}
