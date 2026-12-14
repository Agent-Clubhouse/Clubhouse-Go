import Testing
import SwiftUI
import UIKit
@testable import ClubhouseGo

/// Real hosted views, long preview histories, and separately rendered store events. Bounds count work, not time.
@MainActor @Suite(.serialized) struct CompanionHiddenConversationTests {
    enum Hidden: String, CaseIterable { case tab, desktop }
    @Observable final class Navigation {
        var tab = 0
        var desktop = 0
    }
    private struct Fixture: View {
        let store: CompanionStore
        let agents: [CompanionAgent]
        @Bindable var navigation: Navigation
        var body: some View {
            TabView(selection: $navigation.tab) {
                Tab("Dispatcher", systemImage: "sparkles", value: 0) {
                    NavigationStack {
                        ZStack {
                            ForEach(Array(agents.enumerated()), id: \.element.id) { index, agent in
                                let visible = navigation.tab == 0 && navigation.desktop == index
                                CompanionConversationView(store: store, agent: agent, showsActions: visible, isVisible: visible)
                                    .opacity(visible ? 1 : 0).allowsHitTesting(visible).accessibilityHidden(!visible)
                            }
                        }
                    }
                }
                Tab("Home", systemImage: "house", value: 1) { Text("Home") }
            }
        }
    }
    private struct PrefixTrimHost: View {
        @Bindable var navigation: Navigation
        var onSample: @MainActor (CompanionReadingPrefixTrimFixture.Sample) -> Void
        var body: some View {
            CompanionReadingPrefixTrimFixture(runRequest: navigation.tab, onSample: onSample)
        }
    }

    /// A same-session reload grows a measured preceding message, requiring a nonzero restore on the
    /// open normal window; a real tail event then trims its prefix between the first pin and delivery.
    /// Bookmark-first remounts deliberately no longer expose that trimming route (#582).
    /// Public geometry must still match the saved semantic entry after final arrival.
    @Test func prefixTrimDuringPinnedRestorePreservesTheReadingEntry() async throws {
        var observed: CompanionReadingPrefixTrimFixture.Sample?
        let navigation = Navigation()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: PrefixTrimHost(navigation: navigation) { observed = $0 })
        window.makeKeyAndVisible()
        defer {
            CompanionReadingRestoreProbe.deliver = nil
            window.isHidden = true
            window.rootViewController = nil
        }
        let clock = ContinuousClock()
        func waitUntil(_ condition: () -> Bool) async throws {
            let start = clock.now
            while !condition(), start.duration(to: clock.now) < .seconds(5) {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await waitUntil { observed?.phase == "ready" && observed?.offset != nil && transcript(in: window) != nil }
        let scroll = try #require(transcript(in: window))
        // The same public native-scroll preparation as the existing hidden-conversation tests.
        scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: false)
        try await settle(window)
        scroll.setContentOffset(CGPoint(x: 0, y: 1_200), animated: false)
        try await settle(window)
        try await waitUntil { observed?.followsLatest == false && observed?.entryID != nil }
        let before = try #require(observed)
        try #require(!before.followsLatest && before.entryID != nil, "The real native scroll must first capture a paused bookmark")
        navigation.tab += 1
        try await waitUntil { observed?.phase == "H1-not-exercised" || observed?.outcome == "arrived" }
        let result = try #require(observed)
        try #require(result.phase != "H1-not-exercised", "H1 not exercised: the real geometry gate missed its bound")
        try #require(result.outcome == "arrived", "Only completed product arrival can classify this fixture")
        let shift = try #require(result.shift)
        let miss = try #require(result.miss)
        let pin = try #require(result.pinnedOffset)
        let reloadShift = try #require(result.reloadShift)
        let beforeOffset = try #require(result.beforeOffset)
        let beforeLower = try #require(result.beforeLowerBound)
        let afterOffset = try #require(result.offset)
        let afterLower = try #require(result.entryLowerBound)
        #expect(result.attempts <= 10)
        #expect((result.gateElapsed ?? .infinity) < 1)
        #expect(abs(shift) > 8, "The fixture needs a trim large enough to exercise the unchanged six-point contract")
        #expect(abs(reloadShift) > 1, "The real reload must move the bookmarked entry before the first pin")
        #expect(abs(pin - (beforeOffset + reloadShift)) <= 2,
                "The first pin includes only the measured reload displacement, before the tail trim")
        #expect(abs(miss) <= 2, "The restored target must follow the saved entry across a prefix shift")
        print("READING569_REGRESSION \(result.description) beforeOffset=\(beforeOffset) beforeLower=\(beforeLower)")
        #expect(abs((afterLower - afterOffset) - (beforeLower - beforeOffset)) <= 6,
                "A prefix trim during restoration must preserve the reading entry within six points")
    }
    @MainActor private final class Counts {
        var bodies: [CompanionTarget: Int] = [:]
        var timelines: [CompanionTarget: Int] = [:]
        func record(_ kind: CompanionConversationBuildProbe.Kind, _ target: CompanionTarget) {
            switch kind {
            case .body: bodies[target, default: 0] += 1
            case .timeline: timelines[target, default: 0] += 1
            }
        }
        func reset() { bodies = [:]; timelines = [:] }
    }
    private func settle(_ window: UIWindow) async throws {
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        window.layoutIfNeeded()
    }

    private func transcript(in view: UIView, requireVisible: Bool = true) -> UIScrollView? {
        if requireVisible && (view.isHidden || view.alpha == 0) { return nil }
        if let scroll = view as? UIScrollView, !(scroll is UITextView), scroll.bounds.width > 300,
           scroll.contentSize.height > scroll.bounds.height { return scroll }
        return view.subviews.lazy.compactMap { transcript(in: $0, requireVisible: requireVisible) }.first
    }

    private func touchObserver(in view: UIView, requireVisible: Bool = true) -> CompanionReadingTouchObserver.Anchor? {
        if requireVisible && (view.isHidden || view.alpha == 0) { return nil }
        if let anchor = view as? CompanionReadingTouchObserver.Anchor { return anchor }
        return view.subviews.lazy.compactMap { touchObserver(in: $0, requireVisible: requireVisible) }.first
    }

    private func probeTranscript(for anchor: CompanionReadingTouchObserver.Anchor?, in window: UIWindow) -> UIScrollView? {
        window.layoutIfNeeded()
        return transcript(in: window)
            ?? anchor?.superview.flatMap { transcript(in: $0, requireVisible: false) }
            ?? transcript(in: window, requireVisible: false)
    }

    /// #1208: if the restore probe fires before a switched tab's container finishes toggling visibility,
    /// `probeTranscript` still resolves the remounted transcript scroll view instead of returning nil.
    @Test func transcriptLookupFindsScrollViewInsideTransitioningHiddenContainer() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 800, height: 1000)
        let container = UIView(frame: window.bounds)
        container.isHidden = true
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 800, height: 900))
        scroll.contentSize = CGSize(width: 800, height: 1_400)
        let anchor = CompanionReadingTouchObserver.Anchor()
        container.addSubview(anchor)
        container.addSubview(scroll)
        window.addSubview(container)
        #expect(transcript(in: window, requireVisible: true) == nil)
        #expect(probeTranscript(for: anchor, in: window) === scroll)
    }

    @Test(arguments: Hidden.allCases) func hiddenStreamsDoNoTimelineWork(hidden: Hidden) async throws {
        try await exercise(hidden: hidden, dropFirstRestore: false)
    }
    @Test func lostRestoreCommandRecoversWhileStreaming() async throws {
        try await exercise(hidden: .tab, dropFirstRestore: true)
    }
    @Test func touchDuringRetryWindowKeepsTheUsersPosition() async throws {
        try await exercise(hidden: .tab, dropFirstRestore: true, touchDuringRestore: true)
    }
    @Test func timeoutPreservesBookmarkAndTheNextMountRetriesIt() async throws {
        try await exercise(hidden: .tab, dropFirstRestore: true, timeoutRestore: true)
    }
    private func exercise(hidden: Hidden, dropFirstRestore: Bool, touchDuringRestore: Bool = false, timeoutRestore: Bool = false) async throws {
        let service = CompanionPreviewService(showsLongReply: true, showsDispatcher: true, showsMultipleDispatchers: true)
        let store = CompanionStore(service: service)
        var events = service.events().makeAsyncIterator()
        store.apply(try #require(await events.next()))
        let agents = store.hosts.compactMap(\.dispatcher?.liveAgent)
        #expect(agents.count == 2)
        for agent in agents { await store.load(agent.id) }
        let target = agents[0].id
        #expect(store.conversation(for: target).items.reduce(0) { count, item in
            if case .message(let message) = item { count + message.text.count } else { count }
        } > 50_000)
        store.drafts[target] = "Draft for this desktop"
        let navigation = Navigation()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 800, height: 1000)
        window.rootViewController = UIHostingController(rootView: Fixture(store: store, agents: agents, navigation: navigation))
        window.makeKeyAndVisible()
        let counts = Counts()
        CompanionConversationBuildProbe.record = { counts.record($0, $1) }
        defer { CompanionConversationBuildProbe.record = nil; window.isHidden = true; window.rootViewController = nil }
        try await settle(window)
        try await settle(window)

        // Prove the counter sees real rendering, but do not require a full visible rebuild per chunk: the active
        // chat may legitimately update just a row as its separate streaming optimizations evolve.
        #expect(counts.timelines[target, default: 0] > 0)
        counts.reset()
        let visibleEvents = 5
        for _ in 0..<visibleEvents {
            store.apply(.textDelta(target, messageID: "dispatcher-long-reply", text: " visible", sequence: nil))
            try await settle(window)
        }
        let visibleBodies = counts.bodies[target, default: 0]
        let visibleTimelines = counts.timelines[target, default: 0]

        // Move through the top first, which stops follow-latest just like the status-bar gesture. Then preserve an
        // arbitrary reading offset, not just a latest/top flag, through hidden events and a newly mounted scroll view.
        weak var originalObserver = try #require(touchObserver(in: window))
        let recognizer = try #require(window.gestureRecognizers?.first { String(describing: type(of: $0)).contains("ReadingOpeningTouch") })
        #expect(!recognizer.cancelsTouchesInView)
        #expect(!recognizer.delaysTouchesBegan)
        #expect(!recognizer.delaysTouchesEnded)
        let before = try #require(transcript(in: window))
        before.setContentOffset(CGPoint(x: 0, y: -before.adjustedContentInset.top), animated: false)
        try await settle(window)
        before.setContentOffset(CGPoint(x: 0, y: 1200), animated: false)
        try await settle(window)
        let readingOffset = before.contentOffset.y + before.adjustedContentInset.top
        let bookmark = store.readingBookmark(for: target)
        let entryID = try #require(bookmark.position.entryID, "The shared reading bookmark captures an entry")
        let beforeEntryFrame = try #require(bookmark.viewport.frames[entryID])
        let readingEntryOffset = readingOffset - beforeEntryFrame.lowerBound
        #expect(!bookmark.position.followsLatest)

        switch hidden { case .tab: navigation.tab = 1; case .desktop: navigation.desktop = 1 }
        try await settle(window)
        counts.reset()
        let streamedEvents = 20
        for _ in 0..<streamedEvents {
            store.apply(.textDelta(target, messageID: "dispatcher-long-reply", text: " hidden", sequence: nil))
            try await settle(window)
        }
        let hiddenBodies = counts.bodies[target, default: 0]
        let hiddenTimelines = counts.timelines[target, default: 0]
        print("HIDDEN_STREAM_MEASUREMENT case=\(hidden.rawValue) visibleEvents=\(visibleEvents) visibleBody=\(visibleBodies) visibleTimeline=\(visibleTimelines) hiddenEvents=\(streamedEvents) hiddenBody=\(hiddenBodies) hiddenTimeline=\(hiddenTimelines)")
        #expect(bookmark.position.entryID == entryID, "Unmounting retains the shared entry bookmark")
        #expect(bookmark.viewport.metrics == nil, "Unmounting clears mounted geometry, not the bookmark")
        #expect(originalObserver?.window == nil, "The touch observer detaches on unmount")
        #expect(hiddenTimelines == 0, "Hidden conversations must do zero timeline builds for 20 streamed events")
        #expect(store.drafts[target] == "Draft for this desktop")

        func diagnostic(_ stage: String) {
            let view = bookmark.viewport
            let offset = view.metrics?.normalizedOffset ?? -1
            print("HIDDEN_RESTORE_DIAGNOSTIC case=\(hidden.rawValue) stage=\(stage) geometryOffset=\(offset) saved=\(bookmark.position.offset) follows=\(bookmark.position.followsLatest) entryPresent=\(bookmark.position.entryID.map { view.frames[$0] != nil } ?? false) frames=\(view.frames.count) initialized=\(view.hasInitialized) restoring=\(view.isRestoring) ready=\(view.acceptsGeometry(historyRevision: store.conversation(for: target).historyRevision, isLoaded: store.conversation(for: target).isLoaded)) restoreOffset=\(view.restoreOffset ?? -1)")
        }
        diagnostic("hidden")
        let clock = ContinuousClock()
        let started = clock.now
        var requests: [Double] = []
        if dropFirstRestore {
            CompanionReadingRestoreProbe.deliver = { _, attempt, offset, phaseChanged in
                requests.append(offset)
                if attempt == 1 {
                    phaseChanged(.animating)
                    phaseChanged(.idle)
                    #expect(bookmark.viewport.restoration?.outcome == nil, "Non-user phases cannot cancel initial delivery")
                    #expect(bookmark.viewport.isRestoring)
                    #expect(abs(bookmark.position.offset - readingOffset) <= 2, "Non-user phases cannot save the bottom before arrival")
                    if touchDuringRestore {
                        // Commit the newly selected tab's layout pass before locating the remounted observer and scroll view (#1208).
                        window.layoutIfNeeded()
                        // Invoke the installed passive recognizer's public touch-down path,
                        // then model the drag's offset. No private UIKit touch construction.
                        let anchor = self.touchObserver(in: window) ?? self.touchObserver(in: window, requireVisible: false)
                        #expect(anchor != nil)
                        anchor?.touchBegan(at: CGPoint(x: -10, y: -10))
                        #expect(bookmark.viewport.restoration?.outcome == nil, "A touch outside the transcript must not cancel")
                        anchor?.touchBegan(at: CGPoint(x: 10, y: 10))
                        let scroll = self.probeTranscript(for: anchor, in: window)
                        #expect(scroll != nil)
                        scroll?.setContentOffset(CGPoint(x: 0, y: 2_400 - (scroll?.adjustedContentInset.top ?? 0)), animated: false)
                    }
                    store.apply(.textDelta(target, messageID: "dispatcher-long-reply", text: " during restore", sequence: nil))
                    return false
                }
                return !timeoutRestore
            }
        }
        defer { CompanionReadingRestoreProbe.deliver = nil }
        navigation.tab = 0; navigation.desktop = 0
        var firstReadyMs: Double?
        var loggedEarlyState = false
        func restorationReady() -> Bool {
            let viewport = bookmark.viewport
            return viewport.acceptsGeometry(historyRevision: store.conversation(for: target).historyRevision,
                                            isLoaded: store.conversation(for: target).isLoaded)
                && !viewport.isRestoring
        }
        func elapsedMs() -> Double {
            let duration = started.duration(to: clock.now).components
            return Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15
        }
        // Wait for completion, never for the expected offset: a completed restore to the
        // wrong place must still fail the original two-point assertion below. Bound the wait
        // above the product's pre-layout + delivery budgets so a slow runner is not cut off mid-restore (#1208).
        let waitCeilingSeconds = CompanionReadingRestoration.maximumLayoutWait + CompanionReadingRestoration.maximumDuration + 1
        while elapsedMs() < waitCeilingSeconds * 1_000 {
            window.layoutIfNeeded()
            if restorationReady(), firstReadyMs == nil { firstReadyMs = elapsedMs() }
            if elapsedMs() >= 200 {
                if !loggedEarlyState { diagnostic("200ms"); loggedEarlyState = true }
                if restorationReady() { break }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let ready = restorationReady()
        print("HIDDEN_RESTORE_TIMING case=\(hidden.rawValue) firstObservedReadyMs=\(firstReadyMs ?? -1) observedCompletionMs=\(elapsedMs()) ready=\(ready)")
        diagnostic(ready ? "completed" : "timeout")
        #expect(ready, "Restoration must complete within \(Int(waitCeilingSeconds)) seconds; see HIDDEN_RESTORE_DIAGNOSTIC and HIDDEN_RESTORE_TIMING")
        if timeoutRestore {
            #expect(bookmark.viewport.restoration?.outcome == .exhausted)
            #expect(!bookmark.viewport.isRestoring)
            #expect(bookmark.viewport.preserveBookmarkUntilUserAction)
            #expect(abs(bookmark.position.offset - readingOffset) <= 2, "Timeout must preserve the reading bookmark, never the bottom")
            #expect(!bookmark.position.followsLatest)
            navigation.tab = 1
            try await settle(window)
            CompanionReadingRestoreProbe.deliver = nil
            navigation.tab = 0
            let retryStarted = clock.now
            while !restorationReady(), retryStarted.duration(to: clock.now) < .seconds(waitCeilingSeconds) {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(restorationReady(), "A later mount retries the preserved bookmark")
        }
        let restored = try #require(transcript(in: window))
        let restoredOffset = restored.contentOffset.y + restored.adjustedContentInset.top
        print("HIDDEN_SCROLL_MEASUREMENT case=\(hidden.rawValue) before=\(readingOffset) restored=\(restoredOffset)")
        if touchDuringRestore {
            #expect(abs(restoredOffset - 2_400) <= 2, "Touch-down cancels restoration before the user's drag offset")
            #expect(requests.count == 1, "No late retry may overwrite the user")
            #expect(bookmark.viewport.restoration?.outcome == .touch)
        } else {
            // #582 deliberately starts the reopened window at the canonical bookmark, so the omitted
            // prefix changes its content-coordinate origin. Compare the same measured entry, not raw offsets.
            let restoredEntryFrame = try #require(bookmark.viewport.frames[entryID],
                "The original bookmarked entry must remain realised after restoration")
            let restoredEntryOffset = restoredOffset - restoredEntryFrame.lowerBound
            let visibleHeight = restored.bounds.height - restored.adjustedContentInset.top - restored.adjustedContentInset.bottom
            #expect(restoredEntryFrame.upperBound > restoredOffset + CompanionReadingPosition.minimumVisibleExtent
                && restoredEntryFrame.lowerBound < restoredOffset + visibleHeight,
                "The original bookmarked entry must still intersect the visible transcript")
            print("HIDDEN_ENTRY_MEASUREMENT case=\(hidden.rawValue) dropFirst=\(dropFirstRestore) timeout=\(timeoutRestore) entry=\(entryID) beforeOffset=\(readingOffset) beforeLower=\(beforeEntryFrame.lowerBound) restoredOffset=\(restoredOffset) restoredLower=\(restoredEntryFrame.lowerBound) rawShift=\(restoredOffset - readingOffset) relativeDelta=\(restoredEntryOffset - readingEntryOffset)")
            #expect(abs(restoredEntryOffset - readingEntryOffset) <= 2,
                "The reading offset relative to the same entry survives unmounting within two points")
        }
        if dropFirstRestore && !touchDuringRestore && !timeoutRestore {
            #expect(requests.count >= 2, "Dropping the first command requires another delivery")
            #expect(requests.count <= CompanionReadingRestoration.maximumAttempts)
            #expect(requests.allSatisfy { $0 == requests.first }, "Streaming must not move the frozen restore target")
        }
        #expect(counts.timelines[target, default: 0] >= 1, "Becoming visible remounts current history")
        counts.reset()
        store.apply(.textDelta(target, messageID: "dispatcher-long-reply", text: " resumed", sequence: nil))
        try await settle(window)
        #expect(store.conversation(for: target).items.contains { item in
            if case .message(let message) = item { message.text.hasSuffix(String(repeating: " hidden", count: streamedEvents) + (dropFirstRestore ? " during restore" : "") + " resumed") } else { false }
        })
    }
}
