import XCTest
import SwiftUI
@testable import ClubhouseGo
import ClubhouseTransport

/// #1127: after opening an agent from the Dispatcher's "needs you" banner, the app lagged until you went back to the
/// Dispatcher. The open chat's transcript body read the Store's hosts (each row's send, retry and approval
/// availability, the rich-content hint and the header's recovery check), so every catalog update — another agent's
/// status or activity — rebuilt the whole transcript, about 110 ms of main-thread work for a 400-message chat.
/// Mounts the real root with the waiting agent's chat open and counts real transcript and row bodies.
@MainActor final class CompanionNeedsYouLagTests: XCTestCase {
    func testAnotherAgentsCatalogChangesDoNoTranscriptWorkInTheOpenChat() async throws {
        let waiting = CompanionPreviewService.target
        let service = NeedsYouLagService(waiting: waiting, messages: 40)
        let store = CompanionStore(service: service)
        var hosts = CompanionPreviewService.hosts(now: Date(), dispatcher: true)
        store.apply(.hosts(hosts))
        let suite = "NeedsYouLag.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let preferences = CompanionPreferences(defaults: defaults)
        // The chat the Dispatcher's banner opens is this same view; Home mounts it from the selection alone.
        preferences.lastTab = .home
        store.selection = waiting
        await store.load(waiting)
        var counts: [String: Int] = [:]
        let oldBody = CompanionConversationBuildProbe.record
        let oldMessage = CompanionConversationBuildProbe.recordMessage
        CompanionConversationBuildProbe.record = { kind, target in
            if target == waiting { counts[kind == .body ? "parent" : "timeline", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordMessage = { _ in counts["rows", default: 0] += 1 }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.rootViewController = UIHostingController(rootView: CompanionRootView(store: store, preferences: preferences, onPair: {}, onSettings: {}))
        window.makeKeyAndVisible()
        defer {
            CompanionConversationBuildProbe.record = oldBody
            CompanionConversationBuildProbe.recordMessage = oldMessage
            window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible()
            store.shutdown(); defaults.removePersistentDomain(forName: suite)
        }
        func settle() async throws {
            var last: [String: Int] = [:], quiet = 0
            for _ in 0..<250 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                if last == counts { quiet += 1 } else { quiet = 0 }
                last = counts
                if quiet >= 20 { return }
            }
            XCTFail("The mounted root never reached a quiet rendering boundary")
        }
        try await settle()
        XCTAssertGreaterThan(counts["timeline", default: 0], 0, "The waiting agent's transcript must be mounted")
        XCTAssertGreaterThan(counts["rows", default: 0], 0, "Its rows must be mounted")

        let cedar = CompanionTarget(hostID: waiting.hostID, projectID: "clubhouse", agentID: "cedar")
        func changeCedar(_ update: Int) {
            for p in hosts[0].projects.indices {
                for a in hosts[0].projects[p].agents.indices where hosts[0].projects[p].agents[a].id == cedar {
                    hosts[0].projects[p].agents[a].status = update.isMultiple(of: 2) ? .idle : .working
                    hosts[0].projects[p].agents[a].lastActivity = Date().addingTimeInterval(Double(update))
                }
            }
        }
        XCTAssertTrue(hosts[0].projects.contains { $0.agents.contains { $0.id == cedar } }, "The fixture must list Cedar")
        counts = [:]
        for update in 0..<4 {
            changeCedar(update)
            store.apply(.hosts(hosts))
            try await settle()
        }
        print("NEEDS_YOU_LAG_COUNTS phase=other-agent \(counts.sorted { $0.key < $1.key })")
        XCTAssertEqual(counts["timeline", default: 0], 0, "Another agent's status or activity must not rebuild the open transcript")
        XCTAssertEqual(counts["rows", default: 0], 0, "Another agent's status or activity must not rebuild the open chat's rows")

        // What the rows do show from hosts still reaches them: this desktop turning rich content on re-renders.
        counts = [:]
        hosts[0].richContentAvailable = !(hosts[0].richContentAvailable ?? false)
        store.apply(.hosts(hosts))
        try await settle()
        print("NEEDS_YOU_LAG_COUNTS phase=own-host \(counts.sorted { $0.key < $1.key })")
        XCTAssertGreaterThan(counts["timeline", default: 0], 0, "A change the rows show must still rebuild the transcript")
    }
}

@MainActor final class NeedsYouLagService: CompanionService {
    let waiting: CompanionTarget
    let messages: Int
    private(set) var historyReads = 0
    init(waiting: CompanionTarget, messages: Int) { self.waiting = waiting; self.messages = messages }
    nonisolated deinit {}
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { _ in } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        historyReads += 1
        guard target == waiting else {
            return .init(items: [.message(.init(id: "d1", role: .assistant, text: "River needs you for a permission.", timestamp: Date()))], lastSequence: 1, sessionID: "d")
        }
        let start = Date().addingTimeInterval(-Double(messages) * 30)
        let items: [CompanionTimelineItem] = (0..<messages).map { index in
            let text = index.isMultiple(of: 2)
                ? "Please look at step \(index) of the reconnect flow and tell me what changed."
                : "Step \(index): the **reconnect** path now reads `capabilities` once.\n\n- It keeps the socket.\n- It retries after `\(index % 7)` s.\n\n```swift\nlet value = try await transport.read(.capabilities)\n```"
            return .message(.init(id: "m\(index)", role: index.isMultiple(of: 2) ? .user : .assistant, text: text,
                                   timestamp: start.addingTimeInterval(Double(index) * 30)))
        }
        return .init(items: items, lastSequence: messages, sessionID: "river")
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func reconnect(hostID: String) async {}
}

