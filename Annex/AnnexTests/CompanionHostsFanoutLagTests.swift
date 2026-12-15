import XCTest
import SwiftUI
import Observation
import ClubhouseTransport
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

        let oldRoot = CompanionConversationBuildProbe.recordRoot
        let oldRecord = CompanionConversationBuildProbe.record
        let oldChrome = CompanionConversationBuildProbe.recordChrome
        let oldPreviews = CompanionConversationBuildProbe.recordContentPreviews
        let oldApproval = CompanionConversationBuildProbe.recordApprovalCard
        let oldMessage = CompanionConversationBuildProbe.recordMessage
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
        defer {
            CompanionConversationBuildProbe.recordRoot = oldRoot
            CompanionConversationBuildProbe.record = oldRecord
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordContentPreviews = oldPreviews
            CompanionConversationBuildProbe.recordApprovalCard = oldApproval
            CompanionConversationBuildProbe.recordMessage = oldMessage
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
        convBodies = 0
        rootBodies = 0
        fixture.setBystanderNeedsYou(true)
        try await fixture.wait { fixture.hasAccessibilityLabel(containing: "Agent 1-1-1") }
        XCTAssertTrue(fixture.hasAccessibilityLabel(containing: "Agent 1-1-1"),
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

    func test2dRootActionBridgeWrappersReleaseWeaklyAndKeepNoRetainCycle() async throws {
        let target = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
        let scope = CompanionTerminalScope.agentShell(target)
        let previewRequest = CompanionRootContentPreviewRequest(
            reference: .file("README.md"),
            target: target,
            archiveRoots: nil,
            loaded: { _ in }
        )
        let voice = CompanionVoiceController(
            broker: CompanionMockVoiceBroker(),
            makePeer: { CompanionMockVoicePeer() },
            audio: CompanionMockVoiceAudio(),
            pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion)
        )

        weak var weakLifetime: CompanionStateLifetime<CompanionRootActionBridge>?
        weak var weakBridge: CompanionRootActionBridge?

        var capturedOpenAgent: CompanionOpenAgentAction?
        var capturedSettings: CompanionAgentSettingsAction?
        var capturedWake: CompanionAgentWakeAction?
        var capturedReview: CompanionOpenReviewAction?
        var capturedTerminal: CompanionTerminalAction?
        var capturedPreview: CompanionRootContentPreviewAction?
        var capturedVoiceReturn: CompanionVoiceReturnAffordance?

        do {
            let lifetime = CompanionStateLifetime { CompanionRootActionBridge() }
            let bridge = lifetime.value
            weakLifetime = lifetime
            weakBridge = bridge

            bridge.update(
                openAgent: { _ in },
                settingsCanOpen: { _ in true },
                settingsOpen: { _ in },
                settingsOpenDetails: { _ in },
                wakeChoices: { _ in [.wake] },
                wake: { _, _ in },
                openReview: { _ in },
                terminalAvailability: { _ in .available },
                terminalOpen: { _ in },
                rootContentPreviewOpen: { _ in },
                rootContentPreviewDismiss: { _ in },
                voiceReturnShow: {}
            )

            capturedOpenAgent = bridge.openAgentAction
            capturedSettings = bridge.settingsAction
            capturedWake = bridge.wakeAction
            capturedReview = bridge.openReviewAction
            capturedTerminal = bridge.terminalAction
            capturedPreview = bridge.rootContentPreviewAction
            capturedVoiceReturn = bridge.voiceReturnAffordance(from: .init(voice: voice, name: "Dispatcher", show: {}))
        }

        // Wait one main-actor turn for deinit retirement task to finish.
        await Task.yield()
        try await Task.sleep(for: .milliseconds(25))

        XCTAssertNil(weakLifetime, "CompanionStateLifetime<CompanionRootActionBridge> must release once unreferenced")
        XCTAssertNil(weakBridge, "CompanionRootActionBridge must release even while all 7 action wrappers remain retained")

        // Invoking retained wrappers after bridge deallocation must safely no-op.
        capturedOpenAgent?(target)
        XCTAssertEqual(capturedSettings?.canOpen(target), false)
        capturedSettings?.open(target)
        capturedSettings?.openDetails?(target)
        XCTAssertEqual(capturedWake?.choices(target), [])
        capturedWake?.wake(target, .wake)
        capturedReview?(.init(needsYouOnly: false))
        XCTAssertEqual(capturedTerminal?.availability(scope), .hidden)
        capturedTerminal?.open(scope)
        capturedPreview?.open(previewRequest)
        capturedPreview?.dismissForTarget(target)
        capturedVoiceReturn?.show()

        // Negative control: a cyclic closure capturing the bridge strongly DOES retain it until cleared.
        weak var cyclicWeakBridge: CompanionRootActionBridge?
        do {
            let strongCycle = CompanionRootActionBridge()
            cyclicWeakBridge = strongCycle
            strongCycle.update(
                openAgent: { _ in _ = strongCycle },
                settingsCanOpen: { _ in false },
                settingsOpen: { _ in },
                settingsOpenDetails: nil,
                wakeChoices: { _ in [] },
                wake: { _, _ in },
                openReview: { _ in },
                terminalAvailability: { _ in .hidden },
                terminalOpen: { _ in },
                rootContentPreviewOpen: { _ in },
                rootContentPreviewDismiss: { _ in }
            )
        }
        XCTAssertNotNil(cyclicWeakBridge, "Negative control: a handler strongly capturing the bridge must retain it")
        cyclicWeakBridge?.clear()
        await Task.yield()
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertNil(cyclicWeakBridge, "Clearing cyclic handlers must break the cycle and release the bridge")
    }

    func test2dRootActionBridgeWrappersPreserveEquatableIdentityAcrossLiveHandlerReplacement() {
        let target = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
        let scope = CompanionTerminalScope.agentShell(target)
        let previewRequest = CompanionRootContentPreviewRequest(
            reference: .file("README.md"),
            target: target,
            archiveRoots: nil,
            loaded: { _ in }
        )
        let voice = CompanionVoiceController(
            broker: CompanionMockVoiceBroker(),
            makePeer: { CompanionMockVoicePeer() },
            audio: CompanionMockVoiceAudio(),
            pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion)
        )

        let bridge = CompanionRootActionBridge()
        var log: [String] = []

        bridge.update(
            openAgent: { _ in log.append("openAgent-v1") },
            settingsCanOpen: { _ in true },
            settingsOpen: { _ in log.append("settings-v1") },
            settingsOpenDetails: { _ in log.append("details-v1") },
            wakeChoices: { _ in [.wake] },
            wake: { _, _ in log.append("wake-v1") },
            openReview: { _ in log.append("review-v1") },
            terminalAvailability: { _ in .available },
            terminalOpen: { _ in log.append("terminal-v1") },
            rootContentPreviewOpen: { _ in log.append("previewOpen-v1") },
            rootContentPreviewDismiss: { _ in log.append("previewDismiss-v1") }
        )
        let openAgent1 = bridge.openAgentAction
        let settings1 = bridge.settingsAction
        let wake1 = bridge.wakeAction
        let review1 = bridge.openReviewAction
        let terminal1 = bridge.terminalAction
        let preview1 = bridge.rootContentPreviewAction
        let voiceReturn1 = bridge.voiceReturnAffordance(from: .init(voice: voice, name: "Dispatcher", show: { log.append("voice-v1") }))

        openAgent1(target)
        XCTAssertTrue(settings1.canOpen(target))
        settings1.open(target)
        settings1.openDetails?(target)
        XCTAssertEqual(wake1.choices(target), [.wake])
        wake1.wake(target, .wake)
        review1(.init(needsYouOnly: false))
        XCTAssertEqual(terminal1.availability(scope), .available)
        terminal1.open(scope)
        preview1.open(previewRequest)
        preview1.dismissForTarget(target)
        voiceReturn1?.show()

        XCTAssertEqual(log, [
            "openAgent-v1", "settings-v1", "details-v1", "wake-v1",
            "review-v1", "terminal-v1", "previewOpen-v1", "previewDismiss-v1", "voice-v1"
        ])

        log.removeAll()
        bridge.update(
            openAgent: { _ in log.append("openAgent-v2") },
            settingsCanOpen: { _ in false },
            settingsOpen: { _ in log.append("settings-v2") },
            settingsOpenDetails: { _ in log.append("details-v2") },
            wakeChoices: { _ in [.newSession] },
            wake: { _, _ in log.append("wake-v2") },
            openReview: { _ in log.append("review-v2") },
            terminalAvailability: { _ in .hidden },
            terminalOpen: { _ in log.append("terminal-v2") },
            rootContentPreviewOpen: { _ in log.append("previewOpen-v2") },
            rootContentPreviewDismiss: { _ in log.append("previewDismiss-v2") }
        )
        let openAgent2 = bridge.openAgentAction
        let settings2 = bridge.settingsAction
        let wake2 = bridge.wakeAction
        let review2 = bridge.openReviewAction
        let terminal2 = bridge.terminalAction
        let preview2 = bridge.rootContentPreviewAction
        let voiceReturn2 = bridge.voiceReturnAffordance(from: .init(voice: voice, name: "Dispatcher", show: { log.append("voice-v2") }))

        // All 7 wrappers must compare equal across handler replacement so SwiftUI does not diff mounted rows.
        XCTAssertEqual(openAgent1, openAgent2)
        XCTAssertEqual(settings1, settings2)
        XCTAssertEqual(wake1, wake2)
        XCTAssertEqual(review1, review2)
        XCTAssertEqual(terminal1, terminal2)
        XCTAssertEqual(preview1, preview2)
        XCTAssertEqual(voiceReturn1, voiceReturn2)

        // Invoking the ORIGINAL captured v1 wrappers must run the live v2 handlers (zero stale closures).
        openAgent1(target)
        XCTAssertFalse(settings1.canOpen(target))
        settings1.open(target)
        settings1.openDetails?(target)
        XCTAssertEqual(wake1.choices(target), [.newSession])
        wake1.wake(target, .newSession)
        review1(.init(needsYouOnly: true))
        XCTAssertEqual(terminal1.availability(scope), .hidden)
        terminal1.open(scope)
        preview1.open(previewRequest)
        preview1.dismissForTarget(target)
        voiceReturn1?.show()

        XCTAssertEqual(log, [
            "openAgent-v2", "settings-v2", "details-v2", "wake-v2",
            "review-v2", "terminal-v2", "previewOpen-v2", "previewDismiss-v2", "voice-v2"
        ])

        // Ad-hoc (non-bridged) wrappers must remain unequal so explicit test overrides still propagate.
        XCTAssertNotEqual(CompanionOpenAgentAction { _ in }, CompanionOpenAgentAction { _ in })
        XCTAssertNotEqual(CompanionOpenReviewAction { _ in }, CompanionOpenReviewAction { _ in })
        XCTAssertNotEqual(
            CompanionAgentSettingsAction(canOpen: { _ in true }, open: { _ in }),
            CompanionAgentSettingsAction(canOpen: { _ in true }, open: { _ in })
        )
        XCTAssertNotEqual(
            CompanionAgentWakeAction(choices: { _ in [] }, wake: { _, _ in }),
            CompanionAgentWakeAction(choices: { _ in [] }, wake: { _, _ in })
        )
        XCTAssertNotEqual(
            CompanionTerminalAction(availability: { _ in .available }, open: { _ in }),
            CompanionTerminalAction(availability: { _ in .available }, open: { _ in })
        )
        XCTAssertNotEqual(
            CompanionRootContentPreviewAction(open: { _ in }, dismissForTarget: { _ in }),
            CompanionRootContentPreviewAction(open: { _ in }, dismissForTarget: { _ in })
        )
        XCTAssertNotEqual(
            CompanionVoiceReturnAffordance(voice: voice, name: "Dispatcher", show: {}),
            CompanionVoiceReturnAffordance(voice: voice, name: "Dispatcher", show: {})
        )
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
