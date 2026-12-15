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
