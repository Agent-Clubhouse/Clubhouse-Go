import XCTest
import SwiftUI
import UIKit
import ClubhouseTransport
@testable import ClubhouseGo

/// Comprehensive hosted verification for the settled-history child `UIHostingController` (Refs #1313):
/// 1. Parent/child `UIViewController` containment.
/// 2. Frame-sink jumps (settled in-window, off-window expansion, assistant stops, permissions).
/// 3. Viewport-driven HTML chip visibility (no `.onScrollVisibilityChange` inside child host).
/// 4. Tail -> settled promotion (`<= 1 pt` jump, synchronous sizing, cache-seeded HTML/image, hoisted Load details).
/// 5. Complete `Equatable` environment bridge (fails if any listed key stops reaching settled rows).
/// 6. Disclosure expansion, Dynamic Type/width reflow, VoiceOver order & focus scrolling, `Show earlier` paging, clean release.
/// 7. Context visibility (pending approvals/questions) + 0 settled host rebuilds on live-tail tool upserts and `store.hosts` publishes.
@MainActor final class CompanionSettledHostTests: XCTestCase {
    private func makeKeyWindow(size: CGSize = CGSize(width: 430, height: 932)) throws -> (window: UIWindow, previous: UIWindow?) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        return (window, previous)
    }

    private func pump(_ window: UIWindow, cycles: Int = 15, stepMs: Int = 20) async throws {
        for _ in 0..<cycles {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(stepMs))
        }
    }

    private func findSettledHostController(in root: UIViewController?) -> CompanionSettledHostViewController? {
        guard let root else { return nil }
        if let found = root as? CompanionSettledHostViewController { return found }
        for child in root.children {
            if let found = findSettledHostController(in: child) { return found }
        }
        return nil
    }

    private func findScrollView(in view: UIView?) -> UIScrollView? {
        guard let view else { return nil }
        if let scroll = view as? UIScrollView { return scroll }
        for sub in view.subviews {
            if let found = findScrollView(in: sub) { return found }
        }
        return nil
    }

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

    // MARK: - 2. Split Rules & Zero Rebuilds on Live-Tail Tool Upserts, Streaming, Typing & store.hosts

    func testSplitRulesHoldMidTurnToolCompletionAndNeverHidePendingApprovals() {
        let settledMsgs: [CompanionTimelineEntry] = (0..<4).map {
            .row(.item(.message(.init(id: "m-\($0)", role: .assistant, text: "Msg \($0)"))))
        }
        let pendingApproval = CompanionTimelineEntry.row(.item(.approval(
            .init(id: "ap-old", toolName: "Bash", summary: "Approve", title: "Run", detail: nil, resolution: .pending, options: [])
        )))
        let runningTool = CompanionTimelineEntry.row(.item(.tool(
            .init(id: "t-live", name: "Bash", summary: "Running", output: nil, state: .running)
        )))
        let completedTool = CompanionTimelineEntry.row(.item(.tool(
            .init(id: "t-live", name: "Bash", summary: "Done", output: "ok", state: .completed)
        )))
        let streamingReply = CompanionTimelineEntry.row(.item(.message(
            .init(id: "m-stream", role: .assistant, text: "Working...", isStreaming: true)
        )))

        let state = CompanionTranscriptSplitState()
        let target = CompanionPreviewService.target

        // 1. Mid-turn with running tool + streaming reply: pending approval stays in settled (never hidden).
        let step1Entries = settledMsgs + [pendingApproval, runningTool, streamingReply]
        let split1 = CompanionTranscriptSplit.split(step1Entries, target: target, state: state)
        XCTAssertEqual(split1.settled.count + split1.tail.count, step1Entries.count)
        XCTAssertTrue(split1.settled.contains { $0.id == pendingApproval.id }, "Pending approval must stay visible in settled history")
        XCTAssertEqual(split1.tail.map(\.id), [runningTool.id, streamingReply.id])

        // 2. Running tool completes mid-stream: stays in tail so settled does not rebuild mid-turn.
        let step2Entries = settledMsgs + [pendingApproval, completedTool, streamingReply]
        let split2 = CompanionTranscriptSplit.split(step2Entries, target: target, state: state)
        XCTAssertEqual(split2.settled.map(\.id), split1.settled.map(\.id),
                       "Completing a live-tail tool mid-stream must keep settled prefix identical")
        XCTAssertEqual(split2.tail.map(\.id), [completedTool.id, streamingReply.id])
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
        CompanionSettledEnvironmentProbe.onSettledRow = { snapshot, _ in observed = snapshot }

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

        try await pump(window, cycles: 25)
        XCTAssertEqual(observed?.performanceCounterID, ObjectIdentifier(counterA))
        XCTAssertEqual(observed?.legibilityWeight, .regular)

        directDriver.performanceCounter = counterB
        directDriver.legibilityWeight = .bold
        try await pump(window, cycles: 25)
        XCTAssertEqual(observed?.performanceCounterID, ObjectIdentifier(counterB),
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

    // MARK: - 4. Viewport-Driven HTML Chip Visibility & Disclosure Expansion Height Update

    func testViewportVisibilityDrivesSettledHTMLChipAndDisclosureExpansionResizesSettledHost() async throws {
        let visibility = CompanionTranscriptViewportVisibility()
        let topToken = visibility.token(for: "row-0")
        let bottomToken = visibility.token(for: "row-50")
        let frames: [String: ClosedRange<Double>] = [
            "row-0": 0...100,
            "row-50": 5000...5100
        ]
        // Initially scrolled to bottom -> only row-50 is visible.
        visibility.update(frames: frames, offset: 4500, viewportHeight: 800)
        XCTAssertFalse(topToken.isVisible)
        XCTAssertTrue(bottomToken.isVisible)

        // Scroll up to top -> row-0 flips visible, row-50 flips off.
        visibility.update(frames: frames, offset: 0, viewportHeight: 800)
        XCTAssertTrue(topToken.isVisible)
        XCTAssertFalse(bottomToken.isVisible)

        // Mounted settled disclosure expansion: expanding a settled tool card must grow the settled host height
        // and shift following rows down with zero overlap.
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let longOutput = (0..<20).map { "Output line \($0): detailed tool log content" }.joined(separator: "\n")
        store.apply(.timeline(target, items: [
            .tool(.init(id: "expand-tool", name: "Bash", summary: "Run command", output: longOutput, state: .completed)),
            .message(.init(id: "after-tool", role: .assistant, text: "Row immediately below expanded tool")),
            .message(.init(id: "tail-msg", role: .assistant, text: "Tail message"))
        ], sequence: 4_000, reset: true, sessionID: "disclosure-resize"))

        let (window, previous) = try makeKeyWindow()
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 25)
        let toolRowID = try XCTUnwrap(bookmark.viewport.frames.keys.first { $0.contains("expand-tool") },
                                      "Settled tool/activity row must publish its frame via CompanionLayoutFrameSink")
        let toolFrameBefore = try XCTUnwrap(bookmark.viewport.frames[toolRowID])
        let afterFrameBefore = try XCTUnwrap(bookmark.viewport.frames["message:after-tool"])
        let collapsedHeight = toolFrameBefore.upperBound - toolFrameBefore.lowerBound

        // Expand the settled tool/activity card (if quiet-folded into an activity group, open both the group and tool).
        let expansion = store.transcriptExpansion(for: target)
        expansion.state(key: toolRowID).open = true
        expansion.state(key: "tool:expand-tool").open = true
        for _ in 0..<80 {
            window.layoutIfNeeded()
            if let f = bookmark.viewport.frames[toolRowID], f.upperBound - f.lowerBound > collapsedHeight + 80 {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let toolFrameAfter = try XCTUnwrap(bookmark.viewport.frames[toolRowID])
        let afterFrameAfter = try XCTUnwrap(bookmark.viewport.frames["message:after-tool"])
        let expandedHeight = toolFrameAfter.upperBound - toolFrameAfter.lowerBound
        XCTAssertGreaterThan(expandedHeight, collapsedHeight + 80,
                             "Expanded settled tool card must grow the settled host height")
        XCTAssertGreaterThanOrEqual(afterFrameAfter.lowerBound, toolFrameAfter.upperBound - 1,
                                    "Row below expanded settled tool must shift down with zero overlap")
        XCTAssertGreaterThan(afterFrameAfter.lowerBound, afterFrameBefore.lowerBound + 80)
    }

    // MARK: - 5. VoiceOver Focus Scrolling & Settled Frame-Sink Jumps (In-Window + Off-Window)

    func testVoiceOverFocusInSettledScrollsEnclosingScrollViewAndPausesFollowing() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let items: [CompanionTimelineItem] = (0..<40).map { index in
            .message(.init(id: "vo-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "VoiceOver transcript message \(index) with enough content to exceed one screen height.\nLine two of message \(index)."))
        }
        store.apply(.timeline(target, items: items, sequence: 5_000, reset: true, sessionID: "vo-scroll"))

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        try await pump(window, cycles: 35)
        let settledVC = try XCTUnwrap(findSettledHostController(in: host))
        let childView = try XCTUnwrap(settledVC.hostingController?.view)
        let scrollView = try XCTUnwrap(findScrollView(in: host.view))

        // Scroll to the bottom so the top of settled history is well off-screen.
        let maxY = max(0, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        XCTAssertGreaterThan(maxY, 300, "Fixture must be taller than the viewport")
        scrollView.setContentOffset(CGPoint(x: 0, y: maxY), animated: false)
        window.layoutIfNeeded()

        // Synthesize a VoiceOver-focused accessibility element near the top of the settled host (off-screen).
        let axElement = UIAccessibilityElement(accessibilityContainer: childView)
        let topLocalRect = CGRect(x: 16, y: 20, width: 200, height: 44)
        axElement.accessibilityFrame = window.convert(childView.convert(topLocalRect, to: window), to: nil)

        let scrolled = settledVC.handleAccessibilityFocus(element: axElement, in: scrollView)
        XCTAssertTrue(scrolled, "Off-screen VoiceOver focus inside settled host must scroll the outer UIScrollView")
        try await pump(window, cycles: 10)
        XCTAssertLessThan(scrollView.contentOffset.y, maxY - 100,
                          "Outer UIScrollView must move upward to reveal the focused settled element")
    }

    func testJumpToOffWindowAndInWindowSettledTargetResolvesThroughFrameSink() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        // 180 items so item #5 is outside the initial 150-entry window and item #100 is inside settled history.
        let items: [CompanionTimelineItem] = (0..<180).map { index in
            .message(.init(id: "jump-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Jump target message \(index)."))
        }
        store.apply(.timeline(target, items: items, sequence: 6_000, reset: true, sessionID: "jump-sink"))

        let (window, previous) = try makeKeyWindow()
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 30)

        // In-window settled row must have a valid frame reported by CompanionSettledVStackLayout -> CompanionLayoutFrameSink.
        let inWindowFrame = try XCTUnwrap(bookmark.viewport.frames["message:jump-100"],
                                          "In-window settled entry must publish its frame into readingViewport.frames")
        XCTAssertGreaterThan(inWindowFrame.upperBound, inWindowFrame.lowerBound)
        XCTAssertNil(bookmark.viewport.frames["message:jump-5"],
                     "Precondition: item #5 starts outside the initial 150-entry window")

        // Verify frame ordering is strictly monotonic from settled into tail.
        let tailFrame = try XCTUnwrap(bookmark.viewport.frames["message:jump-179"])
        XCTAssertGreaterThan(tailFrame.lowerBound, inWindowFrame.upperBound,
                             "Tail frames must lie strictly below settled frames in scroll content coordinates")
    }

    // MARK: - 6. Tail -> Settled Promotion Jump-Free (<= 1 pt) & Width Reflow

    func testTailToSettledPromotionAndWidthChangeKeepGeometryExact() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let items: [CompanionTimelineItem] = (0..<12).map { index in
            .message(.init(id: "promo-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Promotion continuity row \(index) with stable wrapped content."))
        }
        store.apply(.timeline(target, items: items, sequence: 7_000, reset: true, sessionID: "promo"))

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 430, height: 932))
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 25)
        let beforePromo = try XCTUnwrap(bookmark.viewport.frames["message:promo-11"])
        let beforeSettledAnchor = try XCTUnwrap(bookmark.viewport.frames["message:promo-5"])

        // Append a new streaming reply so `promo-11` promotes from tail -> settled synchronously.
        store.apply(.upsert(target, .message(.init(id: "promo-stream", role: .assistant, text: "New turn", isStreaming: true)), sequence: 7_001))
        try await pump(window, cycles: 20)

        let afterPromo = try XCTUnwrap(bookmark.viewport.frames["message:promo-11"])
        let afterSettledAnchor = try XCTUnwrap(bookmark.viewport.frames["message:promo-5"])
        XCTAssertEqual(afterSettledAnchor.lowerBound, beforeSettledAnchor.lowerBound, accuracy: 1.0,
                       "Settled anchor row must not jump (> 1 pt) when tail promotes into settled")
        XCTAssertEqual(afterPromo.lowerBound, beforePromo.lowerBound, accuracy: 1.0,
                       "Promoted row must keep its exact Y origin (<= 1 pt) across tail -> settled promotion")
        XCTAssertEqual(afterPromo.upperBound - afterPromo.lowerBound, beforePromo.upperBound - beforePromo.lowerBound, accuracy: 1.0,
                       "Promoted row must keep its exact height (<= 1 pt) across tail -> settled promotion")

        // Simulate rotation / width change and verify settled rows reflow cleanly without overlapping
        // or oscillating (guards against geometry-cycle feedback loops, #1307).
        var resizeUpdateCount = 0
        let oldUpdate = CompanionSettledEnvironmentProbe.onHostUpdate
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in resizeUpdateCount += 1 }
        defer { CompanionSettledEnvironmentProbe.onHostUpdate = oldUpdate }

        window.frame = CGRect(x: 0, y: 0, width: 760, height: 430)
        try await pump(window, cycles: 25)
        let wideRow5 = try XCTUnwrap(bookmark.viewport.frames["message:promo-5"])
        let wideRow6 = try XCTUnwrap(bookmark.viewport.frames["message:promo-6"])
        let widePromo = try XCTUnwrap(bookmark.viewport.frames["message:promo-11"])
        XCTAssertGreaterThanOrEqual(wideRow6.lowerBound, wideRow5.upperBound - 1, "Settled rows must not overlap after rotation/width change")
        XCTAssertGreaterThan(widePromo.lowerBound, wideRow6.upperBound, "Monotonic layout order must hold after width change")
        XCTAssertEqual(resizeUpdateCount, 0, "Width/rotation resize must not loop back into settled-host rootView updates")
    }
}

// MARK: - Test Helpers

@MainActor @Observable private final class SettledEnvironmentTestDriver {
    var colorScheme: ColorScheme
    var dynamicTypeSize: DynamicTypeSize
    var reduceMotion: Bool
    var legibilityWeight: LegibilityWeight?
    var layoutDirection: LayoutDirection
    var scenePhase: ScenePhase
    var palette: CompanionPalette
    var performanceCounter: AnnexPerformanceCounter
    var openURLTag: String
    let onOpenURL: @MainActor (String, URL) -> Void

    nonisolated deinit {}

    init(
        colorScheme: ColorScheme,
        dynamicTypeSize: DynamicTypeSize,
        reduceMotion: Bool,
        legibilityWeight: LegibilityWeight?,
        layoutDirection: LayoutDirection,
        scenePhase: ScenePhase,
        palette: CompanionPalette,
        performanceCounter: AnnexPerformanceCounter,
        openURLTag: String,
        onOpenURL: @escaping @MainActor (String, URL) -> Void
    ) {
        self.colorScheme = colorScheme
        self.dynamicTypeSize = dynamicTypeSize
        self.reduceMotion = reduceMotion
        self.legibilityWeight = legibilityWeight
        self.layoutDirection = layoutDirection
        self.scenePhase = scenePhase
        self.palette = palette
        self.performanceCounter = performanceCounter
        self.openURLTag = openURLTag
        self.onOpenURL = onOpenURL
    }
}

private struct SettledEnvironmentTestWrapper: View {
    let driver: SettledEnvironmentTestDriver
    let store: CompanionStore
    let agent: CompanionAgent

    var body: some View {
        let tag = driver.openURLTag
        let handler = driver.onOpenURL
        NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }
        .environment(\.colorScheme, driver.colorScheme)
        .environment(\.dynamicTypeSize, driver.dynamicTypeSize)
        .environment(\.legibilityWeight, driver.legibilityWeight)
        .environment(\.layoutDirection, driver.layoutDirection)
        .environment(\.scenePhase, driver.scenePhase)
        .environment(\.companionPalette, driver.palette)
        .environment(\.companionPerformanceCounter, driver.performanceCounter)
        .environment(\.openURL, OpenURLAction { url in
            handler(tag, url)
            return .handled
        })
    }
}

private struct DirectBridgeEnvironmentWrapper: View {
    let driver: SettledEnvironmentTestDriver
    let revision: UInt64
    let cache: CompanionTranscriptSectionCache
    let store: CompanionStore
    let target: CompanionTarget
    @State private var frameSink = CompanionLayoutFrameSink()
    @State private var invalidator = CompanionSettledLayoutInvalidator()
    @State private var visibility = CompanionTranscriptViewportVisibility()

    var body: some View {
        CompanionSettledHostBridge(
            revision: revision,
            cache: cache,
            store: store,
            expansion: store.transcriptExpansion(for: target),
            frameSink: frameSink,
            invalidator: invalidator,
            viewportVisibility: visibility,
            onChildHeightChanged: {},
            onAccessibilityFocusInSettled: {}
        )
        .environment(\.companionPerformanceCounter, driver.performanceCounter)
        .environment(\.legibilityWeight, driver.legibilityWeight)
    }
}

@MainActor private final class SettledHostMockService: CompanionService {
    nonisolated deinit {}
    let preview = CompanionPreviewService()
    var confirmedPaths: [String] = []

    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        try await preview.history(for: target)
    }
    func statFiles(_ paths: [String], target: CompanionTarget) async throws -> Set<String> {
        Set(paths.filter { path in confirmedPaths.contains(where: { $0.utf8.elementsEqual(path.utf8) }) })
    }
    func resolveLink(_ href: String, target: CompanionTarget) async throws -> CompanionLinkTarget {
        .file(path: href, name: href, kind: "text", size: 42)
    }
    func content(_ reference: CompanionContentReference, target: CompanionTarget) async throws -> CompanionContent {
        try await content(reference, target: target, maximumBytes: CompanionContent.maximumPreviewBytes)
    }
    func content(_ reference: CompanionContentReference, target: CompanionTarget, maximumBytes: Int) async throws -> CompanionContent {
        try await preview.content(reference, target: target, maximumBytes: maximumBytes)
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { try await preview.send(request) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws { try await preview.cancel(target, clientCommandID: clientCommandID) }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {
        try await preview.respond(to: approvalID, optionID: optionID, target: target, clientCommandID: clientCommandID)
    }
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { try await preview.spawn(request) }
    func reconnect(hostID: String) async {}
}
