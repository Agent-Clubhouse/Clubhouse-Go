import XCTest
import SwiftUI
import ClubhouseTransport
@testable import ClubhouseGo

/// Regression tests and main-thread hitch measurements for permission-prompt lag amplifiers:
/// 2a. Pinned approval footer observing the full transcript via `store.canApprove`.
/// 2b. `CompanionDispatcherPresentation` reassigning `hosting.rootView` over a pushed agent chat.
/// 2c. `CompanionNeedsYouView` staying live behind a pushed chat and reading full transcripts.
@MainActor final class CompanionApprovalLagTests: XCTestCase {
    // MARK: - 2a: Active-approval footer observation isolation

    func test2aPendingApprovalFooterDoesNotReevaluateDuringStreamingChunks() async throws {
        let fixture = try BusyApprovalFixture(itemCount: 520)
        defer { fixture.close() }
        await fixture.store.load(fixture.worker)
        let agent = try XCTUnwrap(fixture.store.agent(for: fixture.worker))

        var pendingDecisionBodies = 0
        var grantFooterBodies = 0
        var streamedRowBodies = 0
        let oldChrome = CompanionConversationBuildProbe.recordChrome
        let oldMessage = CompanionConversationBuildProbe.recordMessage
        CompanionConversationBuildProbe.recordChrome = { kind, target in
            guard target == fixture.worker else { return }
            switch kind {
            case .pendingDecisions: pendingDecisionBodies += 1
            case .grantFooter: grantFooterBodies += 1
            default: break
            }
        }
        CompanionConversationBuildProbe.recordMessage = { id in
            if id == fixture.streamMessageID { streamedRowBodies += 1 }
        }
        defer {
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordMessage = oldMessage
        }

        fixture.mount(NavigationStack {
            CompanionConversationView(store: fixture.store, agent: agent)
        }.environment(\.scenePhase, .active))

        try await fixture.wait { pendingDecisionBodies > 0 && grantFooterBodies > 0 && streamedRowBodies > 0 }
        try await fixture.settle { pendingDecisionBodies + grantFooterBodies + streamedRowBodies }

        pendingDecisionBodies = 0
        grantFooterBodies = 0
        streamedRowBodies = 0

        // Phase 1: 40 streaming text deltas must cause zero pending-decisions and zero grant-footer re-evaluations.
        let chunkCount = 40
        for batch in 0..<8 {
            let renderedBefore = streamedRowBodies
            for chunk in 0..<5 {
                let seq = fixture.nextSequence()
                fixture.store.apply(.textDelta(fixture.worker, messageID: fixture.streamMessageID, text: " token-\(batch)-\(chunk)", sequence: seq))
            }
            try await fixture.wait { streamedRowBodies > renderedBefore }
        }
        try await fixture.settle { pendingDecisionBodies + grantFooterBodies + streamedRowBodies }
        print("APPROVAL_LAG_2A_STREAM chunks=\(chunkCount) pendingDecisionBodies=\(pendingDecisionBodies) grantFooterBodies=\(grantFooterBodies) streamedRowBodies=\(streamedRowBodies)")

        XCTAssertGreaterThan(streamedRowBodies, 0, "The streaming transcript row must actually render")
        XCTAssertEqual(pendingDecisionBodies, 0, "Streaming chunks must not re-evaluate CompanionConversationPendingDecisions")
        XCTAssertEqual(grantFooterBodies, 0, "Streaming chunks must not re-evaluate CompanionConversationGrantFooter")

        // Phase 2: tool upserts + streaming must also leave CompanionConversationPendingDecisions and GrantFooter at zero re-evaluations.
        pendingDecisionBodies = 0
        grantFooterBodies = 0
        for step in 0..<4 {
            let renderedBefore = streamedRowBodies
            fixture.store.apply(.upsert(fixture.worker, .tool(.init(id: "tool-stream-\(step)", name: "Read", summary: "Read \(step)", output: "ok", state: .completed, kind: .read)), sequence: fixture.nextSequence()))
            fixture.store.apply(.textDelta(fixture.worker, messageID: fixture.streamMessageID, text: " after-tool-\(step)", sequence: fixture.nextSequence()))
            try await fixture.wait { streamedRowBodies > renderedBefore }
        }
        try await fixture.settle { pendingDecisionBodies + grantFooterBodies + streamedRowBodies }
        print("APPROVAL_LAG_2A_TOOLS pendingDecisionBodies=\(pendingDecisionBodies) grantFooterBodies=\(grantFooterBodies)")
        XCTAssertEqual(pendingDecisionBodies, 0, "Tool updates must not re-evaluate CompanionConversationPendingDecisions")
        XCTAssertEqual(grantFooterBodies, 0, "Tool updates must not re-evaluate CompanionConversationGrantFooter while approval is pending")

        // Positive control: a real change to the pending approval must still re-evaluate the pinned tray.
        var updated = fixture.approval
        updated.summary = "Updated approval summary"
        fixture.store.apply(.upsert(fixture.worker, .approval(updated), sequence: fixture.nextSequence()))
        try await fixture.wait { pendingDecisionBodies > 0 }
        XCTAssertGreaterThan(pendingDecisionBodies, 0, "Updating the pending approval must refresh the tray")
    }

    // MARK: - 2b: Dispatcher presentation hosted-root stability over pushed agent chat

    func test2bDispatcherPresentationDoesNotReassignHostedRootOverPushedAgentChat() async throws {
        let fixture = try BusyApprovalFixture(itemCount: 520)
        defer { fixture.close() }
        await fixture.store.load(fixture.dispatcher)
        await fixture.store.load(fixture.worker)

        var hostedRootUpdates = 0
        var pendingDecisionBodies = 0
        var streamedRowBodies = 0
        let oldContentUpdate = CompanionDispatcherPresentationProbe.onContentUpdate
        let oldChrome = CompanionConversationBuildProbe.recordChrome
        let oldMessage = CompanionConversationBuildProbe.recordMessage
        CompanionDispatcherPresentationProbe.onContentUpdate = { hostedRootUpdates += 1 }
        CompanionConversationBuildProbe.recordChrome = { kind, target in
            if target == fixture.worker, kind == .pendingDecisions { pendingDecisionBodies += 1 }
        }
        CompanionConversationBuildProbe.recordMessage = { id in
            if id == fixture.streamMessageID { streamedRowBodies += 1 }
        }
        defer {
            CompanionDispatcherPresentationProbe.onContentUpdate = oldContentUpdate
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordMessage = oldMessage
        }

        try await fixture.mountRoot()
        // Open Dispatcher, then open the waiting worker via the same navigation.open path as otherAgentBanner.
        fixture.selectTab(.dispatcher)
        try await fixture.wait { fixture.store.selection == fixture.dispatcher }
        try await fixture.turn()

        fixture.openAgent(fixture.worker)
        try await fixture.wait {
            fixture.navigation?.wrappedValue.tab == .dispatcher
                && fixture.navigation?.wrappedValue.paths[.dispatcher] == [.agent(fixture.worker)]
                && pendingDecisionBodies > 0
                && streamedRowBodies > 0
        }
        try await fixture.settle { hostedRootUpdates + pendingDecisionBodies + streamedRowBodies }

        hostedRootUpdates = 0
        pendingDecisionBodies = 0
        streamedRowBodies = 0

        // Phase A: streaming chunks into the pushed worker + Dispatcher background messages
        // (which invalidate CompanionRootView.body via dispatcherReplyCache).
        for batch in 0..<8 {
            let renderedBefore = streamedRowBodies
            for chunk in 0..<5 {
                fixture.store.apply(.textDelta(fixture.worker, messageID: fixture.streamMessageID, text: " d\(batch)-\(chunk)", sequence: fixture.nextSequence()))
            }
            fixture.store.apply(.upsert(fixture.dispatcher, .message(.init(id: "disp-bg-\(batch)", role: .assistant, text: "Background note \(batch)")), sequence: fixture.nextDispatcherSequence()))
            try await fixture.wait { streamedRowBodies > renderedBefore }
        }
        try await fixture.settle { hostedRootUpdates + pendingDecisionBodies + streamedRowBodies }
        print("APPROVAL_LAG_2B_STREAM hostedRootUpdates=\(hostedRootUpdates) pendingDecisionBodies=\(pendingDecisionBodies) streamedRowBodies=\(streamedRowBodies)")

        XCTAssertGreaterThan(streamedRowBodies, 0, "The pushed agent's stream must render")
        XCTAssertEqual(hostedRootUpdates, 0, "Streaming and Dispatcher reply updates must not reassign hosting.rootView over the pushed chat")
        XCTAssertEqual(pendingDecisionBodies, 0, "The pushed chat's approval footer must not re-evaluate during streaming")

        // Phase B: host catalog churn (another agent's status/activity) also invalidates CompanionRootView.body;
        // CompanionDispatcherPresentation must still perform zero hosting.rootView reassignments.
        for step in 0..<6 {
            fixture.bumpBystanderActivity(step: step)
            try await fixture.turn()
        }
        try await fixture.settle { hostedRootUpdates }
        print("APPROVAL_LAG_2B_HOSTS hostedRootUpdates=\(hostedRootUpdates)")
        XCTAssertEqual(hostedRootUpdates, 0, "Host catalog updates must not reassign hosting.rootView over the pushed chat")

        // Negative control: without a contentKey (previous unkeyed behavior), repeated owner updates DO reassign hosting.rootView.
        let unkeyedOwner = CompanionDispatcherPresentationOwner()
        let controlRoot = UIViewController()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controlWindow = UIWindow(windowScene: scene)
        controlWindow.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        controlWindow.rootViewController = controlRoot
        controlRoot.view.addSubview(unkeyedOwner.anchor)
        unkeyedOwner.anchor.frame = controlRoot.view.bounds
        unkeyedOwner.update(content: AnyView(Text("Initial")), presented: true, reduceMotion: true)
        unkeyedOwner.reconcile()
        var unkeyedUpdates = 0
        CompanionDispatcherPresentationProbe.onContentUpdate = { unkeyedUpdates += 1 }
        for tick in 0..<5 {
            unkeyedOwner.update(content: AnyView(Text("Churn \(tick)")), presented: true, reduceMotion: true)
        }
        XCTAssertEqual(unkeyedUpdates, 5, "Negative control: unkeyed presentation updates must reassign hosting.rootView")
        await unkeyedOwner.stop().value
        controlWindow.isHidden = true
        controlWindow.rootViewController = nil
        CompanionDispatcherPresentationProbe.onContentUpdate = { hostedRootUpdates += 1 }

        // Verify approving still works and popping returns cleanly to Dispatcher.
        let allow = try XCTUnwrap(fixture.approval.options.first { $0.kind == .allowOnce })
        let presentation = fixture.store.decisionPresentation(.approval(fixture.approval), target: fixture.worker)
        let outcome = await fixture.store.respond(presentation, option: allow)
        XCTAssertEqual(outcome, .attempted)
        XCTAssertEqual(fixture.service.respondedApprovals.count, 1)

        fixture.pop(tab: .dispatcher)
        try await fixture.wait { fixture.navigation?.wrappedValue.paths[.dispatcher]?.isEmpty == true }
    }

    func test2bHostedStateAndLifetimeReleaseAfterDispatcherOpenAndUnmount() async throws {
        weak var weakLifetime: CompanionStateLifetime<CompanionDispatcherHostedState>?
        weak var weakHostedState: CompanionDispatcherHostedState?

        do {
            let fixture = try BusyApprovalFixture(itemCount: 20)
            defer { fixture.close() }

            struct PlainHostedDispatcherView: View {
                var state: CompanionDispatcherHostedState
                var body: some View {
                    Text(state.isPresented ? "Open \(state.dispatcherPath.count)" : "Closed")
                }
            }

            struct DispatcherActionsHost: View {
                let store: CompanionStore
                let preferences: CompanionPreferences
                let onState: (CompanionStateLifetime<CompanionDispatcherHostedState>, CompanionDispatcherHostedState, Binding<Bool>) -> Void
                @State private var hostedLifetime = CompanionStateLifetime { CompanionDispatcherHostedState() }
                @State private var presented = false
                @State private var navigation = CompanionNavigation()
                @State private var settingsTarget: CompanionTarget?
                @State private var detailsTarget: CompanionTarget?
                @State private var review: CompanionReviewLaunch?
                @State private var terminal: CompanionTerminalScope?
                @State private var contentPreview: CompanionRootContentPreviewRequest?
                @State private var spawnLaunch: CompanionProjectTarget?
                @State private var composerFocus: CompanionDispatcherComposerFocus?

                var body: some View {
                    let state = hostedLifetime.value
                    let _ = onState(hostedLifetime, state, $presented)
                    let store = self.store
                    let preferences = self.preferences
                    let navigationBinding = $navigation
                    let settingsBinding = $settingsTarget
                    let detailsBinding = $detailsTarget
                    let reviewBinding = $review
                    let terminalBinding = $terminal
                    let previewBinding = $contentPreview
                    let spawnBinding = $spawnLaunch
                    let focusBinding = $composerFocus
                    let snapshot = CompanionDispatcherHostedSnapshot(
                        isPresented: presented,
                        isDispatcherTab: presented,
                        dispatcherPath: navigation.paths[.dispatcher] ?? []
                    )
                    // Exercises every real action slot (openAgent, closeDispatcher, selectDesktop, setPath,
                    // settings, wake, openReview, terminal, rootContentPreview, openSettings, newAgent, clearComposerFocus)
                    // through independent @State bindings with zero self or hostedLifetime capture.
                    let actions = CompanionDispatcherHostedActions(
                        openAgent: { target in
                            navigationBinding.wrappedValue.open(target, hosts: store.hosts, projects: store.projectEntries)
                            preferences.lastHostID = target.hostID
                        },
                        settings: .init(canOpen: { [store] in store.canEditSettings($0) },
                                        open: { settingsBinding.wrappedValue = $0 },
                                        openDetails: { detailsBinding.wrappedValue = $0 }),
                        wake: .init(choices: { [store] in store.mayWake($0) ? store.wakeChoices(for: $0) : [] },
                                    wake: { [store] t, c in Task { await store.wake(t, c) } }),
                        openReview: { reviewBinding.wrappedValue = $0 },
                        terminal: .init(availability: { [store] in store.terminalAvailability($0) },
                                        open: { terminalBinding.wrappedValue = $0 }),
                        rootContentPreview: .init(open: { previewBinding.wrappedValue = $0 },
                                                  dismissForTarget: { t in if previewBinding.wrappedValue?.target == t { previewBinding.wrappedValue = nil } }),
                        closeDispatcher: { navigationBinding.wrappedValue.closeDispatcher() },
                        setPath: { path in
                            navigationBinding.wrappedValue.setPath(path, for: .dispatcher, hosts: store.hosts)
                            return navigationBinding.wrappedValue.paths[.dispatcher] ?? []
                        },
                        selectDesktop: { hostID in
                            navigationBinding.wrappedValue.chooseDispatcher(hostID: hostID)
                            preferences.lastHostID = hostID
                        },
                        openSettings: { navigationBinding.wrappedValue.interact() },
                        newAgent: { spawnBinding.wrappedValue = $0 },
                        clearComposerFocus: { id in if focusBinding.wrappedValue?.id == id { focusBinding.wrappedValue = nil } }
                    )
                    Color.clear.overlay {
                        CompanionDispatcherPresentation(
                            makeContent: { AnyView(PlainHostedDispatcherView(state: state)) },
                            contentKey: "dispatcher-release-proof",
                            commitContent: { [weak state] in
                                state?.apply(snapshot, voiceReturn: nil, actions: actions, debugProbes: .init())
                            },
                            onStop: { [weak state] in state?.clearTransientReferences() },
                            presented: presented, reduceMotion: true, ready: true, active: true,
                            canDismiss: true, interactionID: "release-host", close: {
                                guard navigationBinding.wrappedValue.isDispatcherPresented else { return false }
                                actions.closeDispatcher()
                                return true
                            }
                        )
                    }
                }
            }

            var togglePresented: Binding<Bool>?
            fixture.mount(DispatcherActionsHost(store: fixture.store, preferences: fixture.preferences) { lt, st, p in
                weakLifetime = lt
                weakHostedState = st
                togglePresented = p
            })
            try await fixture.wait { togglePresented != nil }
            togglePresented?.wrappedValue = true
            try await fixture.wait { weakHostedState?.isPresented == true && weakLifetime != nil }
            // Exercise committed actions before unmounting.
            weakHostedState?.actions.selectDesktop(fixture.hostID)
            _ = weakHostedState?.actions.setPath([.agent(fixture.worker)])
            weakHostedState?.actions.openAgent(fixture.worker)
            weakHostedState?.actions.closeDispatcher()
            try await fixture.turn()
            XCTAssertNotNil(weakLifetime, "Lifetime must be live while mounted")
            XCTAssertNotNil(weakHostedState, "HostedState must be live while mounted")
            togglePresented = nil
        }

        let deadline = ContinuousClock.now + .seconds(5)
        while (weakHostedState != nil || weakLifetime != nil) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(weakHostedState, "CompanionDispatcherHostedState must release after presentation unmount")
        XCTAssertNil(weakLifetime, "CompanionStateLifetime<CompanionDispatcherHostedState> must release after presentation unmount")
    }

    func test2bNegativeControlCyclicHostedActionsRetainHostedStateUntilCleared() async throws {
        weak var weakLifetime: CompanionStateLifetime<CompanionDispatcherHostedState>?
        weak var weakHostedState: CompanionDispatcherHostedState?

        do {
            let lifetime = CompanionStateLifetime { CompanionDispatcherHostedState() }
            let state = lifetime.value
            weakLifetime = lifetime
            weakHostedState = state
            // Reproduce the pre-fix strong cycle: HostedState -> actions.setPath -> lifetime -> HostedState.
            let cyclicActions = CompanionDispatcherHostedActions(setPath: { path in
                _ = lifetime.value
                return path
            })
            state.apply(CompanionDispatcherHostedSnapshot(isPresented: true),
                        voiceReturn: nil, actions: cyclicActions, debugProbes: .init())
        }

        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNotNil(weakHostedState, "Negative control: cyclic actions closure must keep HostedState alive")
        XCTAssertNotNil(weakLifetime, "Negative control: cyclic actions closure must keep lifetime alive")

        weakHostedState?.clearTransientReferences()
        let deadline = ContinuousClock.now + .seconds(5)
        while (weakHostedState != nil || weakLifetime != nil) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(weakHostedState, "Clearing transient references must break any cycle and release HostedState")
        XCTAssertNil(weakLifetime, "Clearing transient references must break any cycle and release lifetime")
    }

    // MARK: - 2c: Needs you freeze behind pushed chat and decision-scoped observation

    func test2cNeedsYouFreezesBehindPushedChatAndIgnoresStreamingChunks() async throws {
        let fixture = try BusyApprovalFixture(itemCount: 520)
        defer { fixture.close() }
        await fixture.store.load(fixture.worker)

        var needsYouContent = 0
        var needsYouCards = 0
        var needsYouFrozen = false
        var streamedRowBodies = 0
        let oldNeedsYou = CompanionNeedsYouBuildProbe.record
        let oldNeedsYouFrozen = CompanionNeedsYouBuildProbe.frozen
        let oldTrace = CompanionNeedsYouBuildProbe.traceChanges
        let oldMessage = CompanionConversationBuildProbe.recordMessage
        CompanionNeedsYouBuildProbe.traceChanges = true
        CompanionNeedsYouBuildProbe.record = { kind in
            switch kind {
            case .content: needsYouContent += 1
            case .card: needsYouCards += 1
            default: break
            }
        }
        CompanionNeedsYouBuildProbe.frozen = { needsYouFrozen = $0 }
        CompanionConversationBuildProbe.recordMessage = { id in
            if id == fixture.streamMessageID { streamedRowBodies += 1 }
        }
        defer {
            CompanionNeedsYouBuildProbe.record = oldNeedsYou
            CompanionNeedsYouBuildProbe.frozen = oldNeedsYouFrozen
            CompanionNeedsYouBuildProbe.traceChanges = oldTrace
            CompanionConversationBuildProbe.recordMessage = oldMessage
        }

        try await fixture.mountRoot()
        fixture.selectTab(.needsYou)
        try await fixture.wait { needsYouContent > 0 && needsYouCards > 0 }
        try await fixture.settle { needsYouContent + needsYouCards }

        // Part 1: even while Needs you is visible (unpushed), spaced streaming chunks into a needsYou agent must not rebuild it.
        needsYouContent = 0
        needsYouCards = 0
        print("NEEDS_YOU_TRACE PHASE=VISIBLE_START")
        for batch in 0..<6 {
            for i in 0..<5 {
                fixture.store.apply(.textDelta(fixture.worker, messageID: fixture.streamMessageID, text: " vis\(batch)-\(i)", sequence: fixture.nextSequence()))
            }
            try await fixture.turn()
        }
        try await fixture.settle { needsYouContent + needsYouCards }
        print("APPROVAL_LAG_2C_VISIBLE needsYouContent=\(needsYouContent) needsYouCards=\(needsYouCards)")
        XCTAssertEqual(needsYouContent, 0, "Visible Needs you must not re-evaluate on streaming text chunks")
        XCTAssertEqual(needsYouCards, 0, "Visible Needs you cards must not re-evaluate on streaming text chunks")

        // Part 2: push the agent chat from Needs you (tapping a prompt into chat) and stream + mutate hosts.
        print("NEEDS_YOU_TRACE PHASE=PUSH_START")
        fixture.push(.agent(fixture.worker), on: .needsYou)
        try await fixture.wait {
            fixture.navigation?.wrappedValue.paths[.needsYou] == [.agent(fixture.worker)]
                && needsYouFrozen
                && streamedRowBodies > 0
        }
        try await fixture.settle { needsYouContent + needsYouCards + streamedRowBodies }

        needsYouContent = 0
        needsYouCards = 0
        streamedRowBodies = 0
        print("NEEDS_YOU_TRACE PHASE=PUSHED_STREAM_START")
        for batch in 0..<8 {
            let renderedBefore = streamedRowBodies
            print("NEEDS_YOU_TRACE PHASE=BATCH_\(batch)_CHUNKS")
            for chunk in 0..<5 {
                fixture.store.apply(.textDelta(fixture.worker, messageID: fixture.streamMessageID, text: " push\(batch)-\(chunk)", sequence: fixture.nextSequence()))
            }
            print("NEEDS_YOU_TRACE PHASE=BATCH_\(batch)_BYSTANDER")
            fixture.bumpBystanderActivity(step: batch)
            try await fixture.wait { streamedRowBodies > renderedBefore }
        }
        try await fixture.settle { needsYouContent + needsYouCards + streamedRowBodies }
        print("NEEDS_YOU_TRACE PHASE=PUSHED_STREAM_END")
        print("APPROVAL_LAG_2C_PUSHED needsYouContent=\(needsYouContent) needsYouCards=\(needsYouCards) streamedRowBodies=\(streamedRowBodies)")

        XCTAssertGreaterThan(streamedRowBodies, 0, "The pushed chat's stream must render")
        XCTAssertEqual(needsYouContent, 0, "Pushed chat must keep Needs you content frozen during streaming and host updates")
        XCTAssertEqual(needsYouCards, 0, "Pushed chat must keep Needs you cards frozen during streaming and host updates")

        // Pop back: Needs you must thaw and refresh immediately.
        fixture.pop(tab: .needsYou)
        try await fixture.wait { !needsYouFrozen && needsYouContent > 0 }
        XCTAssertGreaterThan(needsYouContent, 0, "Popping back to Needs you must thaw and refresh it")
    }

    func test2cRootActionBridgeWrappersReleaseWeaklyAndKeepNoRetainCycle() async throws {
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

        await Task.yield()
        try await Task.sleep(for: .milliseconds(25))

        XCTAssertNil(weakLifetime, "CompanionStateLifetime<CompanionRootActionBridge> must release once unreferenced")
        XCTAssertNil(weakBridge, "CompanionRootActionBridge must release even while all 7 action wrappers remain retained")

        // Retained wrappers must safely no-op once the bridge has deallocated.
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

    func test2cRootActionBridgeWrappersPreserveEquatableIdentityAcrossLiveHandlerReplacement() {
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

    // MARK: - Simulator Hitch & Frame Gap Benchmark (Before/After Path)

    func testSimulatorPathBusyAgent500ItemsPromptApproveAndBackOutHitchMeasurement() async throws {
        // Measure both exact permission-prompt paths on a busy, tool-heavy 550-item agent.
        try await measurePath(name: "dispatcher-banner-to-chat", entry: .dispatcherBanner)
        try await measurePath(name: "needs-you-to-chat", entry: .needsYou)
    }

    private enum PromptEntry { case dispatcherBanner, needsYou }

    private func measurePath(name: String, entry: PromptEntry) async throws {
        let fixture = try BusyApprovalFixture(itemCount: 550)
        defer { fixture.close() }
        await fixture.store.load(fixture.dispatcher)
        await fixture.store.load(fixture.worker)

        var pendingDecisionBodies = 0
        var grantFooterBodies = 0
        var hostedRootUpdates = 0
        var needsYouContent = 0
        var needsYouCards = 0
        var needsYouFrozen = false
        var streamedRowBodies = 0

        let oldChrome = CompanionConversationBuildProbe.recordChrome
        let oldMessage = CompanionConversationBuildProbe.recordMessage
        let oldContentUpdate = CompanionDispatcherPresentationProbe.onContentUpdate
        let oldNeedsYou = CompanionNeedsYouBuildProbe.record
        let oldNeedsYouFrozen = CompanionNeedsYouBuildProbe.frozen
        CompanionConversationBuildProbe.recordChrome = { kind, target in
            guard target == fixture.worker else { return }
            if kind == .pendingDecisions { pendingDecisionBodies += 1 }
            else if kind == .grantFooter { grantFooterBodies += 1 }
        }
        CompanionConversationBuildProbe.recordMessage = { id in
            if id == fixture.streamMessageID { streamedRowBodies += 1 }
        }
        CompanionDispatcherPresentationProbe.onContentUpdate = { hostedRootUpdates += 1 }
        CompanionNeedsYouBuildProbe.record = { kind in
            if kind == .content { needsYouContent += 1 }
            else if kind == .card { needsYouCards += 1 }
        }
        CompanionNeedsYouBuildProbe.frozen = { needsYouFrozen = $0 }
        defer {
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordMessage = oldMessage
            CompanionDispatcherPresentationProbe.onContentUpdate = oldContentUpdate
            CompanionNeedsYouBuildProbe.record = oldNeedsYou
            CompanionNeedsYouBuildProbe.frozen = oldNeedsYouFrozen
        }

        try await fixture.mountRoot()
        switch entry {
        case .dispatcherBanner:
            fixture.selectTab(.dispatcher)
            try await fixture.wait { fixture.store.selection == fixture.dispatcher }
        case .needsYou:
            fixture.selectTab(.needsYou)
            try await fixture.wait { needsYouCards > 0 }
        }
        try await fixture.turn()

        // Start measuring main-thread hitches across the entire journey:
        // tap prompt -> enter chat -> live streaming + tool/host churn -> approve -> back out.
        let sampler = MainThreadHitchSampler()
        let wallStart = CACurrentMediaTime()
        sampler.start()

        switch entry {
        case .dispatcherBanner:
            fixture.openAgent(fixture.worker)
            try await fixture.wait { fixture.navigation?.wrappedValue.paths[.dispatcher] == [.agent(fixture.worker)] && pendingDecisionBodies > 0 }
        case .needsYou:
            fixture.push(.agent(fixture.worker), on: .needsYou)
            try await fixture.wait { fixture.navigation?.wrappedValue.paths[.needsYou] == [.agent(fixture.worker)] && needsYouFrozen && pendingDecisionBodies > 0 }
        }

        // Reset body counters after entry mount to count steady-state streaming overhead.
        pendingDecisionBodies = 0
        grantFooterBodies = 0
        hostedRootUpdates = 0
        needsYouContent = 0
        needsYouCards = 0
        streamedRowBodies = 0

        let streamSampler = MainThreadHitchSampler()
        streamSampler.start()

        for batch in 0..<12 {
            let renderedBefore = streamedRowBodies
            for chunk in 0..<5 {
                fixture.store.apply(.textDelta(fixture.worker, messageID: fixture.streamMessageID, text: " stream-\(batch)-\(chunk)", sequence: fixture.nextSequence()))
            }
            if batch.isMultiple(of: 2) {
                fixture.store.apply(.upsert(fixture.worker, .tool(.init(id: "live-tool-\(batch)", name: "Bash", summary: "Run step \(batch)", output: "ok \(batch)", state: .completed, kind: .execute)), sequence: fixture.nextSequence()))
                fixture.bumpBystanderActivity(step: batch)
            }
            try await fixture.wait { streamedRowBodies > renderedBefore }
        }
        let streamStats = streamSampler.stop()

        // Approve the pending permission.
        let allow = try XCTUnwrap(fixture.approval.options.first { $0.kind == .allowOnce })
        let presentation = fixture.store.decisionPresentation(.approval(fixture.approval), target: fixture.worker)
        let outcome = await fixture.store.respond(presentation, option: allow)
        XCTAssertEqual(outcome, .attempted)
        fixture.markWorkerWorking()
        try await fixture.turn()

        // Back out to the origin screen.
        let originTab: CompanionTab = entry == .dispatcherBanner ? .dispatcher : .needsYou
        fixture.pop(tab: originTab)
        try await fixture.wait { fixture.navigation?.wrappedValue.paths[originTab]?.isEmpty == true }
        try await fixture.turn()

        let totalStats = sampler.stop()
        let wallMS = (CACurrentMediaTime() - wallStart) * 1_000

        print(String(format: "APPROVAL_LAG_BENCH path=%@ wallMS=%.1f totalHitchMS=%.1f totalMaxGapMS=%.1f totalDropped=%d streamHitchMS=%.1f streamMaxGapMS=%.1f streamP95GapMS=%.1f streamDropped=%d pendingDecisionBodies=%d grantFooterBodies=%d hostedRootUpdates=%d needsYouContent=%d needsYouCards=%d streamedRows=%d",
                     name, wallMS, totalStats.hitchMS, totalStats.maxGapMS, totalStats.droppedFrames,
                     streamStats.hitchMS, streamStats.maxGapMS, streamStats.p95GapMS, streamStats.droppedFrames,
                     pendingDecisionBodies, grantFooterBodies, hostedRootUpdates, needsYouContent, needsYouCards, streamedRowBodies))
    }
}

// MARK: - Main-thread CADisplayLink hitch sampler

@MainActor private final class MainThreadHitchSampler: NSObject {
    struct Summary {
        let callbacks: Int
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
        if gapMS > nominalMS + 5.0 {
            hitchMS += (gapMS - nominalMS)
        }
        droppedFrames += max(0, Int((gapMS / nominalMS).rounded()) - 1)
    }

    func stop() -> Summary {
        let now = CACurrentMediaTime()
        let tailGapMS = max(0, (now - previous) * 1_000)
        gapsMS.append(tailGapMS)
        let nominalMS = 1_000.0 / 60.0
        if tailGapMS > nominalMS + 5.0 {
            hitchMS += (tailGapMS - nominalMS)
        }
        droppedFrames += max(0, Int((tailGapMS / nominalMS).rounded()) - 1)
        link?.invalidate()
        link = nil
        let sorted = gapsMS.sorted()
        let maxGap = sorted.last ?? 0
        let p95Index = sorted.isEmpty ? 0 : min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))
        return Summary(callbacks: gapsMS.count, hitchMS: hitchMS, maxGapMS: maxGap,
                       p95GapMS: sorted.isEmpty ? 0 : sorted[p95Index], droppedFrames: droppedFrames)
    }
}

// MARK: - Synthetic 500+ item busy-agent fixture

@MainActor private final class BusyApprovalService: CompanionService {
    nonisolated deinit {}
    var histories: [CompanionTarget: CompanionHistory] = [:]
    private(set) var respondedApprovals: [(String, String, CompanionTarget)] = []
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { _ in } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        histories[target] ?? .init(items: [])
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func reconnect(hostID: String) async {}
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {
        respondedApprovals.append((approvalID, optionID, target))
    }
    func answer(_ questionID: String, answers: [String: CompanionAnswer], target: CompanionTarget, clientCommandID: String) async throws {}
}

@MainActor private final class BusyApprovalFixture {
    let service = BusyApprovalService()
    let store: CompanionStore
    let defaults: UserDefaults
    let suite: String
    let preferences: CompanionPreferences
    let window: UIWindow
    let previousWindow: UIWindow?
    let hostID = "approval-lag-host"
    let dispatcher: CompanionTarget
    let worker: CompanionTarget
    let bystander: CompanionTarget
    let streamMessageID = "busy-live-stream"
    let approval: CompanionApproval
    var hosts: [CompanionHost]
    var navigation: Binding<CompanionNavigation>?
    private var workerSeq: Int
    private var dispatcherSeq = 100
    private var oldNavigationProbe: ((Binding<CompanionNavigation>) -> Void)?

    init(itemCount: Int) throws {
        suite = "approval-lag-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        preferences = CompanionPreferences(defaults: defaults, systemDeviceName: "Synthetic device")
        store = CompanionStore(service: service)
        dispatcher = CompanionTarget(hostID: hostID, projectID: CompanionDispatcher.defaultProjectID, agentID: "dispatcher")
        worker = CompanionTarget(hostID: hostID, projectID: "project-main", agentID: "worker-busy")
        bystander = CompanionTarget(hostID: hostID, projectID: "project-main", agentID: "bystander")

        var dispatcherAgent = CompanionAgent(id: dispatcher, name: "Dispatcher", subtitle: "Coordinating", status: .idle,
                                             capabilities: [.chat, .cancel])
        dispatcherAgent.isDispatcher = true
        let workerAgent = CompanionAgent(id: worker, name: "Worker", subtitle: "Needs permission", status: .approval,
                                         capabilities: [.chat, .approve, .answer, .cancel],
                                         lastActivity: Date())
        let bystanderAgent = CompanionAgent(id: bystander, name: "Bystander", subtitle: "Idle", status: .idle,
                                            capabilities: [.chat],
                                            lastActivity: Date().addingTimeInterval(-60))
        hosts = [
            CompanionHost(id: hostID, name: "Workstation", endpoint: "", connection: .connected,
                          projects: [.init(id: "project-main", name: "App", agents: [workerAgent, bystanderAgent])],
                          hasLoadedCatalog: true,
                          dispatcher: .init(enabled: true, agent: dispatcherAgent))
        ]

        let refJSON: AnnexJSON = .object([
            "type": .string("permission_request"),
            "sessionId": .string("busy-session"),
            "seq": .integer(Int64(itemCount + 1)),
            "data": .object(["requestId": .string("perm-busy-1")])
        ])
        let ref = CompanionEventReference(event: refJSON)
        approval = CompanionApproval(
            id: "perm-busy-1",
            toolName: "Bash",
            summary: "Run test suite for verification",
            detail: "swift test --filter CompanionDomainTests",
            options: [
                .init(id: "allow", label: "Allow once", kind: .allowOnce),
                .init(id: "deny", label: "Deny", kind: .rejectOnce)
            ],
            eventReference: ref
        )

        let baseTime = Date().addingTimeInterval(-Double(itemCount) * 5)
        var items: [CompanionTimelineItem] = (0..<itemCount).map { i in
            let ts = baseTime.addingTimeInterval(Double(i) * 5)
            switch i % 4 {
            case 0:
                return .message(.init(id: "u-\(i)", role: .user, text: "Check step \(i) in module \(i % 9).", timestamp: ts))
            case 1:
                return .tool(.init(id: "t-read-\(i)", name: "Read", summary: "Read file \(i)", output: "line \(i): ok", state: .completed, kind: .read, location: "Sources/File\(i % 20).swift"))
            case 2:
                return .tool(.init(id: "t-exec-\(i)", name: "Bash", summary: "Run check \(i)", output: "exit 0 (step \(i))", state: .completed, kind: .execute))
            default:
                return .message(.init(id: "a-\(i)", role: .assistant, text: "Completed step **\(i)**.\n- Checked `Sources/File\(i % 20).swift`\n- Verified output.", timestamp: ts))
            }
        }
        items.append(.approval(approval))
        items.append(.message(.init(id: streamMessageID, role: .assistant, text: "Streaming output", timestamp: Date(), isStreaming: true)))

        workerSeq = itemCount + 10
        service.histories[worker] = CompanionHistory(items: items, lastSequence: workerSeq, sessionID: "busy-session")
        service.histories[dispatcher] = CompanionHistory(
            items: [.message(.init(id: "d-1", role: .assistant, text: "Worker is requesting permission.", timestamp: Date()))],
            lastSequence: 1,
            sessionID: "disp-session"
        )
        store.apply(.hosts(hosts))

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previousWindow = scene.windows.first(where: \.isKeyWindow)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
    }

    func nextSequence() -> Int {
        workerSeq += 1
        return workerSeq
    }

    func nextDispatcherSequence() -> Int {
        dispatcherSeq += 1
        return dispatcherSeq
    }

    func mount<V: View>(_ view: V) {
        window.rootViewController = UIHostingController(rootView: view.companionTheme(.clubhouse))
        window.makeKeyAndVisible()
    }

    func mountRoot() async throws {
        oldNavigationProbe = CompanionHomeBuildProbe.navigation
        CompanionHomeBuildProbe.navigation = { [weak self] binding in self?.navigation = binding }
        mount(CompanionRootView(store: store, preferences: preferences, onPair: {}, onSettings: {})
            .environment(\.scenePhase, .active))
        try await wait { self.navigation != nil }
        try await turn()
    }

    func selectTab(_ tab: CompanionTab) {
        guard let navigation else { XCTFail("Navigation not mounted"); return }
        var next = navigation.wrappedValue
        next.select(tab)
        navigation.wrappedValue = next
    }

    func openAgent(_ target: CompanionTarget) {
        guard let navigation else { XCTFail("Navigation not mounted"); return }
        var next = navigation.wrappedValue
        next.open(target, hosts: store.hosts, projects: store.projectEntries)
        navigation.wrappedValue = next
    }

    func push(_ route: CompanionRoute, on tab: CompanionTab) {
        guard let navigation else { XCTFail("Navigation not mounted"); return }
        var next = navigation.wrappedValue
        next.setPath([route], for: tab, hosts: store.hosts)
        navigation.wrappedValue = next
    }

    func pop(tab: CompanionTab) {
        guard let navigation else { XCTFail("Navigation not mounted"); return }
        var next = navigation.wrappedValue
        next.setPath([], for: tab, hosts: store.hosts)
        navigation.wrappedValue = next
    }

    func bumpBystanderActivity(step: Int) {
        hosts[0].projects[0].agents[1].status = step.isMultiple(of: 2) ? .working : .idle
        hosts[0].projects[0].agents[1].lastActivity = Date().addingTimeInterval(Double(step + 1))
        store.apply(.hosts(hosts))
    }

    func markWorkerWorking() {
        hosts[0].projects[0].agents[0].status = .working
        store.apply(.hosts(hosts))
    }

    func turn() async throws {
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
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
