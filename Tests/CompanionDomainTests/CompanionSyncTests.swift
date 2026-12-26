import AnnexTestSupport
import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Catching up from what's already here: a chat's missed events (`chatDelta`) and a connection without a snapshot
/// (`wsResume`), and never a transcript or catalog with a hole in it.
@MainActor @Suite(.timeLimit(.minutes(1))) struct CompanionSyncTests {
    private typealias H = LiveServiceHarness
    private func start(delta: Bool = true, configure: (ScriptedAnnexTransport) async -> Void = { _ in }) async throws -> H {
        try await H.start { transport in
            if delta {
                await transport.setFeature("chatDelta", .object(["version": .integer(1), "supportsNotModified": .bool(true)]))
                await transport.setFeature("wsResume", .object(["version": .integer(1)]))
            }
            await transport.setProvideConnectCapabilities(true)
            await transport.setSnapshotOnConnect { Self.snapshot(100) }
            await configure(transport)
        }
    }
    nonisolated private static func snapshot(_ sequence: Int64, epoch: String = "epoch") -> AnnexEnvelope {
        var envelope = AnnexEnvelope(type: "snapshot", payload: .object([
            "projects": .array([.object(["id": .string("project"), "name": .string("Project")])]),
            "agents": .object(["project": .array([.object(["id": .string("agent"), "name": .string("Agent"), "status": .string("idle")])])]),
            "groupProjects": .array([]), "lastSeq": .integer(sequence),
        ]))
        envelope.controlEpoch = epoch
        return envelope
    }
    private static func said(_ sequence: Int64, session: String = "s1") -> AnnexJSON {
        H.chatEvent(session, sequence: sequence, type: "agent_message", data: ["messageId": .string("m\(sequence)"), "text": .string("Message \(sequence)")])
    }
    /// A chat answer in the contract's shape.
    private static func answer(_ sequences: ClosedRange<Int64>?, last: Int64, delta: Bool, after: Int64? = nil, hasMore: Bool = false,
                               truncated: Bool = false, session: String = "s1", epoch: String = "epoch", fields: [String: AnnexJSON] = [:]) -> AnnexJSON {
        var value: [String: AnnexJSON] = [
            "version": .integer(1), "epoch": .string(epoch), "agentId": .string("agent"), "sessionId": .string(session), "currentSessionId": .string(session),
            "delta": .bool(delta), "gap": .bool(!delta && after != nil), "lastSeq": .integer(last), "hasMore": .bool(hasMore), "truncated": .bool(truncated),
            "state": .string("idle"), "readOnly": .bool(false), "canStart": .bool(false),
            "events": .array((sequences.map(Array.init) ?? []).map { said($0, session: session) }),
            "pendingPermissions": .array([]), "pendingQuestions": .array([]), "slashCommands": .null,
            "queuedMessageIds": .array([]), "queueStateSeq": .integer(0), "queueRemovalSupported": .bool(true),
        ]
        if let after { value["afterSeq"] = .integer(after) }
        value.merge(fields) { _, new in new }
        return .object(value)
    }
    /// What the desktop has at hand after the agent stopped at 10 and woke, asked for what follows 2: a gap, and only 11.
    private static var woken: AnnexJSON {
        answer(11...11, last: 11, delta: false, after: 2, truncated: true, fields: ["gapReason": .string("evicted")])
    }
    private static func live(_ chat: Int64, host: Int64) -> AnnexEnvelope {
        .init(type: "chat:event", payload: .object(["agentId": .string("agent"), "event": said(chat)]), seq: host)
    }
    private func ids(_ items: [CompanionTimelineItem]) -> [String] { items.map(\.id) }
    private func messages(_ range: ClosedRange<Int>) -> [String] { range.map { "message:m\($0)" } }
    private func chatRoutes(_ h: H) async -> [AnnexReadRouteRecord] { await h.transport.readRoutes.filter { $0.name.hasPrefix("chat") } }

    // MARK: Chats

    @Test func aDesktopWithoutDeltaStillGetsTheWholeHistoryRequest() async throws {
        let h = try await start(delta: false); defer { h.stop() }
        await h.transport.setRead("chat", H.chatSnapshot(fields: ["truncated": .bool(true)]))
        for _ in 0..<2 { #expect(try await h.service.history(for: h.target).hasEarlierMessages) }
        #expect(await chatRoutes(h).map(\.name) == ["chat", "chat"])
        #expect(await h.transport.validators.isEmpty)
    }

    @Test func openingIsBoundedAndAnUnchangedChatKeepsItsTranscript() async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.enqueueRead("chatHistory", Self.answer(41...42, last: 42, delta: false, truncated: true), etag: "v1")
        await h.store.load(h.target, force: true)
        let opened = h.store.conversation(for: h.target)
        #expect(ids(opened.items) == messages(41...42) && opened.hasEarlierMessages)
        await h.transport.enqueueRead("chatTail", nil, etag: "v1")
        await h.store.load(h.target, force: true)
        let kept = h.store.conversation(for: h.target)
        #expect(kept.items == opened.items && kept.hasEarlierMessages && !kept.requiresResync && !kept.isLoading && kept.error == nil)
        let routes = await chatRoutes(h)
        #expect(routes.map(\.name) == ["chatHistory", "chatTail"])
        #expect(routes[0].limit == 100 && routes[0].sessionID == nil)
        #expect(routes[1].limit == 500 && routes[1].sessionID == "s1" && routes[1].afterSeq == 42)
        #expect(await h.transport.validators == [nil, "v1"])
    }

    @Test func aTailIsAppendedPageByPage() async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.enqueueRead("chatHistory", Self.answer(1...2, last: 2, delta: false, truncated: true), etag: "v1")
        _ = try await h.service.history(for: h.target)
        await h.transport.enqueueRead("chatTail", Self.answer(3...5, last: 8, delta: true, after: 2, hasMore: true), etag: "v2")
        await h.transport.enqueueRead("chatTail", Self.answer(6...7, last: 8, delta: true, after: 5), etag: "v2")
        let history = try await h.service.history(for: h.target)
        #expect(ids(history.items) == messages(1...7) && history.hasEarlierMessages, "A tail says nothing of what came before")
        // Sequence 8 wasn't for this phone; it isn't asked for again.
        await h.transport.enqueueRead("chatTail", nil, etag: "v2")
        _ = try await h.service.history(for: h.target)
        #expect(await chatRoutes(h).map(\.afterSeq) == [nil, 2, 5, 8])
        #expect(await h.transport.validators == [nil, "v1", nil, "v2"])
    }

    @Test(arguments: [true, false]) func anAnswerThatIsntATailReplacesTheTranscript(understandsTheQuestion: Bool) async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.enqueueRead("chatHistory", Self.answer(1...2, last: 2, delta: false), etag: "v1")
        _ = try await h.service.history(for: h.target)
        let page = understandsTheQuestion
            ? Self.answer(11...110, last: 110, delta: false, after: 2, truncated: true, session: "s2", fields: ["gapReason": .string("session_changed")])
            : H.chatSnapshot(session: "s2", fields: ["events": .array([Self.said(11, session: "s2"), Self.said(12, session: "s2")]), "truncated": .bool(true)])
        await h.transport.enqueueRead("chatTail", page)
        let history = try await h.service.history(for: h.target)
        #expect(ids(history.items) == messages(understandsTheQuestion ? 11...110 : 11...12) && history.sessionID == "s2" && history.hasEarlierMessages)
        #expect(await chatRoutes(h).count == 2, "One round trip")
    }

    @Test(arguments: ["epoch", "session", "stuck"]) func aTailThatDoesntFitIsDroppedForAFreshPage(fault: String) async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.enqueueRead("chatHistory", Self.answer(1...2, last: 2, delta: false))
        _ = try await h.service.history(for: h.target)
        let tail: AnnexJSON = switch fault {
        case "epoch": Self.answer(3...4, last: 4, delta: true, after: 2, epoch: "other")
        case "session": Self.answer(3...4, last: 4, delta: true, after: 2, session: "s2")
        default: Self.answer(nil, last: 4, delta: true, after: 2, hasMore: true)
        }
        await h.transport.enqueueRead("chatTail", tail)
        await h.transport.enqueueRead("chatHistory", Self.answer(3...5, last: 5, delta: false))
        let items1 = try await h.service.history(for: h.target).items
        #expect(ids(items1) == messages(3...5))
    }

    /// The projector accepts only increasing sequences. A malformed final page must not make an earlier
    /// event disappear forever by committing its lastSeq / ETag along with a partial transcript.
    @Test(arguments: ["outOfOrder", "overlap", "foreign", "wrongAgent", "missing", "wrongStart", "gap", "rewind", "overrun",
                      "missingMore", "missingType"])
    func brokenBurstTailRestartsFromHistory(_ fault: String) async throws {
        let h = try await H.startForChaos { await $0.setFeature("chatDelta", .object(["version": .integer(1)])) }
        defer { h.stop() }
        await h.transport.enqueueRead("chatHistory", Self.answer(1...2, last: 2, delta: false))
        _ = try await h.service.history(for: h.target)
        await h.transport.enqueueRead("chatTail", Self.answer(3...4, last: 6, delta: true, after: 2, hasMore: true))
        let fields: [String: AnnexJSON] = switch fault {
        case "outOfOrder": ["events": .array([Self.said(6), Self.said(5)])]
        case "overlap": ["events": .array([Self.said(4), Self.said(6)])]
        case "foreign": ["events": .array([Self.said(5, session: "other"), Self.said(6)])]
        case "wrongAgent": ["agentId": .string("another")]
        case "missing": ["events": .null]
        case "missingMore": ["hasMore": .null]
        case "missingType": ["events": .array([.object(["seq": .integer(5), "sessionId": .string("s1")]), Self.said(6)])]
        case "wrongStart": ["afterSeq": .integer(5)]
        case "gap": ["gap": .bool(true)]
        case "rewind": ["events": .array([Self.said(5)]), "lastSeq": .integer(5)]
        default: ["lastSeq": .integer(5)]
        }
        await h.transport.enqueueRead("chatTail", Self.answer(5...6, last: 6, delta: true, after: 4, fields: fields), etag: "broken")
        await h.transport.enqueueRead("chatHistory", Self.answer(1...7, last: 7, delta: false), etag: "whole")
        let history = try await h.service.history(for: h.target)
        #expect(ids(history.items) == messages(1...7))
        #expect(await chatRoutes(h).map(\.afterSeq) == [nil, 2, 4, nil])
        await h.transport.enqueueRead("chatTail", nil, etag: "whole")
        _ = try await h.service.history(for: h.target)
        #expect(await h.transport.validators.last == .some("whole"))
    }

    @Test func exhaustingTheTailBudgetDiscardsEveryPartialPage() async throws {
        let h = try await H.startForChaos { await $0.setFeature("chatDelta", .object(["version": .integer(1)])) }
        defer { h.stop() }
        await h.transport.enqueueRead("chatHistory", Self.answer(1...2, last: 2, delta: false))
        _ = try await h.service.history(for: h.target)
        let limit = Int64(CompanionChatBase.maximumTailReads)
        for seq in 3...(2 + limit) {
            await h.transport.enqueueRead("chatTail", Self.answer(seq...seq, last: 100, delta: true, after: seq - 1, hasMore: true))
        }
        await h.transport.enqueueRead("chatHistory", Self.answer(99...100, last: 100, delta: false, truncated: true))
        let history = try await h.service.history(for: h.target)
        #expect(ids(history.items) == messages(99...100) && history.hasEarlierMessages)
        #expect(await chatRoutes(h).map(\.afterSeq) == [nil] + Array(2...(1 + limit)) + [nil])
    }

    @Test func aNewDesktopRunIsNeverAskedForATail() async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.enqueueRead("chatHistory", Self.answer(1...2, last: 2, delta: false), etag: "v1")
        _ = try await h.service.history(for: h.target)
        await h.transport.setEpoch("epoch2")
        try await h.refreshCatalog()
        await h.transport.enqueueRead("chatHistory", Self.answer(1...3, last: 3, delta: false, epoch: "epoch2"))
        _ = try await h.service.history(for: h.target)
        #expect(await chatRoutes(h).map(\.name) == ["chatHistory", "chatHistory"])
        #expect(await h.transport.validators == [nil, nil])
    }

    /// Events 3–4 happened while disconnected, and 5 arrived live before the chat was read again. Asking only for what
    /// follows 5 would lose 3–4 for good.
    @Test func eventsMissedBeforeALiveOneAreStillAskedFor() async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.enqueueRead("chatHistory", Self.answer(1...2, last: 2, delta: false), etag: "v1")
        _ = try await h.service.history(for: h.target)
        try await h.refreshCatalog()
        await h.transport.emit(.message(Self.snapshot(200)))
        await h.transport.emit(.message(Self.live(5, host: 201)))
        try await h.waitUntil { ids(h.store.conversation(for: h.target).items).contains("message:m5") }
        await h.transport.enqueueRead("chatTail", Self.answer(3...5, last: 5, delta: true, after: 2), etag: "v2")
        let items2 = try await h.service.history(for: h.target).items
        #expect(ids(items2) == messages(1...5))
        #expect(await chatRoutes(h).last?.afterSeq == 2)
        // Continuous again: live events count from here.
        await h.transport.emit(.message(Self.live(6, host: 202)))
        try await h.waitUntil { ids(h.store.conversation(for: h.target).items).contains("message:m6") }
        await h.transport.enqueueRead("chatTail", Self.answer(nil, last: 6, delta: true, after: 6), etag: "v3")
        let items3 = try await h.service.history(for: h.target).items
        #expect(ids(items3) == messages(1...6))
        #expect(await chatRoutes(h).last?.afterSeq == 6)
        #expect(await h.transport.validators.last == .some(nil), "The transcript moved since that ETag")
    }

    /// The connection's new baseline arrives while a chat is being read: events between the two reached neither.
    @Test func aReadThatSpansABreakIsContinuedFromItsOwnAnswer() async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.enqueueRead("chatHistory", Self.answer(1...2, last: 2, delta: false))
        _ = try await h.service.history(for: h.target)
        try await h.refreshCatalog()
        await h.transport.pauseNextRead("chatTail")
        await h.transport.enqueueRead("chatTail", Self.answer(3...3, last: 3, delta: true, after: 2))
        let reading = Task { try await h.service.history(for: h.target) }
        try await h.waitUntil { await h.transport.isReadPaused("chatTail") }
        let events = h.service.events()
        await h.transport.emit(.message(Self.snapshot(200)))
        await h.transport.emit(.message(Self.live(5, host: 201)))
        await h.transport.emit(.message(.init(type: "helper_routing:changed", payload: .object(["revision": .string("seen")]), seq: 202)))
        for await event in events { if case .hosts(let hosts) = event, hosts.first?.helperRoutingRevision == "seen" { break } }
        await h.transport.resumeRead("chatTail")
        let items4 = try await reading.value.items
        #expect(ids(items4) == ["message:m1", "message:m2", "message:m3", "message:m5"])
        await h.transport.enqueueRead("chatTail", Self.answer(4...5, last: 5, delta: true, after: 3))
        let items5 = try await h.service.history(for: h.target).items
        #expect(ids(items5) == messages(1...5))
        #expect(await chatRoutes(h).last?.afterSeq == 3)
    }

    // MARK: Connections

    private func reads(_ h: H) async -> [String] { await h.transport.readRoutes.map(\.name) }

    @Test func aResumedConnectionReadsOnlyHelperRequestsAndKeepsWhatItShowed() async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.enqueueRead("chatHistory", Self.answer(1...2, last: 2, delta: false))
        await h.store.load(h.target, force: true)
        await h.transport.emit(.message(Self.live(3, host: 101)))
        try await h.waitUntil { ids(h.store.conversation(for: h.target).items).contains("message:m3") }
        #expect(h.host?.groupProjects != nil)
        let before = await reads(h).count
        // More than the service's queue holds.
        let missed = (4...303).map { Self.live(Int64($0), host: Int64($0) + 98) }
        await h.transport.resumeNextConnect(.init(epoch: "epoch", sinceSequence: 101, lastSequence: 401, events: missed))
        await h.service.reconnect(hostID: H.hostID)
        try await h.waitUntil { h.host?.connection == .connected && ids(h.store.conversation(for: h.target).items).count == 303 }
        #expect(await h.transport.resumePoints == [.init(epoch: "epoch", sequence: 101)])
        try await h.waitUntil { await reads(h).count > before }
        #expect(Array(await reads(h).dropFirst(before)) == ["agentState"], "Only what Dispatcher helpers wait for: no capabilities, projects, agents or chat")
        #expect(h.host?.groupProjects != nil)
        // The next one continues from the end of this.
        await h.transport.resumeNextConnect(.init(epoch: "epoch", sinceSequence: 401, lastSequence: 401))
        await h.service.reconnect(hostID: H.hostID)
        try await h.waitUntil { await h.transport.resumePoints.count == 2 }
        #expect(await h.transport.resumePoints.last == .init(epoch: "epoch", sequence: 401))
    }

    /// Update progress is applied on arrival, outside the event queue, and still counts as received.
    @Test func updateProgressMovesTheResumePoint() async throws {
        let h = try await start(); defer { h.stop() }
        let events = h.service.events()
        await h.transport.emit(.message(.init(type: "app_update:changed", payload: .object([:]), seq: 101)))
        await h.transport.emit(.message(.init(type: "helper_routing:changed", payload: .object(["revision": .string("seen")]), seq: 102)))
        await h.transport.emit(.message(.init(type: "app_update:changed", payload: .object([:]), seq: 103)))
        await h.transport.emit(.message(.init(type: "helper_routing:changed", payload: .object(["revision": .string("last")]))))
        for await event in events { if case .hosts(let hosts) = event, hosts.first?.helperRoutingRevision == "last" { break } }
        await h.transport.resumeNextConnect(.init(epoch: "epoch", sinceSequence: 103, lastSequence: 103))
        await h.service.reconnect(hostID: H.hostID)
        try await h.waitUntil { h.host?.connection == .connected }
        #expect(await h.transport.resumePoints == [.init(epoch: "epoch", sequence: 103)])
    }

    @Test func changedCapabilitiesAreReadOnceAfterConnecting() async throws {
        let h = try await start(); defer { h.stop() }
        let before = await reads(h).count
        await h.transport.pauseNextRead("capabilities")
        await h.transport.resumeNextConnect(.init(epoch: "epoch", sinceSequence: 100, lastSequence: 100, capabilitiesMatched: false))
        await h.service.reconnect(hostID: H.hostID)
        try await h.waitUntil { await h.transport.isReadPaused("capabilities") }
        try await h.waitUntil { h.host?.connection == .connected }
        await h.transport.addCommands(["agent.spawn"])
        await h.transport.resumeRead("capabilities")
        try await h.waitUntil { h.host?.canControl == true }
        let after = await reads(h).dropFirst(before)
        #expect(after.filter { $0 != "agentState" } == ["capabilities"])
    }

    /// An agent worked (3–10), stopped and woke (11) while the phone was away. The desktop forgets a stopped agent's events,
    /// so its replay has 11 and a skip. Asked for what follows 2 it would send only 11; its saved history has them all.
    @Test(arguments: [false, true]) func aChatWhoseMissedEventsWereForgottenIsReadAgain(socketSurvived: Bool) async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.enqueueRead("chatHistory", Self.answer(1...2, last: 2, delta: false), etag: "v1")
        h.store.selection = h.target
        await h.store.load(h.target, force: true)
        #expect(ids(h.store.conversation(for: h.target).items) == messages(1...2))
        await h.transport.enqueueRead("chatTail", Self.woken)
        await h.transport.enqueueRead("chatHistory", Self.answer(1...11, last: 11, delta: false), etag: "v2")
        let resumption = AnnexResumption(epoch: "epoch", sinceSequence: 100, lastSequence: 110, socketSurvived: socketSurvived,
                                         events: [Self.live(11, host: 110)], skippedEvents: true)
        if socketSurvived { await h.transport.emit(.resumed(resumption)) } else {
            await h.transport.resumeNextConnect(resumption)
            await h.service.reconnect(hostID: H.hostID)
        }
        try await h.waitUntil { h.host?.connection == .connected && ids(h.store.conversation(for: h.target).items).contains("message:m11") }
        // What the open chat does by itself, then what any later read finds.
        try? await h.waitUntil { ids(h.store.conversation(for: h.target).items) == messages(1...11) }
        #expect(ids(h.store.conversation(for: h.target).items) == messages(1...11))
        #expect(await chatRoutes(h).map(\.name) == ["chatHistory", "chatHistory"])
        await h.transport.discardReads("chatTail")
        await h.transport.enqueueRead("chatTail", nil, etag: "v2")
        let later = try await h.service.history(for: h.target).items
        #expect(ids(later) == messages(1...11))
        #expect(await chatRoutes(h).last?.afterSeq == 11)
    }

    /// Most skips are events that were never for a phone. They cost an open chat one bounded page, and nothing else.
    @Test func aHarmlessSkipCostsAnOpenChatOnePage() async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.enqueueRead("chatHistory", Self.answer(1...2, last: 2, delta: false), etag: "v1")
        h.store.selection = h.target
        await h.store.load(h.target, force: true)
        let before = await reads(h).count
        await h.transport.enqueueRead("chatHistory", Self.answer(1...2, last: 2, delta: false), etag: "v1")
        await h.transport.resumeNextConnect(.init(epoch: "epoch", sinceSequence: 100, lastSequence: 110, skippedEvents: true))
        await h.service.reconnect(hostID: H.hostID)
        try? await h.waitUntil {
            let conversation = h.store.conversation(for: h.target), count = await reads(h).count
            return h.host?.connection == .connected && count > before && !conversation.requiresResync && !conversation.isLoading
        }
        #expect(ids(h.store.conversation(for: h.target).items) == messages(1...2))
        let after = await reads(h).dropFirst(before)
        #expect(after.filter { $0 != "agentState" } == ["chatHistory"])
        #expect(await chatRoutes(h).last?.limit == 100)
    }

    /// The same absence across an ordinary reconnect: what the desktop has at hand is not the transcript.
    @Test func aPageOfOnlyWhatFollowedAWakeIsNotTheTranscript() async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.enqueueRead("chatHistory", Self.answer(1...2, last: 2, delta: false), etag: "v1")
        _ = try await h.service.history(for: h.target)
        try await h.refreshCatalog()
        await h.transport.emit(.message(Self.snapshot(200)))
        await h.transport.emit(.message(Self.live(11, host: 201)))
        try await h.waitUntil { ids(h.store.conversation(for: h.target).items).contains("message:m11") }
        await h.transport.enqueueRead("chatTail", Self.woken)
        await h.transport.enqueueRead("chatHistory", Self.answer(1...11, last: 11, delta: false), etag: "v2")
        let items = try await h.service.history(for: h.target).items
        #expect(ids(items) == messages(1...11))
        #expect(await chatRoutes(h).map(\.afterSeq) == [nil, 2, nil])
    }

    /// A skip while a chat is being read: the answer may be from before the hole, and mustn't count as past it.
    @Test func aReadThatSpansASkipIsStillReadWhole() async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.enqueueRead("chatHistory", Self.answer(1...2, last: 2, delta: false), etag: "v1")
        _ = try await h.service.history(for: h.target)
        await h.transport.pauseNextRead("chatTail")
        await h.transport.enqueueRead("chatTail", Self.answer(3...3, last: 3, delta: true, after: 2))
        let reading = Task { try await h.service.history(for: h.target) }
        try await h.waitUntil { await h.transport.isReadPaused("chatTail") }
        let events = h.service.events()
        await h.transport.emit(.resumed(.init(epoch: "epoch", sinceSequence: 100, lastSequence: 110, socketSurvived: true,
                                              events: [Self.live(11, host: 110)], skippedEvents: true)))
        await h.transport.emit(.message(.init(type: "helper_routing:changed", payload: .object(["revision": .string("seen")]), seq: 111)))
        for await event in events { if case .hosts(let hosts) = event, hosts.first?.helperRoutingRevision == "seen" { break } }
        await h.transport.resumeRead("chatTail")
        _ = try await reading.value
        await h.transport.enqueueRead("chatTail", Self.woken)
        await h.transport.enqueueRead("chatHistory", Self.answer(1...11, last: 11, delta: false))
        let items = try await h.service.history(for: h.target).items
        #expect(ids(items) == messages(1...11))
        #expect(await chatRoutes(h).map(\.afterSeq) == [nil, 2, 3, nil], "One whole read, and no more")
    }

    /// The desktop counts a snapshot as delivered once sent. One still queued here when the app is suspended never applied.
    @Test func aSnapshotDroppedBeforeItAppliedIsNotResumedPast() async throws {
        let h = try await start(); defer { h.stop() }
        var held: CheckedContinuation<Void, Never>?
        h.service.onNetwork = { _, _ in await withCheckedContinuation { held = $0 } }
        let network = try #require(try ContractFixtures.json("network-changed.json")["frame"]?["payload"])
        await h.transport.emit(.message(.init(type: "network:changed", payload: network)))
        try await h.waitUntil { held != nil }
        let events = h.service.events()
        await h.transport.emit(.message(Self.snapshot(100)))
        // Its headers are applied, and reported, as it's queued.
        for await event in events { if case .hosts = event { break } }
        await h.service.suspend()
        held?.resume()
        h.service.onNetwork = nil
        await h.service.resume()
        try await h.waitUntil { await h.transport.resumePoints.count == 1 }
        #expect(await h.transport.resumePoints == [nil])
    }

    /// Text too long for a frame is only named there. A later delta has to start before it.
    @Test(arguments: [false, true]) func textLeftOutOfAFrameIsStillAskedFor(replayed: Bool) async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.enqueueRead("chatHistory", Self.answer(1...2, last: 2, delta: false), etag: "v1")
        await h.store.load(h.target, force: true)
        let omitted = AnnexEnvelope(type: "frame:omitted", payload: .object([
            "version": .integer(1), "originalType": .string("chat:event"), "eventType": .string("agent_message"), "agentId": .string("agent"),
            "sessionId": .string("s1"), "eventSeq": .integer(3), "bytes": .integer(9_000_000),
        ]), seq: 101)
        if replayed {
            await h.transport.resumeNextConnect(.init(epoch: "epoch", sinceSequence: 100, lastSequence: 102, events: [omitted, Self.live(4, host: 102)]))
            await h.service.reconnect(hostID: H.hostID)
        } else {
            await h.transport.emit(.message(omitted))
            await h.transport.emit(.message(Self.live(4, host: 102)))
        }
        try await h.waitUntil { ids(h.store.conversation(for: h.target).items).contains("message:m4") }
        await h.transport.enqueueRead("chatTail", Self.answer(3...4, last: 4, delta: true, after: 2), etag: "v2")
        let items = try await h.service.history(for: h.target).items
        #expect(ids(items) == messages(1...4))
        #expect(await chatRoutes(h).last?.afterSeq == 2)
    }

    /// The desktop continued from an event this phone was sent but never applied, or from another run.
    @Test(arguments: [("epoch", Int64(105)), ("other", 100)]) func aResumeThatWouldLeaveAHoleStartsOver(epoch: String, delivered: Int64) async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.resumeNextConnect(.init(epoch: epoch, sinceSequence: delivered, lastSequence: delivered + 1, events: [Self.live(9, host: delivered + 1)]))
        await h.service.reconnect(hostID: H.hostID)
        try await h.waitUntil { await h.transport.resumePoints.count == 2 }
        #expect(await h.transport.resumePoints.last == .some(nil))
        try await h.waitUntil { h.host?.connection == .connected }
    }

    @Test func aCatalogReadTheBreakInterruptedIsStillOwed() async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.pauseNextRead("projects")
        await h.transport.emit(.message(.init(type: "agent:spawned", payload: .object(["id": .string("new")]), seq: 101)))
        try await h.waitUntil { await h.transport.isReadPaused("projects") }
        await h.transport.setAgents(.array([.object(["id": .string("agent"), "name": .string("Agent"), "status": .string("idle")]),
                                            .object(["id": .string("new"), "name": .string("New"), "status": .string("idle")])]))
        await h.transport.resumeNextConnect(.init(epoch: "epoch", sinceSequence: 101, lastSequence: 101))
        await h.service.reconnect(hostID: H.hostID)
        try await h.waitUntil { h.host?.allAgents.contains { $0.id.agentID == "new" } == true && h.host?.connection == .connected }
        #expect(await h.transport.resumePoints == [.init(epoch: "epoch", sequence: 101)])
        await h.transport.resumeRead("projects")
    }

    @Test func aDesktopWithoutResumeReconnectsWithASnapshot() async throws {
        let h = try await start(delta: false); defer { h.stop() }
        await h.service.reconnect(hostID: H.hostID)
        try await h.waitUntil { h.host?.connection == .connected }
        #expect(await h.transport.connectCount == 2)
    }

    @Test func leavingAsksTheDesktopToHoldEventsAndReturningCollectsThem() async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.setAnswersProbes(true)
        h.service.beginGrace()
        try await h.waitUntil { await h.transport.leases.count == 1 }
        #expect(await h.transport.leases == [.seconds(30)], "The computer stays locked for as long as this")
        #expect(await h.transport.foregrounds == 0)
        await h.service.returnFromGrace()
        #expect(await h.transport.foregrounds == 1)
        #expect(await h.transport.connectCount == 1 && h.host?.connection == .connected)
    }

    /// Told of the return first, the desktop would go on holding events from an app that is open.
    @Test func aReturnWaitsForTheRequestToHoldEvents() async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.setAnswersProbes(true)
        await h.transport.pauseNextRead("lease")
        h.service.beginGrace()
        try await h.waitUntil { await h.transport.isReadPaused("lease") }
        let returning = Task { await h.service.returnFromGrace() }
        for _ in 0..<200 { await Task.yield() }
        #expect(await h.transport.foregrounds == 0)
        await h.transport.resumeRead("lease")
        await returning.value
        #expect(await h.transport.foregrounds == 1)
    }

    /// Connected, but still loading as far as the host shows.
    @Test func aDesktopStillLoadingIsToldOfTheReturnToo() async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.pauseNextRead("projects")
        await h.transport.emit(.resyncRequired(.replayGap))
        try await h.waitUntil { await h.transport.isReadPaused("projects") }
        #expect(h.host?.connection == .synchronizing)
        h.service.beginGrace()
        try await h.waitUntil { await h.transport.leases.count == 1 }
        await h.service.returnFromGrace()
        #expect(await h.transport.foregrounds == 1)
        #expect(await h.transport.connectCount == 1, "Its progress is kept")
        await h.transport.resumeRead("projects")
    }

    /// The window ran out, and the socket with it: the new one continues from the last event applied.
    @Test func aReturnAfterTheWindowContinuesWithoutReadingTheCatalogOrChat() async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.enqueueRead("chatHistory", Self.answer(1...2, last: 2, delta: false))
        await h.store.load(h.target, force: true)
        let before = await reads(h).count
        h.service.beginGrace()
        try await h.waitUntil { await h.transport.leases.count == 1 }
        await h.service.suspend()
        await h.transport.resumeNextConnect(.init(epoch: "epoch", sinceSequence: 100, lastSequence: 101, events: [Self.live(3, host: 101)]))
        await h.service.resume()
        try await h.waitUntil { h.host?.connection == .connected && ids(h.store.conversation(for: h.target).items) == messages(1...3) }
        #expect(await h.transport.resumePoints == [.init(epoch: "epoch", sequence: 100)])
        #expect(await h.transport.foregrounds == 0)
        try await h.waitUntil { await reads(h).count > before }
        #expect(Array(await reads(h).dropFirst(before)) == ["agentState"])
    }

    // MARK: Size

    /// The saving this is for, on the same chat: 2,000 events of history, 20 of them new.
    @Test func aCatchUpIsAFractionOfTheHistory() throws {
        func size(_ value: AnnexJSON) throws -> Int { try JSONEncoder().encode(value).count }
        let full = try size(Self.answer(1...2000, last: 2000, delta: false))
        let opened = try size(Self.answer(1901...2000, last: 2000, delta: false, truncated: true))
        let tail = try size(Self.answer(1981...2000, last: 2000, delta: true, after: 1980))
        print("chat payload bytes: full \(full), bounded open \(opened), delta of 20 \(tail), 304 0")
        #expect(opened * 15 < full && tail * 60 < full)
    }
}
