import XCTest
import SwiftUI
@testable import ClubhouseGo

/// Count real mounted bodies rather than timing the scheduler or substituting a miniature view.
@MainActor final class CompanionConversationObservationTests: XCTestCase {
    func testOtherAgentChunksDoNoVisibleChatWorkAndOwnTextKeepsChromeAndSettledRowsQuiet() async throws {
        let service = CompanionPreviewService(showsDispatcher: true)
        let store = CompanionStore(service: service)
        let a = CompanionPreviewService.dispatcherTarget
        var hosts = CompanionPreviewService.hosts(now: .now, dispatcher: true)
        for index in hosts.indices where hosts[index].dispatcher?.agent?.id == a {
            hosts[index].dispatcher?.agent?.status = .working
            hosts[index].dispatcher?.agent?.turnStartedAt = nil
        }
        store.apply(.hosts(hosts))
        let b = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id != a }?.id)
        await store.load(a)
        let agent = try XCTUnwrap(store.agent(for: a))
        let settled: [CompanionTimelineItem] = (0..<8).map {
            .message(.init(id: "settled-\($0)", role: .assistant, text: "Settled **formatted** text."))
        }
        store.apply(.timeline(a, items: settled + [.message(.init(id: "a-stream", role: .assistant, text: "Streaming", isStreaming: true))],
                              sequence: 5_000, reset: true, sessionID: "observation"))
        store.apply(.upsert(b, .message(.init(id: "b-stream", role: .assistant, text: "Other", isStreaming: true)), sequence: 5_000))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        var counts: [String: Int] = [:]
        let oldBody = CompanionConversationBuildProbe.record
        let oldChrome = CompanionConversationBuildProbe.recordChrome
        let oldMessage = CompanionConversationBuildProbe.recordMessage
        let oldSettledSection = CompanionConversationBuildProbe.recordSettledSection
        CompanionConversationBuildProbe.record = { kind, target in
            if target == a { counts[kind == .body ? "parent" : "timeline", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordChrome = { kind, target in
            if target == a { counts[kind == .header ? "header" : "composer", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordMessage = { counts[$0, default: 0] += 1 }
        CompanionConversationBuildProbe.recordSettledSection = { target, _ in
            if target == a { counts["settled-section", default: 0] += 1 }
        }
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionConversationBuildProbe.record = oldBody
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordMessage = oldMessage
            CompanionConversationBuildProbe.recordSettledSection = oldSettledSection
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
            store.stop()
        }
        func settle() async throws {
            var last: [String: Int] = [:], quiet = 0
            for _ in 0..<150 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                if last == counts { quiet += 1 } else { quiet = 0 }
                last = counts
                if quiet >= 20 { return }
            }
            XCTFail("Mounted fixture never reached a quiet rendering boundary")
        }
        try await HostedHeaderSettlement.wait(in: window, target: a, title: agent.displayName) {
            counts.values.reduce(0, +)
        }
        try await settle()
        for key in ["parent", "timeline", "header", "composer", "settled-section", "a-stream", "settled-0"] {
            XCTAssertGreaterThan(counts[key, default: 0], 0, "The actual \(key) body must have mounted")
        }
        counts = [:]
        for seq in 5_001...5_003 {
            store.apply(.textDelta(b, messageID: "b-stream", text: " x", sequence: seq))
            try await settle()
        }
        print("OBSERVATION_BODY_COUNTS phase=other-agent \(counts.sorted { $0.key < $1.key })")
        XCTAssertTrue(counts.isEmpty, "Another agent's stream must do zero transcript, composer, header or row body work: \(counts)")
        counts = [:]
        store.apply(.textDelta(a, messageID: "a-stream", text: " text", sequence: 5_001))
        try await settle()
        print("OBSERVATION_BODY_COUNTS phase=own-delta \(counts.sorted { $0.key < $1.key })")
        XCTAssertGreaterThan(counts["timeline", default: 0], 0, "The selected transcript's tail bookkeeping remains live")
        XCTAssertGreaterThan(counts["a-stream", default: 0], 0, "The changed row must render")
        for key in ["parent", "header", "composer", "settled-section"] + (0..<8).map({ "settled-\($0)" }) {
            XCTAssertEqual(counts[key, default: 0], 0, "A text chunk must not rebuild \(key)")
        }
        counts = [:]
        store.apply(.upsert(a, .message(.init(id: "a-stream", role: .assistant,
            text: "Streaming text snapshot", isStreaming: true)), sequence: 5_002))
        try await settle()
        print("OBSERVATION_BODY_COUNTS phase=own-upsert \(counts.sorted { $0.key < $1.key })")
        XCTAssertGreaterThan(counts["a-stream", default: 0], 0, "Snapshot-style stream updates must still render")
        for key in ["parent", "header", "composer", "settled-section"] + (0..<8).map({ "settled-\($0)" }) {
            XCTAssertEqual(counts[key, default: 0], 0, "A text-only snapshot must not rebuild \(key)")
        }
    }

    /// Verifies the single-`ForEach` transcript keeps approval cards, HTML-chip replies, and
    /// user-image messages mounted without remounting or losing local state when a new reply
    /// appends, streams, settles, and is followed by another reply (#1229).
    func testApprovalHTMLChipAndUserImageRowsDoNotRemountWhenNextReplyStreams() async throws {
        let service = CompanionPreviewService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let localImage = CompanionMessageImage(
            id: "user-img-1",
            mimeType: "image/png",
            name: "screenshot.png",
            local: CompanionImageBytes(CompanionSampleImage.png(index: 0))
        )
        let userWithImage = CompanionMessage(id: "prior-user-img", role: .user, text: "Check this screenshot", images: [localImage])
        let assistantWithHTML = CompanionMessage(id: "prior-html-reply", role: .assistant, text: "Open `preview.html` to inspect.")
        let detailText = "Details kept open while reading\nLine 2\nLine 3"
        let approval = CompanionApproval(id: "boundary-approval", toolName: "Bash", summary: "Completed command",
                                         title: "Review command", detail: detailText, resolution: .allowed, options: [])
        store.apply(.timeline(target, items: [
            .message(userWithImage),
            .message(assistantWithHTML),
            .approval(approval),
        ], sequence: 5_000, reset: true, sessionID: "single-foreach-identity"))

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        var messageCounts: [String: Int] = [:]
        var sectionCounts = 0
        let oldMessageProbe = CompanionConversationBuildProbe.recordMessage
        let oldSectionProbe = CompanionConversationBuildProbe.recordSettledSection
        CompanionConversationBuildProbe.recordMessage = { messageCounts[$0, default: 0] += 1 }
        CompanionConversationBuildProbe.recordSettledSection = { observedTarget, _ in
            if observedTarget == target { sectionCounts += 1 }
        }
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionConversationBuildProbe.recordMessage = oldMessageProbe
            CompanionConversationBuildProbe.recordSettledSection = oldSectionProbe
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }
        func pump(_ cycles: Int = 15) async throws {
            for _ in 0..<cycles {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        let approvalKey = "approval:\(approval.id)"
        let bookmark = store.readingBookmark(for: target)
        for _ in 0..<80 where bookmark.viewport.frames[approvalKey] == nil {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        let collapsedFrame = try XCTUnwrap(bookmark.viewport.frames[approvalKey])
        let collapsedHeight = collapsedFrame.upperBound - collapsedFrame.lowerBound

        // Open approval details directly via expansion state (no debug binding probe installed).
        store.transcriptExpansion(for: target).state(key: approvalKey).open = true
        for _ in 0..<80 {
            window.layoutIfNeeded()
            if let frame = bookmark.viewport.frames[approvalKey],
               frame.upperBound - frame.lowerBound > collapsedHeight + 12 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let openFrame = try XCTUnwrap(bookmark.viewport.frames[approvalKey])
        let openHeight = openFrame.upperBound - openFrame.lowerBound
        XCTAssertGreaterThan(openHeight, collapsedHeight + 12,
                             "Positive control: approval card must render expanded before a new reply arrives")

        // Wait for async mount tasks (e.g. cold CompanionPerformance.open) to settle before measuring streaming rebuilds.
        do {
            var last = messageCounts, quiet = 0
            for _ in 0..<80 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                if last == messageCounts { quiet += 1 } else { quiet = 0 }
                last = messageCounts
                if quiet >= 15 { break }
            }
        }

        // Reset counters, then append a streaming reply, stream deltas, settle it, and append a second reply.
        messageCounts = [:]
        store.apply(.upsert(target, .message(.init(id: "next-stream", role: .assistant, text: "First chunk", isStreaming: true)), sequence: 5_001))
        try await pump(15)
        sectionCounts = 0
        store.apply(.textDelta(target, messageID: "next-stream", text: " more words", sequence: 5_002))
        try await pump(15)
        XCTAssertEqual(sectionCounts, 0, "Streaming text deltas must not re-evaluate the single transcript ForEach")
        store.apply(.upsert(target, .message(.init(id: "next-stream", role: .assistant, text: "First chunk more words done", isStreaming: false)), sequence: 5_003))
        try await pump(15)
        store.apply(.upsert(target, .message(.init(id: "third-stream", role: .assistant, text: "Follow-up", isStreaming: true)), sequence: 5_004))
        try await pump(15)

        XCTAssertEqual(messageCounts[userWithImage.id, default: 0], 0,
                       "User image message must not remount or rebuild when subsequent replies stream")
        XCTAssertEqual(messageCounts[assistantWithHTML.id, default: 0], 0,
                       "HTML-chip assistant reply must not remount or rebuild when subsequent replies stream")
        let afterFrame = try XCTUnwrap(bookmark.viewport.frames[approvalKey])
        XCTAssertEqual(afterFrame.upperBound - afterFrame.lowerBound, openHeight, accuracy: 2,
                       "Open approval details must stay rendered expanded after subsequent replies stream and settle")
    }

    /// Exercises real `.equatable()` `CompanionApprovalCard` with no debug probe, verifying both
    /// Observation-driven expansion redraw and `expansion` identity replacement via rendered height (#1229).
    func testEquatableApprovalCardRedrawsOnExpansionToggleAndReplacement() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        let detailText = "Rendered approval detail body\nSecond line of detail\nThird line of detail"
        let approval = CompanionApproval(id: "eq-approval", toolName: "Bash", summary: "Run tests",
                                         title: "Allow Bash", detail: detailText, resolution: .allowed, options: [])
        let source = CompanionApprovalCard.ActionSource(storeIdentity: ObjectIdentifier(store), target: target)
        let expansionA = CompanionPartExpansion()
        let expansionB = CompanionPartExpansion()
        expansionB.open = true

        // 1. Direct Equatable contract: replacing the expansion object invalidates ==.
        let cardA = CompanionApprovalCard(approval: approval, canRespond: false, expansion: expansionA, actionSource: source) { _ in }
        let cardASame = CompanionApprovalCard(approval: approval, canRespond: false, expansion: expansionA, actionSource: source) { _ in }
        let cardB = CompanionApprovalCard(approval: approval, canRespond: false, expansion: expansionB, actionSource: source) { _ in }
        XCTAssertEqual(cardA, cardASame)
        XCTAssertNotEqual(cardA, cardB, "Replacing expansion object must invalidate CompanionApprovalCard.==")

        // 2. Mounted `.equatable()` card: verify Observation alone drives rendered content redraw.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let holder = ApprovalExpansionHolder(expansionA)
        var measuredHeight: CGFloat = 0
        window.rootViewController = UIHostingController(rootView: EquatableApprovalCardHost(
            holder: holder, approval: approval, source: source, onHeight: { measuredHeight = $0 }
        ))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }
        func waitHeight(_ predicate: (CGFloat) -> Bool) async throws {
            for _ in 0..<80 {
                window.layoutIfNeeded()
                if predicate(measuredHeight) { return }
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        try await waitHeight { $0 > 40 }
        let collapsedHeight = measuredHeight
        XCTAssertGreaterThan(collapsedHeight, 40)

        expansionA.open = true
        try await waitHeight { $0 > collapsedHeight + 12 }
        XCTAssertGreaterThan(measuredHeight, collapsedHeight + 12,
                             "Toggling expansion.open must redraw `.equatable()` CompanionApprovalCard and render details")

        expansionA.open = false
        try await waitHeight { abs($0 - collapsedHeight) <= 2 }
        XCTAssertEqual(measuredHeight, collapsedHeight, accuracy: 2,
                       "Collapsing expansion.open must hide detail content on `.equatable()` CompanionApprovalCard")

        // 3. Replacing the expansion instance with an already-open one must redraw through `.equatable()`.
        holder.expansion = expansionB
        try await waitHeight { $0 > collapsedHeight + 12 }
        XCTAssertGreaterThan(measuredHeight, collapsedHeight + 12,
                             "Replacing expansion with an open CompanionPartExpansion must redraw `.equatable()` CompanionApprovalCard")
    }

    /// Exercises real `.equatable()` `CompanionToolGroupCard` with no debug probe via rendered height,
    /// plus mounted activity-card survival when a new reply streams (#1229).
    func testEquatableToolGroupAndActivityExpansionRedrawAndSurviveStreaming() async throws {
        let service = CompanionPreviewService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        let t1 = CompanionTool(id: "explore-1", name: "Read", summary: "Unique expanded read summary A", output: "contents A", state: .completed, kind: .read, location: "Sources/A.swift")
        let t2 = CompanionTool(id: "explore-2", name: "Read", summary: "Unique expanded read summary B", output: "contents B", state: .completed, kind: .read, location: "Sources/B.swift")
        store.apply(.timeline(target, items: [.tool(t1), .tool(t2)], sequence: 5_000, reset: true, sessionID: "boundary-tools"))

        let activityRowID = "activity:tool:\(t1.id)"
        store.transcriptExpansion(for: target).state(key: activityRowID).open = true

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }
        func pump() async throws {
            for _ in 0..<15 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        try await pump()
        store.apply(.upsert(target, .message(.init(id: "boundary-stream-2", role: .assistant, text: "Next reply", isStreaming: true)), sequence: 5_001))
        try await pump()
        XCTAssertEqual(store.transcriptExpansion(for: target).state(key: activityRowID).open, true,
                       "Expanded activity card must stay open when a subsequent reply streams")

        // Mount real `.equatable()` CompanionToolGroupCard with no debug probe and verify rendered height toggles.
        var measuredHeight: CGFloat = 0
        window.rootViewController = UIHostingController(
            rootView: CompanionToolGroupCard(tools: [t1, t2], store: store, target: target)
                .equatable()
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: { measuredHeight = $0 })
        )
        func waitHeight(_ predicate: (CGFloat) -> Bool) async throws {
            for _ in 0..<80 {
                window.layoutIfNeeded()
                if predicate(measuredHeight) { return }
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        try await waitHeight { $0 > 30 }
        let collapsedHeight = measuredHeight
        XCTAssertGreaterThan(collapsedHeight, 30)

        let groupExpansion = store.transcriptExpansion(for: target).state(key: "tools:\(t1.id)")
        groupExpansion.open = true
        try await waitHeight { $0 > collapsedHeight + 24 }
        XCTAssertGreaterThan(measuredHeight, collapsedHeight + 24,
                             "Toggling expansion.open must redraw `.equatable()` CompanionToolGroupCard and render child tools")

        groupExpansion.open = false
        try await waitHeight { abs($0 - collapsedHeight) <= 2 }
        XCTAssertEqual(measuredHeight, collapsedHeight, accuracy: 2,
                       "Collapsing expansion.open must hide child tools on `.equatable()` CompanionToolGroupCard")
    }

    /// Regression for #1260 P2: rotating/resizing from portrait to landscape while following must
    /// keep multi-slice rows strictly stacked vertically (never overlapping) with the newest slice visible.
    func testPortraitToLandscapeResizeKeepsMultiSliceRowsNonOverlappingAndNewestVisible() async throws {
        let service = CompanionPreviewService(showsLongReply: true)
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let longReply = (1...24).map { "Section \($0) paragraph checking that rotation preserves vertical slice layout across portrait and landscape widths without collapsing sibling rows." }
            .joined(separator: "\n\n") + "\n\nEnd of the long reply."
        store.apply(.timeline(target, items: [
            .message(.init(id: "rot-user", role: .user, text: "Run a long check")),
            .message(.init(id: "rot-long", role: .assistant, text: longReply)),
        ], sequence: 6_000, reset: true, sessionID: "rotation-check"))

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        let sliceIDs = CompanionTimelineEntry.entries(for: store.timelineRows(for: target))
            .filter { $0.rowID == "message:rot-long" }
            .map(\.id)
        XCTAssertGreaterThan(sliceIDs.count, 2, "Precondition: long reply must span multiple slices")

        for _ in 0..<100 {
            window.layoutIfNeeded()
            if sliceIDs.allSatisfy({ bookmark.viewport.frames[$0] != nil }),
               bookmark.viewport.metrics?.isAtTrueBottom == true { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        // Rotate/resize to landscape while following the tail.
        window.frame = CGRect(x: 0, y: 0, width: 932, height: 430)
        for _ in 0..<40 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }

        var previousUpper: Double = -.infinity
        for id in sliceIDs {
            let range = try XCTUnwrap(bookmark.viewport.frames[id], "Missing frame for slice \(id) after landscape resize")
            XCTAssertGreaterThanOrEqual(range.lowerBound, previousUpper - 1,
                                        "Slices must remain strictly stacked vertically after rotation (slice \(id): \(range), prevUpper=\(previousUpper))")
            previousUpper = range.upperBound
        }
        let newest = try XCTUnwrap(bookmark.viewport.frames[sliceIDs.last!])
        let metrics = try XCTUnwrap(bookmark.viewport.metrics)
        let visibleTop = metrics.normalizedOffset
        let visibleBottom = visibleTop + max(0, metrics.containerHeight - metrics.topInset - metrics.bottomInset)
        XCTAssertGreaterThanOrEqual(newest.upperBound, visibleTop, "Newest slice must remain inside landscape viewport")
        XCTAssertLessThanOrEqual(newest.upperBound, visibleBottom + 2, "Newest slice bottom must stay inside landscape viewport")
    }

    /// NFC and NFD spellings are `==` to Swift, so the section cache and card gates compare bytes (#1287).
    func testRespelledDisplayTextInvalidatesSectionCacheAndCards() {
        let target = CompanionTarget(hostID: "host", projectID: "project", agentID: "agent")
        let state = CompanionTranscriptEntryState(
            canRetry: false, canRemoveQueued: false, canRespond: true, persistentApprovals: false,
            hostName: nil, richContentAvailable: true, richContentUnavailableMessage: "", recoveryIsVisible: false)
        func tool(_ text: String) -> CompanionTool {
            CompanionTool(id: "tool", name: "Run", summary: text, state: .completed)
        }
        func approval(_ text: String) -> CompanionApproval {
            CompanionApproval(id: "ask", toolName: "Bash", summary: text, title: text, detail: text)
        }
        let nfc = "caf\u{00E9}", nfd = "cafe\u{0301}"
        let items: [(String) -> CompanionTimelineItem] = [
            { .tool(tool($0)) }, { .approval(approval($0)) },
            { .message(CompanionMessage(id: "m", role: .user, text: $0)) }
        ]
        for make in items {
            let cache = CompanionTranscriptSectionCache()
            func update(_ text: String) -> UInt64 {
                cache.update(entries: [.row(.item(make(text)))], removesLeadingTopPadding: false, hintRowID: nil,
                             queuePositions: [:], target: target, entryCapabilities: [], entryState: state)
            }
            let first = update(nfc)
            XCTAssertEqual(update(nfc), first)
            XCTAssertNotEqual(update(nfd), first)
            guard case .row(.item(let stored))? = cache.rowSnapshots.values.first?.entry else { return XCTFail("Missing row") }
            XCTAssertTrue(stored.hasRawEqualFileInputs(to: make(nfd)))
        }
        let expansion = CompanionPartExpansion()
        XCTAssertEqual(CompanionToolCard(tool: tool(nfc), expansion: expansion),
                       CompanionToolCard(tool: tool(nfc), expansion: expansion))
        XCTAssertNotEqual(CompanionToolCard(tool: tool(nfc), expansion: expansion),
                          CompanionToolCard(tool: tool(nfd), expansion: expansion))
        let source = CompanionApprovalCard.ActionSource(storeIdentity: ObjectIdentifier(self), target: target)
        func card(_ text: String) -> CompanionApprovalCard {
            CompanionApprovalCard(approval: approval(text), canRespond: true, actionSource: source) { _ in }
        }
        XCTAssertEqual(card(nfc), card(nfc))
        XCTAssertNotEqual(card(nfc), card(nfd))
    }

    /// Regression for #1260 P2: a byte-different NFC -> NFD tool file target must bypass outer
    /// SectionCache, EntryRow, ActivityCard, ToolCard, and chip equality so opening the settled chip
    /// uses the exact new UTF-8 path (covering both activity-folded tool output and standalone tool file images).
    func testRawFileInputChangeOnSettledToolOpensExactNewRawPath() async throws {
        let nfcPath = "docs/caf\u{00E9}.txt"
        let nfdPath = "docs/cafe\u{0301}.txt"
        let nfcImgPath = "docs/r\u{00E9}sum\u{00E9}.txt"
        let nfdImgPath = "docs/re\u{0301}sume\u{0301}.txt"
        XCTAssertEqual(nfcPath, nfdPath)
        XCTAssertFalse(nfcPath.utf8.elementsEqual(nfdPath.utf8))
        XCTAssertEqual(nfcImgPath, nfdImgPath)
        XCTAssertFalse(nfcImgPath.utf8.elementsEqual(nfdImgPath.utf8))

        let mock = ObservationContentMockService()
        mock.confirmedPaths = [nfcPath, nfdPath, nfcImgPath, nfdImgPath]
        let store = CompanionStore(service: mock)
        let target = CompanionPreviewService.target
        var hosts = CompanionPreviewService.hosts(now: .now)
        for index in hosts.indices { hosts[index].richContentAvailable = true }
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let toolNFC = CompanionTool(id: "raw-tool", name: "Bash", summary: "write", output: "Wrote `\(nfcPath)`", state: .completed)
        let imgToolNFC = CompanionTool(id: "raw-img-tool", name: "Bash", summary: "emit", output: nil, state: .completed, images: [.file(nfcImgPath)])
        // Open the activity group containing `raw-tool` so its child content chip renders alongside the standalone tool row.
        store.transcriptExpansion(for: target).state(key: "activity:tool:raw-tool").open = true
        store.apply(.timeline(target, items: [.tool(toolNFC), .tool(imgToolNFC)], sequence: 7_000, reset: true, sessionID: "raw-path-test"))

        var opened: [CompanionContentReference] = []
        var latestActivityChipOpen: (@MainActor () -> Void)?
        var latestActivityChipBytes: [UInt8] = []
        var latestStandaloneChipOpen: (@MainActor () -> Void)?
        var latestStandaloneChipBytes: [UInt8] = []
        let oldChipProbe = CompanionContentChipProbe.record
        CompanionContentChipProbe.record = { reference, open, _ in
            if reference.label == nfcPath {
                latestActivityChipOpen = open
                latestActivityChipBytes = Array(reference.label.utf8)
            } else if reference.label == nfcImgPath {
                latestStandaloneChipOpen = open
                latestStandaloneChipBytes = Array(reference.label.utf8)
            }
        }
        let previewAction = CompanionRootContentPreviewAction(
            open: { opened.append($0.reference) },
            dismissForTarget: { _ in }
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }
        .environment(\.companionRootContentPreview, previewAction)
        .environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionContentChipProbe.record = oldChipProbe
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        // Wait for both chips to mount and open them -> must carry NFC bytes.
        for _ in 0..<120 {
            window.layoutIfNeeded()
            if latestActivityChipOpen != nil, latestStandaloneChipOpen != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try XCTUnwrap(latestActivityChipOpen, "Initial NFC activity-tool chip must mount")()
        XCTAssertEqual(Array(try XCTUnwrap(opened.last).label.utf8), Array(nfcPath.utf8), "Initial activity chip open must pass exact NFC bytes")
        try XCTUnwrap(latestStandaloneChipOpen, "Initial NFC standalone-tool chip must mount")()
        XCTAssertEqual(Array(try XCTUnwrap(opened.last).label.utf8), Array(nfcImgPath.utf8), "Initial standalone chip open must pass exact NFC bytes")

        // Replace both with canonically equal but byte-different NFD paths -> outer cache, row, cards, and chips must update.
        opened.removeAll()
        let toolNFD = CompanionTool(id: "raw-tool", name: "Bash", summary: "write", output: "Wrote `\(nfdPath)`", state: .completed)
        let imgToolNFD = CompanionTool(id: "raw-img-tool", name: "Bash", summary: "emit", output: nil, state: .completed, images: [.file(nfdImgPath)])
        store.apply(.upsert(target, .tool(toolNFD), sequence: 7_001))
        store.apply(.upsert(target, .tool(imgToolNFD), sequence: 7_002))
        for _ in 0..<80 {
            window.layoutIfNeeded()
            if latestActivityChipBytes == Array(nfdPath.utf8), latestStandaloneChipBytes == Array(nfdImgPath.utf8) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try XCTUnwrap(latestActivityChipOpen, "Updated NFD activity-tool chip must remain mounted")()
        XCTAssertEqual(Array(try XCTUnwrap(opened.last).label.utf8), Array(nfdPath.utf8),
                       "Settled activity-tool chip must open the exact new NFD UTF-8 bytes after a byte-different replacement")
        try XCTUnwrap(latestStandaloneChipOpen, "Updated NFD standalone-tool chip must remain mounted")()
        XCTAssertEqual(Array(try XCTUnwrap(opened.last).label.utf8), Array(nfdImgPath.utf8),
                       "Settled standalone-tool chip must open the exact new NFD UTF-8 bytes after a byte-different replacement")
    }

    /// Rendered verification for #1260 media/chip edge cases: loaded 120x160 HTML chip thumbnail,
    /// remote user image tile, and an in-flight "Load details" request all survive subsequent replies
    /// appending, streaming, and settling without remounting, dropping size, re-fetching, or cancelling.
    func testHTMLChipLoadedThumbnailImageTileAndLoadDetailsInFlightSurviveStreaming() async throws {
        // Keep the mounted warm-up WKWebView alive until the chip finishes its 4 s thumbnail render (#1323).
        let releaseWarmUp = try await CompanionHTMLWebKitTestSupport.warmUpAndHold(in: self)
        defer { releaseWarmUp() }

        let mock = ObservationContentMockService()
        mock.confirmedPaths = ["preview.html", "notes.txt"]
        mock.htmlBody = "<style>body{margin:0;background:#1e40af;color:white;font:24px sans-serif}</style><h1>Preview</h1>"
        mock.holdNotesDetails = true

        let store = CompanionStore(service: mock)
        let target = CompanionPreviewService.target
        var hosts = CompanionPreviewService.hosts(now: .now)
        for index in hosts.indices { hosts[index].richContentAvailable = true }
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let remoteImg = CompanionMessageImage(id: "remote-1", mimeType: "image/png", mediaRef: String(repeating: "a", count: 64) + ".png", name: "shot.png")
        store.apply(.timeline(target, items: [
            .message(.init(id: "m-img", role: .user, text: "Uploaded screenshot", images: [remoteImg])),
            .message(.init(id: "m-html", role: .assistant, text: "Inspect `preview.html`.")),
            .message(.init(id: "m-notes", role: .assistant, text: "Check `notes.txt`.")),
        ], sequence: 8_000, reset: true, sessionID: "media-survival"))

        var loadNotesDetails: (@MainActor () -> Void)?
        let oldChipProbe = CompanionContentChipProbe.record
        CompanionContentChipProbe.record = { reference, _, loadDetails in
            if reference.label == "notes.txt", let loadDetails {
                loadNotesDetails = loadDetails
            }
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionContentChipProbe.record = oldChipProbe
            mock.releaseNotesDetails()
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        // Wait for remote user image load, HTML 120x160 thumbnail render, and "Load details" button.
        let loadDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < loadDeadline {
            window.layoutIfNeeded()
            let htmlHeight = bookmark.viewport.frames["message:m-html"].map { $0.upperBound - $0.lowerBound } ?? 0
            if mock.imageReads >= 1, mock.htmlReads >= 1, htmlHeight >= 160, loadNotesDetails != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let htmlFrame = try XCTUnwrap(bookmark.viewport.frames["message:m-html"])
        let loadedHTMLHeight = htmlFrame.upperBound - htmlFrame.lowerBound
        XCTAssertGreaterThanOrEqual(loadedHTMLHeight, 160, "Positive control: loaded HTML chip must render its 160pt thumbnail")
        XCTAssertEqual(mock.imageReads, 1, "Positive control: user image tile loaded once")
        let htmlReadsBeforeStreaming = mock.htmlReads
        XCTAssertGreaterThanOrEqual(htmlReadsBeforeStreaming, 1, "Positive control: HTML thumbnail read during initial load")
        releaseWarmUp()

        // Start "Load details" for notes.txt and wait until the fetch is actively in-flight.
        let triggerLoadDetails = try XCTUnwrap(loadNotesDetails, "Positive control: notes.txt Load details action must mount")
        triggerLoadDetails()
        for _ in 0..<100 where !mock.notesInFlight {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(mock.notesInFlight, "Positive control: Load details fetch must be in flight")

        // Append a streaming reply, stream deltas, settle it, and append another reply while Load details is in flight.
        let steps: [CompanionEvent] = [
            .upsert(target, .message(.init(id: "m-stream-1", role: .assistant, text: "First reply", isStreaming: true)), sequence: 8_001),
            .textDelta(target, messageID: "m-stream-1", text: " chunk A", sequence: 8_002),
            .textDelta(target, messageID: "m-stream-1", text: " chunk B", sequence: 8_003),
            .upsert(target, .message(.init(id: "m-stream-1", role: .assistant, text: "First reply chunk A chunk B", isStreaming: false)), sequence: 8_004),
            .upsert(target, .message(.init(id: "m-stream-2", role: .assistant, text: "Second reply", isStreaming: true)), sequence: 8_005),
        ]
        var minObservedHTMLHeight = loadedHTMLHeight
        for event in steps {
            store.apply(event)
            for _ in 0..<8 {
                window.layoutIfNeeded()
                if let frame = bookmark.viewport.frames["message:m-html"] {
                    minObservedHTMLHeight = min(minObservedHTMLHeight, frame.upperBound - frame.lowerBound)
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        XCTAssertGreaterThanOrEqual(minObservedHTMLHeight, loadedHTMLHeight - 2,
                                    "Loaded HTML chip must never drop from 160pt preview to 48pt icon across streaming turns")
        XCTAssertEqual(mock.htmlReads, htmlReadsBeforeStreaming, "HTML chip must not remount or re-read thumbnail across streaming turns")
        XCTAssertEqual(mock.imageReads, 1, "User image tile must not remount or re-fetch image across streaming turns")
        XCTAssertFalse(mock.notesCancelled, "In-flight Load details task must not be cancelled across streaming turns")

        // Release the in-flight Load details read and verify it finishes cleanly once.
        mock.releaseNotesDetails()
        for _ in 0..<80 where mock.notesCompleted == 0 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(mock.notesReads, 1)
        XCTAssertEqual(mock.notesCompleted, 1)
    }

    /// Rendered verification for #1260 streaming lifecycle edge cases: two simultaneous live rows,
    /// stop mid-stream (`.streamFinished`), error mid-stream, and reconnect mid-stream.
    func testTwoLiveRowsStopErrorAndReconnectMidStream() async throws {
        let mock = ObservationContentMockService()
        let store = CompanionStore(service: mock)
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let settled: [CompanionTimelineItem] = (0..<4).map {
            .message(.init(id: "life-settled-\($0)", role: .assistant, text: "Settled row \($0)."))
        }
        store.apply(.timeline(target, items: settled + [
            .message(.init(id: "live-a", role: .assistant, text: "Live A", isStreaming: true)),
            .message(.init(id: "live-b", role: .assistant, text: "Live B", isStreaming: true)),
        ], sequence: 9_000, reset: true, sessionID: "life-sess-1"))

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        var messageCounts: [String: Int] = [:]
        let oldMessageProbe = CompanionConversationBuildProbe.recordMessage
        CompanionConversationBuildProbe.recordMessage = { messageCounts[$0, default: 0] += 1 }
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionConversationBuildProbe.recordMessage = oldMessageProbe
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }
        func pump(_ cycles: Int = 15) async throws {
            for _ in 0..<cycles {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        try await pump(20)

        // 1. Two live rows streaming interleaved deltas: both render, settled rows stay 0.
        messageCounts = [:]
        store.apply(.textDelta(target, messageID: "live-a", text: " delta-1", sequence: 9_001))
        store.apply(.textDelta(target, messageID: "live-b", text: " delta-1", sequence: 9_002))
        try await pump(15)
        XCTAssertGreaterThan(messageCounts["live-a", default: 0], 0, "First live row must update on delta")
        XCTAssertGreaterThan(messageCounts["live-b", default: 0], 0, "Second live row must update on delta")
        for idx in 0..<4 {
            XCTAssertEqual(messageCounts["life-settled-\(idx)", default: 0], 0, "Settled row \(idx) must stay quiet with two live rows")
        }

        // 2. Stop first live row mid-stream while second keeps streaming.
        store.apply(.streamFinished(target, messageID: "live-a", sequence: 9_003))
        try await pump(15)
        messageCounts = [:]
        store.apply(.textDelta(target, messageID: "live-b", text: " delta-2", sequence: 9_004))
        try await pump(15)
        XCTAssertGreaterThan(messageCounts["live-b", default: 0], 0, "Remaining live row must continue updating after sibling stops")
        XCTAssertEqual(messageCounts["live-a", default: 0], 0, "Stopped row must stay settled once finished")

        // 3. Error mid-stream (forced reload fails) sets conversation error without losing rendered transcript.
        mock.failHistoryError = CompanionServiceError.unavailable("Mid-stream connection drop")
        await store.load(target, force: true)
        try await pump(10)
        XCTAssertEqual(store.conversation(for: target).error, "Mid-stream connection drop")
        XCTAssertNotNil(store.readingBookmark(for: target).viewport.frames["message:live-a"])

        // 4. Reconnect mid-stream (new session delivers settled recovery + live stream) updates cleanly.
        mock.failHistoryError = nil
        mock.overrideHistory = CompanionHistory(items: settled + [
            .message(.init(id: "live-a", role: .assistant, text: "Recovered A after reconnect", isStreaming: false)),
            .message(.init(id: "live-b", role: .assistant, text: "Resumed B after reconnect", isStreaming: true)),
        ], sessionID: "life-sess-2")
        await store.load(target, force: true)
        try await pump(15)
        XCTAssertNil(store.conversation(for: target).error)
        messageCounts = [:]
        store.apply(.textDelta(target, messageID: "live-b", text: " post-reconnect", sequence: 9_010))
        try await pump(15)
        XCTAssertGreaterThan(messageCounts["live-b", default: 0], 0, "Live row after mid-stream reconnect must render new deltas")
        XCTAssertEqual(messageCounts["live-a", default: 0], 0, "Recovered settled row must stay quiet after reconnect")
    }

    /// Regression for #1260 review items 1 & 2: when ONLY NFC `.html` metadata/detail/thumbnail is
    /// confirmed and loaded, a completed -> completed upsert replacing it with NFD must NOT reuse
    /// NFC's confirmed stat, detail, or HTML thumbnail; it must re-stat NFD and, once confirmed,
    /// fetch and render NFD's own thumbnail and open exact NFD UTF-8 bytes.
    func testCompletedHTMLToolNFCtoNFDInvalidatesMetadataDetailAndThumbnail() async throws {
        let releaseWarmUp = try await CompanionHTMLWebKitTestSupport.warmUpAndHold(in: self)
        defer { releaseWarmUp() }

        let nfcHTML = "docs/caf\u{00E9}.html"
        let nfdHTML = "docs/cafe\u{0301}.html"
        XCTAssertEqual(nfcHTML, nfdHTML)
        XCTAssertFalse(nfcHTML.utf8.elementsEqual(nfdHTML.utf8))

        // Verify HTML thumbnail key & state keep NFC and NFD strictly distinct.
        let bodyNFC = "<style>body{margin:0;background:#1e40af;color:white}</style><h1>NFC Preview</h1>"
        let bodyNFD = "<style>body{margin:0;background:#15803d;color:white}</style><h1>NFD Distinct Preview Content</h1>"
        XCTAssertNotEqual(CompanionHTMLThumbnail.key(path: nfcHTML, source: bodyNFC, dark: false),
                          CompanionHTMLThumbnail.key(path: nfdHTML, source: bodyNFC, dark: false))
        var thumbState = CompanionHTMLThumbnailState()
        thumbState.activate("scope")
        let opNFC = try XCTUnwrap(thumbState.begin("file:\(nfcHTML):false"))
        XCTAssertTrue(thumbState.finish(opNFC, result: .init(status: .rendered, snapshot: Data([1]))))
        XCTAssertNotNil(thumbState.cached("file:\(nfcHTML):false"))
        XCTAssertNil(thumbState.cached("file:\(nfdHTML):false"), "NFC HTML thumbnail cache entry must not answer for NFD")

        let mock = ObservationContentMockService()
        // Seed ONLY NFC initially — NFD is NOT confirmed.
        mock.confirmedPaths = [nfcHTML]
        mock.htmlBodiesByRawPath = [
            CompanionRawPath(nfcHTML): bodyNFC,
            CompanionRawPath(nfdHTML): bodyNFD,
        ]
        let store = CompanionStore(service: mock)
        let target = CompanionPreviewService.target
        var hosts = CompanionPreviewService.hosts(now: .now)
        for index in hosts.indices { hosts[index].richContentAvailable = true }
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let toolNFC = CompanionTool(id: "html-raw-tool", name: "Write", summary: "write", output: "Wrote `\(nfcHTML)`", state: .completed)
        store.transcriptExpansion(for: target).state(key: "activity:tool:html-raw-tool").open = true
        store.apply(.timeline(target, items: [.tool(toolNFC)], sequence: 10_000, reset: true, sessionID: "html-raw-sess"))

        var opened: [CompanionContentReference] = []
        var latestOpen: (@MainActor () -> Void)?
        var latestBytes: [UInt8] = []
        var capturedPresenter: CompanionContentPresenter?
        let oldChipProbe = CompanionContentChipProbe.record
        CompanionContentChipProbe.record = { reference, open, _ in
            if reference.label == nfcHTML {
                latestOpen = open
                latestBytes = Array(reference.label.utf8)
            }
        }
        let previewAction = CompanionRootContentPreviewAction(
            open: { opened.append($0.reference) },
            dismissForTarget: { _ in }
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }
        .environment(\.companionRootContentPreview, previewAction)
        .environment(\.companionContentPresenterProbe, { t, p in if t == target { capturedPresenter = p } })
        .environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionContentChipProbe.record = oldChipProbe
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        // Wait for NFC chip to confirm, fetch HTML thumbnail, and record its detail.
        for _ in 0..<240 {
            window.layoutIfNeeded()
            if latestBytes == Array(nfcHTML.utf8),
               mock.htmlReadRawPaths.contains(CompanionRawPath(nfcHTML)),
               capturedPresenter?.rawDetails[CompanionRawPath("file:\(nfcHTML)")] != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(latestBytes, Array(nfcHTML.utf8), "Initial NFC HTML chip must mount")
        XCTAssertTrue(mock.htmlReadRawPaths.contains(CompanionRawPath(nfcHTML)), "Initial NFC HTML thumbnail must read NFC path")
        XCTAssertNotNil(capturedPresenter?.rawDetails[CompanionRawPath("file:\(nfcHTML)")], "NFC detail must populate")
        XCTAssertNil(capturedPresenter?.rawDetails[CompanionRawPath("file:\(nfdHTML)")], "NFD detail must not inherit NFC entry")

        // Step 1: Completed -> completed upsert to NFD while ONLY NFC is confirmed.
        // NFD must trigger its own stat request and must NOT be authorized by NFC's positive cache entry.
        mock.statRequestedRawPaths.removeAll()
        let toolNFD = CompanionTool(id: "html-raw-tool", name: "Write", summary: "write", output: "Wrote `\(nfdHTML)`", state: .completed)
        store.apply(.upsert(target, .tool(toolNFD), sequence: 10_001))
        for _ in 0..<100 {
            window.layoutIfNeeded()
            if mock.statRequestedRawPaths.contains(CompanionRawPath(nfdHTML)) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(mock.statRequestedRawPaths.contains(CompanionRawPath(nfdHTML)),
                      "Replacing NFC with NFD must trigger a fresh statFiles request for exact NFD bytes")
        // Give stat miss a few frames to settle and verify NFD is NOT confirmed and NOT read as HTML.
        for _ in 0..<15 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(capturedPresenter?.fileStats.contains(CompanionRawPath(nfdHTML)) ?? true,
                       "Unconfirmed NFD path must never be authorized by NFC's cached stat positive")
        XCTAssertFalse(mock.htmlReadRawPaths.contains(CompanionRawPath(nfdHTML)),
                       "Unconfirmed NFD path must not fetch HTML thumbnail")

        // Step 2: Now confirm NFD on the desktop and re-deliver the completed NFD tool (or running->completed).
        mock.confirmedPaths = [nfcHTML, nfdHTML]
        store.apply(.upsert(target, .tool(.init(id: "html-raw-tool", name: "Write", summary: "write", output: "Writing `\(nfdHTML)`", state: .running)), sequence: 10_002))
        store.apply(.upsert(target, .tool(toolNFD), sequence: 10_003))
        for _ in 0..<240 {
            window.layoutIfNeeded()
            if latestBytes == Array(nfdHTML.utf8),
               mock.htmlReadRawPaths.contains(CompanionRawPath(nfdHTML)),
               capturedPresenter?.rawDetails[CompanionRawPath("file:\(nfdHTML)")] != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(latestBytes, Array(nfdHTML.utf8), "Confirmed NFD HTML chip must mount with NFD bytes")
        XCTAssertTrue(mock.htmlReadRawPaths.contains(CompanionRawPath(nfdHTML)),
                      "Confirmed NFD HTML chip must fetch HTML thumbnail using exact NFD UTF-8 path")
        XCTAssertEqual(capturedPresenter?.rawDetails[CompanionRawPath("file:\(nfdHTML)")]?.status,
                       CompanionContent(kind: "text", name: nfdHTML, mimeType: "text/html", size: bodyNFD.utf8.count, text: bodyNFD).sizeLabel,
                       "NFD detail must reflect NFD's own file size rather than NFC's")
        try XCTUnwrap(latestOpen)()
        XCTAssertEqual(Array(try XCTUnwrap(opened.last).label.utf8), Array(nfdHTML.utf8),
                       "Opening the updated HTML chip must pass exact NFD UTF-8 bytes")
    }

    /// Regression for #1260 review item 3: canonically equal NFC -> NFD links in routed messages
    /// encode to different percent-encoded URLs (`caf%C3%A9` vs `cafe%CC%81`) and must update on both
    /// `CompanionRoutedFragmentView -> CompanionSentPartView -> CompanionRichText` and
    /// `CompanionSentPartsView -> CompanionSentPartView -> CompanionMarkdown.literal`.
    func testRoutedMessageLinkTargetUpdatesFromNFCtoNFD() async throws {
        let nfcURL = "https://example.test/caf\u{00E9}"
        let nfdURL = "https://example.test/cafe\u{0301}"
        XCTAssertEqual(nfcURL, nfdURL)
        XCTAssertFalse(nfcURL.utf8.elementsEqual(nfdURL.utf8))

        let mock = ObservationContentMockService()
        let store = CompanionStore(service: mock)
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        // Message 1: confirmed routed message -> rendered via CompanionRoutedFragmentView -> CompanionSentPartView -> CompanionRichText (sender != nil) & literal (sender == nil).
        let sender = CompanionRoutedMessagePart.Sender(agentID: "peer-1", name: "Peer")
        let routedNFC = CompanionMessage(
            id: "routed-link-1", role: .user, text: "", delivery: .confirmed, source: "group_project",
            routed: [
                .init(sender: sender, text: "Check \(nfcURL)"),
                .init(sender: nil, text: "Also \(nfcURL)"),
            ]
        )
        // Message 2: sending routed message -> stays as .item(.message) -> rendered via CompanionMessageView -> CompanionSentPartsView -> CompanionSentPartView.
        let sentPartsNFC = CompanionMessage(
            id: "routed-link-2", role: .user, text: "", delivery: .sending, source: "group_project",
            routed: [.init(sender: nil, text: "Pending \(nfcURL)")]
        )
        store.apply(.timeline(target, items: [.message(routedNFC), .message(sentPartsNFC)], sequence: 11_000, reset: true, sessionID: "routed-link-sess"))

        var latestURLsByKey: [String: [String]] = [:]
        let oldLinkProbe = CompanionRoutedLinkProbe.record
        CompanionRoutedLinkProbe.record = { key, urls in
            latestURLsByKey[key] = urls
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionRoutedLinkProbe.record = oldLinkProbe
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let keyRich = "routed:routed-link-1:0"
        let keyLiteral = "literal:routed-link-1:1"
        let keySentParts = "literal:routed-link-2:0"
        for _ in 0..<80 {
            window.layoutIfNeeded()
            if latestURLsByKey[keyRich] != nil, latestURLsByKey[keyLiteral] != nil, latestURLsByKey[keySentParts] != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(latestURLsByKey[keyRich], ["https://example.test/caf%C3%A9"])
        XCTAssertEqual(latestURLsByKey[keyLiteral], ["https://example.test/caf%C3%A9"])
        XCTAssertEqual(latestURLsByKey[keySentParts], ["https://example.test/caf%C3%A9"])

        // Replace both routed messages with canonically equal NFD URLs.
        let routedNFD = CompanionMessage(
            id: "routed-link-1", role: .user, text: "", delivery: .confirmed, source: "group_project",
            routed: [
                .init(sender: sender, text: "Check \(nfdURL)"),
                .init(sender: nil, text: "Also \(nfdURL)"),
            ]
        )
        let sentPartsNFD = CompanionMessage(
            id: "routed-link-2", role: .user, text: "", delivery: .sending, source: "group_project",
            routed: [.init(sender: nil, text: "Pending \(nfdURL)")]
        )
        store.apply(.upsert(target, .message(routedNFD), sequence: 11_001))
        store.apply(.upsert(target, .message(sentPartsNFD), sequence: 11_002))
        for _ in 0..<80 {
            window.layoutIfNeeded()
            if latestURLsByKey[keyRich] == ["https://example.test/cafe%CC%81"],
               latestURLsByKey[keyLiteral] == ["https://example.test/cafe%CC%81"],
               latestURLsByKey[keySentParts] == ["https://example.test/cafe%CC%81"] {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(latestURLsByKey[keyRich], ["https://example.test/cafe%CC%81"],
                       "CompanionRoutedFragmentView -> CompanionSentPartView -> CompanionRichText must update NFC -> NFD link URL")
        XCTAssertEqual(latestURLsByKey[keyLiteral], ["https://example.test/cafe%CC%81"],
                       "CompanionRoutedFragmentView -> CompanionSentPartView literal text must update NFC -> NFD link URL")
        XCTAssertEqual(latestURLsByKey[keySentParts], ["https://example.test/cafe%CC%81"],
                       "CompanionSentPartsView -> CompanionSentPartView must update NFC -> NFD link URL")
    }

    /// Missed-update coverage for #1149: rows added, reordered, removed, and finished, plus
    /// streaming slice count growing (1 -> 2+) and shrinking (2+ -> 1) mid-stream, and mid-stream
    /// approvals arriving while earlier settled rows remain at 0 rebuilds.
    func testRowLifecycleSliceGrowthAndMidStreamApprovalsUpdateWithoutRebuildingSettledRows() async throws {
        let service = CompanionPreviewService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        var hosts = CompanionPreviewService.hosts(now: .now)
        for h in hosts.indices {
            for p in hosts[h].projects.indices {
                for a in hosts[h].projects[p].agents.indices where hosts[h].projects[p].agents[a].id == target {
                    hosts[h].projects[p].agents[a].capabilities.insert(.approve)
                    hosts[h].projects[p].agents[a].capabilities.insert(.removeQueued)
                }
            }
        }
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let rowA = CompanionMessage(id: "life-row-a", role: .assistant, text: "Row A settled content.")
        let rowB = CompanionMessage(id: "life-row-b", role: .assistant, text: "Row B settled content.")
        let streamMsg = CompanionMessage(id: "life-grow", role: .assistant, text: "Opening line.", isStreaming: true)
        store.apply(.timeline(target, items: [.message(rowA), .message(rowB), .message(streamMsg)],
                              sequence: 10_000, reset: true, sessionID: "lifecycle-1149"))

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
        var messageCounts: [String: Int] = [:]
        var sectionCounts = 0
        var approvalAvailability: [String: Bool] = [:]
        let oldMsg = CompanionConversationBuildProbe.recordMessage
        let oldSec = CompanionConversationBuildProbe.recordSettledSection
        let oldAction = CompanionTranscriptActionProbe.record
        CompanionConversationBuildProbe.recordMessage = { messageCounts[$0, default: 0] += 1 }
        CompanionConversationBuildProbe.recordSettledSection = { observed, _ in
            if observed == target { sectionCounts += 1 }
        }
        CompanionTranscriptActionProbe.record = { observed, itemID, availability in
            guard observed == target else { return }
            if case .approval(let canRespond) = availability { approvalAvailability[itemID] = canRespond }
        }
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionConversationBuildProbe.recordMessage = oldMsg
            CompanionConversationBuildProbe.recordSettledSection = oldSec
            CompanionTranscriptActionProbe.record = oldAction
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        func waitFor(_ predicate: () -> Bool) async throws {
            for _ in 0..<120 {
                window.layoutIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        func settle() async throws {
            var lastMessages = messageCounts, lastSections = sectionCounts, quiet = 0
            for _ in 0..<120 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                if lastMessages == messageCounts && lastSections == sectionCounts { quiet += 1 } else { quiet = 0 }
                lastMessages = messageCounts; lastSections = sectionCounts
                if quiet >= 15 { return }
            }
        }
        try await waitFor {
            bookmark.viewport.frames["message:life-row-a"] != nil
                && bookmark.viewport.frames["message:life-row-b"] != nil
                && bookmark.viewport.frames["message:life-grow"] != nil
        }
        try await settle()

        // 1. Streaming row grows from 1 slice to 2+ slices mid-stream: new slices mount vertically,
        //    while settled rows A and B stay at 0 rebuilds.
        messageCounts = [:]
        let multiSliceText = (1...24).map {
            "Paragraph \($0) expanding the live streaming message well past a single slice budget so a second slice mounts mid-stream."
        }.joined(separator: "\n\n")
        store.apply(.textDelta(target, messageID: "life-grow", text: "\n\n" + multiSliceText, sequence: 10_001))
        try await waitFor {
            bookmark.viewport.frames.keys.contains { $0.hasPrefix("message:life-grow#") }
        }
        try await settle()
        let grownSlices = bookmark.viewport.frames.keys
            .filter { $0 == "message:life-grow" || $0.hasPrefix("message:life-grow#") }
            .sorted()
        XCTAssertGreaterThan(grownSlices.count, 1, "Long streaming text must mount additional slice rows mid-stream")
        var prevUpper: Double = -.infinity
        for id in grownSlices {
            let range = try XCTUnwrap(bookmark.viewport.frames[id])
            XCTAssertGreaterThanOrEqual(range.lowerBound, prevUpper - 1, "Streaming slices must stack vertically without overlap")
            prevUpper = range.upperBound
        }
        XCTAssertEqual(messageCounts["life-row-a", default: 0], 0, "Slice growth must not rebuild settled row A")
        XCTAssertEqual(messageCounts["life-row-b", default: 0], 0, "Slice growth must not rebuild settled row B")

        // 2. Replacement snapshot shrinks streaming row back to 1 slice: extra slice frames disappear.
        store.apply(.upsert(target, .message(.init(id: "life-grow", role: .assistant, text: "Short replacement.", isStreaming: true)), sequence: 10_002))
        try await waitFor {
            !bookmark.viewport.frames.keys.contains { $0.hasPrefix("message:life-grow#") }
                && bookmark.viewport.frames["message:life-grow"] != nil
        }
        XCTAssertFalse(bookmark.viewport.frames.keys.contains { $0.hasPrefix("message:life-grow#") },
                       "Shrinking a streaming reply back to 1 slice must remove extra slice rows")

        // 3. Approval arriving mid-stream mounts and reflects live canRespond without rebuilding settled rows.
        messageCounts = [:]
        let midApproval = CompanionApproval(id: "mid-stream-ap", toolName: "Bash", summary: "Run check",
                                            title: "Allow check", detail: nil, resolution: .pending, options: [])
        store.apply(.upsert(target, .approval(midApproval), sequence: 10_003))
        try await waitFor {
            bookmark.viewport.frames["approval:mid-stream-ap"] != nil && approvalAvailability["mid-stream-ap"] == true
        }
        XCTAssertNotNil(bookmark.viewport.frames["approval:mid-stream-ap"], "Mid-stream approval must mount")
        XCTAssertEqual(approvalAvailability["mid-stream-ap"], true, "Mid-stream approval must be actionable")
        XCTAssertEqual(messageCounts["life-row-a", default: 0], 0, "Mid-stream approval must not rebuild settled row A")

        // 4. Finish streaming row, then verify reordering and removing rows updates frames in exact order.
        store.apply(.streamFinished(target, messageID: "life-grow", sequence: 10_004))
        try await waitFor { store.conversation(for: target).lastMessage(withID: "life-grow")?.isStreaming == false }
        store.apply(.timeline(target, items: [.message(rowB), .message(rowA)],
                              sequence: 10_005, reset: true, sessionID: "lifecycle-1149"))
        try await waitFor {
            guard let frameB = bookmark.viewport.frames["message:life-row-b"],
                  let frameA = bookmark.viewport.frames["message:life-row-a"] else { return false }
            return frameB.lowerBound < frameA.lowerBound && bookmark.viewport.frames["approval:mid-stream-ap"] == nil
        }
        let frameB = try XCTUnwrap(bookmark.viewport.frames["message:life-row-b"])
        let frameA = try XCTUnwrap(bookmark.viewport.frames["message:life-row-a"])
        XCTAssertLessThan(frameB.lowerBound, frameA.lowerBound, "Reordered rows must render in their new vertical order")
        XCTAssertNil(bookmark.viewport.frames["approval:mid-stream-ap"], "Removed rows must leave the transcript")
        XCTAssertNil(bookmark.viewport.frames["message:life-grow"], "Removed streaming row must leave the transcript")
        _ = sectionCounts
    }

    /// Missed-update coverage for #1149: retry/remove-queued actions, theme changes, older-history
    /// loading, pinned scrolling during streaming, jump-to-latest, and decision chat jump into the
    /// equatable transcript section.
    func testActionsThemeOlderHistoryPinnedStreamAndJumpsPropagateThroughEquatableSection() async throws {
        let service = CompanionPreviewService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        var hosts = CompanionPreviewService.hosts(now: .now)
        func setRemoveQueued(_ allowed: Bool) {
            for h in hosts.indices {
                for p in hosts[h].projects.indices {
                    for a in hosts[h].projects[p].agents.indices where hosts[h].projects[p].agents[a].id == target {
                        if allowed { hosts[h].projects[p].agents[a].capabilities.insert(.removeQueued) }
                        else { hosts[h].projects[p].agents[a].capabilities.remove(.removeQueued) }
                    }
                }
            }
            store.apply(.hosts(hosts))
        }
        setRemoveQueued(false)
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let totalHistory = CompanionTimelineWindow.pageSize + 10
        var initialItems: [CompanionTimelineItem] = (0..<totalHistory).map { idx in
            .message(.init(id: "hist-\(idx)", role: .assistant,
                           text: "History entry \(idx) with enough text to ensure the transcript scrolls beyond one screen height."))
        }
        initialItems.append(.message(.init(id: "failed-msg", role: .user, text: "Failed prompt", delivery: .failed("Offline"))))
        initialItems.append(.message(.init(id: "queued-msg", role: .user, text: "Queued prompt", queueState: .queued)))
        initialItems.append(.message(.init(id: "pin-stream", role: .assistant, text: "Streaming reply", isStreaming: true)))
        store.apply(.timeline(target, items: initialItems, sequence: 11_000, reset: true, sessionID: "prop-1149"))

        // With `pageSize + 10` history items, `hist-0` starts hidden outside the initial 150-entry window.
        let bookmark = store.readingBookmark(for: target)
        let settledID = "hist-\(totalHistory - 4)"

        let paletteHolder = ObservationPaletteHolder(CompanionPalette(theme: .clubhouse, dark: false))
        let jumpHolder = ObservationJumpHolder()
        var messageCounts: [String: Int] = [:]
        var sectionCounts = 0
        var queuedAvailability: (canRemove: Bool, hasAction: Bool)?
        var latestAction: (@MainActor () -> Void)?
        var positionAction: (@MainActor (Double) -> Void)?
        let oldMsg = CompanionConversationBuildProbe.recordMessage
        let oldSec = CompanionConversationBuildProbe.recordSettledSection
        let oldAction = CompanionTranscriptActionProbe.record
        let oldLatest = CompanionReadingRestoreProbe.latestController
        let oldPos = CompanionReadingRestoreProbe.positionController
        CompanionConversationBuildProbe.recordMessage = { messageCounts[$0, default: 0] += 1 }
        CompanionConversationBuildProbe.recordSettledSection = { observed, _ in
            if observed == target { sectionCounts += 1 }
        }
        CompanionTranscriptActionProbe.record = { observed, itemID, availability in
            guard observed == target, itemID == "queued-msg" else { return }
            if case .queued(let canRemove, let hasAction) = availability {
                queuedAvailability = (canRemove, hasAction)
            }
        }
        CompanionReadingRestoreProbe.latestController = { observed, action in
            if observed == target { latestAction = action }
        }
        CompanionReadingRestoreProbe.positionController = { observed, action in
            if observed == target { positionAction = action }
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 430, height: 600)
        window.rootViewController = UIHostingController(rootView: ObservationDynamicConversationHost(
            store: store, target: target, fallbackAgent: agent, paletteHolder: paletteHolder, jumpHolder: jumpHolder
        ))
        window.makeKeyAndVisible()
        defer {
            CompanionConversationBuildProbe.recordMessage = oldMsg
            CompanionConversationBuildProbe.recordSettledSection = oldSec
            CompanionTranscriptActionProbe.record = oldAction
            CompanionReadingRestoreProbe.latestController = oldLatest
            CompanionReadingRestoreProbe.positionController = oldPos
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        func waitFor(_ predicate: () -> Bool) async throws {
            for _ in 0..<120 {
                window.layoutIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        func settle() async throws {
            var lastMessages = messageCounts, lastSections = sectionCounts, quiet = 0
            for _ in 0..<120 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                if lastMessages == messageCounts && lastSections == sectionCounts { quiet += 1 } else { quiet = 0 }
                lastMessages = messageCounts; lastSections = sectionCounts
                if quiet >= 15 { return }
            }
        }
        try await waitFor {
            bookmark.viewport.frames["message:pin-stream"] != nil
                && bookmark.viewport.metrics?.isAtTrueBottom == true
                && queuedAvailability != nil
        }
        try await settle()
        XCTAssertNil(bookmark.viewport.frames["message:hist-0"], "Precondition: older history starts outside the initial page window")
        XCTAssertNotNil(bookmark.viewport.frames["message:\(settledID)"], "Precondition: recent settled row must be mounted")
        XCTAssertEqual(queuedAvailability?.canRemove, false)
        XCTAssertEqual(queuedAvailability?.hasAction, false)

        // 1. Pinned scrolling during a stream: growing multi-line deltas stay pinned at bottom while
        //    settled rows and the ForEach container stay at 0 rebuilds.
        messageCounts = [:]
        sectionCounts = 0
        for step in 1...4 {
            store.apply(.textDelta(target, messageID: "pin-stream",
                                   text: "\n\nPinned streamed paragraph \(step) growing the transcript viewport.",
                                   sequence: 11_000 + step))
            try await Task.sleep(for: .milliseconds(60))
            window.layoutIfNeeded()
        }
        try await waitFor { bookmark.viewport.metrics?.isAtTrueBottom == true }
        XCTAssertTrue(bookmark.position.followsLatest, "Pinned streaming must remain following latest")
        XCTAssertEqual(bookmark.viewport.metrics?.isAtTrueBottom, true, "Pinned streaming must stay scrolled to the bottom")
        XCTAssertEqual(sectionCounts, 0, "Pinned streaming deltas must not re-evaluate the settled-row ForEach container")
        XCTAssertEqual(messageCounts[settledID, default: 0], 0, "Pinned streaming must not rebuild settled rows")

        // 2. Toggle remove-queued capability and retry availability (`canRetry` via host connection):
        //    mounted queued and failed rows update immediately through the equatable section.
        setRemoveQueued(true)
        try await waitFor { queuedAvailability?.canRemove == true && queuedAvailability?.hasAction == true }
        XCTAssertEqual(queuedAvailability?.canRemove, true, "Granting removeQueued must update mounted queued row")
        XCTAssertEqual(queuedAvailability?.hasAction, true, "Granting removeQueued must expose remove action")

        messageCounts = [:]
        for h in hosts.indices { hosts[h].connection = .offline }
        store.apply(.hosts(hosts))
        try await waitFor { messageCounts["failed-msg", default: 0] > 0 }
        XCTAssertGreaterThan(messageCounts["failed-msg", default: 0], 0,
                             "Disabling canRetry (host offline) must redraw failed message row")
        messageCounts = [:]
        for h in hosts.indices { hosts[h].connection = .connected }
        store.apply(.hosts(hosts))
        try await waitFor { messageCounts["failed-msg", default: 0] > 0 }
        XCTAssertGreaterThan(messageCounts["failed-msg", default: 0], 0,
                             "Re-enabling canRetry (host connected) must redraw failed message row")

        // 3. Theme/palette change propagates through the equatable section to both assistant and user rows.
        messageCounts = [:]
        paletteHolder.palette = CompanionPalette(theme: .clubhouse, dark: true)
        try await waitFor { messageCounts[settledID, default: 0] > 0 && messageCounts["queued-msg", default: 0] > 0 }
        XCTAssertGreaterThan(messageCounts[settledID, default: 0], 0,
                             "Palette environment change must redraw settled assistant rows")
        XCTAssertGreaterThan(messageCounts["queued-msg", default: 0], 0,
                             "Palette environment change must redraw settled user rows")

        // 4. Jump to an older entry outside the initial page window (loading older history + ScrollViewReader jump).
        jumpHolder.jump = .init(itemID: "message:hist-0")
        try await waitFor { bookmark.viewport.frames["message:hist-0"] != nil && !bookmark.position.followsLatest }
        XCTAssertNotNil(bookmark.viewport.frames["message:hist-0"], "Jumping to older history must load and mount hidden entries")
        XCTAssertFalse(bookmark.position.followsLatest, "Jumping to an older message must pause follow-latest")

        // 5. Jump-to-latest returns to following and reaches the true bottom.
        let triggerLatest = try XCTUnwrap(latestAction, "Latest controller must be wired")
        triggerLatest()
        try await waitFor { bookmark.position.followsLatest && bookmark.viewport.metrics?.isAtTrueBottom == true }
        XCTAssertTrue(bookmark.position.followsLatest, "Jump-to-latest must resume following")
        XCTAssertEqual(bookmark.viewport.metrics?.isAtTrueBottom, true, "Jump-to-latest must scroll back to the bottom")
        _ = positionAction
    }
}

@MainActor @Observable private final class ObservationPaletteHolder {
    nonisolated deinit {}
    var palette: CompanionPalette
    init(_ palette: CompanionPalette) { self.palette = palette }
}

@MainActor @Observable private final class ObservationJumpHolder {
    nonisolated deinit {}
    var jump: CompanionDecisionChatJump?
}

private struct ObservationDynamicConversationHost: View {
    let store: CompanionStore
    let target: CompanionTarget
    let fallbackAgent: CompanionAgent
    let paletteHolder: ObservationPaletteHolder
    let jumpHolder: ObservationJumpHolder

    var body: some View {
        NavigationStack {
            CompanionConversationView(
                store: store,
                agent: store.agent(for: target) ?? fallbackAgent,
                debugReadingJump: jumpHolder.jump
            )
        }
        .environment(\.companionPalette, paletteHolder.palette)
        .environment(\.scenePhase, .active)
    }
}

@MainActor private final class ObservationContentMockService: CompanionService {
    nonisolated deinit {}
    let preview = CompanionPreviewService()
    var confirmedPaths: [String] = []
    var statRequestedRawPaths: [CompanionRawPath] = []
    var htmlBody = "<h1>Preview</h1>"
    var htmlBodiesByRawPath: [CompanionRawPath: String] = [:]
    var htmlReadRawPaths: [CompanionRawPath] = []
    var holdNotesDetails = false
    var imageReads = 0
    var htmlReads = 0
    var notesReads = 0
    var notesInFlight = false
    var notesCancelled = false
    var notesCompleted = 0
    var failHistoryError: Error?
    var overrideHistory: CompanionHistory?
    private var notesContinuation: CheckedContinuation<Void, Never>?

    func releaseNotesDetails() {
        let cont = notesContinuation
        notesContinuation = nil
        cont?.resume()
    }

    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        if let failHistoryError { throw failHistoryError }
        if let overrideHistory { return overrideHistory }
        return try await preview.history(for: target)
    }
    func statFiles(_ paths: [String], target: CompanionTarget) async throws -> Set<String> {
        statRequestedRawPaths.append(contentsOf: paths.map(CompanionRawPath.init))
        return Set(paths.filter { path in confirmedPaths.contains(where: { $0.utf8.elementsEqual(path.utf8) }) })
    }
    func resolveLink(_ href: String, target: CompanionTarget) async throws -> CompanionLinkTarget {
        if href.hasSuffix(".html") {
            let body = htmlBodiesByRawPath[CompanionRawPath(href)] ?? htmlBody
            return .file(path: href, name: href, kind: "text", size: body.utf8.count)
        }
        return .file(path: href, name: href, kind: "text", size: 42)
    }
    func content(_ reference: CompanionContentReference, target: CompanionTarget) async throws -> CompanionContent {
        try await content(reference, target: target, maximumBytes: CompanionContent.maximumPreviewBytes)
    }
    func content(_ reference: CompanionContentReference, target: CompanionTarget, maximumBytes: Int) async throws -> CompanionContent {
        switch reference {
        case .image:
            imageReads += 1
            return CompanionContent(kind: "image", name: "shot.png", mimeType: "image/png", size: 64,
                                    bytes: CompanionSampleImage.png(index: 0))
        case .file(let path) where path.hasSuffix(".html"):
            htmlReads += 1
            htmlReadRawPaths.append(CompanionRawPath(path))
            let body = htmlBodiesByRawPath[CompanionRawPath(path)] ?? htmlBody
            return CompanionContent(kind: "text", name: path, mimeType: "text/html", size: body.utf8.count, text: body)
        case .file(let path) where path.hasSuffix("notes.txt"):
            notesReads += 1
            notesInFlight = true
            if holdNotesDetails {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        notesContinuation = cont
                    }
                } onCancel: {
                    Task { @MainActor in
                        self.notesCancelled = true
                        self.releaseNotesDetails()
                    }
                }
            }
            notesInFlight = false
            try Task.checkCancellation()
            notesCompleted += 1
            return CompanionContent(kind: "text", name: path, mimeType: "text/plain", size: 42, text: "Notes content")
        default:
            return try await preview.content(reference, target: target, maximumBytes: maximumBytes)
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

@MainActor @Observable private final class ApprovalExpansionHolder {
    var expansion: CompanionPartExpansion
    init(_ expansion: CompanionPartExpansion) { self.expansion = expansion }
}

private struct EquatableApprovalCardHost: View {
    let holder: ApprovalExpansionHolder
    let approval: CompanionApproval
    let source: CompanionApprovalCard.ActionSource
    let onHeight: (CGFloat) -> Void
    var body: some View {
        CompanionApprovalCard(approval: approval, canRespond: false, expansion: holder.expansion, actionSource: source) { _ in }
            .equatable()
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: { onHeight($0) })
    }
}
