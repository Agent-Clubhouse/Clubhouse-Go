import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

// MARK: - Gap 1: Share Extension HTML comment parsing

struct CompanionShareHTMLSnippetTests {
    @Test func stripsCommentsContainingGreaterThanWithoutLeakingTrailingText() {
        #expect(CompanionShareHTMLSnippet.plainText(from: "<p>Hello <!-- if a > b -->world</p>") == "Hello world\n")
        #expect(CompanionShareHTMLSnippet.plainText(from: "A<!-- 1 -> 2 > 3 -->B") == "AB")
        #expect(CompanionShareHTMLSnippet.plainText(from: "Before<!-- <script>x</script><p>y</p> -->After") == "BeforeAfter")
        #expect(CompanionShareHTMLSnippet.plainText(from: "<!-- first --><!-- > second -->Visible") == "Visible")
    }

    @Test func handlesUnclosedAbruptAndHeadCommentsSafely() {
        #expect(CompanionShareHTMLSnippet.plainText(from: "<p>Keep</p><!-- unclosed > secret <p>leaked</p>") == "Keep\n")
        #expect(CompanionShareHTMLSnippet.plainText(from: "<!--><p>After</p>") == "After\n")
        #expect(CompanionShareHTMLSnippet.plainText(from: "<!---><p>After</p>") == "After\n")
        #expect(CompanionShareHTMLSnippet.plainText(from: "<!-- a > b --!>OK") == "OK")
        #expect(CompanionShareHTMLSnippet.plainText(from: "<head><!-- </head> --><title>Hidden</title></head><p>Body</p>") == "Body\n")
        #expect(CompanionShareHTMLSnippet.plainText(from: "<script>const s = \"<!--\";</script><p>Shown</p>") == "Shown\n")
    }

    @Test func decodesEntitiesInOnePassWithoutDoubleUnescaping() {
        #expect(CompanionShareHTMLSnippet.plainText(from: "<p>&amp;lt;script&amp;gt; &amp;amp;</p>") == "&lt;script&gt; &amp;\n")
        #expect(CompanionShareHTMLSnippet.plainText(from: "<p>&lt;!-- not a comment --&gt;</p>") == "<!-- not a comment -->\n")
        #expect(CompanionShareHTMLSnippet.plainText(from: "A&nbsp;&quot;B&quot;&apos;C&#39;") == "A \"B\"'C'")
    }

    @Test func handlesManyUnmatchedAngleBracketsLinearly() {
        let noisy = String(repeating: "<", count: 40_000) + "<p>End</p>"
        #expect(CompanionShareHTMLSnippet.plainText(from: noisy) == "End\n")
        let unclosed = "Start" + String(repeating: "<!-- > ", count: 10_000)
        #expect(CompanionShareHTMLSnippet.plainText(from: unclosed) == "Start")
    }
}

// MARK: - Gap 2: QueueState delivery_unknown vs definite failed & terminal fence

struct CompanionQueueDeliveryUnknownParityTests {
    private func event(_ type: String, _ seq: Int64, _ data: [String: AnnexJSON] = [:], session: String = "s1") -> AnnexJSON {
        .object(["sessionId": .string(session), "seq": .integer(seq), "ts": .integer(1_700_000_000_000 + seq),
                 "type": .string(type), "data": .object(data)])
    }

    private func user(_ id: String, _ seq: Int64, delivery: String = "queued", text: String = "Hi") -> AnnexJSON {
        event("user_message", seq, [
            "messageId": .string(id), "source": .string("annex"), "delivery": .string(delivery),
            "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
        ])
    }

    private func queueState(_ seq: Int64, ids: [String], status: String, waiting: [String] = [],
                            reason: String? = nil, durable: Bool? = nil) -> AnnexJSON {
        var transition: [String: AnnexJSON] = [
            "messageIds": .array(ids.map(AnnexJSON.string)),
            "status": .string(status),
        ]
        if let reason { transition["reason"] = .string(reason) }
        if let durable { transition["durable"] = .bool(durable) }
        return event("queue_state", seq, [
            "queuedMessageIds": .array(waiting.map(AnnexJSON.string)),
            "transition": .object(transition),
        ])
    }

    private func message(_ id: String, in projector: CompanionChatProjector) -> CompanionMessage? {
        for item in projector.items {
            if case .message(let m) = item, m.id == id { return m }
        }
        return nil
    }

    @Test func normalizesWireDeliveryUnknownDistinctFromDefiniteFailed() {
        #expect(CompanionChatProjector.normalizeQueueTransition(.object([
            "status": .string("failed"), "reason": .string("delivery_unknown")
        ])) == .deliveryUnknown(durable: true))
        #expect(CompanionChatProjector.normalizeQueueTransition(.object([
            "status": .string("failed"), "reason": .string("delivery_unknown"), "durable": .bool(false)
        ])) == .deliveryUnknown(durable: false))
        #expect(CompanionChatProjector.normalizeQueueTransition(.object([
            "status": .string("delivery_unknown"), "durable": .bool(false)
        ])) == .deliveryUnknown(durable: false))
        #expect(CompanionChatProjector.normalizeQueueTransition(.object([
            "status": .string("failed")
        ])) == .failed)
    }

    @Test func deliveryUnknownIsTerminalAndFencesLaterTransitionsAcrossWireAndDirectForms() {
        for useWireForm in [false, true] {
            var p = CompanionChatProjector()
            p.apply(event("session_started", 1, ["capabilities": .object(["queue": .string("client")])]))
            p.apply(user("q1", 2)); p.apply(user("q2", 3))
            p.apply(queueState(4, ids: ["q1"], status: "dispatching", waiting: ["q2"]))
            if useWireForm {
                p.apply(queueState(5, ids: ["q1"], status: "failed", waiting: ["q2"], reason: "delivery_unknown"))
            } else {
                p.apply(queueState(5, ids: ["q1"], status: "delivery_unknown", waiting: ["q2"]))
            }
            #expect(message("q1", in: p)?.queueState == .deliveryUnknown(durable: true))

            // Every non-unknown transition, membership list, turn, and session end must leave q1 delivery_unknown.
            p.apply(queueState(6, ids: ["q1"], status: "queued", waiting: ["q1", "q2"]))
            p.apply(queueState(7, ids: ["q1"], status: "dispatching", waiting: ["q2"]))
            p.apply(queueState(8, ids: ["q1"], status: "delivered", waiting: ["q2"]))
            p.apply(queueState(9, ids: ["q1"], status: "failed", waiting: ["q2"]))
            p.apply(event("turn_started", 10, ["trigger": .string("prompt")]))
            p.apply(event("turn_ended", 11, ["stopReason": .string("end_turn")]))
            p.apply(event("session_ended", 12, ["reason": .string("process_exit")]))

            #expect(message("q1", in: p)?.queueState == .deliveryUnknown(durable: true))
            #expect(message("q2", in: p)?.queueState == .failed)
            #expect(p.queuedMessageIDs.isEmpty)
        }
    }

    @Test func deliveryUnknownDurabilityUpgradesOnlyFromUnsavedToDurableAndSurvivesSessionEnd() {
        var p = CompanionChatProjector()
        p.apply(event("session_started", 1, ["capabilities": .object(["queue": .string("client")])]))
        p.apply(user("q1", 2)); p.apply(user("q2", 3))
        p.apply(queueState(4, ids: ["q1"], status: "failed", waiting: ["q2"], reason: "delivery_unknown", durable: false))
        #expect(message("q1", in: p)?.queueState == .deliveryUnknown(durable: false))

        // Session end leaves unsaved delivery_unknown intact (never downgraded to failed), while q2 settles to failed.
        p.apply(event("session_ended", 5, ["reason": .string("stopped")]))
        #expect(message("q1", in: p)?.queueState == .deliveryUnknown(durable: false))
        #expect(message("q2", in: p)?.queueState == .failed)

        // Durable commit upgrades unsaved -> durable; a later unsaved event never downgrades durable -> unsaved.
        p.apply(queueState(6, ids: ["q1"], status: "delivery_unknown"))
        #expect(message("q1", in: p)?.queueState == .deliveryUnknown(durable: true))
        p.apply(queueState(7, ids: ["q1"], status: "delivery_unknown", durable: false))
        #expect(message("q1", in: p)?.queueState == .deliveryUnknown(durable: true))
    }

    @Test func removalClearsQueueWithoutErasingDeliveryUnknownTimelineRow() {
        var p = CompanionChatProjector()
        p.apply(event("session_started", 1, ["capabilities": .object(["queue": .string("client")])]))
        p.apply(user("q1", 2)); p.apply(user("q2", 3))
        p.apply(queueState(4, ids: ["q1"], status: "delivery_unknown", waiting: ["q2"]))
        p.apply(queueState(5, ids: ["q1", "q2"], status: "removed", waiting: []))
        #expect(p.queuedMessageIDs.isEmpty)
        #expect(message("q1", in: p)?.queueState == .deliveryUnknown(durable: true))
        #expect(message("q2", in: p) == nil)
    }

    @Test func explicitDeliveredFailedAndRemovedTerminalStatesDoNotRegress() {
        var p = CompanionChatProjector()
        p.apply(event("session_started", 1, ["capabilities": .object(["queue": .string("client")])]))
        p.apply(user("d", 2)); p.apply(user("f", 3)); p.apply(user("r", 4))
        p.apply(queueState(5, ids: ["d"], status: "delivered", waiting: ["f", "r"]))
        p.apply(queueState(6, ids: ["f"], status: "failed", waiting: ["r"]))
        p.apply(queueState(7, ids: ["r"], status: "removed", waiting: []))

        // Stale transitions and snapshots listing these terminal IDs must not regress them.
        p.apply(queueState(8, ids: ["d", "f", "r"], status: "queued", waiting: ["d", "f", "r"]))
        p.apply(queueState(9, ids: ["d", "f"], status: "dispatching", waiting: []))
        p.apply(queueState(10, ids: ["f"], status: "delivered", waiting: []))
        p.apply(queueState(11, ids: ["d"], status: "failed", waiting: []))
        p.applyQueueSnapshot(.object(["queueStateSeq": .integer(12), "queuedMessageIds": .array([.string("d"), .string("f"), .string("r")])]))

        #expect(message("d", in: p)?.queueState == .delivered)
        #expect(message("f", in: p)?.queueState == .failed)
        #expect(message("r", in: p) == nil)
        #expect(p.queuedMessageIDs.isEmpty)
    }

    @MainActor @Test func timelineFoldingKeepsDeliveryUnknownRowsVisible() {
        let short = CompanionRoutedMessagePart(sender: .init(name: "Builder"), text: "Done")
        for state in [CompanionMessage.QueueState.deliveryUnknown(durable: true), .deliveryUnknown(durable: false)] {
            let item = CompanionTimelineItem.message(.init(id: "b", role: .user, text: "raw", delivery: .confirmed,
                                                           queueState: state, source: "mcp", routed: [short]))
            let rows = CompanionTimelineFolding.rows(for: [item])
            #expect(rows.count == 1 && rows[0].id == "message:b")
        }
    }
}

// MARK: - Gap 3: CompanionStore echo fallback tightening

@MainActor struct CompanionStoreEchoTighteningTests {
    private func makeStore(status: CompanionAgentStatus) -> (CompanionStore, CompanionTarget) {
        let target = CompanionTarget(hostID: "h1", projectID: "p1", agentID: "a1")
        let agent = CompanionAgent(id: target, name: "Agent", subtitle: "", status: status, capabilities: [.chat, .wake])
        let host = CompanionHost(id: "h1", name: "Mac", endpoint: "local", connection: .connected,
                                 projects: [.init(id: "p1", name: "Proj", agents: [agent], path: "/p")], canControl: true)
        let store = CompanionStore(service: CompanionPreviewService())
        store.hosts = [host]
        return (store, target)
    }

    @Test func preExistingHistoryMessageNeverSuppressesANewLocalSend() {
        let (store, target) = makeStore(status: .sleeping)
        let older = CompanionTimelineItem.message(.init(id: "old-1", role: .user, text: "Check the report"))
        store.apply(.timeline(target, items: [older], sequence: 1, reset: true, sessionID: "s1"))

        let local = CompanionTimelineItem.message(.init(id: "local-1", role: .user, text: "Check the report",
                                                        delivery: .sending, clientCommandID: "cmd-1"))
        store.apply(.upsert(target, local, sequence: nil))
        #expect(store.conversation(for: target).items.map(\.id) == ["message:old-1", "message:local-1"])

        // A timeline refresh that still only has the pre-existing message must keep local-1 intact.
        let reply = CompanionTimelineItem.message(.init(id: "a-1", role: .assistant, text: "Working"))
        store.apply(.timeline(target, items: [older, reply], sequence: 2, reset: false, sessionID: "s1"))
        #expect(store.conversation(for: target).items.map(\.id) == ["message:old-1", "message:a-1", "message:local-1"])
    }

    @Test func oneUntaggedEchoConsumesAtMostOneOfTwoDuplicateLocalSends() {
        let (store, target) = makeStore(status: .sleeping)
        let first = CompanionTimelineItem.message(.init(id: "local-1", role: .user, text: "hello",
                                                        delivery: .accepted, clientCommandID: "cmd-1"))
        let second = CompanionTimelineItem.message(.init(id: "local-2", role: .user, text: "hello",
                                                         delivery: .accepted, clientCommandID: "cmd-2"))
        store.apply(.timeline(target, items: [first, second], sequence: 1, reset: true, sessionID: "s1"))

        // One newly arrived untagged wake echo via upsert consumes only local-1, leaving local-2 pending.
        store.apply(.upsert(target, .message(.init(id: "server-1", role: .user, text: "hello")), sequence: 2))
        #expect(store.conversation(for: target).items.map(\.id) == ["message:local-2", "message:server-1"])

        // Same 1-to-1 invariant on .timeline with two pending sends and one new untagged echo.
        let (store2, target2) = makeStore(status: .sleeping)
        store2.apply(.timeline(target2, items: [first, second], sequence: 1, reset: true, sessionID: "s1"))
        store2.apply(.timeline(target2, items: [.message(.init(id: "server-1", role: .user, text: "hello"))],
                               sequence: 2, reset: false, sessionID: "s1"))
        #expect(store2.conversation(for: target2).items.map(\.id) == ["message:server-1", "message:local-2"])
    }

    @Test func runningChatDoesNotSuppressPhoneSendUsingAnUntaggedOtherDeviceMessage() {
        let (store, target) = makeStore(status: .working)
        let local = CompanionTimelineItem.message(.init(id: "local-1", role: .user, text: "Check the report",
                                                        delivery: .sending, clientCommandID: "send-second"))
        store.apply(.timeline(target, items: [local], sequence: 1, reset: true, sessionID: "s1"))

        // Another device / desktop posts an untagged message with identical text in the running chat.
        store.apply(.upsert(target, .message(.init(id: "desktop-1", role: .user, text: "Check the report")), sequence: 2))
        #expect(store.conversation(for: target).items.map(\.id) == ["message:local-1", "message:desktop-1"])

        // When our own tagged echo arrives, it replaces only local-1 cleanly.
        store.apply(.upsert(target, .message(.init(id: "sent-2", role: .user, text: "Check the report",
                                                   clientCommandID: "send-second")), sequence: 3))
        #expect(store.conversation(for: target).items.map(\.id) == ["message:desktop-1", "message:sent-2"])
    }

    @Test func failedLocalSendAndUpdatedExistingMessageNeverTriggerEchoSuppression() {
        let (store, target) = makeStore(status: .sleeping)
        let existing = CompanionTimelineItem.message(.init(id: "m-1", role: .user, text: "hello"))
        let failed = CompanionTimelineItem.message(.init(id: "local-fail", role: .user, text: "hello",
                                                         delivery: .failed("Rejected"), clientCommandID: "cmd-fail"))
        let pending = CompanionTimelineItem.message(.init(id: "local-ok", role: .user, text: "hello",
                                                          delivery: .sending, clientCommandID: "cmd-ok"))
        store.apply(.timeline(target, items: [existing, failed, pending], sequence: 1, reset: true, sessionID: "s1"))

        // Upserting an existing message id must not suppress pending or failed local sends.
        store.apply(.upsert(target, .message(.init(id: "m-1", role: .user, text: "hello")), sequence: 2))
        #expect(store.conversation(for: target).items.map(\.id) == ["message:m-1", "message:local-fail", "message:local-ok"])

        // A genuinely new untagged echo matches pending, never the definitely failed send.
        store.apply(.upsert(target, .message(.init(id: "m-2", role: .user, text: "hello")), sequence: 3))
        #expect(store.conversation(for: target).items.map(\.id) == ["message:m-1", "message:local-fail", "message:m-2"])
    }
}

// MARK: - Gap 4: App updates, Usage summary, and Voice after-call parity

@MainActor struct CompanionUpdatesUsageVoiceParityTests {
    @Test func appUpdateCanBeRequestedWhenDispatcherIsOffIfControlIsEnabled() {
        var host = CompanionHost(id: "mac", name: "Studio", endpoint: "local", connection: .connected, projects: [])
        host.canControl = true
        host.appUpdate = AnnexAppUpdate(state: .ready, currentVersion: "1.0.0", availableVersion: "1.1.0")
        host.dispatcher = CompanionDispatcher(enabled: false, agent: nil)

        #expect(host.hasAppUpdateAffordance)
        #expect(host.canRequestAppUpdate, "Desktop owns human update requests (__app__) even when Dispatcher is off")

        host.dispatcher = nil
        #expect(host.canRequestAppUpdate)

        host.canControl = false
        #expect(!host.hasAppUpdateAffordance)
        #expect(!host.canRequestAppUpdate)
    }

    @Test func usageSummaryDecodesCoverageStartAndPartialHistoryInParityWithDesktop() throws {
        func decode(extra: String, linesRecorded: Bool = true) throws -> CompanionUsageSummary {
            let json = """
            {"days":7,"since":"2026-12-16","providers":[],"roles":[],"otherProviders":[],"noLines":false,"linesRecorded":\(linesRecorded)\(extra)}
            """
            let raw = try JSONDecoder().decode(AnnexJSON.self, from: Data(json.utf8))
            return try CompanionUsageSummary(json: raw)
        }

        let lead = "Some turns since 2026-12-16 (UTC) may be missing, so these totals are a lower bound."
        let gap = " Usage history has no known gap from 2026-12-22 (UTC). Turns recorded before then are still counted."

        let withGap = try decode(extra: #","coverageStart":"2026-12-22","partialHistory":true"#)
        #expect(withGap.coverageStart == "2026-12-22" && withGap.partialHistory == true)
        #expect(withGap.periodText == "Since 2026-12-16 (UTC) · partial")
        #expect(withGap.partialHistoryText == lead + gap)

        let startsOnSince = try decode(extra: #","coverageStart":"2026-12-16","partialHistory":true"#)
        #expect(startsOnSince.partialHistoryText == lead)

        let startsBeforeSince = try decode(extra: #","coverageStart":"2026-12-01","partialHistory":true"#)
        #expect(startsBeforeSince.partialHistoryText == lead)

        let noCoverageStart = try decode(extra: #","partialHistory":true"#)
        #expect(noCoverageStart.coverageStart == nil && noCoverageStart.partialHistoryText == lead)

        let recordingOff = try decode(extra: #","coverageStart":"2026-12-22","partialHistory":true"#, linesRecorded: false)
        #expect(recordingOff.partialHistoryText == lead)

        let complete = try decode(extra: #","coverageStart":"2026-12-01","partialHistory":false"#)
        #expect(complete.coverageStart == "2026-12-01" && complete.partialHistory == false)
        #expect(complete.periodText == "Since 2026-12-16 (UTC)")
        #expect(complete.partialHistoryText == nil)

        let legacy = try decode(extra: "")
        #expect(legacy.coverageStart == nil && legacy.partialHistory == nil)
        #expect(legacy.periodText == "Since 2026-12-16 (UTC)")
        #expect(legacy.partialHistoryText == nil)
    }

    @Test func liveVoiceAfterCallReadsSummaryTranscriptAndEnforcesPairingBinding() async throws {
        var currentBinding: CompanionVoicePairingBinding? = .init(hostID: "host-a", incarnation: UUID(), epoch: UUID())
        var sentRoutes: [(CompanionVoicePairingBinding, AnnexVoiceRoute)] = []
        var replies: [AnnexHTTPResponse] = [
            .init(status: 200, data: Data(#"{"sessionId":"vb_1","answerSdp":"v=0"}"#.utf8)),
            .init(status: 204, data: Data()),
            .init(status: 200, data: Data(#"{"sessionId":"vb_1","status":"written","summary":"The call covered the release."}"#.utf8)),
            .init(status: 200, data: Data(#"{"sessionId":"vb_1","turns":[{"at":"2026-12-28T10:00:00Z","speaker":"person","text":"How is the release going?"},{"at":"2026-12-28T10:00:02Z","speaker":"voice","text":"Reviews are complete."}]}"#.utf8)),
        ]
        let broker = CompanionLiveVoiceBroker(binding: { $0 == "host-a" ? currentBinding : nil }) { binding, route, _ in
            sentRoutes.append((binding, route))
            return replies.removeFirst()
        }
        let session = try await broker.start(hostID: "host-a", .init(offerSDP: "v=0", clientSessionID: "c1", disclosureVersion: 1, resumeOf: nil))
        await broker.hangUp(hostID: "host-a", sessionID: session.sessionID)

        let source = CompanionLiveVoiceSummarySource(pairing: { broker.afterCallPairing(hostID: $0, sessionID: $1) }) { binding, route in
            sentRoutes.append((binding, route))
            return replies.removeFirst()
        }
        #expect(source.isAvailable)
        let summary = try await source.summary(hostID: "host-a", sessionID: "vb_1")
        #expect(summary == .written("The call covered the release."))
        let page = try await source.transcript(hostID: "host-a", sessionID: "vb_1", cursor: nil)
        #expect(page.turns.map(\.speaker) == [.person, .voice])
        #expect(page.turns.map(\.text) == ["How is the release going?", "Reviews are complete."])
        #expect(page.nextCursor == nil)

        // Re-pairing replaces the binding: reading old records fails closed with .sessionGone without sending a request.
        let beforeRepairCount = sentRoutes.count
        currentBinding = .init(hostID: "host-a", incarnation: UUID(), epoch: UUID())
        await #expect(throws: CompanionVoiceFailure.sessionGone) {
            _ = try await source.summary(hostID: "host-a", sessionID: "vb_1")
        }
        await #expect(throws: CompanionVoiceFailure.sessionGone) {
            _ = try await source.transcript(hostID: "host-a", sessionID: "vb_1", cursor: nil)
        }
        #expect(sentRoutes.count == beforeRepairCount, "Replacement pairing must never request the old call's records")
    }

    @Test func voiceSummaryReadyWakesPendingCardAndCursorExpiredReReadsFromStartOnce() async throws {
        let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
        let source = CompanionMockVoiceSummarySource()
        source.summaryResults = [.status(.pending), .status(.written("Ready via push."))]
        let firstPage = CompanionVoiceTranscriptPage(turns: [.init(at: nil, speaker: .person, text: "First")], nextCursor: "cur-1")
        let freshPage = CompanionVoiceTranscriptPage(turns: [
            .init(at: nil, speaker: .person, text: "First"),
            .init(at: nil, speaker: .voice, text: "Second"),
        ], nextCursor: nil)

        // Custom source to inject cursor_expired on page 2, then succeed on fresh start.
        @MainActor final class CursorSource: CompanionVoiceSummarySource {
            nonisolated deinit {}
            var isAvailable: Bool { true }
            let base: CompanionMockVoiceSummarySource
            let first: CompanionVoiceTranscriptPage
            let fresh: CompanionVoiceTranscriptPage
            var cursors: [String?] = []
            init(_ base: CompanionMockVoiceSummarySource, _ first: CompanionVoiceTranscriptPage, _ fresh: CompanionVoiceTranscriptPage) {
                self.base = base; self.first = first; self.fresh = fresh
            }
            func summary(hostID: String, sessionID: String) async throws -> CompanionVoiceSummaryStatus {
                try await base.summary(hostID: hostID, sessionID: sessionID)
            }
            func transcript(hostID: String, sessionID: String, cursor: String?) async throws -> CompanionVoiceTranscriptPage {
                cursors.append(cursor)
                if cursor == "cur-1" { throw CompanionVoiceFailure.cursorExpired }
                return cursors.count == 1 ? first : fresh
            }
        }

        let cursorSource = CursorSource(source, firstPage, freshPage)
        let afterCall = CompanionVoiceAfterCall(source: cursorSource, clock: clock.clock)
        afterCall.callFinalized(.init(hostID: "host-a", sessionIDs: ["vb_1"], outcome: .ended(.hangup)))
        try await waitUntil { afterCall.card?.summary == .pending }

        // voice.summary_ready triggers an immediate read without waiting for the sleep interval.
        #expect(CompanionVoiceWire.event(type: "voice.summary_ready", payload: .object([
            "sessionId": .string("vb_1"), "messageId": .string("msg-1")
        ])) == .summaryReady(sessionID: "vb_1", messageID: "msg-1"))
        afterCall.summaryReady(hostID: "host-a", sessionID: "vb_1")
        try await waitUntil { afterCall.card?.summary == .written("Ready via push.") }

        // First transcript load gets cur-1; second hits cursor_expired and retries once with cursor: nil.
        await afterCall.loadTranscript()
        await afterCall.loadTranscript()
        #expect(cursorSource.cursors == [nil, "cur-1", nil])
        #expect(afterCall.transcript == .loaded(freshPage.turns, nextCursor: nil))
    }

    @Test func voiceAfterCallClearsCardWhenOlderDesktopReturnsUpdateDesktop() async throws {
        let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
        let source = CompanionMockVoiceSummarySource()
        source.summaryResults = [.fail(.updateDesktop)]
        let afterCall = CompanionVoiceAfterCall(source: source, clock: clock.clock)
        afterCall.callFinalized(.init(hostID: "host-a", sessionIDs: ["vb_old"], outcome: .ended(.hangup)))
        try await waitUntil { afterCall.card == nil }
    }
}

// MARK: - Gap 5: CompanionHTMLSiblingAssets resolve/read edge cases

@MainActor struct CompanionHTMLSiblingParityEdgeCaseTests {
    private let origin = CompanionHTMLSiblingOrigin()

    @Test(arguments: [
        "a%252e%252e/100%.png", "C%3A/100%.png", "x.png%3a12%ZZ",
        "a%0a100%.png", "a%0d100%.png", "a%7f100%.png", "a%1f100%.png",
    ])
    func invalidPercentFallbackDenylistBlocksEncodedEscapesColonsAndControls(_ path: String) {
        #expect(!CompanionHTMLSiblingOrigin.isSafe(path), "\(path)")
    }

    @Test func strayPercentPlainFilenameStillPassesAndEncodedDocumentIsRefused() {
        #expect(CompanionHTMLSiblingOrigin.isSafe("100%.png"))
        #expect(URL(string: origin.folderURL + "documen%74").flatMap(origin.relativePath) == nil)
        #expect(URL(string: origin.folderURL + "%64ocument").flatMap(origin.relativePath) == nil)
    }

    @Test(arguments: [
        ("/Users/a/site/index.html", true),
        (#"\Users\a\site\index.html"#, true),
        (#"É:\Users\a\site\index.html"#, true),
        (#"\\host\share\site\index.html"#, true),
        (#"C:\index.html"#, true),
        ("/Users/a/site/", false),
        ("/Users/a/site/.", false),
        ("/Users/a/site/..", false),
    ])
    func windowsFolderRequiresASCIIDrivePrefixAndDescendingDocumentName(_ document: String, _ windows: Bool) {
        #expect(CompanionHTMLSiblingFolder(document: document, windows: windows) == nil, "\(document)")
    }

    @Test func windowsDrivePrefixAcceptsUpperAndLowercaseASCIIDrives() throws {
        let upper = try #require(CompanionHTMLSiblingFolder(document: #"C:\Users\a\site\index.html"#, windows: true))
        let lower = try #require(CompanionHTMLSiblingFolder(document: #"d:/Users/a/site/index.html"#, windows: true))
        #expect(upper.path(of: "shots/a.png") == #"C:\Users\a\site\shots\a.png"#)
        #expect(lower.path(of: "shots/a.png") == #"d:/Users/a/site/shots\a.png"#)
    }

    @Test func oversizeStylesheetAndDirectUnsafeLoaderPathsAreRefused() async {
        let hugeCSS = String(repeating: "a", count: CompanionContent.maximumPreviewBytes + 1)
        #expect(throws: CompanionHTMLSiblingError.refused) {
            try CompanionHTMLSiblingAsset(.init(kind: "text", name: "big.css", text: hugeCSS))
        }

        var resolved: [String] = []
        let source = CompanionHTMLSiblingSource(
            document: "/site/index.html", windows: false,
            resolve: { resolved.append($0); return .file(path: $0, name: "x", kind: "image", size: 1) },
            read: { _, _ in .init(kind: "image", name: "x.png", mimeType: "image/png", bytes: Data([1])) }
        )
        let loader = CompanionHTMLSiblingLoader(source)
        let loadResult = await withCheckedContinuation { cont in
            loader.load("../secret.png", id: UUID()) { cont.resume(returning: $0) }
        }
        guard case .failure(let error) = loadResult else { Issue.record("Expected refusal"); return }
        #expect(error as? CompanionHTMLSiblingError == .refused)
        await #expect(throws: CompanionHTMLSiblingError.refused) { _ = try await loader.file("../secret.txt") }
        #expect(resolved.isEmpty, "Unsafe relative paths must fail closed before reaching the desktop")
    }
}
