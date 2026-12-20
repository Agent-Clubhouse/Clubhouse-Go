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

    func testAccessibilityTraversalKeepsSettledActivityBeforeStreamingTailWithoutHostUpdates() async throws {
        // Hosted XCTest does not load the platform AX adapters automatically. Load the
        // simulator's adapters before mounting this direct root (the UI test covers ScrollView).
        let simulatorRoot = ProcessInfo.processInfo.environment["SIMULATOR_ROOT"] ?? ""
        for name in ["UIKit", "SwiftUI"] {
            let bundle = try XCTUnwrap(Bundle(path: simulatorRoot + "/System/Library/AccessibilityBundles/\(name).axbundle"))
            XCTAssertTrue(bundle.load())
        }
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        store.apply(.timeline(target, items: [
            .message(.init(id: "question", role: .user, text: "Check the build")),
            .tool(.init(id: "settled-order", name: "Read", summary: "Read history", output: nil, state: .completed)),
            .message(.init(id: "answer", role: .assistant, text: "Earlier answer")),
            .message(.init(id: "stream-order", role: .assistant, text: "Checking", isStreaming: true)),
            .tool(.init(id: "live-order", name: "Bash", summary: "Build running", output: nil, state: .running))
        ], sequence: 3_000, reset: true, sessionID: "accessibility-order"))

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: AccessibilityTranscriptRootHarness(store: store, target: target))
        window.rootViewController = host
        window.makeKeyAndVisible()
        var hostUpdates = 0
        let oldProbe = CompanionSettledEnvironmentProbe.onHostUpdate
        defer {
            CompanionSettledEnvironmentProbe.onHostUpdate = oldProbe
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }
        try await pump(window, cycles: 30)
        XCTAssertNotNil(findSettledHostController(in: host))

        // UIKit snapshots enumerate matches breadth first; VoiceOver traverses each
        // container before its next sibling. Verify both orders and that tail rows are not shallower.
        func activities(breadthFirst: Bool) -> [(String, Int)] {
            var pending: [(NSObject, Int)] = [(host.view, 0)]
            var visited: Set<ObjectIdentifier> = []
            var result: [(String, Int)] = []
            while !pending.isEmpty {
                let (element, depth) = pending.removeFirst()
                guard visited.insert(ObjectIdentifier(element)).inserted else { continue }
                let selector = NSSelectorFromString("accessibilityIdentifier")
                if element.responds(to: selector),
                   let id = element.perform(selector)?.takeUnretainedValue() as? String,
                   id.hasPrefix("companion-activity-") {
                    result.append((id, depth))
                }
                var children = element.accessibilityElements as? [NSObject] ?? []
                if children.isEmpty {
                    let count = element.accessibilityElementCount()
                    if count > 0 && count != NSNotFound {
                        children = (0..<count).compactMap { element.accessibilityElement(at: $0) as? NSObject }
                    } else if let view = element as? UIView {
                        children = view.subviews
                    }
                }
                let next = children.map { ($0, depth + 1) }
                if breadthFirst { pending.append(contentsOf: next) }
                else { pending.insert(contentsOf: next, at: 0) }
            }
            return result
        }
        func assertOrder(file: StaticString = #filePath, line: UInt = #line) {
            for breadthFirst in [true, false] {
                let found = activities(breadthFirst: breadthFirst)
                XCTAssertEqual(found.map(\.0), ["companion-activity-tool:settled-order", "companion-activity-tool:live-order"],
                               "AX traversal must match chronology (breadthFirst=\(breadthFirst))", file: file, line: line)
                if found.count == 2 {
                    XCTAssertLessThanOrEqual(found[0].1, found[1].1, "Tail rows must not precede settled rows by AX depth", file: file, line: line)
                }
            }
        }
        assertOrder()
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in hostUpdates += 1 }
        for sequence in 3_001...3_006 {
            store.apply(.textDelta(target, messageID: "stream-order", text: " chunk", sequence: sequence))
            store.setDraft("Draft \(sequence)", for: target)
            try await pump(window, cycles: 2)
        }
        assertOrder()
        XCTAssertEqual(hostUpdates, 0, "AX grouping must preserve settled-host isolation during streaming and typing")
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

    /// Expanding settled activity must resize the outer scroll range, not just the child row frames.
    /// Otherwise a following live tool can move below the reachable bottom while its updates stream.
    func testSettledDisclosureResizesOuterScrollRangeWhileTailStreams() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        let output = (0..<30).map { "Output line \($0): settled disclosure height regression" }.joined(separator: "\n")
        store.apply(.timeline(target, items: [
            .message(.init(id: "resize-prompt", role: .user, text: "Inspect the output")),
            .tool(.init(id: "resize-tool", name: "Bash", summary: "Settled command", output: output, state: .completed)),
            .message(.init(id: "resize-after", role: .assistant, text: "Finished inspecting")),
            .message(.init(id: "resize-live", role: .assistant, text: "Streaming reply", isStreaming: true)),
            .tool(.init(id: "resize-live-tool", name: "Bash", summary: "Live command", output: "Step 0", state: .running))
        ], sequence: 4_100, reset: true, sessionID: "disclosure-outer-range"))
        let bookmark = store.readingBookmark(for: target)
        bookmark.position.followsLatest = false
        bookmark.position.offset = 0

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        let oldHostUpdate = CompanionSettledEnvironmentProbe.onHostUpdate
        var hostUpdates = 0
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in hostUpdates += 1 }
        defer {
            CompanionSettledEnvironmentProbe.onHostUpdate = oldHostUpdate
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }
        try await pump(window, cycles: 30)
        let settled = try XCTUnwrap(findSettledHostController(in: host))
        let scroll = try XCTUnwrap(findScrollView(in: host.view))
        let rowID = try XCTUnwrap(bookmark.viewport.frames.keys.first { $0.contains("resize-tool") })
        let collapsedFrame = try XCTUnwrap(bookmark.viewport.frames[rowID])
        let collapsedContentHeight = scroll.contentSize.height
        let collapsedHostHeight = settled.view.bounds.height
        hostUpdates = 0

        let expansion = store.transcriptExpansion(for: target)
        expansion.state(key: rowID).open = true
        expansion.state(key: "tool:resize-tool").open = true
        for step in 1...5 {
            store.apply(.upsert(target, .tool(.init(id: "resize-live-tool", name: "Bash", summary: "Live command",
                output: "Step \(step)", state: .running)), sequence: 4_100 + step))
            try await pump(window, cycles: 5)
        }
        let expandedFrame = try XCTUnwrap(bookmark.viewport.frames[rowID])
        let growth = (expandedFrame.upperBound - expandedFrame.lowerBound)
            - (collapsedFrame.upperBound - collapsedFrame.lowerBound)
        XCTAssertGreaterThan(growth, 200, "Fixture must substantially expand a settled row")
        XCTAssertEqual(settled.view.bounds.height - collapsedHostHeight, growth, accuracy: 1,
                       "The representable must allocate the expanded child's full height")
        XCTAssertGreaterThanOrEqual(scroll.contentSize.height - collapsedContentHeight, growth - 1,
                                    "The native scroll range must include the expanded settled content")
        let child = try XCTUnwrap(settled.hostingController?.view)
        XCTAssertEqual(child.bounds.height, settled.view.bounds.height, accuracy: 1,
                       "Child and outer host must agree on the allocated height")
        let tailFrame = try XCTUnwrap(bookmark.viewport.frames.keys.first { $0.contains("resize-live-tool") }
            .flatMap { bookmark.viewport.frames[$0] })
        XCTAssertLessThanOrEqual(tailFrame.upperBound, Double(scroll.contentSize.height) + 1,
                                 "The live activity must stay within reachable scroll content")
        XCTAssertEqual(hostUpdates, 0, "Disclosure sizing and streaming must preserve settled root isolation")

        expansion.state(key: rowID).open = false
        try await pump(window, cycles: 25)
        XCTAssertEqual(settled.view.bounds.height, collapsedHostHeight, accuracy: 1,
                       "Collapsing must also release the outer host's extra height")
        XCTAssertEqual(scroll.contentSize.height, collapsedContentHeight, accuracy: 1,
                       "Collapsing must restore the native scroll range")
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

        // Append a new streaming reply, finish it, and wait for quiet settle so `promo-11` promotes
        // from tail -> settled synchronously without a visible jump (<= 1 pt).
        store.apply(.upsert(target, .message(.init(id: "promo-stream", role: .assistant, text: "New turn", isStreaming: true)), sequence: 7_001))
        try await pump(window, cycles: 10)
        store.apply(.upsert(target, .message(.init(id: "promo-stream", role: .assistant, text: "New turn finished", isStreaming: false)), sequence: 7_002))
        try await Task.sleep(for: .milliseconds(500))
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
        XCTAssertLessThan(widePromo.lowerBound, afterPromo.lowerBound - 50,
                          "Widening from 430 -> 760 must update recorded settled row positions (expectedLayoutWidth must not go stale)")
        XCTAssertLessThan(widePromo.upperBound - widePromo.lowerBound, (afterPromo.upperBound - afterPromo.lowerBound) - 10,
                          "Widening from 430 -> 760 must update recorded settled row height as wrapped lines flatten")
        XCTAssertEqual(resizeUpdateCount, 0, "Width/rotation resize must not loop back into settled-host rootView updates")

        // Narrow again (split-view / compact width) and verify recorded frames expand back cleanly.
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 760)
        try await pump(window, cycles: 25)
        let narrowRow5 = try XCTUnwrap(bookmark.viewport.frames["message:promo-5"])
        let narrowRow6 = try XCTUnwrap(bookmark.viewport.frames["message:promo-6"])
        let narrowPromo = try XCTUnwrap(bookmark.viewport.frames["message:promo-11"])
        XCTAssertGreaterThanOrEqual(narrowRow6.lowerBound, narrowRow5.upperBound - 1, "Settled rows must not overlap after narrowing width")
        XCTAssertGreaterThan(narrowPromo.lowerBound, widePromo.lowerBound + 50,
                             "Narrowing from 760 -> 320 must update recorded settled row positions downward")
        XCTAssertGreaterThan(narrowPromo.upperBound - narrowPromo.lowerBound, (widePromo.upperBound - widePromo.lowerBound) + 10,
                             "Narrowing from 760 -> 320 must update recorded settled row height as lines re-wrap")
        XCTAssertEqual(resizeUpdateCount, 0, "Narrowing resize must not loop back into settled-host rootView updates")
    }

    // MARK: - 7. Review Regression Tests (Failing-First on 3259aa347)

    /// Regression for P1: a still-streaming reply followed by >= 5 non-live entries (e.g. coalesced routed parts)
    /// must stay in `tail` (never enter `settled`, which has `liveSnapshots: nil`) and continue rendering live deltas.
    func testStreamingReplyFollowedBySixNonLiveEntriesStaysInTailAndRendersLiveDeltas() {
        let settledBefore: [CompanionTimelineEntry] = (0..<3).map {
            .row(.item(.message(.init(id: "pre-\($0)", role: .assistant, text: "Before \($0)"))))
        }
        let streamingMsg = CompanionMessage(id: "live-far-back", role: .assistant, text: "Initial live text", isStreaming: true)
        let streamingEntry = CompanionTimelineEntry.slice(
            streamingMsg,
            .init(id: "message:live-far-back", index: 0, isLast: true, continuesBlock: false, blocks: [], awaitingUpdate: false)
        ).structuralNormalized
        let trailingNonLive: [CompanionTimelineEntry] = (0..<6).map { index in
            let routedMsg = CompanionMessage(
                id: "routed-after-\(index)",
                role: .user,
                text: "Routed part \(index)",
                source: "agent",
                routed: [.init(sender: .init(name: "Helper \(index)"), text: "Update \(index)")]
            )
            return .row(.routed(routedMsg, 0))
        }

        let entries = settledBefore + [streamingEntry] + trailingNonLive
        let state = CompanionTranscriptSplitState()
        let split = CompanionTranscriptSplit.split(entries, target: CompanionPreviewService.target, state: state)

        XCTAssertFalse(split.settled.contains(where: { $0.id == streamingEntry.id }),
                       "A still-streaming slice followed by 6 non-live entries must never enter settled")
        XCTAssertTrue(split.tail.contains(where: { $0.id == streamingEntry.id }),
                      "A still-streaming slice followed by 6 non-live entries must stay in tail")
        XCTAssertFalse(split.settled.contains(where: { CompanionTranscriptSplit.isLiveTailEntry($0) }),
                       "Zero live entries may ever enter the settled host")
    }

    /// Regression for HIGH Finding #1: environment-only updates (Dynamic Type & Bold Text) at unchanged width
    /// and unchanged `settledRevision` must invalidate `CompanionSettledVStackLayout`'s height cache so settled
    /// rows grow without clipping/overlapping and preserve a paused reader's anchor.
    func testEnvironmentOnlyDynamicTypeAndBoldTextChangesReflowSettledRowHeightsWithoutOverlap() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let items: [CompanionTimelineItem] = (0..<8).map { index in
            .message(.init(
                id: "dt-\(index)",
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: "Dynamic Type reflow paragraph \(index) with enough words to wrap across multiple lines when text size grows."
            ))
        }
        store.apply(.timeline(target, items: items, sequence: 11_000, reset: true, sessionID: "dt-reflow"))

        let counter = AnnexPerformanceCounter(id: .random())
        let driver = SettledEnvironmentTestDriver(
            colorScheme: .light, dynamicTypeSize: .large, reduceMotion: false, legibilityWeight: .regular,
            layoutDirection: .leftToRight, scenePhase: .active, palette: CompanionPalette(theme: .clubhouse, dark: false),
            performanceCounter: counter, openURLTag: "dt", onOpenURL: { _, _ in }
        )

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 390, height: 844))
        let host = UIHostingController(rootView: SettledEnvironmentTestWrapper(driver: driver, store: store, agent: agent))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 30)

        let frame0Before = try XCTUnwrap(bookmark.viewport.frames["message:dt-0"])
        let frame1Before = try XCTUnwrap(bookmark.viewport.frames["message:dt-1"])
        let frame2Before = try XCTUnwrap(bookmark.viewport.frames["message:dt-2"])
        let height0Before = frame0Before.upperBound - frame0Before.lowerBound
        let height1Before = frame1Before.upperBound - frame1Before.lowerBound

        // Mutate ONLY Dynamic Type (.large -> .xxxLarge — both non-accessibility sizes so horizontalPadding & width
        // are IDENTICAL!) + Bold Text at unchanged width and settledRevision.
        driver.dynamicTypeSize = .xxxLarge
        driver.legibilityWeight = .bold
        host.traitOverrides.legibilityWeight = .bold
        try await pump(window, cycles: 30)

        let frame0After = try XCTUnwrap(bookmark.viewport.frames["message:dt-0"])
        let frame1After = try XCTUnwrap(bookmark.viewport.frames["message:dt-1"])
        let frame2After = try XCTUnwrap(bookmark.viewport.frames["message:dt-2"])
        let height0After = frame0After.upperBound - frame0After.lowerBound
        let height1After = frame1After.upperBound - frame1After.lowerBound

        XCTAssertGreaterThan(height0After, height0Before + 8,
                             "Environment-only Dynamic Type Large -> XXXL (identical width) must remeasure settled row 0 height")
        XCTAssertGreaterThan(height1After, height1Before + 8,
                             "Environment-only Dynamic Type Large -> XXXL (identical width) must remeasure settled row 1 height")
        XCTAssertGreaterThanOrEqual(frame1After.lowerBound, frame0After.upperBound - 1,
                                    "Settled rows must not overlap after Dynamic Type/Bold Text reflow")
        XCTAssertGreaterThanOrEqual(frame2After.lowerBound, frame1After.upperBound - 1,
                                    "Settled rows must not overlap after Dynamic Type/Bold Text reflow")
        XCTAssertGreaterThan(frame2After.lowerBound, frame2Before.lowerBound + 15,
                             "Following settled rows must shift down as earlier rows grow")
    }

    /// Regression for HIGH Finding #2: VoiceOver focus inside settled history must clear floating header/composer
    /// `adjustedContentInset` bounds AND pause `followLatest` even when focusing an already-visible settled row.
    func testVoiceOverFocusClearsHeaderComposerInsetsAndPausesFollowingOnVisibleSettledRow() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let items: [CompanionTimelineItem] = (0..<35).map { index in
            .message(.init(id: "vo-inset-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "VoiceOver inset test message \(index) with line 1\nand line 2."))
        } + [
            .message(.init(id: "vo-stream", role: .assistant, text: "Streaming live", isStreaming: true))
        ]
        store.apply(.timeline(target, items: items, sequence: 12_000, reset: true, sessionID: "vo-insets"))

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 430, height: 932))
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 30)
        let settledVC = try XCTUnwrap(findSettledHostController(in: host))
        let childView = try XCTUnwrap(settledVC.hostingController?.view)
        let scrollView = try XCTUnwrap(findScrollView(in: host.view))
        XCTAssertTrue(bookmark.position.followsLatest, "Precondition: chat starts following latest")

        // Part A: Focus an ALREADY-VISIBLE settled row near the middle of the visible viewport while streaming.
        let insets = scrollView.adjustedContentInset
        let visibleMidY = scrollView.contentOffset.y + insets.top + (scrollView.bounds.height - insets.top - insets.bottom) * 0.5
        let visibleRectInScroll = CGRect(x: 20, y: visibleMidY - 22, width: 200, height: 44)
        let visibleElement = UIAccessibilityElement(accessibilityContainer: childView)
        visibleElement.accessibilityFrame = window.convert(scrollView.convert(visibleRectInScroll, to: window), to: nil)

        _ = settledVC.handleAccessibilityFocus(element: visibleElement, in: scrollView)
        try await pump(window, cycles: 10)
        XCTAssertFalse(bookmark.position.followsLatest,
                       "VoiceOver focus on an already-visible settled row must pause followLatest so streaming cannot pull it away")

        // Part B: Focus a settled row hidden BEHIND the top floating header inset (inside raw scrollView.bounds
        // but above `contentOffset.y + adjustedContentInset.top`).
        let topInset = max(scrollView.adjustedContentInset.top, 80)
        let obscuredY = scrollView.contentOffset.y + topInset * 0.25
        let obscuredRectInScroll = CGRect(x: 20, y: obscuredY, width: 200, height: 40)
        let obscuredElement = UIAccessibilityElement(accessibilityContainer: childView)
        obscuredElement.accessibilityFrame = window.convert(scrollView.convert(obscuredRectInScroll, to: window), to: nil)

        let didScroll = settledVC.handleAccessibilityFocus(element: obscuredElement, in: scrollView)
        XCTAssertTrue(didScroll, "Element obscured behind top header inset must scroll into the unobscured viewport")
        // Wait for UIKit's animated `setContentOffset` (~300 ms) to finish settling.
        let scrollDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < scrollDeadline {
            window.layoutIfNeeded()
            if scrollView.contentOffset.y + scrollView.adjustedContentInset.top <= obscuredRectInScroll.minY + 1 {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let visibleTopAfter = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        XCTAssertLessThanOrEqual(visibleTopAfter, obscuredRectInScroll.minY + 1,
                                 "Focused settled element must clear the top floating header inset after scrolling")
    }

    /// Regression for HIGH Finding #3: a forward Next-stop jump while `!followLatest` and actively streaming
    /// must update `readingBookmark.position` and NOT snap back to the old bookmark on subsequent chunks.
    func testForwardStopJumpWhileStreamingUpdatesBookmarkAndDoesNotSnapBack() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let items: [CompanionTimelineItem] = (0..<40).map { index in
            .message(.init(id: "stop-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Stop jump transcript message \(index) with line 1\nand line 2\nand line 3."))
        } + [
            .message(.init(id: "stop-stream", role: .assistant, text: "Streaming reply", isStreaming: true))
        ]
        store.apply(.timeline(target, items: items, sequence: 13_000, reset: true, sessionID: "stop-jump"))

        var triggerStopJump: ((String?, Bool) -> Void)?
        let oldStopJump = CompanionReadingRestoreProbe.stopJumpController
        CompanionReadingRestoreProbe.stopJumpController = { observedTarget, handler in
            if observedTarget == target { triggerStopJump = handler }
        }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            CompanionReadingRestoreProbe.stopJumpController = oldStopJump
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 30)
        let jumpHandler = try XCTUnwrap(triggerStopJump)

        // Jump up to an early settled stop (`message:stop-5`) first.
        jumpHandler("message:stop-5", false)
        try await pump(window, cycles: 25)
        XCTAssertFalse(bookmark.position.followsLatest)

        // Now jump FORWARD to a later settled stop (`message:stop-25`) while streaming grows contentHeight.
        let targetFrame = try XCTUnwrap(bookmark.viewport.frames["message:stop-25"])
        jumpHandler("message:stop-25", true)
        XCTAssertEqual(bookmark.position.entryID, "message:stop-25",
                       "Forward stop jump must update readingBookmark.position immediately so streaming cannot snap back")

        // Stream several tall chunks right after the forward jump so `handleReadingFramesUpdated` fires.
        for seq in 13_001...13_005 {
            store.apply(.textDelta(target, messageID: "stop-stream", text: "\nNew streaming line \(seq) adding height.", sequence: seq))
            try await pump(window, cycles: 6)
        }
        try await pump(window, cycles: 20)

        let scrollView = try XCTUnwrap(findScrollView(in: host.view))
        let normalizedOffset = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        XCTAssertEqual(bookmark.position.entryID, "message:stop-25",
                       "Streaming after a forward stop jump must not revert readingBookmark.position")
        XCTAssertEqual(normalizedOffset, targetFrame.lowerBound, accuracy: 8.0,
                       "Viewport must stay at the jumped settled stop instead of snapping back to stop-5")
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

    // MARK: - 8. Settled Previews, End-to-End Scroll-Into-View HTML Chip & Failed-Delivery Retry

    /// Verifies settled rows can open an image preview, an HTML preview, and an external link cleanly
    /// across the child `UIHostingController` boundary.
    func testSettledRowsOpenImageHTMLAndExternalLinkPreviews() async throws {
        let mock = SettledHostMockService()
        mock.confirmedPaths = ["settled-preview.html"]
        mock.htmlBody = "<h1>Settled HTML Preview</h1>"
        let store = CompanionStore(service: mock)
        let target = CompanionPreviewService.target
        var hosts = CompanionPreviewService.hosts(now: .now)
        for index in hosts.indices { hosts[index].richContentAvailable = true }
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let localImage = CompanionMessageImage(
            id: "settled-img-1",
            mimeType: "image/png",
            name: "settled.png",
            local: CompanionImageBytes(CompanionSampleImage.png(index: 0))
        )
        store.apply(.timeline(target, items: [
            .message(.init(id: "settled-img-msg", role: .user, text: "Settled image", images: [localImage])),
            .message(.init(id: "settled-html-msg", role: .assistant, text: "Inspect `settled-preview.html` and [docs](https://example.test/settled).")),
            .message(.init(id: "tail-msg", role: .assistant, text: "Live tail", isStreaming: true))
        ], sequence: 15_000, reset: true, sessionID: "settled-previews"))

        var openedPreviews: [CompanionContentReference] = []
        var openedExternalURLs: [URL] = []
        var openHTMLChip: (@MainActor () -> Void)?
        var openImageTile: (@MainActor () -> Void)?
        var openExternalLink: (@MainActor (URL) -> Void)?

        let oldChipProbe = CompanionContentChipProbe.record
        let oldEnvProbe = CompanionSettledEnvironmentProbe.onSettledRow
        let oldImageProbe = CompanionSettledEnvironmentProbe.onSettledImageTile
        CompanionContentChipProbe.record = { reference, open, _ in
            if reference.label == "settled-preview.html" { openHTMLChip = open }
        }
        CompanionSettledEnvironmentProbe.onSettledRow = { _, opener in
            openExternalLink = opener
        }
        CompanionSettledEnvironmentProbe.onSettledImageTile = { imageID, open in
            if imageID == "settled-img-1" { openImageTile = open }
        }

        let rootPreview = CompanionRootContentPreviewAction(
            open: { request in openedPreviews.append(request.reference) },
            dismissForTarget: { _ in }
        )

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }
        .environment(\.scenePhase, .active)
        .environment(\.companionRootContentPreview, rootPreview)
        .environment(\.openURL, OpenURLAction { url in
            openedExternalURLs.append(url)
            return .handled
        }))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            CompanionContentChipProbe.record = oldChipProbe
            CompanionSettledEnvironmentProbe.onSettledRow = oldEnvProbe
            CompanionSettledEnvironmentProbe.onSettledImageTile = oldImageProbe
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        for _ in 0..<80 where openHTMLChip == nil || openImageTile == nil || openExternalLink == nil {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }

        // 1. Open HTML chip from settled row.
        try XCTUnwrap(openHTMLChip, "Settled HTML chip must mount and expose its open action")()
        XCTAssertTrue(openedPreviews.contains(.file("settled-preview.html")),
                      "Tapping an HTML chip in settled history must open its preview via companionRootContentPreview")

        // 2. Open image preview from settled user image tile.
        try XCTUnwrap(openImageTile, "Settled image tile must mount and expose its open action")()
        XCTAssertTrue(openedPreviews.contains(.localImage("settled-img-1")),
                      "Tapping an image tile in settled history must open its preview via companionRootContentPreview")

        // 3. Open external link from settled row.
        let externalURL = try XCTUnwrap(URL(string: "https://example.test/settled"))
        try XCTUnwrap(openExternalLink)(externalURL)
        XCTAssertTrue(openedExternalURLs.contains(externalURL),
                      "External markdown link in settled history must route through openURL")
    }

    /// End-to-end verification that an off-screen settled HTML chip stays unloaded while scrolled to bottom,
    /// then loads its 120x160 thumbnail and resizes the settled host with zero overlap once scrolled into view.
    func testSettledHTMLChipLoadsThumbnailAndResizesHostWhenScrolledIntoViewEndToEnd() async throws {
        // Keep the mounted warm-up WKWebView alive until the chip finishes its 4 s thumbnail render (#1323).
        let releaseWarmUp = try await CompanionHTMLWebKitTestSupport.warmUpAndHold(in: self)
        defer { releaseWarmUp() }

        let mock = SettledHostMockService()
        mock.confirmedPaths = ["top-scroll-preview.html"]
        mock.htmlBody = "<style>body{margin:0;background:#1e40af;color:white;font:24px sans-serif}</style><h1>Scrolled In</h1>"
        let store = CompanionStore(service: mock)
        let target = CompanionPreviewService.target
        var hosts = CompanionPreviewService.hosts(now: .now)
        for index in hosts.indices { hosts[index].richContentAvailable = true }
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        var items: [CompanionTimelineItem] = [
            .message(.init(id: "top-0", role: .user, text: "First message")),
            .message(.init(id: "top-html", role: .assistant, text: "Inspect `top-scroll-preview.html`.")),
            .message(.init(id: "top-after-html", role: .assistant, text: "Row immediately below scrolled-in HTML chip."))
        ]
        for index in 3..<38 {
            items.append(.message(.init(
                id: "filler-\(index)",
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: "Filler transcript paragraph \(index)\nSecond line of filler \(index)\nThird line of filler \(index)."
            )))
        }
        items.append(.message(.init(id: "html-live", role: .assistant, text: "Streaming tail", isStreaming: true)))
        store.apply(.timeline(target, items: items, sequence: 16_000, reset: true, sessionID: "html-scroll-in"))

        var stopJump: (@MainActor (String?, Bool) -> Void)?
        let oldStop = CompanionReadingRestoreProbe.stopJumpController
        CompanionReadingRestoreProbe.stopJumpController = { t, handler in if t == target { stopJump = handler } }
        defer { CompanionReadingRestoreProbe.stopJumpController = oldStop }

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 430, height: 932))
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        let mounted = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.frames["message:top-html"] != nil
                && stopJump != nil
        }
        XCTAssertTrue(mounted)
        try await pump(window, cycles: 10)

        // At bottom, `top-html` is off-screen -> must NOT have rendered its 160 pt thumbnail yet.
        let offscreenFrame = try XCTUnwrap(bookmark.viewport.frames["message:top-html"])
        let offscreenHeight = offscreenFrame.upperBound - offscreenFrame.lowerBound
        XCTAssertLessThan(offscreenHeight, 150, "Off-screen settled HTML chip must stay unloaded while scrolled to bottom")
        XCTAssertEqual(mock.htmlContentFetchCount, 0, "Off-screen settled HTML chip must not fetch HTML bytes while out of view")

        // Scroll to `top-html` through the real jump controller so SwiftUI's `scrollPosition` leaves
        // `edge: .bottom` (preventing iOS 26.5 from snapping back to bottom and cancelling the render task).
        try XCTUnwrap(stopJump)("message:top-html", false)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            if let f = bookmark.viewport.frames["message:top-html"], (f.upperBound - f.lowerBound) >= 155 {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        let loadedFrame = try XCTUnwrap(bookmark.viewport.frames["message:top-html"])
        let afterFrame = try XCTUnwrap(bookmark.viewport.frames["message:top-after-html"])
        XCTAssertGreaterThanOrEqual(loadedFrame.upperBound - loadedFrame.lowerBound, 155,
                                    "Scrolling a settled HTML chip into view must trigger thumbnail render and grow the settled host")
        XCTAssertGreaterThanOrEqual(afterFrame.lowerBound, loadedFrame.upperBound - 1,
                                    "Row below scrolled-in HTML chip must shift down with zero overlap")
        XCTAssertGreaterThan(mock.htmlContentFetchCount, 0,
                             "Scrolling the settled HTML chip into view must fetch its HTML content")

        let scroll = try XCTUnwrap(findScrollView(in: host.view))
        let loadedContentHeight = scroll.contentSize.height
        let loadedFetchCount = mock.htmlContentFetchCount
        let settled = try XCTUnwrap(findSettledHostController(in: host))
        let visibility = try XCTUnwrap(settled.hostingController?.rootView.refs.viewportVisibility)
        var hostUpdates = 0
        let oldHostUpdate = CompanionSettledEnvironmentProbe.onHostUpdate
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in hostUpdates += 1 }
        defer { CompanionSettledEnvironmentProbe.onHostUpdate = oldHostUpdate }

        // Leave the loaded chip behind while a distinct tail keeps streaming. Previously the
        // visibility transition discarded its thumbnail and shrank settled history, then grew it
        // again on re-entry; four chips could exactly cancel a downward reading drag (Refs #1313).
        try XCTUnwrap(stopJump)("message:filler-37", true)
        let leftViewport = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !visibility.isVisible("message:top-html") && !bookmark.viewport.isRestoring
        }
        XCTAssertTrue(leftViewport, "Fixture must actually leave the HTML row offscreen")
        for step in 1...5 {
            store.apply(.textDelta(target, messageID: "html-live", text: " update", sequence: 16_000 + step))
            try await pump(window, cycles: 5)
        }
        let offscreenLoadedFrame = try XCTUnwrap(bookmark.viewport.frames["message:top-html"])
        XCTAssertEqual(offscreenLoadedFrame.upperBound - offscreenLoadedFrame.lowerBound,
                       loadedFrame.upperBound - loadedFrame.lowerBound, accuracy: 1,
                       "Leaving the viewport must preserve an already-loaded thumbnail's layout")
        XCTAssertGreaterThanOrEqual(scroll.contentSize.height, loadedContentHeight - 1,
                                    "Offscreen thumbnail release must not shrink the scroll range")
        XCTAssertEqual(mock.htmlContentFetchCount, loadedFetchCount, "Offscreen chips must not fetch again")

        try XCTUnwrap(stopJump)("message:top-html", false)
        let returned = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return visibility.isVisible("message:top-html") && !bookmark.viewport.isRestoring
        }
        XCTAssertTrue(returned)
        try await pump(window, cycles: 10)
        let returnedFrame = try XCTUnwrap(bookmark.viewport.frames["message:top-html"])
        XCTAssertEqual(returnedFrame.upperBound - returnedFrame.lowerBound,
                       loadedFrame.upperBound - loadedFrame.lowerBound, accuracy: 1,
                       "Re-entering must not grow an already-loaded HTML chip")
        XCTAssertEqual(mock.htmlContentFetchCount, loadedFetchCount)
        XCTAssertEqual(hostUpdates, 0, "HTML visibility and tail streaming must preserve settled root isolation")
    }

    /// Verifies a settled user message transitioning to `.failed` remains visible inside the settled host
    /// and retrying sends the command cleanly through `CompanionService.send`.
    func testSettledFailedUserMessageStaysVisibleAndRetrySendsCommand() async throws {
        let mock = SettledHostMockService()
        let store = CompanionStore(service: mock)
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let failedMsg = CompanionMessage(
            id: "settled-failed-user",
            role: .user,
            text: "Please rerun the tests",
            delivery: .failed("Disconnected before send"),
            clientCommandID: "cmd-retry-1"
        )
        store.apply(.timeline(target, items: [
            .message(.init(id: "u-0", role: .assistant, text: "Earlier reply")),
            .message(failedMsg),
            .message(.init(id: "u-tail", role: .assistant, text: "Latest tail"))
        ], sequence: 17_000, reset: true, sessionID: "failed-retry"))

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 25)
        let failedFrame = try XCTUnwrap(bookmark.viewport.frames["message:settled-failed-user"],
                                        "Failed user message in settled history must stay mounted and visible")
        XCTAssertGreaterThan(failedFrame.upperBound - failedFrame.lowerBound, 40)

        // Retry the failed settled user message and verify `service.send` receives it.
        await store.retry(messageID: failedMsg.id, target: target)
        try await pump(window, cycles: 15)
        XCTAssertEqual(mock.sentTexts, ["Please rerun the tests"],
                       "Retrying a failed settled user message must deliver the command through CompanionService.send")
    }

    /// Regression for content-addressed image thumbnail cache: two images with the exact same `id`,
    /// `mediaRef`, and byte length but different pixels must never collide in `decodedCache` (whether
    /// mounted in a different chat/host or replacing an existing tile in place).
    func testImageThumbnailCacheSeparatesSameIDAndEqualByteLengthDifferentPixels() async throws {
        let redData = Self.makeSolidBMP(red: 235, green: 20, blue: 20)
        let blueData = Self.makeSolidBMP(red: 20, green: 20, blue: 235)
        XCTAssertEqual(redData.count, blueData.count, "Test images must have identical byte counts")
        XCTAssertNotEqual(redData, blueData)

        let sharedID = "same-image-\(UUID().uuidString)"
        let sharedRef = "same-media-ref-\(UUID().uuidString)"
        let redImage = CompanionMessageImage(
            id: sharedID,
            mediaRef: sharedRef,
            name: "photo.bmp",
            local: CompanionImageBytes(redData)
        )
        let blueImage = CompanionMessageImage(
            id: sharedID,
            mediaRef: sharedRef,
            name: "photo.bmp",
            local: CompanionImageBytes(blueData)
        )

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 240, height: 240))
        let host = UIHostingController(rootView: CompanionMessageImages(images: [redImage]))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
        }

        // Wait for the red image to decode and render on screen.
        let redPixel = try await waitForRenderedCenterPixel(in: host.view, window: window) { $0.r > 180 && $0.b < 80 }
        XCTAssertGreaterThan(redPixel.r, 180, "Initial tile must render red pixels (got \(redPixel))")
        XCTAssertLessThan(redPixel.b, 80, "Initial tile must not be blue (got \(redPixel))")

        // Case 1: Separate mount (e.g. another chat or computer) with the exact same id, mediaRef, and byte count.
        let secondHost = UIHostingController(rootView: CompanionMessageImages(images: [blueImage]))
        window.rootViewController = secondHost
        let blueSeparatePixel = try await waitForRenderedCenterPixel(in: secondHost.view, window: window) { $0.b > 180 && $0.r < 80 }
        XCTAssertGreaterThan(blueSeparatePixel.b, 180,
                             "Separate image with same id, mediaRef, and byte count must render its own blue pixels (got \(blueSeparatePixel))")
        XCTAssertLessThan(blueSeparatePixel.r, 80,
                          "Separate image must never reuse stale red pixels from another image (got \(blueSeparatePixel))")

        // Case 2: In-place replacement of the same tile from red -> blue with identical id, mediaRef, and byte count.
        let inPlaceHost = UIHostingController(rootView: CompanionMessageImages(images: [redImage]))
        window.rootViewController = inPlaceHost
        _ = try await waitForRenderedCenterPixel(in: inPlaceHost.view, window: window) { $0.r > 180 && $0.b < 80 }
        inPlaceHost.rootView = CompanionMessageImages(images: [blueImage])
        let finalPixel = try await waitForRenderedCenterPixel(in: inPlaceHost.view, window: window) { $0.b > 180 && $0.r < 80 }
        XCTAssertGreaterThan(finalPixel.b, 180, "In-place equal-length image replacement must render new blue pixels (got \(finalPixel))")
        XCTAssertLessThan(finalPixel.r, 80)
    }

    /// Regression: swapping a mounted tile to a fresh `CompanionImageBytes` box holding identical
    /// `Data` (as happens after the store's 24-image LRU evicts and re-fetches) must keep showing
    /// the thumbnail instead of going permanently blank because `.task(id: data)` did not re-run.
    func testImageThumbnailFreshBoxWithIdenticalBytesDoesNotGoBlank() async throws {
        let redData = Self.makeSolidBMP(red: 235, green: 20, blue: 20)
        let sharedID = "same-bytes-img-\(UUID().uuidString)"
        let sharedRef = "same-bytes-ref-\(UUID().uuidString)"
        let firstBox = CompanionImageBytes(redData)
        let freshBoxWithIdenticalData = CompanionImageBytes(redData)
        XCTAssertFalse(firstBox === freshBoxWithIdenticalData)
        XCTAssertEqual(firstBox.data, freshBoxWithIdenticalData.data)

        let firstImage = CompanionMessageImage(id: sharedID, mediaRef: sharedRef, name: "photo.bmp", local: firstBox)
        let refreshedImage = CompanionMessageImage(id: sharedID, mediaRef: sharedRef, name: "photo.bmp", local: freshBoxWithIdenticalData)

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 240, height: 240))
        let host = UIHostingController(rootView: CompanionMessageImages(images: [firstImage]))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
        }

        let initialPixel = try await waitForRenderedCenterPixel(in: host.view, window: window) { $0.r > 180 && $0.b < 80 }
        XCTAssertGreaterThan(initialPixel.r, 180)

        // Swap in a distinct CompanionImageBytes instance carrying identical Data.
        host.rootView = CompanionMessageImages(images: [refreshedImage])
        try await pump(window, cycles: 15)
        let refreshedPixel = try await waitForRenderedCenterPixel(in: host.view, window: window) { $0.r > 180 && $0.b < 80 }
        XCTAssertGreaterThan(refreshedPixel.r, 180,
                             "Fresh CompanionImageBytes with identical Data must keep rendering the image instead of going blank (got \(refreshedPixel))")
        XCTAssertLessThan(refreshedPixel.b, 80)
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

    func testWindowHoldEnforcesHardCapAndResetsOnDisconnectOrUncleanTermination() {
        let target = CompanionPreviewService.target
        let state = CompanionTranscriptSplitState()
        let limit = CompanionTimelineWindow.pageSize

        // Seed 160 rows + 1 streaming reply so window starts at row 11.
        var rows: [CompanionTimelineRow] = (0..<160).map {
            .item(.message(.init(id: "cap-\($0)", role: $0.isMultiple(of: 2) ? .user : .assistant, text: "Row \($0)")))
        }
        rows.append(.item(.message(.init(id: "cap-stream", role: .assistant, text: "Live", isStreaming: true))))

        let initialWindow = CompanionTimelineWindow(rows: rows, limit: limit)
        _ = CompanionTranscriptSplit.split(initialWindow.entries, target: target, state: state, allowsWindowHold: true)
        let heldID = state.activeTurnWindowStartID
        XCTAssertEqual(heldID, initialWindow.entries.first?.id)

        // Appending within hard cap keeps the held start (even when > 5 non-live rows follow the live row).
        for index in 0..<10 {
            rows.append(.item(.tool(.init(id: "cap-tool-\(index)", name: "Bash", summary: "Run", output: "done", state: .completed))))
        }
        XCTAssertEqual(
            state.retainedWindowStartID(in: rows, target: target, limit: limit, followLatest: true, bookmarkEntryID: nil, allowsHold: true),
            heldID
        )

        // Disconnect / recovery (`allowsHold == false`) clears the hold immediately even if the turn never ended cleanly.
        XCTAssertNil(
            state.retainedWindowStartID(in: rows, target: target, limit: limit, followLatest: true, bookmarkEntryID: nil, allowsHold: false)
        )
        XCTAssertNil(state.activeTurnWindowStartID, "Disconnect/recovery must clear activeTurnWindowStartID")

        // Re-engage hold and exceed `maxWindowHoldGrowth`: hard cap must trim even while still streaming.
        _ = CompanionTranscriptSplit.split(initialWindow.entries, target: target, state: state, allowsWindowHold: true)
        XCTAssertNotNil(state.activeTurnWindowStartID)
        for index in 10..<(CompanionTranscriptSplitState.maxWindowHoldGrowth + 5) {
            rows.append(.item(.tool(.init(id: "cap-tool-\(index)", name: "Bash", summary: "Run", output: nil, state: .running))))
        }
        XCTAssertNil(
            state.retainedWindowStartID(in: rows, target: target, limit: limit, followLatest: true, bookmarkEntryID: nil, allowsHold: true),
            "Exceeding maxWindowHoldGrowth must trim even if a turn never ends cleanly"
        )
        XCTAssertNil(state.activeTurnWindowStartID)
    }

    func testWindowHoldIdleTrimDoesNotMoveScrolledUpReader() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let items: [CompanionTimelineItem] = (0..<180).map { index in
            .message(.init(id: "paused-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Paused reader continuity message \(index)."))
        }
        store.apply(.timeline(target, items: items, sequence: 10_000, reset: true, sessionID: "paused-trim"))

        let (window, previous) = try makeKeyWindow()
        let hostVC = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = hostVC
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 30)

        // Start a live turn and insert 4 new tools so the window holds `message:paused-30` above 150 entries.
        store.apply(.upsert(target, .message(.init(id: "paused-stream", role: .assistant, text: "Streaming", isStreaming: true)), sequence: 10_001))
        try await pump(window, cycles: 15)
        for i in 1...4 {
            store.apply(.upsert(target, .tool(.init(id: "paused-tool-\(i)", name: "Bash", summary: "Work \(i)", output: nil, state: .running)), sequence: 10_001 + i))
        }
        try await pump(window, cycles: 20)
        XCTAssertNotNil(bookmark.viewport.frames["message:paused-30"])

        // User scrolls up mid-turn to read `message:paused-90` (pausing followLatest).
        let scrollView = try XCTUnwrap(findScrollView(in: hostVC.view))
        let anchorBefore = try XCTUnwrap(bookmark.viewport.frames["message:paused-90"])
        scrollView.setContentOffset(CGPoint(x: 0, y: max(0, anchorBefore.lowerBound - scrollView.adjustedContentInset.top)), animated: false)
        try await pump(window, cycles: 25)
        XCTAssertFalse(bookmark.position.followsLatest,
                       "Scrolling up mid-turn must pause following before testing idle trim")
        let offsetBeforeIdle = scrollView.contentOffset.y
        let anchorBeforeIdle = try XCTUnwrap(bookmark.viewport.frames["message:paused-90"])

        // End the turn while the user is scrolled up reading and wait past the quiet-settle delay.
        for i in 1...4 {
            store.apply(.upsert(target, .tool(.init(id: "paused-tool-\(i)", name: "Bash", summary: "Work \(i)", output: "ok", state: .completed)), sequence: 10_010 + i))
        }
        store.apply(.upsert(target, .message(.init(id: "paused-stream", role: .assistant, text: "All done", isStreaming: false)), sequence: 10_020))
        try await Task.sleep(for: .milliseconds(500))
        try await pump(window, cycles: 25)

        let anchorAfterIdle = try XCTUnwrap(bookmark.viewport.frames["message:paused-90"])
        XCTAssertNotNil(bookmark.viewport.frames["message:paused-30"],
                        "Held rows above a scrolled-up reader must not be evicted when a turn goes idle")
        XCTAssertEqual(anchorAfterIdle.lowerBound, anchorBeforeIdle.lowerBound, accuracy: 1.0,
                       "Scrolled-up reader's anchor row must not shift when a turn goes idle")
        XCTAssertEqual(scrollView.contentOffset.y, offsetBeforeIdle, accuracy: 1.0,
                       "Scrolled-up reader's viewport offset must not jump when a turn goes idle")
    }

    /// Verifies the active-turn window-hold hard cap counts expanded **entries** (including multi-slice
    /// assistant messages), not folded rows, so multi-slice rows followed by notices cannot grow the
    /// mounted entry count far past `shownEntries + maxWindowHoldGrowth`.
    func testWindowHoldEnforcesEntryCapWithMultiSliceRows() {
        let target = CompanionPreviewService.target
        let state = CompanionTranscriptSplitState()
        let limit = CompanionTimelineWindow.pageSize

        // Build ~50 assistant messages each expanding into >= 3 slices (~150 entries total) plus 1 live row.
        let paragraph = String(repeating: "Multi-slice paragraph content for window hold entry cap testing. ", count: 14)
        let multiSliceText = (1...5).map { "Section \($0)\n\n\(paragraph)" }.joined(separator: "\n\n")
        let sampleSlices = CompanionMessageSlices.slices(messageID: "sample", text: multiSliceText, streaming: false)
        XCTAssertGreaterThanOrEqual(sampleSlices.count, 3, "Each test message must expand into at least 3 slices")

        let rowCountForBudget = max(1, limit / sampleSlices.count)
        var rows: [CompanionTimelineRow] = (0..<rowCountForBudget).map { index in
            .item(.message(.init(id: "ms-\(index)", role: .assistant, text: multiSliceText)))
        }
        rows.append(.item(.message(.init(id: "ms-live", role: .assistant, text: "Live", isStreaming: true))))

        let initialWindow = CompanionTimelineWindow(rows: rows, limit: limit)
        XCTAssertGreaterThanOrEqual(initialWindow.entries.count, limit)
        _ = CompanionTranscriptSplit.split(initialWindow.entries, target: target, state: state, allowsWindowHold: true)
        let heldID = state.activeTurnWindowStartID
        XCTAssertEqual(heldID, initialWindow.entries.first?.id)

        // Append 10 one-entry notices: still within `limit + maxWindowHoldGrowth` entries -> hold stays active.
        for index in 0..<10 {
            rows.append(.item(.notice(id: "ms-notice-\(index)", text: "Notice \(index)")))
        }
        let withinCapWindow = state.buildWindow(
            in: rows, target: target, limit: limit,
            followLatest: true, bookmarkEntryID: nil, allowsHold: true
        )
        XCTAssertEqual(withinCapWindow.entries.first?.id, heldID)
        XCTAssertEqual(state.activeTurnWindowStartID, heldID)
        XCTAssertFalse(withinCapWindow.didExceedRetainedEntryCap)

        // Append 40 more one-entry notices: row count (~101) is STILL well below `limit + 32` (182),
        // but expanded entry count (~201) exceeds `limit + maxWindowHoldGrowth` -> must trim back to `limit`!
        for index in 10..<50 {
            rows.append(.item(.notice(id: "ms-notice-\(index)", text: "Notice \(index)")))
        }
        XCTAssertLessThan(rows.count, limit + CompanionTranscriptSplitState.maxWindowHoldGrowth,
                          "Precondition: folded row count must still be below entry cap to prove entry counting")
        let trimmedWindow = state.buildWindow(
            in: rows, target: target, limit: limit,
            followLatest: true, bookmarkEntryID: nil, allowsHold: true
        )
        XCTAssertTrue(trimmedWindow.didExceedRetainedEntryCap,
                      "Exceeding limit + maxWindowHoldGrowth expanded entries with multi-slice rows must trip the entry cap")
        XCTAssertNil(state.activeTurnWindowStartID,
                     "Tripping the entry cap must clear activeTurnWindowStartID")
        XCTAssertLessThanOrEqual(trimmedWindow.entries.count, limit + sampleSlices.count,
                                 "Trimmed window must return to the shownEntries budget without splitting a row")
        XCTAssertNotEqual(trimmedWindow.entries.first?.id, heldID)
    }

    /// Regression: calling `measureSize(forWidth: B)` followed by `viewDidLayoutSubviews()` restoring
    /// width A must invalidate B's cached height so a subsequent `measureSize(forWidth: A)` never
    /// returns width B's stale height.
    func testMeasureSizeNeverReturnsWidthBHeightAfterViewDidLayoutSubviewsRestoresWidthA() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let items: [CompanionTimelineItem] = (0..<12).map { index in
            .message(.init(id: "mw-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Width-paired cached height regression message \(index) with enough text to wrap at 386 pt."))
        }
        store.apply(.timeline(target, items: items, sequence: 19_500, reset: true, sessionID: "measure-width-pair"))

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 430, height: 932))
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

        let widthA: CGFloat = 386
        let widthB: CGFloat = 716
        let heightA = settledVC.measureSize(forWidth: widthA).height
        let heightB = settledVC.measureSize(forWidth: widthB).height
        XCTAssertGreaterThan(heightA - heightB, 50, "Precondition: 386 pt layout must be taller than 716 pt layout")

        // Simulate UIKit laying out the VC at width A right after measureSize(forWidth: B) cached heightB.
        settledVC.view.bounds = CGRect(x: 0, y: 0, width: widthA, height: heightA)
        settledVC.viewDidLayoutSubviews()

        let remeasuredA = settledVC.measureSize(forWidth: widthA).height
        XCTAssertEqual(remeasuredA, heightA, accuracy: 1.0,
                       "measureSize(forWidth: A) after viewDidLayoutSubviews at width A must return A's height, not B's stale cached height")
    }

    /// Regression: held-window version of `finalBeforeWorkerStartupOrPublicationNeverParsesOnTheUIBoundary`.
    /// When a streaming reply's final text arrives before the deferred Markdown worker has started or
    /// published while an active-turn window hold is engaged, enforcing the entry cap must use the exact
    /// same `deferred` + `intent` view as `CompanionTimelineWindow` and perform 0 main-thread Markdown parses.
    func testHeldWindowFinalBeforeWorkerStartupOrPublicationNeverParsesOnUIBoundary() throws {
        let target = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
        let scope = CompanionStreamRenderIntent.Scope(target: target, sessionID: "held-final-ui-boundary")
        let intent = CompanionStreamRenderIntent()
        let state = CompanionTranscriptSplitState()
        let limit = 10

        let baseRows: [CompanionTimelineRow] = (0..<12).map { index in
            .item(.notice(id: "held-n-\(index)", text: "Settled notice \(index)"))
        }
        let runningTool = CompanionTimelineRow.item(.tool(.init(id: "held-tool", name: "Bash", summary: "run", output: nil, state: .running)))
        let initial = CompanionMessage(id: "held-startup", role: .assistant, text: "Initial **prefix**.", isStreaming: true)
        let final = CompanionMessage(id: "held-startup", role: .assistant, text: String(repeating: "Final **complete** reply with markdown. ", count: 25), isStreaming: false)

        var parsedBytes = 0
        let measure: (() -> CompanionTimelineWindow) -> CompanionTimelineWindow = { body in
            CompanionStreamWork.$record.withValue({ event in
                if case .parsedBytes(let count) = event { parsedBytes += count }
            }, operation: body)
        }

        // Frame 1: streaming turn engages `activeTurnWindowStartID` while worker has not started yet.
        let frame1Rows = baseRows + [runningTool, .item(.message(initial))]
        let frame1Deferred = intent.beginFrame(scope: scope, receipt: .init())
        let frame1Window = measure {
            state.buildWindow(
                in: frame1Rows, target: target, limit: limit,
                followLatest: true, bookmarkEntryID: nil, allowsHold: true,
                deferred: frame1Deferred, intent: intent
            )
        }
        let initialRequests = intent.endFrame()
        XCTAssertEqual(initialRequests.count, 1)
        _ = CompanionTranscriptSplit.split(frame1Window.entries, target: target, state: state, allowsWindowHold: true)
        XCTAssertNotNil(state.activeTurnWindowStartID, "Precondition: active turn must engage activeTurnWindowStartID")

        // Frame 2: final non-streaming reply arrives before worker startup/publication while the running
        // tool keeps the turn live (window hold is actively checked).
        parsedBytes = 0
        let frame2Rows = baseRows + [runningTool, .item(.message(final))]
        let frame2Deferred = intent.beginFrame(scope: scope, receipt: .init())
        let frame2Window = measure {
            state.buildWindow(
                in: frame2Rows, target: target, limit: limit,
                followLatest: true, bookmarkEntryID: nil, allowsHold: true,
                deferred: frame2Deferred, intent: intent
            )
        }
        let finalRequests = intent.endFrame()
        XCTAssertEqual(parsedBytes, 0,
                       "Held-window entry-cap check must never parse a reserved final message on the UI thread before worker publication")
        XCTAssertEqual(finalRequests.count, 1)
        guard case .slice(_, let pending) = frame2Window.entries.last else {
            return XCTFail("Expected pending reserved final slice")
        }
        XCTAssertTrue(pending.blocks.isEmpty && pending.awaitingUpdate && pending.isLast)

        // Frame 3: scrolled-up reader (`followLatest == false`) with no live rows still holds the window
        // start while the final reply awaits worker publication — must also perform 0 UI-thread parses.
        parsedBytes = 0
        let frame3Rows = baseRows + [.item(.message(final))]
        let frame3Deferred = intent.beginFrame(scope: scope, receipt: .init())
        let frame3Window = measure {
            state.buildWindow(
                in: frame3Rows, target: target, limit: limit,
                followLatest: false, bookmarkEntryID: nil, allowsHold: true,
                deferred: frame3Deferred, intent: intent
            )
        }
        _ = intent.endFrame()
        XCTAssertEqual(parsedBytes, 0,
                       "Scrolled-up held window must also never parse a reserved final message on the UI thread")
        guard case .slice(_, let scrolledPending) = frame3Window.entries.last else {
            return XCTFail("Expected pending reserved final slice while scrolled up")
        }
        XCTAssertTrue(scrolledPending.blocks.isEmpty && scrolledPending.awaitingUpdate)
    }

    /// Regression: a paused reader whose bookmark equals the held window start (or sits later than a
    /// capped hold) must never lose their bookmarked row when multi-slice rows push the expanded entry
    /// count over `limit + maxWindowHoldGrowth` while folded row count stays under it, and must build in
    /// one pass with zero duplicate `CompanionStreamRenderIntent` requests.
    func testPausedReaderBookmarkEqualToOrAfterHeldEntrySurvivesMultiSliceCapInSinglePass() throws {
        let target = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
        let scope = CompanionStreamRenderIntent.Scope(target: target, sessionID: "paused-bookmark-cap")
        let limit = CompanionTimelineWindow.pageSize

        let paragraph = String(repeating: "Multi-slice paused bookmark regression text for entry cap testing. ", count: 14)
        let multiSliceText = (1...5).map { "Section \($0)\n\n\(paragraph)" }.joined(separator: "\n\n")
        let sampleSlices = CompanionMessageSlices.slices(messageID: "sample-pb", text: multiSliceText, streaming: false)
        XCTAssertGreaterThanOrEqual(sampleSlices.count, 3)

        let rowCountForBudget = max(1, limit / sampleSlices.count)
        let rows: [CompanionTimelineRow] = (0..<rowCountForBudget).map { index in
            .item(.message(.init(id: "pb-\(index)", role: .assistant, text: multiSliceText)))
        }
        let liveFinal = CompanionMessage(id: "pb-live", role: .assistant, text: "Final **reply** awaiting worker.", isStreaming: false)
        let liveStreaming = CompanionMessage(id: "pb-live", role: .assistant, text: "Streaming...", isStreaming: true)

        // Case A: bookmark == held entry, multi-slice rows + notices exceed entry cap while row count < cap.
        let stateA = CompanionTranscriptSplitState()
        let intentA = CompanionStreamRenderIntent()
        let initialRowsA = rows + [.item(.message(liveStreaming))]
        let initialWindowA = CompanionTimelineWindow(rows: initialRowsA, limit: limit)
        _ = CompanionTranscriptSplit.split(initialWindowA.entries, target: target, state: stateA, allowsWindowHold: true)
        let heldID = try XCTUnwrap(stateA.activeTurnWindowStartID)
        XCTAssertEqual(heldID, initialWindowA.entries.first?.id)

        // Reserve streaming message on intentA, then replace with final before worker publication + 50 notices.
        let d0 = intentA.beginFrame(scope: scope, receipt: .init())
        _ = stateA.buildWindow(in: initialRowsA, target: target, limit: limit, followLatest: true, bookmarkEntryID: nil, allowsHold: true, deferred: d0, intent: intentA)
        _ = intentA.endFrame()

        let overCapRowsA = rows + (0..<50).map { CompanionTimelineRow.item(.notice(id: "pb-n-\($0)", text: "Notice \($0)")) } + [.item(.message(liveFinal))]
        XCTAssertLessThan(overCapRowsA.count, limit + CompanionTranscriptSplitState.maxWindowHoldGrowth,
                          "Precondition: folded row count must stay below cap")
        var parsedA = 0
        let d1 = intentA.beginFrame(scope: scope, receipt: .init())
        let windowA = CompanionStreamWork.$record.withValue({ event in
            if case .parsedBytes(let c) = event { parsedA += c }
        }) {
            stateA.buildWindow(
                in: overCapRowsA, target: target, limit: limit,
                followLatest: false, bookmarkEntryID: heldID, allowsHold: true,
                deferred: d1, intent: intentA
            )
        }
        let requestsA = intentA.endFrame()
        XCTAssertTrue(windowA.entries.contains(where: { $0.id == heldID }),
                      "Paused reader whose bookmark equals heldID must keep the bookmarked row even when multi-slice entries exceed the hold cap")
        XCTAssertEqual(requestsA.count, 1, "Single-pass window must reserve/request the live message at most once")
        XCTAssertEqual(parsedA, 0, "Reserved final message must not parse on the UI thread")

        // Case B: heldID is EARLIER than bookmarkEntryID (both in settled history), multi-slice rows push
        // heldID past the hold cap -> hold trims away heldID, while bookmarkEntryID stays in the window in 1 pass.
        let stateB = CompanionTranscriptSplitState()
        let intentB = CompanionStreamRenderIntent()
        _ = CompanionTranscriptSplit.split(initialWindowA.entries, target: target, state: stateB, allowsWindowHold: true)
        let bookmarkRowID = "message:pb-5"
        let dB0 = intentB.beginFrame(scope: scope, receipt: .init())
        _ = stateB.buildWindow(in: initialRowsA, target: target, limit: limit, followLatest: true, bookmarkEntryID: nil, allowsHold: true, deferred: dB0, intent: intentB)
        _ = intentB.endFrame()

        var parsedB = 0
        let dB1 = intentB.beginFrame(scope: scope, receipt: .init())
        let windowB = CompanionStreamWork.$record.withValue({ event in
            if case .parsedBytes(let c) = event { parsedB += c }
        }) {
            stateB.buildWindow(
                in: overCapRowsA, target: target, limit: limit,
                followLatest: false, bookmarkEntryID: bookmarkRowID, allowsHold: true,
                deferred: dB1, intent: intentB
            )
        }
        let requestsB = intentB.endFrame()
        XCTAssertTrue(windowB.didExceedRetainedEntryCap)
        XCTAssertNil(stateB.activeTurnWindowStartID, "Capped active-turn hold must clear")
        XCTAssertFalse(windowB.entries.contains(where: { $0.id == heldID }), "Held prefix earlier than bookmark must trim when over entry cap")
        XCTAssertTrue(windowB.entries.contains(where: { $0.id == bookmarkRowID }),
                      "Paused reader's own bookmark row must remain in the window when an earlier hold trims")
        XCTAssertEqual(requestsB.count, 1, "Single-pass fallbackRetaining trim must never double-request in CompanionStreamRenderIntent")
        XCTAssertEqual(parsedB, 0, "Reserved final message must not parse on the UI thread")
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

    /// Guardrail #2: verifies frozen `statRevision` catches up immediately on quiet settle, disconnect,
    /// error/scope replacement, and chat switch.
    func testFrozenStatRevisionCatchesUpOnDisconnectErrorAndChatSwitch() {
        let targetA = CompanionPreviewService.target
        let targetB = CompanionTarget(hostID: targetA.hostID, projectID: targetA.projectID, agentID: "other-agent")
        let scopeA = CompanionFileStatScope(target: targetA, sessionID: "s1", roots: .init(), epoch: "e1", trust: UUID(), context: .init())
        let scopeReconnect = CompanionFileStatScope(target: targetA, sessionID: "s2", roots: .init(), epoch: "e2", trust: UUID(), context: .init())
        let state = CompanionTranscriptSplitState()

        // While live, statRevision is frozen at its turn-start value (3) even as live revision advances to 7.
        XCTAssertEqual(state.effectiveSettledStatRevision(for: scopeA, current: 3, freeze: true), 3)
        XCTAssertEqual(state.effectiveSettledStatRevision(for: scopeA, current: 7, freeze: true), 3)

        // Quiet settle releases the freeze -> returns nil so scopedForSettled forwards live revision (7).
        state.releaseForQuietSettle()
        XCTAssertNil(state.effectiveSettledStatRevision(for: scopeA, current: 7, freeze: false))

        // Re-freeze, then simulate disconnect/recovery (`freeze: false`) -> immediate catch-up.
        XCTAssertEqual(state.effectiveSettledStatRevision(for: scopeA, current: 7, freeze: true), 7)
        XCTAssertNil(state.effectiveSettledStatRevision(for: scopeA, current: 9, freeze: false))
        XCTAssertNil(state.frozenStatRevision)

        // Re-freeze, then simulate reconnect/error with a new statScope -> immediately adopts new scope's revision.
        XCTAssertEqual(state.effectiveSettledStatRevision(for: scopeA, current: 9, freeze: true), 9)
        XCTAssertEqual(state.effectiveSettledStatRevision(for: scopeReconnect, current: 12, freeze: true), 12)

        // Chat switch resets splitState -> frozenStatRevision cleared.
        state.reset(for: targetB)
        XCTAssertNil(state.frozenStatRevision)
        XCTAssertNil(state.frozenStatScope)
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

    /// End-to-end test: a settled row referencing a file that is initially missing renders no chip;
    /// during a live turn a tool creates the file (0 mid-turn host rebuilds while `statRevision` is
    /// frozen), and once the turn finishes and settles, `statRevision` catches up and the file chip
    /// appears on the settled row.
    func testMissingSettledFileChipAppearsAfterToolCreatesFileMidTurn() async throws {
        let service = SettledHostMockService()
        service.confirmedPaths = []
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        var hosts = CompanionPreviewService.hosts(now: .now)
        for index in hosts.indices { hosts[index].richContentAvailable = true }
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let createdPath = "created-mid-turn.swift"
        let sessionID = "missing-file-appears"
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

        for index in 0..<8 {
            if index == 4 {
                applyWire("agent_message", data: [
                    "messageId": .string("mf-\(index)"),
                    "text": .string("Once ready, inspect `\(createdPath)`.")
                ], feedStore: false)
            } else {
                applyWire(index.isMultiple(of: 2) ? "user_message" : "agent_message", data: [
                    "messageId": .string("mf-\(index)"),
                    "text": .string("Context row \(index).")
                ], feedStore: false)
            }
        }
        store.apply(.timeline(target, items: projector.items, sequence: projector.lastSequence, reset: true, sessionID: sessionID))

        var recordedChips: Set<CompanionRawPath> = []
        let oldChipProbe = CompanionContentChipProbe.record
        CompanionContentChipProbe.record = { ref, _, _ in
            recordedChips.insert(CompanionRawPath(ref.id))
        }
        var hostUpdates = 0
        let oldHostUpdate = CompanionSettledEnvironmentProbe.onHostUpdate
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in hostUpdates += 1 }

        let (window, previous) = try makeKeyWindow()
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionContentChipProbe.record = oldChipProbe
            CompanionSettledEnvironmentProbe.onHostUpdate = oldHostUpdate
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        try await pump(window, cycles: 35)
        let targetChipKey = CompanionRawPath(CompanionContentReference.file(createdPath).id)
        XCTAssertFalse(recordedChips.contains(targetChipKey),
                       "Precondition: missing file must not render a chip before creation")

        // Live turn: tool creates the file on disk and completes mid-turn.
        hostUpdates = 0
        applyWire("agent_message_chunk", data: ["messageId": .string("mf-live"), "text": .string("Creating file...")])
        try await pump(window, cycles: 10)
        service.confirmedPaths = [createdPath]
        applyWire("tool_call", data: [
            "toolCallId": .string("mf-create"), "title": .string("Write"), "status": .string("in_progress"),
            "rawInput": .object(["file_path": .string(createdPath)])
        ])
        try await pump(window, cycles: 8)
        applyWire("tool_call_update", data: [
            "toolCallId": .string("mf-create"), "title": .string("Write"), "status": .string("completed"),
            "rawInput": .object(["file_path": .string(createdPath)]),
            "rawOutput": .string("Created `\(createdPath)`")
        ])
        try await pump(window, cycles: 12)
        XCTAssertEqual(hostUpdates, 0,
                       "Mid-turn tool creation must not rebuild the settled host while frozen statRevision holds")

        // End the turn: after quiet settle, frozen statRevision catches up, re-stats the settled row,
        // and the newly created file chip appears on the settled message.
        applyWire("turn_ended", data: ["stopReason": .string("end_turn")])
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline && !recordedChips.contains(targetChipKey) {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(recordedChips.contains(targetChipKey),
                      "After turn end and quiet settle, frozen statRevision must catch up so the newly created file chip appears")
    }

    private func findSettledHostController(in root: UIViewController) -> CompanionSettledHostViewController? {
        if let vc = root as? CompanionSettledHostViewController { return vc }
        for child in root.children {
            if let found = findSettledHostController(in: child) { return found }
        }
        return nil
    }

    private func waitForRenderedCenterPixel(
        in view: UIView,
        window: UIWindow,
        predicate: ((r: UInt8, g: UInt8, b: UInt8)) -> Bool
    ) async throws -> (r: UInt8, g: UInt8, b: UInt8) {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var lastPixel: (r: UInt8, g: UInt8, b: UInt8) = (0, 0, 0)
        var attempts = 0
        while attempts < 5 || ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            let bounds = view.bounds
            if bounds.width > 0 && bounds.height > 0 {
                attempts += 1
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = false
                let snapshot = UIGraphicsImageRenderer(size: bounds.size, format: format).image { _ in
                    view.drawHierarchy(in: bounds, afterScreenUpdates: true)
                }
                if let px = Self.sampleCenterPixel(of: snapshot) {
                    lastPixel = px
                    if predicate(px) { return px }
                }
            } else if ContinuousClock.now >= deadline {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for expected rendered pixel; last center pixel was \(lastPixel)")
        return lastPixel
    }

    private static func makeSolidBMP(red: UInt8, green: UInt8, blue: UInt8, width: Int = 16, height: Int = 16) -> Data {
        let rowStride = ((width * 3 + 3) / 4) * 4
        let pixelBytes = rowStride * height
        let fileSize = 54 + pixelBytes
        var data = Data(count: fileSize)
        data[0] = 0x42; data[1] = 0x4D // "BM"
        func writeU32(_ offset: Int, _ value: UInt32) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        func writeU16(_ offset: Int, _ value: UInt16) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.replaceSubrange(offset..<(offset + 2), with: $0) }
        }
        writeU32(2, UInt32(fileSize))
        writeU32(10, 54) // pixel data offset
        writeU32(14, 40) // BITMAPINFOHEADER size
        writeU32(18, UInt32(width))
        writeU32(22, UInt32(height))
        writeU16(26, 1)  // planes
        writeU16(28, 24) // 24-bit BGR
        writeU32(34, UInt32(pixelBytes))
        for y in 0..<height {
            let rowStart = 54 + y * rowStride
            for x in 0..<width {
                let p = rowStart + x * 3
                data[p] = blue
                data[p + 1] = green
                data[p + 2] = red
            }
        }
        return data
    }

    private static func sampleCenterPixel(of image: UIImage) -> (r: UInt8, g: UInt8, b: UInt8)? {
        guard let cgImage = image.cgImage, cgImage.width >= 4, cgImage.height >= 4 else { return nil }
        let cropRect = CGRect(x: cgImage.width / 2 - 2, y: cgImage.height / 2 - 2, width: 4, height: 4)
        guard let center = cgImage.cropping(to: cropRect) else { return nil }
        var pixel: [UInt8] = [0, 0, 0, 0]
        guard let context = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(center, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (pixel[0], pixel[1], pixel[2])
    }

    func testLayoutFrameSinkCommitPendingConsumesStaleSignalAndNotifiesOnSubsequentLayout() async throws {
        let sink = CompanionLayoutFrameSink()
        let signal = CompanionLayoutFrameSignal()
        let viewport = CompanionReadingViewport()
        let visibility = CompanionTranscriptViewportVisibility()
        viewport.metrics = CompanionScrollMetrics(offset: 0, contentHeight: 600, containerHeight: 400, topInset: 0, bottomInset: 0)
        sink.bind(viewport: viewport, signal: signal, visibility: visibility)
        sink.shouldNotifySignal = true

        // Layout #1 defers frames and queues an async post-layout signal.
        sink.updateSettled(localFrames: ["m-1": 0...100, "m-2": 110...210])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 220)
        XCTAssertTrue(viewport.frames.isEmpty, "Deferred layout frames must wait until commit")
        XCTAssertEqual(signal.revision, 0)

        // Synchronous caller consumes pending frames before the queued task runs.
        sink.commitPending(to: viewport)
        XCTAssertEqual(viewport.frames["m-1"], 24...124)
        XCTAssertEqual(viewport.frameContentHeight, 244)

        // When the stale queued task wakes, it must still update viewport visibility without bumping signal.
        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(signal.revision, 0,
                       "A stale post-layout wake after synchronous commitPending must not bump frameSignal")
        XCTAssertTrue(visibility.isVisible("m-1"),
                      "Viewport visibility must still refresh even when the stale signal bump is suppressed")

        // A newer layout after commitPending must still schedule and notify normally.
        sink.updateSettled(localFrames: ["m-1": 0...100, "m-2": 110...260])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 270)
        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(signal.revision, 1, "A newer layout after commitPending must notify frameSignal")
        sink.commitPending(to: viewport)
        XCTAssertEqual(viewport.frameContentHeight, 294)

        // Flipping shouldNotifySignal from false -> true after a visibility-only tail update must not
        // spuriously bump signal when the async visibility task wakes.
        sink.shouldNotifySignal = false
        sink.updateTail(localFrames: ["t-1": 0...40])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: 270, contentHeight: 310)
        sink.shouldNotifySignal = true
        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(signal.revision, 1,
                       "Flipping shouldNotifySignal after a visibility-only recompute must not bump frameSignal")
    }

    func testSynchronousJumpAfterPendingLayoutDoesNotTriggerSpuriousScrollToOrDuplicateSave() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        let items: [CompanionTimelineItem] = (0..<30).map { index in
            .message(.init(
                id: "jump-race-\(index)",
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: "Jump race message \(index) with enough text to wrap across multiple lines when width changes."
            ))
        }
        store.apply(.timeline(target, items: items, sequence: 50_000, reset: true, sessionID: "jump-race"))

        let bookmark = store.readingBookmark(for: target)
        bookmark.position = CompanionReadingPosition(followsLatest: false, entryID: "message:jump-race-2", offset: 0, shownEntries: 300)
        bookmark.hasMounted = true

        var triggerStopJump: ((String?, Bool) -> Void)?
        let oldStopJump = CompanionReadingRestoreProbe.stopJumpController
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        let oldOpening = CompanionReadingOpeningProbe.record
        CompanionReadingRestoreProbe.stopJumpController = { observedTarget, handler in
            if observedTarget == target { triggerStopJump = handler }
        }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            CompanionReadingRestoreProbe.stopJumpController = oldStopJump
            CompanionReadingRestoreProbe.deliver = oldDeliver
            CompanionReadingOpeningProbe.record = oldOpening
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let arrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.restoration?.outcome == .arrived
                && triggerStopJump != nil
                && bookmark.viewport.frames["message:jump-race-10"] != nil
        }
        XCTAssertTrue(arrived, "Paused transcript must arrive before jump race check")
        try await pump(window, cycles: 6)
        let jumpHandler = try XCTUnwrap(triggerStopJump)
        let initialWidthFrame = try XCTUnwrap(bookmark.viewport.frames["message:jump-race-10"])

        var spuriousDeliveries = 0
        var frameEventsAfterJump = 0
        CompanionReadingRestoreProbe.deliver = { _, attempt, _, _ in
            if attempt == 0 { spuriousDeliveries += 1 }
            return true
        }
        CompanionReadingOpeningProbe.record = { sample in
            if sample.target == target && sample.phase == .frames { frameEventsAfterJump += 1 }
        }

        // Trigger a real settled layout pass (narrowing width so row heights grow), then synchronously
        // invoke `jump(to:)` on the same MainActor turn before any async fallback task wakes.
        // (`onScrollGeometryChange` may already consume synchronously during `window.layoutIfNeeded()`;
        // after `jumpHandler`, no stale post-layout task may re-fire `handleReadingFramesUpdated`.)
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 852)
        window.layoutIfNeeded()
        frameEventsAfterJump = 0
        spuriousDeliveries = 0
        jumpHandler("message:jump-race-10", true)

        // Let the queued post-layout task wake without triggering another layout change.
        await Task.yield()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(spuriousDeliveries, 0,
                       "Consuming pending frames in jump(to:) must suppress any stale handleReadingFramesUpdated scrollTo")
        XCTAssertEqual(frameEventsAfterJump, 0,
                       "Stale queued post-layout task must not re-fire handleReadingFramesUpdated after jump consumed pending frames")
        XCTAssertEqual(bookmark.position.entryID, "message:jump-race-10")
        let narrowedFrame = try XCTUnwrap(bookmark.viewport.frames["message:jump-race-10"])
        XCTAssertNotEqual(narrowedFrame, initialWidthFrame,
                          "Synchronous jump must commit the fresh narrowed frames immediately")

        // A newer layout pass after the jump must still notify handleReadingFramesUpdated normally.
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.layoutIfNeeded()
        let notifiedAfterLaterLayout = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return frameEventsAfterJump >= 1
        }
        XCTAssertTrue(notifiedAfterLaterLayout,
                      "A subsequent layout change after synchronous jump must still notify handleReadingFramesUpdated")
    }

    func testEmitThenSynchronousConsumeBeforeOnChangeDeliverySkipsHandlerSaveAndScroll() async throws {
        // 1. Unit contract on CompanionLayoutFrameSink: after the queued task bumps signal.revision,
        // a synchronous consumer claims the unhandled update bit so the later handler call gets false.
        let sink = CompanionLayoutFrameSink()
        let signal = CompanionLayoutFrameSignal()
        let viewport = CompanionReadingViewport()
        let visibility = CompanionTranscriptViewportVisibility()
        viewport.metrics = CompanionScrollMetrics(offset: 0, contentHeight: 600, containerHeight: 400, topInset: 0, bottomInset: 0)
        sink.bind(viewport: viewport, signal: signal, visibility: visibility)
        sink.shouldNotifySignal = true

        sink.updateSettled(localFrames: ["m-1": 0...100])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 100)
        await Task.yield()
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(signal.revision, 1, "Queued wake must emit frameSignal revision")

        let firstClaim = sink.commitPending(to: viewport)
        XCTAssertTrue(firstClaim, "Synchronous consumer before .onChange delivery must claim the unhandled layout update")
        XCTAssertEqual(viewport.frames["m-1"], 24...124)

        let secondClaim = sink.commitPending(to: viewport)
        XCTAssertFalse(secondClaim, "Late .onChange handler delivery after synchronous consume must not claim the already-handled update")

        // 2. Mounted view contract: emit (queued task bumps signal) -> synchronous jump consumes BEFORE
        // SwiftUI delivers .onChange -> .onChange delivery must not trigger save or scrollTo.
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        let items: [CompanionTimelineItem] = (0..<30).map { index in
            .message(.init(
                id: "emit-consume-\(index)",
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: "Emit-then-consume message \(index) with enough text to wrap across multiple lines when width narrows."
            ))
        }
        store.apply(.timeline(target, items: items, sequence: 51_000, reset: true, sessionID: "emit-consume"))

        let bookmark = store.readingBookmark(for: target)
        bookmark.position = CompanionReadingPosition(followsLatest: false, entryID: "message:emit-consume-2", offset: 0, shownEntries: 300)
        bookmark.hasMounted = true

        var boundSink: CompanionLayoutFrameSink?
        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in boundSink = sink }
        var triggerStopJump: ((String?, Bool) -> Void)?
        let oldStopJump = CompanionReadingRestoreProbe.stopJumpController
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        let oldOpening = CompanionReadingOpeningProbe.record
        CompanionReadingRestoreProbe.stopJumpController = { observedTarget, handler in
            if observedTarget == target { triggerStopJump = handler }
        }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            CompanionReadingRestoreProbe.stopJumpController = oldStopJump
            CompanionReadingRestoreProbe.deliver = oldDeliver
            CompanionReadingOpeningProbe.record = oldOpening
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let arrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.restoration?.outcome == .arrived
                && triggerStopJump != nil
                && boundSink != nil
                && bookmark.viewport.frames["message:emit-consume-10"] != nil
        }
        XCTAssertTrue(arrived)
        try await pump(window, cycles: 6)
        let jumpHandler = try XCTUnwrap(triggerStopJump)
        let mountedSink = try XCTUnwrap(boundSink)

        var spuriousDeliveries = 0
        var frameEventsAfterJump = 0
        var savedFromFramesHandler = 0
        var lastOpeningPhase: CompanionReadingOpeningProbe.Phase?
        var signalBumps = 0
        var jumpedInsideEmitHook = false
        let oldSignalBump = CompanionSettledEnvironmentProbe.onFrameSignalBump
        defer { CompanionSettledEnvironmentProbe.onFrameSignalBump = oldSignalBump }
        CompanionSettledEnvironmentProbe.onFrameSignalBump = { _ in
            signalBumps += 1
            guard !jumpedInsideEmitHook else { return }
            jumpedInsideEmitHook = true
            XCTAssertEqual(frameEventsAfterJump, 0,
                           "Precondition: SwiftUI .onChange must not have delivered handleReadingFramesUpdated when frameSignal.revision emits")
            jumpHandler("message:emit-consume-10", true)
        }
        CompanionReadingRestoreProbe.deliver = { _, attempt, _, _ in
            if attempt == 0 { spuriousDeliveries += 1 }
            return true
        }
        CompanionReadingOpeningProbe.record = { sample in
            guard sample.target == target else { return }
            if sample.phase == .frames { frameEventsAfterJump += 1 }
            if sample.phase == .saved && lastOpeningPhase == .frames { savedFromFramesHandler += 1 }
            lastOpeningPhase = sample.phase
        }

        // Exercise the async `frameSignal` fallback path (row-frame shift without a ScrollGeometry change)
        // so `onScrollGeometryChange` does not consume it first. The synchronous jump runs directly inside
        // `onFrameSignalBump` (immediately after `frameSignal.revision &+= 1` and deterministically
        // before SwiftUI delivers `.onChange(of: frameSignal.revision)`).
        var shiftedLocal: [String: ClosedRange<Double>] = [:]
        for (id, range) in bookmark.viewport.frames {
            shiftedLocal[id] = max(0, range.lowerBound - 24 + 2)...max(0, range.upperBound - 24 + 2)
        }
        mountedSink.updateSettled(localFrames: shiftedLocal)
        let emitted = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(2)) {
            signalBumps > 0 && jumpedInsideEmitHook
        }
        XCTAssertTrue(emitted, "Precondition: frameSignal.revision must emit and trigger the synchronous jump inside the emit hook")
        // Flush SwiftUI so the already-emitted .onChange(of: frameSignal.revision) delivers now.
        window.layoutIfNeeded()
        try await pump(window, cycles: 5)

        XCTAssertEqual(spuriousDeliveries, 0,
                       "Late .onChange delivery after emit -> synchronous consume must not fire handleReadingFramesUpdated scrollTo")
        XCTAssertEqual(frameEventsAfterJump, 0,
                       "Late .onChange delivery after emit -> synchronous consume must skip handleReadingFramesUpdated")
        XCTAssertEqual(savedFromFramesHandler, 0,
                       "Late .onChange delivery after emit -> synchronous consume must not save from handleReadingFramesUpdated")
    }

    func testConsumeThenNewLayoutBeforeOldQueuedTaskRunsDeliversExactlyOneNotificationWithLatestFrames() async throws {
        let sink = CompanionLayoutFrameSink()
        let signal = CompanionLayoutFrameSignal()
        let viewport = CompanionReadingViewport()
        let visibility = CompanionTranscriptViewportVisibility()
        viewport.metrics = CompanionScrollMetrics(offset: 0, contentHeight: 600, containerHeight: 400, topInset: 0, bottomInset: 0)
        sink.bind(viewport: viewport, signal: signal, visibility: visibility)
        sink.shouldNotifySignal = true

        // Layout #1 queues Task #1.
        sink.updateSettled(localFrames: ["m-1": 0...100])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 100)
        XCTAssertEqual(signal.revision, 0)

        // Synchronous consume claims Layout #1 BEFORE Task #1 wakes.
        XCTAssertTrue(sink.commitPending(to: viewport))
        XCTAssertEqual(viewport.frameContentHeight, 124)

        // New Layout #2 arrives BEFORE Task #1 wakes.
        sink.updateSettled(localFrames: ["m-1": 0...180])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 180)

        // Task #1 wakes and emits exactly one notification for the latest frames.
        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(signal.revision, 1, "Consume -> new layout before old queued task must emit exactly one notification")
        XCTAssertTrue(sink.commitPending(to: viewport), "Handler must claim the new layout update")
        XCTAssertEqual(viewport.frames["m-1"], 24...204, "Handler must receive the latest frames")
        XCTAssertEqual(viewport.frameContentHeight, 204)

        await Task.yield()
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(signal.revision, 1, "No second notification may fire after the latest frames were claimed")
    }

    func testEmitThenNewLayoutBeforeDeliveryHandlesLatestFramesOnceWithoutLoss() async throws {
        let sink = CompanionLayoutFrameSink()
        let signal = CompanionLayoutFrameSignal()
        let viewport = CompanionReadingViewport()
        let visibility = CompanionTranscriptViewportVisibility()
        viewport.metrics = CompanionScrollMetrics(offset: 0, contentHeight: 600, containerHeight: 400, topInset: 0, bottomInset: 0)
        sink.bind(viewport: viewport, signal: signal, visibility: visibility)
        sink.shouldNotifySignal = true

        // Layout #1 emits revision 1.
        sink.updateSettled(localFrames: ["m-1": 0...100])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 100)
        await Task.yield()
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(signal.revision, 1)

        // Before delivery of revision 1, Layout #2 supersedes it with newer frames.
        sink.updateSettled(localFrames: ["m-1": 0...220])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 220)

        // Delivery of revision 1 handles Layout #2 (latest frames) once.
        XCTAssertTrue(sink.commitPending(to: viewport))
        XCTAssertEqual(viewport.frames["m-1"], 24...244, "Delivery must commit the latest superseded frames without loss")
        XCTAssertEqual(viewport.frameContentHeight, 244)

        // Layout #2's queued task wakes after the latest frames were already handled: no duplicate bump or claim.
        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(signal.revision, 1, "Already-handled superseded layout must not emit a duplicate notification")
        XCTAssertFalse(sink.commitPending(to: viewport), "Latest frames must be handled only once")
    }

    func testDirectWrittenFramesWithSettledChangeStillReachHandler() async throws {
        let sink = CompanionLayoutFrameSink()
        let signal = CompanionLayoutFrameSignal()
        let viewport = CompanionReadingViewport()
        let visibility = CompanionTranscriptViewportVisibility()
        viewport.metrics = CompanionScrollMetrics(offset: 0, contentHeight: 600, containerHeight: 400, topInset: 0, bottomInset: 0)
        sink.bind(viewport: viewport, signal: signal, visibility: visibility)
        sink.shouldNotifySignal = false

        // Direct write with settledChanged == true leaves pendingFrames == nil, yet must still reach handler.
        sink.updateSettled(localFrames: ["m-1": 0...100])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 100)
        XCTAssertEqual(viewport.frames["m-1"], 24...124)
        XCTAssertEqual(viewport.frameContentHeight, 124)

        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(signal.revision, 1, "Directly written frames with a settled change must still notify frameSignal")
        XCTAssertTrue(sink.commitPending(to: viewport),
                      "Handler must claim the direct-write settled change even though pendingFrames is nil")
        XCTAssertFalse(sink.commitPending(to: viewport), "Second claim after handler ran must return false")

        // A subsequent tail-only direct write (settledChanged == false) must not notify or mark unhandled.
        sink.updateTail(localFrames: ["t-1": 0...40])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: 100, contentHeight: 140)
        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(signal.revision, 1, "Tail-only direct write must stay silent")
        XCTAssertFalse(sink.commitPending(to: viewport))
    }

    /// Regression for hosted `CompanionHistoryReadingTests.testNewHistoryRestorationCannotReclaimPendingNativeTop`:
    /// when a history reload inserts the archive header (+36.33 pt) while native scroll-to-top is pending
    /// and `onScrollGeometryChange` arrives at `offset == 0` before the deferred `frameSignal` `.onChange`
    /// commits `pendingFrames`, completing native-top must not leave the pre-header bookmark active for
    /// `handleReadingFramesUpdated` to scroll down by the header height.
    func testNativeTopArrivalBeforeDeferredFrameCommitDoesNotReclaimArchiveHeaderOffset() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(ready, "Fixture must settle at bottom")

        let scroll = try XCTUnwrap(findScrollView(in: window))
        let preHeaderHeight = try XCTUnwrap(bookmark.viewport.frameContentHeight)
        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false)
        XCTAssertTrue(bookmark.viewport.isScrollingToTop)
        XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1)

        // Reload with archive header enabled (+36.33 pt above the first entry),
        // matching `CompanionHistoryReadingTests.testNewHistoryRestorationCannotReclaimPendingNativeTop`.
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        var reclaimedOffsets: [Double] = []
        CompanionReadingRestoreProbe.deliver = { _, attempt, offset, _ in
            if attempt == 0, offset > 1 { reclaimedOffsets.append(offset) }
            return true
        }
        defer { CompanionReadingRestoreProbe.deliver = oldDeliver }

        service.hasEarlierMessages = true
        await store.load(target, force: true)
        let revision = store.conversation(for: target).historyRevision
        let restored = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            bookmark.viewport.historyRevision == revision && bookmark.viewport.hasInitialized
                && !bookmark.viewport.isRestoring && bookmark.viewport.restoration?.outcome != nil
        }
        XCTAssertTrue(restored)
        XCTAssertEqual(bookmark.viewport.restoration?.outcome, .navigation)

        let settled = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.viewport.isScrollingToTop && scroll.contentSize.height > preHeaderHeight + 20
        }
        XCTAssertTrue(settled, "Native-top and archive-header layout must settle")
        try await pump(window, cycles: 8)
        XCTAssertGreaterThan(scroll.contentSize.height, preHeaderHeight + 20,
                             "Archive header must expand content height during the native-top transition")
        XCTAssertTrue(reclaimedOffsets.isEmpty,
                      "Deferred frame commit after native-top arrival must not call scrollTo with a pre-header offset, got \(reclaimedOffsets)")
        XCTAssertEqual(scroll.contentOffset.y + scroll.adjustedContentInset.top, 0, accuracy: 1,
                       "Deferred frame commit after native-top arrival must not reclaim the archive-header offset")
        XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1,
                       "Bookmark offset must remain at physical top (0)")
        XCTAssertFalse(bookmark.viewport.isScrollingToTop,
                       "Native-top state must settle cleanly once matching frames are committed")
    }

    /// Regression for #1316 navigation-bar disappearance (`CompanionVoiceReturnBarGeometryTests`):
    /// Regression for #1316: verifies the chat's navigation bar, title, toolbar controls, back button,
    /// and status-bar scroll-to-top stay intact across mount, late history load, approvals teardown,
    /// remount, live streaming, quiet-settle promotion, and landscape/portrait rotation, while
    /// `CompanionSettledHostViewController` and its child `UIHostingController` remain isolated from
    /// the enclosing `UINavigationController` / `UITabBarController`.
    func testSettledHostKeepsNavigationBarVisibleThroughMountStreamPromotionAndRotation() async throws {
        func findBars(_ view: UIView) -> [UINavigationBar] {
            (view as? UINavigationBar).map { [$0] } ?? view.subviews.flatMap(findBars)
        }
        func findControls(_ view: UIView) -> [UIControl] {
            (view as? UIControl).map { [$0] } ?? view.subviews.flatMap(findControls)
        }
        func isShown(_ view: UIView) -> Bool {
            var current: UIView? = view
            while let each = current {
                if each.isHidden || each.alpha < 0.05 { return false }
                current = each.superview
            }
            return view.window != nil
        }
        func findNavController(_ vc: UIViewController?) -> UINavigationController? {
            guard let vc else { return nil }
            if let nav = vc as? UINavigationController { return nav }
            return vc.children.lazy.compactMap(findNavController).first
        }
        func findSettledVC(_ vc: UIViewController?) -> CompanionSettledHostViewController? {
            guard let vc else { return nil }
            if let settled = vc as? CompanionSettledHostViewController { return settled }
            return vc.children.lazy.compactMap(findSettledVC).first
        }
        func tapNavigationBarControl(in bar: UINavigationBar, matchingLabel: String? = nil, leadingFallback: Bool = false) -> Bool {
            if let label = matchingLabel {
                if let control = findControls(bar).first(where: { isShown($0) && $0.accessibilityLabel == label }) {
                    control.sendActions(for: .touchUpInside)
                    return true
                }
                if CompanionAnimatedGIFRouteTests.activate(label: label, in: bar) {
                    return true
                }
            }
            if leadingFallback {
                let leadingControls = findControls(bar)
                    .filter { isShown($0) && !$0.frame.isEmpty }
                    .sorted { $0.convert($0.bounds, to: bar).minX < $1.convert($1.bounds, to: bar).minX }
                if let leading = leadingControls.first(where: {
                    let typeName = String(describing: type(of: $0))
                    return typeName.contains("Button") && $0.convert($0.bounds, to: bar).minX < bar.bounds.midX
                }) {
                    leading.sendActions(for: .touchUpInside)
                    return true
                }
            }
            return false
        }
        @discardableResult
        func assertBarHealthy(in window: UIWindow, root: UIViewController, expectedTitle: String, expectSettledMounted: Bool, phase: String) throws -> UINavigationBar {
            let nav = try XCTUnwrap(findNavController(root), "\(phase): UINavigationController must exist")
            XCTAssertFalse(nav.isNavigationBarHidden, "\(phase): UINavigationController must not hide navigation bar")
            let shownBars = findBars(window).filter { isShown($0) && !$0.frame.isEmpty }
            let bar = try XCTUnwrap(shownBars.first, "\(phase): visible UINavigationBar must be measured")
            XCTAssertEqual(bar.topItem?.title, expectedTitle, "\(phase): navigation title must remain intact")
            let barControls = findControls(bar).filter(isShown)
            XCTAssertFalse(barControls.isEmpty, "\(phase): navigation bar controls must stay visible")
            if expectSettledMounted {
                let settled = try XCTUnwrap(findSettledVC(root), "\(phase): settled host VC must be mounted")
                XCTAssertNotNil(settled.parent, "\(phase): settled host VC must keep UIKit parent containment")
                XCTAssertTrue(settled.hostingController?.parent === settled, "\(phase): child hosting VC must keep UIKit parent containment")
                XCTAssertNil(settled.navigationController, "\(phase): settled host VC must not link to ancestor UINavigationController")
                XCTAssertNil(settled.hostingController?.navigationController, "\(phase): child hosting VC must not link to ancestor UINavigationController")
                XCTAssertNil(settled.tabBarController, "\(phase): settled host VC must not link to ancestor UITabBarController")
                XCTAssertNil(settled.hostingController?.tabBarController, "\(phase): child hosting VC must not link to ancestor UITabBarController")
            }
            return bar
        }

        let store = CompanionStore(service: CompanionPreviewService(showsDispatcher: true))
        store.start()
        let target = CompanionPreviewService.dispatcherTarget
        let started = await CompanionMediaRouteHarness.waitUntil { store.hosts.contains { $0.id == target.hostID } }
        XCTAssertTrue(started)
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now, dispatcher: true)))
        let agent = try XCTUnwrap(store.agent(for: target))

        var closeTapped = false
        var hostUpdateCount = 0
        let oldHostUpdate = CompanionSettledEnvironmentProbe.onHostUpdate
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in hostUpdateCount += 1 }
        defer { CompanionSettledEnvironmentProbe.onHostUpdate = oldHostUpdate }

        let (window, previous) = try makeKeyWindow()
        let root = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent, isVisible: true, hasExternalLeadingControls: true)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Close Dispatcher", systemImage: "xmark") { closeTapped = true }
                            .labelStyle(.iconOnly).frame(width: 44, height: 44)
                    }
                }
        })
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.shutdown() }

        // 1. Initial mount (empty transcript)
        try await pump(window, cycles: 6)
        try assertBarHealthy(in: window, root: root, expectedTitle: agent.displayName, expectSettledMounted: false, phase: "initial mount")

        // 2. Late history load -> mounts CompanionSettledHostViewController
        await store.load(target)
        let loaded = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return findSettledVC(root)?.hostingController != nil
        }
        XCTAssertTrue(loaded)
        try assertBarHealthy(in: window, root: root, expectedTitle: agent.displayName, expectSettledMounted: true, phase: "after load")

        // 3. Approvals timeline (tears down settled host, mirroring CompanionVoiceReturnBarGeometryTests)
        let approvals: [CompanionTimelineItem] = (1...2).map { index in
            .approval(.init(id: "nav-reg-\(index)", toolName: "Bash", summary: "Run \(index)",
                            title: "Run \(index)",
                            options: [.init(id: "allow-\(index)", label: "Allow", kind: .allowOnce)]))
        }
        store.apply(.timeline(target, items: approvals, sequence: 1_000_000, reset: false, sessionID: "nav-reg"))
        let tornDown = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return findSettledVC(root) == nil
        }
        XCTAssertTrue(tornDown, "Approvals timeline must tear down settled host")
        try assertBarHealthy(in: window, root: root, expectedTitle: agent.displayName, expectSettledMounted: false, phase: "after approvals teardown")

        // 4. Remount settled host + streaming chunks + quiet-settle promotion (condition-based wait)
        let bookmark = store.readingBookmark(for: target)
        var items: [CompanionTimelineItem] = (0..<24).map {
            .message(.init(id: "nav-m-\($0)", role: $0.isMultiple(of: 2) ? .user : .assistant,
                           text: "Navigation regression message \($0) with enough text to scroll cleanly."))
        }
        store.apply(.timeline(target, items: items, sequence: 1_000_001, reset: true, sessionID: "nav-reg-2"))
        let remountedRevision = store.conversation(for: target).historyRevision
        let remounted = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.historyRevision == remountedRevision
                && findSettledVC(root)?.hostingController != nil
        }
        XCTAssertTrue(remounted)
        // Allow one render after the history task completes so `splitState` anchors the idle tail start.
        try await pump(window, cycles: 5)
        let updatesBeforeStream = hostUpdateCount
        items.append(.message(.init(id: "nav-live", role: .assistant, text: "Streaming chunk 1...", isStreaming: true)))
        store.apply(.upsert(target, items.last!, sequence: 1_000_002))
        try await pump(window, cycles: 5)
        XCTAssertEqual(hostUpdateCount, updatesBeforeStream,
                       "Starting a live stream must keep the prior idle row in tail without rebuilding the settled host")
        try assertBarHealthy(in: window, root: root, expectedTitle: agent.displayName, expectSettledMounted: true, phase: "during stream")

        let updatesBeforePromote = hostUpdateCount
        store.apply(.upsert(target, .message(.init(id: "nav-live", role: .assistant, text: "Streaming chunk 1 finished.", isStreaming: false)), sequence: 1_000_003))
        let promoted = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return hostUpdateCount > updatesBeforePromote && findSettledVC(root)?.hostingController != nil
        }
        XCTAssertTrue(promoted, "Quiet-settle promotion must update the settled host")
        try assertBarHealthy(in: window, root: root, expectedTitle: agent.displayName, expectSettledMounted: true, phase: "after quiet-settle promotion")

        // 5. Landscape and portrait size transitions (condition-based waits on bar width)
        let originalFrame = window.frame
        let landscapeWidth = max(originalFrame.width, originalFrame.height)
        window.frame = CGRect(x: 0, y: 0, width: landscapeWidth, height: min(originalFrame.width, originalFrame.height))
        let landscapeSettled = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return findBars(window).contains { isShown($0) && abs($0.frame.width - landscapeWidth) < 1 }
        }
        XCTAssertTrue(landscapeSettled, "Navigation bar must resize to landscape width")
        try assertBarHealthy(in: window, root: root, expectedTitle: agent.displayName, expectSettledMounted: true, phase: "landscape rotation")

        window.frame = originalFrame
        let portraitSettled = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return findBars(window).contains { isShown($0) && abs($0.frame.width - originalFrame.width) < 1 }
        }
        XCTAssertTrue(portraitSettled, "Navigation bar must resize back to portrait width")
        let dispatcherBar = try assertBarHealthy(in: window, root: root, expectedTitle: agent.displayName, expectSettledMounted: true, phase: "portrait restore")

        // Tap the leading toolbar control ("Close Dispatcher") and verify its action fires.
        XCTAssertTrue(tapNavigationBarControl(in: dispatcherBar, matchingLabel: "Close Dispatcher", leadingFallback: true),
                      "Toolbar control must be tappable inside the navigation bar")
        XCTAssertTrue(closeTapped, "Tapping the toolbar control must invoke its action")

        // 6. Status-bar tap (`scrollViewShouldScrollToTop`) still works
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let atBottom = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && (scroll.contentOffset.y + scroll.adjustedContentInset.top) > 20
        }
        XCTAssertTrue(atBottom)
        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false,
                      "Status-bar scroll-to-top must continue working with isolated settled host")
        let reachedTop = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            abs(scroll.contentOffset.y + scroll.adjustedContentInset.top) <= 1
        }
        XCTAssertTrue(reachedTop, "Status-bar scroll-to-top must reach physical top")
        try assertBarHealthy(in: window, root: root, expectedTitle: agent.displayName, expectSettledMounted: true, phase: "after status-bar tap")

        // 7. Pushed chat inside CompanionRootView (TabView + NavigationStack): back button, title,
        //    toolbar, tab bar, and settled-host isolation all stay intact — and tapping Back pops the chat.
        let pushedStore = CompanionStore(service: CompanionPreviewService(showsDispatcher: true))
        pushedStore.start()
        let pushedTarget = CompanionPreviewService.target
        let pushedStarted = await CompanionMediaRouteHarness.waitUntil { pushedStore.hosts.contains { $0.id == pushedTarget.hostID } }
        XCTAssertTrue(pushedStarted)
        pushedStore.apply(.hosts(CompanionPreviewService.hosts(now: .now, dispatcher: true)))
        let pushedAgent = try XCTUnwrap(pushedStore.agent(for: pushedTarget))
        let suite = "settled-nav-pushed-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let preferences = CompanionPreferences(defaults: defaults)
        var navigation: Binding<CompanionNavigation>?
        let oldNavProbe = CompanionHomeBuildProbe.navigation
        CompanionHomeBuildProbe.navigation = { navigation = $0 }
        let (pushedWindow, pushedPrevious) = try makeKeyWindow()
        let pushedRoot = UIHostingController(rootView: CompanionRootView(store: pushedStore, preferences: preferences, onPair: {}, onSettings: {}))
        pushedWindow.rootViewController = pushedRoot
        pushedWindow.makeKeyAndVisible()
        defer {
            CompanionHomeBuildProbe.navigation = oldNavProbe
            pushedWindow.isHidden = true; pushedWindow.rootViewController = nil; pushedPrevious?.makeKey()
            pushedStore.shutdown(); defaults.removePersistentDomain(forName: suite)
        }
        let navReady = await CompanionMediaRouteHarness.waitUntil { navigation != nil }
        XCTAssertTrue(navReady)
        var navState = try XCTUnwrap(navigation).wrappedValue
        navState.open(pushedTarget, hosts: pushedStore.hosts)
        navigation?.wrappedValue = navState
        await pushedStore.load(pushedTarget)
        let pushedMounted = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            pushedWindow.layoutIfNeeded()
            guard findSettledVC(pushedRoot)?.hostingController != nil,
                  let nav = findNavController(pushedRoot),
                  nav.viewControllers.count >= 2,
                  nav.transitionCoordinator == nil else {
                return false
            }
            return true
        }
        XCTAssertTrue(pushedMounted)
        try await pump(pushedWindow, cycles: 4)
        let pushedBar = try assertBarHealthy(in: pushedWindow, root: pushedRoot, expectedTitle: pushedAgent.displayName, expectSettledMounted: true, phase: "pushed chat")
        let pushedNav = try XCTUnwrap(findNavController(pushedRoot))
        XCTAssertGreaterThanOrEqual(pushedNav.viewControllers.count, 2, "Pushed chat must remain pushed on NavigationStack with back navigation intact")

        // Tap the native Back button in the pushed navigation bar and verify it pops the stack.
        XCTAssertTrue(tapNavigationBarControl(in: pushedBar, matchingLabel: "Back", leadingFallback: true),
                      "Back button must be tappable inside the pushed navigation bar")
        let popped = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            pushedWindow.layoutIfNeeded()
            return pushedNav.viewControllers.count == 1
        }
        XCTAssertTrue(popped, "Tapping the native Back button must pop the pushed chat")
    }

    /// Regression for go-lag-log P2: if `frameContentHeight` stays nil/mismatched under test control
    /// when native scroll-to-top reaches offset 0, ownership (`isScrollingToTop`) must still clear
    /// immediately so subsequent saves and auto-follow are never blocked.
    func testNativeTopArrivalClearsOwnershipEvenWhenFrameHeightNeverMatches() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let oldDefer = CompanionSettledEnvironmentProbe.deferFrameSignalWake
        defer { CompanionSettledEnvironmentProbe.deferFrameSignalWake = oldDefer }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))

        // Pause at mid-chat first so `followLatest == false` (`frameSink.shouldNotifySignal == true`)
        // before installing the frame-hold gate and clearing `frameContentHeight`.
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: 1200 - scroll.adjustedContentInset.top), animated: false)
        let paused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.position.followsLatest && (bookmark.viewport.metrics?.normalizedOffset ?? 0) > 500
        }
        XCTAssertTrue(paused)

        // Hold all frame commits under test control so layout cannot overwrite `frameContentHeight = nil`.
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = { _ in true }
        bookmark.viewport.frameContentHeight = nil
        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false)
        XCTAssertTrue(bookmark.viewport.isScrollingToTop)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: false)
        let cleared = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.viewport.isScrollingToTop && abs(scroll.contentOffset.y + scroll.adjustedContentInset.top) <= 1
        }
        XCTAssertTrue(cleared, "Native-top ownership must clear immediately at offset 0 even when frameContentHeight is nil/mismatched")
        XCTAssertNil(bookmark.viewport.frameContentHeight, "Precondition: nil frameContentHeight must remain held under test control through arrival")
        XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1)
        XCTAssertNil(bookmark.position.entryID)

        // Subsequent user saves must work even while `frameContentHeight` remains nil.
        let midOffset: CGFloat = 420
        bookmark.viewport.isInteracting = true
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: midOffset - scroll.adjustedContentInset.top), animated: false)
        let savedMid = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs(bookmark.position.offset - Double(midOffset)) <= 2
        }
        bookmark.viewport.isInteracting = false
        XCTAssertTrue(savedMid, "Reading position saves must work again after native-top clears with mismatched heights")
        XCTAssertNil(bookmark.viewport.frameContentHeight, "Precondition: nil frameContentHeight must remain held during mid-scroll save")

        // Auto-follow must resume when scrolling back to bottom even while `frameContentHeight` stays nil.
        let bottomY = max(-scroll.adjustedContentInset.top,
                          scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: bottomY), animated: false)
        let followedAgain = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.position.followsLatest && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(followedAgain, "Auto-follow must work again after native-top clears with mismatched heights")
    }

    /// Regression for go-lag-log P2: under a controlled frame/content height mismatch, if native
    /// scroll-to-top arrival reports offset 0.8 and a subsequent non-interacting sample reports 0
    /// before deferred shifted frames publish, the second sample (`scrolledUp == true`) must NOT
    /// capture stale pre-header frames (which would shift the viewport to +36.33 pt on publish).
    func testNativeTopArrivalSamplesZeroPointEightThenZeroUnderHeightMismatchKeepsOffsetZero() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let oldDefer = CompanionSettledEnvironmentProbe.deferFrameSignalWake
        defer { CompanionSettledEnvironmentProbe.deferFrameSignalWake = oldDefer }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))

        // Pause at mid-chat so `followLatest == false` (`frameSink.shouldNotifySignal == true`)
        // before installing the frame-hold gate and loading the archive header.
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: 1200 - scroll.adjustedContentInset.top), animated: false)
        let paused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard !bookmark.position.followsLatest,
                  let metrics = bookmark.viewport.metrics,
                  let frameH = bookmark.viewport.frameContentHeight else { return false }
            return abs(metrics.contentHeight - frameH) < 1 && metrics.normalizedOffset > 500
        }
        XCTAssertTrue(paused)

        // Start native-top BEFORE loading the archive header so `restoreReadingPosition` exits
        // immediately (`.navigation`). With `onScrollGeometryChange` as the primary frame consumer,
        // archive-header frames commit synchronously with the height growth (eliminating the height
        // mismatch); we also exercise `0.8 -> 0` arrival samples and verify offset stays at 0.
        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false)
        XCTAssertTrue(bookmark.viewport.isScrollingToTop)

        service.hasEarlierMessages = true
        await store.load(target, force: true)
        let revision = store.conversation(for: target).historyRevision
        let headerSynced = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard bookmark.viewport.historyRevision == revision,
                  bookmark.viewport.hasInitialized,
                  let metrics = bookmark.viewport.metrics,
                  let frameH = bookmark.viewport.frameContentHeight else { return false }
            return abs(metrics.contentHeight - frameH) < 1
        }
        XCTAssertTrue(headerSynced, "Primary consumer must commit archive-header frames synchronously with contentHeight")

        // Deliver arrival samples 0.8 -> 0, plus verify defense-in-depth if frameContentHeight lags.
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top + 0.8), animated: false)
        let arrivedFirst = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.viewport.isScrollingToTop
                && (bookmark.viewport.metrics?.normalizedOffset ?? 99) <= 1
        }
        XCTAssertTrue(arrivedFirst)

        // Simulate a transient height mismatch across `0.8 -> 0` before coherent frames re-sync.
        let coherentHeight = try XCTUnwrap(bookmark.viewport.frameContentHeight)
        bookmark.viewport.frameContentHeight = coherentHeight - 36
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top + 0.8), animated: false)
        let atZeroPointEight = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs((bookmark.viewport.metrics?.normalizedOffset ?? -1) - 0.8) < 0.2
        }
        XCTAssertTrue(atZeroPointEight)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: false)
        let arrivedZero = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs(bookmark.viewport.metrics?.normalizedOffset ?? -1) < 0.2
        }
        XCTAssertTrue(arrivedZero)
        XCTAssertNil(bookmark.position.entryID, "Non-interacting 0.8 -> 0 samples under height mismatch must keep plain top bookmark")
        bookmark.viewport.frameContentHeight = coherentHeight
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top + 0.5), animated: false)
        try await pump(window, cycles: 4)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: false)
        try await pump(window, cycles: 6)

        XCTAssertEqual(scroll.contentOffset.y + scroll.adjustedContentInset.top, 0, accuracy: 1,
                       "Non-interacting 0.8 -> 0 arrival samples must keep offset at 0")
        XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1)
        XCTAssertNotNil(bookmark.position.entryID, "Entry-relative capture must resume once heights match")
    }

    /// Companion check for go-lag-log P2: under the exact same controlled height mismatch after
    /// native-top arrival (0.8 -> 0), if the user moves away from top before frames catch up,
    /// the user's position must win when shifted frames publish.
    func testNativeTopArrivalUnderHeightMismatchThenUserMoveLetsUserPositionWin() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let oldDefer = CompanionSettledEnvironmentProbe.deferFrameSignalWake
        var synchronizePosition: (@MainActor (Double) -> Void)?
        let oldPos = CompanionReadingRestoreProbe.positionController
        CompanionReadingRestoreProbe.positionController = { incoming, move in
            if incoming == target { synchronizePosition = move }
        }
        defer {
            CompanionSettledEnvironmentProbe.deferFrameSignalWake = oldDefer
            CompanionReadingRestoreProbe.positionController = oldPos
        }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))

        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: 1200 - scroll.adjustedContentInset.top), animated: false)
        let paused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard !bookmark.position.followsLatest,
                  let metrics = bookmark.viewport.metrics,
                  let frameH = bookmark.viewport.frameContentHeight else { return false }
            return abs(metrics.contentHeight - frameH) < 1 && metrics.normalizedOffset > 500
        }
        XCTAssertTrue(paused)

        // Start native-top BEFORE loading the archive header so `restoreReadingPosition` exits
        // immediately (`.navigation`).
        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false)

        service.hasEarlierMessages = true
        await store.load(target, force: true)
        let revision = store.conversation(for: target).historyRevision
        let headerSynced = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard bookmark.viewport.historyRevision == revision,
                  bookmark.viewport.hasInitialized,
                  let metrics = bookmark.viewport.metrics,
                  let frameH = bookmark.viewport.frameContentHeight else { return false }
            return abs(metrics.contentHeight - frameH) < 1
        }
        XCTAssertTrue(headerSynced)

        // Deliver arrival 0.8 -> 0, with a simulated transient mismatch across arrival, then user drags to 420.
        let coherentHeight = try XCTUnwrap(bookmark.viewport.frameContentHeight)
        bookmark.viewport.frameContentHeight = coherentHeight - 36
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top + 0.8), animated: false)
        let arrivedFirst = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.viewport.isScrollingToTop
                && (bookmark.viewport.metrics?.normalizedOffset ?? 99) <= 1
        }
        XCTAssertTrue(arrivedFirst)

        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top + 0.8), animated: false)
        let at08 = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs((bookmark.viewport.metrics?.normalizedOffset ?? -1) - 0.8) < 0.2
        }
        XCTAssertTrue(at08)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: false)
        let arrived0 = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs(bookmark.viewport.metrics?.normalizedOffset ?? -1) < 0.2
        }
        XCTAssertTrue(arrived0)
        // Let `completeNativeTopArrival`'s `scrollTo(edge: .top)` flush before simulating the user drag.
        try await pump(window, cycles: 3)

        // User touches and drags down to offset 420 while height lags.
        func findTouchAnchor(in view: UIView) -> CompanionReadingTouchObserver.Anchor? {
            if let anchor = view as? CompanionReadingTouchObserver.Anchor { return anchor }
            return view.subviews.lazy.compactMap(findTouchAnchor).first
        }
        let touchAnchor = try XCTUnwrap(findTouchAnchor(in: window))
        touchAnchor.touchBegan(at: CGPoint(x: touchAnchor.bounds.midX, y: touchAnchor.bounds.midY))
        let userOffset: CGFloat = 420
        bookmark.viewport.isInteracting = true
        try XCTUnwrap(synchronizePosition)(Double(userOffset))
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: userOffset - scroll.adjustedContentInset.top), animated: false)
        let savedUserMove = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs(bookmark.position.offset - Double(userOffset)) <= 2
        }
        bookmark.viewport.isInteracting = false
        XCTAssertTrue(savedUserMove, "User drag after arrival must save the user's offset immediately")

        // Restore coherent height and confirm the user's position wins (not pulled back to 0).
        bookmark.viewport.frameContentHeight = coherentHeight
        try await pump(window, cycles: 10)

        XCTAssertGreaterThanOrEqual(scroll.contentOffset.y + scroll.adjustedContentInset.top, 400,
                                    "User's move after arrival must win over the top bookmark once heights match")
        XCTAssertGreaterThanOrEqual(bookmark.position.offset, 400)
    }

    /// Regression for go-rev-1214 P3: touching the transcript from `onFrameSignalBump` right after
    /// "Show earlier messages" must NOT commit pending prepended frames inside `cancelReadingRestoration(.touch)`
    /// or claim the unhandled signal update, so `handleReadingFramesUpdated` still scrolls to keep
    /// the reader's message in place.
    func testShowEarlierThenTouchFromEmitHookKeepsReadersMessageInPlace() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })
        let items: [CompanionTimelineItem] = (0..<200).map { index in
            .message(.init(id: "earlier-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Earlier message \(index) with enough words to give distinct row height."))
        }
        store.apply(.timeline(target, items: items, sequence: 10_000, reset: true, sessionID: "show-earlier-touch"))

        var stopJump: (@MainActor (String?, Bool) -> Void)?
        let oldStopJump = CompanionReadingRestoreProbe.stopJumpController
        CompanionReadingRestoreProbe.stopJumpController = { t, handler in
            if t == target { stopJump = handler }
        }
        let oldBump = CompanionSettledEnvironmentProbe.onFrameSignalBump
        let oldBeforeCommit = CompanionSettledEnvironmentProbe.onBeforePendingFrameCommit
        defer {
            CompanionReadingRestoreProbe.stopJumpController = oldStopJump
            CompanionSettledEnvironmentProbe.onFrameSignalBump = oldBump
            CompanionSettledEnvironmentProbe.onBeforePendingFrameCommit = oldBeforeCommit
        }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        func findTouchAnchor(in view: UIView) -> CompanionReadingTouchObserver.Anchor? {
            if let anchor = view as? CompanionReadingTouchObserver.Anchor { return anchor }
            return view.subviews.lazy.compactMap(findTouchAnchor).first
        }

        let bookmark = store.readingBookmark(for: target)
        let readerEntryID = "message:earlier-50"
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.metrics?.isAtTrueBottom == true
                && stopJump != nil
                && findTouchAnchor(in: window) != nil
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let touchAnchor = try XCTUnwrap(findTouchAnchor(in: window))
        let jumpHandler = try XCTUnwrap(stopJump)

        // Scroll up to the top of the initial 150-entry window (at `message:earlier-50`).
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: false)
        let atWindowTop = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard !bookmark.position.followsLatest,
                  abs(bookmark.position.offset) <= 1,
                  bookmark.viewport.frames[readerEntryID] != nil,
                  bookmark.viewport.frames["message:earlier-0"] == nil,
                  let metrics = bookmark.viewport.metrics,
                  let frameH = bookmark.viewport.frameContentHeight else { return false }
            return abs(metrics.contentHeight - frameH) < 1
        }
        XCTAssertTrue(atWindowTop, "Precondition: reader must be paused at top of the 150-entry window")

        let anchorBefore = try XCTUnwrap(bookmark.viewport.frames[readerEntryID])
        let offsetBefore = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        let visualBefore = anchorBefore.lowerBound - offsetBefore

        var touchedInEmitHook = false
        let fireTouchIfNeeded: @MainActor () -> Void = {
            guard !touchedInEmitHook else { return }
            touchedInEmitHook = true
            touchAnchor.touchBegan(at: CGPoint(x: touchAnchor.bounds.midX, y: touchAnchor.bounds.midY))
        }
        CompanionSettledEnvironmentProbe.onFrameSignalBump = { _ in
            fireTouchIfNeeded()
        }
        CompanionSettledEnvironmentProbe.onBeforePendingFrameCommit = { pendingFrames in
            guard pendingFrames["message:earlier-0"] != nil else { return }
            fireTouchIfNeeded()
        }

        // Trigger "Show earlier messages"; the emit hook delivers a touch before `.onChange` runs.
        jumpHandler(nil, false)
        let prepended = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return touchedInEmitHook && bookmark.viewport.frames["message:earlier-0"] != nil
        }
        XCTAssertTrue(prepended, "Precondition: Show earlier must prepend earlier-0 and fire the emit-hook touch")
        try await pump(window, cycles: 15)

        let anchorAfter = try XCTUnwrap(bookmark.viewport.frames[readerEntryID])
        let offsetAfter = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertGreaterThan(anchorAfter.lowerBound, anchorBefore.lowerBound + 500,
                             "Precondition: prepended earlier messages must shift readerEntryID downward")
        XCTAssertGreaterThan(offsetAfter, 500,
                             "Touch inside Show Earlier emit hook must not drop the prepend compensation scroll")
        XCTAssertEqual(anchorAfter.lowerBound - offsetAfter, visualBefore, accuracy: 4,
                       "Reader's message must remain at the same viewport position after Show Earlier + emit-hook touch")
    }

    /// Regression for go-lag-log P2: continuous streaming height changes arriving while native
    /// scroll-to-top reaches offset 0 must not trap `isScrollingToTop`, must keep the reader at
    /// physical top, and must resume entry-relative bookmark capture once matching frames settle.
    func testNativeTopArrivalDuringContinuousStreamingClearsOwnershipAndResumesEntryCapture() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))

        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false)
        XCTAssertTrue(bookmark.viewport.isScrollingToTop)

        // Stream growing chunks while moving to offset 0 so contentHeight keeps changing during arrival.
        var accumulated = "Streaming during native-top arrival."
        for chunk in 1...6 {
            accumulated += "\n\nChunk \(chunk): " + String(repeating: "expanding height while arriving at top. ", count: 16)
            store.apply(.upsert(target, .message(.init(id: "reading-helper", role: .assistant, text: accumulated, isStreaming: true, subagentID: "preview-helper")), sequence: nil))
            if chunk == 2 {
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: false)
            }
            window.layoutIfNeeded()
            await Task.yield()
        }

        let clearedAtTop = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.viewport.isScrollingToTop
                && abs(scroll.contentOffset.y + scroll.adjustedContentInset.top) <= 1
        }
        XCTAssertTrue(clearedAtTop, "Native-top ownership must clear promptly despite streaming height changes during arrival")
        XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1)

        // Finish stream and verify entry-relative capture resumes once frames match contentHeight.
        store.apply(.upsert(target, .message(.init(id: "reading-helper", role: .assistant, text: accumulated + "\n\nDone.", isStreaming: false, subagentID: "preview-helper")), sequence: nil))
        let resumedEntry = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let metrics = bookmark.viewport.metrics, let frameH = bookmark.viewport.frameContentHeight else { return false }
            return abs(metrics.contentHeight - frameH) < 1 && bookmark.position.entryID != nil
        }
        XCTAssertTrue(resumedEntry, "Entry-relative bookmark capture must resume at top once matching frames arrive")
        XCTAssertEqual(scroll.contentOffset.y + scroll.adjustedContentInset.top, 0, accuracy: 1)
        XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1)
    }

    /// Regression for go-lag-log P2: replacing history with a short (single-message) or empty chat
    /// while native scroll-to-top is pending must not leave `isScrollingToTop` stuck or block
    /// auto-follow / subsequent saves.
    func testNativeTopOnShortAndEmptyChatWithHistoryReplacementClearsOwnership() async throws {
        for replacementItems in [
            [CompanionTimelineItem.message(.init(id: "short-only", role: .assistant, text: "Single short reply."))],
            [CompanionTimelineItem]()
        ] {
            let service = NativeTopArchiveHeaderMockService()
            let store = CompanionStore(service: service)
            let target = CompanionPreviewService.target
            let hosts = CompanionPreviewService.hosts(now: .now)
            store.apply(.hosts(hosts))
            await store.load(target)
            let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

            let (window, previous) = try makeKeyWindow()
            let host = UIHostingController(rootView: NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

            let bookmark = store.readingBookmark(for: target)
            let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true
            }
            XCTAssertTrue(ready)
            let scroll = try XCTUnwrap(findScrollView(in: window))

            XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false)
            XCTAssertTrue(bookmark.viewport.isScrollingToTop)

            // Replace history with a short or empty chat while native-top is pending.
            store.apply(.timeline(target, items: replacementItems, sequence: 999, reset: true, sessionID: "short-\(replacementItems.count)"))
            let settled = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return bookmark.viewport.hasInitialized
                    && !bookmark.viewport.isScrollingToTop
                    && bookmark.position.followsLatest
            }
            XCTAssertTrue(settled, "History replacement to \(replacementItems.count) item(s) must clear native-top ownership and restore following")
            XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1)
        }
    }

    /// Regression for #1316 reopen stall (1a): if `frameSignal.revision` advances before SwiftUI's
    /// `.onChange(of: frameSignal.revision)` registers its initial value, `initial: true` must still
    /// commit the staged pending frames, while an empty/no-op initial mount must emit 0 `.saved` and
    /// 0 empty-frames `.frames` handler passes.
    func testFrameSignalBumpedBeforeOnChangeRegistersCommitsPendingFramesWithoutEmptyPass() async throws {
        // Part A: empty chat mount with `initial: true` must produce 0 `.saved` and 0 empty `.frames` passes.
        do {
            let store = CompanionStore(service: SettledHostMockService())
            let target = CompanionPreviewService.target
            let hosts = CompanionPreviewService.hosts(now: .now)
            store.apply(.hosts(hosts))
            await store.load(target)
            store.apply(.timeline(target, items: [], sequence: 1000, reset: true, sessionID: "empty-init"))
            let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

            var emptyFrameProbes = 0
            var savedProbes = 0
            let oldRecord = CompanionReadingOpeningProbe.record
            defer { CompanionReadingOpeningProbe.record = oldRecord }
            CompanionReadingOpeningProbe.record = { sample in
                guard sample.target == target else { return }
                if sample.phase == .frames { emptyFrameProbes += 1 }
                if sample.phase == .saved { savedProbes += 1 }
            }

            let (window, previous) = try makeKeyWindow()
            let host = UIHostingController(rootView: NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }
            try await pump(window, cycles: 8)
            XCTAssertEqual(emptyFrameProbes, 0, "Empty chat mount must not run a frames handler pass with empty frames")
            XCTAssertEqual(savedProbes, 0, "Initial mount with nothing pending must not cause an extra save")
        }

        // Part B: pre-bump `frameSignal.revision` (0 -> 1) inside `onFrameSinkBind` before `.onChange`
        // registers, while holding all future wakes; `initial: true` must still commit the staged frames.
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        let oldDefer = CompanionSettledEnvironmentProbe.deferFrameSignalWake
        let oldRecord = CompanionReadingOpeningProbe.record
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            CompanionSettledEnvironmentProbe.deferFrameSignalWake = oldDefer
            CompanionReadingOpeningProbe.record = oldRecord
        }
        var preBumped = false
        var framesHandlerRuns = 0
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = { _ in true }
        CompanionReadingOpeningProbe.record = { sample in
            if sample.target == target && sample.phase == .frames {
                framesHandlerRuns += 1
            }
        }
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, signal in
            guard !preBumped else { return }
            preBumped = true
            sink.shouldNotifySignal = true
            sink.updateTail(localFrames: ["message:pre-bumped": 10...90])
            sink.updateRoot(topPadding: 24, settledOriginY: nil, tailOriginY: 0, contentHeight: 500)
            signal.bump()
        }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let committed = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            return preBumped && framesHandlerRuns >= 1
        }
        XCTAssertTrue(committed, ".onChange(of: frameSignal.revision, initial: true) must commit pending frames even when revision bumped before registration")
    }

    /// Regression for #1316 reopen stall (1b): when `CompanionSettledHostViewController` runs
    /// `viewDidLoad` and `layoutIfNeeded` while `window == nil` and is later attached to a window
    /// with the exact same bounds, it must still synchronize child hosting layout so `frameSink`
    /// receives settled row frames.
    func testSettledHostSyncsChildLayoutWhenAttachedToWindowWithUnchangedBounds() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        let items: [CompanionTimelineItem] = (0..<8).map { index in
            .message(.init(id: "offwin-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Off-window mount row \(index) with steady height."))
        }
        store.apply(.timeline(target, items: items, sequence: 1, reset: true, sessionID: "offwin"))

        let rows = store.timelineRows(for: target)
        let entries = CompanionTimelineEntry.entries(for: rows)
        let cache = CompanionTranscriptSectionCache(collectsScopeMetadata: true)
        let revision = cache.update(
            entries: entries,
            removesLeadingTopPadding: true,
            hintRowID: nil,
            queuePositions: [:],
            target: target,
            entryCapabilities: [],
            entryState: .init(
                canRetry: false,
                canRemoveQueued: false,
                canRespond: false,
                persistentApprovals: false,
                hostName: nil,
                richContentAvailable: false,
                richContentUnavailableMessage: "",
                recoveryIsVisible: false
            )
        )
        let viewport = CompanionReadingViewport()
        let signal = CompanionLayoutFrameSignal()
        let visibility = CompanionTranscriptViewportVisibility()
        let sink = CompanionLayoutFrameSink()
        sink.shouldNotifySignal = false
        sink.bind(viewport: viewport, signal: signal, visibility: visibility)
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 800)

        let invalidator = CompanionSettledLayoutInvalidator()
        let snapshot = CompanionSettledEnvironmentSnapshot(
            colorScheme: .light,
            dynamicTypeSize: .large,
            reduceMotion: false,
            legibilityWeight: nil,
            layoutDirection: .leftToRight,
            scenePhase: .active,
            palette: CompanionPalette(theme: .clubhouse, dark: false),
            contentPresenter: nil,
            fullEventPresenter: nil,
            markdownBlockPresenter: nil,
            senderResolver: CompanionSenderResolver(agents: []),
            performanceCounterID: nil,
            openURLRelayID: nil,
            standaloneOpenURLToken: 0
        )
        let refs = CompanionSettledEnvironmentRefs(
            performanceCounter: nil,
            openURLRelay: nil,
            fallbackOpenURL: nil,
            invalidator: invalidator,
            viewportVisibility: visibility
        )
        let vc = CompanionSettledHostViewController(
            revision: revision,
            cache: cache,
            store: store,
            expansion: store.transcriptExpansion(for: target),
            frameSink: sink,
            environment: snapshot,
            refs: refs
        )
        defer { vc.teardown(); store.stop() }

        // Trigger viewDidLoad + viewDidLayoutSubviews off-window (`window == nil`) at fixed bounds.
        let fixedFrame = CGRect(x: 0, y: 0, width: 358, height: 800)
        vc.view.frame = fixedFrame
        vc.view.setNeedsLayout()
        vc.view.layoutIfNeeded()
        XCTAssertEqual(vc.windowChildLayoutSyncCount, 0,
                       "Off-window layout must not consume the initial on-window child layout sync")
        XCTAssertEqual(vc.hostingController?.view.frame, CGRect(origin: .zero, size: fixedFrame.size),
                       "Precondition: child frame already matches fixedFrame before window attachment")
        // Clear any frames from off-window layout to simulate UIKit skipping child SwiftUI placement while detached.
        sink.clearSettled()
        viewport.frames.removeAll()

        // Attach to a real key window with the EXACT SAME bounds and lay out.
        let (window, previous) = try makeKeyWindow()
        let container = UIViewController()
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        container.addChild(vc)
        vc.view.frame = fixedFrame
        container.view.addSubview(vc.view)
        vc.didMove(toParent: container)
        window.layoutIfNeeded()

        let synced = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            return vc.windowChildLayoutSyncCount >= 1 && viewport.frames["message:offwin-0"] != nil
        }
        XCTAssertTrue(synced, "Attaching CompanionSettledHostViewController to a window with unchanged bounds must sync child layout and report settled frames")
    }

    /// Regression for #1316 reopen stall (2): even when every `frameSignal` wake is missed/dropped,
    /// `restoreReadingPosition` must claim pending frames on its 50 ms loop, restore a paused remount
    /// within a few frames (asserting `attempts` and elapsed duration), and keep total `.saved` count
    /// at 1 when the delayed signal wakes later.
    func testPausedRemountRecoversFromMissedFrameSignalWakeWithinMillisecondsAndWithoutDoubleSave() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let (window, previous) = try makeKeyWindow()
        let container = UIViewController()
        window.rootViewController = container
        window.makeKeyAndVisible()
        var hosted: UIViewController?
        func mount() {
            let child = UIHostingController(rootView: NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active))
            container.addChild(child)
            child.view.frame = container.view.bounds
            child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.view.addSubview(child.view)
            child.didMove(toParent: container)
            hosted = child
        }
        func unmount() {
            guard let child = hosted else { return }
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
            hosted = nil
        }
        defer { unmount(); window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        mount()
        let bookmark = store.readingBookmark(for: target)
        let firstReady = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(firstReady)
        let entryID = "message:reading-100"
        let firstFrame = try XCTUnwrap(bookmark.viewport.frames[entryID])
        let seed = CompanionReadingPosition(followsLatest: false, entryID: entryID,
            distanceFromEntry: 8, offset: firstFrame.lowerBound + 8, shownEntries: bookmark.position.shownEntries)

        // Finish the preview fixture's live streaming tail (`message:reading-helper`) before remount,
        // matching `CompanionReadingOpeningTests.exactTopOpeningArrivesWithoutANumericCorrection`, so a
        // background deferred-Markdown snapshot (#959) does not emit an unrelated post-arrival re-save.
        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 100_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))
        try await pump(window, cycles: 5)

        unmount()
        try await pump(window, cycles: 3)

        var withheldReleases: [@MainActor () -> Void] = []
        var savedCount = 0
        let oldDefer = CompanionSettledEnvironmentProbe.deferFrameSignalWake
        let oldRecord = CompanionReadingOpeningProbe.record
        defer {
            CompanionSettledEnvironmentProbe.deferFrameSignalWake = oldDefer
            CompanionReadingOpeningProbe.record = oldRecord
        }
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = { release in
            withheldReleases.append(release)
            return true
        }
        CompanionReadingOpeningProbe.record = { sample in
            if sample.target == target && sample.phase == .saved { savedCount += 1 }
        }

        bookmark.position = seed
        let startUptime = ProcessInfo.processInfo.systemUptime
        mount()
        let restored = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(2)) {
            window.layoutIfNeeded()
            guard bookmark.viewport.hasInitialized,
                  !bookmark.viewport.isRestoring,
                  bookmark.viewport.restoration?.outcome == .arrived,
                  let frame = bookmark.viewport.frames[entryID],
                  let metrics = bookmark.viewport.metrics else { return false }
            return abs((metrics.normalizedOffset - frame.lowerBound) - seed.distanceFromEntry) <= 1
        }
        let elapsedSeconds = ProcessInfo.processInfo.systemUptime - startUptime
        XCTAssertTrue(restored, "Paused remount must recover from missed frameSignal wakes via restoreReadingPosition instead of stalling until 8 s exhaustion")
        XCTAssertEqual(bookmark.viewport.restoration?.outcome, .arrived)
        XCTAssertLessThanOrEqual(bookmark.viewport.restoration?.attempts ?? 99, 2,
                                 "Recovery must converge in at most 2 restore attempts")
        XCTAssertLessThan(elapsedSeconds, 1.5,
                          "Recovery from a missed wake must complete well under 1.5 s (50 ms poll, not 8 s wait)")
        XCTAssertEqual(savedCount, 1, "Arrival must emit exactly one .saved sample")

        // Now release all withheld wakes: the claim bit must prevent any duplicate save or stray scroll.
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = nil
        let releases = withheldReleases
        withheldReleases.removeAll()
        for release in releases { release() }
        try await pump(window, cycles: 8)
        XCTAssertEqual(savedCount, 1, "Late frameSignal wake after restoreReadingPosition claimed frames must not cause a duplicate save")
    }

    /// Regression for #1316 :376 snap-back: after paused restoration arrives at `seed` (46.33), if a
    /// newer `readingScrollPosition.scrollTo(y:)` command moves to +600 pt while a deferred frame
    /// signal for the unmoved entry is still pending, `handleReadingFramesUpdated` must NOT scroll
    /// the viewport back to the old 46.33 seed offset.
    func testLateFrameSignalAfterNewerPositionCommandWithUnmovedEntryDoesNotSnapBackToOldSeed() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        var boundSink: CompanionLayoutFrameSink?
        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in boundSink = sink }
        var synchronizePosition: (@MainActor (Double) -> Void)?
        let oldPosController = CompanionReadingRestoreProbe.positionController
        let oldDefer = CompanionSettledEnvironmentProbe.deferFrameSignalWake
        CompanionReadingRestoreProbe.positionController = { incoming, move in
            if incoming == target { synchronizePosition = move }
        }
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            CompanionReadingRestoreProbe.positionController = oldPosController
            CompanionSettledEnvironmentProbe.deferFrameSignalWake = oldDefer
        }

        let (window, previous) = try makeKeyWindow()
        let container = UIViewController()
        window.rootViewController = container
        window.makeKeyAndVisible()
        var hosted: UIViewController?
        func mount() {
            let child = UIHostingController(rootView: NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active))
            container.addChild(child)
            child.view.frame = container.view.bounds
            child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.view.addSubview(child.view)
            child.didMove(toParent: container)
            hosted = child
        }
        func unmount() {
            guard let child = hosted else { return }
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
            hosted = nil
        }
        defer { unmount(); window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        mount()
        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(ready)
        let entryID = "message:reading-100"
        let firstFrame = try XCTUnwrap(bookmark.viewport.frames[entryID])
        let seed = CompanionReadingPosition(followsLatest: false, entryID: entryID,
            distanceFromEntry: 8, offset: firstFrame.lowerBound + 8, shownEntries: bookmark.position.shownEntries)

        // Finish the preview fixture's live streaming tail (`message:reading-helper`) before remount,
        // matching `CompanionReadingOpeningTests.exactTopOpeningArrivesWithoutANumericCorrection`, so a
        // background deferred-Markdown snapshot (#959) does not emit an unrelated post-arrival re-save.
        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 100_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))
        try await pump(window, cycles: 5)

        unmount()
        try await pump(window, cycles: 3)
        bookmark.position = seed
        mount()
        let arrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard bookmark.viewport.hasInitialized,
                  !bookmark.viewport.isRestoring,
                  bookmark.viewport.restoration?.outcome == .arrived,
                  synchronizePosition != nil,
                  let frame = bookmark.viewport.frames[entryID],
                  let metrics = bookmark.viewport.metrics else { return false }
            return abs((metrics.normalizedOffset - frame.lowerBound) - seed.distanceFromEntry) <= 1
        }
        XCTAssertTrue(arrived)
        let sink = try XCTUnwrap(boundSink)

        // 1. Primary path: a real tail height growth commits synchronously via `onScrollGeometryChange`.
        store.apply(.upsert(target, .message(.init(id: "reading-helper", role: .assistant,
            text: "Tail grew slightly while paused below entry-100.\n\nExtra paragraph line 1.\n\nExtra paragraph line 2.",
            isStreaming: false, subagentID: "preview-helper")), sequence: nil))
        let tailSynced = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let metrics = bookmark.viewport.metrics,
                  let frameH = bookmark.viewport.frameContentHeight else { return false }
            return abs(metrics.contentHeight - frameH) < 1
        }
        XCTAssertTrue(tailSynced)

        // 2. Fallback path: stage a held async `frameSignal` batch (row-frame update without a
        //    ScrollGeometry change, where `entryID` stays unmoved) while holding its wake.
        var pendingReleases: [@MainActor () -> Void] = []
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = { release in
            pendingReleases.append(release)
            return true
        }
        sink.updateTail(localFrames: ["message:reading-helper": 0...140])
        let tailPending = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !pendingReleases.isEmpty
        }
        XCTAssertTrue(tailPending, "Precondition: non-ScrollGeometry tail update must stage a pending fallback frame wake")

        // Issue the exact :374-:375 paired position move to +600 pt while the tail wake is still pending.
        let openedFrame = try XCTUnwrap(bookmark.viewport.frames[entryID])
        let travel = 600.0
        let targetOffset = openedFrame.lowerBound + travel
        let scroll = try XCTUnwrap(findScrollView(in: window))
        try XCTUnwrap(synchronizePosition)(targetOffset)
        scroll.setContentOffset(CGPoint(x: 0, y: targetOffset - scroll.adjustedContentInset.top), animated: false)
        let movedToTarget = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs((bookmark.viewport.metrics?.normalizedOffset ?? -1) - targetOffset) <= 1
        }
        XCTAssertTrue(movedToTarget)

        // Release the held frame wake: `handleReadingFramesUpdated` must NOT snap back to the old 46.33 seed!
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = nil
        let releases = pendingReleases
        pendingReleases.removeAll()
        for release in releases { release() }
        try await pump(window, cycles: 10)

        let finalOffset = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertEqual(finalOffset, targetOffset, accuracy: 2,
                       "Late frameSignal for an unmoved entry must not snap back to the old seed offset after a newer position command")
        XCTAssertEqual(bookmark.position.offset, targetOffset, accuracy: 2)
    }

    /// Deterministic regression for the hosted 2/3 failure on 0b5c9476e:
    /// After a position command (`synchronizePosition(targetOffset)`) advances `positionGeneration`,
    /// a FRESH current-generation frame batch whose saved entry did NOT move arrives in the SAME
    /// `onScrollGeometryChange` callback BEFORE `targetOffset` is saved. Because the saved entry
    /// did not move, `handleReadingFramesUpdated` must NOT compensate back to the old bookmark
    /// (`46.33`) and must instead keep the viewport at `targetOffset` (`~638`) and recapture it.
    func testCurrentGenerationBatchForUnmovedEntryInSameGeometryCallbackDoesNotSnapBackToOldBookmark() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        var boundSink: CompanionLayoutFrameSink?
        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in boundSink = sink }
        var synchronizePosition: (@MainActor (Double) -> Void)?
        let oldPosition = CompanionReadingRestoreProbe.positionController
        CompanionReadingRestoreProbe.positionController = { t, handler in
            if t == target { synchronizePosition = handler }
        }
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            CompanionReadingRestoreProbe.positionController = oldPosition
        }

        let (window, previous) = try makeKeyWindow()
        var host: UIHostingController<AnyView>?
        func mount() {
            let controller = UIHostingController(rootView: AnyView(
                NavigationStack {
                    CompanionConversationView(store: store, agent: agent)
                }.environment(\.scenePhase, .active)
            ))
            host = controller
            window.rootViewController = controller
            window.makeKeyAndVisible()
        }
        defer { window.isHidden = true; window.rootViewController = nil; host = nil; previous?.makeKey(); store.stop() }

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 100_500, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        mount()
        let bookmark = store.readingBookmark(for: target)
        let entryID = "message:reading-100"
        let mounted = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.frames[entryID] != nil
                && boundSink != nil
                && synchronizePosition != nil
        }
        XCTAssertTrue(mounted)
        let firstFrame = try XCTUnwrap(bookmark.viewport.frames[entryID])
        let seed = CompanionReadingPosition(followsLatest: false, entryID: entryID,
            distanceFromEntry: 8, offset: firstFrame.lowerBound + 8, shownEntries: bookmark.position.shownEntries)
        window.rootViewController = nil; host = nil
        try await pump(window, cycles: 3)
        bookmark.position = seed
        mount()

        let arrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard bookmark.viewport.hasInitialized,
                  !bookmark.viewport.isRestoring,
                  bookmark.viewport.restoration?.outcome == .arrived,
                  synchronizePosition != nil,
                  boundSink != nil,
                  let frame = bookmark.viewport.frames[entryID],
                  let metrics = bookmark.viewport.metrics else { return false }
            return abs((metrics.normalizedOffset - frame.lowerBound) - seed.distanceFromEntry) <= 1
        }
        XCTAssertTrue(arrived)

        let sink = try XCTUnwrap(boundSink)
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let openedFrame = try XCTUnwrap(bookmark.viewport.frames[entryID])
        let targetOffset = openedFrame.lowerBound + 600.0
        var straySnapBacks: [Double] = []
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        CompanionReadingRestoreProbe.deliver = { _, attempt, offset, _ in
            if attempt == 0 { straySnapBacks.append(offset) }
            return true
        }
        defer { CompanionReadingRestoreProbe.deliver = oldDeliver }

        // 1. Position command advances `positionGeneration` while `bookmark.position` still holds `seed` (~46.33).
        try XCTUnwrap(synchronizePosition)(targetOffset)
        // 2. A FRESH layout batch stamped at that CURRENT generation arrives with `entryID` UNMOVED
        //    (only the tail entry frame changed) BEFORE `onScrollGeometryChange` saves `targetOffset`.
        sink.updateTail(localFrames: ["message:reading-helper": 0...145])
        XCTAssertTrue(sink.hasPendingCommit, "Precondition: current-generation unmoved batch must be pending for the same geometry callback")
        // 3. Deliver the new scroll offset so `onScrollGeometryChange` runs `handleReadingFramesUpdated`
        //    on that current-generation batch before saving `targetOffset`.
        scroll.setContentOffset(CGPoint(x: 0, y: targetOffset - scroll.adjustedContentInset.top), animated: false)

        let movedToTarget = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs((bookmark.viewport.metrics?.normalizedOffset ?? -1) - targetOffset) <= 2
                && abs(bookmark.position.offset - targetOffset) <= 2
        }
        try await pump(window, cycles: 8)
        let finalOffset = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertTrue(movedToTarget,
                      "Current-generation batch for an unmoved entry must not snap back to old seed (target=\(targetOffset), final=\(finalOffset), bookmark=\(bookmark.position), stray=\(straySnapBacks))")
        XCTAssertTrue(straySnapBacks.isEmpty,
                      "Unmoved entry must never trigger a compensation scrollTo (got \(straySnapBacks))")
        XCTAssertEqual(finalOffset, targetOffset, accuracy: 2)
        XCTAssertEqual(bookmark.position.offset, targetOffset, accuracy: 2)
    }

    /// Verifies `CompanionLayoutFrameSink.positionGeneration` stamps every deferred frame batch so
    /// an older batch delivered after `advancePositionGeneration()` still updates `viewport.frames`
    /// and `frameContentHeight` (`claimed == true`) while reporting `isCurrentGeneration == false`,
    /// and a newer batch measured after the command reports `isCurrentGeneration == true`.
    func testLayoutFrameSinkPositionGenerationSeparatesStaleAndCurrentBatches() {
        let viewport = CompanionReadingViewport()
        let signal = CompanionLayoutFrameSignal()
        let visibility = CompanionTranscriptViewportVisibility()
        let sink = CompanionLayoutFrameSink()
        sink.shouldNotifySignal = true
        sink.bind(viewport: viewport, signal: signal, visibility: visibility)

        // Batch 1 staged at generation 0; then a scroll writer advances generation to 1 before commit.
        sink.updateTail(localFrames: ["message:old": 0...100])
        sink.updateRoot(topPadding: 24, settledOriginY: nil, tailOriginY: 0, contentHeight: 120)
        sink.advancePositionGeneration()

        let staleCommit = sink.commitPendingWithGeneration(to: viewport)
        XCTAssertTrue(staleCommit.claimed)
        XCTAssertFalse(staleCommit.isCurrentGeneration, "Batch measured before advancePositionGeneration must be marked stale")
        XCTAssertEqual(viewport.frames["message:old"], 24...124, "Stale batch must still update viewport frames for observers")
        XCTAssertEqual(viewport.frameContentHeight, 144)

        // Batch 2 measured after generation 1 is current.
        sink.updateTail(localFrames: ["message:new": 0...200])
        sink.updateRoot(topPadding: 24, settledOriginY: nil, tailOriginY: 0, contentHeight: 220)
        let currentCommit = sink.commitPendingWithGeneration(to: viewport)
        XCTAssertTrue(currentCommit.claimed)
        XCTAssertTrue(currentCommit.isCurrentGeneration, "Batch measured at current generation must be marked current")
        XCTAssertEqual(viewport.frames["message:new"], 24...224)
        XCTAssertEqual(viewport.frameContentHeight, 244)
    }

    /// Ordering matrix covering the remaining scroll-position writers:
    /// jump, Latest, native top, Show earlier, drag, and rotation/resize compensation.
    /// (Restoration and `positionController` are covered in dedicated tests above.)
    /// In every case, an old deferred frame batch measured BEFORE the writer ran is delivered AFTER
    /// the command; the newer command must win while frames/observers still update cleanly.
    func testOldDeferredFrameBatchAfterEachScrollPositionWriterLetsNewerCommandWin() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })
        let items: [CompanionTimelineItem] = (0..<200).map { index in
            .message(.init(id: "ord-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Ordering test row \(index) with steady multiline content for distinct offsets."))
        }
        store.apply(.timeline(target, items: items, sequence: 50_000, reset: true, sessionID: "writer-ordering"))

        var boundSink: CompanionLayoutFrameSink?
        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in boundSink = sink }
        var stopJump: (@MainActor (String?, Bool) -> Void)?
        var jumpLatest: (@MainActor () -> Void)?
        let oldStop = CompanionReadingRestoreProbe.stopJumpController
        let oldLatest = CompanionReadingRestoreProbe.latestController
        let oldDefer = CompanionSettledEnvironmentProbe.deferFrameSignalWake
        CompanionReadingRestoreProbe.stopJumpController = { t, handler in if t == target { stopJump = handler } }
        CompanionReadingRestoreProbe.latestController = { t, handler in if t == target { jumpLatest = handler } }
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            CompanionReadingRestoreProbe.stopJumpController = oldStop
            CompanionReadingRestoreProbe.latestController = oldLatest
            CompanionSettledEnvironmentProbe.deferFrameSignalWake = oldDefer
        }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.metrics?.isAtTrueBottom == true
                && stopJump != nil && jumpLatest != nil && boundSink != nil
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let jumpHandler = try XCTUnwrap(stopJump)
        let latestHandler = try XCTUnwrap(jumpLatest)
        let sink = try XCTUnwrap(boundSink)
        var fallbackTick = 0

        func stageOldTailBatch(_ label: String) async throws -> [@MainActor () -> Void] {
            // Drain any in-flight layout/geometry ticks first so `onScrollGeometryChange` on iOS 26.5
            // does not consume the fallback batch synchronously before the async wake task runs.
            try await pump(window, cycles: 3)
            var releases: [@MainActor () -> Void] = []
            CompanionSettledEnvironmentProbe.deferFrameSignalWake = { release in
                releases.append(release)
                return true
            }
            fallbackTick += 1
            let shouldNotifyBefore = sink.shouldNotifySignal
            let followsBefore = bookmark.position.followsLatest
            // Stage a real async fallback frame batch (without changing ScrollGeometry so
            // `onScrollGeometryChange` does not consume it before the writer runs).
            sink.updateTail(localFrames: ["message:ord-199": 0...Double(80 + fallbackTick * 10)])
            let hasPendingAfter = sink.hasPendingCommit
            let staged = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
                return !releases.isEmpty
            }
            XCTAssertTrue(staged,
                          "Precondition(\(label)): non-ScrollGeometry tail update must stage a deferred fallback frame batch (shouldNotify=\(shouldNotifyBefore), follows=\(followsBefore), hasPendingAfter=\(hasPendingAfter), hasPendingNow=\(sink.hasPendingCommit), offset=\(scroll.contentOffset.y + scroll.adjustedContentInset.top))")
            return releases
        }

        func releaseAll(_ releases: [@MainActor () -> Void]) {
            CompanionSettledEnvironmentProbe.deferFrameSignalWake = nil
            for release in releases { release() }
        }

        // Pause near mid-window via the real jump controller so SwiftUI's `scrollPosition` moves off
        // `edge: .bottom` (preventing iOS 26.5's `.bottom` anchor from snapping back during pump)
        // and `shouldNotifySignal` becomes `true`.
        jumpHandler("message:ord-100", false)
        let paused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.position.followsLatest
                && sink.shouldNotifySignal
                && (bookmark.viewport.metrics?.normalizedOffset ?? 0) > 800
        }
        XCTAssertTrue(paused)

        // 1. Jump writer: stage old batch -> jump to ord-120 -> deliver old batch -> ord-120 wins.
        let jumpReleases = try await stageOldTailBatch("jump")
        let jumpTargetID = "message:ord-120"
        let jumpTargetLower = try XCTUnwrap(bookmark.viewport.frames[jumpTargetID]?.lowerBound)
        jumpHandler(jumpTargetID, true)
        releaseAll(jumpReleases)
        let jumped = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs(Double(scroll.contentOffset.y + scroll.adjustedContentInset.top) - jumpTargetLower) <= 4
        }
        XCTAssertTrue(jumped, "Jump target must win when an older deferred frame batch delivers after jump(to:)")

        // 2. Drag writer: stage old batch -> drag to offset 2400 -> deliver old batch -> 2400 wins.
        let dragReleases = try await stageOldTailBatch("drag")
        bookmark.viewport.isInteracting = true
        scroll.setContentOffset(CGPoint(x: 0, y: 2400 - scroll.adjustedContentInset.top), animated: false)
        let dragged = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs(bookmark.position.offset - 2400) <= 4
        }
        bookmark.viewport.isInteracting = false
        XCTAssertTrue(dragged)
        releaseAll(dragReleases)
        try await pump(window, cycles: 8)
        XCTAssertEqual(Double(scroll.contentOffset.y + scroll.adjustedContentInset.top), 2400, accuracy: 4,
                       "User drag must win when an older deferred frame batch delivers after the drag")

        // 3. Native top writer: stage old batch -> status-bar tap -> deliver old batch -> top (0) wins.
        let topReleases = try await stageOldTailBatch("top")
        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false)
        scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: false)
        let atTop = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.viewport.isScrollingToTop && abs(Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)) <= 1
        }
        XCTAssertTrue(atTop)
        releaseAll(topReleases)
        try await pump(window, cycles: 8)
        XCTAssertEqual(Double(scroll.contentOffset.y + scroll.adjustedContentInset.top), 0, accuracy: 1,
                       "Native scroll-to-top must win when an older deferred frame batch delivers after arrival")

        // 4. Show earlier writer: stage old pre-prepend batch -> invoke Show earlier -> release old batch
        //    alongside new post-prepend layout -> reader's message (`ord-50`) stays in place!
        let readerID = "message:ord-50"
        let anchorBeforeEarlier = try XCTUnwrap(bookmark.viewport.frames[readerID])
        let visualBeforeEarlier = anchorBeforeEarlier.lowerBound - Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        let earlierOldReleases = try await stageOldTailBatch("earlier")
        jumpHandler(nil, false)
        releaseAll(earlierOldReleases)
        let prepended = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.frames["message:ord-0"] != nil
                && Double(scroll.contentOffset.y + scroll.adjustedContentInset.top) > 500
        }
        XCTAssertTrue(prepended, "Show earlier prepend compensation must still run when an older pre-prepend batch delivers after it")
        let anchorAfterEarlier = try XCTUnwrap(bookmark.viewport.frames[readerID])
        let offsetAfterEarlier = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertEqual(anchorAfterEarlier.lowerBound - offsetAfterEarlier, visualBeforeEarlier, accuracy: 4,
                       "Reader's message must stay in place after Show earlier despite an older batch delivering")

        // 5. Latest writer: stage old paused batch -> tap Latest -> deliver old batch -> Latest/bottom wins.
        let latestReleases = try await stageOldTailBatch("latest")
        latestHandler()
        releaseAll(latestReleases)
        let atLatest = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.position.followsLatest && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(atLatest, "Latest jump must win when an older paused frame batch delivers after it")

        // 6. Rotation / resize compensation writer: stage a paused batch, resume following, rotate
        //    portrait -> landscape while releasing the old batch -> bottom/following stays pinned.
        let originalFrame = window.frame
        let landscapeHeight = Double(min(originalFrame.width, originalFrame.height))
        window.frame = CGRect(x: 0, y: 0, width: max(originalFrame.width, originalFrame.height),
                              height: min(originalFrame.width, originalFrame.height))
        let rotatedAtBottom = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(15)) {
            window.layoutIfNeeded()
            guard let metrics = bookmark.viewport.metrics else { return false }
            return metrics.containerHeight <= landscapeHeight + 1
                && abs((bookmark.viewport.frameContentHeight ?? -1) - metrics.contentHeight) < 1
                && bookmark.position.followsLatest
                && metrics.isAtTrueBottom
        }
        let rotMetrics = bookmark.viewport.metrics
        XCTAssertTrue(rotatedAtBottom,
                      "Rotation compensation while following must keep the viewport pinned at bottom (follows=\(bookmark.position.followsLatest), offset=\(rotMetrics?.normalizedOffset ?? -1), max=\(rotMetrics?.maximumOffset ?? -1), contentH=\(rotMetrics?.contentHeight ?? -1), frameH=\(bookmark.viewport.frameContentHeight ?? -1), containerH=\(rotMetrics?.containerHeight ?? -1), atBottom=\(rotMetrics?.isAtTrueBottom ?? false))")
        try await pump(window, cycles: 8)
        let settledRotMetrics = try XCTUnwrap(bookmark.viewport.metrics)
        XCTAssertTrue(bookmark.position.followsLatest && settledRotMetrics.isAtTrueBottom,
                      "Rotation compensation while following must stay pinned at bottom after settling (follows=\(bookmark.position.followsLatest), offset=\(settledRotMetrics.normalizedOffset), max=\(settledRotMetrics.maximumOffset), contentH=\(settledRotMetrics.contentHeight), frameH=\(bookmark.viewport.frameContentHeight ?? -1))")
        window.frame = originalFrame
    }

    /// Regression for P2-A: when content ABOVE the reader grows during a drag, the reader's bookmark
    /// must match the coherent post-growth frames on drag release (whether committed synchronously in
    /// `onScrollGeometryChange` or via a stale fallback batch commit) so neither an unrelated later
    /// layout pass nor reopening the chat jumps.
    func testGrowthAboveReaderDuringDragRebasesBookmarkOnStaleBatchCommitWithoutReopenOrLayoutJump() async throws {
        let service = SettledHostMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let longSwapBlock = (0..<10).map { "Equal-height swap paragraph \($0) shifting rows above the reader without changing total height." }.joined(separator: "\n\n")
        let shortSwapText = "Drag rebase message swap row with steady single-block height."
        var items: [CompanionTimelineItem] = (0..<40).map { index in
            .message(.init(
                id: "drag-rebase-\(index)",
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: index == 38 ? longSwapBlock : (index == 2 ? shortSwapText : "Drag rebase message \(index) with steady multiline content for clear row offsets.")
            ))
        }
        service.customHistoryItems = items
        service.customHistorySessionID = "drag-rebase"
        store.apply(.timeline(target, items: items, sequence: 60_000, reset: true, sessionID: "drag-rebase"))

        var boundSink: CompanionLayoutFrameSink?
        var stopJump: (@MainActor (String?, Bool) -> Void)?
        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        let oldStop = CompanionReadingRestoreProbe.stopJumpController
        let oldDefer = CompanionSettledEnvironmentProbe.deferFrameSignalWake
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in boundSink = sink }
        CompanionReadingRestoreProbe.stopJumpController = { t, handler in if t == target { stopJump = handler } }
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            CompanionReadingRestoreProbe.stopJumpController = oldStop
            CompanionSettledEnvironmentProbe.deferFrameSignalWake = oldDefer
        }

        let (window, previous) = try makeKeyWindow()
        var host: UIHostingController<AnyView>? = UIHostingController(rootView: AnyView(
            NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active)
        ))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; host = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.metrics?.isAtTrueBottom == true
                && stopJump != nil && boundSink != nil
                && bookmark.viewport.frames["message:drag-rebase-20"] != nil
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let jumpHandler = try XCTUnwrap(stopJump)
        let sink = try XCTUnwrap(boundSink)

        // Pause cleanly via jump so `followLatest == false` and `readingScrollPosition` is not `.bottom`.
        let initialAnchorID = "message:drag-rebase-18"
        let initialAnchorLower = try XCTUnwrap(bookmark.viewport.frames[initialAnchorID]?.lowerBound)
        jumpHandler(initialAnchorID, false)
        let paused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.position.followsLatest
                && !bookmark.viewport.isRestoring
                && abs((bookmark.viewport.metrics?.normalizedOffset ?? 0) - initialAnchorLower) <= 4
                && abs((bookmark.viewport.frameContentHeight ?? -1) - (bookmark.viewport.metrics?.contentHeight ?? -2)) < 1
        }
        XCTAssertTrue(paused)
        try await pump(window, cycles: 8)
        let preGrowthContentHeight = try XCTUnwrap(bookmark.viewport.metrics?.contentHeight)
        let preGrowthEntryID = try XCTUnwrap(bookmark.position.entryID)
        let preGrowthEntryLower = try XCTUnwrap(bookmark.viewport.frames[preGrowthEntryID]?.lowerBound)

        // Part 1 (Primary path): User is dragging while a settled row ABOVE grows by >200 pt.
        bookmark.viewport.isInteracting = true
        let expandedAbove = (0..<14).map { "Expanded above paragraph \($0) adding substantial vertical height above the reader." }.joined(separator: "\n\n")
        let expandedItem: CompanionTimelineItem = .message(.init(id: "drag-rebase-1", role: .assistant, text: expandedAbove))
        items[1] = expandedItem
        service.customHistoryItems = items
        store.apply(.upsert(target, expandedItem, sequence: 60_001))

        let grewDuringDrag = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let metrics = bookmark.viewport.metrics,
                  let frameHeight = bookmark.viewport.frameContentHeight else { return false }
            return metrics.contentHeight > preGrowthContentHeight + 150 && abs(metrics.contentHeight - frameHeight) < 1
        }
        XCTAssertTrue(grewDuringDrag, "Primary consumer must commit coherent post-growth frames during the drag")

        let dragEndOffset = initialAnchorLower + 12
        scroll.setContentOffset(CGPoint(x: 0, y: dragEndOffset - scroll.adjustedContentInset.top), animated: false)
        let dragMoved = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs((bookmark.viewport.metrics?.normalizedOffset ?? 0) - dragEndOffset) <= 2
                && abs(bookmark.position.offset - dragEndOffset) <= 2
        }
        XCTAssertTrue(dragMoved)
        bookmark.viewport.isInteracting = false
        try await pump(window, cycles: 6)

        let postGrowthOldEntryFrame = try XCTUnwrap(bookmark.viewport.frames[preGrowthEntryID])
        XCTAssertGreaterThan(postGrowthOldEntryFrame.lowerBound, preGrowthEntryLower + 150,
                             "Precondition: growth above must shift \(preGrowthEntryID) down by >150 pt")
        let offsetAfterDrag = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertEqual(offsetAfterDrag, dragEndOffset, accuracy: 4,
                       "Growth during drag must not jump the viewport after drag release")
        let rebasedEntryID = try XCTUnwrap(bookmark.position.entryID)
        let rebasedDistance = bookmark.position.distanceFromEntry
        XCTAssertNotEqual(rebasedEntryID, preGrowthEntryID,
                          "Saved bookmark after drag release must reflect the entry actually at dragEndOffset, not the shifted pre-growth entry")
        let rebasedRestoredOffset = bookmark.position.restoredOffset(
            frames: bookmark.viewport.frames,
            rows: store.timelineRows(for: target)
        )
        XCTAssertEqual(rebasedRestoredOffset, dragEndOffset, accuracy: 4)

        // Part 2 (Stale async fallback branch via real equal-height settled swap — zero fake frames):
        // Swap `drag-rebase-2` (above reader: short -> 10 paragraphs) and `drag-rebase-38` (below reader:
        // 10 paragraphs -> short) so settled rows shift by >300 pt with EQUAL total contentHeight.
        // Because `contentHeight` does not change, `onScrollGeometryChange` does not fire; the frame batch
        // stays pending and queues an async fallback wake. Advancing `positionGeneration` before releasing
        // that withheld wake deterministically exercises the stale async fallback branch (`!isCurrentGeneration`)
        // in `handleReadingFramesUpdated`, which must rebase the bookmark without issuing any `scrollTo`.
        let heightBeforeSwap = try XCTUnwrap(bookmark.viewport.metrics?.contentHeight)
        let entryBeforeSwapID = try XCTUnwrap(bookmark.position.entryID)
        let entryBeforeSwapLower = try XCTUnwrap(bookmark.viewport.frames[entryBeforeSwapID]?.lowerBound)
        let fallbackDragOffset = dragEndOffset
        var fallbackReleases: [@MainActor () -> Void] = []
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = { release in
            fallbackReleases.append(release)
            return true
        }
        var fallbackScrollTargets: [Double] = []
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        CompanionReadingRestoreProbe.deliver = { _, attempt, offset, _ in
            if attempt == 0 { fallbackScrollTargets.append(offset) }
            return true
        }
        defer { CompanionReadingRestoreProbe.deliver = oldDeliver }

        items[2] = .message(.init(id: "drag-rebase-2", role: .user, text: longSwapBlock))
        items[38] = .message(.init(id: "drag-rebase-38", role: .user, text: shortSwapText))
        service.customHistoryItems = items
        store.apply(.timeline(target, items: items, sequence: 60_002, reset: false, sessionID: "drag-rebase"))
        let wakeWithheld = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !fallbackReleases.isEmpty
        }
        XCTAssertTrue(wakeWithheld, "Precondition: equal-height settled swap must withhold an async fallback wake")
        XCTAssertTrue(sink.hasPendingCommit,
                      "Precondition: equal-height swap must leave the fallback batch pending (not consumed by onScrollGeometryChange)")
        XCTAssertEqual(bookmark.viewport.metrics?.contentHeight ?? -1, heightBeforeSwap, accuracy: 1,
                       "Precondition: equal-height settled swap must keep total contentHeight unchanged")
        XCTAssertEqual(bookmark.viewport.frames[entryBeforeSwapID]?.lowerBound ?? -1, entryBeforeSwapLower, accuracy: 1,
                       "Precondition: shifted settled frames must not have committed before the withheld wake releases")

        // Advance `positionGeneration` (as drag/scroll ownership does) so the withheld fallback batch
        // commits with `!commit.isCurrentGeneration`.
        sink.advancePositionGeneration()
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = nil
        for release in fallbackReleases { release() }
        fallbackReleases.removeAll()

        let swapFramesCommitted = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let shiftedLower = bookmark.viewport.frames[entryBeforeSwapID]?.lowerBound else { return false }
            return shiftedLower > entryBeforeSwapLower + 150 && bookmark.position.entryID != entryBeforeSwapID
        }
        XCTAssertTrue(swapFramesCommitted,
                      "Stale async fallback batch must commit shifted frames and rebase bookmark.position.entryID")
        try await pump(window, cycles: 8)
        XCTAssertTrue(fallbackScrollTargets.isEmpty,
                      "Stale async fallback batch must rebase bookmark only and never call scrollTo (got \(fallbackScrollTargets))")
        XCTAssertEqual(Double(scroll.contentOffset.y + scroll.adjustedContentInset.top), fallbackDragOffset, accuracy: 4,
                       "Committing a stale async fallback swap batch must never move the scroll view")
        let fallbackRestored = bookmark.position.restoredOffset(
            frames: bookmark.viewport.frames,
            rows: store.timelineRows(for: target)
        )
        XCTAssertEqual(fallbackRestored, fallbackDragOffset, accuracy: 4,
                       "Bookmark after stale async fallback commit must be rebased to the coherent frames at fallbackDragOffset")

        // Unrelated tail layout pass below the reader must NOT jump!
        let tailUpdate: CompanionTimelineItem = .message(.init(
            id: "drag-rebase-39",
            role: .assistant,
            text: "Unrelated tail layout change below the reader.\n\nExtra line 1\n\nExtra line 2\n\nExtra line 3"
        ))
        items[39] = tailUpdate
        service.customHistoryItems = items
        store.apply(.upsert(target, tailUpdate, sequence: 60_003))
        try await pump(window, cycles: 15)
        let offsetAfterUnrelatedLayout = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertEqual(offsetAfterUnrelatedLayout, fallbackDragOffset, accuracy: 4,
                       "An unrelated layout pass after drag release must not jump the reader")

        let expectedReopenEntryID = try XCTUnwrap(bookmark.position.entryID)
        let expectedReopenDistance = bookmark.position.distanceFromEntry
        XCTAssertNotEqual(expectedReopenEntryID, preGrowthEntryID)

        // Reopening the chat must restore the rebased entry/distance, not jump to the pre-growth entry.
        window.rootViewController = nil
        host = nil
        try await Task.sleep(for: .milliseconds(50))

        let reopenedHost = UIHostingController(rootView: AnyView(
            NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active)
        ))
        host = reopenedHost
        window.rootViewController = reopenedHost
        window.makeKeyAndVisible()

        let reopened = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.restoration?.outcome == .arrived
        }
        XCTAssertTrue(reopened, "Reopened chat must arrive at the rebased bookmark")
        try await pump(window, cycles: 8)
        let reopenedScroll = try XCTUnwrap(findScrollView(in: window))
        let reopenedOffset = Double(reopenedScroll.contentOffset.y + reopenedScroll.adjustedContentInset.top)
        XCTAssertEqual(bookmark.position.entryID, expectedReopenEntryID,
                       "Reopening the chat after drag release must restore the rebased entry, not the stale pre-growth entry")
        let reopenedEntryFrame = try XCTUnwrap(bookmark.viewport.frames[expectedReopenEntryID])
        XCTAssertEqual(reopenedOffset - reopenedEntryFrame.lowerBound, expectedReopenDistance, accuracy: 6,
                       "Reopening the chat after drag release must preserve the exact reading position within the rebased entry without jumping")
    }

    /// Regression for P2-B:
    /// 1. `handleAccessibilityFocus` moving the scroll view to reveal an offscreen settled row must fence
    ///    any older held shifted batch so focus stays at the revealed row (tested downward so `scrolledUp`
    ///    is false and only `handleAccessibilityFocus`'s own reveal callback protects it).
    /// 2. Focusing an already-visible settled row must NOT advance generation, preserving layout compensation
    ///    when content above grows.
    /// 3. A general non-pan `scrolledUp` move must also fence any older held shifted batch.
    func testVoiceOverRevealAndNonPanScrollUpSurviveHeldShiftedBatchWhileVisibleRowKeepsCompensation() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let items: [CompanionTimelineItem] = (0..<45).map { index in
            .message(.init(
                id: "vo-fence-\(index)",
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: "VoiceOver fence message \(index) with steady multiline content for vertical spacing."
            ))
        }
        store.apply(.timeline(target, items: items, sequence: 61_000, reset: true, sessionID: "vo-fence"))

        var boundSink: CompanionLayoutFrameSink?
        var stopJump: (@MainActor (String?, Bool) -> Void)?
        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        let oldStop = CompanionReadingRestoreProbe.stopJumpController
        let oldDefer = CompanionSettledEnvironmentProbe.deferFrameSignalWake
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in boundSink = sink }
        CompanionReadingRestoreProbe.stopJumpController = { t, handler in if t == target { stopJump = handler } }
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            CompanionReadingRestoreProbe.stopJumpController = oldStop
            CompanionSettledEnvironmentProbe.deferFrameSignalWake = oldDefer
        }

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 430, height: 932))
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.metrics?.isAtTrueBottom == true
                && stopJump != nil && boundSink != nil
                && bookmark.viewport.frames["message:vo-fence-30"] != nil
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let settledVC = try XCTUnwrap(findSettledHostController(in: host))
        let childView = try XCTUnwrap(settledVC.hostingController?.view)
        let jumpHandler = try XCTUnwrap(stopJump)
        let sink = try XCTUnwrap(boundSink)

        // Pause cleanly near upper-middle via jump so `followLatest == false` stays paused.
        let startAnchorLower = try XCTUnwrap(bookmark.viewport.frames["message:vo-fence-5"]?.lowerBound)
        jumpHandler("message:vo-fence-5", false)
        let paused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.position.followsLatest
                && !bookmark.viewport.isRestoring
                && abs((bookmark.viewport.metrics?.normalizedOffset ?? 0) - startAnchorLower) <= 4
                && abs((bookmark.viewport.frameContentHeight ?? -1) - (bookmark.viewport.metrics?.contentHeight ?? -2)) < 1
        }
        XCTAssertTrue(paused)
        try await pump(window, cycles: 6)

        // Part 1: Stage a held shifted fallback batch (+250 pt shift on `sink`), then VoiceOver-focus
        // an OFFSCREEN settled row BELOW the viewport (downward reveal so `scrolledUp == false`).
        var heldReleases: [@MainActor () -> Void] = []
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = { release in
            heldReleases.append(release)
            return true
        }
        var shiftedLocal: [String: ClosedRange<Double>] = [:]
        for (id, range) in bookmark.viewport.frames where id != "message:vo-fence-44" {
            shiftedLocal[id] = (range.lowerBound - 24 + 250)...(range.upperBound - 24 + 250)
        }
        sink.updateSettled(localFrames: shiftedLocal)
        let held1 = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(2)) { !heldReleases.isEmpty }
        XCTAssertTrue(held1)

        // Construct an offscreen accessibility element well below the current viewport (in settled host).
        let insets = scroll.adjustedContentInset
        let visibleHeight = scroll.bounds.height - insets.top - insets.bottom
        let startOffset = Double(scroll.contentOffset.y + insets.top)
        let offscreenTargetY = min(childView.bounds.height - 80, CGFloat(startOffset) + visibleHeight + 600)
        let offscreenRectInChild = CGRect(x: 16, y: offscreenTargetY, width: 200, height: 44)
        let offscreenElement = UIAccessibilityElement(accessibilityContainer: childView)
        offscreenElement.accessibilityFrame = window.convert(childView.convert(offscreenRectInChild, to: window), to: nil)

        let didScrollForVO = settledVC.handleAccessibilityFocus(element: offscreenElement, in: scroll)
        XCTAssertTrue(didScrollForVO, "Offscreen settled row must trigger VoiceOver reveal scroll")

        // Wait for VoiceOver's animated setContentOffset (~300 ms) to reach its destination BELOW startOffset.
        let voLanded = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            let current = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
            return current > startOffset + 400
                && abs((bookmark.viewport.metrics?.normalizedOffset ?? 0) - current) <= 2
        }
        XCTAssertTrue(voLanded, "Precondition: VoiceOver reveal must move downward to the offscreen row")
        try await Task.sleep(for: .milliseconds(250))
        let offsetAtVOLand = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)

        CompanionSettledEnvironmentProbe.deferFrameSignalWake = nil
        for release in heldReleases { release() }
        heldReleases.removeAll()
        try await pump(window, cycles: 12)

        let offsetAfterVO = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertEqual(offsetAfterVO, offsetAtVOLand, accuracy: 8,
                       "Held shifted batch must not pull focus back after VoiceOver revealed an offscreen row")

        // Part 2: Focus an ALREADY-VISIBLE settled row -> must NOT advance generation, so subsequent
        // growth above still compensates and keeps the visible anchor row in place.
        let visibleMidY = scroll.contentOffset.y + scroll.adjustedContentInset.top + visibleHeight * 0.5
        let visibleRectInScroll = CGRect(x: 20, y: visibleMidY - 22, width: 200, height: 44)
        let visibleElement = UIAccessibilityElement(accessibilityContainer: childView)
        visibleElement.accessibilityFrame = window.convert(scroll.convert(visibleRectInScroll, to: window), to: nil)
        let didScrollVisible = settledVC.handleAccessibilityFocus(element: visibleElement, in: scroll)
        XCTAssertFalse(didScrollVisible, "Already-visible settled row must not trigger a scroll")
        try await pump(window, cycles: 4)

        // First trigger a real layout to sync genuine settled frames, then measure anchor compensation.
        let grow1 = (0..<12).map { "VoiceOver growth part 2 paragraph \($0) above visible anchor." }.joined(separator: "\n\n")
        store.apply(.upsert(target, .message(.init(id: "vo-fence-0", role: .user, text: grow1)), sequence: 61_001))
        try await pump(window, cycles: 10)
        let anchorID = try XCTUnwrap(bookmark.position.entryID)
        let anchorBefore = try XCTUnwrap(bookmark.viewport.frames[anchorID])
        let offsetBeforeGrowth2 = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        let visualBeforeGrowth2 = anchorBefore.lowerBound - offsetBeforeGrowth2

        let grow2 = grow1 + "\n\n" + (0..<12).map { "VoiceOver growth part 2b paragraph \($0) above visible anchor." }.joined(separator: "\n\n")
        store.apply(.upsert(target, .message(.init(id: "vo-fence-0", role: .user, text: grow2)), sequence: 61_002))
        let compensated = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let after = bookmark.viewport.frames[anchorID] else { return false }
            let offsetNow = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
            return after.lowerBound > anchorBefore.lowerBound + 150
                && abs((after.lowerBound - offsetNow) - visualBeforeGrowth2) <= 4
        }
        XCTAssertTrue(compensated,
                      "Focusing an already-visible settled row must keep layout compensation intact when content above grows")

        // Part 3: General non-pan `scrolledUp` (not dragging, not VoiceOver controller) with a held shifted batch.
        let fence0Upper = try XCTUnwrap(bookmark.viewport.frames["message:vo-fence-0"]?.upperBound)
        let nonPanStart = min(bookmark.viewport.metrics?.maximumOffset ?? 2200, fence0Upper + 900)
        let nonPanTarget = fence0Upper + 350
        scroll.setContentOffset(CGPoint(x: 0, y: nonPanStart - scroll.adjustedContentInset.top), animated: false)
        let atPart3Start = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs((bookmark.viewport.metrics?.normalizedOffset ?? 0) - nonPanStart) <= 4
        }
        XCTAssertTrue(atPart3Start)
        try await pump(window, cycles: 4)

        CompanionSettledEnvironmentProbe.deferFrameSignalWake = { release in
            heldReleases.append(release)
            return true
        }
        var shiftedLocal3: [String: ClosedRange<Double>] = [:]
        for (id, range) in bookmark.viewport.frames where id != "message:vo-fence-44" {
            shiftedLocal3[id] = (range.lowerBound - 24 + 250)...(range.upperBound - 24 + 250)
        }
        sink.updateSettled(localFrames: shiftedLocal3)
        let held3 = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(2)) { !heldReleases.isEmpty }
        XCTAssertTrue(held3)

        // Move upward without `isInteracting` (non-pan upward scroll).
        scroll.setContentOffset(CGPoint(x: 0, y: nonPanTarget - scroll.adjustedContentInset.top), animated: false)
        let observedNonPanUp = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs((bookmark.viewport.metrics?.normalizedOffset ?? 0) - nonPanTarget) <= 2
        }
        XCTAssertTrue(observedNonPanUp)

        CompanionSettledEnvironmentProbe.deferFrameSignalWake = nil
        for release in heldReleases { release() }
        heldReleases.removeAll()
        try await pump(window, cycles: 10)

        let offsetAfterNonPan = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertEqual(offsetAfterNonPan, nonPanTarget, accuracy: 4,
                       "Non-pan upward scroll must fence an older held shifted batch and stay at the new offset")
        let nonPanRestored = bookmark.position.restoredOffset(
            frames: bookmark.viewport.frames,
            rows: store.timelineRows(for: target)
        )
        XCTAssertEqual(nonPanRestored, nonPanTarget, accuracy: 4,
                       "After non-pan upward scroll + stale batch commit, bookmark must be rebased to the coherent frames")
    }

    /// Regression for go-rev-1214 P3 (`scheduleOuterResize` off-window) and P2 (`.tracking` touch without
    /// movement): an off-window child height resize must NOT clear `needsChildLayoutSync`, so attaching to
    /// a window with identical bounds still runs child layout sync.
    func testOffWindowOuterResizeKeepsAttachChildLayoutSync() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)

        let items: [CompanionTimelineItem] = (0..<12).map { index in
            .message(.init(id: "offwin-resize-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Off-window resize message \(index)."))
        }
        store.apply(.timeline(target, items: items, sequence: 62_000, reset: true, sessionID: "offwin-resize"))

        let cache = CompanionTranscriptSectionCache(collectsScopeMetadata: true)
        let rows = store.timelineRows(for: target)
        let entries = CompanionTimelineEntry.entries(for: rows)
        let revision = cache.update(
            entries: entries,
            removesLeadingTopPadding: true,
            hintRowID: nil,
            queuePositions: [:],
            target: target,
            entryCapabilities: [],
            entryState: .init(
                canRetry: false,
                canRemoveQueued: false,
                canRespond: false,
                persistentApprovals: false,
                hostName: nil,
                richContentAvailable: false,
                richContentUnavailableMessage: "",
                recoveryIsVisible: false
            )
        )
        let viewport = CompanionReadingViewport()
        let signal = CompanionLayoutFrameSignal()
        let visibility = CompanionTranscriptViewportVisibility()
        let sink = CompanionLayoutFrameSink()
        sink.shouldNotifySignal = false
        sink.bind(viewport: viewport, signal: signal, visibility: visibility)
        let invalidator = CompanionSettledLayoutInvalidator()
        let snapshot = CompanionSettledEnvironmentSnapshot(
            colorScheme: .light,
            dynamicTypeSize: .large,
            reduceMotion: false,
            legibilityWeight: nil,
            layoutDirection: .leftToRight,
            scenePhase: .active,
            palette: CompanionPalette(theme: .clubhouse, dark: false),
            contentPresenter: nil,
            fullEventPresenter: nil,
            markdownBlockPresenter: nil,
            senderResolver: CompanionSenderResolver(agents: []),
            performanceCounterID: nil,
            openURLRelayID: nil,
            standaloneOpenURLToken: 0
        )
        let refs = CompanionSettledEnvironmentRefs(
            performanceCounter: nil,
            openURLRelay: nil,
            fallbackOpenURL: nil,
            invalidator: invalidator,
            viewportVisibility: visibility
        )
        let vc = CompanionSettledHostViewController(
            revision: revision,
            cache: cache,
            store: store,
            expansion: store.transcriptExpansion(for: target),
            frameSink: sink,
            environment: snapshot,
            refs: refs
        )
        defer { vc.teardown(); store.stop() }

        // Lay out off-window, then trigger `noteChildLayoutHeightChanged` -> `scheduleOuterResize()`
        // while STILL off-window (`view.window == nil`). `needsChildLayoutSync` must stay true!
        let measuredSize = vc.measureSize(forWidth: 393)
        vc.view.frame = CGRect(origin: .zero, size: measuredSize)
        vc.view.layoutIfNeeded()
        vc.noteChildLayoutHeightChanged(measuredSize.height + 20)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(vc.windowChildLayoutSyncCount, 0,
                       "Off-window scheduleOuterResize must not claim on-window child layout sync")

        // Attach to window with unchanged bounds: the on-window layout sync must still run!
        let (window, previous) = try makeKeyWindow(size: CGSize(width: 393, height: max(852, measuredSize.height + 40)))
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        let container = UIViewController()
        window.rootViewController = container
        window.makeKeyAndVisible()

        container.addChild(vc)
        vc.view.frame = CGRect(origin: .zero, size: CGSize(width: 393, height: measuredSize.height + 20))
        container.view.addSubview(vc.view)
        vc.didMove(toParent: container)
        container.view.layoutIfNeeded()
        try await pump(window, cycles: 5)

        XCTAssertGreaterThanOrEqual(vc.windowChildLayoutSyncCount, 1,
                                    "Attaching to window after an off-window outer resize must still run child layout sync")
    }

    /// Regression for go-rev-1214 P2 (`.tracking` finger-down without movement) and P3 (`.idle` settling):
    /// neither `.tracking` nor `.idle` may advance `frameSink.positionGeneration`, so Show earlier or a
    /// growing preview keeps its layout compensation when a finger lands without moving or while settling;
    /// actual movement (`.interacting`, `.decelerating`) MUST advance `positionGeneration`.
    func testTrackingAndIdlePhasesDoNotAdvancePositionGeneration() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let items: [CompanionTimelineItem] = (0..<35).map { index in
            .message(.init(id: "phase-gen-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Phase generation row \(index) with steady height."))
        }
        store.apply(.timeline(target, items: items, sequence: 63_000, reset: true, sessionID: "phase-gen"))
        let bookmark = store.readingBookmark(for: target)
        bookmark.position = CompanionReadingPosition(followsLatest: false, entryID: "message:phase-gen-12", distanceFromEntry: 12, offset: 800, shownEntries: 150)
        bookmark.hasMounted = true

        var boundSink: CompanionLayoutFrameSink?
        var observedTrackingDelta: UInt64?
        var observedIdleDelta: UInt64?
        var observedInteractingDelta: UInt64?
        var observedDeceleratingDelta: UInt64?
        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in boundSink = sink }
        CompanionReadingRestoreProbe.deliver = { _, attempt, _, sendPhase in
            guard attempt >= 1, observedTrackingDelta == nil, let sink = boundSink else { return true }
            let gen0 = sink.positionGeneration
            sendPhase(.tracking)
            let genAfterTracking = sink.positionGeneration
            observedTrackingDelta = genAfterTracking &- gen0

            sendPhase(.idle)
            let genAfterIdle = sink.positionGeneration
            observedIdleDelta = genAfterIdle &- genAfterTracking

            sendPhase(.interacting)
            let genAfterInteracting = sink.positionGeneration
            observedInteractingDelta = genAfterInteracting &- genAfterIdle

            sendPhase(.decelerating)
            let genAfterDecelerating = sink.positionGeneration
            observedDeceleratingDelta = genAfterDecelerating &- genAfterInteracting

            sendPhase(.idle)
            return false
        }
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            CompanionReadingRestoreProbe.deliver = oldDeliver
        }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let tested = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return observedDeceleratingDelta != nil
        }
        XCTAssertTrue(tested, "Precondition: restore deliver probe must run to exercise scroll phases")
        XCTAssertEqual(observedTrackingDelta, 0,
                       "Finger-down `.tracking` without movement must NOT advance positionGeneration")
        XCTAssertEqual(observedIdleDelta, 0,
                       "Settling `.idle` must NOT advance positionGeneration so growth above keeps view in place")
        XCTAssertGreaterThanOrEqual(observedInteractingDelta ?? 0, 1,
                                    "Actual drag `.interacting` must advance positionGeneration")
        XCTAssertGreaterThanOrEqual(observedDeceleratingDelta ?? 0, 1,
                                    "Actual momentum `.decelerating` must advance positionGeneration")
    }

    /// Regression for go-lag-log P2 / go-rev-1214 P3:
    /// While paused and chunks stream on every frame (~16 ms), VoiceOver focusing an offscreen settled
    /// row BELOW (and then ABOVE) must reveal the row and keep it visible with matching bookmark —
    /// an animated `setContentOffset` lets an intermediate animation sample overwrite the bookmark and
    /// causes a concurrent streaming chunk's current-generation `handleReadingFramesUpdated` to pull
    /// the scroll view back away from the focused row.
    func testVoiceOverOffscreenRevealBelowAndAboveStayVisibleWhileStreamingEveryFrame() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        var items: [CompanionTimelineItem] = (0..<44).map { index in
            .message(.init(
                id: "vo-stream-\(index)",
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: "VoiceOver streaming reveal row \(index) with enough multiline copy to space rows clearly."
            ))
        }
        items.append(.message(.init(
            id: "vo-stream-live",
            role: .user,
            text: "Streaming tail start."
        )))
        store.apply(.timeline(target, items: items, sequence: 64_000, reset: true, sessionID: "vo-stream"))

        var stopJump: (@MainActor (String?, Bool) -> Void)?
        let oldStop = CompanionReadingRestoreProbe.stopJumpController
        CompanionReadingRestoreProbe.stopJumpController = { t, handler in if t == target { stopJump = handler } }
        defer { CompanionReadingRestoreProbe.stopJumpController = oldStop }

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 430, height: 932))
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.metrics?.isAtTrueBottom == true
                && stopJump != nil
                && bookmark.viewport.frames["message:vo-stream-35"] != nil
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let settledVC = try XCTUnwrap(findSettledHostController(in: host))
        let childView = try XCTUnwrap(settledVC.hostingController?.view)
        let jumpHandler = try XCTUnwrap(stopJump)

        // Pause near the top (`vo-stream-3`) so rows 28..38 are well BELOW the viewport.
        let topAnchorLower = try XCTUnwrap(bookmark.viewport.frames["message:vo-stream-3"]?.lowerBound)
        jumpHandler("message:vo-stream-3", false)
        let pausedTop = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.position.followsLatest
                && !bookmark.viewport.isRestoring
                && abs((bookmark.viewport.metrics?.normalizedOffset ?? 0) - topAnchorLower) <= 4
        }
        XCTAssertTrue(pausedTop)
        try await pump(window, cycles: 6)

        var seq = 64_010
        var strayFrameScrollTargets: [Double] = []
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        CompanionReadingRestoreProbe.deliver = { _, attempt, offset, _ in
            if attempt == 0 { strayFrameScrollTargets.append(offset) }
            return true
        }
        defer { CompanionReadingRestoreProbe.deliver = oldDeliver }

        @MainActor final class DisplayLinkStreamer: NSObject {
            var remaining: Int
            let onTick: @MainActor () -> Void
            var link: CADisplayLink?
            var continuation: CheckedContinuation<Void, Never>?
            init(frames: Int, onTick: @escaping @MainActor () -> Void) {
                self.remaining = frames
                self.onTick = onTick
            }
            @objc func step(_ sender: CADisplayLink) {
                guard remaining > 0 else {
                    finish()
                    return
                }
                remaining -= 1
                onTick()
                if remaining == 0 {
                    finish()
                }
            }
            func runToCompletion() async {
                guard remaining > 0 else { return }
                await withCheckedContinuation { continuation in
                    self.continuation = continuation
                    let dl = CADisplayLink(target: self, selector: #selector(step(_:)))
                    dl.add(to: .main, forMode: .common)
                    self.link = dl
                }
            }
            func finish() {
                link?.invalidate()
                link = nil
                let cont = continuation
                continuation = nil
                cont?.resume()
            }
        }

        var tailText = "Streaming tail start."
        func streamOnDisplayLink(frames: Int, afterFrames triggerAfter: Int, action: @escaping @MainActor () -> Void) async {
            tailText = "Streaming tail start."
            var ticked = 0
            let streamer = DisplayLinkStreamer(frames: frames) {
                ticked += 1
                if ticked == triggerAfter {
                    action()
                }
                seq += 1
                tailText += "\n\nStreamed chunk \(seq) adding lines on every display frame."
                store.apply(.upsert(target, .message(.init(
                    id: "vo-stream-live",
                    role: .user,
                    text: tailText
                )), sequence: seq))
            }
            defer { streamer.finish() }
            await streamer.runToCompletion()
            XCTAssertEqual(ticked, frames, "Streamer must deliver every requested display frame")
        }

        // Part 1: VoiceOver focuses an offscreen settled row BELOW the viewport while chunks are
        // actively streaming on every display frame.
        let belowID = "message:vo-stream-30"
        let belowFrame = try XCTUnwrap(bookmark.viewport.frames[belowID])
        let belowLocalRect = CGRect(x: 16, y: belowFrame.lowerBound - 24, width: 220, height: max(30, belowFrame.upperBound - belowFrame.lowerBound))
        let belowElement = UIAccessibilityElement(accessibilityContainer: childView)
        belowElement.accessibilityFrame = window.convert(childView.convert(belowLocalRect, to: window), to: nil)

        strayFrameScrollTargets.removeAll()
        var scrolledBelow = false
        await streamOnDisplayLink(frames: 24, afterFrames: 3) {
            scrolledBelow = settledVC.handleAccessibilityFocus(element: belowElement, in: scroll)
        }
        XCTAssertTrue(scrolledBelow, "Offscreen row below viewport must trigger VoiceOver reveal")
        try await pump(window, cycles: 6)

        let insetsAfterBelow = scroll.adjustedContentInset
        let visibleTopBelow = Double(scroll.contentOffset.y + insetsAfterBelow.top)
        let visibleBottomBelow = visibleTopBelow + Double(scroll.bounds.height - insetsAfterBelow.top - insetsAfterBelow.bottom)
        let belowFrameAfter = try XCTUnwrap(bookmark.viewport.frames[belowID])
        XCTAssertTrue(strayFrameScrollTargets.isEmpty,
                      "Unanimated VoiceOver reveal during streaming must not trigger stray handleReadingFramesUpdated scrollTo (got \(strayFrameScrollTargets))")
        XCTAssertLessThanOrEqual(visibleTopBelow, belowFrameAfter.lowerBound + 2,
                                 "Offscreen row BELOW must become and remain visible while streaming every frame (visibleTop=\(visibleTopBelow), row=\(belowFrameAfter), stray=\(strayFrameScrollTargets))")
        XCTAssertGreaterThanOrEqual(visibleBottomBelow, belowFrameAfter.upperBound - 2,
                                    "Offscreen row BELOW must not be pulled away below viewport while streaming every frame (visibleBottom=\(visibleBottomBelow), row=\(belowFrameAfter), stray=\(strayFrameScrollTargets))")
        XCTAssertEqual(bookmark.position.offset, visibleTopBelow, accuracy: 4,
                       "Bookmark offset must match the revealed viewport after downward VoiceOver reveal during streaming")
        let restoredBelow = bookmark.position.restoredOffset(frames: bookmark.viewport.frames, rows: store.timelineRows(for: target))
        XCTAssertEqual(restoredBelow, visibleTopBelow, accuracy: 4,
                       "Bookmark entry/distance must match the revealed viewport after downward VoiceOver reveal during streaming")

        // Part 2: VoiceOver focuses an offscreen settled row ABOVE the viewport while chunks stream on every frame.
        let aboveID = "message:vo-stream-2"
        let aboveFrame = try XCTUnwrap(bookmark.viewport.frames[aboveID])
        let aboveLocalRect = CGRect(x: 16, y: aboveFrame.lowerBound - 24, width: 220, height: max(30, aboveFrame.upperBound - aboveFrame.lowerBound))
        let aboveElement = UIAccessibilityElement(accessibilityContainer: childView)
        aboveElement.accessibilityFrame = window.convert(childView.convert(aboveLocalRect, to: window), to: nil)

        strayFrameScrollTargets.removeAll()
        var scrolledAbove = false
        await streamOnDisplayLink(frames: 24, afterFrames: 3) {
            scrolledAbove = settledVC.handleAccessibilityFocus(element: aboveElement, in: scroll)
        }
        XCTAssertTrue(scrolledAbove, "Offscreen row above viewport must trigger VoiceOver reveal")
        try await pump(window, cycles: 6)

        let insetsAfterAbove = scroll.adjustedContentInset
        let visibleTopAbove = Double(scroll.contentOffset.y + insetsAfterAbove.top)
        let visibleBottomAbove = visibleTopAbove + Double(scroll.bounds.height - insetsAfterAbove.top - insetsAfterAbove.bottom)
        let aboveFrameAfter = try XCTUnwrap(bookmark.viewport.frames[aboveID])
        XCTAssertTrue(strayFrameScrollTargets.isEmpty,
                      "Unanimated VoiceOver reveal above during streaming must not trigger stray handleReadingFramesUpdated scrollTo (got \(strayFrameScrollTargets))")
        XCTAssertLessThanOrEqual(visibleTopAbove, aboveFrameAfter.lowerBound + 2,
                                 "Offscreen row ABOVE must become and remain visible while streaming every frame (visibleTop=\(visibleTopAbove), row=\(aboveFrameAfter), stray=\(strayFrameScrollTargets))")
        XCTAssertGreaterThanOrEqual(visibleBottomAbove, aboveFrameAfter.upperBound - 2,
                                    "Offscreen row ABOVE must remain inside viewport while streaming every frame (visibleBottom=\(visibleBottomAbove), row=\(aboveFrameAfter), stray=\(strayFrameScrollTargets))")
        XCTAssertEqual(bookmark.position.offset, visibleTopAbove, accuracy: 4,
                       "Bookmark offset must match the revealed viewport after upward VoiceOver reveal during streaming")
        let restoredAbove = bookmark.position.restoredOffset(frames: bookmark.viewport.frames, rows: store.timelineRows(for: target))
        XCTAssertEqual(restoredAbove, visibleTopAbove, accuracy: 4,
                       "Bookmark entry/distance must match the revealed viewport after upward VoiceOver reveal during streaming")
    }

    /// Regression for go-lag-log P2:
    /// Straight from a freshly mounted, following chat at the latest message (with NO preparatory jump,
    /// so `readingScrollPosition` starts at `.bottom`), VoiceOver focusing an offscreen settled row ABOVE
    /// while chunks stream on every display frame must pair SwiftUI's bound `readingScrollPosition` with
    /// the reveal destination so iOS 26.5 does not snap the viewport back to the bottom on the next layout.
    func testVoiceOverRevealStraightFromFollowingMountDoesNotSnapBackToBottomWhileStreamingEveryFrame() async throws {
        let service = SettledHostMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        var items: [CompanionTimelineItem] = (0..<36).map { index in
            .message(.init(
                id: "vo-fresh-\(index)",
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: "Fresh follow VoiceOver message \(index) with enough multiline text to exceed multiple screen heights.\nSecond steady line for row \(index)."
            ))
        }
        items.append(.message(.init(id: "vo-fresh-live", role: .user, text: "Fresh streaming tail start.")))
        service.customHistoryItems = items
        service.customHistorySessionID = "vo-fresh-stream"
        store.apply(.timeline(target, items: items, sequence: 65_000, reset: true, sessionID: "vo-fresh-stream"))

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        func findSettledVC(_ vc: UIViewController?) -> CompanionSettledHostViewController? {
            guard let vc else { return nil }
            if let settled = vc as? CompanionSettledHostViewController { return settled }
            return vc.children.lazy.compactMap(findSettledVC).first
        }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.position.followsLatest
                && bookmark.viewport.metrics?.isAtTrueBottom == true
                && findSettledVC(host)?.hostingController != nil
                && bookmark.viewport.frames["message:vo-fresh-8"] != nil
        }
        XCTAssertTrue(ready, "Freshly mounted chat must start following at the true bottom with NO preparatory jump")
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let settledVC = try XCTUnwrap(findSettledVC(host))
        let childView = try XCTUnwrap(settledVC.hostingController?.view)

        let aboveID = "message:vo-fresh-8"
        let aboveFrame = try XCTUnwrap(bookmark.viewport.frames[aboveID])
        let aboveLocalRect = CGRect(x: 16, y: aboveFrame.lowerBound - 24, width: 220,
                                    height: max(30, aboveFrame.upperBound - aboveFrame.lowerBound))
        func makeAboveElement() -> UIAccessibilityElement {
            // Compute screen-space `accessibilityFrame` live at the moment VoiceOver focuses the row,
            // matching UIKit's dynamic `accessibilityFrame` as the scroll view moves during streaming.
            let el = UIAccessibilityElement(accessibilityContainer: childView)
            el.accessibilityFrame = window.convert(childView.convert(aboveLocalRect, to: window), to: nil)
            return el
        }

        var strayFrameScrollTargets: [Double] = []
        var openingSamples: [CompanionReadingOpeningProbe.Sample] = []
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        let oldOpening = CompanionReadingOpeningProbe.record
        CompanionReadingRestoreProbe.deliver = { _, attempt, offset, _ in
            if attempt == 0 { strayFrameScrollTargets.append(offset) }
            return true
        }
        CompanionReadingOpeningProbe.record = { sample in
            if sample.target == target { openingSamples.append(sample) }
        }
        defer {
            CompanionReadingRestoreProbe.deliver = oldDeliver
            CompanionReadingOpeningProbe.record = oldOpening
        }

        @MainActor final class FreshDisplayLinkStreamer: NSObject {
            var remaining: Int
            let onTick: @MainActor () -> Void
            var link: CADisplayLink?
            var continuation: CheckedContinuation<Void, Never>?
            init(frames: Int, onTick: @escaping @MainActor () -> Void) {
                self.remaining = frames
                self.onTick = onTick
            }
            @objc func step(_ sender: CADisplayLink) {
                guard remaining > 0 else {
                    finish()
                    return
                }
                remaining -= 1
                onTick()
                if remaining == 0 {
                    finish()
                }
            }
            func runToCompletion() async {
                guard remaining > 0 else { return }
                await withCheckedContinuation { continuation in
                    self.continuation = continuation
                    let dl = CADisplayLink(target: self, selector: #selector(step(_:)))
                    dl.add(to: .main, forMode: .common)
                    self.link = dl
                }
            }
            func finish() {
                link?.invalidate()
                link = nil
                let cont = continuation
                continuation = nil
                cont?.resume()
            }
        }

        var seq = 65_010
        var tailText = "Fresh streaming tail start."
        var ticked = 0
        var didReveal = false
        let streamer = FreshDisplayLinkStreamer(frames: 24) {
            ticked += 1
            if ticked == 1 {
                openingSamples.removeAll()
                didReveal = settledVC.handleAccessibilityFocus(element: makeAboveElement(), in: scroll)
            }
            seq += 1
            tailText += "\n\nFresh streamed chunk \(seq) growing the tail on every frame."
            store.apply(.upsert(target, .message(.init(id: "vo-fresh-live", role: .user, text: tailText)), sequence: seq))
        }
        defer { streamer.finish() }
        await streamer.runToCompletion()
        XCTAssertEqual(ticked, 24, "Streamer must deliver every requested display frame")
        XCTAssertTrue(didReveal, "Offscreen row above must trigger VoiceOver reveal from a freshly mounted following chat")
        try await pump(window, cycles: 8)

        let insets = scroll.adjustedContentInset
        let visibleTop = Double(scroll.contentOffset.y + insets.top)
        let visibleBottom = visibleTop + Double(scroll.bounds.height - insets.top - insets.bottom)
        let aboveFrameAfter = try XCTUnwrap(bookmark.viewport.frames[aboveID])
        let latestOpeningSample = try XCTUnwrap(openingSamples.last, "Reveal must emit reading opening samples")
        XCTAssertFalse(latestOpeningSample.requestedBottom,
                       "VoiceOver reveal from a freshly mounted following chat must detach SwiftUI's bound readingScrollPosition from .bottom")
        XCTAssertNotNil(latestOpeningSample.pointY,
                        "VoiceOver reveal must pair SwiftUI's bound readingScrollPosition with scrollTo(y:)")
        XCTAssertFalse(bookmark.position.followsLatest,
                       "VoiceOver reveal from a following chat must pause following and stay paused")
        XCTAssertTrue(strayFrameScrollTargets.isEmpty,
                      "VoiceOver reveal from a following chat must not trigger stray handleReadingFramesUpdated scrollTo (got \(strayFrameScrollTargets))")
        XCTAssertLessThanOrEqual(visibleTop, aboveFrameAfter.lowerBound + 2,
                                 "Revealed row ABOVE must stay visible and NOT snap back to bottom on iOS 26.5 (visibleTop=\(visibleTop), row=\(aboveFrameAfter))")
        XCTAssertGreaterThanOrEqual(visibleBottom, aboveFrameAfter.upperBound - 2,
                                    "Revealed row ABOVE must remain inside the viewport while streaming every frame (visibleBottom=\(visibleBottom), row=\(aboveFrameAfter))")
        XCTAssertEqual(bookmark.position.offset, visibleTop, accuracy: 4,
                       "Bookmark offset must match the revealed viewport after reveal from following mount")
        let restored = bookmark.position.restoredOffset(frames: bookmark.viewport.frames, rows: store.timelineRows(for: target))
        XCTAssertEqual(restored, visibleTop, accuracy: 4,
                       "Bookmark entry/distance must match the revealed viewport after reveal from following mount")
    }

    /// Regression for go-rev-1214 P3:
    /// A settled row taller than the visible viewport must align its TOP when VoiceOver focuses it
    /// (whether approached from above or below), and focusing it again while already top-aligned
    /// must not scroll away to its bottom.
    func testVoiceOverRevealTallRowAlignsTopAndRefocusWhileTopAlignedDoesNotMove() async throws {
        let service = SettledHostMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        var items: [CompanionTimelineItem] = (0..<12).map { index in
            .message(.init(id: "vo-tall-top-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Preceding message \(index) with steady height above the tall settled row.\nLine 2 for row \(index)."))
        }
        let tallParagraphs = (0..<24).map { "Tall settled row paragraph \($0) designed to exceed a single phone viewport height cleanly." }.joined(separator: "\n\n")
        items.append(.message(.init(id: "vo-tall-row", role: .user, text: tallParagraphs)))
        for index in 0..<12 {
            items.append(.message(.init(id: "vo-tall-bot-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                                        text: "Following message \(index) with steady height below the tall settled row.\nLine 2 for row \(index).")))
        }
        service.customHistoryItems = items
        service.customHistorySessionID = "vo-tall"
        store.apply(.timeline(target, items: items, sequence: 66_000, reset: true, sessionID: "vo-tall"))

        var stopJump: (@MainActor (String?, Bool) -> Void)?
        let oldStop = CompanionReadingRestoreProbe.stopJumpController
        CompanionReadingRestoreProbe.stopJumpController = { t, handler in if t == target { stopJump = handler } }
        defer { CompanionReadingRestoreProbe.stopJumpController = oldStop }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        func findSettledVC(_ vc: UIViewController?) -> CompanionSettledHostViewController? {
            guard let vc else { return nil }
            if let settled = vc as? CompanionSettledHostViewController { return settled }
            return vc.children.lazy.compactMap(findSettledVC).first
        }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && stopJump != nil
                && findSettledVC(host)?.hostingController != nil
                && bookmark.viewport.frames["message:vo-tall-row"] != nil
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let settledVC = try XCTUnwrap(findSettledVC(host))
        let childView = try XCTUnwrap(settledVC.hostingController?.view)
        let jumpHandler = try XCTUnwrap(stopJump)

        let tallID = "message:vo-tall-row"
        let tallFrame = try XCTUnwrap(bookmark.viewport.frames[tallID])
        let insets = scroll.adjustedContentInset
        let visibleHeight = Double(scroll.bounds.height - insets.top - insets.bottom)
        let tallHeight = tallFrame.upperBound - tallFrame.lowerBound
        XCTAssertGreaterThan(tallHeight, visibleHeight + 100,
                             "Precondition: tall settled row must be taller than the unobscured visible viewport")

        func makeTallElement() -> UIAccessibilityElement {
            let localRect = CGRect(x: 16, y: tallFrame.lowerBound - 24, width: 220, height: tallHeight)
            let el = UIAccessibilityElement(accessibilityContainer: childView)
            el.accessibilityFrame = window.convert(childView.convert(localRect, to: window), to: nil)
            return el
        }

        // 1. Start ABOVE the tall row (at message 0), then focus the tall row: must align its TOP, not its bottom.
        jumpHandler("message:vo-tall-top-0", false)
        let atTop = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.position.followsLatest && (bookmark.viewport.metrics?.normalizedOffset ?? 9999) < 80
        }
        XCTAssertTrue(atTop)
        try await pump(window, cycles: 4)

        let didScrollFromAbove = settledVC.handleAccessibilityFocus(element: makeTallElement(), in: scroll)
        XCTAssertTrue(didScrollFromAbove, "Focusing a tall row below the viewport must scroll to reveal it")
        try await pump(window, cycles: 4)
        let visibleTopAfterAbove = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertEqual(visibleTopAfterAbove, tallFrame.lowerBound, accuracy: 2,
                       "A row taller than the visible viewport must align its TOP when revealed from above (got \(visibleTopAfterAbove), expected \(tallFrame.lowerBound))")

        // 2. Focus the SAME tall row again while already top-aligned: must NOT move (especially not to its bottom).
        let offsetBeforeRefocus = scroll.contentOffset.y
        let didScrollOnRefocus = settledVC.handleAccessibilityFocus(element: makeTallElement(), in: scroll)
        XCTAssertFalse(didScrollOnRefocus, "Re-focusing an already top-aligned tall row must not scroll it")
        try await pump(window, cycles: 4)
        XCTAssertEqual(scroll.contentOffset.y, offsetBeforeRefocus, accuracy: 0.5,
                       "Re-focusing an already top-aligned tall row must keep its exact scroll offset")

        // 3. Scroll BELOW the tall row, then focus it again: must align its TOP.
        jumpHandler("message:vo-tall-bot-8", false)
        let belowTall = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return (bookmark.viewport.metrics?.normalizedOffset ?? 0) > tallFrame.upperBound - 100
        }
        XCTAssertTrue(belowTall)
        try await pump(window, cycles: 4)

        let didScrollFromBelow = settledVC.handleAccessibilityFocus(element: makeTallElement(), in: scroll)
        XCTAssertTrue(didScrollFromBelow, "Focusing a tall row from below must scroll up to reveal its top")
        try await pump(window, cycles: 4)
        let visibleTopAfterBelow = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertEqual(visibleTopAfterBelow, tallFrame.lowerBound, accuracy: 2,
                       "A row taller than the visible viewport must align its TOP when revealed from below")
    }

    /// Regression for go-rev-1214 (PR comment 7780587306):
    /// In a freshly opened, following chat with no prior scrolling:
    /// 1. Focusing an ALREADY-VISIBLE settled row straight from mount while streaming every frame must
    ///    keep the offset in place (never jump to top/0) and capture a bookmark matching what is on screen.
    /// 2. With a pending height change ABOVE that row, focusing the already-visible row must still allow
    ///    layout compensation to keep the focused row visually steady on screen.
    /// 3. Focusing an already-visible settled row during the initial `Task.yield()` inside `.task` (before
    ///    `hasInitializedMount` becomes true) must still capture the live position on resume so subsequent
    ///    streaming chunks never jump to 0.
    func testVoiceOverFocusAlreadyVisibleSettledRowFromFollowingMountKeepsPositionAndCompensates() async throws {
        @MainActor final class VisibleFocusDisplayLinkStreamer: NSObject {
            var remaining: Int
            let onTick: @MainActor () -> Void
            var link: CADisplayLink?
            var continuation: CheckedContinuation<Void, Never>?
            init(frames: Int, onTick: @escaping @MainActor () -> Void) {
                self.remaining = frames
                self.onTick = onTick
            }
            @objc func step(_ sender: CADisplayLink) {
                guard remaining > 0 else {
                    finish()
                    return
                }
                remaining -= 1
                onTick()
                if remaining == 0 { finish() }
            }
            func runToCompletion() async {
                guard remaining > 0 else { return }
                await withCheckedContinuation { continuation in
                    self.continuation = continuation
                    let dl = CADisplayLink(target: self, selector: #selector(step(_:)))
                    dl.add(to: .main, forMode: .common)
                    self.link = dl
                }
            }
            func finish() {
                link?.invalidate()
                link = nil
                let cont = continuation
                continuation = nil
                cont?.resume()
            }
        }

        func findSettledVC(_ vc: UIViewController?) -> CompanionSettledHostViewController? {
            guard let vc else { return nil }
            if let settled = vc as? CompanionSettledHostViewController { return settled }
            return vc.children.lazy.compactMap(findSettledVC).first
        }

        func makeItems(prefix: String) -> [CompanionTimelineItem] {
            var items: [CompanionTimelineItem] = (0..<34).map { index in
                .message(.init(
                    id: "\(prefix)-\(index)",
                    role: index.isMultiple(of: 2) ? .user : .assistant,
                    text: "Already-visible focus test message \(index) with enough multiline text for multiple screens.\nSecond steady line for row \(index)."
                ))
            }
            items.append(.message(.init(id: "\(prefix)-live", role: .user, text: "Streaming tail start.")))
            return items
        }

        func makeVisibleElement(
            frame: ClosedRange<Double>,
            in childView: UIView,
            window: UIWindow
        ) -> UIAccessibilityElement {
            let localRect = CGRect(x: 16, y: frame.lowerBound - 24, width: 220,
                                   height: max(30, frame.upperBound - frame.lowerBound))
            let el = UIAccessibilityElement(accessibilityContainer: childView)
            el.accessibilityFrame = window.convert(childView.convert(localRect, to: window), to: nil)
            return el
        }

        // Case 1: Freshly opened, following chat, no prior scrolling -> focus already-visible row
        // (`vo-vis-32`), stream 24 frames on CADisplayLink -> offset must NOT jump to 0 and bookmark
        // must match what is on screen.
        do {
            let service = SettledHostMockService()
            let store = CompanionStore(service: service)
            let target = CompanionPreviewService.target
            let hosts = CompanionPreviewService.hosts(now: .now)
            store.apply(.hosts(hosts))
            await store.load(target)
            let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })
            let items = makeItems(prefix: "vo-vis")
            service.customHistoryItems = items
            service.customHistorySessionID = "vo-vis-1"
            store.apply(.timeline(target, items: items, sequence: 70_000, reset: true, sessionID: "vo-vis-1"))

            let (window, previous) = try makeKeyWindow()
            let host = UIHostingController(rootView: NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

            let bookmark = store.readingBookmark(for: target)
            let visibleID = "message:vo-vis-32"
            let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return bookmark.viewport.hasInitialized
                    && bookmark.position.followsLatest
                    && bookmark.viewport.metrics?.isAtTrueBottom == true
                    && findSettledVC(host)?.hostingController != nil
                    && bookmark.viewport.frames[visibleID] != nil
            }
            XCTAssertTrue(ready, "Case 1: freshly mounted chat must start following at bottom")
            let scroll = try XCTUnwrap(findScrollView(in: window))
            let settledVC = try XCTUnwrap(findSettledVC(host))
            let childView = try XCTUnwrap(settledVC.hostingController?.view)

            let offsetBefore = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
            XCTAssertGreaterThan(offsetBefore, 500, "Precondition: chat must be scrolled down well past top")
            let visibleFrame = try XCTUnwrap(bookmark.viewport.frames[visibleID])
            let visTopBefore = offsetBefore
            let visBottomBefore = visTopBefore + Double(scroll.bounds.height - scroll.adjustedContentInset.top - scroll.adjustedContentInset.bottom)
            XCTAssertTrue(visibleFrame.lowerBound >= visTopBefore && visibleFrame.upperBound <= visBottomBefore,
                          "Precondition: \(visibleID) (\(visibleFrame)) must already be fully inside visible viewport (\(visTopBefore)...\(visBottomBefore))")

            var strayScrollTargets: [Double] = []
            let oldDeliver = CompanionReadingRestoreProbe.deliver
            CompanionReadingRestoreProbe.deliver = { _, attempt, offset, _ in
                if attempt == 0 { strayScrollTargets.append(offset) }
                return true
            }
            defer { CompanionReadingRestoreProbe.deliver = oldDeliver }

            var seq = 70_010
            var tailText = "Streaming tail start."
            var ticked = 0
            var didScroll = true
            let streamer = VisibleFocusDisplayLinkStreamer(frames: 24) {
                ticked += 1
                if ticked == 1 {
                    let el = makeVisibleElement(frame: visibleFrame, in: childView, window: window)
                    didScroll = settledVC.handleAccessibilityFocus(element: el, in: scroll)
                }
                seq += 1
                tailText += "\n\nCase 1 streamed chunk \(seq) growing tail every frame."
                store.apply(.upsert(target, .message(.init(id: "vo-vis-live", role: .user, text: tailText)), sequence: seq))
            }
            defer { streamer.finish() }
            await streamer.runToCompletion()
            XCTAssertEqual(ticked, 24)
            XCTAssertFalse(didScroll, "Case 1: focusing an already-visible row must not trigger a reveal scroll")
            try await pump(window, cycles: 8)

            let offsetAfter = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
            XCTAssertFalse(bookmark.position.followsLatest,
                           "Case 1: focusing an already-visible settled row must pause following and stay paused")
            XCTAssertTrue(strayScrollTargets.isEmpty,
                          "Case 1: focusing an already-visible settled row from fresh following mount must not trigger stray scrollTo (got \(strayScrollTargets))")
            XCTAssertEqual(offsetAfter, offsetBefore, accuracy: 2,
                           "Case 1: offset must stay in place and NOT jump to 0 or snap back to bottom (before=\(offsetBefore), after=\(offsetAfter), bookmark=\(bookmark.position))")
            XCTAssertEqual(bookmark.position.offset, offsetAfter, accuracy: 4,
                           "Case 1: bookmark offset must match what is on screen (bookmark=\(bookmark.position), offset=\(offsetAfter))")
            let restored = bookmark.position.restoredOffset(frames: bookmark.viewport.frames, rows: store.timelineRows(for: target))
            XCTAssertEqual(restored, offsetAfter, accuracy: 4,
                           "Case 1: bookmark restoredOffset must match what is on screen (restored=\(restored), offset=\(offsetAfter), bookmark=\(bookmark.position))")
        }

        // Case 2: Same fresh-mount following chat, WITH a pending height change ABOVE the already-visible
        // row when VoiceOver focuses it -> layout compensation must still keep the focused row visually steady.
        do {
            let service = SettledHostMockService()
            let store = CompanionStore(service: service)
            let target = CompanionPreviewService.target
            let hosts = CompanionPreviewService.hosts(now: .now)
            store.apply(.hosts(hosts))
            await store.load(target)
            let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })
            var items = makeItems(prefix: "vo-comp")
            service.customHistoryItems = items
            service.customHistorySessionID = "vo-comp-2"
            store.apply(.timeline(target, items: items, sequence: 71_000, reset: true, sessionID: "vo-comp-2"))

            let (window, previous) = try makeKeyWindow()
            let host = UIHostingController(rootView: NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

            let bookmark = store.readingBookmark(for: target)
            let visibleID = "message:vo-comp-32"
            let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return bookmark.viewport.hasInitialized
                    && bookmark.position.followsLatest
                    && bookmark.viewport.metrics?.isAtTrueBottom == true
                    && findSettledVC(host)?.hostingController != nil
                    && bookmark.viewport.frames[visibleID] != nil
            }
            XCTAssertTrue(ready)
            let scroll = try XCTUnwrap(findScrollView(in: window))
            let settledVC = try XCTUnwrap(findSettledVC(host))
            let childView = try XCTUnwrap(settledVC.hostingController?.view)

            let offsetBefore = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
            let frameBefore = try XCTUnwrap(bookmark.viewport.frames[visibleID])
            let visualYBefore = frameBefore.lowerBound - offsetBefore

            var compScrollTargets: [Double] = []
            let oldDeliver2 = CompanionReadingRestoreProbe.deliver
            CompanionReadingRestoreProbe.deliver = { _, attempt, offset, _ in
                compScrollTargets.append(offset)
                return true
            }
            defer { CompanionReadingRestoreProbe.deliver = oldDeliver2 }

            // Focus the already-visible row straight from following mount, then grow a settled row
            // ABOVE it by >200 pt while paused: compensation must shift scroll offset by the growth
            // so `visibleID` stays at the exact same visual Y on screen.
            let el = makeVisibleElement(frame: frameBefore, in: childView, window: window)
            XCTAssertFalse(settledVC.handleAccessibilityFocus(element: el, in: scroll))

            let grownAbove1 = (0..<8).map { "Compensation batch 1 paragraph \($0) growing settled content above the VoiceOver-focused row." }.joined(separator: "\n\n")
            items[4] = .message(.init(id: "vo-comp-4", role: .assistant, text: grownAbove1))
            service.customHistoryItems = items
            store.apply(.upsert(target, items[4], sequence: 71_001))
            window.layoutIfNeeded()
            let grownAbove2 = (0..<8).map { "Compensation batch 2 paragraph \($0) adding a second growth batch above the focused row." }.joined(separator: "\n\n")
            items[6] = .message(.init(id: "vo-comp-6", role: .assistant, text: grownAbove2))
            service.customHistoryItems = items
            store.apply(.upsert(target, items[6], sequence: 71_002))

            let compensated = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                guard let afterFrame = bookmark.viewport.frames[visibleID] else { return false }
                let afterOffset = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
                return afterFrame.lowerBound > frameBefore.lowerBound + 500
                    && abs((afterFrame.lowerBound - afterOffset) - visualYBefore) <= 4
            }
            try await pump(window, cycles: 6)
            let frameAfter = try XCTUnwrap(bookmark.viewport.frames[visibleID])
            let offsetAfter = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
            XCTAssertTrue(compensated,
                          "Case 2: two-batch height growth above a VoiceOver-focused already-visible row must add up and compensate (visualBefore=\(visualYBefore), visualAfter=\(frameAfter.lowerBound - offsetAfter), offsetBefore=\(offsetBefore), offsetAfter=\(offsetAfter), max=\(bookmark.viewport.metrics?.maximumOffset ?? -1), contentH=\(bookmark.viewport.metrics?.contentHeight ?? -1), frameH=\(bookmark.viewport.frameContentHeight ?? -1), scrollCS=\(scroll.contentSize.height), targets=\(compScrollTargets), bookmark=\(bookmark.position))")
            XCTAssertFalse(bookmark.position.followsLatest,
                           "Case 2: compensation must keep following paused")
            XCTAssertEqual(frameAfter.lowerBound - offsetAfter, visualYBefore, accuracy: 4,
                           "Case 2: focused row must keep its exact visual Y after two-batch growth above")
        }

        // Case 3: VoiceOver focus on an already-visible settled row arrives DURING the initial
        // `Task.yield()` in `.task` (before `hasInitializedMount == true`, while bookmark is still
        // the default `(entryID: nil, offset: 0)`). After `.task` resumes and chunks stream every
        // frame, offset must NOT jump to 0 and bookmark must match what is on screen.
        do {
            let service = SettledHostMockService()
            let store = CompanionStore(service: service)
            let target = CompanionPreviewService.target
            let hosts = CompanionPreviewService.hosts(now: .now)
            store.apply(.hosts(hosts))
            await store.load(target)
            let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })
            let items = makeItems(prefix: "vo-yield")
            service.customHistoryItems = items
            service.customHistorySessionID = "vo-yield-3"
            store.apply(.timeline(target, items: items, sequence: 72_000, reset: true, sessionID: "vo-yield-3"))
            let targetRevision = store.conversation(for: target).historyRevision

            var enteredYield = false
            var resumeYield: CheckedContinuation<Void, Never>?
            let oldBeforeResume = CompanionReadingRestoreProbe.beforeHistoryResume
            CompanionReadingRestoreProbe.beforeHistoryResume = { rev in
                guard rev == targetRevision, !enteredYield else { return }
                enteredYield = true
                await withCheckedContinuation { cont in
                    resumeYield = cont
                }
            }
            defer {
                CompanionReadingRestoreProbe.beforeHistoryResume = oldBeforeResume
                resumeYield?.resume()
                resumeYield = nil
            }

            let (window, previous) = try makeKeyWindow()
            let host = UIHostingController(rootView: NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

            let bookmark = store.readingBookmark(for: target)
            let visibleID = "message:vo-yield-32"
            let pausedInYield = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return enteredYield
                    && !bookmark.viewport.hasInitialized
                    && bookmark.viewport.metrics?.isAtTrueBottom == true
                    && findSettledVC(host)?.hostingController != nil
                    && bookmark.viewport.frames[visibleID] != nil
            }
            XCTAssertTrue(pausedInYield, "Case 3: must pause inside initial .task yield with default uninitialized bookmark")
            XCTAssertNil(bookmark.position.entryID, "Precondition: bookmark must still be default (entryID == nil) during initial yield")
            XCTAssertEqual(bookmark.position.offset, 0, accuracy: 0.5, "Precondition: bookmark must still be default (offset == 0) during initial yield")

            let scroll = try XCTUnwrap(findScrollView(in: window))
            let settledVC = try XCTUnwrap(findSettledVC(host))
            let childView = try XCTUnwrap(settledVC.hostingController?.view)
            let offsetBefore = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
            XCTAssertGreaterThan(offsetBefore, 500)
            let visibleFrame = try XCTUnwrap(bookmark.viewport.frames[visibleID])

            // Focus already-visible settled row WHILE `.task` is suspended at `Task.yield()`.
            let el = makeVisibleElement(frame: visibleFrame, in: childView, window: window)
            XCTAssertFalse(settledVC.handleAccessibilityFocus(element: el, in: scroll))

            // Resume `.task`, wait for initialization, then stream 24 frames on CADisplayLink.
            resumeYield?.resume()
            resumeYield = nil
            let initialized = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return bookmark.viewport.hasInitialized
            }
            XCTAssertTrue(initialized)

            var seq = 72_010
            var tailText = "Streaming tail start."
            let streamer = VisibleFocusDisplayLinkStreamer(frames: 24) {
                seq += 1
                tailText += "\n\nCase 3 streamed chunk \(seq) growing tail every frame."
                store.apply(.upsert(target, .message(.init(id: "vo-yield-live", role: .user, text: tailText)), sequence: seq))
            }
            defer { streamer.finish() }
            await streamer.runToCompletion()
            try await pump(window, cycles: 8)

            let offsetAfter = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
            XCTAssertFalse(bookmark.position.followsLatest,
                           "Case 3: VoiceOver focus during initial yield must remain paused after .task resumes")
            XCTAssertEqual(offsetAfter, offsetBefore, accuracy: 4,
                           "Case 3: VoiceOver focus during initial yield must NOT jump to 0 on subsequent chunks (before=\(offsetBefore), after=\(offsetAfter), bookmark=\(bookmark.position))")
            XCTAssertEqual(bookmark.position.offset, offsetAfter, accuracy: 4,
                           "Case 3: bookmark offset must match what is on screen after initial yield resume (bookmark=\(bookmark.position), offset=\(offsetAfter))")
            let restored = bookmark.position.restoredOffset(frames: bookmark.viewport.frames, rows: store.timelineRows(for: target))
            XCTAssertEqual(restored, offsetAfter, accuracy: 4,
                           "Case 3: bookmark restoredOffset must match what is on screen (restored=\(restored), offset=\(offsetAfter), bookmark=\(bookmark.position))")
        }
    }

    /// Regression for Failure (A):
    /// 1. `CompanionConversationTranscript.body` claims `CompanionReadingMountRegistry.active`
    ///    immediately (clearing stale prior-mount geometry) when `!isPrewarming`, so a deferred
    ///    prior-mount `.onDisappear` arriving after the new mount's layout/geometry pass cannot
    ///    wipe the new mount's `viewport` and stall restoration for 8 s.
    /// 2. A prewarming view never steals `CompanionReadingMountRegistry.active` from a visible mount.
    /// 3. `CompanionLayoutFrameSink.republishLastReportedIfMissing(to:)` and the `nativeMetrics`
    ///    fallback in `restoreReadingPosition` self-heal cleared `frames`/`frameContentHeight`/`metrics`
    ///    after `pending*` was already consumed without stalling 8 s or bumping `frameSignal`.
    func testRemountClaimsViewportOwnershipInBodyBeforeLatePriorDisappearAndSelfHealsRestoration() async throws {
        // Part 1: unit contract for `republishLastReportedIfMissing`.
        do {
            let sink = CompanionLayoutFrameSink()
            let signal = CompanionLayoutFrameSignal()
            let viewport = CompanionReadingViewport()
            let visibility = CompanionTranscriptViewportVisibility()
            sink.bind(viewport: viewport, signal: signal, visibility: visibility)
            sink.shouldNotifySignal = true

            // Before any layout has been measured, nothing is republished.
            XCTAssertFalse(sink.republishLastReportedIfMissing(to: viewport))
            XCTAssertNil(viewport.frameContentHeight)
            XCTAssertTrue(viewport.frames.isEmpty)

            sink.updateSettled(localFrames: ["message:a": 0...120, "message:b": 120...260])
            sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 260)
            XCTAssertTrue(sink.commitPending(to: viewport))
            XCTAssertEqual(viewport.frameContentHeight, 284)
            XCTAssertEqual(viewport.frames.count, 2)
            let revBefore = signal.revision

            // Nothing missing -> no-op.
            XCTAssertFalse(sink.republishLastReportedIfMissing(to: viewport))

            // Simulate cleared viewport after pending* was already consumed.
            viewport.frames = [:]
            viewport.frameContentHeight = nil
            XCTAssertFalse(sink.commitPending(to: viewport), "Precondition: pending* already consumed")
            XCTAssertTrue(sink.republishLastReportedIfMissing(to: viewport))
            XCTAssertEqual(viewport.frameContentHeight, 284)
            XCTAssertEqual(viewport.frames["message:a"], 24...144)
            XCTAssertEqual(signal.revision, revBefore, "Self-heal must not bump frameSignal")
        }

        // Part 2: hosted overlap where M2 mounts and lays out BEFORE M1 tears down (late `.onDisappear`),
        // plus verification that `isPrewarming: true` never steals active mount ownership.
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 81_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        let (window, previous) = try makeKeyWindow()
        let rootVC = UIViewController()
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        defer {
            CompanionReadingRestoreProbe.beforeHistoryResume = nil
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }

        func attachChild(_ view: some View) -> UIViewController {
            let child = UIHostingController(rootView: view)
            rootVC.addChild(child)
            child.view.frame = rootVC.view.bounds
            child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            rootVC.view.addSubview(child.view)
            child.didMove(toParent: rootVC)
            return child
        }
        func detachChild(_ child: UIViewController) {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }

        let bookmark = store.readingBookmark(for: target)
        let viewportKey = ObjectIdentifier(bookmark.viewport)
        let entry = "message:reading-100"

        // Mount M1.
        let m1 = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        let m1Ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.metrics?.isAtTrueBottom == true
                && bookmark.viewport.frames[entry] != nil
        }
        XCTAssertTrue(m1Ready)
        let m1MountToken = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])
        let m1FramesBeforePrewarm = bookmark.viewport.frames
        let m1HeightBeforePrewarm = bookmark.viewport.frameContentHeight

        // Mount a prewarming view for the same target (without a private override) and verify
        // it never steals active ownership or pollutes M1's geometry.
        let prewarm = attachChild(CompanionConversationView(store: store, agent: agent, isPrewarming: true).environment(\.scenePhase, .active))
        try await pump(window, cycles: 5)
        XCTAssertEqual(CompanionReadingMountRegistry.active[viewportKey], m1MountToken,
                       "Prewarming view must never steal CompanionReadingMountRegistry.active from a visible mount")
        XCTAssertNotNil(bookmark.viewport.metrics, "Prewarming view must not clear visible mount geometry")
        XCTAssertEqual(bookmark.viewport.frames.count, m1FramesBeforePrewarm.count,
                       "Non-override prewarmer must not overwrite a visibly-owned viewport's frames")
        let beforeEntryFrame = try XCTUnwrap(m1FramesBeforePrewarm[entry])
        let afterEntryFrame = try XCTUnwrap(bookmark.viewport.frames[entry])
        XCTAssertEqual(afterEntryFrame.lowerBound, beforeEntryFrame.lowerBound, accuracy: 0.5,
                       "Non-override prewarmer must not shift a visibly-owned viewport's frames")
        if let beforeHeight = m1HeightBeforePrewarm, let afterHeight = bookmark.viewport.frameContentHeight {
            XCTAssertEqual(afterHeight, beforeHeight, accuracy: 0.5,
                           "Non-override prewarmer must not overwrite a visibly-owned viewport's frameContentHeight")
        } else {
            XCTFail("Expected visible mount's frameContentHeight to remain populated")
        }
        detachChild(prewarm)
        try await pump(window, cycles: 3)
        XCTAssertEqual(CompanionReadingMountRegistry.active[viewportKey], m1MountToken,
                       "Disappearing prewarming view must not clear visible mount ownership")
        XCTAssertNotNil(bookmark.viewport.metrics)

        // Prepare paused bookmark seed and mount M2 WHILE M1 is still attached, so M2's body + layout
        // run BEFORE M1's `.onDisappear` (simulating a deferred prior-mount disappear).
        let frame = try XCTUnwrap(bookmark.viewport.frames[entry])
        let seed = CompanionReadingPosition(followsLatest: false, entryID: entry,
            distanceFromEntry: 12, offset: frame.lowerBound + 12, shownEntries: bookmark.position.shownEntries)
        bookmark.position = seed

        var resumeM2: CheckedContinuation<Void, Never>?
        var m2PausedAtYield = false
        CompanionReadingRestoreProbe.beforeHistoryResume = { _ in
            m2PausedAtYield = true
            await withCheckedContinuation { resumeM2 = $0 }
        }
        defer { resumeM2?.resume(); resumeM2 = nil }

        let m2 = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        window.layoutIfNeeded()
        // M2's body must ALREADY have claimed ownership synchronously before M1 disappears.
        let m2MountToken = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])
        XCTAssertNotEqual(m2MountToken, m1MountToken, "M2.body must claim monotonic active ownership immediately on remount")
        XCTAssertGreaterThan(m2MountToken.generation, m1MountToken.generation)

        // Wait until M2 has laid out and paused at the initial yield, then detach M1 so M1's late
        // `.onDisappear` fires AFTER M2's layout/geometry pass.
        let m2Yielded = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return m2PausedAtYield && bookmark.viewport.frameContentHeight != nil && bookmark.viewport.metrics != nil
        }
        XCTAssertTrue(m2Yielded)

        detachChild(m1)
        try await pump(window, cycles: 5)
        XCTAssertEqual(CompanionReadingMountRegistry.active[viewportKey], m2MountToken,
                       "Late M1.onDisappear must not overwrite or remove M2's ownership")
        XCTAssertNotNil(bookmark.viewport.metrics, "Late M1.onDisappear must not wipe M2's metrics")
        XCTAssertNotNil(bookmark.viewport.frameContentHeight, "Late M1.onDisappear must not wipe M2's frameContentHeight")

        // Part 3: Now explicitly clear `metrics`, `frames`, and `frameContentHeight` (keeping
        // `nativeMetrics` from M2's attached `CompanionNativeScrollTopObserver`) while `pending*`
        // was already consumed, then resume M2's restoration and prove it self-heals without an 8 s stall.
        XCTAssertNotNil(bookmark.viewport.nativeMetrics, "Precondition: M2's native observer must hold live nativeMetrics")
        bookmark.viewport.metrics = nil
        bookmark.viewport.frames = [:]
        bookmark.viewport.frameContentHeight = nil

        let started = ContinuousClock.now
        resumeM2?.resume()
        resumeM2 = nil

        let arrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(4)) {
            window.layoutIfNeeded()
            guard bookmark.viewport.hasInitialized,
                  !bookmark.viewport.isRestoring,
                  bookmark.viewport.restoration?.outcome == .arrived,
                  let openedFrame = bookmark.viewport.frames[entry],
                  let metrics = bookmark.viewport.metrics else { return false }
            return abs((metrics.normalizedOffset - openedFrame.lowerBound) - seed.distanceFromEntry) <= 1
        }
        let elapsed = ContinuousClock.now - started
        XCTAssertTrue(arrived,
                      "Remount after late prior disappear + cleared viewport must self-heal and arrive (outcome=\(String(describing: bookmark.viewport.restoration?.outcome)), metrics=\(String(describing: bookmark.viewport.metrics)), frameH=\(String(describing: bookmark.viewport.frameContentHeight)))")
        XCTAssertLessThan(elapsed, .seconds(3), "Self-healed restoration must not stall for maximumLayoutWait (8 s)")
        detachChild(m2)
    }

    /// Regression for Failure (B):
    /// After `cancelReadingRestoration(.touch)` saves the live position, late `frameSink` batches
    /// (both current-generation and stale-generation) where the saved entry did not move and the
    /// live position already matches the saved bookmark must NOT emit a duplicate `.saved` sample,
    /// while a real position change (or plain-offset bookmark) still recaptures and a real gesture
    /// `.idle` still emits its expected save.
    func testLateUnchangedFrameBatchAfterOpeningTouchEmitsNoDuplicateSaveWhileChangedPositionStillRecaptures() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 82_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        let bookmark = store.readingBookmark(for: target)
        bookmark.position = .init(followsLatest: false, entryID: "message:reading-90",
                                  distanceFromEntry: 40, offset: 0, shownEntries: 300)
        bookmark.hasMounted = true

        var boundSink: CompanionLayoutFrameSink?
        var synchronizePosition: (@MainActor (Double) -> Void)?
        var drivePhase: ((ScrollPhase) -> Void)?
        var savedCount = 0

        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        let oldPosition = CompanionReadingRestoreProbe.positionController
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        let oldRecord = CompanionReadingOpeningProbe.record
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            CompanionReadingRestoreProbe.positionController = oldPosition
            CompanionReadingRestoreProbe.deliver = oldDeliver
            CompanionReadingOpeningProbe.record = oldRecord
        }

        let (window, previous) = try makeKeyWindow()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        func findTouchAnchor(in view: UIView?) -> CompanionReadingTouchObserver.Anchor? {
            guard let view else { return nil }
            if let anchor = view as? CompanionReadingTouchObserver.Anchor { return anchor }
            for sub in view.subviews {
                if let found = findTouchAnchor(in: sub) { return found }
            }
            return nil
        }

        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in boundSink = sink }
        CompanionReadingRestoreProbe.positionController = { t, handler in
            if t == target { synchronizePosition = handler }
        }
        CompanionReadingOpeningProbe.record = { sample in
            if sample.target == target && sample.phase == .saved { savedCount += 1 }
        }
        CompanionReadingRestoreProbe.deliver = { _, _, _, phaseChanged in
            drivePhase = phaseChanged
            let anchor = findTouchAnchor(in: window)
            XCTAssertNotNil(anchor)
            anchor?.touchBegan(at: CGPoint(x: 10, y: 10))
            return false
        }

        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()

        let touched = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return drivePhase != nil
                && bookmark.viewport.restoration?.outcome == .touch
                && boundSink != nil
                && synchronizePosition != nil
        }
        XCTAssertTrue(touched)
        try await pump(window, cycles: 6)

        let savesAfterTouch = savedCount
        XCTAssertEqual(savesAfterTouch, 1, "Light opening touch must emit exactly one initial save")
        let sink = try XCTUnwrap(boundSink)
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let positionBefore = bookmark.position

        // 1. Current-generation late tail frame update with unchanged total height and unmoved saved entry:
        //    must NOT emit a duplicate `.saved` sample.
        sink.updateTail(localFrames: ["message:reading-helper": 0...111])
        try await pump(window, cycles: 8)
        XCTAssertEqual(savedCount, savesAfterTouch,
                       "Current-generation unchanged-height late frame batch after touch must not emit a duplicate .saved")
        XCTAssertEqual(bookmark.position, positionBefore)

        // 2. Stale-generation late tail frame update (generation advances before commit) with unchanged
        //    live position: must NOT emit a duplicate `.saved` sample.
        sink.updateTail(localFrames: ["message:reading-helper": 0...112])
        sink.advancePositionGeneration()
        try await pump(window, cycles: 8)
        XCTAssertEqual(savedCount, savesAfterTouch,
                       "Stale-generation unchanged-position late frame batch after touch must not emit a duplicate .saved")

        // 3. Real plain-offset / stale bookmark mismatch MUST still recapture on a late frame batch.
        bookmark.position.entryID = nil
        bookmark.position.distanceFromEntry = 0
        sink.updateTail(localFrames: ["message:reading-helper": 0...113])
        let recapturedPlain = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            return bookmark.position.entryID != nil && savedCount == savesAfterTouch + 1
        }
        XCTAssertTrue(recapturedPlain, "A stale plain-offset bookmark must still recapture on a coherent frame batch")

        // 4. Real live scroll offset change MUST still recapture.
        let savesBeforeMove = savedCount
        let newOffset = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top) + 220
        try XCTUnwrap(synchronizePosition)(newOffset)
        scroll.setContentOffset(CGPoint(x: 0, y: newOffset - scroll.adjustedContentInset.top), animated: false)
        let recapturedMove = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            return abs(bookmark.position.offset - newOffset) <= 2 && savedCount > savesBeforeMove
        }
        XCTAssertTrue(recapturedMove, "A real scroll move must still save the new reading position")

        // 5. Real gesture (`.tracking` -> `.interacting` -> `.idle`) without further movement MUST
        //    still emit its expected gesture-idle save.
        try await pump(window, cycles: 4)
        let savesBeforeGesture = savedCount
        let phase = try XCTUnwrap(drivePhase)
        phase(.tracking)
        phase(.interacting)
        phase(.idle)
        try await pump(window, cycles: 4)
        XCTAssertEqual(savedCount, savesBeforeGesture + 1,
                       "A real gesture ending in .idle must still emit its gesture-idle save")
        drivePhase = nil
    }

    /// Regression for P2 #1:
    /// A previously-bound following-mode `M1` `CompanionLayoutFrameSink` (`shouldNotifySignal == false`)
    /// is unbound when `M2` claims ownership and cannot direct-write stale frames, `frameContentHeight`,
    /// `viewportVisibility`, or signal bumps into `M2`'s shared `viewport` during a teardown/transition
    /// layout pass, while `M2` restores cleanly.
    func testSupersededFollowingModeFrameSinkCannotDirectWriteIntoNewMountsViewport() async throws {
        // Part 1: deterministic unit contract on CompanionLayoutFrameSink + CompanionReadingMountRegistry.
        do {
            let viewport = CompanionReadingViewport()
            viewport.metrics = CompanionScrollMetrics(offset: 0, contentHeight: 400, availableHeight: 300, topInset: 0, bottomInset: 0)
            let m1Token = CompanionReadingMountRegistry.makeToken()
            let m2Token = CompanionReadingMountRegistry.makeToken()
            defer {
                CompanionReadingMountRegistry.release(viewport: viewport, mountToken: m1Token)
                CompanionReadingMountRegistry.release(viewport: viewport, mountToken: m2Token)
            }

            let sink1 = CompanionLayoutFrameSink()
            let signal1 = CompanionLayoutFrameSignal()
            let vis1 = CompanionTranscriptViewportVisibility()
            CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: m1Token)
            sink1.bind(viewport: viewport, signal: signal1, visibility: vis1, mountToken: m1Token)
            sink1.shouldNotifySignal = false

            sink1.updateSettled(localFrames: ["message:m1-a": 0...120])
            sink1.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 120)
            XCTAssertEqual(viewport.frames["message:m1-a"], 24...144)
            XCTAssertEqual(viewport.frameContentHeight, 144)

            // Queue a post-layout signal wake on sink1, then immediately supersede M1 with M2 before it wakes.
            let revBeforeSupersede = signal1.revision
            sink1.shouldNotifySignal = true
            sink1.updateSettled(localFrames: ["message:m1-a": 0...130])
            sink1.shouldNotifySignal = false

            XCTAssertTrue(CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: m2Token))
            viewport.clearGeometry()
            XCTAssertNil(sink1.viewport, "Claiming ownership for M2 must immediately unbind M1's sink")

            // Stale teardown layout pass on M1 (auto-unbound path).
            sink1.updateSettled(localFrames: ["message:m1-stale": 0...500])
            sink1.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 500)
            XCTAssertTrue(viewport.frames.isEmpty, "Unbound M1 sink must not write stale frames into M2's viewport")
            XCTAssertNil(viewport.frameContentHeight, "Unbound M1 sink must not write stale frameContentHeight into M2's viewport")

            // Defense-in-depth: even if sink1's weak refs somehow still pointed at viewport/signal/vis,
            // recompute + schedulePostLayoutUpdate must still refuse to mutate M2's shared viewport or bump signal1.
            sink1.viewport = viewport
            sink1.signal = signal1
            sink1.viewportVisibility = vis1
            sink1.updateSettled(localFrames: ["message:m1-stale-2": 0...600])
            sink1.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 600)
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertTrue(viewport.frames.isEmpty, "Superseded M1 sink must never direct-write stale frames into M2's viewport")
            XCTAssertNil(viewport.frameContentHeight, "Superseded M1 sink must never direct-write stale height into M2's viewport")
            XCTAssertEqual(signal1.revision, revBeforeSupersede, "Superseded M1 sink must not bump signal")
            XCTAssertFalse(vis1.isVisible("message:m1-stale-2"), "Superseded M1 sink must not update visibility")

            // M2's sink binds and writes cleanly.
            let sink2 = CompanionLayoutFrameSink()
            let signal2 = CompanionLayoutFrameSignal()
            let vis2 = CompanionTranscriptViewportVisibility()
            sink2.bind(viewport: viewport, signal: signal2, visibility: vis2, mountToken: m2Token)
            sink2.shouldNotifySignal = false
            sink2.updateSettled(localFrames: ["message:m2-fresh": 0...200])
            sink2.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 200)
            XCTAssertEqual(viewport.frames, ["message:m2-fresh": 24...224])
            XCTAssertEqual(viewport.frameContentHeight, 224)
        }

        // Part 2: hosted following-mode M1 superseded by paused-bookmark M2.
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 83_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        var boundSinks: [CompanionLayoutFrameSink] = []
        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        let (window, previous) = try makeKeyWindow()
        let rootVC = UIViewController()
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in
            if !boundSinks.contains(where: { $0 === sink }) { boundSinks.append(sink) }
        }

        func attachChild(_ view: some View) -> UIViewController {
            let child = UIHostingController(rootView: view)
            rootVC.addChild(child)
            child.view.frame = rootVC.view.bounds
            child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            rootVC.view.addSubview(child.view)
            child.didMove(toParent: rootVC)
            return child
        }
        func detachChild(_ child: UIViewController) {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }

        let bookmark = store.readingBookmark(for: target)
        let entry = "message:reading-100"

        // Mount M1 in steady-state following mode (`shouldNotifySignal == false`).
        let m1 = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        let m1Ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.metrics?.isAtTrueBottom == true
                && bookmark.viewport.frames[entry] != nil
                && boundSinks.first?.shouldNotifySignal == false
        }
        XCTAssertTrue(m1Ready)
        let m1Sink = try XCTUnwrap(boundSinks.first)
        XCTAssertFalse(m1Sink.shouldNotifySignal, "Precondition: M1 must be in steady-state following mode")

        let entryFrame = try XCTUnwrap(bookmark.viewport.frames[entry])
        let seed = CompanionReadingPosition(followsLatest: false, entryID: entry,
            distanceFromEntry: 14, offset: entryFrame.lowerBound + 14, shownEntries: bookmark.position.shownEntries)
        bookmark.position = seed

        // Mount M2 while M1 is still attached, then inject a stale following-mode layout pass on M1.
        let m2 = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        window.layoutIfNeeded()
        XCTAssertNil(m1Sink.viewport, "M2 claiming ownership must unbind M1's following-mode frameSink immediately")

        m1Sink.updateSettled(localFrames: ["message:stale-m1-only": 0...9999])
        m1Sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 9999)
        XCTAssertNil(bookmark.viewport.frames["message:stale-m1-only"],
                     "Stale M1 layout pass must not inject frames into M2's viewport")
        XCTAssertNotEqual(bookmark.viewport.frameContentHeight, 10_023,
                          "Stale M1 layout pass must not overwrite M2's frameContentHeight")

        let arrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard bookmark.viewport.hasInitialized,
                  !bookmark.viewport.isRestoring,
                  bookmark.viewport.restoration?.outcome == .arrived,
                  let openedFrame = bookmark.viewport.frames[entry],
                  let metrics = bookmark.viewport.metrics else { return false }
            return abs((metrics.normalizedOffset - openedFrame.lowerBound) - seed.distanceFromEntry) <= 1
        }
        XCTAssertTrue(arrived, "M2 must restore cleanly without stale M1 frameSink pollution")
        detachChild(m1)
        detachChild(m2)
    }

    /// Regression for P2 #2:
    /// A superseded `M1`'s `.task` resume, `readingScrollPhaseChanged`, `CompanionReadingTouchObserver`,
    /// and in-flight/cancelled `restoreReadingPosition` loop must not cancel, finish, or overwrite
    /// `M2`'s active restoration or viewport state.
    func testSupersededMountTaskPhaseAndTouchCannotCancelOrOverwriteActiveMountsRestoration() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 84_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        let oldBeforeResume = CompanionReadingRestoreProbe.beforeHistoryResume
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        let (window, previous) = try makeKeyWindow()
        let rootVC = UIViewController()
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        defer {
            CompanionReadingRestoreProbe.beforeHistoryResume = oldBeforeResume
            CompanionReadingRestoreProbe.deliver = oldDeliver
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }

        func attachChild(_ view: some View) -> UIViewController {
            let child = UIHostingController(rootView: view)
            rootVC.addChild(child)
            child.view.frame = rootVC.view.bounds
            child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            rootVC.view.addSubview(child.view)
            child.didMove(toParent: rootVC)
            return child
        }
        func detachChild(_ child: UIViewController) {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        func findTouchAnchor(in view: UIView?) -> CompanionReadingTouchObserver.Anchor? {
            guard let view else { return nil }
            if let anchor = view as? CompanionReadingTouchObserver.Anchor { return anchor }
            for sub in view.subviews {
                if let found = findTouchAnchor(in: sub) { return found }
            }
            return nil
        }

        let bookmark = store.readingBookmark(for: target)
        let viewportKey = ObjectIdentifier(bookmark.viewport)
        let entry = "message:reading-90"
        bookmark.position = .init(followsLatest: false, entryID: entry,
                                  distanceFromEntry: 24, offset: 0, shownEntries: 300)
        bookmark.hasMounted = true

        // Subcase A: M1's `.task` pauses at `beforeHistoryResume`; M2 mounts, claims ownership, and
        // pauses at `beforeHistoryResume` with its own restorationID; resuming M1's `.task` while
        // superseded must NOT overwrite M2's `hasInitialized`, `historyRevision`, or `restoration`.
        var continuations: [CheckedContinuation<Void, Never>] = []
        defer {
            for c in continuations { c.resume() }
            continuations.removeAll()
        }
        CompanionReadingRestoreProbe.beforeHistoryResume = { _ in
            await withCheckedContinuation { continuations.append($0) }
        }

        let m1A = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        let m1APaused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return continuations.count == 1
        }
        XCTAssertTrue(m1APaused)

        let m2A = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        let m2APaused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return continuations.count == 2
        }
        XCTAssertTrue(m2APaused)
        let m2ARestorationID = try XCTUnwrap(bookmark.viewport.restoration?.id)
        XCTAssertTrue(bookmark.viewport.isRestoring)
        XCTAssertFalse(bookmark.viewport.hasInitialized)

        // Resume superseded M1's `.task` while M2 is still paused at the yield.
        continuations.removeFirst().resume()
        try await pump(window, cycles: 8)
        XCTAssertEqual(bookmark.viewport.restoration?.id, m2ARestorationID,
                       "Superseded M1 `.task` resume must not overwrite M2's restoration")
        XCTAssertNil(bookmark.viewport.restoration?.outcome,
                     "Superseded M1 `.task` resume must not cancel/finish M2's restoration")
        XCTAssertTrue(bookmark.viewport.isRestoring)
        XCTAssertFalse(bookmark.viewport.hasInitialized,
                       "Superseded M1 `.task` resume must not flip M2's hasInitialized")

        // Resume M2 and verify it arrives cleanly, then clean up Subcase A.
        continuations.removeFirst().resume()
        let m2AArrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && !bookmark.viewport.isRestoring
                && bookmark.viewport.restoration?.outcome == .arrived
        }
        XCTAssertTrue(m2AArrived)
        detachChild(m1A)
        detachChild(m2A)
        try await pump(window, cycles: 4)

        // Subcase B: M1 is actively polling in `restoreReadingPosition` (deliver returns false),
        // with captured `m1DrivePhase` and `m1TouchAnchor`. M2 mounts and enters its own active
        // restoration. Firing M1's touch observer, M1's scroll phase transitions, M1's polling loop,
        // and detaching M1 (cancelling M1's task) must leave M2's active restoration intact.
        CompanionReadingRestoreProbe.beforeHistoryResume = nil
        bookmark.position = .init(followsLatest: false, entryID: entry,
                                  distanceFromEntry: 24, offset: 0, shownEntries: 300)

        var allowDeliver = false
        var m1DrivePhase: ((ScrollPhase) -> Void)?
        var captureM1Phase = true
        CompanionReadingRestoreProbe.deliver = { _, _, _, phaseChanged in
            if captureM1Phase && m1DrivePhase == nil {
                m1DrivePhase = phaseChanged
            }
            return allowDeliver
        }

        let m1B = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        let m1BActive = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return m1DrivePhase != nil
                && bookmark.viewport.restoration != nil
                && bookmark.viewport.isRestoring
                && findTouchAnchor(in: m1B.view) != nil
        }
        XCTAssertTrue(m1BActive)
        let m1BRestorationID = try XCTUnwrap(bookmark.viewport.restoration?.id)
        let m1BTouchAnchor = try XCTUnwrap(findTouchAnchor(in: m1B.view))
        let driveM1Phase = try XCTUnwrap(m1DrivePhase)
        let m1BToken = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])

        // Mount M2 while M1 is still attached and polling inside `restoreReadingPosition`.
        captureM1Phase = false
        let m2B = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        let m2BActive = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let activeToken = CompanionReadingMountRegistry.active[viewportKey],
                  activeToken != m1BToken,
                  let rest = bookmark.viewport.restoration,
                  rest.id != m1BRestorationID,
                  rest.outcome == nil else { return false }
            return bookmark.viewport.isRestoring
        }
        XCTAssertTrue(m2BActive)
        let m2BRestorationID = try XCTUnwrap(bookmark.viewport.restoration?.id)

        // Fire M1's touch observer, M1's scroll phase transitions, let M1's 50 ms restore loop tick,
        // and detach M1 to cancel M1's sleeping restore task.
        m1BTouchAnchor.touchBegan(at: CGPoint(x: 10, y: 10))
        driveM1Phase(.tracking)
        driveM1Phase(.interacting)
        driveM1Phase(.idle)
        try await Task.sleep(for: .milliseconds(120))
        try await pump(window, cycles: 5)

        XCTAssertEqual(bookmark.viewport.restoration?.id, m2BRestorationID)
        XCTAssertNil(bookmark.viewport.restoration?.outcome,
                     "Superseded M1 touch/phase/restore loop must not cancel M2's active restoration")
        XCTAssertTrue(bookmark.viewport.isRestoring)
        XCTAssertFalse(bookmark.viewport.isInteracting,
                       "Superseded M1 scroll phase must not mutate M2's isInteracting")
        XCTAssertFalse(bookmark.viewport.gesture.hasStarted,
                       "Superseded M1 scroll phase must not mutate M2's gesture")

        detachChild(m1B)
        try await Task.sleep(for: .milliseconds(80))
        try await pump(window, cycles: 5)
        XCTAssertEqual(bookmark.viewport.restoration?.id, m2BRestorationID)
        XCTAssertNil(bookmark.viewport.restoration?.outcome,
                     "Detaching/cancelling superseded M1 must not cancel M2's active restoration")
        XCTAssertTrue(bookmark.viewport.isRestoring)

        // Allow M2 to deliver its scroll and verify clean arrival.
        allowDeliver = true
        let m2BArrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && !bookmark.viewport.isRestoring
                && bookmark.viewport.restoration?.outcome == .arrived
        }
        XCTAssertTrue(m2BArrived, "M2 restoration must complete cleanly after superseded M1 callbacks and teardown")
        detachChild(m2B)
    }

    /// Regression for P3 #3 and P3 #4:
    /// 1. Monotonic `CompanionReadingMountToken` ordering never loses track of an older mount even
    ///    after >300 intervening mounts (past the old 256-entry dictionary pruning threshold).
    /// 2. A prewarmer without `readingBookmarkOverride` cannot pollute a visibly-owned shared viewport,
    ///    while a prewarmer with its own `readingBookmarkOverride` still populates its private viewport.
    func testMonotonicMountTokensNeverPruneAndNonOverridePrewarmerCannotPolluteVisiblyOwnedViewport() async throws {
        // Part 1: Monotonic token ordering across >300 intervening mounts.
        do {
            let sharedViewport = CompanionReadingViewport()
            let oldToken = CompanionReadingMountRegistry.makeToken()
            defer {
                CompanionReadingMountRegistry.release(viewport: sharedViewport, mountToken: oldToken)
            }
            XCTAssertFalse(CompanionReadingMountRegistry.claim(viewport: sharedViewport, mountToken: oldToken))

            for _ in 0..<320 {
                let transientViewport = CompanionReadingViewport()
                let transientToken = CompanionReadingMountRegistry.makeToken()
                CompanionReadingMountRegistry.claim(viewport: transientViewport, mountToken: transientToken)
                CompanionReadingMountRegistry.release(viewport: transientViewport, mountToken: transientToken)
            }

            let newerToken = CompanionReadingMountRegistry.makeToken()
            defer {
                CompanionReadingMountRegistry.release(viewport: sharedViewport, mountToken: newerToken)
            }
            XCTAssertGreaterThan(newerToken.generation, oldToken.generation)
            XCTAssertTrue(CompanionReadingMountRegistry.claim(viewport: sharedViewport, mountToken: newerToken))
            XCTAssertFalse(CompanionReadingMountRegistry.claim(viewport: sharedViewport, mountToken: oldToken),
                           "Older token must never reclaim ownership after >300 intervening mounts")
            XCTAssertTrue(CompanionReadingMountRegistry.isOwner(of: sharedViewport, mountToken: newerToken))
            XCTAssertFalse(CompanionReadingMountRegistry.isOwner(of: sharedViewport, mountToken: oldToken))
        }

        // Part 2: Non-override prewarmer cannot pollute a visibly-owned shared viewport's active
        // restoration/geometry/bookmark, whereas an override prewarmer populates its private viewport.
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 85_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        let oldBeforeResume = CompanionReadingRestoreProbe.beforeHistoryResume
        let (window, previous) = try makeKeyWindow()
        let rootVC = UIViewController()
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        defer {
            CompanionReadingRestoreProbe.beforeHistoryResume = oldBeforeResume
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }

        func attachChild(_ view: some View) -> UIViewController {
            let child = UIHostingController(rootView: view)
            rootVC.addChild(child)
            child.view.frame = rootVC.view.bounds
            child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            rootVC.view.addSubview(child.view)
            child.didMove(toParent: rootVC)
            return child
        }
        func detachChild(_ child: UIViewController) {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }

        let bookmark = store.readingBookmark(for: target)
        let viewportKey = ObjectIdentifier(bookmark.viewport)
        bookmark.position = .init(followsLatest: false, entryID: "message:reading-90",
                                  distanceFromEntry: 18, offset: 0, shownEntries: 300)
        bookmark.hasMounted = true

        // Pause visible M1 at `beforeHistoryResume` so M1 holds an active restoration on the shared viewport.
        var resumeM1: CheckedContinuation<Void, Never>?
        defer { resumeM1?.resume(); resumeM1 = nil }
        CompanionReadingRestoreProbe.beforeHistoryResume = { _ in
            if resumeM1 == nil {
                await withCheckedContinuation { resumeM1 = $0 }
            }
        }

        let visibleMount = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        let m1Paused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return resumeM1 != nil && bookmark.viewport.restoration != nil
        }
        XCTAssertTrue(m1Paused)
        let m1Token = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])
        let m1RestorationID = try XCTUnwrap(bookmark.viewport.restoration?.id)

        // Mount a prewarming view WITHOUT `readingBookmarkOverride` while M1 owns the shared viewport.
        let nonOverridePrewarm = attachChild(CompanionConversationView(store: store, agent: agent, isPrewarming: true).environment(\.scenePhase, .active))
        try await pump(window, cycles: 10)
        XCTAssertEqual(CompanionReadingMountRegistry.active[viewportKey], m1Token,
                       "Non-override prewarmer must not claim ownership of visibly-owned viewport")
        XCTAssertEqual(bookmark.viewport.restoration?.id, m1RestorationID,
                       "Non-override prewarmer must not overwrite visibly-owned viewport's restoration")
        XCTAssertNil(bookmark.viewport.restoration?.outcome,
                     "Non-override prewarmer must not cancel visibly-owned viewport's restoration")
        XCTAssertTrue(bookmark.viewport.isRestoring)
        XCTAssertFalse(bookmark.viewport.hasInitialized,
                       "Non-override prewarmer must not mutate visibly-owned viewport's hasInitialized")
        detachChild(nonOverridePrewarm)
        try await pump(window, cycles: 4)

        // Mount a prewarming view WITH a private `readingBookmarkOverride`: must populate its own
        // private viewport while leaving M1's visibly-owned shared viewport untouched.
        let privateBookmark = CompanionReadingBookmark()
        let overridePrewarm = attachChild(CompanionConversationView(store: store, agent: agent, isPrewarming: true, readingBookmarkOverride: privateBookmark).environment(\.scenePhase, .active))
        let privateReady = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return privateBookmark.viewport.hasInitialized && !privateBookmark.viewport.frames.isEmpty
        }
        XCTAssertTrue(privateReady, "Prewarmer with private readingBookmarkOverride must still populate its private viewport")
        XCTAssertEqual(CompanionReadingMountRegistry.active[viewportKey], m1Token)
        XCTAssertEqual(bookmark.viewport.restoration?.id, m1RestorationID)
        XCTAssertNil(bookmark.viewport.restoration?.outcome)

        detachChild(overridePrewarm)
        resumeM1?.resume()
        resumeM1 = nil
        let m1Arrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && !bookmark.viewport.isRestoring
                && bookmark.viewport.restoration?.outcome == .arrived
        }
        XCTAssertTrue(m1Arrived, "Visible M1 must finish restoring cleanly after prewarmers detach")
        detachChild(visibleMount)
    }

    /// Regression: if `CompanionSettledHostViewController` has a non-empty `cache.rowOrder` on window
    /// while `frameSink.hasSettledLocalFrames` is false and `hosting.view.frame` already equals
    /// `targetFrame`, both `viewDidLayoutSubviews()` and `invalidateChildLayout()` must force
    /// `CompanionSettledVStackLayout.placeSubviews` to repopulate `settledLocalFrames`.
    func testSettledHostRepopulatesMissingSettledFramesWhenHostingFrameMatchesTarget() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let items: [CompanionTimelineItem] = (0..<16).map { index in
            .message(.init(id: "repop-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Settled frame repopulation regression row \(index)."))
        }
        store.apply(.timeline(target, items: items, sequence: 86_000, reset: true, sessionID: "repop-settled-frames"))

        var boundSink: CompanionLayoutFrameSink?
        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in boundSink = sink }

        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return boundSink?.hasSettledLocalFrames == true
        }
        XCTAssertTrue(ready)
        let sink = try XCTUnwrap(boundSink)
        let settledVC = try XCTUnwrap(findSettledHostController(in: host))
        let hosting = try XCTUnwrap(settledVC.hostingController)
        XCTAssertEqual(hosting.view.frame, CGRect(origin: .zero, size: settledVC.view.bounds.size),
                       "Precondition: hosting.view.frame already matches targetFrame")

        // 1. Simulate missing settled frames while hosting.view.frame == targetFrame:
        //    viewDidLayoutSubviews() must synchronously repopulate settledLocalFrames.
        sink.clearSettled()
        XCTAssertFalse(sink.hasSettledLocalFrames)
        settledVC.viewDidLayoutSubviews()
        XCTAssertTrue(sink.hasSettledLocalFrames,
                      "viewDidLayoutSubviews() must repopulate missing settledLocalFrames even when hosting.view.frame == targetFrame")

        // 2. Simulate missing settled frames during restoreReadingPosition's `settledInvalidator.invalidate()`:
        //    invalidateChildLayout() must repopulate settledLocalFrames on the coalesced pass.
        sink.clearSettled()
        XCTAssertFalse(sink.hasSettledLocalFrames)
        settledVC.invalidateChildLayout()
        let repopulated = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            return sink.hasSettledLocalFrames
        }
        XCTAssertTrue(repopulated,
                      "invalidateChildLayout() must repopulate missing settledLocalFrames even when measured height is unchanged")
    }

    /// Regression for strict `CompanionReadingMountRegistry.isOwner`, unconditional clear on active
    /// `isVisibilityManaged == true` `.onDisappear`, and fenced `onAccessibilityFocusInSettled`.
    func testStrictOwnershipUnconditionalManagedClearAndFencedVoiceOverFocus() async throws {
        // Part 1: Unit contract — `isOwner` is strictly `active[key] == mountToken` (false when nil).
        do {
            let viewport = CompanionReadingViewport()
            let key = ObjectIdentifier(viewport)
            let m1Token = CompanionReadingMountRegistry.makeToken()
            let prewarmToken = CompanionReadingMountRegistry.makeToken()
            defer {
                CompanionReadingMountRegistry.release(viewport: viewport, mountToken: m1Token)
                CompanionReadingMountRegistry.release(viewport: viewport, mountToken: prewarmToken)
            }

            XCTAssertNil(CompanionReadingMountRegistry.active[key])
            XCTAssertFalse(CompanionReadingMountRegistry.isOwner(of: viewport, mountToken: m1Token),
                           "Unclaimed viewport must not report an unmounted token as owner")
            XCTAssertFalse(CompanionReadingMountRegistry.isOwner(of: viewport, mountToken: prewarmToken),
                           "Unclaimed viewport must not report a prewarmer token as owner")

            CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: m1Token)
            XCTAssertTrue(CompanionReadingMountRegistry.isOwner(of: viewport, mountToken: m1Token))
            XCTAssertFalse(CompanionReadingMountRegistry.isOwner(of: viewport, mountToken: prewarmToken))

            XCTAssertTrue(CompanionReadingMountRegistry.release(viewport: viewport, mountToken: m1Token))
            XCTAssertNil(CompanionReadingMountRegistry.active[key])
            XCTAssertFalse(CompanionReadingMountRegistry.isOwner(of: viewport, mountToken: m1Token),
                           "Released mount must not remain owner when active[key] == nil")
            XCTAssertFalse(CompanionReadingMountRegistry.isOwner(of: viewport, mountToken: prewarmToken),
                           "Non-override prewarmer must not become owner when active[key] == nil")
            XCTAssertFalse(CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: m1Token),
                           "Late teardown body re-evaluation must not re-claim a released mount")
            XCTAssertNil(CompanionReadingMountRegistry.active[key])
            XCTAssertFalse(CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: m1Token, allowReappear: true))
            XCTAssertTrue(CompanionReadingMountRegistry.isOwner(of: viewport, mountToken: m1Token),
                          "Genuine .onAppear (allowReappear: true) must reclaim when unclaimed")
            XCTAssertTrue(CompanionReadingMountRegistry.release(viewport: viewport, mountToken: m1Token))
        }

        // Part 2: Hosted proof for non-override prewarmer on unclaimed viewport, `isVisibilityManaged == true`
        // active vs. superseded `.onDisappear`, and fenced `onAccessibilityFocusInSettled`.
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 87_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        let (window, previous) = try makeKeyWindow()
        let rootVC = UIViewController()
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }

        func attachChild(_ view: some View) -> UIViewController {
            let child = UIHostingController(rootView: view)
            rootVC.addChild(child)
            child.view.frame = rootVC.view.bounds
            child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            rootVC.view.addSubview(child.view)
            child.didMove(toParent: rootVC)
            return child
        }
        func detachChild(_ child: UIViewController) {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }

        let bookmark = store.readingBookmark(for: target)
        let viewportKey = ObjectIdentifier(bookmark.viewport)
        XCTAssertNil(CompanionReadingMountRegistry.active[viewportKey])

        // 2a. Non-override prewarmer against an unclaimed viewport must not populate shared viewport geometry.
        let unclaimedPrewarm = attachChild(
            CompanionConversationView(store: store, agent: agent, isPrewarming: true)
                .environment(\.scenePhase, .active)
        )
        try await pump(window, cycles: 10)
        XCTAssertNil(CompanionReadingMountRegistry.active[viewportKey],
                     "Non-override prewarmer must never claim an unclaimed shared viewport")
        XCTAssertNil(bookmark.viewport.metrics,
                     "Non-override prewarmer must not write metrics to an unclaimed shared viewport")
        XCTAssertNil(bookmark.viewport.nativeMetrics,
                     "Non-override prewarmer must not write nativeMetrics to an unclaimed shared viewport")
        XCTAssertTrue(bookmark.viewport.frames.isEmpty,
                      "Non-override prewarmer must not write frames to an unclaimed shared viewport")
        XCTAssertFalse(bookmark.viewport.hasInitialized,
                       "Non-override prewarmer must not initialize an unclaimed shared viewport")
        detachChild(unclaimedPrewarm)
        try await pump(window, cycles: 4)

        // 2b. `isVisibilityManaged == true` disappearing as the active owner clears stale geometry,
        //     and a late `onAccessibilityFocusInSettled` callback on the released mount is ignored.
        let managedM1 = attachChild(
            NavigationStack {
                CompanionConversationView(store: store, agent: agent, isVisible: true)
            }.environment(\.scenePhase, .active)
        )
        let m1Ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && !bookmark.viewport.frames.isEmpty
                && (bookmark.viewport.metrics != nil || bookmark.viewport.nativeMetrics != nil)
                && CompanionReadingMountRegistry.active[viewportKey] != nil
        }
        XCTAssertTrue(m1Ready, "Managed M1 must initialize and claim the shared viewport")
        let m1SettledVC = try XCTUnwrap(findSettledHostController(in: managedM1))
        let m1FocusCallback = try XCTUnwrap(m1SettledVC.onAccessibilityFocusInSettled)

        detachChild(managedM1)
        let m1Released = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return CompanionReadingMountRegistry.active[viewportKey] == nil
        }
        XCTAssertTrue(m1Released, "Managed M1 must release ownership on disappear")
        XCTAssertNil(bookmark.viewport.metrics,
                     "Active isVisibilityManaged mount disappearing must clear stale metrics")
        XCTAssertNil(bookmark.viewport.nativeMetrics,
                     "Active isVisibilityManaged mount disappearing must clear stale nativeMetrics")
        XCTAssertTrue(bookmark.viewport.frames.isEmpty,
                      "Active isVisibilityManaged mount disappearing must clear stale frames")
        XCTAssertNil(bookmark.viewport.frameContentHeight,
                     "Active isVisibilityManaged mount disappearing must clear stale frameContentHeight")

        // Late VoiceOver focus callback on released M1 (active[key] == nil) must be ignored.
        let sentinelPosition = CompanionReadingPosition(
            followsLatest: true,
            entryID: "message:sentinel",
            distanceFromEntry: 7,
            offset: 42,
            shownEntries: 300
        )
        bookmark.position = sentinelPosition
        m1FocusCallback(.revealed(normalizedOffset: 333))
        m1FocusCallback(.pausedInPlace(liveNormalizedOffset: 222))
        XCTAssertEqual(bookmark.position, sentinelPosition,
                       "onAccessibilityFocusInSettled must be ignored when mount no longer owns readingViewport")

        // 2c. Superseded `isVisibilityManaged == true` mount: late disappear after M2 claimed must NOT
        //     clear M2's geometry, and superseded M1's VoiceOver focus callback must not mutate M2's bookmark.
        let managedM1B = attachChild(
            NavigationStack {
                CompanionConversationView(store: store, agent: agent, isVisible: true)
            }.environment(\.scenePhase, .active)
        )
        let m1BReady = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && !bookmark.viewport.frames.isEmpty
                && CompanionReadingMountRegistry.active[viewportKey] != nil
        }
        XCTAssertTrue(m1BReady)
        let m1BToken = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])
        let m1BFocusCallback = try XCTUnwrap(findSettledHostController(in: managedM1B)?.onAccessibilityFocusInSettled)

        // Mount M2 while M1B is still attached so M2 supersedes M1B before M1B's `.onDisappear`.
        let managedM2 = attachChild(
            NavigationStack {
                CompanionConversationView(store: store, agent: agent, isVisible: true)
            }.environment(\.scenePhase, .active)
        )
        let m2Ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let active = CompanionReadingMountRegistry.active[viewportKey], active != m1BToken else {
                return false
            }
            return bookmark.viewport.hasInitialized
                && !bookmark.viewport.frames.isEmpty
                && (bookmark.viewport.metrics != nil || bookmark.viewport.nativeMetrics != nil)
        }
        XCTAssertTrue(m2Ready, "M2 must supersede M1B and populate fresh geometry")
        let m2Token = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])
        let m2PositionBeforeLateFocus = bookmark.position

        // Superseded M1B VoiceOver focus callback must be ignored while M2 owns the viewport.
        m1BFocusCallback(.revealed(normalizedOffset: 777))
        m1BFocusCallback(.pausedInPlace(liveNormalizedOffset: 555))
        XCTAssertEqual(bookmark.position, m2PositionBeforeLateFocus,
                       "Superseded mount's onAccessibilityFocusInSettled must not mutate M2's bookmark")

        // Late disappear of superseded M1B must NOT clear M2's geometry or release M2's ownership.
        detachChild(managedM1B)
        try await pump(window, cycles: 8)
        XCTAssertEqual(CompanionReadingMountRegistry.active[viewportKey], m2Token,
                       "Superseded M1B disappear must not release M2's ownership")
        XCTAssertFalse(bookmark.viewport.frames.isEmpty,
                       "Superseded M1B disappear must not clear M2's frames")
        XCTAssertTrue(bookmark.viewport.metrics != nil || bookmark.viewport.nativeMetrics != nil,
                      "Superseded M1B disappear must not clear M2's metrics")

        detachChild(managedM2)
        let m2Released = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return CompanionReadingMountRegistry.active[viewportKey] == nil
        }
        XCTAssertTrue(m2Released)
    }

    /// Regression (P2-1): A following-mode chat that disappears (e.g. covered by a pushed route or
    /// `.fullScreenCover`) and reappears without layout changes must republish `viewport.frames`,
    /// `viewport.frameContentHeight`, and `viewportVisibility` cleanly instead of staying empty/nil.
    func testFollowingModeReappearRepublishesFramesHeightAndVisibility() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 88_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        let bookmark = store.readingBookmark(for: target)
        bookmark.position.followsLatest = true
        let viewportKey = ObjectIdentifier(bookmark.viewport)

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }

        let initialReady = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard bookmark.viewport.hasInitialized,
                  !bookmark.viewport.frames.isEmpty,
                  bookmark.viewport.frameContentHeight != nil,
                  CompanionReadingMountRegistry.active[viewportKey] != nil,
                  let visibility = self.findSettledHostController(in: host)?.hostingController?.rootView.refs.viewportVisibility else {
                return false
            }
            return bookmark.viewport.frames.keys.contains(where: { visibility.isVisible($0) })
        }
        XCTAssertTrue(initialReady, "Following-mode chat must initialize with frames, content height, and visible entries")

        let visibility = try XCTUnwrap(findSettledHostController(in: host)?.hostingController?.rootView.refs.viewportVisibility)
        let initialFrameCount = bookmark.viewport.frames.count
        let initialHeight = try XCTUnwrap(bookmark.viewport.frameContentHeight)
        let initiallyVisibleIDs = bookmark.viewport.frames.keys.filter { visibility.isVisible($0) }
        XCTAssertFalse(initiallyVisibleIDs.isEmpty, "At least one entry must be marked visible before cover")

        // Present a full-screen cover over the chat (identical to `.fullScreenCover` such as Terminal)
        // so `CompanionConversationTranscript` keeps its `@State` `frameSink` while `.onDisappear` runs.
        let cover = UIViewController()
        cover.modalPresentationStyle = .fullScreen
        cover.view.backgroundColor = .systemBackground
        host.present(cover, animated: false)

        let disappeared = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return CompanionReadingMountRegistry.active[viewportKey] == nil
        }
        XCTAssertTrue(disappeared, "Presenting a full-screen cover must fire .onDisappear and release ownership")
        XCTAssertTrue(bookmark.viewport.frames.isEmpty, ".onDisappear must clear viewport.frames")
        XCTAssertNil(bookmark.viewport.frameContentHeight, ".onDisappear must clear viewport.frameContentHeight")
        XCTAssertTrue(initiallyVisibleIDs.allSatisfy { !visibility.isVisible($0) },
                      ".onDisappear must reset viewportVisibility")

        // Dismiss the cover with zero layout changes.
        cover.dismiss(animated: false)

        let reappeared = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return CompanionReadingMountRegistry.active[viewportKey] != nil
                && !bookmark.viewport.frames.isEmpty
                && bookmark.viewport.frameContentHeight != nil
                && bookmark.viewport.frames.keys.contains(where: { visibility.isVisible($0) })
        }
        XCTAssertTrue(reappeared,
                      "Following-mode reappear without layout changes must repopulate frames, content height, and viewportVisibility")
        XCTAssertEqual(bookmark.viewport.frames.count, initialFrameCount,
                       "Republished frame count must match the pre-disappear layout")
        XCTAssertEqual(try XCTUnwrap(bookmark.viewport.frameContentHeight), initialHeight, accuracy: 0.5,
                       "Republished frameContentHeight must match the pre-disappear layout")
    }

    /// Regression (P2-2): Overlapping cover dismiss where `M1.onAppear` runs BEFORE `M2.onDisappear`
    /// must mint a fresh monotonic token for `M1`, take over ownership cleanly (clearing `M2`'s stale
    /// geometry), bind `M1`'s `frameSink`, repopulate frames, and remain active owner after `M2.onDisappear`.
    /// Also verifies `CompanionReadingMountRegistry.claim(..., allowReappear: true)` is atomic on rejection.
    func testOverlappingCoverDismissReappearBeforeDisappearAndAtomicClaim() async throws {
        // Part 1: Unit contract — rejected `claim(..., allowReappear: true)` must leave `releasedTokenSet` untouched.
        do {
            let viewport = CompanionReadingViewport()
            let key = ObjectIdentifier(viewport)
            let t1 = CompanionReadingMountRegistry.makeToken()
            let t2 = CompanionReadingMountRegistry.makeToken()
            defer {
                CompanionReadingMountRegistry.release(viewport: viewport, mountToken: t1)
                CompanionReadingMountRegistry.release(viewport: viewport, mountToken: t2)
            }

            CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: t1)
            XCTAssertTrue(CompanionReadingMountRegistry.release(viewport: viewport, mountToken: t1))

            CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: t2)
            XCTAssertEqual(CompanionReadingMountRegistry.active[key], t2)

            // Rejected reappear claim for older token t1 while newer t2 owns viewport must have zero side effects.
            XCTAssertFalse(CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: t1, allowReappear: true),
                           "Older token must be rejected when a newer token owns the viewport")
            XCTAssertEqual(CompanionReadingMountRegistry.active[key], t2)

            // After t2 releases, a non-reappear claim for t1 must STILL fail because t1 stayed in `releasedTokenSet`.
            XCTAssertTrue(CompanionReadingMountRegistry.release(viewport: viewport, mountToken: t2))
            XCTAssertNil(CompanionReadingMountRegistry.active[key])
            XCTAssertFalse(CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: t1, allowReappear: false),
                           "Rejected allowReappear claim must not evict token from releasedTokenSet (atomic claim)")
            XCTAssertNil(CompanionReadingMountRegistry.active[key])
        }

        // Part 2: Hosted overlapping dismiss (`M1` disappears -> `M2` claims -> `M1.onAppear` BEFORE `M2.onDisappear`).
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 89_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        final class ManualAppearanceContainer: UIViewController {
            override var shouldAutomaticallyForwardAppearanceMethods: Bool { false }
        }

        let (window, previous) = try makeKeyWindow()
        let container = ManualAppearanceContainer()
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }

        func attachChild(_ view: some View) -> UIViewController {
            let child = UIHostingController(rootView: view)
            container.addChild(child)
            child.view.frame = container.view.bounds
            child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.view.addSubview(child.view)
            child.didMove(toParent: container)
            child.beginAppearanceTransition(true, animated: false)
            child.endAppearanceTransition()
            return child
        }

        let bookmark = store.readingBookmark(for: target)
        let viewportKey = ObjectIdentifier(bookmark.viewport)

        // 1. Mount M1 and wait for initial layout and ownership.
        let m1 = attachChild(
            NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active)
        )
        let m1Ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && !bookmark.viewport.frames.isEmpty
                && bookmark.viewport.frameContentHeight != nil
                && CompanionReadingMountRegistry.active[viewportKey] != nil
        }
        XCTAssertTrue(m1Ready, "M1 must initialize and claim the shared viewport")
        let m1InitialToken = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])
        let m1Sink = try XCTUnwrap(findSettledHostController(in: m1)?.hostingController?.rootView.frameSink)

        // 2. Disappear M1 (removing its view from the window fires `.onDisappear` while keeping
        //    the `UIHostingController` and SwiftUI `@State` alive, just like a full-screen cover).
        m1.beginAppearanceTransition(false, animated: false)
        m1.view.removeFromSuperview()
        m1.endAppearanceTransition()
        let m1Disappeared = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return CompanionReadingMountRegistry.active[viewportKey] == nil
        }
        XCTAssertTrue(m1Disappeared, "M1 must release ownership on disappear")

        // 3. Mount M2 sharing the same `readingViewport` (as in `CompanionReviewView` `.fullScreenCover`).
        let m2 = attachChild(
            NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active)
        )
        let m2Ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let active = CompanionReadingMountRegistry.active[viewportKey],
                  active.generation > m1InitialToken.generation else { return false }
            return bookmark.viewport.hasInitialized
                && !bookmark.viewport.frames.isEmpty
                && bookmark.viewport.frameContentHeight != nil
        }
        XCTAssertTrue(m2Ready, "M2 must claim the shared viewport with a newer generation token")
        let m2Token = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])
        XCTAssertGreaterThan(m2Token.generation, m1InitialToken.generation)

        // Plant a sentinel stale frame entry owned by M2 to prove M1's takeover clears M2's geometry.
        bookmark.viewport.frames["message:m2-stale-sentinel"] = 0...12

        // 4. Overlapping cover dismiss: re-add M1's view so M1.onAppear runs BEFORE M2.onDisappear.
        m1.beginAppearanceTransition(true, animated: false)
        m1.view.frame = container.view.bounds
        container.view.addSubview(m1.view)
        m1.endAppearanceTransition()

        let m1Reclaimed = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let active = CompanionReadingMountRegistry.active[viewportKey],
                  active.generation > m2Token.generation else { return false }
            return !bookmark.viewport.frames.isEmpty
                && bookmark.viewport.frameContentHeight != nil
        }
        XCTAssertTrue(m1Reclaimed, "Reappearing M1 must mint a newer token, take over from M2, and republish frames")
        let m1ReappearToken = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])
        XCTAssertGreaterThan(m1ReappearToken.generation, m2Token.generation)
        XCTAssertNil(bookmark.viewport.frames["message:m2-stale-sentinel"],
                     "M1 takeover must clear M2's stale geometry before republishing M1's frames")
        XCTAssertTrue(CompanionReadingMountRegistry.canSinkWrite(m1Sink, to: bookmark.viewport),
                      "M1's frameSink must be bound as the active sink after takeover")

        // 5. Late M2.onDisappear runs after M1 has already taken over.
        m2.beginAppearanceTransition(false, animated: false)
        m2.endAppearanceTransition()
        m2.willMove(toParent: nil)
        m2.view.removeFromSuperview()
        m2.removeFromParent()
        try await pump(window, cycles: 10)

        XCTAssertEqual(CompanionReadingMountRegistry.active[viewportKey], m1ReappearToken,
                       "Late M2.onDisappear must not release M1's ownership")
        XCTAssertFalse(bookmark.viewport.frames.isEmpty,
                       "Late M2.onDisappear must not clear M1's republished frames")
        XCTAssertNotNil(bookmark.viewport.frameContentHeight,
                        "Late M2.onDisappear must not clear M1's republished frameContentHeight")
        XCTAssertTrue(CompanionReadingMountRegistry.canSinkWrite(m1Sink, to: bookmark.viewport),
                      "M1's frameSink must remain bound after late M2.onDisappear")

        // Clean up M1.
        m1.beginAppearanceTransition(false, animated: false)
        m1.endAppearanceTransition()
        m1.willMove(toParent: nil)
        m1.view.removeFromSuperview()
        m1.removeFromParent()
        let m1FinalReleased = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return CompanionReadingMountRegistry.active[viewportKey] == nil
        }
        XCTAssertTrue(m1FinalReleased)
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

/// A direct hosting root exposes SwiftUI's AX nodes to hosted XCTest without the
/// automation-only UIScrollView adapter. Uses the production split, rows, layout and tail AX modifier.
private struct AccessibilityTranscriptRootHarness: View {
    let store: CompanionStore
    let target: CompanionTarget
    @State private var settledCache = CompanionTranscriptSectionCache(collectsScopeMetadata: true)
    @State private var tailCache = CompanionTranscriptSectionCache(collectsScopeMetadata: false)
    @State private var frameSink = CompanionLayoutFrameSink()
    @State private var invalidator = CompanionSettledLayoutInvalidator()
    @State private var visibility = CompanionTranscriptViewportVisibility()
    @State private var liveSnapshots = CompanionTranscriptLiveSnapshots()
    @State private var relay: CompanionOpenURLRelay

    init(store: CompanionStore, target: CompanionTarget) {
        self.store = store
        self.target = target
        _relay = State(initialValue: CompanionOpenURLRelay(scope: .init(
            storeIdentity: ObjectIdentifier(store), target: target, archiveSessionID: nil, isArchive: false)))
    }

    var body: some View {
        let _ = store.drafts[target]
        let rows = CompanionTimelineFolding.rows(for: store.conversation(for: target).items)
        let entries = CompanionTimelineWindow(rows: rows, limit: 50).entries
        let split = CompanionTranscriptSplit.split(entries)
        let state = CompanionTranscriptEntryState(
            canRetry: false, canRemoveQueued: false, canRespond: false, persistentApprovals: false,
            hostName: nil, richContentAvailable: false, richContentUnavailableMessage: "", recoveryIsVisible: false)
        let settledRevision = settledCache.update(entries: split.settled, removesLeadingTopPadding: true,
            hintRowID: nil, queuePositions: [:], target: target, entryCapabilities: [], entryState: state)
        let tailRevision = tailCache.update(entries: split.tail, removesLeadingTopPadding: false,
            hintRowID: nil, queuePositions: [:], target: target, entryCapabilities: [], entryState: state)
        CompanionTranscriptRootLayout(topPadding: 0, sink: frameSink, settledHeightVersion: 0) {
            Text("History").accessibilityElement(children: .contain).accessibilitySortPriority(3)
                .layoutValue(key: CompanionTranscriptPartKey.self, value: .header)
            CompanionSettledHostBridge(
                revision: settledRevision, cache: settledCache, store: store,
                expansion: store.transcriptExpansion(for: target), frameSink: frameSink,
                invalidator: invalidator, viewportVisibility: visibility,
                onChildHeightChanged: {}, onAccessibilityFocusInSettled: { _ in })
                .accessibilityElement(children: .contain).accessibilitySortPriority(2)
                .layoutValue(key: CompanionTranscriptPartKey.self, value: .settled)
            CompanionTranscriptTailSection(
                revision: tailRevision, cache: tailCache, store: store,
                expansion: store.transcriptExpansion(for: target), liveSnapshots: liveSnapshots,
                frameSink: frameSink, viewportVisibility: visibility)
                .equatable()
                .modifier(CompanionTranscriptTailAccessibilityOrder())
                .accessibilitySortPriority(1)
                .layoutValue(key: CompanionTranscriptPartKey.self, value: .tail)
            Color.clear.frame(height: 0).accessibilityElement(children: .contain)
                .accessibilitySortPriority(0)
                .layoutValue(key: CompanionTranscriptPartKey.self, value: .endSpacer)
        }
        .accessibilityElement(children: .contain)
        .environment(\.companionOpenURLRelay, relay)
        .environment(\.scenePhase, .active)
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
            onAccessibilityFocusInSettled: { _ in }
        )
        .environment(\.companionPerformanceCounter, driver.performanceCounter)
        .environment(\.legibilityWeight, driver.legibilityWeight)
    }
}

@MainActor private final class SettledHostMockService: CompanionService {
    nonisolated deinit {}
    let preview = CompanionPreviewService()
    var confirmedPaths: [String] = []
    var htmlBody: String = "<h1>Preview</h1>"
    var htmlContentFetchCount = 0
    var sentTexts: [String] = []
    var customHistoryItems: [CompanionTimelineItem]? = nil
    var customHistorySessionID: String = "custom-history"

    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        if let customHistoryItems {
            return CompanionHistory(items: customHistoryItems, sessionID: customHistorySessionID)
        }
        return try await preview.history(for: target)
    }
    func statFiles(_ paths: [String], target: CompanionTarget) async throws -> Set<String> {
        Set(paths.filter { path in confirmedPaths.contains(where: { $0.utf8.elementsEqual(path.utf8) }) })
    }
    func resolveLink(_ href: String, target: CompanionTarget) async throws -> CompanionLinkTarget {
        let size = href.hasSuffix(".html") ? htmlBody.utf8.count : 42
        return .file(path: href, name: href, kind: "text", size: size)
    }
    func content(_ reference: CompanionContentReference, target: CompanionTarget) async throws -> CompanionContent {
        try await content(reference, target: target, maximumBytes: CompanionContent.maximumPreviewBytes)
    }
    func content(_ reference: CompanionContentReference, target: CompanionTarget, maximumBytes: Int) async throws -> CompanionContent {
        if reference.label.hasSuffix(".html") {
            htmlContentFetchCount += 1
            return CompanionContent(kind: "text", name: reference.label, mimeType: "text/html", size: htmlBody.utf8.count, text: htmlBody)
        }
        return try await preview.content(reference, target: target, maximumBytes: maximumBytes)
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt {
        sentTexts.append(request.text)
        return try await preview.send(request)
    }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws { try await preview.cancel(target, clientCommandID: clientCommandID) }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {
        try await preview.respond(to: approvalID, optionID: optionID, target: target, clientCommandID: clientCommandID)
    }
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { try await preview.spawn(request) }
    func reconnect(hostID: String) async {}
}

@MainActor private final class GatedContentMockService: CompanionService {
    nonisolated deinit {}
    let preview = CompanionPreviewService()
    private var continuations: [CheckedContinuation<CompanionContent, Error>] = []
    var pendingCount: Int { continuations.count }

    func resumeFirstWithError() {
        guard !continuations.isEmpty else { return }
        let first = continuations.removeFirst()
        first.resume(throwing: CancellationError())
    }

    func resumeRemainingWithSuccess() {
        let all = continuations
        continuations.removeAll()
        for cont in all {
            cont.resume(returning: CompanionContent(kind: "text", name: "report.txt", mimeType: "text/plain", size: 42, bytes: nil, text: "hello"))
        }
    }

    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory { try await preview.history(for: target) }
    func statFiles(_ paths: [String], target: CompanionTarget) async throws -> Set<String> { Set(paths) }
    func resolveLink(_ href: String, target: CompanionTarget) async throws -> CompanionLinkTarget { .file(path: href, name: href, kind: "text", size: 42) }
    func content(_ reference: CompanionContentReference, target: CompanionTarget) async throws -> CompanionContent {
        try await content(reference, target: target, maximumBytes: CompanionContent.maximumPreviewBytes)
    }
    func content(_ reference: CompanionContentReference, target: CompanionTarget, maximumBytes: Int) async throws -> CompanionContent {
        try await withCheckedThrowingContinuation { continuation in
            continuations.append(continuation)
        }
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { try await preview.send(request) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws { try await preview.cancel(target, clientCommandID: clientCommandID) }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {
        try await preview.respond(to: approvalID, optionID: optionID, target: target, clientCommandID: clientCommandID)
    }
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { try await preview.spawn(request) }
    func reconnect(hostID: String) async {}
}

@MainActor private final class NativeTopArchiveHeaderMockService: CompanionService {
    nonisolated deinit {}
    let preview = CompanionPreviewService(showsReadingScenario: true)
    var hasEarlierMessages = false

    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        var history = try await preview.history(for: target)
        history.hasEarlierMessages = hasEarlierMessages
        return history
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { try await preview.send(request) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws { try await preview.cancel(target, clientCommandID: clientCommandID) }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {
        try await preview.respond(to: approvalID, optionID: optionID, target: target, clientCommandID: clientCommandID)
    }
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { try await preview.spawn(request) }
    func reconnect(hostID: String) async {}
}
