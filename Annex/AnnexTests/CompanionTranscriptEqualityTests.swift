import Testing
import SwiftUI
import UIKit
@testable import ClubhouseGo

/// Exercise the real paused transcript boundary; availability samples are the actual row constructor inputs,
/// not native button activation. Native archive activation and Show-in-chat are proved separately.
@MainActor @Suite(.serialized) struct CompanionTranscriptEqualityTests {
    private struct CatalogHost: View {
        let store: CompanionStore
        let target: CompanionTarget
        var body: some View {
            NavigationStack {
                if let agent = store.agent(for: target) {
                    CompanionConversationView(store: store, agent: agent, isVisible: true)
                }
            }
        }
    }

    @MainActor private struct Fixture {
        let store: CompanionStore
        let target: CompanionTarget
        let window: UIWindow
        init() async throws {
            let service = CompanionPreviewService(showsReadingScenario: true)
            store = CompanionStore(service: service)
            var events = service.events().makeAsyncIterator()
            store.apply(try #require(await events.next()))
            target = CompanionPreviewService.target
            _ = try #require(store.agent(for: target))
            await store.load(target)
            #expect(store.conversation(for: target).isLoaded)
            let bookmark = store.readingBookmark(for: target)
            bookmark.hasMounted = true
            bookmark.position = .init(followsLatest: false, entryID: "message:reading-160", distanceFromEntry: 0,
                                      shownEntries: 300)
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 800, height: 1000)
        }
        func mount() {
            window.rootViewController = UIHostingController(rootView: CatalogHost(store: store, target: target))
            window.makeKeyAndVisible()
        }
        func close() {
            CompanionTranscriptActionProbe.record = nil
            CompanionConversationBuildProbe.record = nil
            CompanionConversationBuildProbe.recordRenderReceipt = nil
            CompanionReadingOpeningProbe.didComputeSeed = nil
            window.isHidden = true
            window.rootViewController = nil
            store.shutdown()
        }
        func wait(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !condition(), ContinuousClock.now < deadline {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(condition(), "A bounded product-state wait must fail, never manufacture success")
        }
        func settle() async throws {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(250))
            window.layoutIfNeeded()
        }
        func capability(_ capability: CompanionCapabilities, allowed: Bool) throws {
            var hosts = store.hosts
            let h = try #require(hosts.firstIndex { $0.id == target.hostID })
            let p = try #require(hosts[h].projects.firstIndex { $0.id == target.projectID })
            let a = try #require(hosts[h].projects[p].agents.firstIndex { $0.id == target })
            if allowed { hosts[h].projects[p].agents[a].capabilities.formUnion(capability) }
            else { hosts[h].projects[p].agents[a].capabilities.subtract(capability) }
            store.apply(.hosts(hosts))
            #expect(store.agent(for: target)?.capabilities.contains(capability) == allowed)
        }
    }

    @Test func pausedApprovalRowAvailabilityTracksCatalogCapabilityWithoutRemount() async throws {
        try await capabilityChanges(.approve, itemID: "equality-approval", initialItem:
            .approval(.init(id: "equality-approval", toolName: "Edit", summary: "Real transcript availability proof"))) {
                .approval(canRespond: $0)
            }
    }

    @Test func pausedQueuedRowAvailabilityTracksCatalogCapabilityWithoutRemount() async throws {
        try await capabilityChanges(.removeQueued, itemID: "equality-queued", initialItem:
            .message(.init(id: "equality-queued", role: .user, text: "Queued availability proof", queueState: .queued))) {
                .queued(canRemove: $0, hasAction: $0)
            }
    }

    private func capabilityChanges(_ capability: CompanionCapabilities, itemID: String, initialItem: CompanionTimelineItem,
                                   expected: (Bool) -> CompanionTranscriptActionProbe.Availability) async throws {
        let f = try await Fixture()
        defer { f.close() }
        f.store.apply(.upsert(f.target, initialItem, sequence: nil))
        try f.capability(capability, allowed: false)
        #expect(f.store.canOperate(f.target) && !f.store.pendingCommands.contains(f.target))
        var availability: CompanionTranscriptActionProbe.Availability?
        var timeline = 0, seeds = 0
        CompanionTranscriptActionProbe.record = { target, observedID, value in
            if target == f.target && observedID == itemID { availability = value }
        }
        CompanionConversationBuildProbe.record = { kind, target in
            if target == f.target, case .timeline = kind { timeline += 1 }
        }
        CompanionReadingOpeningProbe.didComputeSeed = { if $0 == f.target { seeds += 1 } }
        f.mount()
        let bookmark = f.store.readingBookmark(for: f.target)
        try await f.wait { bookmark.viewport.restoration?.outcome == .arrived && availability == expected(false) }
        try await f.settle()
        #expect(!bookmark.position.followsLatest && seeds == 1)
        for allowed in [true, false] {
            let before = timeline
            try f.capability(capability, allowed: allowed)
            try await f.wait { availability == expected(allowed) }
            try await f.settle()
            #expect(availability == expected(allowed), "Actual row inputs must follow both grant and revocation")
            #expect(timeline - before == 1, "One catalog change must not duplicate the paused transcript projection")
            #expect(seeds == 1 && !bookmark.position.followsLatest, "Capability changes are not a mount or a Latest action")
        }
    }

    /// Since #1252 in-place streaming deltas feed the off-main parser worker directly via `liveConversationRevision`
    /// without waking `CompanionConversationTranscript.body` until the rendered snapshot receipt arrives, so each
    /// coalesced streaming batch projects the transcript once instead of twice. Includes a negative control proving
    /// that disabling the structural bypass reproduces the old 2-pass behavior.
    @Test func pausedStreamingProjectsOncePerBatchOnRenderReceiptWithNegativeControl() async throws {
        let f = try await Fixture()
        defer {
            f.store.setStructuralStreamingBypassDisabled(false, for: f.target)
            f.close()
        }
        var timeline = 0
        var receipts: [(timeline: Int, key: CompanionDeferredMarkdown.Input.Key?)] = []
        CompanionConversationBuildProbe.record = { kind, target in
            if target == f.target, case .timeline = kind { timeline += 1 }
        }
        CompanionConversationBuildProbe.recordRenderReceipt = { target, keys in
            if target == f.target { receipts.append((timeline, keys["message:reading-helper"])) }
        }
        func latest() throws -> CompanionDeferredMarkdown.Input.Key {
            let message = try #require(f.store.conversation(for: f.target).items.lazy.compactMap { item -> CompanionMessage? in
                if case .message(let message) = item, message.id == "reading-helper" { return message }
                return nil
            }.first)
            return .init(id: "message:reading-helper", source: message.streamRevision, streaming: message.isStreaming)
        }
        f.mount()
        let bookmark = f.store.readingBookmark(for: f.target)
        try await f.wait { bookmark.viewport.restoration?.outcome == .arrived }
        try await f.settle()
        for batch in 0..<10 {
            let before = timeline
            receipts.removeAll()
            for _ in 0..<10 { f.store.apply(.textDelta(f.target, messageID: "reading-helper", text: " streamed", sequence: nil)) }
            f.window.layoutIfNeeded()
            #expect(timeline - before == 0, "In-place streaming deltas must not run a pre-receipt transcript projection in batch \(batch)")
            let expected = try latest()
            try await f.wait { receipts.contains { $0.key == expected } }
            try await f.settle()
            #expect(receipts.count == 1 && receipts.first?.key == expected,
                    "One worker receipt renders the latest source of streamed batch \(batch)")
            #expect(receipts.first?.timeline == before, "The receipt arrives with zero prior source projection")
            #expect(timeline - before == 1, "Exactly one real observed transcript projection per streamed batch \(batch)")
            #expect(!bookmark.position.followsLatest)
        }

        // Negative control: disabling the structural bypass for this conversation state only
        // re-subscribes the transcript to raw `revision` and reproduces the legacy 2-pass behavior.
        f.store.setStructuralStreamingBypassDisabled(true, for: f.target)
        // Trigger one structural pass so the transcript registers observation on `revision`.
        try f.capability(.approve, allowed: false)
        try await f.settle()
        let beforeNeg = timeline
        receipts.removeAll()
        for _ in 0..<10 { f.store.apply(.textDelta(f.target, messageID: "reading-helper", text: " neg", sequence: nil)) }
        f.window.layoutIfNeeded()
        #expect(timeline - beforeNeg == 1, "Negative control must project immediately on source delta")
        let expectedNeg = try latest()
        try await f.wait { receipts.contains { $0.key == expectedNeg } }
        try await f.settle()
        #expect(timeline - beforeNeg == 2, "Negative control must reproduce the legacy 2-pass projection per batch")
    }

    @Test func toolToolGroupAndApprovalCardsImplementValueEquality() {
        let storeA = CompanionStore(service: CompanionPreviewService())
        let storeB = CompanionStore(service: CompanionPreviewService())
        defer { storeA.stop(); storeB.stop() }
        let targetA = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
        let targetB = CompanionTarget(hostID: "h", projectID: "p", agentID: "b")

        let tool1 = CompanionTool(id: "t1", name: "Read", summary: "App.swift", output: "ok", state: .completed)
        let tool2 = CompanionTool(id: "t1", name: "Read", summary: "App.swift", output: "changed", state: .completed)
        let exp1 = CompanionPartExpansion()
        let exp2 = CompanionPartExpansion()
        #expect(CompanionToolCard(tool: tool1, expansion: exp1) == CompanionToolCard(tool: tool1, expansion: exp1))
        #expect(CompanionToolCard(tool: tool1, expansion: exp1) != CompanionToolCard(tool: tool2, expansion: exp1))
        #expect(CompanionToolCard(tool: tool1, expansion: exp1) != CompanionToolCard(tool: tool1, expansion: exp2))

        #expect(CompanionToolGroupCard(tools: [tool1], store: storeA, target: targetA) ==
                CompanionToolGroupCard(tools: [tool1], store: storeA, target: targetA))
        #expect(CompanionToolGroupCard(tools: [tool1], store: storeA, target: targetA) !=
                CompanionToolGroupCard(tools: [tool2], store: storeA, target: targetA))
        #expect(CompanionToolGroupCard(tools: [tool1], store: storeA, target: targetA) !=
                CompanionToolGroupCard(tools: [tool1], store: storeB, target: targetA))
        #expect(CompanionToolGroupCard(tools: [tool1], store: storeA, target: targetA) !=
                CompanionToolGroupCard(tools: [tool1], store: storeA, target: targetB))

        let approval1 = CompanionApproval(id: "ap1", toolName: "Bash", summary: "swift test", title: "Run tests")
        let approval2 = CompanionApproval(id: "ap1", toolName: "Bash", summary: "swift test", title: "Run tests", resolution: .allowed)
        let srcA = CompanionApprovalCard.ActionSource(storeIdentity: ObjectIdentifier(storeA), target: targetA)
        let srcB = CompanionApprovalCard.ActionSource(storeIdentity: ObjectIdentifier(storeA), target: targetB)
        #expect(CompanionApprovalCard(approval: approval1, queuePosition: "1 of 2", canRespond: true,
                                      actionsArePinned: true, persistentApprovals: false, actionSource: srcA) { _ in } ==
                CompanionApprovalCard(approval: approval1, queuePosition: "1 of 2", canRespond: true,
                                      actionsArePinned: true, persistentApprovals: false, actionSource: srcA) { _ in })
        #expect(CompanionApprovalCard(approval: approval1, queuePosition: "1 of 2", canRespond: true,
                                      actionsArePinned: true, persistentApprovals: false, actionSource: srcA) { _ in } !=
                CompanionApprovalCard(approval: approval2, queuePosition: "1 of 2", canRespond: true,
                                      actionsArePinned: true, persistentApprovals: false, actionSource: srcA) { _ in })
        #expect(CompanionApprovalCard(approval: approval1, queuePosition: "1 of 2", canRespond: true,
                                      actionsArePinned: true, persistentApprovals: false, actionSource: srcA) { _ in } !=
                CompanionApprovalCard(approval: approval1, queuePosition: "1 of 2", canRespond: false,
                                      actionsArePinned: true, persistentApprovals: false, actionSource: srcA) { _ in })
        #expect(CompanionApprovalCard(approval: approval1, queuePosition: "1 of 2", canRespond: true,
                                      actionsArePinned: true, persistentApprovals: false, actionSource: srcA) { _ in } !=
                CompanionApprovalCard(approval: approval1, queuePosition: "1 of 2", canRespond: true,
                                      actionsArePinned: true, persistentApprovals: false, actionSource: srcB) { _ in })
        // Unkeyed ad-hoc approval cards conservatively never equate.
        #expect(CompanionApprovalCard(approval: approval1, queuePosition: nil, canRespond: true) { _ in } !=
                CompanionApprovalCard(approval: approval1, queuePosition: nil, canRespond: true) { _ in })
    }
}
