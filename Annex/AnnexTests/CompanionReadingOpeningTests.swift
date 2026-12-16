import Testing
import SwiftUI
import UIKit
@testable import ClubhouseGo

/// Actual SwiftUI State identity and first-body inputs, independently of final pixel restoration.
@MainActor @Suite(.serialized) struct CompanionReadingOpeningTests {
    @Observable final class Navigation {
        nonisolated deinit {}
        var visible = true
        var selected = 0
        var revision = 0
        /// A real input of the Equatable conversation view (#975): changing it re-evaluates that view's body
        /// without remounting it, now that streamed chunks no longer do (#926).
        var parentInput = 0
        var jump: CompanionDecisionChatJump?
    }
    private struct Host: View {
        let store: CompanionStore
        let agents: [CompanionAgent]
        @Bindable var navigation: Navigation
        private var chat: CompanionConversationView {
            var agent = agents[navigation.selected]
            if navigation.parentInput > 0 { agent.subtitle = "Parent input \(navigation.parentInput)" }
            var view = CompanionConversationView(store: store, agent: agent, isVisible: navigation.visible)
            view.debugReadingJump = navigation.jump
            return view
        }
        var body: some View {
            NavigationStack {
                VStack(spacing: 0) {
                    // Deliberately reuse this parent identity when selected changes; the transcript must key itself.
                    chat
                    Text("Parent revision \(navigation.revision)").font(.caption)
                }
            }
        }
    }
    @MainActor private struct Fixture {
        let store: CompanionStore
        let agents: [CompanionAgent]
        let navigation: Navigation
        let window: UIWindow
        init() async throws {
            let service = CompanionPreviewService(showsReadingScenario: true)
            store = CompanionStore(service: service)
            var events = service.events().makeAsyncIterator()
            store.apply(try #require(await events.next()))
            agents = Array(store.hosts.flatMap(\.allAgents).filter { !$0.isDispatcher }.prefix(2))
            #expect(agents.count == 2)
            for agent in agents { await store.load(agent.id) }
            navigation = Navigation()
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 800, height: 1000)
        }
        func mount() {
            window.rootViewController = UIHostingController(rootView: Host(store: store, agents: agents, navigation: navigation))
            window.makeKeyAndVisible()
        }
        func close() {
            CompanionReadingOpeningProbe.record = nil
            CompanionReadingOpeningProbe.didComputeSeed = nil
            CompanionConversationBuildProbe.record = nil
            CompanionReadingRestoreProbe.deliver = nil
            window.isHidden = true
            window.rootViewController = nil
        }
        func pause(_ index: Int = 0, distance: Double = 0, entryID: String = "message:reading-90") {
            let bookmark = store.readingBookmark(for: agents[index].id)
            bookmark.position = .init(followsLatest: false, entryID: entryID, distanceFromEntry: distance,
                                      offset: 0, shownEntries: 300)
            bookmark.hasMounted = true
        }
        /// The reading scenario ends with a streaming helper reply. Since #959 its parsed snapshot is published by the
        /// off-main worker after arrival; that layout change below the anchor re-saves the unchanged bookmark. Save-count
        /// contracts about handoff and idle finish the reply first, so they observe only the saves they specify.
        func finishStreamingTail(_ index: Int = 0) {
            let target = agents[index].id
            store.apply(.upsert(target, .message(.init(id: "reading-helper", role: .assistant,
                text: "Preview helper streamed update.", subagentID: "preview-helper")), sequence: nil))
            #expect(!store.conversation(for: target).items.contains {
                if case .message(let message) = $0 { return message.isStreaming }
                return false
            }, "No streaming row may publish a deferred render receipt during the measured opening")
        }
        /// Checks from main-queue callbacks (shared with the XCTest condition waits, #975) instead of 20 ms
        /// `Task.sleep` resumes. The 5 s hosted miss on run 48508309764 has no known cause yet (the old loop also
        /// checked after its last sleep), so each wait prints when it ended, how many checks ran and the longest gap
        /// between them, to separate check pacing from product state on the next hosted failure.
        func wait(line: Int = #line, detail: () -> String = { "" }, _ condition: () -> Bool) async throws {
            let started = ContinuousClock.now
            let pace = ReadingWaitPace(started)
            window.layoutIfNeeded()
            var outcome = MainQueueConditionPoll.Outcome.met
            if !condition() {
                outcome = await withoutActuallyEscaping(condition) { condition in
                    await MainQueueConditionPoll.run(timeout: 5) {
                        pace.check()
                        window.layoutIfNeeded()
                        return condition()
                    }
                }
            }
            let ms = { (duration: Duration) in Int(duration / .milliseconds(1)) }
            print("READING_WAIT line=\(line) outcome=\(outcome) afterMS=\(ms(ContinuousClock.now - started)) checks=\(pace.checks) maxGapMS=\(ms(pace.maximumGap)) \(detail())")
            #expect(outcome == .met, "A bounded mount/restore wait must fail if the product does not reach its state")
        }
        func settle() async throws {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            window.layoutIfNeeded()
        }
    }

    @Test func aDroppedReadingScrollStopsHoldingWithinItsBound() async throws {
        let f = try await Fixture()
        defer { f.navigation.jump = nil; f.close() }
        f.finishStreamingTail()
        let target = f.agents[0].id
        let viewport = f.store.readingBookmark(for: target).viewport
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        CompanionReadingOpeningProbe.record = { samples.append($0) }
        f.mount()
        try await f.wait { samples.contains { $0.phase == .geometry } }
        f.navigation.jump = CompanionDecisionChatJump(itemID: "message:reading-160")
        try await f.wait { viewport.restoration?.outcome == .arrived && !viewport.isRestoring }
        var dropped = 0
        CompanionReadingRestoreProbe.deliver = { _, _, _, _ in dropped += 1; return false }
        // A taller row above the reading position asks the preference path for a new offset.
        f.store.apply(.upsert(target, .message(.init(id: "reading-159", role: .assistant,
            text: String(repeating: "A later, longer paragraph.\n\n", count: 6))), sequence: nil))
        try await f.wait { dropped > 0 }
        #expect(viewport.isRestoring, "Waiting for the scroll that was dropped")
        try await f.wait { !viewport.isRestoring }
    }

    @Test func nativeTopRepairSynchronizesTheRequestedBookmarkPosition() async throws {
        let f = try await Fixture()
        defer { f.close() }
        f.pause(distance: 40)
        let target = f.agents[0].id
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        CompanionReadingOpeningProbe.record = { if $0.target == target { samples.append($0) } }
        f.mount()
        let viewport = f.store.readingBookmark(for: target).viewport
        try await f.wait { viewport.restoration?.outcome == .arrived && !viewport.isRestoring }
        let scroll = try #require(transcript(f.window))
        let before = try #require(samples.last { $0.phase == .geometry })
        let requestedBefore = try #require(before.pointY)
        let nativeBefore = scroll.contentOffset.y + scroll.adjustedContentInset.top
        #expect(nativeBefore > 1)
        #expect(abs(requestedBefore - nativeBefore) <= 1)
        #expect(!before.positionedByUser, "Exercise an explicit bookmark target, not a user-owned position")

        // Ask through the real delegate without running UIKit's animation: the one-shot adapter must repair it.
        #expect(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) == true)
        #expect(viewport.isScrollingToTop)
        try await f.wait(detail: { "scrollingToTop=\(viewport.isScrollingToTop) offset=\(viewport.metrics?.normalizedOffset ?? -1)" }) {
            !viewport.isScrollingToTop && abs(viewport.metrics?.normalizedOffset ?? -1) <= 1
        }
        let after = try #require(samples.last { $0.phase == .geometry })
        let nativeAfter = scroll.contentOffset.y + scroll.adjustedContentInset.top
        print("NATIVE_TOP_POSITION before=\(requestedBefore)/\(nativeBefore) after=\(String(describing: after.pointY))/\(nativeAfter) top=\(after.requestedTop) bottom=\(after.requestedBottom) user=\(after.positionedByUser)")
        #expect(abs(nativeAfter) <= 1)
        // Cleared or user-owned positions are valid; an explicit command must agree with UIKit.
        if !after.positionedByUser {
            if let point = after.pointY {
                #expect(abs(point - nativeAfter) <= 1, "Native-top repair must not retain a stale bookmark target")
            } else if after.requestedTop {
                #expect(abs(nativeAfter) <= 1)
            } else if after.requestedBottom {
                let metrics = try #require(viewport.metrics)
                #expect(abs(nativeAfter - metrics.maximumOffset) <= 1)
            }
        }
    }

    /// #462: normal (non-repaired) native-top arrival must also release a stale bottom ScrollPosition
    /// so a subsequent streaming chunk cannot see an explicit bottom target while UIKit is at the top.
    @Test func nativeTopArrivalSynchronizesBottomScrollPositionBeforeNextChunk() async throws {
        let f = try await Fixture()
        defer { f.close() }
        let target = f.agents[0].id
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        CompanionReadingOpeningProbe.record = { if $0.target == target { samples.append($0) } }
        f.mount()
        let viewport = f.store.readingBookmark(for: target).viewport
        try await f.wait { viewport.hasInitialized && viewport.metrics?.isAtTrueBottom == true }
        let scroll = try #require(transcript(f.window))
        let before = try #require(samples.last { $0.phase == .geometry })
        let nativeBefore = scroll.contentOffset.y + scroll.adjustedContentInset.top
        #expect(nativeBefore > 500)
        #expect(before.requestedBottom && !before.positionedByUser, "Start from an explicit bottom-edge ScrollPosition")

        #expect(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) == true)
        #expect(viewport.isScrollingToTop)
        // Drive UIKit's native scroll-to-top directly so it reaches 0 without stalling into the repair callback.
        scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: true)
        try await f.wait(detail: { "scrollingToTop=\(viewport.isScrollingToTop) offset=\(viewport.metrics?.normalizedOffset ?? -1)" }) {
            !viewport.isScrollingToTop && abs(viewport.metrics?.normalizedOffset ?? -1) <= 1
        }
        let heightBeforeChunk = scroll.contentSize.height
        f.store.apply(.upsert(target, .message(.init(id: "reading-stream-462", role: .assistant,
            text: String(repeating: "A streaming chunk after normal native-top arrival. ", count: 80),
            isStreaming: true)), sequence: nil))
        try await f.wait { scroll.contentSize.height > heightBeforeChunk && abs((viewport.metrics?.contentHeight ?? 0) - scroll.contentSize.height) < 1 }
        let after = try #require(samples.last { $0.phase == .geometry })
        let nativeAfter = scroll.contentOffset.y + scroll.adjustedContentInset.top
        #expect(abs(nativeAfter) <= 1, "Next streaming chunk must leave native top at 0")
        if !after.positionedByUser {
            if let point = after.pointY {
                #expect(abs(point - nativeAfter) <= 1, "Completed native-top must not retain a stale numeric target")
            } else if after.requestedTop {
                #expect(abs(nativeAfter) <= 1)
            } else if after.requestedBottom {
                let metrics = try #require(viewport.metrics)
                #expect(abs(nativeAfter - metrics.maximumOffset) <= 1,
                        "Completed native-top must release the stale bottom-edge ScrollPosition")
            }
        }
    }

    @Test func pausedFirstBodyStartsAtItsCanonicalBookmarkWithoutAnIdentityRequest() async throws {
        let f = try await Fixture()
        defer { f.close() }
        f.pause(distance: 40)
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        CompanionReadingOpeningProbe.record = { samples.append($0) }
        f.mount()
        let bookmark = f.store.readingBookmark(for: f.agents[0].id)
        try await f.wait { bookmark.viewport.restoration?.outcome == .arrived }
        let first = try #require(samples.first { $0.phase == .body })
        #expect(!first.followsLatest && first.shownEntries == 300)
        #expect(first.requestedEntryID == nil && first.requestedTop && !first.requestedBottom && first.pointY == nil)
        #expect(first.windowStartID == "message:reading-90" && first.windowFirstID == first.windowStartID,
                "User-approved #582 UX replaces the old expanded-prefix inequality")
        #expect(first.latestVisible, "Latest must be available from the paused semantic state before geometry")
        let scrolled = try #require(samples.first { $0.phase == .scroll })
        #expect(scrolled.requestedEntryID == nil && scrolled.pointY != nil,
                "The initial ID must not retain a competing implicit anchor after numeric restoration starts")
        let saved = bookmark.position
        let lower = try #require(saved.entryID.flatMap { bookmark.viewport.frames[$0]?.lowerBound })
        let offset = try #require(bookmark.viewport.metrics?.normalizedOffset)
        #expect(abs(offset - (lower + saved.distanceFromEntry)) <= 6)
    }

    @Test func parentRecreationAndOpenReloadDoNotReseedOrShrinkTheReadersWindow() async throws {
        let f = try await Fixture()
        defer { f.close() }
        f.pause()
        let target = f.agents[0].id
        var seedCounts: [CompanionTarget: Int] = [:]
        var parentBodies = 0
        CompanionReadingOpeningProbe.didComputeSeed = { seedCounts[$0, default: 0] += 1 }
        CompanionConversationBuildProbe.record = { kind, observed in
            if observed == target, case .body = kind { parentBodies += 1 }
        }
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        CompanionReadingOpeningProbe.record = { samples.append($0) }
        f.mount()
        let bookmark = f.store.readingBookmark(for: f.agents[0].id)
        try await f.wait { bookmark.viewport.restoration?.outcome == .arrived }
        let first = try #require(samples.first { $0.phase == .body })
        let saved = bookmark.position
        #expect(seedCounts[target] == 1)
        for _ in 0..<5 { f.navigation.revision += 1; try await f.settle() }
        let beforeChunks = seedCounts[target, default: 0]
        let parentBefore = parentBodies
        for _ in 0..<20 {
            // Streamed chunks alone no longer re-evaluate the parent (#926), so change a parent input with each one.
            f.navigation.parentInput += 1
            f.store.apply(.textDelta(target, messageID: "reading-helper", text: " streamed", sequence: nil))
            try await f.settle()
        }
        #expect(parentBodies > parentBefore, "This must observe real parent re-evaluation while paused")
        #expect(seedCounts[target] == beforeChunks && beforeChunks == 1,
                "No opening seed or its candidate slicing may run per chunk or discarded initializer")
        print("READING_OPENING_SEED chunks=20 before=\(beforeChunks) after=\(seedCounts[target, default: 0]) parentBodyDelta=\(parentBodies - parentBefore)")
        await f.store.load(f.agents[0].id, force: true)
        try await f.wait { bookmark.viewport.historyRevision == f.store.conversation(for: f.agents[0].id).historyRevision
            && bookmark.viewport.restoration?.outcome == .arrived }
        #expect(Set(samples.map(\.mountID)) == [first.mountID], "A reload is not a mount boundary")
        #expect(seedCounts[target] == 1, "Reload/resync keeps the immutable opening seed")
        #expect(samples.filter { $0.phase == .body }.allSatisfy {
            $0.shownEntries >= 300 && !$0.followsLatest && $0.windowStartID == first.windowStartID
                && $0.windowFirstID == first.windowFirstID
        }, "An unchanged mounted boundary cannot shrink, reset or silently return its prefix during reload")
        let frame = try #require(saved.entryID.flatMap { bookmark.viewport.frames[$0] })
        #expect(abs((bookmark.viewport.metrics?.normalizedOffset ?? -.infinity) - frame.lowerBound - saved.distanceFromEntry) <= 6)
    }

    /// A mounted replacement uses A's existing missing-entry offset fallback, never a new bottom-edge seed.
    @Test func mountedReplacementClearsTheBoundaryWithoutRequestingBottom() async throws {
        let f = try await Fixture()
        defer { f.close() }
        let target = f.agents[0].id
        let items: [CompanionTimelineItem] = (0..<240).map {
            .message(.init(id: "replacement-\($0)", role: .assistant, text: "Replacement marker \($0). A stable paragraph."))
        }
        f.store.apply(.timeline(target, items: items, sequence: 1, reset: true, sessionID: "mounted-replacement"))
        let bookmark = f.store.readingBookmark(for: target)
        bookmark.hasMounted = true
        bookmark.position = .init(followsLatest: false, entryID: "message:replacement-90", distanceFromEntry: 40,
                                  shownEntries: 300)
        f.store.drafts[target] = "Draft survives a mounted replacement"
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        var seeds = 0
        CompanionReadingOpeningProbe.record = { if $0.target == target { samples.append($0) } }
        CompanionReadingOpeningProbe.didComputeSeed = { if $0 == target { seeds += 1 } }
        f.mount()
        try await f.wait { bookmark.viewport.restoration?.outcome == .arrived }
        let first = try #require(samples.first { $0.phase == .body })
        #expect(first.requestedTop && first.windowStartID == "message:replacement-90")
        let savedOffset = try #require(bookmark.viewport.metrics?.normalizedOffset)
        let before = samples.count
        let revision = f.store.conversation(for: target).historyRevision
        f.store.apply(.timeline(target, items: items.filter { $0.id != "message:replacement-90" },
                                sequence: 2, reset: true, sessionID: "mounted-replacement"))
        let replacementRevision = f.store.conversation(for: target).historyRevision
        #expect(replacementRevision != revision)
        try await f.wait { bookmark.viewport.historyRevision == replacementRevision
            && bookmark.viewport.restoration?.outcome == .arrived
            && samples.dropFirst(before).contains { $0.phase == .body && $0.windowStartID == nil } }
        try await f.settle()
        let later = Array(samples.dropFirst(before))
        #expect(later.allSatisfy { !$0.requestedBottom }, "Clearing a missing boundary must never install a bottom request")
        #expect(later.allSatisfy { $0.mountID == first.mountID } && seeds == 1,
                "A replacement is not a remount and must not recompute its edge seed")
        let metrics = try #require(bookmark.viewport.metrics)
        #expect(abs(metrics.normalizedOffset - savedOffset) <= 6, "A retains the saved numeric offset for a removed entry")
        #expect(!metrics.isAtTrueBottom && !bookmark.position.followsLatest)
        #expect(f.store.drafts[target] == "Draft survives a mounted replacement")
    }

    @Test func followingStreamAndParentRecreationComputeOnlyOneOpeningSeed() async throws {
        let f = try await Fixture()
        defer { f.close() }
        let target = f.agents[0].id
        var seeds = 0
        CompanionReadingOpeningProbe.didComputeSeed = { if $0 == target { seeds += 1 } }
        f.mount()
        try await f.wait { seeds == 1 && f.store.readingBookmark(for: target).viewport.metrics != nil }
        for _ in 0..<20 {
            f.navigation.revision += 1
            f.store.apply(.textDelta(target, messageID: "reading-helper", text: " streamed", sequence: nil))
            try await f.settle()
        }
        #expect(seeds == 1, "Following streaming and discarded parent initializers cannot recompute or slice the opening seed")
        #expect(f.store.readingBookmark(for: target).position.followsLatest)
        print("READING_OPENING_SEED followingChunks=20 seeds=\(seeds)")
    }

    @Test func hiddenReloadReseedsOnceAndTargetSwitchesCannotBorrowAnotherChatsState() async throws {
        let f = try await Fixture()
        defer { f.close() }
        f.pause()
        f.store.drafts[f.agents[0].id] = "First chat draft"
        f.store.drafts[f.agents[1].id] = "Second chat draft"
        var seedCounts: [CompanionTarget: Int] = [:]
        CompanionReadingOpeningProbe.didComputeSeed = { seedCounts[$0, default: 0] += 1 }
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        CompanionReadingOpeningProbe.record = { samples.append($0) }
        f.mount()
        let target = f.agents[0].id
        let bookmark = f.store.readingBookmark(for: target)
        try await f.wait { bookmark.viewport.restoration?.outcome == .arrived }
        let originalID = try #require(samples.first?.mountID)
        f.navigation.visible = false
        try await f.settle()
        #expect(bookmark.viewport.metrics == nil)
        let hiddenCount = samples.count
        await f.store.load(target, force: true)
        try await f.settle()
        #expect(samples.count == hiddenCount, "A hidden transcript must not build a seed or body")
        #expect(seedCounts[target] == 1)
        f.navigation.visible = true
        try await f.wait { samples.contains { $0.phase == .body && $0.mountID != originalID } }
        let secondID = try #require(samples.last?.mountID)
        #expect(Set(samples.map(\.mountID)) == [originalID, secondID])
        #expect(seedCounts[target] == 2, "Exactly one seed is computed on re-show after hidden reload")
        let reopened = try #require(samples.first { $0.phase == .body && $0.mountID == secondID })
        #expect(reopened.windowFirstID == reopened.windowStartID && reopened.requestedTop && reopened.requestedEntryID == nil)
        try await f.wait { bookmark.viewport.restoration?.outcome == .arrived }
        f.navigation.selected = 1
        try await f.wait { samples.contains { $0.target == f.agents[1].id && $0.phase == .body } }
        let other = try #require(samples.first { $0.target == f.agents[1].id && $0.phase == .body })
        #expect(other.followsLatest && other.requestedBottom && other.requestedEntryID == nil)
        #expect(other.mountID != secondID)
        #expect(seedCounts[f.agents[1].id] == 1 && seedCounts[target] == 2)
        #expect(!bookmark.position.followsLatest && f.store.readingBookmark(for: f.agents[1].id).position.followsLatest)
        #expect(f.store.drafts[target] == "First chat draft" && f.store.drafts[f.agents[1].id] == "Second chat draft")
    }

    @Test func groupedQuestionAliasUsesTheVisibleGroupOnTheFirstBody() async throws {
        let f = try await Fixture()
        defer { f.close() }
        let target = f.agents[0].id
        let first = CompanionQuestion(id: "first", prompts: [])
        let later = CompanionQuestion(id: "later", prompts: [], hasUnreadablePrompts: true)
        f.store.apply(.timeline(target, items: [.question(first), .question(later)], sequence: 1, reset: true))
        let bookmark = f.store.readingBookmark(for: target)
        bookmark.hasMounted = true
        bookmark.position = .init(followsLatest: false, entryID: "question:later")
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        CompanionReadingOpeningProbe.record = { samples.append($0) }
        f.mount()
        try await f.wait { samples.contains { $0.phase == .body } }
        let opening = try #require(samples.first { $0.phase == .body })
        #expect(opening.requestedEntryID == nil && opening.requestedTop && !opening.requestedBottom)
        #expect(opening.windowStartID == "question:first" && opening.windowFirstID == "question:first")
    }

    @Test func removedEntryAndReplacementSessionDoNotInstallAStaleInitialPixelTarget() async throws {
        let f = try await Fixture()
        defer { f.close() }
        let target = f.agents[0].id
        f.store.apply(.timeline(target, items: [.message(.init(id: "new-session", role: .assistant, text: "New history"))],
                                sequence: 1, reset: true, sessionID: "new-session"))
        let bookmark = f.store.readingBookmark(for: target)
        bookmark.hasMounted = true
        bookmark.position = .init(followsLatest: false, entryID: "message:old-session", offset: 900)
        var first: CompanionReadingOpeningProbe.Sample?
        CompanionReadingOpeningProbe.record = { if first == nil && $0.phase == .body { first = $0 } }
        f.mount()
        try await f.wait { first != nil }
        let opening = try #require(first)
        #expect(!opening.followsLatest && opening.requestedBottom && opening.requestedEntryID == nil && opening.pointY == nil)
        #expect(bookmark.viewport.historyRevision == nil || bookmark.viewport.historyRevision == f.store.conversation(for: target).historyRevision,
                "Prior-generation geometry cannot be accepted")
    }

    /// A hidden request survives until reveal, but the same UUID cannot replay on a later mount.
    @Test func aHiddenShowInChatRequestRunsOncePerUUIDAcrossReveals() async throws {
        let f = try await Fixture()
        defer { f.navigation.jump = nil; f.close() }
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        CompanionReadingOpeningProbe.record = { samples.append($0) }
        f.navigation.visible = false
        f.mount()
        let first = CompanionDecisionChatJump(itemID: "message:reading-90")
        f.navigation.jump = first
        try await f.settle()
        #expect(samples.filter { $0.phase == .jump }.isEmpty)
        f.navigation.visible = true
        try await f.wait { samples.filter { $0.phase == .jump }.count == 1 }
        #expect(samples.filter { $0.phase == .jump }.map(\.requestID) == [first.id])
        for _ in 0..<3 { f.navigation.revision += 1; try await f.settle() }
        #expect(samples.filter { $0.phase == .jump }.count == 1)
        let second = CompanionDecisionChatJump(itemID: "message:reading-100")
        f.navigation.jump = second
        try await f.wait { samples.filter { $0.phase == .jump }.count == 2 }
        #expect(samples.filter { $0.phase == .jump }.map(\.requestID) == [first.id, second.id])
        // Equality excludes the action closures, but a new request id must propagate and the same id must not replay.
        f.navigation.jump = second
        for _ in 0..<3 { f.navigation.revision += 1; try await f.settle() }
        #expect(samples.filter { $0.phase == .jump }.map(\.requestID) == [first.id, second.id])
        f.navigation.visible = false
        try await f.settle()
        #expect(samples.filter { $0.phase == .jump }.count == 2)
        let priorMount = try #require(samples.last { $0.phase == .body }?.mountID)
        let bookmark = f.store.readingBookmark(for: f.agents[0].id)
        bookmark.position = .init(followsLatest: false, entryID: "message:reading-140", shownEntries: 300)
        bookmark.hasMounted = true
        f.navigation.visible = true
        try await f.wait { samples.contains { $0.phase == .body && $0.mountID != priorMount } }
        for _ in 0..<3 { try await f.settle() }
        #expect(samples.filter { $0.phase == .jump }.map(\.requestID) == [first.id, second.id])
        #expect(samples.last { $0.phase == .body }?.windowStartID == "message:reading-140",
                "The person's later saved reading position remains the opening authority")
    }

    @Test func anAdmittedShowInChatRequestIsConsumedWhenRestorationIsCancelled() async throws {
        let f = try await Fixture()
        defer { f.close() }
        f.pause()
        CompanionReadingRestoreProbe.deliver = { _, _, _, _ in false }
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        CompanionReadingOpeningProbe.record = { samples.append($0) }
        f.mount()
        try await f.wait { samples.contains { $0.phase == .body } }
        let request = CompanionDecisionChatJump(itemID: "message:reading-100")
        f.navigation.jump = request
        let viewport = f.store.readingBookmark(for: f.agents[0].id).viewport
        try await f.wait { samples.contains { $0.phase == .jump } && viewport.restoration?.outcome == nil }
        f.navigation.visible = false
        try await f.wait { samples.contains { $0.phase == .unmounted } }
        let priorMount = try #require(samples.last { $0.phase == .body }?.mountID)
        f.navigation.visible = true
        try await f.wait { samples.contains { $0.phase == .body && $0.mountID != priorMount } }
        for _ in 0..<3 { try await f.settle() }
        #expect(samples.filter { $0.phase == .jump }.map(\.requestID) == [request.id])
    }

    @Test func aNewShowInChatRequestSurvivesAnOlderRestorationCancellation() async throws {
        let f = try await Fixture()
        defer { f.close() }
        f.pause()
        CompanionReadingRestoreProbe.deliver = { _, _, _, _ in false }
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        CompanionReadingOpeningProbe.record = { samples.append($0) }
        f.mount()
        try await f.wait { samples.contains { $0.phase == .body } }
        let first = CompanionDecisionChatJump(itemID: "message:reading-100")
        let next = CompanionDecisionChatJump(itemID: "message:reading-110")
        f.navigation.jump = first
        let viewport = f.store.readingBookmark(for: f.agents[0].id).viewport
        try await f.wait { samples.filter { $0.phase == .jump }.count == 1 && viewport.restoration?.outcome == nil }
        f.navigation.jump = next
        try await f.wait { samples.filter { $0.phase == .jump }.count == 2 }
        #expect(samples.filter { $0.phase == .jump }.map(\.requestID) == [first.id, next.id])
        f.navigation.visible = false
        try await f.wait { samples.contains { $0.phase == .unmounted } }
        let priorMount = try #require(samples.last { $0.phase == .body }?.mountID)
        f.navigation.visible = true
        try await f.wait { samples.contains { $0.phase == .body && $0.mountID != priorMount } }
        for _ in 0..<3 { try await f.settle() }
        #expect(samples.filter { $0.phase == .jump }.map(\.requestID) == [first.id, next.id])
    }


    @Test func aMissingShowInChatItemIsConsumedAndDoesNotReplayOnTheNextMount() async throws {
        let f = try await Fixture()
        defer { f.navigation.jump = nil; f.close() }
        f.finishStreamingTail()
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        CompanionReadingOpeningProbe.record = { samples.append($0) }
        f.mount()
        try await f.wait { samples.contains { $0.phase == .body } }
        f.navigation.jump = CompanionDecisionChatJump(itemID: "message:arrives-late")
        try await f.settle()
        f.navigation.visible = false
        try await f.wait { samples.contains { $0.phase == .unmounted } }
        f.store.apply(.upsert(f.agents[0].id, .message(.init(id: "arrives-late", role: .assistant, text: "Late.")), sequence: nil))
        let priorMount = try #require(samples.last { $0.phase == .body }?.mountID)
        f.navigation.visible = true
        try await f.wait { samples.contains { $0.phase == .body && $0.mountID != priorMount } }
        for _ in 0..<3 { try await f.settle() }
        #expect(samples.filter { $0.phase == .jump }.isEmpty)
    }

    @Test func showInChatToAnOldItemLaysOutOnePageAndAddsTheRestOnScroll() async throws {
        let f = try await Fixture()
        defer { f.navigation.jump = nil; f.close() }
        f.finishStreamingTail()
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        CompanionReadingOpeningProbe.record = { samples.append($0) }
        var latest: (() -> Void)?
        CompanionReadingRestoreProbe.latestController = { _, jump in latest = jump }
        defer { CompanionReadingRestoreProbe.latestController = nil }
        f.mount()
        let viewport = f.store.readingBookmark(for: f.agents[0].id).viewport
        try await f.wait { samples.contains { $0.phase == .geometry } }
        f.navigation.jump = CompanionDecisionChatJump(itemID: "message:reading-5")
        try await f.wait { viewport.restoration?.outcome == .arrived && viewport.frames["message:reading-5"] != nil }
        #expect(viewport.hasLaterEntries, "182 rows follow the target; one page is laid out")
        #expect(viewport.frames["message:reading-180"] == nil)
        let scroll = try #require(transcript(f.window))
        for _ in 0..<8 where viewport.hasLaterEntries {
            let countBefore = viewport.frames.count
            scroll.setContentOffset(CGPoint(x: 0, y: scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom),
                                    animated: false)
            try await f.wait { !viewport.hasLaterEntries || viewport.frames.count > countBefore }
            f.window.layoutIfNeeded()
        }
        try await f.wait { !viewport.hasLaterEntries && viewport.frames["message:reading-180"] != nil }
        #expect(samples.last { $0.phase == .body }?.followsLatest == false,
                "The end of a bounded window is not the latest")
        // From a bounded window again, Latest reaches the newest entry and follows.
        f.navigation.jump = CompanionDecisionChatJump(itemID: "message:reading-2")
        try await f.wait { viewport.hasLaterEntries && viewport.restoration?.outcome == .arrived }
        // Bound first: calling the macro result directly crashes the 26.0 type checker.
        let jumpToLatest = try #require(latest)
        jumpToLatest()
        try await f.wait { !viewport.hasLaterEntries && viewport.metrics?.isAtTrueBottom == true }
        #expect(samples.last { $0.phase == .body }?.followsLatest == true)
        #expect(f.store.readingBookmark(for: f.agents[0].id).position.shownEntries == CompanionTranscriptWindow.pageSize,
                "Returning to Latest re-bounds the mounted transcript window to one page (#1263)")
    }

    @Test func exactTopOpeningArrivesWithoutANumericCorrection() async throws {
        let f = try await Fixture()
        defer { f.close() }
        f.pause(distance: 40)
        f.finishStreamingTail()
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        CompanionReadingOpeningProbe.record = { samples.append($0) }
        f.mount()
        let bookmark = f.store.readingBookmark(for: f.agents[0].id)
        let viewport = bookmark.viewport
        try await f.wait { viewport.restoration?.outcome == .arrived }
        let entryID = try #require(samples.first { $0.phase == .body }?.windowFirstID)
        let measuredLower = try #require(viewport.frames[entryID]?.lowerBound)
        f.navigation.visible = false
        try await f.wait { samples.contains { $0.phase == .unmounted } && viewport.metrics == nil }
        // A real top-position capture has a negative entry-relative distance when header/padding precedes it.
        // Derive it from the identical mounted window, never from a guessed height or an assumed ID landing.
        bookmark.position = .init(followsLatest: false, entryID: entryID,
            distanceFromEntry: 0.5 - measuredLower, offset: 0.5, shownEntries: 300)
        samples.removeAll()
        f.navigation.visible = true
        try await f.wait { viewport.restoration?.outcome == .arrived }
        #expect(abs((viewport.frames[entryID]?.lowerBound ?? -.infinity) - measuredLower) <= 0.01,
                "The zero-arrival setup requires the same real window geometry")
        #expect(viewport.restoration?.attempts == 0, "The nonzero 0.5pt saved distance exercises A's unchanged 1pt arrival threshold")
        let arrival = try #require(samples.first { $0.phase == .arrived })
        #expect(arrival.requestedEntryID == nil)
        #expect(samples.filter { $0.phase == .handoff }.isEmpty)
        #expect(samples.filter { $0.phase == .scroll }.isEmpty)
        let offset = try #require(viewport.metrics?.normalizedOffset)
        let phaseCount = samples.filter { $0.phase == .phaseChanged }.count
        try await f.settle()
        #expect(abs((viewport.metrics?.normalizedOffset ?? -.infinity) - offset) <= 1)
        #expect(samples.filter { $0.phase == .phaseChanged }.count == phaseCount)
        #expect(samples.filter { $0.phase == .saved }.count == 1,
                "Only the original arrival save is allowed; the marker handoff adds none")
        #expect(viewport.restoration?.attempts == 0)
    }

    /// #959: a streaming tail's parsed snapshot published after arrival re-saves, but never moves the bookmark or viewport.
    @Test func streamingTailReceiptAfterArrivalKeepsTheSavedBookmark() async throws {
        let f = try await Fixture()
        defer { f.close(); CompanionConversationBuildProbe.recordRenderReceipt = nil }
        f.pause(distance: 40, entryID: "message:reading-160")
        let target = f.agents[0].id
        let bookmark = f.store.readingBookmark(for: target)
        let viewport = bookmark.viewport
        var saved: [CompanionReadingPosition] = []
        CompanionReadingOpeningProbe.record = { if $0.target == target && $0.phase == .saved { saved.append(bookmark.position) } }
        var receipts = 0
        CompanionConversationBuildProbe.recordRenderReceipt = { if $0 == target && $1["message:reading-helper"] != nil { receipts += 1 } }
        f.mount()
        try await f.wait { viewport.restoration?.outcome == .arrived && receipts > 0 }
        try await f.settle()
        let arrival = try #require(saved.first)
        #expect(arrival.entryID == "message:reading-160" && !arrival.followsLatest)
        #expect(abs(arrival.distanceFromEntry - 40) <= 0.5, "Arrival saves the seeded bookmark, not a moved one")
        let offset = try #require(viewport.metrics?.normalizedOffset)
        // Force a receipt strictly after arrival: grow the tail below the anchor and require its layout re-save.
        let savesBefore = saved.count, receiptsBefore = receipts
        f.store.apply(.textDelta(target, messageID: "reading-helper", text: "\n\nA second paragraph.", sequence: nil))
        try await f.wait { receipts > receiptsBefore && saved.count > savesBefore }
        try await f.settle()
        #expect(saved.count > savesBefore, "The post-arrival receipt must be observed through a real re-save")
        for position in saved.dropFirst() {
            #expect(position.entryID == arrival.entryID && position.followsLatest == arrival.followsLatest)
            #expect(abs(position.distanceFromEntry - arrival.distanceFromEntry) <= 0.5)
            #expect(abs(position.offset - arrival.offset) <= 0.5)
        }
        #expect(abs((viewport.metrics?.normalizedOffset ?? -.infinity) - offset) <= 1, "Tail growth below the anchor cannot move the viewport")
    }

    /// #569 can still trim on an open reload; bookmark-first remounts themselves must retain their boundary.
    @Test func reopenedPausedWindowKeepsItsFirstEntryWhenATailArrivesDuringRestore() async throws {
        let f = try await Fixture()
        defer { f.close() }
        f.pause(distance: 40, entryID: "message:reading-160")
        let target = f.agents[0].id
        let bookmark = f.store.readingBookmark(for: target)
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        CompanionReadingOpeningProbe.record = { samples.append($0) }
        var injected = false
        var exercised = false
        var firstLower: Double?
        CompanionReadingRestoreProbe.deliver = { _, attempt, pinnedOffset, _ in
            if !injected {
                injected = true
                firstLower = bookmark.viewport.frames["message:reading-160"]?.lowerBound
                #expect(bookmark.viewport.restoration?.offset == pinnedOffset)
                f.store.apply(.upsert(target, .message(.init(id: "opening-tail", role: .assistant,
                    text: "A normal tail arrival during bookmark-first restoration.")), sequence: nil))
                return false
            }
            let viewport = bookmark.viewport
            if viewport.frames["message:opening-tail"] != nil,
               let metrics = viewport.metrics, abs(metrics.contentHeight - (viewport.frameContentHeight ?? -1)) < 1 {
                exercised = true
                return true
            }
            #expect(attempt < 10, "The real tail geometry must be exercised, not passed on a timeout")
            return attempt >= 10
        }
        f.mount()
        try await f.wait { bookmark.viewport.restoration?.outcome == .arrived }
        #expect(injected && exercised)
        #expect(samples.filter { $0.phase == .body }.allSatisfy {
            $0.windowFirstID == "message:reading-160" && $0.windowStartID == "message:reading-160" && $0.requestedEntryID == nil
        })
        let lower = try #require(bookmark.viewport.frames["message:reading-160"]?.lowerBound)
        #expect(abs(lower - (firstLower ?? -.infinity)) <= 1,
                "Tail growth cannot trim the bookmark-first prefix")
        let offset = try #require(bookmark.viewport.metrics?.normalizedOffset)
        #expect(abs(offset - lower - 40) <= 6)
    }

    private func touchAnchor(_ view: UIView) -> CompanionReadingTouchObserver.Anchor? {
        if let anchor = view as? CompanionReadingTouchObserver.Anchor { return anchor }
        return view.subviews.lazy.compactMap { touchAnchor($0) }.first
    }
    private func transcript(_ view: UIView) -> UIScrollView? {
        if view.isHidden || view.alpha == 0 { return nil }
        if let scroll = view as? UIScrollView, scroll.bounds.width > 300,
           scroll.contentSize.height > scroll.bounds.height * 2 { return scroll }
        return view.subviews.lazy.compactMap { transcript($0) }.first
    }

    /// Native hosted scroll view, with phases injected through the existing DEBUG hook, not a finger gesture.
    @Test func activeOpeningDragNeverWritesAnIdentityHandoff() async throws {
        let f = try await Fixture()
        defer { f.close() }
        f.pause(distance: 40)
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        CompanionReadingOpeningProbe.record = { samples.append($0) }
        var drivePhase: ((ScrollPhase) -> Void)?
        var deliveries = 0
        CompanionReadingRestoreProbe.deliver = { _, _, _, phaseChanged in
            deliveries += 1
            drivePhase = phaseChanged
            // The installed passive observer takes the same path as a touch in the transcript.
            let anchor = touchAnchor(f.window)
            #expect(anchor != nil)
            anchor?.touchBegan(at: CGPoint(x: 10, y: 10))
            phaseChanged(.tracking)
            phaseChanged(.interacting)
            return false
        }
        f.mount()
        let viewport = f.store.readingBookmark(for: f.agents[0].id).viewport
        try await f.wait { drivePhase != nil && viewport.restoration?.outcome == .touch }
        let scroll = try #require(transcript(f.window))
        let phase = try #require(drivePhase)
        let attempts = viewport.restoration?.attempts
        let writesBefore = samples.filter { $0.phase == .handoff || $0.phase == .scroll }.count
        #expect(writesBefore == 0)
        let activeOffset = scroll.contentOffset.y
        try await f.settle()
        #expect(abs(scroll.contentOffset.y - activeOffset) <= 1)
        #expect(samples.filter { $0.phase == .handoff || $0.phase == .scroll }.isEmpty,
                "No binding write is allowed while tracking, interacting or decelerating")
        phase(.decelerating)
        try await f.settle()
        #expect(abs(scroll.contentOffset.y - activeOffset) <= 1)
        #expect(samples.filter { $0.phase == .handoff || $0.phase == .scroll }.isEmpty)
        let savesBeforeIdle = samples.filter { $0.phase == .saved }.count
        let idleOffset = scroll.contentOffset.y
        phase(.idle)
        try await f.settle()
        #expect(abs(scroll.contentOffset.y - idleOffset) <= 1)
        let handoffs = samples.filter { $0.phase == .handoff }
        #expect(handoffs.isEmpty, "Edge-seeded openings have no held identity, including at idle")
        #expect(samples.filter { $0.phase == .saved }.count == savesBeforeIdle + 1,
                "Only the unchanged gesture-idle save is allowed; the handoff adds no save")
        #expect(samples.filter { $0.phase == .scroll }.isEmpty && deliveries == 1)
        #expect(viewport.restoration?.attempts == attempts && viewport.restoration?.outcome == .touch)
        drivePhase = nil
    }

    @Test func lightOpeningTouchNeverInstallsAnIdentityHandoff() async throws {
        let f = try await Fixture()
        defer { f.close() }
        f.pause(distance: 40)
        f.finishStreamingTail()
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        CompanionReadingOpeningProbe.record = { samples.append($0) }
        var drivePhase: ((ScrollPhase) -> Void)?
        CompanionReadingRestoreProbe.deliver = { _, _, _, phaseChanged in
            drivePhase = phaseChanged
            let anchor = touchAnchor(f.window)
            #expect(anchor != nil)
            anchor?.touchBegan(at: CGPoint(x: 10, y: 10))
            return false
        }
        f.mount()
        let viewport = f.store.readingBookmark(for: f.agents[0].id).viewport
        try await f.wait { drivePhase != nil && viewport.restoration?.outcome == .touch }
        let scroll = try #require(transcript(f.window))
        let before = scroll.contentOffset.y
        let saves = samples.filter { $0.phase == .saved }.count
        try await f.settle()
        #expect(samples.filter { $0.phase == .handoff || $0.phase == .scroll }.isEmpty)
        #expect(abs(scroll.contentOffset.y - before) <= 1)
        let phase = try #require(drivePhase)
        phase(.idle)
        try await f.settle()
        #expect(samples.filter { $0.phase == .handoff }.isEmpty)
        #expect(samples.filter { $0.phase == .saved }.count == saves,
                "A light-touch idle is not a gesture and cannot add a save")
        #expect(abs(scroll.contentOffset.y - before) <= 1)
        drivePhase = nil
    }

    @Test func navigationAwayDuringTheOpeningHoldWritesNoIdentityHandoff() async throws {
        let f = try await Fixture()
        defer { f.close() }
        f.pause(distance: 40)
        var samples: [CompanionReadingOpeningProbe.Sample] = []
        CompanionReadingOpeningProbe.record = { samples.append($0) }
        var deliveries = 0
        CompanionReadingRestoreProbe.deliver = { _, _, _, _ in deliveries += 1; return false }
        f.mount()
        try await f.wait { deliveries > 0 }
        #expect(samples.filter { $0.phase == .scroll || $0.phase == .handoff }.isEmpty)
        f.navigation.visible = false
        try await f.wait { samples.contains { $0.phase == .unmounted } }
        try await f.settle()
        #expect(samples.filter { $0.phase == .scroll || $0.phase == .handoff }.isEmpty,
                "An unmounted transcript must not write any late target")
        #expect(f.store.readingBookmark(for: f.agents[0].id).viewport.metrics == nil)
    }

}

/// Check count and the longest gap between checks of one fixture wait.
@MainActor private final class ReadingWaitPace {
    private(set) var checks = 0
    private(set) var maximumGap = Duration.zero
    private var last: ContinuousClock.Instant
    init(_ started: ContinuousClock.Instant) { last = started }
    func check() {
        let now = ContinuousClock.now
        checks += 1; maximumGap = max(maximumGap, now - last); last = now
    }
}
