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

    // MARK: Earlier pages

    private static func page(_ sequences: ClosedRange<Int64>, next: Int64?, truncated: Bool? = nil, session: String = "s1",
                             extra: [AnnexJSON] = []) -> AnnexJSON {
        answer(sequences, last: max(303, sequences.upperBound), delta: false, truncated: truncated ?? (next != nil), session: session,
               fields: ["nextBeforeSeq": next.map { .integer($0) } ?? .null, "events": .array(extra + sequences.map { said($0, session: session) })])
    }
    /// A chat opened on 301...303, with more before it.
    private func opened(next: Int64? = 301) async throws -> H {
        let h = try await start()
        await h.transport.enqueueRead("chatHistory", Self.page(301...303, next: next, truncated: true), etag: "v1")
        await h.store.load(h.target, force: true)
        return h
    }
    private func earlier(_ h: H, _ page: AnnexJSON) async {
        await h.transport.setRead("chatHistory", page)
        await h.store.loadEarlier(for: h.target)
    }
    private func chat(_ h: H) -> CompanionConversation { h.store.conversation(for: h.target) }

    @Test func earlierPagesWalkBackToTheStartAndLeaveTheLiveChatAlone() async throws {
        let h = try await opened(); defer { h.stop() }
        #expect(chat(h).nextBeforeSequence == 301 && chat(h).hasEarlierMessages)
        #expect(h.store.conversationChrome(for: h.target).canLoadEarlierInline)
        let revision = chat(h).historyRevision
        await earlier(h, Self.page(201...300, next: 201))
        await h.transport.emit(.message(Self.live(401, host: 101)))
        try await h.waitUntil { ids(chat(h).items).contains("message:m401") }
        await earlier(h, Self.page(101...200, next: 101))
        #expect(chat(h).nextBeforeSequence == 101 && chat(h).hasEarlierMessages)
        await earlier(h, Self.page(1...100, next: nil))
        #expect(ids(chat(h).items) == messages(1...303) + ["message:m401"])
        #expect(chat(h).nextBeforeSequence == nil && !chat(h).hasEarlierMessages && !chat(h).isLoadingEarlier && chat(h).earlierError == nil)
        #expect(chat(h).lastSequence == 401)
        #expect(chat(h).historyRevision == revision, "A new revision would restore the reading position as if the chat had just opened")
        let routes = await chatRoutes(h)
        #expect(routes.map(\.beforeSeq) == [nil, 301, 201, 101])
        #expect(routes.dropFirst().allSatisfy { $0.sessionID == "s1" && $0.limit == CompanionChatBase.earlierLimit })
        await h.store.loadEarlier(for: h.target)
        #expect(await chatRoutes(h).count == 4, "There's nothing before the start")
    }

    @Test func catchingUpKeepsEarlierPagesAndTheirCursor() async throws {
        let h = try await opened(); defer { h.stop() }
        await earlier(h, Self.page(201...300, next: 201))
        await h.transport.enqueueRead("chatTail", nil, etag: "v1")
        await h.store.load(h.target, force: true)
        #expect(ids(chat(h).items) == messages(201...303) && chat(h).nextBeforeSequence == 201 && chat(h).hasEarlierMessages)
        #expect(await h.transport.validators.last == .some("v1"), "An older page doesn't change what the desktop compares")
        await h.transport.enqueueRead("chatTail", Self.answer(304...305, last: 305, delta: true, after: 303), etag: "v2")
        await h.store.load(h.target, force: true)
        #expect(ids(chat(h).items) == messages(201...305) && chat(h).nextBeforeSequence == 201 && chat(h).hasEarlierMessages)
        // A reply in place of the tail is the whole chat now.
        await h.transport.enqueueRead("chatTail", Self.page(501...502, next: 501, session: "s2"))
        await h.store.load(h.target, force: true)
        #expect(ids(chat(h).items) == messages(501...502) && chat(h).nextBeforeSequence == 501 && chat(h).sessionID == "s2")
    }

    /// Catching up after missed events starts from the transcript before the break, which needs the older page too.
    @Test func anEarlierPageSurvivesABreakInTheEvents() async throws {
        let h = try await opened(); defer { h.stop() }
        try await h.refreshCatalog()
        await h.transport.emit(.message(Self.snapshot(200)))
        await h.transport.emit(.message(Self.live(305, host: 201)))
        try await h.waitUntil { ids(chat(h).items).contains("message:m305") }
        await earlier(h, Self.page(201...300, next: 201))
        #expect(ids(chat(h).items) == messages(201...303) + ["message:m305"])
        await h.transport.enqueueRead("chatTail", Self.answer(304...305, last: 305, delta: true, after: 303))
        await h.store.load(h.target, force: true)
        #expect(ids(chat(h).items) == messages(201...305) && chat(h).nextBeforeSequence == 201)
    }

    @Test(arguments: [301, 302, 0, -4] as [Int64]) func aCursorThatDoesntMoveBackEndsPaging(next: Int64) async throws {
        let h = try await opened(); defer { h.stop() }
        await earlier(h, Self.page(201...300, next: next, truncated: true))
        #expect(ids(chat(h).items) == messages(201...303))
        #expect(chat(h).nextBeforeSequence == nil && chat(h).hasEarlierMessages, "The archive still has the rest")
        #expect(!h.store.conversationChrome(for: h.target).canLoadEarlierInline)
        await h.store.loadEarlier(for: h.target)
        #expect(await chatRoutes(h).count == 2)
    }

    @Test func anOlderDesktopWithoutACursorLeavesTheArchive() async throws {
        let h = try await opened(next: nil); defer { h.stop() }
        #expect(chat(h).hasEarlierMessages && chat(h).nextBeforeSequence == nil)
        #expect(!h.store.conversationChrome(for: h.target).canLoadEarlierInline)
        await h.store.loadEarlier(for: h.target)
        #expect(await chatRoutes(h).count == 1)
    }

    @Test func aFailedEarlierPageCanBeTriedAgain() async throws {
        let h = try await opened(); defer { h.stop() }
        await h.transport.failNextRead("chatHistory", .rejected(status: 500, code: "x", message: "The computer is busy."))
        await h.store.loadEarlier(for: h.target)
        #expect(chat(h).earlierError?.isEmpty == false && !chat(h).isLoadingEarlier && chat(h).nextBeforeSequence == 301)
        #expect(chat(h).error == nil && !chat(h).requiresResync, "The chat itself is fine")
        #expect(!h.store.conversationChrome(for: h.target).canLoadEarlierInline, "Scrolling doesn't repeat a failure")
        await earlier(h, Self.page(201...300, next: 201))
        #expect(ids(chat(h).items) == messages(201...303) && chat(h).earlierError == nil)
    }

    @Test(arguments: ["unchanged", "session"]) func anEarlierPageOvertakenByAReloadIsDropped(reload: String) async throws {
        let h = try await opened(); defer { h.stop() }
        await h.transport.holdNextRead("chatHistory", returning: Self.page(201...300, next: 201))
        let reading = Task { await h.store.loadEarlier(for: h.target) }
        try await h.waitUntil { await h.transport.isReadPaused("chatHistory") }
        #expect(chat(h).isLoadingEarlier)
        await h.store.loadEarlier(for: h.target)
        #expect(await chatRoutes(h).count == 2, "One at a time")
        await h.transport.enqueueRead("chatTail", reload == "session" ? Self.page(501...502, next: 501, session: "s2") : nil)
        await h.store.load(h.target, force: true)
        await h.transport.resumeRead("chatHistory")
        await reading.value
        #expect(ids(chat(h).items) == (reload == "session" ? messages(501...502) : messages(301...303)))
        #expect(!chat(h).isLoadingEarlier && chat(h).earlierError == nil)
        #expect(chat(h).nextBeforeSequence == (reload == "session" ? 501 : 301))
    }

    /// A page waits for the reader's scroll to end. Until then neither the store nor live updates may show it.
    @Test func aPageWaitsForTheReaderAndThenJoinsInOneUpdate() async throws {
        let h = try await opened(); defer { h.stop() }
        await h.transport.setRead("chatHistory", Self.page(201...300, next: 201))
        var waiting: CheckedContinuation<Void, Never>?
        var rowsBefore: [Int] = []
        let reading = Task {
            await h.store.loadEarlier(for: h.target, whenReady: { await withCheckedContinuation { waiting = $0 } },
                                      joined: { rowsBefore.append($0.count) })
        }
        try await h.waitUntil { waiting != nil }
        // `notice` events publish the whole timeline rather than one row.
        await h.transport.emit(.message(.init(type: "chat:event", payload: .object(["agentId": .string("agent"),
            "event": H.chatEvent("s1", sequence: 401, type: "notice", data: ["message": .string("Still going")])]), seq: 101)))
        try await h.waitUntil { chat(h).items.count == 4 }
        #expect(rowsBefore.isEmpty && chat(h).isLoadingEarlier)
        waiting?.resume()
        await reading.value
        #expect(rowsBefore == [4])
        #expect(ids(chat(h).items).prefix(103) == messages(201...303)[...] && chat(h).items.count == 104)
    }

    /// The service can have published a timeline just before the page joined, and the store hears of it just after.
    @Test func aTimelineFromBeforeThePageDoesntTakeItBack() async throws {
        let h = try await opened(); defer { h.stop() }
        let before = chat(h)
        await earlier(h, Self.page(201...300, next: 201))
        let revision = chat(h).historyRevision
        var items = before.items
        items.append(.notice(id: "late", text: "Published before the page"))
        h.store.apply(.timeline(h.target, items: items, sequence: 303, reset: false, sessionID: "s1"))
        #expect(Array(ids(chat(h).items).dropLast()) == messages(201...303) && chat(h).items.last == items.last)
        #expect(chat(h).historyRevision == revision)
        h.store.apply(.timeline(h.target, items: before.items, sequence: 304, reset: false, sessionID: "s1"))
        #expect(ids(chat(h).items) == messages(301...303), "A later one is the chat as it stands")
    }

    /// Usage reports and tool calls can fill a page, and a reader who asked for messages shouldn't stop on one.
    @Test func aPageWithNothingToReadLeadsOnToTheNext() async throws {
        let h = try await opened(); defer { h.stop() }
        let usage = (201...300).map { H.chatEvent("s1", sequence: $0, type: "usage", data: [:]) }
        await h.transport.holdNextRead("chatHistory", returning: Self.answer(nil, last: 400, delta: false, truncated: true,
            fields: ["nextBeforeSeq": .integer(201), "events": .array(usage)]))
        await h.transport.setRead("chatHistory", Self.page(101...200, next: 101))
        let reading = Task { await h.store.loadEarlier(for: h.target) }
        try await h.waitUntil { await h.transport.isReadPaused("chatHistory") }
        await h.transport.resumeRead("chatHistory")
        await reading.value
        #expect(ids(chat(h).items) == messages(101...200) + messages(301...303))
        #expect(await chatRoutes(h).map(\.beforeSeq) == [nil, 301, 201])
    }

    @Test func aChatStopsGrowingAtItsLimitAndLeavesTheArchive() async throws {
        let h = try await opened(); defer { h.stop() }
        let limit = CompanionConversation.maximumInlineItems
        h.store.apply(.timeline(h.target, items: (1...limit - 1).map { .notice(id: "n\($0)", text: "Notice") }, sequence: 350, reset: false, sessionID: "s1"))
        #expect(h.store.conversationChrome(for: h.target).canLoadEarlierInline)
        await earlier(h, Self.page(201...300, next: 201))
        #expect(chat(h).items.count == limit + 99 && chat(h).hasEarlierMessages && chat(h).nextBeforeSequence == 201)
        #expect(!h.store.conversationChrome(for: h.target).canLoadEarlierInline)
        await h.store.loadEarlier(for: h.target)
        #expect(await chatRoutes(h).count == 2)
    }

    /// Another session's pages, or its failure, would otherwise join or show in this one.
    @Test(arguments: ["loading", "failed"], [true, false]) func aNewSessionStartsWithoutTheLastOnesPages(during: String, reset: Bool) async throws {
        let h = try await opened(); defer { h.stop() }
        await earlier(h, Self.page(201...300, next: 201))
        var reading: Task<Void, Never>?
        if during == "loading" {
            await h.transport.holdNextRead("chatHistory", returning: Self.page(101...200, next: 101))
            reading = Task { await h.store.loadEarlier(for: h.target) }
            try await h.waitUntil { await h.transport.isReadPaused("chatHistory") }
        } else {
            await h.transport.failNextRead("chatHistory", .rejected(status: 500, code: "x", message: "The computer is busy."))
            await h.store.loadEarlier(for: h.target)
            #expect(chat(h).earlierError != nil)
        }
        let fresh: [CompanionTimelineItem] = [.message(.init(id: "new", role: .assistant, text: "Hello", isStreaming: true))]
        h.store.apply(.timeline(h.target, items: fresh, sequence: 304, reset: reset, sessionID: "s2"))
        func startsClean() -> Bool {
            let chat = chat(h)
            return chat.items == fresh && !chat.hasEarlierMessages && chat.nextBeforeSequence == nil && !chat.isLoadingEarlier
                && chat.earlierError == nil && chat.earlierRows.isEmpty && chat.completedRows.isEmpty
        }
        #expect(startsClean())
        await h.transport.resumeRead("chatHistory")
        await reading?.value
        #expect(startsClean())
    }

    /// The reader's place is held until a page's rows are laid out, so a page without any mustn't start that wait.
    @Test func aPageThatChangesNoRowsOnlyMovesTheCursor() async throws {
        let h = try await opened(); defer { h.stop() }
        let before = chat(h)
        var joins = 0
        await h.transport.setRead("chatHistory", Self.answer(nil, last: 303, delta: false, truncated: false, fields: [
            "events": .array([H.chatEvent("s1", sequence: 300, type: "usage", data: [:])])]))
        await h.store.loadEarlier(for: h.target, joined: { _ in joins += 1 })
        #expect(joins == 0 && chat(h).itemsRevision == before.itemsRevision && chat(h).historyRevision == before.historyRevision)
        #expect(chat(h).nextBeforeSequence == nil && !chat(h).hasEarlierMessages && !chat(h).isLoadingEarlier)
    }

    @Test func aFailureAtTheLimitLeavesTheArchiveNotARetry() async throws {
        let h = try await opened(); defer { h.stop() }
        func chrome() -> CompanionConversationChrome { h.store.conversationChrome(for: h.target) }
        await h.transport.failNextRead("chatHistory", .rejected(status: 500, code: "x", message: "The computer is busy."))
        await h.store.loadEarlier(for: h.target)
        #expect(chrome().canRetryEarlier)
        let limit = CompanionConversation.maximumInlineItems
        h.store.apply(.timeline(h.target, items: (1...limit).map { .notice(id: "n\($0)", text: "Notice") }, sequence: 350, reset: false, sessionID: "s1"))
        #expect(chrome().earlierError != nil && chrome().hasEarlierMessages)
        #expect(!chrome().canRetryEarlier && !chrome().canLoadEarlierInline)
    }

    /// Leaving the chat cancels the read, and nothing is left loading for whatever shows the chat next.
    @Test func aCancelledReadDropsItsPageWithoutAnError() async throws {
        let h = try await opened(); defer { h.stop() }
        await h.transport.holdNextRead("chatHistory", returning: Self.page(201...300, next: 201))
        let reading = Task { await h.store.loadEarlier(for: h.target) }
        try await h.waitUntil { await h.transport.isReadPaused("chatHistory") }
        reading.cancel()
        await h.transport.resumeRead("chatHistory")
        await reading.value
        #expect(ids(chat(h).items) == messages(301...303) && !chat(h).isLoadingEarlier && chat(h).earlierError == nil)
        await earlier(h, Self.page(201...300, next: 201))
        #expect(ids(chat(h).items) == messages(201...303))
    }

    @Test(arguments: ["resync", "disconnect"]) func losingTheConnectionEndsAnEarlierRead(by loss: String) async throws {
        let h = try await opened(); defer { h.stop() }
        await h.transport.holdNextRead("chatHistory", returning: Self.page(201...300, next: 201))
        let reading = Task { await h.store.loadEarlier(for: h.target) }
        try await h.waitUntil { await h.transport.isReadPaused("chatHistory") }
        #expect(chat(h).isLoadingEarlier)
        if loss == "resync" { h.store.apply(.resyncRequired(hostID: h.target.hostID)) }
        else {
            var hosts = h.store.hosts
            for index in hosts.indices { hosts[index].connection = .offline }
            h.store.apply(.hosts(hosts))
        }
        #expect(!chat(h).isLoadingEarlier, "Nothing keeps saying it's loading")
        await h.transport.resumeRead("chatHistory")
        await reading.value
        #expect(ids(chat(h).items) == messages(301...303) && chat(h).earlierError == nil)
    }

    @Test func anAnswerForAChatThatMovedOnIsDroppedNotReported() async throws {
        let h = try await opened(); defer { h.stop() }
        await h.transport.holdNextRead("chatHistory", returning: Self.page(501...502, next: 501, session: "s2"))
        let reading = Task { try await h.service.earlierHistory(for: h.target, sessionID: "s1", before: 301, whenReady: {}) }
        try await h.waitUntil { await h.transport.isReadPaused("chatHistory") }
        await h.transport.enqueueRead("chatTail", Self.page(501...502, next: 501, session: "s2"))
        await h.store.load(h.target, force: true)
        await h.transport.resumeRead("chatHistory")
        await #expect(throws: CancellationError.self) { try await reading.value }
    }

    /// An event published before the page can't put back a row that was already gone.
    @Test func aTimelineFromBeforeThePageDoesntBringBackARemovedRow() async throws {
        let h = try await opened(); defer { h.stop() }
        let before = chat(h).items
        await earlier(h, Self.page(201...300, next: 201))
        h.store.apply(.timeline(h.target, items: Array(before.dropFirst()), sequence: 303, reset: false, sessionID: "s1"))
        #expect(ids(chat(h).items) == messages(201...300) + messages(302...303))
    }

    /// The service had sent these before the page gave the reply its beginning, and the store hears of them after.
    @Test(arguments: ["timeline", "upsert", "delta"]) func anEventFromBeforeThePageLeavesACompletedReplyWhole(late: String) async throws {
        let h = try await start(); defer { h.stop() }
        func chunk(_ sequence: Int64, _ text: String) -> AnnexJSON { Self.event(sequence, "agent_message_chunk", Self.strings(["messageId": "live", "text": text])) }
        await h.transport.enqueueRead("chatHistory", Self.answer(nil, last: 302, delta: false, truncated: true, fields: [
            "state": .string("running"), "nextBeforeSeq": .integer(302), "events": .array([chunk(302, "two ")])]))
        await h.store.load(h.target, force: true)
        let cut = chat(h).items
        // The page joins a transcript that's an event ahead of the store.
        var page = CompanionEarlierHistory(items: [.notice(id: "older", text: "Older")], hasEarlierMessages: false, lastSequence: 303)
        page.completed = [.message(.init(id: "live", role: .assistant, text: "one two three ", isStreaming: true))]
        h.store.joinEarlier(page, to: h.target, joined: { _ in })
        switch late {
        case "timeline": h.store.apply(.timeline(h.target, items: cut, sequence: 302, reset: false, sessionID: "s1"))
        case "upsert": h.store.apply(.upsert(h.target, cut[0], sequence: 303))
        default: h.store.apply(.textDelta(h.target, messageID: "live", text: "three ", sequence: 303))
        }
        #expect(ids(chat(h).items) == [page.items[0].id, "message:live"])
        #expect(chat(h).lastMessage(withID: "live")?.text == "one two three ")
        h.store.apply(.textDelta(h.target, messageID: "live", text: "four", sequence: 304))
        #expect(chat(h).lastMessage(withID: "live")?.text == "one two three four", "What follows still arrives")
    }

    /// A read that's behind the live chat keeps the chat as it stands, and its cursor says nothing of where that begins.
    @Test func aStaleReadDoesntLendItsCursorToTheChatItKept() async throws {
        let h = try await start(delta: false); defer { h.stop() }
        await h.transport.setRead("chat", Self.page(301...303, next: 301))
        await h.store.load(h.target, force: true)
        await earlier(h, Self.page(201...300, next: 201))
        await h.transport.emit(.message(Self.live(401, host: 101)))
        try await h.waitUntil { ids(chat(h).items).contains("message:m401") }
        await h.transport.setRead("chat", Self.page(302...304, next: 302))
        await h.store.load(h.target, force: true)
        #expect(ids(chat(h).items) == messages(201...303) + ["message:m401"])
        #expect(chat(h).nextBeforeSequence == nil && chat(h).hasEarlierMessages)
    }

    // MARK: Where two pages meet

    private static func event(_ sequence: Int64, _ type: String, _ data: [String: AnnexJSON] = [:]) -> AnnexJSON {
        H.chatEvent("s1", sequence: sequence, type: type, data: data)
    }
    private static func strings(_ values: [String: String]) -> [String: AnnexJSON] { values.mapValues { .string($0) } }
    private static func user(_ sequence: Int64, _ id: String, _ text: String, with other: String? = nil) -> AnnexJSON {
        event(sequence, "user_message", ["messageId": .string(id), "delivery": .string("queued"), "queuedWith": other.map { .string($0) } ?? .null,
                                         "content": .array([.object(strings(["type": "text", "text": text]))])])
    }
    private static func queue(_ sequence: Int64, _ queued: [String], _ id: String, _ status: String) -> AnnexJSON {
        event(sequence, "queue_state", ["queuedMessageIds": .array(queued.map { .string($0) }),
            "transition": .object(["messageIds": .array([.string(id)]), "status": .string(status)])])
    }
    private static func snapshot(of events: [AnnexJSON]) -> AnnexJSON {
        .object(["sessionId": .string("s1"), "state": .string("idle"), "events": .array(events), "queueStateSeq": .integer(0), "queuedMessageIds": .array([])])
    }

    /// However the history is cut, every row ends as one whole replay leaves it.
    @Test func everyPageBoundaryGivesTheSameRows() async throws {
        let events: [AnnexJSON] = [
            Self.event(1, "turn_started"),
            Self.event(2, "agent_message_chunk", Self.strings(["messageId": "whole", "text": "Hel"])),
            Self.event(3, "agent_message_chunk", Self.strings(["messageId": "whole", "text": "lo"])),
            Self.event(4, "agent_message", Self.strings(["messageId": "whole", "text": "Hello."])),
            Self.event(5, "tool_call", ["toolCallId": .string("t"), "title": .string("Build"), "kind": .string("execute"), "status": .string("in_progress"),
                                        "rawInput": .object(["command": .string("make")]), "locations": .array([.object(["path": .string("/a")])])]),
            Self.event(6, "tool_call_update", ["toolCallId": .string("t"), "contentMode": .string("append"),
                                               "content": .array([.object(Self.strings(["type": "text", "text": "one "]))])]),
            Self.event(7, "tool_call_update", ["toolCallId": .string("t"), "contentMode": .string("append"),
                                               "content": .array([.object(Self.strings(["type": "text", "text": "two"]))])]),
            Self.event(8, "tool_call_update", ["toolCallId": .string("t"), "status": .string("completed")]),
            Self.event(9, "permission_request", Self.strings(["requestId": "p", "title": "Run it"])),
            Self.event(10, "permission_resolved", Self.strings(["requestId": "p", "decision": "allow"])),
            Self.event(11, "question", ["requestId": .string("q"), "questions": .array([.object(Self.strings(["id": "a", "prompt": "Which?"]))])]),
            Self.event(12, "question_resolved", Self.strings(["requestId": "q"])),
            Self.user(13, "sent", "First"),
            Self.queue(14, ["sent"], "sent", "queued"),
            Self.user(15, "joined", "Second", with: "sent"),
            Self.queue(16, [], "sent", "dispatching"),
            Self.queue(17, [], "sent", "delivered"),
            Self.user(18, "gone", "Never mind"),
            Self.queue(19, ["gone"], "gone", "queued"),
            Self.queue(20, [], "gone", "removed"),
            Self.event(21, "agent_message_chunk", Self.strings(["messageId": "cut", "text": "No final "])),
            Self.event(22, "agent_message_chunk", Self.strings(["messageId": "cut", "text": "text"])),
            Self.event(23, "turn_ended"),
        ]
        let whole = await CompanionChatProjector.replaying(Self.snapshot(of: events))
        #expect(ids(whole.items) == ["message:whole", "tool:t", "approval:p", "question:q", "message:sent", "message:cut"])
        for cut in 1..<events.count {
            var paged = await CompanionChatProjector.replaying(Self.snapshot(of: Array(events[cut...])))
            let mark = CompanionChatBase.Mark(paged)
            let older = await CompanionChatProjector.replayingEarlier(Self.snapshot(of: Array(events[..<cut])), sessionID: "s1", before: Int64(cut + 1))
            _ = paged.prepend(older)
            #expect(paged.items == whole.items, "Cut before event \(cut + 1)")
            #expect(CompanionChatBase.Mark(paged) == mark)
        }
        // And a page at a time, all the way back.
        var walked = await CompanionChatProjector.replaying(Self.snapshot(of: [events[events.count - 1]]))
        for index in (0..<events.count - 1).reversed() {
            _ = walked.prepend(await CompanionChatProjector.replayingEarlier(Self.snapshot(of: [events[index]]), sessionID: "s1", before: Int64(index + 2)))
        }
        #expect(walked.items == whole.items)
    }

    @Test func aStreamingReplyKeepsGrowingOnceItsBeginningArrives() async throws {
        let h = try await start(); defer { h.stop() }
        await h.transport.enqueueRead("chatHistory", Self.answer(nil, last: 302, delta: false, truncated: true, fields: [
            "state": .string("running"), "nextBeforeSeq": .integer(302),
            "events": .array([Self.event(302, "agent_message_chunk", Self.strings(["messageId": "live", "text": "two "]))])]))
        await h.store.load(h.target, force: true)
        await earlier(h, Self.answer(nil, last: 302, delta: false, fields: [
            "events": .array([Self.said(300), Self.event(301, "agent_message_chunk", Self.strings(["messageId": "live", "text": "one "]))])]))
        await h.transport.emit(.message(.init(type: "chat:event", payload: .object(["agentId": .string("agent"),
            "event": Self.event(303, "agent_message_chunk", Self.strings(["messageId": "live", "text": "three"]))]), seq: 101)))
        try await h.waitUntil { chat(h).lastSequence == 303 }
        let reply = try #require(chat(h).lastMessage(withID: "live"))
        #expect(reply.text == "one two three" && reply.isStreaming)
        #expect(ids(chat(h).items) == ["message:m300", "message:live"])
    }

    /// The first page carries queued messages from further back, and they come again where they were written.
    @Test func aQueuedMessageFromFurtherBackIsShownOnce() async throws {
        let h = try await start(); defer { h.stop() }
        let waiting = Self.user(250, "waiting", "When you can")
        await h.transport.enqueueRead("chatHistory", Self.answer(nil, last: 303, delta: false, truncated: true, fields: [
            "nextBeforeSeq": .integer(301), "events": .array([waiting, Self.said(301)]),
            "queuedMessageIds": .array([.string("waiting")]), "queueStateSeq": .integer(290)]))
        await h.store.load(h.target, force: true)
        await earlier(h, Self.answer(nil, last: 303, delta: false, fields: ["events": .array([Self.said(249), waiting, Self.said(251)])]))
        #expect(ids(chat(h).items) == ["message:m249", "message:m251", "message:waiting", "message:m301"])
        #expect(chat(h).lastMessage(withID: "waiting")?.queueState == .queued)
    }

    /// Whatever still waits is listed with the live chat, so an old request can't come back asking.
    @Test func anUnansweredRequestFromAnEarlierPageIsOver() async throws {
        let h = try await opened(); defer { h.stop() }
        await earlier(h, Self.answer(nil, last: 303, delta: false, fields: ["events": .array([
            Self.event(200, "permission_request", Self.strings(["requestId": "old", "title": "Run it"])), Self.said(201)])]))
        guard case .approval(let approval)? = chat(h).items.first else { Issue.record("Expected the request"); return }
        #expect(approval.resolution == .cancelled)
        #expect(h.store.pinnedApproval(for: h.target) == nil)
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
