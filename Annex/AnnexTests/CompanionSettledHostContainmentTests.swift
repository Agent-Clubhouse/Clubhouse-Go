import XCTest
import SwiftUI
import UIKit
import ClubhouseTransport
@testable import ClubhouseGo

/// Hosted containment and lifetime for the settled-history child `UIHostingController` (Refs #1313):
/// parent/child containment, the `Equatable` environment bridge, and settled-host rebuild isolation.
@MainActor final class CompanionSettledHostContainmentTests: CompanionSettledHostTestCase {
    // MARK: - 1. Parent/Child Containment & Clean Release (docs/isolated-deinit.md)

    func testSettledHostUsesRealParentChildContainmentAndReleasesCleanlyOnUnmount() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let items: [CompanionTimelineItem] = (0..<6).map {
            .message(.init(id: "contain-\($0)", role: $0.isMultiple(of: 2) ? .user : .assistant, text: "Settled message \($0)"))
        }
        store.apply(.timeline(target, items: items, sequence: 1_000, reset: true, sessionID: "contain"))

        var lifecycleEvents: [(String, Bool, Bool)] = []
        let oldLifecycle = CompanionSettledEnvironmentProbe.onHostLifecycle
        CompanionSettledEnvironmentProbe.onHostLifecycle = { event, hasParent, childHasParent in
            lifecycleEvents.append((event, hasParent, childHasParent))
        }

        let (window, previous) = try makeKeyWindow()
        var host: UIViewController? = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            CompanionSettledEnvironmentProbe.onHostLifecycle = oldLifecycle
            host = nil
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }

        try await pump(window, cycles: 25)
        weak var weakContainer: CompanionSettledHostViewController?
        weak var weakChildHosting: UIHostingController<CompanionSettledHostedRoot>?
        weak var weakChildView: UIView?
        do {
            let settledVC = try XCTUnwrap(findSettledHostController(in: host),
                                          "CompanionSettledHostViewController must be attached as a real child VC")
            let childHosting = try XCTUnwrap(settledVC.hostingController,
                                             "Child UIHostingController must be mounted inside CompanionSettledHostViewController")
            XCTAssertNotNil(settledVC.parent, "UIViewControllerRepresentable must attach container VC to a real parent VC")
            XCTAssertTrue(childHosting.parent === settledVC, "Child UIHostingController must be contained via addChild/didMove")
            XCTAssertTrue(childHosting.view.isDescendant(of: settledVC.view))
            XCTAssertTrue(lifecycleEvents.contains { $0.0 == "didMoveToParent" && $0.1 && $0.2 })
            weakContainer = settledVC
            weakChildHosting = childHosting
            weakChildView = childHosting.view
        }

        // Release our local reference and unmount conversation completely; verify zero retain cycles.
        host = nil
        window.rootViewController = UIHostingController(rootView: EmptyView())
        window.layoutIfNeeded()
        for _ in 0..<80 where weakContainer != nil || weakChildHosting != nil || weakChildView != nil {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNil(weakContainer, "CompanionSettledHostViewController must deallocate cleanly on unmount")
        XCTAssertNil(weakChildHosting, "Child UIHostingController must deallocate cleanly on unmount")
        XCTAssertNil(weakChildView, "Child hosting view must deallocate cleanly on unmount")
    }

    func testLiveTailToolUpsertAndStoreHostsPublishCauseZeroSettledHostUpdates() async throws {
        let mock = SettledHostMockService()
        mock.confirmedPaths = ["/workspace/settled.txt", "/workspace/tail-live.txt"]
        let store = CompanionStore(service: mock)
        let target = CompanionPreviewService.target
        var hosts = CompanionPreviewService.hosts(now: .now, dispatcher: true)
        for index in hosts.indices { hosts[index].richContentAvailable = true }
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let settledItems: [CompanionTimelineItem] = (0..<8).map { index in
            if index == 3 {
                return .tool(.init(id: "settled-tool", name: "Read", summary: "Read settled",
                                   output: "Read `/workspace/settled.txt`", state: .completed))
            }
            return .message(.init(id: "settled-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                                  text: "Settled row \(index)"))
        }
        let initialTail: [CompanionTimelineItem] = [
            .message(.init(id: "live-reply", role: .assistant, text: "Streaming reply", isStreaming: true)),
            .tool(.init(id: "live-tool-1", name: "Bash", summary: "Checking", output: nil, state: .running))
        ]
        store.apply(.timeline(target, items: settledItems + initialTail, sequence: 2_000, reset: true, sessionID: "isolation"))

        var hostUpdateCount = 0
        let oldHostUpdate = CompanionSettledEnvironmentProbe.onHostUpdate
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in hostUpdateCount += 1 }

        let (window, previous) = try makeKeyWindow()
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionSettledEnvironmentProbe.onHostUpdate = oldHostUpdate
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        // Let initial settled file stats confirm before measuring steady-state updates.
        try await pump(window, cycles: 30)
        hostUpdateCount = 0

        // 1. Live-tail tool upsert: running -> running output -> completed with a brand-new confirmed file path.
        store.apply(.upsert(target, .tool(.init(id: "live-tool-1", name: "Bash", summary: "Checking",
            output: "Running checks...", state: .running)), sequence: 2_001))
        try await pump(window, cycles: 10)
        store.apply(.upsert(target, .tool(.init(id: "live-tool-1", name: "Bash", summary: "Checked",
            output: "Done `/workspace/tail-live.txt`", state: .completed)), sequence: 2_002))
        try await pump(window, cycles: 15)
        XCTAssertEqual(hostUpdateCount, 0,
                       "An in-place tool upsert in the live tail (including new file-stat confirmation) must cause 0 settled host updates")

        // 2. store.hosts publish: bystander status tick + helper agent appearing and disappearing.
        var updatedHosts = hosts
        let helper = CompanionAgent(
            id: CompanionTarget(hostID: target.hostID, projectID: "__dispatcher__", agentID: "helper-bystander-1"),
            name: "Bystander Helper",
            subtitle: "",
            status: .approval
        )
        if !updatedHosts.isEmpty, !updatedHosts[0].projects.isEmpty {
            updatedHosts[0].projects[0].agents.append(helper)
        }
        store.apply(.hosts(updatedHosts))
        try await pump(window, cycles: 10)
        store.apply(.hosts(hosts))
        try await pump(window, cycles: 10)
        XCTAssertEqual(hostUpdateCount, 0,
                       "A store.hosts publish (bystander status and unreferenced helper add/remove) must cause 0 settled host updates")

        // 3. Streaming chunks + composer draft typing.
        for seq in 2_003...2_008 {
            store.apply(.textDelta(target, messageID: "live-reply", text: " chunk \(seq)", sequence: seq))
            store.setDraft("Typing draft \(seq)", for: target)
        }
        try await pump(window, cycles: 12)
        XCTAssertEqual(hostUpdateCount, 0,
                       "Streaming chunks and composer typing must cause 0 settled host updates")
    }

    // MARK: - 3. Complete Equatable Environment Bridge (Fails if Any Listed Key Stops Reaching Settled Rows)

    func testAllBridgedEnvironmentKeysReachSettledRowsAndUpdateLive() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        let workerID = "env-worker-1"
        var hosts = CompanionPreviewService.hosts(now: .now)
        if !hosts.isEmpty, !hosts[0].projects.isEmpty {
            hosts[0].projects[0].agents.append(.init(
                id: CompanionTarget(hostID: target.hostID, projectID: target.projectID, agentID: workerID),
                name: "Initial Worker",
                subtitle: "",
                status: .idle
            ))
        }
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        // Include a settled routed message referencing `workerID` so senderResolver scoping covers it.
        let routed = CompanionMessage(
            id: "env-routed-0",
            role: .user,
            text: "",
            source: "agent",
            routed: [.init(sender: .init(agentID: workerID, name: "Initial Worker"), text: "Check https://example.test/doc")]
        )
        store.apply(.timeline(target, items: [
            .message(routed),
            .message(.init(id: "env-settled-1", role: .assistant, text: "Settled row")),
            .message(.init(id: "env-tail", role: .assistant, text: "Tail row"))
        ], sequence: 3_000, reset: true, sessionID: "env-bridge"))

        var observed: CompanionSettledEnvironmentProbe.Observed?
        var invokeOpenURL: (@MainActor (URL) -> Void)?
        var openedURLs: [(tag: String, url: URL)] = []

        let oldProbe = CompanionSettledEnvironmentProbe.onSettledRow
        CompanionSettledEnvironmentProbe.onSettledRow = { snapshot, opener in
            observed = snapshot
            invokeOpenURL = opener
        }

        let counterA = AnnexPerformanceCounter(id: .random())
        let counterB = AnnexPerformanceCounter(id: .random())
        let paletteA = CompanionPalette(theme: .clubhouse, dark: false)
        let paletteB = CompanionPalette(theme: .clubhouse, dark: true)

        let driver = SettledEnvironmentTestDriver(
            colorScheme: .light,
            dynamicTypeSize: .large,
            reduceMotion: false,
            legibilityWeight: .regular,
            layoutDirection: .leftToRight,
            scenePhase: .active,
            palette: paletteA,
            performanceCounter: counterA,
            openURLTag: "first",
            onOpenURL: { tag, url in openedURLs.append((tag, url)) }
        )

        let (window, previous) = try makeKeyWindow()
        let envHost = UIHostingController(rootView: SettledEnvironmentTestWrapper(
            driver: driver, store: store, agent: agent
        ))
        window.rootViewController = envHost
        window.makeKeyAndVisible()
        defer {
            CompanionSettledEnvironmentProbe.onSettledRow = oldProbe
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        try await pump(window, cycles: 25)
        let first = try XCTUnwrap(observed, "Settled environment probe must fire inside child UIHostingController")
        XCTAssertEqual(first.colorScheme, .light)
        XCTAssertEqual(first.dynamicTypeSize, .large)
        XCTAssertEqual(first.reduceMotion, UIAccessibility.isReduceMotionEnabled)
        XCTAssertEqual(first.legibilityWeight, .regular)
        XCTAssertEqual(first.layoutDirection, .leftToRight)
        XCTAssertEqual(first.scenePhase, .active)
        XCTAssertEqual(first.palette, paletteA)
        XCTAssertTrue(first.hasContentPresenter)
        XCTAssertTrue(first.hasFullEventPresenter)
        XCTAssertTrue(first.hasMarkdownBlockPresenter)
        XCTAssertEqual(first.senderResolver.resolve(.init(agentID: workerID, name: "Initial Worker"))?.name, "Initial Worker")
        // `CompanionConversationView` installs its own active performance counter when `scenePhase == .active`.
        XCTAssertNotNil(first.performanceCounterID, "Active companionPerformanceCounter must propagate to settled rows")
        XCTAssertNotNil(first.openURLRelayID)
        XCTAssertTrue(first.hasInvalidator)
        XCTAssertTrue(first.hasViewportVisibility)

        let testURL = try XCTUnwrap(URL(string: "https://example.test/one"))
        invokeOpenURL?(testURL)
        XCTAssertEqual(openedURLs.last?.tag, "first")
        XCTAssertEqual(openedURLs.last?.url, testURL)

        // Mutate EVERY writable bridged environment key + referenced sender + replacement openURL handler.
        driver.colorScheme = .dark
        driver.dynamicTypeSize = .accessibility3
        driver.legibilityWeight = .bold
        // Mirror iOS Bold Text trait propagation on the root hosting controller (NavigationStack reads UIKit traits).
        envHost.traitOverrides.legibilityWeight = .bold
        driver.layoutDirection = .rightToLeft
        driver.scenePhase = .inactive
        driver.palette = paletteB
        driver.performanceCounter = counterB
        driver.openURLTag = "second"
        if !hosts.isEmpty, !hosts[0].projects.isEmpty,
           let idx = hosts[0].projects[0].agents.firstIndex(where: { $0.id.agentID == workerID }) {
            hosts[0].projects[0].agents[idx].name = "Updated Worker"
        }
        store.apply(.hosts(hosts))

        try await pump(window, cycles: 25)
        let second = try XCTUnwrap(observed)
        XCTAssertEqual(second.colorScheme, .dark, "colorScheme must propagate to settled rows")
        XCTAssertEqual(second.dynamicTypeSize, .accessibility3, "dynamicTypeSize must propagate to settled rows")
        XCTAssertEqual(second.legibilityWeight, .bold, "legibilityWeight must propagate to settled rows")
        XCTAssertEqual(second.layoutDirection, .rightToLeft, "layoutDirection must propagate to settled rows")
        XCTAssertEqual(second.scenePhase, .inactive, "scenePhase must propagate to settled rows")
        XCTAssertEqual(second.palette, paletteB, "companionPalette (theme) must propagate to settled rows")
        XCTAssertEqual(second.senderResolver.resolve(.init(agentID: workerID, name: "Updated Worker"))?.name, "Updated Worker",
                       "companionSenderResolver updates for referenced senders must propagate to settled rows")
        // When `scenePhase` becomes `.inactive`, `CompanionConversationView` clears its counter; verify nil reaches settled rows.
        XCTAssertNil(second.performanceCounterID, "Cleared companionPerformanceCounter must propagate to settled rows")

        let secondURL = try XCTUnwrap(URL(string: "https://example.test/two"))
        invokeOpenURL?(secondURL)
        XCTAssertEqual(openedURLs.last?.tag, "second", "Live replacement openURL handler must reach settled rows")
        XCTAssertEqual(openedURLs.last?.url, secondURL)
    }

    func testSettledHostBridgePropagatesPerformanceCounterReplacementAndDirectLegibilityWeight() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)

        let counterA = AnnexPerformanceCounter(id: .random())
        let counterB = AnnexPerformanceCounter(id: .random())
        let paletteA = CompanionPalette(theme: .clubhouse, dark: false)

        let directCache = CompanionTranscriptSectionCache(collectsScopeMetadata: true)
        let directEntries: [CompanionTimelineEntry] = [
            .row(.item(.message(.init(id: "direct-0", role: .assistant, text: "Direct settled"))))
        ]
        let directRev = directCache.update(
            entries: directEntries,
            removesLeadingTopPadding: true,
            hintRowID: nil,
            queuePositions: [:],
            target: target,
            entryCapabilities: [],
            entryState: .init(canRetry: false, canRemoveQueued: false, canRespond: false, persistentApprovals: false,
                              hostName: nil, richContentAvailable: false, richContentUnavailableMessage: "", recoveryIsVisible: false)
        )
        let directDriver = SettledEnvironmentTestDriver(
            colorScheme: .light, dynamicTypeSize: .large, reduceMotion: false, legibilityWeight: .regular,
            layoutDirection: .leftToRight, scenePhase: .active, palette: paletteA, performanceCounter: counterA,
            openURLTag: "direct-a", onOpenURL: { _, _ in }
        )

        var observed: CompanionSettledEnvironmentProbe.Observed?
        let oldProbe = CompanionSettledEnvironmentProbe.onSettledRow
        let idA = ObjectIdentifier(counterA)
        let idB = ObjectIdentifier(counterB)
        CompanionSettledEnvironmentProbe.onSettledRow = { snapshot, _ in
            guard snapshot.performanceCounterID == idA || snapshot.performanceCounterID == idB else { return }
            observed = snapshot
        }

        let (window, previous) = try makeKeyWindow()
        window.rootViewController = UIHostingController(rootView: ScrollView {
            DirectBridgeEnvironmentWrapper(
                driver: directDriver, revision: directRev, cache: directCache, store: store, target: target
            )
        })
        window.makeKeyAndVisible()
        defer {
            CompanionSettledEnvironmentProbe.onSettledRow = oldProbe
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let gotA = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return observed?.performanceCounterID == idA && observed?.legibilityWeight == .regular
        }
        XCTAssertTrue(gotA)
        XCTAssertEqual(observed?.performanceCounterID, idA)
        XCTAssertEqual(observed?.legibilityWeight, .regular)

        directDriver.performanceCounter = counterB
        directDriver.legibilityWeight = .bold
        let gotB = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return observed?.performanceCounterID == idB && observed?.legibilityWeight == .bold
        }
        XCTAssertTrue(gotB)
        XCTAssertEqual(observed?.performanceCounterID, idB,
                       "Replacement companionPerformanceCounter must propagate across CompanionSettledHostBridge")
        XCTAssertEqual(observed?.legibilityWeight, .bold,
                       "Direct SwiftUI legibilityWeight environment override must propagate across CompanionSettledHostBridge")
    }

    func testDispatcherChatUsesSettledHostWithZeroRebuildsDuringStreamingAndHostsTicks() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        var hosts = CompanionPreviewService.hosts(now: .now, dispatcher: true)
        store.apply(.hosts(hosts))
        let dispatcher = try XCTUnwrap(hosts.first?.dispatcher?.agent)
        let target = dispatcher.id
        await store.load(target)

        let items: [CompanionTimelineItem] = (0..<8).map { index in
            .message(.init(id: "disp-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Dispatcher settled message \(index)"))
        } + [
            .message(.init(id: "disp-live", role: .assistant, text: "Dispatcher reply", isStreaming: true))
        ]
        store.apply(.timeline(target, items: items, sequence: 8_000, reset: true, sessionID: "disp-settled"))

        var hostUpdateCount = 0
        let oldHostUpdate = CompanionSettledEnvironmentProbe.onHostUpdate
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in hostUpdateCount += 1 }

        let (window, previous) = try makeKeyWindow()
        let hostVC = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: dispatcher)
        }.environment(\.scenePhase, .active))
        window.rootViewController = hostVC
        window.makeKeyAndVisible()
        defer {
            CompanionSettledEnvironmentProbe.onHostUpdate = oldHostUpdate
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        try await pump(window, cycles: 25)
        XCTAssertNotNil(findSettledHostController(in: hostVC), "Dispatcher chat must mount CompanionSettledHostViewController")
        hostUpdateCount = 0

        // Stream chunks + bystander host status ticks -> 0 settled host updates in Dispatcher too.
        for seq in 8_001...8_006 {
            store.apply(.textDelta(target, messageID: "disp-live", text: " delta \(seq)", sequence: seq))
            if !hosts.isEmpty, !hosts[0].projects.isEmpty, !hosts[0].projects[0].agents.isEmpty {
                hosts[0].projects[0].agents[0].status = seq.isMultiple(of: 2) ? .working : .idle
                store.apply(.hosts(hosts))
            }
        }
        try await pump(window, cycles: 15)
        XCTAssertEqual(hostUpdateCount, 0, "Dispatcher streaming and bystander host updates must cause 0 settled host updates")
    }

    /// Regression for P2: unwinding a cancelled old `startLoadDetails` task after `clearDetails()` and starting
    /// a replacement request for the same reference must not clear the replacement's loading state or task tracking.
    func testCancelledLoadDetailsTaskDoesNotClearReplacementLoadingState() async throws {
        let gated = GatedContentMockService()
        let store = CompanionStore(service: gated)
        let target = CompanionPreviewService.target
        var hosts = CompanionPreviewService.hosts(now: .now)
        for index in hosts.indices { hosts[index].richContentAvailable = true }
        store.apply(.hosts(hosts))
        await store.load(target)

        let scope = CompanionOpenURLRelay.Scope(storeIdentity: ObjectIdentifier(store), target: target, archiveSessionID: nil, isArchive: false)
        let relay = CompanionOpenURLRelay(scope: scope)
        let ref = CompanionContentReference.file("/workspace/report.txt")
        let rawKey = CompanionRawPath(ref.id)
        let roots = CompanionContentRoots(paths: ["/workspace"])

        // 1. Start load #1 and wait until it suspends inside `gated.content(...)`.
        relay.startLoadDetails(ref, store: store, archiveRoots: roots, expectedScope: scope)
        for _ in 0..<40 where gated.pendingCount < 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(gated.pendingCount, 1)
        XCTAssertTrue(relay.loadingDetailReferences.contains(rawKey))
        XCTAssertTrue(relay.detailsLoading)

        // 2. Clear details (rotates `detailsEpoch`, cancels task #1) and start replacement load #2 while load #1 is still suspended.
        relay.clearDetails()
        relay.startLoadDetails(ref, store: store, archiveRoots: roots, expectedScope: scope)
        for _ in 0..<40 where gated.pendingCount < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(gated.pendingCount, 2)
        XCTAssertTrue(relay.loadingDetailReferences.contains(rawKey))
        XCTAssertTrue(relay.hasTrackedDetailTask(for: rawKey))

        // 3. Resume OLD load #1 (unwinding as cancelled/error). Replacement load #2 MUST remain tracked & loading!
        gated.resumeFirstWithError()
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(relay.loadingDetailReferences.contains(rawKey),
                      "Old cancelled load unwinding must not remove replacement from loadingDetailReferences")
        XCTAssertTrue(relay.detailsLoading,
                      "Old cancelled load unwinding must not clear detailsLoading while replacement is in flight")
        XCTAssertTrue(relay.hasTrackedDetailTask(for: rawKey),
                      "Old cancelled load unwinding must not evict replacement task from detailTasks")

        // 4. Now finish replacement load #2 and verify state clears cleanly.
        gated.resumeRemainingWithSuccess()
        for _ in 0..<40 where relay.detailsLoading {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(relay.detailsLoading)
        XCTAssertFalse(relay.loadingDetailReferences.contains(rawKey))
        XCTAssertFalse(relay.hasTrackedDetailTask(for: rawKey))
    }

    /// Regression for MEDIUM Finding #4: child `UIHostingController` must sync `userInterfaceStyle`,
    /// `layoutDirection`, `preferredContentSizeCategory`, and `legibilityWeight` on `traitOverrides`.
    func testChildHostingControllerSyncsAllFourUIKitTraitOverrides() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        store.apply(.timeline(target, items: [
            .message(.init(id: "trait-0", role: .assistant, text: "Settled 0")),
            .message(.init(id: "trait-1", role: .assistant, text: "Settled 1")),
            .message(.init(id: "trait-tail", role: .assistant, text: "Tail"))
        ], sequence: 14_000, reset: true, sessionID: "traits"))

        let driver = SettledEnvironmentTestDriver(
            colorScheme: .light, dynamicTypeSize: .large, reduceMotion: false, legibilityWeight: .regular,
            layoutDirection: .leftToRight, scenePhase: .active, palette: CompanionPalette(theme: .clubhouse, dark: false),
            performanceCounter: AnnexPerformanceCounter(id: .random()), openURLTag: "t", onOpenURL: { _, _ in }
        )

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: SettledEnvironmentTestWrapper(driver: driver, store: store, agent: agent))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        try await pump(window, cycles: 25)
        let settledVC = try XCTUnwrap(findSettledHostController(in: host))
        let childHosting = try XCTUnwrap(settledVC.hostingController)

        XCTAssertEqual(childHosting.traitOverrides.userInterfaceStyle, .light)
        XCTAssertEqual(childHosting.traitOverrides.layoutDirection, .leftToRight)
        XCTAssertEqual(childHosting.traitOverrides.preferredContentSizeCategory, .large)
        XCTAssertEqual(childHosting.traitOverrides.legibilityWeight, .regular)

        driver.colorScheme = .dark
        driver.layoutDirection = .rightToLeft
        driver.dynamicTypeSize = .accessibility3
        driver.legibilityWeight = .bold
        host.traitOverrides.legibilityWeight = .bold
        try await pump(window, cycles: 25)

        XCTAssertEqual(childHosting.traitOverrides.userInterfaceStyle, .dark)
        XCTAssertEqual(childHosting.traitOverrides.layoutDirection, .rightToLeft)
        XCTAssertEqual(childHosting.traitOverrides.preferredContentSizeCategory, .accessibilityExtraLarge)
        XCTAssertEqual(childHosting.traitOverrides.legibilityWeight, .bold)
    }

    /// Verifies a burst of `invalidateChildLayout()` callbacks within one main-actor turn coalesces
    /// into a single `sizeThatFits` measurement on the child hosting controller.
    func testInvalidateChildLayoutCoalescesBurstIntoSingleMeasurement() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        store.apply(.timeline(target, items: [
            .message(.init(id: "c-0", role: .user, text: "Earlier prompt")),
            .message(.init(id: "c-1", role: .assistant, text: "Settled response")),
            .message(.init(id: "c-2", role: .assistant, text: "Latest tail"))
        ], sequence: 18_000, reset: true, sessionID: "coalesce-invalidations"))

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        try await pump(window, cycles: 25)
        let settledVC = try XCTUnwrap(findSettledHostController(in: host))
        let before = settledVC.layoutInvalidationMeasureCount
        for _ in 0..<10 {
            settledVC.invalidateChildLayout()
        }
        try await pump(window, cycles: 10)
        XCTAssertEqual(settledVC.layoutInvalidationMeasureCount, before + 1,
                       "A burst of 10 invalidateChildLayout() calls in one turn must coalesce into 1 measurement")
    }

    /// Verifies #1278 per-view redraw counters still observe the settled host (its host updates and
    /// settled row bodies) and `CompanionPerformance.mountedRows`, while streaming chunks in the live
    /// tail do not trigger settled host updates.
    func testSettledHostAndRowBodiesReportToPerformanceCounter() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("settled-perf-\(UUID().uuidString)", isDirectory: true)
        let baseLog = AnnexPerformanceLog(directory: tempDir.appendingPathComponent("base", isDirectory: true))
        let detailedLog = AnnexDetailedPerformanceLog(directory: tempDir.appendingPathComponent("detailed", isDirectory: true))
        let previousPerfEnabled = CompanionPerformance.enabled
        let previousIngress = CompanionPerformance.testWorkspaceIngress
        CompanionPerformance.testWorkspaceIngress = AnnexPerformanceIngress()
        CompanionPerformance.useTestingLogs(base: baseLog, detailed: detailedLog)
        CompanionPerformance.enabled = true
        await CompanionPerformance.activate(true)
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        let preparedCounter = await CompanionPerformance.open(target)
        let counter = try XCTUnwrap(preparedCounter)
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        store.apply(.timeline(target, items: [
            .message(.init(id: "perf-0", role: .user, text: "Settled user message")),
            .message(.init(id: "perf-1", role: .assistant, text: "Settled assistant reply")),
            .tool(.init(id: "perf-tool", name: "Bash", summary: "swift test", output: "line 1\nline 2\nline 3", state: .failed, exitCode: 1)),
            .message(.init(id: "perf-live", role: .assistant, text: "Live chunk 0", isStreaming: true))
        ], sequence: 19_000, reset: true, sessionID: "perf-settled-counters"))

        var hostUpdates = 0
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in hostUpdates += 1 }
        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            CompanionSettledEnvironmentProbe.onHostUpdate = nil
            CompanionPerformance.useTestingLogs(base: nil, detailed: nil)
            CompanionPerformance.testWorkspaceIngress?.setActive(false)
            CompanionPerformance.testWorkspaceIngress = previousIngress
            CompanionPerformance.enabled = previousPerfEnabled
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
            try? FileManager.default.removeItem(at: tempDir)
        }

        try await pump(window, cycles: 35)
        let initialRecord = try XCTUnwrap(counter.take(), "Initial mount must record redraws on AnnexPerformanceCounter")
        XCTAssertGreaterThan(initialRecord.redraws[AnnexPerformanceRecord.Part.transcript.rawValue], 0,
                             "Transcript and settled host updates must be counted in .transcript")
        XCTAssertGreaterThanOrEqual(initialRecord.redraws[AnnexPerformanceRecord.Part.card.rawValue], 4,
                                    "All settled rows and live tail card must report .card redraws through bridged performanceCounter")
        XCTAssertGreaterThanOrEqual(CompanionPerformance.mountedRows[target] ?? 0, 4,
                                    "CompanionPerformance.mountedRows must include rows mounted inside the settled host")

        // Streaming chunks in the live tail must not trigger settled-host updates.
        hostUpdates = 0
        for chunk in 1...5 {
            store.apply(.textDelta(target, messageID: "perf-live", text: " chunk \(chunk)", sequence: 19_000 + chunk))
            try await pump(window, cycles: 6)
        }
        XCTAssertEqual(hostUpdates, 0, "Streaming text deltas must skip settled host updates")
        let streamRecord = try XCTUnwrap(counter.take())
        XCTAssertGreaterThan(streamRecord.redraws[AnnexPerformanceRecord.Part.card.rawValue], 0,
                             "Live tail streaming card bodies must still report .card redraws")

        // Finish the turn so it settles, then run a second turn: during `perf-next` streaming the
        // settled host stays completely quiet (0 updates), and once `perf-next` finishes and settles
        // quietly, `perf-live` promotes into settled and reports both `.transcript` and `.card`.
        store.apply(.streamFinished(target, messageID: "perf-live", sequence: 19_010))
        try await Task.sleep(for: .milliseconds(450))
        try await pump(window, cycles: 12)
        _ = counter.take()
        hostUpdates = 0
        let revisionBeforePromotion = counter.redrawRevision
        store.apply(.upsert(target, .message(.init(id: "perf-next", role: .assistant, text: "Next turn", isStreaming: true)), sequence: 19_011))
        try await pump(window, cycles: 12)
        XCTAssertEqual(hostUpdates, 0, "Next turn's first live chunk must not rebuild the settled host mid-turn")
        store.apply(.streamFinished(target, messageID: "perf-next", sequence: 19_012))
        try await Task.sleep(for: .milliseconds(500))
        try await pump(window, cycles: 15)
        XCTAssertGreaterThan(hostUpdates, 0, "Quiet post-turn promotion into settled must update the settled host")
        XCTAssertGreaterThan(counter.redrawRevision, revisionBeforePromotion,
                             "Settled host update and row bodies must advance counter.redrawRevision for detailed diagnostics")
        let promotedRecord = try XCTUnwrap(counter.take())
        XCTAssertGreaterThan(promotedRecord.redraws[AnnexPerformanceRecord.Part.transcript.rawValue], 0)
        XCTAssertGreaterThan(promotedRecord.redraws[AnnexPerformanceRecord.Part.card.rawValue], 0)
        await CompanionPerformance.activate(false)
    }

    // MARK: - 7. Bounded Active-Turn Window-Start Hold (Commit 2)

    func testActiveTurnWindowHoldPreventsSettledRebuildsOnNewToolInsertionsAndTrimsAtIdle() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        // 180 items > initial 150-entry window so appending rows without the hold would evict settled[0].
        let items: [CompanionTimelineItem] = (0..<180).map { index in
            .message(.init(id: "wh-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Window hold item \(index)."))
        }
        store.apply(.timeline(target, items: items, sequence: 9_000, reset: true, sessionID: "window-hold"))

        var hostUpdateCount = 0
        let oldHostUpdate = CompanionSettledEnvironmentProbe.onHostUpdate
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in hostUpdateCount += 1 }

        let (window, previous) = try makeKeyWindow()
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionSettledEnvironmentProbe.onHostUpdate = oldHostUpdate
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 30)
        XCTAssertNotNil(bookmark.viewport.frames["message:wh-30"],
                        "Idle 150-entry window must start at message:wh-30")

        // Reset counter BEFORE chunk 0: idle-held window start must prevent eviction & promotion on chunk 0 too.
        hostUpdateCount = 0
        store.apply(.upsert(target, .message(.init(id: "wh-stream", role: .assistant, text: "Starting turn", isStreaming: true)), sequence: 9_001))
        try await pump(window, cycles: 20)
        XCTAssertEqual(hostUpdateCount, 0, "First live chunk must cause 0 settled host rebuilds")
        XCTAssertNotNil(bookmark.viewport.frames["message:wh-30"])

        // Insert 4 brand-new tool rows mid-turn interleaved with streaming deltas.
        var seq = 9_002
        for toolIndex in 1...4 {
            let toolID = "wh-new-tool-\(toolIndex)"
            store.apply(.upsert(target, .tool(.init(id: toolID, name: "Bash", summary: "Step \(toolIndex)", output: nil, state: .running)), sequence: seq))
            seq += 1
            store.apply(.textDelta(target, messageID: "wh-stream", text: " progress \(toolIndex)", sequence: seq))
            seq += 1
            try await pump(window, cycles: 8)
            store.apply(.upsert(target, .tool(.init(id: toolID, name: "Bash", summary: "Step \(toolIndex)", output: "done \(toolIndex)", state: .completed)), sequence: seq))
            seq += 1
            try await pump(window, cycles: 8)
        }
        XCTAssertEqual(hostUpdateCount, 0,
                       "First chunk and inserting new tool rows mid-turn in a >150-entry chat must cause 0 settled host rebuilds")
        XCTAssertNotNil(bookmark.viewport.frames["message:wh-30"],
                        "Oldest mounted entry must stay held during the active turn")

        // End the turn cleanly while following: after quiet settle, the hold must release and trim back to shownEntries (150).
        store.apply(.upsert(target, .message(.init(id: "wh-stream", role: .assistant, text: "Finished turn", isStreaming: false)), sequence: seq))
        let trimDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < trimDeadline && bookmark.viewport.frames["message:wh-30"] != nil {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        try await pump(window, cycles: 15)
        XCTAssertLessThanOrEqual(hostUpdateCount, 1, "Quiet post-turn settle must trigger at most 1 settled host rebuild")
        XCTAssertNil(bookmark.viewport.frames["message:wh-30"],
                     "Once the turn settles quietly while following, the window must trim back to the 150-entry budget")
    }

    /// Full realistic turn regression (>150-entry history with settled HTML + unconfirmed file paths):
    /// first live chunk, 4 new wire tool calls through `CompanionChatProjector.liveUpdate` (running -> completed
    /// touching `.swift` and unrelated `.html` files), bystander `store.hosts` snapshots and safety refreshes,
    /// and streaming deltas must trigger 0 settled-host updates during the turn and at most 1 after quiet settle.
    func testFullRealisticTurnWithWireToolsSnapshotAndSafetyRefreshCausesZeroSettledHostRebuilds() async throws {
        let service = SettledHostMockService()
        service.confirmedPaths = ["settled-report.html"]
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let initialHosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(initialHosts))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let sessionID = "realistic-turn-zero-rebuilds"
        var projector = CompanionChatProjector()
        var seq = 1
        func applyWire(_ type: String, data: [String: AnnexJSON], feedStore: Bool = true) {
            let prevSession = projector.sessionID
            let event: AnnexJSON = .object([
                "sessionId": .string(sessionID),
                "seq": .integer(Int64(seq)),
                "type": .string(type),
                "data": .object(data)
            ])
            seq += 1
            projector.apply(event)
            if feedStore {
                store.apply(projector.liveUpdate(for: event, target: target, previousSessionID: prevSession))
            }
        }

        // Seed 180 historical items (>150-entry window) including settled HTML & missing-file references
        // so both `referencedHTMLKeys` and unconfirmed `referencedStatPaths` are non-empty.
        for index in 0..<180 {
            if index == 120 {
                applyWire("agent_message", data: [
                    "messageId": .string("hist-\(index)"),
                    "text": .string("Settled HTML preview `settled-report.html` and missing file `missing-settled.swift`.")
                ], feedStore: false)
            } else if index.isMultiple(of: 2) {
                applyWire("user_message", data: [
                    "messageId": .string("hist-\(index)"),
                    "text": .string("Historical user prompt \(index).")
                ], feedStore: false)
            } else {
                applyWire("agent_message", data: [
                    "messageId": .string("hist-\(index)"),
                    "text": .string("Historical assistant reply \(index).")
                ], feedStore: false)
            }
        }
        store.apply(.timeline(target, items: projector.items, sequence: projector.lastSequence, reset: true, sessionID: sessionID))

        var hostUpdates: [UInt64] = []
        let oldHostUpdate = CompanionSettledEnvironmentProbe.onHostUpdate
        CompanionSettledEnvironmentProbe.onHostUpdate = { rev in hostUpdates.append(rev) }

        let (window, previous) = try makeKeyWindow()
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionSettledEnvironmentProbe.onHostUpdate = oldHostUpdate
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 35)
        XCTAssertNotNil(bookmark.viewport.frames["message:hist-30"],
                        "Precondition: 150-entry idle window starts at hist-30")

        // Reset counter BEFORE chunk 0 so first-chunk eviction, first-chunk promotion, wire tools,
        // htmlRevision/statRevision churn, snapshots, and safety refreshes are ALL measured.
        hostUpdates = []

        // Chunk 0 (turn start): must cause 0 settled-host updates (no eviction, no promotion of hist-179).
        applyWire("agent_message_chunk", data: [
            "messageId": .string("turn-reply"),
            "text": .string("First live chunk of the turn. ")
        ])
        try await pump(window, cycles: 15)
        let updatesAfterChunk0 = hostUpdates.count

        // 4 brand-new wire tool calls (running -> completed) with .swift and unrelated .html paths,
        // interleaved with bystander host snapshots, unchanged safety refreshes, and streaming chunks.
        let toolPaths = [
            "tail-work-1.swift",
            "tail-unrelated-2.html",
            "tail-work-3.swift",
            "tail-work-4.swift"
        ]
        for (i, path) in toolPaths.enumerated() {
            let toolID = "wire-tool-\(i + 1)"
            applyWire("tool_call", data: [
                "toolCallId": .string(toolID),
                "title": .string("Edit"),
                "status": .string("in_progress"),
                "rawInput": .object(["file_path": .string(path)])
            ])
            try await pump(window, cycles: 8)

            // Bystander host snapshot + safety refresh with no real change to this chat.
            var snapshotHosts = initialHosts
            if snapshotHosts[0].projects[0].agents.count > 1 {
                snapshotHosts[0].projects[0].agents[1].status = i.isMultiple(of: 2) ? .working : .idle
            }
            store.apply(.hosts(snapshotHosts))
            store.apply(.hosts(snapshotHosts))
            try await pump(window, cycles: 6)

            applyWire("agent_message_chunk", data: [
                "messageId": .string("turn-reply"),
                "text": .string("Streaming delta after tool \(i + 1). ")
            ])
            try await pump(window, cycles: 6)

            applyWire("tool_call_update", data: [
                "toolCallId": .string(toolID),
                "title": .string("Edit"),
                "status": .string("completed"),
                "rawInput": .object(["file_path": .string(path)]),
                "rawOutput": .string("Updated `\(path)`")
            ])
            try await pump(window, cycles: 10)
        }

        let updatesDuringTurn = hostUpdates.count
        XCTAssertEqual(updatesAfterChunk0, 0,
                       "First live chunk must cause 0 settled-host updates (got \(updatesAfterChunk0))")
        XCTAssertEqual(updatesDuringTurn, 0,
                       "Entire realistic turn (first chunk, 4 wire tools, snapshots, safety refreshes) must cause 0 settled-host updates (got \(updatesDuringTurn), revisions=\(hostUpdates))")
        XCTAssertNotNil(bookmark.viewport.frames["message:hist-30"],
                        "Idle-held window start must remain intact throughout the entire turn")

        // End the turn via real wire `turn_ended` (`.timeline(reset: false, sameSession)`):
        // must NOT bump `historyRevision` or reset `splitState` immediately; wait for quiet post-turn settle.
        let historyRevBeforeTurnEnd = store.conversation(for: target).historyRevision
        applyWire("turn_ended", data: ["stopReason": .string("end_turn")])
        XCTAssertEqual(store.conversation(for: target).historyRevision, historyRevBeforeTurnEnd,
                       "Same-session wire turn_ended continuing the list must not bump historyRevision")
        try await pump(window, cycles: 6)
        XCTAssertEqual(hostUpdates.count, 0,
                       "turn_ended must defer promotion/trim until the quiet settle window elapses (got \(hostUpdates.count))")
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline && bookmark.viewport.frames["message:hist-30"] != nil {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        try await pump(window, cycles: 15)
        XCTAssertEqual(hostUpdates.count, 1,
                       "After the turn ends, quiet settle + trim must cause exactly 1 settled-host update (got \(hostUpdates.count))")
        XCTAssertNil(bookmark.viewport.frames["message:hist-30"],
                     "Quiet settle after turn end must trim the window back to the 150-entry budget")
    }

    /// Guardrail #1: verifies `CompanionChatProjector.liveUpdate` tool `.upsert` fast-path produces
    /// the exact same store state as `.timeline` for approval-pending tools, running -> completed
    /// transitions, out-of-order sequences, and falls back to `.timeline` when the tool is absent or
    /// the session changes.
    func testWireToolUpsertRouteMatchesTimelineForApprovalCompletionOutOfOrderAndFallback() {
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        let upsertStore = CompanionStore(service: CompanionPreviewService())
        let timelineStore = CompanionStore(service: CompanionPreviewService())
        upsertStore.apply(.hosts(hosts))
        timelineStore.apply(.hosts(hosts))
        defer { upsertStore.stop(); timelineStore.stop() }

        let sessionA = "tool-parity-A"
        var projector = CompanionChatProjector()
        let seedEvent: AnnexJSON = .object([
            "sessionId": .string(sessionA),
            "seq": .integer(1),
            "type": .string("agent_message"),
            "data": .object(["messageId": .string("m0"), "text": .string("Start")])
        ])
        projector.apply(seedEvent)
        let seedTimeline = CompanionEvent.timeline(target, items: projector.items, sequence: projector.lastSequence, reset: true, sessionID: sessionA)
        upsertStore.apply(seedTimeline)
        timelineStore.apply(seedTimeline)

        // 1. Tool needing approval (`status: "pending"` -> `awaitsApproval == true`),
        // 2. Actual `permission_request` approval + `permission_resolved`,
        // 3. Running update,
        // 4. Out-of-order older event (seq 2 after seq 5),
        // 5. Completion (`status: "completed"`) with file path.
        let events: [(event: AnnexJSON, expectsUpsert: Bool)] = [
            (.object([
                "sessionId": .string(sessionA), "seq": .integer(2), "type": .string("tool_call"),
                "data": .object([
                    "toolCallId": .string("t-appr"), "title": .string("Bash"), "status": .string("pending"),
                    "rawInput": .object(["command": .string("rm -rf /tmp/demo")])
                ])
            ]), true),
            (.object([
                "sessionId": .string(sessionA), "seq": .integer(3), "type": .string("permission_request"),
                "data": .object([
                    "requestId": .string("req-1"), "toolCallId": .string("t-appr"),
                    "toolName": .string("Bash"), "summary": .string("Allow rm -rf /tmp/demo"),
                    "options": .array([.object(["id": .string("allow"), "label": .string("Allow once"), "kind": .string("allow_once")])])
                ])
            ]), false),
            (.object([
                "sessionId": .string(sessionA), "seq": .integer(4), "type": .string("permission_resolved"),
                "data": .object(["requestId": .string("req-1"), "decision": .string("allow")])
            ]), false),
            (.object([
                "sessionId": .string(sessionA), "seq": .integer(5), "type": .string("tool_call_update"),
                "data": .object([
                    "toolCallId": .string("t-appr"), "title": .string("Bash"), "status": .string("in_progress"),
                    "rawOutput": .string("running...")
                ])
            ]), true),
            // Out-of-order stale sequence: must be ignored identically by both routes.
            (.object([
                "sessionId": .string(sessionA), "seq": .integer(2), "type": .string("tool_call_update"),
                "data": .object([
                    "toolCallId": .string("t-appr"), "title": .string("Bash"), "status": .string("failed"),
                    "error": .string("stale out-of-order failure")
                ])
            ]), true),
            (.object([
                "sessionId": .string(sessionA), "seq": .integer(6), "type": .string("tool_call_update"),
                "data": .object([
                    "toolCallId": .string("t-appr"), "title": .string("Bash"), "status": .string("completed"),
                    "rawOutput": .string("Wrote `/repo/out.swift`")
                ])
            ]), true)
        ]

        for (event, expectsUpsert) in events {
            let prevSession = projector.sessionID
            let prevRev = upsertStore.conversation(for: target).historyRevision
            projector.apply(event)
            let live = projector.liveUpdate(for: event, target: target, previousSessionID: prevSession)
            if expectsUpsert {
                if case .upsert(_, .tool, _, _) = live {} else {
                    XCTFail("Expected same-session tool event to route through .upsert, got \(live)")
                }
            } else {
                if case .timeline = live {} else {
                    XCTFail("Expected approval interaction event to route through .timeline, got \(live)")
                }
            }
            upsertStore.apply(live)
            XCTAssertEqual(upsertStore.conversation(for: target).historyRevision, prevRev,
                           "Same-session tool .upsert and list-continuing approval events must not bump historyRevision")
            timelineStore.apply(.timeline(target, items: projector.items, sequence: projector.lastSequence, reset: false, sessionID: projector.sessionID))
            XCTAssertEqual(upsertStore.conversation(for: target).items, timelineStore.conversation(for: target).items)
            XCTAssertEqual(upsertStore.homeDecisionItems[target], timelineStore.homeDecisionItems[target])
            XCTAssertEqual(upsertStore.conversationState(for: target).completedToolFilePaths,
                           timelineStore.conversationState(for: target).completedToolFilePaths)
        }

        // Verify approval resolved cleanly and tool completed without out-of-order corruption.
        let finalTool = upsertStore.conversation(for: target).items.compactMap { item -> CompanionTool? in
            if case .tool(let t) = item { return t }; return nil
        }.last
        XCTAssertEqual(finalTool?.state, .completed)
        XCTAssertEqual(finalTool?.awaitsApproval, false)
        XCTAssertEqual(finalTool?.output, "Wrote `/repo/out.swift`")
        let finalApproval = upsertStore.conversation(for: target).items.compactMap { item -> CompanionApproval? in
            if case .approval(let a) = item { return a }; return nil
        }.last
        XCTAssertEqual(finalApproval?.resolution, .allowed)

        // Fallback checks: missing tool in projector (malformed/unapplied) or session change must fall back to `.timeline`.
        let missingToolEvent: AnnexJSON = .object([
            "sessionId": .string(sessionA), "seq": .integer(5), "type": .string("tool_call_update"),
            "data": .object(["toolCallId": .string("never-applied"), "status": .string("completed")])
        ])
        let missingFallback = projector.liveUpdate(for: missingToolEvent, target: target, previousSessionID: sessionA)
        if case .timeline = missingFallback {} else {
            XCTFail("Tool absent from projector items must fall back to .timeline")
        }

        let newSessionEvent: AnnexJSON = .object([
            "sessionId": .string("tool-parity-B"), "seq": .integer(1), "type": .string("tool_call"),
            "data": .object(["toolCallId": .string("t-b"), "title": .string("Read"), "status": .string("in_progress")])
        ])
        let prevSessionBeforeB = projector.sessionID
        projector.apply(newSessionEvent)
        let sessionFallback = projector.liveUpdate(for: newSessionEvent, target: target, previousSessionID: prevSessionBeforeB)
        if case .timeline(_, _, _, let reset, let sid, _) = sessionFallback {
            XCTAssertTrue(reset)
            XCTAssertEqual(sid, "tool-parity-B")
        } else {
            XCTFail("Session change on tool_call must fall back to reset .timeline")
        }
    }

    /// Review Fix #1 & #4: real wire `turn_ended` arriving while the user is actively typing must
    /// defer promotion/trim until typing stops for the cooldown; dragging inside the 350 ms window
    /// after `turn_ended` must not promote mid-drag and must settle cleanly once the gesture ends.
    func testWireTurnEndedWhileTypingAndScrollingDefersSettleUntilCooldownAndGestureEnd() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let sessionID = "wire-turn-typing-scroll"
        var projector = CompanionChatProjector()
        var seq = 1
        func applyWire(_ type: String, data: [String: AnnexJSON], feedStore: Bool = true) {
            let prevSession = projector.sessionID
            let event: AnnexJSON = .object([
                "sessionId": .string(sessionID), "seq": .integer(Int64(seq)),
                "type": .string(type), "data": .object(data)
            ])
            seq += 1
            projector.apply(event)
            if feedStore {
                store.apply(projector.liveUpdate(for: event, target: target, previousSessionID: prevSession))
            }
        }

        for index in 0..<180 {
            applyWire(index.isMultiple(of: 2) ? "user_message" : "agent_message", data: [
                "messageId": .string("ts-\(index)"),
                "text": .string("Typing and scroll defer item \(index).")
            ], feedStore: false)
        }
        store.apply(.timeline(target, items: projector.items, sequence: projector.lastSequence, reset: true, sessionID: sessionID))

        var hostUpdates = 0
        let oldHostUpdate = CompanionSettledEnvironmentProbe.onHostUpdate
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in hostUpdates += 1 }

        let (window, previous) = try makeKeyWindow()
        let hostVC = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = hostVC
        window.makeKeyAndVisible()
        defer {
            window.endEditing(true)
            CompanionSettledEnvironmentProbe.onHostUpdate = oldHostUpdate
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 35)
        XCTAssertNotNil(bookmark.viewport.frames["message:ts-30"])

        func findTextView(in view: UIView) -> UITextView? {
            (view as? UITextView) ?? view.subviews.lazy.compactMap(findTextView(in:)).first
        }
        let editor = try XCTUnwrap(findTextView(in: window))

        // Part A: real wire `turn_ended` while actively typing in the composer.
        hostUpdates = 0
        XCTAssertTrue(editor.becomeFirstResponder())
        try await pump(window, cycles: 8)
        applyWire("agent_message_chunk", data: ["messageId": .string("ts-turn-1"), "text": .string("Turn 1 live.")])
        try await pump(window, cycles: 10)
        // Start typing right as `turn_ended` arrives, then keep typing past the 350 ms quiet delay.
        editor.insertText("h")
        applyWire("turn_ended", data: ["stopReason": .string("end_turn")])
        for ch in ["e", "l", "l", "o"] {
            try await Task.sleep(for: .milliseconds(200))
            editor.insertText(ch)
            window.layoutIfNeeded()
        }
        XCTAssertEqual(store.drafts[target], "hello", "Precondition: composer edits must reach the draft binding")
        XCTAssertEqual(hostUpdates, 0,
                       "Real wire turn_ended while typing must cause 0 settled-host updates during active typing")
        XCTAssertNotNil(bookmark.viewport.frames["message:ts-30"],
                        "Window hold must stay intact while typing continues after turn_ended")

        // Stop typing and wait past the 800 ms typing cooldown + 350 ms quiet settle -> exactly 1 rebuild.
        editor.resignFirstResponder()
        let settleDeadline = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < settleDeadline && bookmark.viewport.frames["message:ts-30"] != nil {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        try await pump(window, cycles: 12)
        XCTAssertEqual(hostUpdates, 1,
                       "Once typing stops for the cooldown, quiet settle must trigger exactly 1 settled-host update")
        XCTAssertNil(bookmark.viewport.frames["message:ts-30"])

        // Part B: dragging inside the 350 ms window after `turn_ended` must NOT promote mid-drag.
        hostUpdates = 0
        applyWire("agent_message_chunk", data: ["messageId": .string("ts-turn-2"), "text": .string("Turn 2 live.")])
        try await pump(window, cycles: 10)
        applyWire("turn_ended", data: ["stopReason": .string("end_turn")])
        try await Task.sleep(for: .milliseconds(100))

        // Simulate an active user drag starting inside the 350 ms quiet window.
        bookmark.viewport.isInteracting = true
        let currentOffset = bookmark.viewport.metrics?.normalizedOffset ?? 0
        bookmark.viewport.gesture.begin(at: currentOffset)
        let scrollView = try XCTUnwrap(findScrollView(in: hostVC.view))
        // Drag up slightly while interacting so `followLatest` flips to false mid-drag.
        scrollView.setContentOffset(CGPoint(x: 0, y: max(0, scrollView.contentOffset.y - 250)), animated: false)
        try await Task.sleep(for: .milliseconds(450))
        try await pump(window, cycles: 12)
        XCTAssertEqual(hostUpdates, 0,
                       "Dragging inside the 350 ms post-turn window must not promote or rebuild the settled host mid-drag")

        // End the gesture: tail hold can now settle cleanly without throwing an error or shifting above.
        bookmark.viewport.isInteracting = false
        bookmark.viewport.gesture.end()
        try await pump(window, cycles: 10)
    }

    /// Review Fix #2: a new turn arriving just before the 350 ms quiet-settle wake must abort the
    /// release with 0 settled-host updates, keep the hold through the second turn, and settle once
    /// after the second turn finishes.
    func testNewTurnLandingJustBeforeQuietSettleWakeAbortsReleaseWithZeroRebuilds() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let sessionID = "near-wake-turn"
        var projector = CompanionChatProjector()
        var seq = 1
        func applyWire(_ type: String, data: [String: AnnexJSON], feedStore: Bool = true) {
            let prevSession = projector.sessionID
            let event: AnnexJSON = .object([
                "sessionId": .string(sessionID), "seq": .integer(Int64(seq)),
                "type": .string(type), "data": .object(data)
            ])
            seq += 1
            projector.apply(event)
            if feedStore {
                store.apply(projector.liveUpdate(for: event, target: target, previousSessionID: prevSession))
            }
        }

        for index in 0..<180 {
            applyWire(index.isMultiple(of: 2) ? "user_message" : "agent_message", data: [
                "messageId": .string("nw-\(index)"),
                "text": .string("Near-wake item \(index).")
            ], feedStore: false)
        }
        store.apply(.timeline(target, items: projector.items, sequence: projector.lastSequence, reset: true, sessionID: sessionID))

        var hostUpdates = 0
        let oldHostUpdate = CompanionSettledEnvironmentProbe.onHostUpdate
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in hostUpdates += 1 }

        let (window, previous) = try makeKeyWindow()
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionSettledEnvironmentProbe.onHostUpdate = oldHostUpdate
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 35)
        XCTAssertNotNil(bookmark.viewport.frames["message:nw-30"])

        hostUpdates = 0
        applyWire("agent_message_chunk", data: ["messageId": .string("nw-turn-1"), "text": .string("Turn 1")])
        try await pump(window, cycles: 8)
        applyWire("turn_ended", data: ["stopReason": .string("end_turn")])
        // Wait ~280 ms (just before the 350 ms quiet-settle wake), then land Turn 2 immediately.
        try await Task.sleep(for: .milliseconds(280))
        applyWire("agent_message_chunk", data: ["messageId": .string("nw-turn-2"), "text": .string("Turn 2 landed before wake")])
        try await Task.sleep(for: .milliseconds(300))
        try await pump(window, cycles: 15)

        XCTAssertEqual(hostUpdates, 0,
                       "A new turn landing right before the quiet-settle wake must abort release with 0 settled-host updates")
        XCTAssertNotNil(bookmark.viewport.frames["message:nw-30"],
                        "Held window start must stay intact across the aborted wake and second turn")

        // End Turn 2 and verify quiet settle completes once with exactly 1 rebuild.
        applyWire("turn_ended", data: ["stopReason": .string("end_turn")])
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline && bookmark.viewport.frames["message:nw-30"] != nil {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        try await pump(window, cycles: 12)
        XCTAssertEqual(hostUpdates, 1,
                       "After the second turn finishes and settles quietly, exactly 1 settled-host update must run")
    }
}
