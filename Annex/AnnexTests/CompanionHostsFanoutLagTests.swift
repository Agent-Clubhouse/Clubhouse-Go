import XCTest
import SwiftUI
import Observation
@testable import ClubhouseTransport
@testable import ClubhouseGo

/// Regression tests and simulator hitch measurements for monolithic `store.hosts` fanout into the open chat:
/// bystander `agent:status` ticks across ~84 other agents must cause zero chat/composer/timeline/header/footer
/// re-evaluations while changes to the open agent or its host still propagate immediately.
@MainActor final class CompanionHostsFanoutLagTests: XCTestCase {
    func test2dOpenAgentChatAndComposerDoNotRebuildOnBystanderStatusTicks() async throws {
        let fixture = try HostsFanoutFixture(itemCount: 550)
        defer { fixture.close() }
        await fixture.store.load(fixture.openAgent)

        var rootBodies = 0
        var convBodies = 0
        var timelineBodies = 0
        var contentPreviewsBodies = 0
        var composerBodies = 0
        var headerBodies = 0
        var pendingDecisionBodies = 0
        var grantFooterBodies = 0
        var approvalCardBodies = 0
        var streamedRows = 0
        var bannerRendered: [CompanionTarget] = []

        let oldRoot = CompanionConversationBuildProbe.recordRoot
        let oldRecord = CompanionConversationBuildProbe.record
        let oldChrome = CompanionConversationBuildProbe.recordChrome
        let oldPreviews = CompanionConversationBuildProbe.recordContentPreviews
        let oldApproval = CompanionConversationBuildProbe.recordApprovalCard
        let oldMessage = CompanionConversationBuildProbe.recordMessage
        let oldBanner = CompanionConversationBuildProbe.recordOtherAgentBanner
        CompanionConversationBuildProbe.recordRoot = { rootBodies += 1 }
        CompanionConversationBuildProbe.record = { kind, target in
            guard target == fixture.openAgent else { return }
            switch kind {
            case .body: convBodies += 1
            case .timeline: timelineBodies += 1
            }
        }
        CompanionConversationBuildProbe.recordChrome = { kind, target in
            guard target == fixture.openAgent else { return }
            switch kind {
            case .composer: composerBodies += 1
            case .header: headerBodies += 1
            case .pendingDecisions: pendingDecisionBodies += 1
            case .grantFooter: grantFooterBodies += 1
            }
        }
        CompanionConversationBuildProbe.recordContentPreviews = { target in
            if target == fixture.openAgent { contentPreviewsBodies += 1 }
        }
        CompanionConversationBuildProbe.recordApprovalCard = { _ in
            approvalCardBodies += 1
        }
        CompanionConversationBuildProbe.recordMessage = { id in
            if id == fixture.streamMessageID { streamedRows += 1 }
        }
        CompanionConversationBuildProbe.recordOtherAgentBanner = { target in
            bannerRendered.append(target)
        }
        defer {
            CompanionConversationBuildProbe.recordRoot = oldRoot
            CompanionConversationBuildProbe.record = oldRecord
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordContentPreviews = oldPreviews
            CompanionConversationBuildProbe.recordApprovalCard = oldApproval
            CompanionConversationBuildProbe.recordMessage = oldMessage
            CompanionConversationBuildProbe.recordOtherAgentBanner = oldBanner
        }

        let totalCount = {
            rootBodies + convBodies + composerBodies + timelineBodies + headerBodies
                + contentPreviewsBodies + pendingDecisionBodies + grantFooterBodies + approvalCardBodies
        }
        try await fixture.mountRootAndOpenAgent()
        try await fixture.wait { rootBodies > 0 && convBodies > 0 && composerBodies > 0 && timelineBodies > 0 && headerBodies > 0 && contentPreviewsBodies > 0 && pendingDecisionBodies > 0 }
        try await fixture.settle(counter: totalCount)

        // Negative control: observing monolithic `store.hosts` directly DOES fire on a bystander status tick.
        nonisolated(unsafe) var monolithicFired = false
        withObservationTracking {
            _ = fixture.store.hosts.count
        } onChange: {
            monolithicFired = true
        }
        fixture.tickBystander(step: 0)
        XCTAssertTrue(monolithicFired, "Negative control: monolithic store.hosts observation must fire on bystander status ticks")
        try await fixture.settle(counter: totalCount)

        rootBodies = 0
        convBodies = 0
        timelineBodies = 0
        contentPreviewsBodies = 0
        composerBodies = 0
        headerBodies = 0
        pendingDecisionBodies = 0
        grantFooterBodies = 0
        approvalCardBodies = 0

        let tickCount = 40
        for step in 1...tickCount {
            fixture.tickBystander(step: step)
            if step.isMultiple(of: 5) {
                try await fixture.turn()
            }
        }
        try await fixture.settle(counter: totalCount)

        print("HOSTS_FANOUT_2D ticks=\(tickCount) root=\(rootBodies) conv=\(convBodies) cp=\(contentPreviewsBodies) comp=\(composerBodies) tl=\(timelineBodies) hdr=\(headerBodies) pd=\(pendingDecisionBodies) gf=\(grantFooterBodies) appr=\(approvalCardBodies)")

        XCTAssertEqual(rootBodies, 0, "Bystander status ticks must not rebuild CompanionRootView")
        XCTAssertEqual(convBodies, 0, "Bystander status ticks must not rebuild CompanionConversationView")
        XCTAssertEqual(contentPreviewsBodies, 0, "Bystander status ticks must not rebuild CompanionContentPreviews")
        XCTAssertEqual(composerBodies, 0, "Bystander status ticks must not rebuild CompanionConversationComposer")
        XCTAssertEqual(timelineBodies, 0, "Bystander status ticks must not rebuild CompanionConversationTranscript")
        XCTAssertEqual(headerBodies, 0, "Bystander status ticks must not rebuild CompanionConversationHeader")
        XCTAssertEqual(pendingDecisionBodies, 0, "Bystander status ticks must not rebuild CompanionConversationPendingDecisions")
        XCTAssertEqual(grantFooterBodies, 0, "Bystander status ticks must not rebuild CompanionConversationGrantFooter")
        XCTAssertEqual(approvalCardBodies, 0, "Bystander status ticks must not rebuild CompanionApprovalCard")

        // Streaming chunks + tool upserts into the open agent must not rebuild root, conv, previews, composer, or decisions.
        streamedRows = 0
        for chunk in 1...40 {
            fixture.store.apply(.textDelta(fixture.openAgent, messageID: fixture.streamMessageID, text: " c\(chunk)", sequence: fixture.nextSequence()))
            if chunk.isMultiple(of: 10) {
                fixture.store.apply(.upsert(fixture.openAgent, .tool(.init(
                    id: "fanout-tool-\(chunk)",
                    name: "Bash",
                    summary: "Run check \(chunk)",
                    output: "ok \(chunk)",
                    state: .completed,
                    kind: .read
                )), sequence: fixture.nextSequence()))
                try await fixture.turn()
            }
        }
        try await fixture.wait { streamedRows > 0 }
        try await fixture.settle(counter: totalCount)

        print("HOSTS_FANOUT_2D_STREAM chunks=40 root=\(rootBodies) conv=\(convBodies) cp=\(contentPreviewsBodies) comp=\(composerBodies) pd=\(pendingDecisionBodies) gf=\(grantFooterBodies) appr=\(approvalCardBodies) streamedRows=\(streamedRows)")

        XCTAssertEqual(rootBodies, 0, "Streamed chunks and tools must not rebuild CompanionRootView")
        XCTAssertEqual(convBodies, 0, "Streamed chunks and tools must not rebuild CompanionConversationView")
        XCTAssertEqual(contentPreviewsBodies, 0, "Streamed chunks and non-file tools must not rebuild CompanionContentPreviews")
        XCTAssertEqual(composerBodies, 0, "Streamed chunks and tools must not rebuild CompanionConversationComposer")
        XCTAssertEqual(pendingDecisionBodies, 0, "Streamed chunks and tools must not rebuild CompanionConversationPendingDecisions")
        XCTAssertEqual(grantFooterBodies, 0, "Streamed chunks and tools must not rebuild CompanionConversationGrantFooter")
        XCTAssertEqual(approvalCardBodies, 0, "Streamed chunks and tools must not rebuild CompanionApprovalCard")
        XCTAssertGreaterThan(streamedRows, 0, "Positive control: streamed chunks must still render the active message")

        // Positive control 1: changing the open agent's own status must still update the open chat and composer.
        fixture.setOpenAgentStatus(.working)
        try await fixture.wait { convBodies > 0 && composerBodies > 0 }
        XCTAssertGreaterThan(convBodies, 0, "Open agent status change must update CompanionConversationView")
        XCTAssertGreaterThan(composerBodies, 0, "Open agent status change must update CompanionConversationComposer")
        try await fixture.settle { convBodies + composerBodies }

        // Positive control 2: changing the open agent's host connection must still update the open chat and composer.
        convBodies = 0
        composerBodies = 0
        fixture.setOpenHostConnection(.reconnecting)
        try await fixture.wait { convBodies > 0 && composerBodies > 0 }
        XCTAssertGreaterThan(convBodies, 0, "Own host connection change must update CompanionConversationView")
        XCTAssertGreaterThan(composerBodies, 0, "Own host connection change must update CompanionConversationComposer")
        fixture.setOpenHostConnection(.connected)
        try await fixture.settle { convBodies + composerBodies }

        // Positive control 3: another agent entering needsYou must render otherAgentBanner without rebuilding
        // CompanionConversationView.body unnecessarily, and subsequent bystander ticks must keep rebuilds at 0.
        let waitingBystander = fixture.hosts[1].projects[1].agents[1].id
        convBodies = 0
        rootBodies = 0
        bannerRendered.removeAll()
        fixture.setBystanderNeedsYou(true)
        try await fixture.wait { bannerRendered.contains(waitingBystander) }
        XCTAssertTrue(bannerRendered.contains(waitingBystander),
                      "Another agent entering needsYou must render otherAgentBanner")
        XCTAssertEqual(fixture.store.needsYouBannerAgents.map(\.name), ["Agent 1-1-1"])
        try await fixture.settle(counter: totalCount)

        rootBodies = 0
        convBodies = 0
        contentPreviewsBodies = 0
        composerBodies = 0
        for step in 100..<110 {
            fixture.tickBystander(step: step)
            if step.isMultiple(of: 2) { try await fixture.turn() }
        }
        try await fixture.settle(counter: totalCount)
        XCTAssertEqual(rootBodies, 0, "Bystander activity ticks while another agent stays in approval must not rebuild root")
        XCTAssertEqual(convBodies, 0, "Bystander activity ticks while another agent stays in approval must not rebuild the chat")
        XCTAssertEqual(contentPreviewsBodies, 0, "Bystander activity ticks while another agent stays in approval must not rebuild previews")
        XCTAssertEqual(composerBodies, 0, "Bystander activity ticks while another agent stays in approval must not rebuild composer")
    }

    func test2dSimulatorHitchBenchmark550Items84BystanderStatusTicks() async throws {
        let fixture = try HostsFanoutFixture(itemCount: 550)
        defer { fixture.close() }
        await fixture.store.load(fixture.openAgent)

        var rootBodies = 0
        var convBodies = 0
        var timelineBodies = 0
        var contentPreviewsBodies = 0
        var composerBodies = 0
        var headerBodies = 0
        var pendingDecisionBodies = 0
        var grantFooterBodies = 0
        var approvalCardBodies = 0
        var streamedRows = 0

        let oldRoot = CompanionConversationBuildProbe.recordRoot
        let oldRecord = CompanionConversationBuildProbe.record
        let oldChrome = CompanionConversationBuildProbe.recordChrome
        let oldPreviews = CompanionConversationBuildProbe.recordContentPreviews
        let oldApproval = CompanionConversationBuildProbe.recordApprovalCard
        let oldMessage = CompanionConversationBuildProbe.recordMessage
        CompanionConversationBuildProbe.recordRoot = { rootBodies += 1 }
        CompanionConversationBuildProbe.record = { kind, target in
            guard target == fixture.openAgent else { return }
            if kind == .body { convBodies += 1 }
            else if kind == .timeline { timelineBodies += 1 }
        }
        CompanionConversationBuildProbe.recordChrome = { kind, target in
            guard target == fixture.openAgent else { return }
            switch kind {
            case .composer: composerBodies += 1
            case .header: headerBodies += 1
            case .pendingDecisions: pendingDecisionBodies += 1
            case .grantFooter: grantFooterBodies += 1
            }
        }
        CompanionConversationBuildProbe.recordContentPreviews = { target in
            if target == fixture.openAgent { contentPreviewsBodies += 1 }
        }
        CompanionConversationBuildProbe.recordApprovalCard = { _ in
            approvalCardBodies += 1
        }
        CompanionConversationBuildProbe.recordMessage = { id in
            if id == fixture.streamMessageID { streamedRows += 1 }
        }
        defer {
            CompanionConversationBuildProbe.recordRoot = oldRoot
            CompanionConversationBuildProbe.record = oldRecord
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordContentPreviews = oldPreviews
            CompanionConversationBuildProbe.recordApprovalCard = oldApproval
            CompanionConversationBuildProbe.recordMessage = oldMessage
        }

        try await fixture.mountRootAndOpenAgent()
        try await fixture.wait { rootBodies > 0 && convBodies > 0 && composerBodies > 0 && contentPreviewsBodies > 0 && streamedRows > 0 }
        try await fixture.settle { rootBodies + convBodies + composerBodies + timelineBodies + headerBodies + contentPreviewsBodies + pendingDecisionBodies + grantFooterBodies + approvalCardBodies + streamedRows }

        rootBodies = 0
        convBodies = 0
        timelineBodies = 0
        contentPreviewsBodies = 0
        composerBodies = 0
        headerBodies = 0
        pendingDecisionBodies = 0
        grantFooterBodies = 0
        approvalCardBodies = 0
        streamedRows = 0

        let sampler = FanoutHitchSampler()
        let wallStart = CACurrentMediaTime()
        sampler.start()

        // 16 rounds: each round emits 3 bystander status ticks (across 84 agents on 2 hosts) + 2 streaming deltas.
        for round in 0..<16 {
            let renderedBefore = streamedRows
            fixture.tickBystander(step: round * 3)
            fixture.tickBystander(step: round * 3 + 1)
            fixture.tickBystander(step: round * 3 + 2)
            fixture.store.apply(.textDelta(fixture.openAgent, messageID: fixture.streamMessageID, text: " tok\(round)a", sequence: fixture.nextSequence()))
            fixture.store.apply(.textDelta(fixture.openAgent, messageID: fixture.streamMessageID, text: " tok\(round)b", sequence: fixture.nextSequence()))
            try await fixture.wait { streamedRows > renderedBefore }
        }
        try await fixture.turn()
        let stats = sampler.stop()
        let wallMS = (CACurrentMediaTime() - wallStart) * 1_000

        print(String(format: "HOSTS_FANOUT_BENCH wallMS=%.1f hitchMS=%.1f maxGapMS=%.1f p95GapMS=%.1f dropped=%d root=%d conv=%d cp=%d comp=%d tl=%d hdr=%d pd=%d gf=%d appr=%d streamedRows=%d",
                     wallMS, stats.hitchMS, stats.maxGapMS, stats.p95GapMS, stats.droppedFrames,
                     rootBodies, convBodies, contentPreviewsBodies, composerBodies, timelineBodies, headerBodies, pendingDecisionBodies, grantFooterBodies, approvalCardBodies, streamedRows))
    }

    /// Real decode-and-apply workspace snapshot proof through `JSONDecoder` -> `CompanionLiveService` -> `CompanionStore` -> mounted `CompanionRootView`:
    /// - 10 unchanged decoded snapshots: `store.hosts` publishes (matching main) while all open-chat counters stay at 0
    /// - 10 bystander-change decoded snapshots: negative control (`store.hosts` fires) + all open-chat counters stay at 0
    /// - Positive controls: own agent status, name, capabilities, approval/permissions, and host connection update immediately.
    func test2dRealisticWorkspaceSnapshotsThroughLiveServiceDecodeAndApplyPath() async throws {
        let hostID = String(repeating: "cd:", count: 15) + "cd"
        let openTarget = CompanionTarget(hostID: hostID, projectID: "proj-0", agentID: "agent-0-0")
        let transport = WorkspaceSnapshotFixtureTransport(hostID: hostID)
        let live = CompanionLiveService()
        let store = CompanionStore(service: live)
        let suite = "companion-hosts-fanout-live-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let preferences = CompanionPreferences(defaults: defaults)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)

        var navigation: Binding<CompanionNavigation>?
        let oldNav = CompanionHomeBuildProbe.navigation
        CompanionHomeBuildProbe.navigation = { navigation = $0 }

        var rootBodies = 0
        var convBodies = 0
        var timelineBodies = 0
        var contentPreviewsBodies = 0
        var composerBodies = 0
        var headerBodies = 0
        var pendingDecisionBodies = 0
        var grantFooterBodies = 0
        var approvalCardBodies = 0
        var headerStateWrites = 0

        let oldRoot = CompanionConversationBuildProbe.recordRoot
        let oldRecord = CompanionConversationBuildProbe.record
        let oldChrome = CompanionConversationBuildProbe.recordChrome
        let oldPreviews = CompanionConversationBuildProbe.recordContentPreviews
        let oldApproval = CompanionConversationBuildProbe.recordApprovalCard
        let oldHeaderStateWrite = CompanionConversationBuildProbe.recordHeaderSideStateWrite

        CompanionConversationBuildProbe.recordRoot = { rootBodies += 1 }
        CompanionConversationBuildProbe.record = { kind, target in
            guard target == openTarget else { return }
            switch kind {
            case .body: convBodies += 1
            case .timeline: timelineBodies += 1
            }
        }
        CompanionConversationBuildProbe.recordChrome = { kind, target in
            guard target == openTarget else { return }
            switch kind {
            case .composer: composerBodies += 1
            case .header: headerBodies += 1
            case .pendingDecisions: pendingDecisionBodies += 1
            case .grantFooter: grantFooterBodies += 1
            }
        }
        CompanionConversationBuildProbe.recordContentPreviews = { target in
            if target == openTarget { contentPreviewsBodies += 1 }
        }
        CompanionConversationBuildProbe.recordApprovalCard = { _ in
            approvalCardBodies += 1
        }
        CompanionConversationBuildProbe.recordHeaderSideStateWrite = { target in
            if target == openTarget { headerStateWrites += 1 }
        }

        defer {
            CompanionHomeBuildProbe.navigation = oldNav
            CompanionConversationBuildProbe.recordRoot = oldRoot
            CompanionConversationBuildProbe.record = oldRecord
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordContentPreviews = oldPreviews
            CompanionConversationBuildProbe.recordApprovalCard = oldApproval
            CompanionConversationBuildProbe.recordHeaderSideStateWrite = oldHeaderStateWrite
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
            store.shutdown()
            live.remove(hostID: hostID)
            defaults.removePersistentDomain(forName: suite)
        }

        store.start()
        await live.register(.init(
            host: try TrustedAnnexHost(
                endpoint: AnnexEndpoint(host: "127.0.0.1", port: 7432),
                verifiedHostID: hostID,
                verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "cd", count: 32))
            ),
            alias: "Workstation",
            transport: transport
        ))

        // Deliver initial realistic 10-project x 3-agent workspace snapshot through real JSON decoding,
        // and wait until initial capabilities + catalog refresh from live.register has settled.
        try await transport.pushSnapshot(seq: 1, openName: "Open Worker", openStatus: "idle", bystanderStep: 0)
        try await waitFor(window: window) {
            store.agent(for: openTarget)?.name == "Open Worker"
                && store.agent(for: openTarget)?.subtitle == "Open worker task"
                && store.hostMetadata(for: openTarget)?.connection == .connected
                && store.hostMetadata(for: openTarget)?.hasLoadedCatalog == true
                && store.hostMetadata(for: openTarget)?.richContentAvailable == true
                && store.hostMetadata(for: openTarget)?.canStatFiles == true
        }
        await store.load(openTarget)
        try await waitFor(window: window) {
            store.agent(for: openTarget)?.capabilities.contains(.images) == true
        }
        // Re-deliver the same baseline snapshot once after register's initial refresh settles.
        try await transport.pushSnapshot(seq: 2, openName: "Open Worker", openStatus: "idle", bystanderStep: 0)
        try await Task.sleep(for: .milliseconds(80))

        window.rootViewController = UIHostingController(
            rootView: CompanionRootView(store: store, preferences: preferences, onPair: {}, onSettings: {})
                .companionTheme(.clubhouse)
                .environment(\.scenePhase, .active)
        )
        window.makeKeyAndVisible()
        try await waitFor(window: window) { navigation != nil }
        navigation?.wrappedValue.open(openTarget, hosts: store.hosts, projects: store.projectEntries)
        try await waitFor(window: window) {
            convBodies > 0 && composerBodies > 0 && contentPreviewsBodies > 0
                && headerBodies > 0 && timelineBodies > 0 && pendingDecisionBodies > 0
                && !Self.hasActiveTransition(in: window.rootViewController)
        }
        // CompanionToolbarIdentityCenter schedules a one-shot 0.6s post-transition follow-up sample
        // after a NavigationStack push finishes; let that one-time header settlement complete before
        // measuring steady-state workspace snapshots.
        try await Task.sleep(for: .milliseconds(700))
        try await settleCounter(window: window, requiredQuietFrames: 10) {
            rootBodies + convBodies + contentPreviewsBodies + composerBodies + timelineBodies + headerBodies + pendingDecisionBodies + grantFooterBodies
        }

        func resetCounters() {
            rootBodies = 0
            convBodies = 0
            timelineBodies = 0
            contentPreviewsBodies = 0
            composerBodies = 0
            headerBodies = 0
            pendingDecisionBodies = 0
            grantFooterBodies = 0
            approvalCardBodies = 0
            headerStateWrites = 0
        }

        // Phase 1: 10 UNCHANGED realistic workspace snapshots decoded & applied via CompanionLiveService.
        resetCounters()
        nonisolated(unsafe) var unchangedHostsInvalidations = 0
        withObservationTracking {
            _ = store.hosts.count
        } onChange: {
            unchangedHostsInvalidations += 1
        }
        for step in 1...10 {
            try await transport.pushSnapshot(seq: step + 2, openName: "Open Worker", openStatus: "idle", bystanderStep: 0)
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        try await settleCounter(window: window) {
            rootBodies + convBodies + contentPreviewsBodies + composerBodies + timelineBodies + headerBodies + pendingDecisionBodies + grantFooterBodies + approvalCardBodies
        }
        print("HOSTS_FANOUT_LIVE_UNCHANGED hostsInvalidations=\(unchangedHostsInvalidations) headerStateWrites=\(headerStateWrites) root=\(rootBodies) conv=\(convBodies) cp=\(contentPreviewsBodies) comp=\(composerBodies) tl=\(timelineBodies) hdr=\(headerBodies) pd=\(pendingDecisionBodies) gf=\(grantFooterBodies) appr=\(approvalCardBodies)")
        XCTAssertGreaterThan(unchangedHostsInvalidations, 0, "Negative control: receipt-only decoded snapshots publish store.hosts as on main")
        XCTAssertEqual(headerStateWrites, 0, "Snapshots must not trigger header-span state writes")
        XCTAssertEqual(convBodies, 0)
        XCTAssertEqual(contentPreviewsBodies, 0)
        XCTAssertEqual(composerBodies, 0)
        XCTAssertEqual(timelineBodies, 0)
        XCTAssertEqual(headerBodies, 0)
        XCTAssertEqual(pendingDecisionBodies, 0)
        XCTAssertEqual(grantFooterBodies, 0)
        XCTAssertEqual(approvalCardBodies, 0)

        // Phase 2: 10 BYSTANDER-CHANGE realistic workspace snapshots decoded & applied via CompanionLiveService.
        // Negative control proves store.hosts DOES fire on the decoded bystander snapshots while open chat stays at 0.
        resetCounters()
        nonisolated(unsafe) var bystanderHostsInvalidations = 0
        withObservationTracking {
            _ = store.hosts
        } onChange: {
            bystanderHostsInvalidations += 1
        }
        for step in 1...10 {
            try await transport.pushSnapshot(seq: 20 + step, openName: "Open Worker", openStatus: "idle", bystanderStep: step)
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
        }
        try await waitFor(window: window) {
            store.hosts.first?.projects[1].agents[1].subtitle == "Bystander step 10"
        }
        try await settleCounter(window: window) {
            rootBodies + convBodies + contentPreviewsBodies + composerBodies + timelineBodies + headerBodies + pendingDecisionBodies + grantFooterBodies + approvalCardBodies
        }
        print("HOSTS_FANOUT_LIVE_BYSTANDER hostsInvalidations=\(bystanderHostsInvalidations) headerStateWrites=\(headerStateWrites) root=\(rootBodies) conv=\(convBodies) cp=\(contentPreviewsBodies) comp=\(composerBodies) tl=\(timelineBodies) hdr=\(headerBodies) pd=\(pendingDecisionBodies) gf=\(grantFooterBodies) appr=\(approvalCardBodies)")
        XCTAssertGreaterThan(bystanderHostsInvalidations, 0, "Negative control: decoded bystander snapshots must update store.hosts")
        XCTAssertEqual(headerStateWrites, 0, "Bystander snapshots must not trigger header-span state writes")
        XCTAssertEqual(convBodies, 0)
        XCTAssertEqual(contentPreviewsBodies, 0)
        XCTAssertEqual(composerBodies, 0)
        XCTAssertEqual(timelineBodies, 0)
        XCTAssertEqual(headerBodies, 0)
        XCTAssertEqual(pendingDecisionBodies, 0)
        XCTAssertEqual(grantFooterBodies, 0)
        XCTAssertEqual(approvalCardBodies, 0)

        // Phase 3: Positive controls through the real decode+apply path — own-agent status, name, capabilities, approval, and host connection.
        // 3a. Own-agent status change via decoded chat:event (session_state: "running" -> .working)
        resetCounters()
        try await transport.pushStatusChange(agentID: openTarget.agentID, seq: 9, hostSeq: 40, state: "running")
        try await waitFor(window: window) { store.agent(for: openTarget)?.status == .working && (convBodies > 0 || headerBodies > 0) }
        XCTAssertEqual(store.agent(for: openTarget)?.status, .working)
        XCTAssertGreaterThan(convBodies + headerBodies, 0, "Own-agent status change must update open chat")

        // 3b. Own-agent name change via decoded workspace snapshot
        resetCounters()
        try await transport.pushSnapshot(seq: 41, openName: "Renamed Worker", openStatus: "running", bystanderStep: 10)
        try await waitFor(window: window) { store.agent(for: openTarget)?.name == "Renamed Worker" && (convBodies > 0 || headerBodies > 0) }
        XCTAssertEqual(store.agent(for: openTarget)?.name, "Renamed Worker")
        XCTAssertGreaterThan(convBodies + headerBodies, 0, "Own-agent rename in decoded snapshot must update open chat")

        // 3c. Own-agent approval / permission request via decoded chat:event
        resetCounters()
        try await transport.pushPermissionRequest(agentID: openTarget.agentID, seq: 10, hostSeq: 42)
        try await waitFor(window: window) { pendingDecisionBodies > 0 && approvalCardBodies > 0 }
        XCTAssertGreaterThan(pendingDecisionBodies, 0, "Decoded permission_request must update pending decisions tray")
        XCTAssertGreaterThan(approvalCardBodies, 0, "Decoded permission_request must render approval card")

        // 3d. Own-agent capability change via decoded chat:event (session_info)
        resetCounters()
        try await transport.pushCapabilities(agentID: openTarget.agentID, seq: 11, hostSeq: 43, imagesEnabled: false)
        try await waitFor(window: window) {
            store.agent(for: openTarget)?.capabilities.contains(.images) == false && composerBodies > 0
        }
        XCTAssertGreaterThan(composerBodies, 0, "Decoded capability change must update composer")

        // 3e. Own-host connection loss
        resetCounters()
        await transport.disconnect()
        try await waitFor(window: window) {
            store.hostMetadata(for: openTarget)?.connection == .offline && composerBodies > 0
        }
        XCTAssertGreaterThan(composerBodies, 0, "Host connection change must update open chat composer")
    }

    /// Home idle-sorting currency proof: a legacy project (no desktop `projectState.idle`) whose only agent's
    /// last activity crosses the idle threshold stays active until a receipt-only `.hosts` report arrives
    /// (negative control), then moves into the rendered `layout.idle` section when only `projectStateRevision`
    /// and `appUpdateRevision` rotate.
    func testHomeLegacyProjectMovesToIdleOnReceiptOnlyReportAfterCrossingThreshold() async throws {
        let suite = "home-idle-currency-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let preferences = CompanionPreferences(defaults: defaults, systemDeviceName: "Synthetic device")
        preferences.idleDays = 3
        preferences.projectSort = .recent

        let service = FanoutService()
        let store = CompanionStore(service: service)
        let hostID = "legacy-idle-host"
        let projectID = "legacy-proj"
        let agentTarget = CompanionTarget(hostID: hostID, projectID: projectID, agentID: "sleeper")
        let thresholdSeconds = Double(preferences.idleDays) * 86_400
        let lastActivity = Date().addingTimeInterval(-(thresholdSeconds - 2.0))

        var hosts = [
            CompanionHost(
                id: hostID,
                name: "Legacy Workstation",
                endpoint: "",
                connection: .connected,
                projects: [
                    CompanionProject(
                        id: projectID,
                        name: "Legacy Project",
                        agents: [
                            CompanionAgent(
                                id: agentTarget,
                                name: "Sleeper",
                                subtitle: "Resting",
                                status: .sleeping,
                                capabilities: [.chat],
                                lastActivity: lastActivity
                            )
                        ]
                    )
                ],
                hasLoadedCatalog: true
            )
        ]
        // Legacy desktop: no desktop-owned projectState so Home applies preferences.idleRule.isIdle(..., now: Date()).
        hosts[0].projectState = nil
        store.apply(.hosts(hosts))

        var latestLayout: CompanionHomeLayout?
        let oldProjection = CompanionHomeBuildProbe.projection
        CompanionHomeBuildProbe.projection = { layout in latestLayout = layout }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)

        defer {
            CompanionHomeBuildProbe.projection = oldProjection
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
            store.shutdown()
            defaults.removePersistentDomain(forName: suite)
        }

        window.rootViewController = UIHostingController(
            rootView: NavigationStack {
                CompanionHomeView(store: store, preferences: preferences, onPair: {}, onSettings: {}, onNewAgent: { _, _ in })
            }
            .companionTheme(.clubhouse)
            .environment(\.scenePhase, .active)
        )
        window.makeKeyAndVisible()

        try await waitFor(window: window) { latestLayout != nil }
        XCTAssertTrue(
            latestLayout?.projects.contains(where: { $0.entry.project.id == projectID }) == true,
            "Legacy project inside idle threshold must start in active projects"
        )
        XCTAssertTrue(latestLayout?.idle.isEmpty == true, "Legacy project inside idle threshold must not start idle")

        // Cross the idle threshold without sending any host report.
        while Date().timeIntervalSince(lastActivity) <= thresholdSeconds + 0.5 {
            try await Task.sleep(for: .milliseconds(100))
            window.layoutIfNeeded()
        }

        // Negative control: without a report, Home's rendered layout stays active (old state).
        for _ in 0..<8 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(
            latestLayout?.projects.contains(where: { $0.entry.project.id == projectID }) == true,
            "Negative control: without a .hosts report, Home must keep the previous active classification"
        )
        XCTAssertTrue(
            latestLayout?.idle.isEmpty == true,
            "Negative control: without a .hosts report, legacy project must not yet move to idle"
        )

        // Deliver a receipt-only report (only projectStateRevision and appUpdateRevision rotate).
        hosts[0].projectStateRevision = UUID()
        hosts[0].appUpdateRevision = UUID()
        store.apply(.hosts(hosts))

        try await waitFor(window: window) {
            latestLayout?.idle.contains(where: { $0.entry.project.id == projectID }) == true
        }
        XCTAssertTrue(
            latestLayout?.idle.contains(where: { $0.entry.project.id == projectID }) == true,
            "Receipt-only .hosts report after crossing threshold must move legacy project to idle"
        )
        XCTAssertFalse(
            latestLayout?.projects.contains(where: { $0.entry.project.id == projectID }) == true,
            "Legacy project must leave the active projects list once classified idle"
        )
    }

    /// Home "last seen" currency proof: a connected host that receives a receipt-only `.hosts` report at T1
    /// and goes offline at T2 renders `seen just now` (T2 - T1 < 30 s), whereas an identical side-by-side
    /// control Home that receives no report at T1 renders `seen 1m ago` (T2 - T0 >= 30 s, still using T0).
    func testHomeOfflineLastSeenUsesReceiptOnlyReportTimestampOverInitialMount() async throws {
        let suiteA = "home-last-seen-with-report-\(UUID().uuidString)"
        let suiteB = "home-last-seen-without-report-\(UUID().uuidString)"
        let defaultsA = try XCTUnwrap(UserDefaults(suiteName: suiteA))
        let defaultsB = try XCTUnwrap(UserDefaults(suiteName: suiteB))
        let preferencesA = CompanionPreferences(defaults: defaultsA, systemDeviceName: "Synthetic device A")
        let preferencesB = CompanionPreferences(defaults: defaultsB, systemDeviceName: "Synthetic device B")

        let serviceA = FanoutService()
        let serviceB = FanoutService()
        let storeWithReport = CompanionStore(service: serviceA)
        let storeWithoutReport = CompanionStore(service: serviceB)

        func makeLinkedHosts(onlineID: String, onlineName: String, offlineID: String, offlineName: String) -> [CompanionHost] {
            let projectID = "shared"
            let links = AnnexProjectLinks(projectLinks: [
                .init(
                    id: "link-\(onlineID)-\(offlineID)",
                    projects: [
                        .init(machine: onlineID, projectId: projectID),
                        .init(machine: offlineID, projectId: projectID)
                    ],
                    name: "Shared Project"
                )
            ])
            let onlineAgent = CompanionAgent(
                id: CompanionTarget(hostID: onlineID, projectID: projectID, agentID: "worker-online"),
                name: "Online Worker",
                subtitle: "Running",
                status: .working,
                capabilities: [.chat],
                lastActivity: Date()
            )
            let offlineAgent = CompanionAgent(
                id: CompanionTarget(hostID: offlineID, projectID: projectID, agentID: "worker-offline"),
                name: "Cached Worker",
                subtitle: "Idle",
                status: .idle,
                capabilities: [.chat],
                lastActivity: Date()
            )
            var onlineHost = CompanionHost(
                id: onlineID,
                name: onlineName,
                endpoint: "",
                connection: .connected,
                projects: [CompanionProject(id: projectID, name: "Shared Project", agents: [onlineAgent])],
                hasLoadedCatalog: true
            )
            onlineHost.canLinkProjects = true
            onlineHost.projectLinks = links

            var offlineHost = CompanionHost(
                id: offlineID,
                name: offlineName,
                endpoint: "",
                connection: .connected,
                projects: [CompanionProject(id: projectID, name: "Shared Project", agents: [offlineAgent])],
                hasLoadedCatalog: true
            )
            offlineHost.canLinkProjects = true
            offlineHost.projectLinks = links

            return [onlineHost, offlineHost]
        }

        var hostsWithReport = makeLinkedHosts(
            onlineID: "online-a", onlineName: "Online A",
            offlineID: "offline-a", offlineName: "Workstation A"
        )
        var hostsWithoutReport = makeLinkedHosts(
            onlineID: "online-b", onlineName: "Online B",
            offlineID: "offline-b", offlineName: "Workstation B"
        )
        storeWithReport.apply(.hosts(hostsWithReport))
        storeWithoutReport.apply(.hosts(hostsWithoutReport))

        var sawLayoutA = false
        var sawLayoutB = false
        let oldProjection = CompanionHomeBuildProbe.projection
        CompanionHomeBuildProbe.projection = { layout in
            if layout.projects.contains(where: { $0.entry.members.contains(where: { $0.host.id == "offline-a" }) }) {
                sawLayoutA = true
            }
            if layout.projects.contains(where: { $0.entry.members.contains(where: { $0.host.id == "offline-b" }) }) {
                sawLayoutB = true
            }
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let windowA = UIWindow(windowScene: scene)
        windowA.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let windowB = UIWindow(windowScene: scene)
        windowB.frame = CGRect(x: 0, y: 0, width: 393, height: 852)

        defer {
            CompanionHomeBuildProbe.projection = oldProjection
            windowA.isHidden = true
            windowA.rootViewController = nil
            windowB.isHidden = true
            windowB.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
            storeWithReport.shutdown()
            storeWithoutReport.shutdown()
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        // Give each Home its own full-height window so neither lazy List is clipped below the fold.
        windowA.rootViewController = UIHostingController(
            rootView: NavigationStack {
                CompanionHomeView(store: storeWithReport, preferences: preferencesA, onPair: {}, onSettings: {}, onNewAgent: { _, _ in })
            }
            .companionTheme(.clubhouse)
            .environment(\.scenePhase, .active)
        )
        windowB.rootViewController = UIHostingController(
            rootView: NavigationStack {
                CompanionHomeView(store: storeWithoutReport, preferences: preferencesB, onPair: {}, onSettings: {}, onNewAgent: { _, _ in })
            }
            .companionTheme(.clubhouse)
            .environment(\.scenePhase, .active)
        )
        windowB.isHidden = false
        windowA.makeKeyAndVisible()

        try await waitFor(window: windowA) {
            windowB.layoutIfNeeded()
            return sawLayoutA && sawLayoutB
        }
        try await Task.sleep(for: .milliseconds(200))
        windowA.layoutIfNeeded()
        windowB.layoutIfNeeded()

        // T0: both Homes recorded initial observedConnectedAt on mount.
        let t0 = ContinuousClock.now

        // T1 = T0 + 20 s: send a receipt-only report ONLY to storeWithReport; send nothing to storeWithoutReport.
        while t0.duration(to: .now) < .seconds(20) {
            try await Task.sleep(for: .milliseconds(250))
            windowA.layoutIfNeeded()
            windowB.layoutIfNeeded()
        }
        hostsWithReport[1].projectStateRevision = UUID()
        hostsWithReport[1].appUpdateRevision = UUID()
        storeWithReport.apply(.hosts(hostsWithReport))
        for _ in 0..<8 {
            windowA.layoutIfNeeded()
            windowB.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
        }

        // T2 = T0 + 35 s: T2 - T0 >= 35 s (>= 30 s -> "1m ago"), T2 - T1 <= 15 s (< 30 s -> "just now").
        while t0.duration(to: .now) < .seconds(35) {
            try await Task.sleep(for: .milliseconds(250))
            windowA.layoutIfNeeded()
            windowB.layoutIfNeeded()
        }
        hostsWithReport[1].connection = .offline
        hostsWithoutReport[1].connection = .offline
        storeWithReport.apply(.hosts(hostsWithReport))
        storeWithoutReport.apply(.hosts(hostsWithoutReport))

        let idWithReport = "project-machine-offline-a-shared"
        let idWithoutReport = "project-machine-offline-b-shared"

        windowA.makeKeyAndVisible()
        try await waitForRow(identifier: idWithReport, in: windowA)
        let labelWithReport = Self.renderedLabel(forIdentifier: idWithReport, in: windowA)
        if labelWithReport == nil {
            print("HOME_LAST_SEEN_DIAG window=A visibleIDs=\(Self.visibleIdentifiers(in: windowA)) visibleTexts=\(Self.visibleTexts(in: windowA))")
        }
        let resolvedWithReport = try XCTUnwrap(labelWithReport, "Expected rendered offline row \(idWithReport) in windowA")

        windowB.makeKeyAndVisible()
        try await waitForRow(identifier: idWithoutReport, in: windowB)
        let labelWithoutReport = Self.renderedLabel(forIdentifier: idWithoutReport, in: windowB)
        if labelWithoutReport == nil {
            print("HOME_LAST_SEEN_DIAG window=B visibleIDs=\(Self.visibleIdentifiers(in: windowB)) visibleTexts=\(Self.visibleTexts(in: windowB))")
        }
        let resolvedWithoutReport = try XCTUnwrap(labelWithoutReport, "Expected rendered offline row \(idWithoutReport) in windowB")

        print("HOME_LAST_SEEN withReport=\"\(resolvedWithReport)\" withoutReport=\"\(resolvedWithoutReport)\"")

        XCTAssertTrue(
            resolvedWithReport.contains("Workstation A offline, seen just now"),
            "Receipt-only report at T1 must advance last-seen to T1 (expected 'seen just now', got '\(resolvedWithReport)')"
        )
        XCTAssertTrue(
            resolvedWithoutReport.contains("Workstation B offline, seen 1m ago"),
            "Negative control: without a report at T1, last-seen must stay at T0 (expected 'seen 1m ago', got '\(resolvedWithoutReport)')"
        )
    }

    private func waitForRow(identifier: String, in window: UIWindow, timeout: Duration = .seconds(10)) async throws {
        let deadline = ContinuousClock.now + timeout
        var scrolled = false
        while Self.renderedLabel(forIdentifier: identifier, in: window) == nil {
            if ContinuousClock.now >= deadline {
                print("HOME_LAST_SEEN_TIMEOUT id=\(identifier) visibleIDs=\(Self.visibleIdentifiers(in: window)) visibleTexts=\(Self.visibleTexts(in: window))")
                XCTFail("Row \(identifier) not rendered within \(timeout)")
                return
            }
            window.layoutIfNeeded()
            if !scrolled {
                Self.scrollListsToBottom(in: window)
                scrolled = true
            }
            try await Task.sleep(for: .milliseconds(32))
        }
    }

    private static func scrollListsToBottom(in root: UIView) {
        func visit(_ view: UIView) {
            if let scroll = view as? UIScrollView {
                let bottomY = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                if bottomY > scroll.contentOffset.y + 1 {
                    scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: bottomY), animated: false)
                    scroll.layoutIfNeeded()
                }
            }
            for child in view.subviews { visit(child) }
        }
        visit(root)
    }

    private static func visibleIdentifiers(in root: UIView) -> [String] {
        var ids: [String] = []
        var visited: Set<ObjectIdentifier> = []
        func visit(_ element: NSObject) {
            guard visited.insert(ObjectIdentifier(element)).inserted else { return }
            if let id = accessibilityIdentifier(of: element), !id.isEmpty { ids.append(id) }
            if let view = element as? UIView {
                for child in view.subviews { visit(child) }
            }
            if let children = element.accessibilityElements as? [NSObject] {
                for child in children { visit(child) }
            } else {
                let count = element.accessibilityElementCount()
                if count != NSNotFound && count > 0 {
                    for index in 0..<count {
                        if let child = element.accessibilityElement(at: index) as? NSObject { visit(child) }
                    }
                }
            }
        }
        visit(root)
        return ids
    }

    private static func visibleTexts(in root: UIView) -> [String] {
        var texts: [String] = []
        var visited: Set<ObjectIdentifier> = []
        func visit(_ element: NSObject) {
            guard visited.insert(ObjectIdentifier(element)).inserted else { return }
            if let label = element.accessibilityLabel, !label.isEmpty { texts.append(label) }
            else if let uiLabel = element as? UILabel, let text = uiLabel.text, !text.isEmpty { texts.append(text) }
            if let view = element as? UIView {
                for child in view.subviews { visit(child) }
            }
            if let children = element.accessibilityElements as? [NSObject] {
                for child in children { visit(child) }
            } else {
                let count = element.accessibilityElementCount()
                if count != NSNotFound && count > 0 {
                    for index in 0..<count {
                        if let child = element.accessibilityElement(at: index) as? NSObject { visit(child) }
                    }
                }
            }
        }
        visit(root)
        return texts
    }

    private static func accessibilityIdentifier(of element: NSObject) -> String? {
        if let identifiable = element as? UIAccessibilityIdentification {
            return identifiable.accessibilityIdentifier
        }
        let sel = NSSelectorFromString("accessibilityIdentifier")
        if element.responds(to: sel), let value = element.perform(sel)?.takeUnretainedValue() as? String {
            return value
        }
        return nil
    }

    private static func renderedLabel(forIdentifier identifier: String, in root: UIView) -> String? {
        func text(of element: NSObject) -> String? {
            if let label = element.accessibilityLabel, !label.isEmpty { return label }
            if let uiLabel = element as? UILabel, let text = uiLabel.text, !text.isEmpty { return text }
            if let view = element as? UIView {
                for subview in view.subviews {
                    if let found = text(of: subview) { return found }
                }
            }
            if let children = element.accessibilityElements as? [NSObject] {
                for child in children {
                    if let found = text(of: child) { return found }
                }
            } else {
                let count = element.accessibilityElementCount()
                if count != NSNotFound && count > 0 {
                    for index in 0..<count {
                        if let child = element.accessibilityElement(at: index) as? NSObject,
                           let found = text(of: child) {
                            return found
                        }
                    }
                }
            }
            return nil
        }

        var visited: Set<ObjectIdentifier> = []
        func search(_ element: NSObject) -> String? {
            guard visited.insert(ObjectIdentifier(element)).inserted else { return nil }
            if accessibilityIdentifier(of: element) == identifier {
                return text(of: element)
            }
            if let view = element as? UIView {
                for child in view.subviews {
                    if let found = search(child) { return found }
                }
            }
            if let children = element.accessibilityElements as? [NSObject] {
                for child in children {
                    if let found = search(child) { return found }
                }
            } else {
                let count = element.accessibilityElementCount()
                if count != NSNotFound && count > 0 {
                    for index in 0..<count {
                        if let child = element.accessibilityElement(at: index) as? NSObject,
                           let found = search(child) {
                            return found
                        }
                    }
                }
            }
            return nil
        }

        return search(root)
    }

    private static func hasActiveTransition(in controller: UIViewController?) -> Bool {
        guard let controller else { return false }
        if controller.transitionCoordinator != nil { return true }
        if let presented = controller.presentedViewController, hasActiveTransition(in: presented) { return true }
        return controller.children.contains { hasActiveTransition(in: $0) }
    }

    private func waitFor(window: UIWindow, timeout: Duration = .seconds(10), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Condition not met within \(timeout)")
                return
            }
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
        }
    }

    private func settleCounter(window: UIWindow, requiredQuietFrames: Int = 8, counter: () -> Int) async throws {
        var last = counter(), quiet = 0
        for _ in 0..<180 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
            let current = counter()
            if current == last { quiet += 1 } else { quiet = 0; last = current }
            if quiet >= requiredQuietFrames { return }
        }
    }
}

private actor WorkspaceSnapshotFixtureTransport: AnnexTransporting {
    private let hostID: String
    private var continuation: AsyncThrowingStream<AnnexTransportEvent, Error>.Continuation?
    private let decoder = JSONDecoder()

    init(hostID: String) {
        self.hostID = hostID
    }

    func events() -> AsyncThrowingStream<AnnexTransportEvent, Error> {
        let pair = AsyncThrowingStream<AnnexTransportEvent, Error>.makeStream()
        continuation = pair.continuation
        return pair.stream
    }

    func connect() {
        continuation?.yield(.connection(.connected))
    }

    func disconnect() {
        continuation?.yield(.connection(.disconnected))
    }

    func pushSnapshot(seq: Int, openName: String, openStatus: String, bystanderStep: Int) throws {
        var projects: [[String: Any]] = []
        var agentsByProject: [String: [[String: Any]]] = [:]
        for p in 0..<10 {
            let projectID = "proj-\(p)"
            projects.append(["id": projectID, "name": "Project \(p)"])
            var agents: [[String: Any]] = []
            for a in 0..<3 {
                let agentID = "agent-\(p)-\(a)"
                let isOpen = (p == 0 && a == 0)
                let isChangingBystander = !isOpen && bystanderStep > 0 && ((p == 1 && a == 1) || (p + a) % 3 == bystanderStep % 3)
                let status: String
                let mission: String
                if isOpen {
                    status = openStatus
                    mission = "Open worker task"
                } else if isChangingBystander {
                    status = bystanderStep.isMultiple(of: 2) ? "idle" : "running"
                    mission = "Bystander step \(bystanderStep)"
                } else {
                    status = "idle"
                    mission = "Idle agent \(p)-\(a)"
                }
                agents.append([
                    "id": agentID,
                    "name": isOpen ? openName : "Agent \(p)-\(a)",
                    "kind": "durable",
                    "status": status,
                    "mission": mission,
                    "lastActivityAt": isChangingBystander ? "2026-12-15T00:00:\(String(format: "%02d", bystanderStep % 60))Z" : "2026-12-15T00:00:00Z"
                ])
            }
            agentsByProject[projectID] = agents
        }
        let envelopeDict: [String: Any] = [
            "type": "snapshot",
            "epoch": "epoch-1",
            "lastSeq": seq,
            "payload": [
                "lastSeq": seq,
                "projects": projects,
                "agents": agentsByProject,
                "quickAgents": [:] as [String: Any]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: envelopeDict)
        let envelope = try decoder.decode(AnnexEnvelope.self, from: data)
        continuation?.yield(.message(envelope))
    }

    func pushStatusChange(agentID: String, seq: Int, hostSeq: Int, state: String) throws {
        let envelopeDict: [String: Any] = [
            "type": "chat:event",
            "epoch": "epoch-1",
            "seq": hostSeq,
            "payload": [
                "agentId": agentID,
                "event": [
                    "sessionId": "live-session",
                    "seq": seq,
                    "type": "session_state",
                    "data": ["state": state]
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: envelopeDict)
        let envelope = try decoder.decode(AnnexEnvelope.self, from: data)
        continuation?.yield(.message(envelope))
    }

    func pushPermissionRequest(agentID: String, seq: Int, hostSeq: Int) throws {
        let envelopeDict: [String: Any] = [
            "type": "chat:event",
            "epoch": "epoch-1",
            "seq": hostSeq,
            "payload": [
                "agentId": agentID,
                "event": [
                    "sessionId": "live-session",
                    "seq": seq,
                    "type": "permission_request",
                    "data": [
                        "requestId": "req-live-1",
                        "toolName": "Bash",
                        "description": "Run swift test",
                        "options": [
                            ["optionId": "allow_once", "label": "Allow once", "kind": "allow_once"],
                            ["optionId": "reject_once", "label": "Deny", "kind": "reject_once"]
                        ]
                    ]
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: envelopeDict)
        let envelope = try decoder.decode(AnnexEnvelope.self, from: data)
        continuation?.yield(.message(envelope))
    }

    func pushCapabilities(agentID: String, seq: Int, hostSeq: Int, imagesEnabled: Bool) throws {
        let envelopeDict: [String: Any] = [
            "type": "chat:event",
            "epoch": "epoch-1",
            "seq": hostSeq,
            "payload": [
                "agentId": agentID,
                "event": [
                    "sessionId": "live-session",
                    "seq": seq,
                    "type": "session_info",
                    "data": [
                        "capabilities": [
                            "images": imagesEnabled,
                            "interrupt": true
                        ]
                    ]
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: envelopeDict)
        let envelope = try decoder.decode(AnnexEnvelope.self, from: data)
        continuation?.yield(.message(envelope))
    }

    func read(_ route: AnnexReadRoute) throws -> AnnexJSON {
        switch route {
        case .capabilities:
            return .object([
                "version": .integer(1),
                "epoch": .string("epoch-1"),
                "controlAuth": .string("mtls-pinned-client"),
                "controlAvailable": .bool(true),
                "idempotency": .object(["scope": .string("client"), "maxEntries": .integer(256), "ttlMs": .integer(60000)]),
                "commands": .array(["chat.send", "chat.permission", "chat.question", "chat.interrupt", "agent.start"].map(AnnexJSON.string)),
                "richContent": .object(["enabled": .bool(true)]),
                "chatStat": .object(["version": .integer(1), "path": .string("/api/v1/mobile/agents/{agentId}/stat")]),
                "attachments": .object([
                    "version": .integer(1),
                    "imageTypes": .array([.string("image/png"), .string("image/jpeg")]),
                    "maxImageBytes": .integer(5_000_000),
                    "maxCount": .integer(4)
                ])
            ])
        case .projects:
            return .array((0..<10).map { .object(["id": .string("proj-\($0)"), "name": .string("Project \($0)")]) })
        case .agents(let projectID):
            let p = String(projectID.dropFirst(5))
            return .array((0..<3).map { a in
                let isOpen = (projectID == "proj-0" && a == 0)
                return .object([
                    "id": .string("agent-\(p)-\(a)"),
                    "name": .string(isOpen ? "Open Worker" : "Agent \(p)-\(a)"),
                    "kind": .string("durable"),
                    "status": .string("idle"),
                    "mission": .string(isOpen ? "Open worker task" : "Idle agent \(p)-\(a)"),
                    "lastActivityAt": .string("2026-12-15T00:00:00Z")
                ])
            })
        case .chat(let agentID):
            return .object([
                "agentId": .string(agentID),
                "sessionId": .string("live-session"),
                "lastSeq": .integer(3),
                "events": .array([
                    .object([
                        "sessionId": .string("live-session"),
                        "seq": .integer(1),
                        "type": .string("session_started"),
                        "data": .object([
                            "capabilities": .object(["images": .bool(true), "interrupt": .bool(true)])
                        ])
                    ]),
                    .object([
                        "sessionId": .string("live-session"),
                        "seq": .integer(2),
                        "type": .string("user_message"),
                        "data": .object(["id": .string("u-1"), "text": .string("Inspect workspace")])
                    ]),
                    .object([
                        "sessionId": .string("live-session"),
                        "seq": .integer(3),
                        "type": .string("assistant_message"),
                        "data": .object(["id": .string("a-1"), "text": .string("Standing by.")])
                    ])
                ])
            ])
        default:
            throw AnnexTransportError.unsupportedCapability("WorkspaceSnapshotFixtureTransport")
        }
    }

    func execute(_ command: AnnexCommand) throws -> AnnexCommandReceipt {
        try AnnexJSON.object([
            "version": .integer(1),
            "epoch": .string("epoch-1"),
            "commandId": .string(command.commandID),
            "status": .string("completed")
        ]).decode(AnnexCommandReceipt.self)
    }
}

@MainActor private final class FanoutHitchSampler: NSObject {
    struct Summary {
        let hitchMS: Double
        let maxGapMS: Double
        let p95GapMS: Double
        let droppedFrames: Int
    }

    private var link: CADisplayLink?
    private var previous: CFTimeInterval = 0
    private var gapsMS: [Double] = []
    private var hitchMS: Double = 0
    private var droppedFrames = 0

    nonisolated deinit {}

    func start() {
        gapsMS.removeAll()
        hitchMS = 0
        droppedFrames = 0
        let displayLink = CADisplayLink(target: self, selector: #selector(tick(_:)))
        displayLink.preferredFramesPerSecond = 60
        link = displayLink
        previous = CACurrentMediaTime()
        displayLink.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ displayLink: CADisplayLink) {
        let now = CACurrentMediaTime()
        let gapMS = max(0, (now - previous) * 1_000)
        previous = now
        gapsMS.append(gapMS)
        let nominalMS = 1_000.0 / 60.0
        if gapMS > nominalMS + 5.0 { hitchMS += (gapMS - nominalMS) }
        droppedFrames += max(0, Int((gapMS / nominalMS).rounded()) - 1)
    }

    func stop() -> Summary {
        let now = CACurrentMediaTime()
        let tailGapMS = max(0, (now - previous) * 1_000)
        gapsMS.append(tailGapMS)
        let nominalMS = 1_000.0 / 60.0
        if tailGapMS > nominalMS + 5.0 { hitchMS += (tailGapMS - nominalMS) }
        droppedFrames += max(0, Int((tailGapMS / nominalMS).rounded()) - 1)
        link?.invalidate()
        link = nil
        let sorted = gapsMS.sorted()
        let p95Index = sorted.isEmpty ? 0 : min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))
        return Summary(hitchMS: hitchMS, maxGapMS: sorted.last ?? 0,
                       p95GapMS: sorted.isEmpty ? 0 : sorted[p95Index], droppedFrames: droppedFrames)
    }
}

@MainActor private final class FanoutService: CompanionService {
    nonisolated deinit {}
    var histories: [CompanionTarget: CompanionHistory] = [:]
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { _ in } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory { histories[target] ?? .init(items: []) }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func reconnect(hostID: String) async {}
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {}
    func answer(_ questionID: String, answers: [String: CompanionAnswer], target: CompanionTarget, clientCommandID: String) async throws {}
}

@MainActor private final class HostsFanoutFixture {
    let service = FanoutService()
    let store: CompanionStore
    let defaults: UserDefaults
    let suite: String
    let preferences: CompanionPreferences
    let window: UIWindow
    let previousWindow: UIWindow?
    let openAgent: CompanionTarget
    let streamMessageID = "fanout-stream"
    var hosts: [CompanionHost]
    var navigation: Binding<CompanionNavigation>?
    private var seq: Int
    private var oldNavigationProbe: ((Binding<CompanionNavigation>) -> Void)?

    init(itemCount: Int) throws {
        suite = "hosts-fanout-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        preferences = CompanionPreferences(defaults: defaults, systemDeviceName: "Synthetic device")
        store = CompanionStore(service: service)

        // 2 desktops x 14 projects x 3 agents = 84 agents + 2 Dispatchers.
        var builtHosts: [CompanionHost] = []
        for h in 0..<2 {
            let hostID = "fanout-host-\(h)"
            var projects: [CompanionProject] = []
            for p in 0..<14 {
                let projectID = "proj-\(p)"
                var agents: [CompanionAgent] = []
                for a in 0..<3 {
                    let target = CompanionTarget(hostID: hostID, projectID: projectID, agentID: "agent-\(h)-\(p)-\(a)")
                    agents.append(CompanionAgent(
                        id: target,
                        name: "Agent \(h)-\(p)-\(a)",
                        subtitle: "Idle",
                        status: .idle,
                        capabilities: [.chat, .approve, .answer, .cancel],
                        lastActivity: Date().addingTimeInterval(-Double((p * 3 + a) * 10))
                    ))
                }
                projects.append(CompanionProject(id: projectID, name: "Project \(p)", agents: agents))
            }
            let dispTarget = CompanionTarget(hostID: hostID, projectID: CompanionDispatcher.defaultProjectID, agentID: "dispatcher-\(h)")
            var dispAgent = CompanionAgent(id: dispTarget, name: "Dispatcher \(h)", subtitle: "Ready", status: .idle, capabilities: [.chat, .cancel])
            dispAgent.isDispatcher = true
            builtHosts.append(CompanionHost(
                id: hostID,
                name: "Workstation \(h)",
                endpoint: "",
                connection: .connected,
                projects: projects,
                hasLoadedCatalog: true,
                dispatcher: .init(enabled: true, agent: dispAgent)
            ))
        }
        hosts = builtHosts
        openAgent = hosts[0].projects[0].agents[0].id

        let baseTime = Date().addingTimeInterval(-Double(itemCount) * 5)
        var items: [CompanionTimelineItem] = (0..<itemCount).map { i in
            let ts = baseTime.addingTimeInterval(Double(i) * 5)
            switch i % 3 {
            case 0:
                return .message(.init(id: "u-\(i)", role: .user, text: "Check module \(i % 12) step \(i).", timestamp: ts))
            case 1:
                return .tool(.init(id: "t-\(i)", name: "Read", summary: "Read file \(i)", output: "ok \(i)", state: .completed, kind: .read, location: "Sources/Mod\(i % 12).swift"))
            default:
                return .message(.init(id: "a-\(i)", role: .assistant, text: "Verified step **\(i)** in `Sources/Mod\(i % 12).swift`.", timestamp: ts))
            }
        }
        items.append(.approval(CompanionApproval(
            id: "fanout-approval",
            toolName: "Bash",
            summary: "Execute unit test suite",
            detail: "swift test",
            options: [.init(id: "allow", label: "Allow once", kind: .allowOnce), .init(id: "deny", label: "Deny", kind: .rejectOnce)]
        )))
        items.append(.message(.init(id: streamMessageID, role: .assistant, text: "Streaming", timestamp: Date(), isStreaming: true)))
        seq = itemCount + 10
        service.histories[openAgent] = CompanionHistory(items: items, lastSequence: seq, sessionID: "fanout-session")
        store.apply(.hosts(hosts))

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previousWindow = scene.windows.first(where: \.isKeyWindow)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
    }

    func nextSequence() -> Int {
        seq += 1
        return seq
    }

    func mountRootAndOpenAgent() async throws {
        oldNavigationProbe = CompanionHomeBuildProbe.navigation
        CompanionHomeBuildProbe.navigation = { [weak self] binding in self?.navigation = binding }
        preferences.lastTab = .home
        store.selection = openAgent
        window.rootViewController = UIHostingController(
            rootView: CompanionRootView(store: store, preferences: preferences, onPair: {}, onSettings: {})
                .companionTheme(.clubhouse)
                .environment(\.scenePhase, .active)
        )
        window.makeKeyAndVisible()
        try await wait { self.navigation != nil }
        try await turn()
    }

    func tickBystander(step: Int) {
        let hostIndex = step % 2
        let projectIndex = (step / 2) % 14
        let agentIndex = (hostIndex == 0 && projectIndex == 0) ? (1 + (step % 2)) : (step % 3)
        hosts[hostIndex].projects[projectIndex].agents[agentIndex].status = step.isMultiple(of: 2) ? .working : .idle
        hosts[hostIndex].projects[projectIndex].agents[agentIndex].subtitle = "Tick \(step)"
        hosts[hostIndex].projects[projectIndex].agents[agentIndex].lastActivity = Date().addingTimeInterval(Double(step + 1))
        store.apply(.hosts(hosts))
    }

    func setOpenAgentStatus(_ status: CompanionAgentStatus) {
        hosts[0].projects[0].agents[0].status = status
        hosts[0].projects[0].agents[0].subtitle = "Status \(status.rawValue)"
        store.apply(.hosts(hosts))
    }

    func setOpenHostConnection(_ connection: CompanionConnection) {
        hosts[0].connection = connection
        store.apply(.hosts(hosts))
    }

    func setBystanderNeedsYou(_ needsYou: Bool) {
        hosts[1].projects[1].agents[1].status = needsYou ? .approval : .idle
        store.apply(.hosts(hosts))
    }

    func hasAccessibilityLabel(containing needle: String) -> Bool {
        func search(_ object: Any) -> Bool {
            if let view = object as? UIView {
                if let label = view.accessibilityLabel, label.contains(needle) { return true }
                if let text = (view as? UILabel)?.text, text.contains(needle) { return true }
                if let elements = view.accessibilityElements {
                    for element in elements where search(element) { return true }
                }
                for subview in view.subviews where search(subview) { return true }
            } else if let element = object as? UIAccessibilityElement {
                if let label = element.accessibilityLabel, label.contains(needle) { return true }
            }
            return false
        }
        return search(window)
    }

    func turn() async throws {
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(35))
        window.layoutIfNeeded()
    }

    func wait(timeout: Duration = .seconds(10), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Condition not met within \(timeout)")
                return
            }
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
        }
    }

    func settle(counter: () -> Int) async throws {
        var last = counter(), quiet = 0
        for _ in 0..<120 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
            let current = counter()
            if current == last { quiet += 1 } else { quiet = 0; last = current }
            if quiet >= 8 { return }
        }
    }

    func close() {
        if let oldNavigationProbe { CompanionHomeBuildProbe.navigation = oldNavigationProbe }
        else { CompanionHomeBuildProbe.navigation = nil }
        window.isHidden = true
        window.rootViewController = nil
        previousWindow?.makeKeyAndVisible()
        store.shutdown()
        defaults.removePersistentDomain(forName: suite)
    }
}
