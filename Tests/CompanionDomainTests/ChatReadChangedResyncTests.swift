import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// beta.8 answers a history read with `409 chat_read_changed` when the chat's display run changes while the read
/// waits, and builds no page. The phone keeps the last-good conversation, marked stale and with no error, and reads
/// once more under a new owner. A second refusal in a row shows the error, as any failed read does.
///
/// The re-read rule: it happens only while the refused load still owns the conversation, meaning it is still
/// loading and was neither retired (connection lost, resync) nor replaced by a newer load, and while the desktop can
/// serve history. Selection doesn't matter: a load for a conversation off screen re-reads under the same rule.
///
/// Runs on the real transport, service and store with the host's V2 beta.8 fixture (sha256 pinned in `CompatFixture`).
/// The fixture's Dispatcher is asleep and read-only, so these tests cover the display contract only.
/// Time-limited so a regression of the two-read bound fails instead of looping on 409s until CI times out.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct ChatReadChangedResyncTests {
    typealias H = CompatHarness
    static let refusal: AnnexJSON = .object(["error": .string("chat_read_changed")])
    static let refusalText = "Computer request failed (409): chat_read_changed."

    /// Selected, and loaded with the page of an earlier display run. Later reads serve the fixture's current page.
    static func startOnEarlierRun() async throws -> (H, [CompanionTimelineItem]) {
        let h = try await H.start(.v2beta8)
        let earlier = h.page(reply: "Earlier run reply.", session: "sess_dispatch_earlier")
        await h.io.override(h.fixture.chatPath, status: 200, body: earlier)
        await h.select()
        try await h.wait("baseline") { h.usable && h.texts().contains("Earlier run reply.") }
        await h.io.clearOverride(h.fixture.chatPath)
        return (h, h.conversation.items)
    }

    @Test func aChatReadChangedRefusalRereadsOnceAndShowsTheCurrentReply() async throws {
        let (h, earlier) = try await Self.startOnEarlierRun()
        let reads0 = await h.chatReads()
        await h.io.hold(h.fixture.chatPath)
        let refresh = Task { await h.store.load(h.target, force: true) }
        try await h.wait("held") { await h.io.isHeld(h.fixture.chatPath) }
        h.sampler.stalePage = earlier
        await h.io.release(h.fixture.chatPath, status: 409, body: Self.refusal)
        await refresh.value
        try await h.wait("current") { h.usable }
        await h.settle(150)
        h.sampler.stop()
        #expect(await h.chatReads() - reads0 == 2, "the refused read and exactly one re-read")
        #expect(h.sampler.staleShownAsCurrent == 0, "the earlier run's page is never presented as current")
        #expect(!h.sampler.phases.contains(.refreshFailed), "no error is shown for the first refusal")
        #expect(h.conversation.error == nil && !h.conversation.requiresResync && h.conversation.isLoaded)
        #expect(h.texts().contains(h.fixture.expectedReply) && !h.texts().contains("Earlier run reply."), "the current run's reply")
        #expect(h.projectsFixtureInOrder())
        #expect(await h.io.posts == 0)
        #expect(await h.io.unauthorized == 0)
        #expect(h.pendingApprovals() == 0)
        await h.stop()
    }

    @Test func aSecondRefusalInARowShowsTheErrorAfterTwoReads() async throws {
        let (h, earlier) = try await Self.startOnEarlierRun()
        let reads0 = await h.chatReads()
        await h.io.override(h.fixture.chatPath, status: 409, body: Self.refusal)
        h.sampler.stalePage = earlier
        await h.store.load(h.target, force: true)
        await h.settle(150)
        let c = h.conversation
        #expect(await h.chatReads() - reads0 == 2, "two reads, then no loop")
        #expect(c.error == Self.refusalText, "the error as shown before this change")
        #expect(c.requiresResync && !c.isLoading && c.items == earlier, "last-good items kept, marked stale")
        #expect(h.sampler.staleShownAsCurrent == 0)
        // A later manual Refresh is a new load; here it simply succeeds.
        await h.io.clearOverride(h.fixture.chatPath)
        await h.store.load(h.target, force: true)
        #expect(h.usable && h.texts().contains(h.fixture.expectedReply))
        #expect(await h.chatReads() - reads0 == 3)
        await h.stop()
    }

    @Test func aRefusalAfterTheConnectionDropsIsNotReread() async throws {
        let (h, earlier) = try await Self.startOnEarlierRun()
        await h.io.hold(h.fixture.chatPath)
        let refresh = Task { await h.store.load(h.target, force: true) }
        try await h.wait("held") { await h.io.isHeld(h.fixture.chatPath) }
        // The socket drops while the read waits. The transport sits in its backoff on the manual clock.
        await h.io.socket?.close()
        try await h.wait("reconnecting") { h.host?.connection == .reconnecting }
        try await h.wait("retired") { !h.conversation.isLoading }
        let reads = await h.chatReads()
        await h.io.release(h.fixture.chatPath, status: 409, body: Self.refusal)
        await refresh.value
        await h.settle(150)
        let c = h.conversation
        #expect(await h.chatReads() == reads, "no re-read for a retired owner")
        #expect(c.items == earlier && c.requiresResync && c.error == nil && !c.isLoading, "retirement unchanged: stale, no error")
        // Recovery reloads it once, as before.
        for _ in 0..<6 where !h.usable { await h.advance(1); _ = try? await h.wait("recovered", steps: 300) { h.usable } }
        await h.settle(150)
        #expect(h.usable && h.texts().contains(h.fixture.expectedReply))
        #expect(await h.chatReads() - reads == 1, "exactly one recovery read")
        await h.stop()
    }

    /// A failed catalog refresh leaves a loaded, live desktop connected (#1349): it still serves history, so the refusal
    /// is re-read once like any other.
    @Test func aRefusalAfterACatalogRefreshFailedOnALiveConnectionRereadsOnce() async throws {
        let (h, earlier) = try await Self.startOnEarlierRun()
        h.service.catalogRetryClock = h.manual.clock // never advanced here, so no retry runs
        // Trigger a structural catalog refresh while `/api/v1/projects` fails, leaving the socket live with only
        // the catalog refresh failed.
        await h.io.hold("/api/v1/projects")
        try await h.io.sendChatFrame(.object([
            "type": .string("agent:deleted"),
            "payload": .object(["id": .string("gone")]),
        ]))
        try await h.wait("projects held") { await h.io.isHeld("/api/v1/projects") }
        await h.io.release("/api/v1/projects", status: 500, body: .object(["error": .string("catalog_failed")]))
        try await h.wait("catalog failed") { h.host?.catalogRefreshFailed == true }
        #expect(h.host?.connection.canOperate == true && h.host?.canReadHistory == true)
        #expect(h.conversation.items == earlier)
        let reads0 = await h.chatReads()
        await h.io.hold(h.fixture.chatPath)
        let refresh = Task { await h.store.load(h.target, force: true) }
        try await h.wait("held") { await h.io.isHeld(h.fixture.chatPath) }
        await h.io.release(h.fixture.chatPath, status: 409, body: Self.refusal)
        await refresh.value
        await h.settle(150)
        #expect(await h.chatReads() - reads0 == 2, "the refused read and exactly one re-read")
        #expect(h.usable && h.texts().contains(h.fixture.expectedReply))
        await h.stop()
    }

    /// The owner stays current, but the desktop can't serve history by `canReadHistory`. Its connection is live and only
    /// the catalog refresh was refused (#647), so the read is still issued. The refusal shows as any failure, with no
    /// re-read; that host's next resync or reconnect reloads it.
    @Test func aRefusalWhileOnlyTheCatalogRefreshFailedIsShownWithoutReread() async throws {
        let (h, earlier) = try await Self.startOnEarlierRun()
        // Trigger a structural catalog refresh that `/api/v1/projects` refuses, leaving the socket live with only the
        // catalog refresh failed (`catalogRefreshFailed == true && canReadHistory == false`). A 500 would keep the host
        // connected (#1349).
        await h.io.hold("/api/v1/projects")
        try await h.io.sendChatFrame(.object([
            "type": .string("agent:deleted"),
            "payload": .object(["id": .string("gone")]),
        ]))
        try await h.wait("projects held") { await h.io.isHeld("/api/v1/projects") }
        await h.io.release("/api/v1/projects", status: 403, body: .object(["error": .string("forbidden")]))
        try await h.wait("catalog refused") { h.host?.catalogRefreshFailed == true }
        #expect(h.host?.catalogRefreshFailed == true && h.host?.canReadHistory == false)
        #expect(h.conversation.items == earlier)
        let reads0 = await h.chatReads()
        await h.io.hold(h.fixture.chatPath)
        let refresh = Task { await h.store.load(h.target, force: true) }
        try await h.wait("held") { await h.io.isHeld(h.fixture.chatPath) }
        await h.io.release(h.fixture.chatPath, status: 409, body: Self.refusal)
        await refresh.value
        await h.settle(150)
        let c = h.conversation
        let rereads = await h.chatReads() - reads0
        #expect(rereads == 1, "no re-read while the desktop can't serve history")
        #expect(c.error == Self.refusalText && c.requiresResync && !c.isLoading && c.items == earlier)
        await h.stop()
    }

    @Test func aRefusalForAReplacedLoadIsNotReread() async throws {
        let (h, _) = try await Self.startOnEarlierRun()
        let reads0 = await h.chatReads()
        await h.io.hold(h.fixture.chatPath)
        let first = Task { await h.store.load(h.target, force: true) }
        try await h.wait("held") { await h.io.isHeld(h.fixture.chatPath) }
        // A newer load (a forced refresh) takes ownership and finishes first.
        await h.store.load(h.target, force: true)
        #expect(h.usable && h.texts().contains(h.fixture.expectedReply))
        await h.io.release(h.fixture.chatPath, status: 409, body: Self.refusal)
        await first.value
        await h.settle(150)
        #expect(await h.chatReads() - reads0 == 2, "the replaced load's refusal starts no read")
        #expect(h.usable && h.conversation.error == nil && h.texts().contains(h.fixture.expectedReply))
        await h.stop()
    }

    @Test func aRefusalForAConversationOffScreenRereadsWhileItsLoadStillOwnsIt() async throws {
        let h = try await H.start(.v2beta8)
        // Nothing selected and no view mounted: a load started elsewhere, such as a Review page.
        #expect(h.store.selection == nil)
        await h.io.hold(h.fixture.chatPath)
        let load = Task { await h.store.load(h.target, force: true) }
        try await h.wait("held") { await h.io.isHeld(h.fixture.chatPath) }
        await h.io.release(h.fixture.chatPath, status: 409, body: Self.refusal)
        await load.value
        await h.settle(150)
        #expect(await h.chatReads() == 2, "one re-read under the same rule")
        #expect(h.usable && h.texts().contains(h.fixture.expectedReply))
        await h.stop()
    }

    /// Shutdown while the read waits: the refusal starts no read. The owner stays current here (shutdown does not retire
    /// loads), so only the shutdown guard stops the re-read.
    @Test func aRefusalAfterShutdownIsNotReread() async throws {
        let (h, _) = try await Self.startOnEarlierRun()
        let reads0 = await h.chatReads()
        await h.io.hold(h.fixture.chatPath)
        let refresh = Task { await h.store.load(h.target, force: true) }
        try await h.wait("held") { await h.io.isHeld(h.fixture.chatPath) }
        h.store.shutdown()
        await h.io.release(h.fixture.chatPath, status: 409, body: Self.refusal)
        await refresh.value
        await h.settle(150)
        #expect(await h.chatReads() - reads0 == 1, "no re-read after shutdown")
        await h.stop()
    }

    /// The V2 fixture has no pending approval, so this test adds one by explicit setup: both the earlier and the current
    /// pages carry the same `permission_request` in `pendingPermissions`, on a live (not read-only) session. It must stay
    /// pending through the refusal, while the re-read is in flight, and after it.
    @Test func aPendingApprovalSurvivesTheRefusalAndTheReread() async throws {
        let h = try await H.start(.v2beta8)
        func withApproval(_ page: AnnexJSON, session: String) -> AnnexJSON {
            guard case .object(var body) = page else { return page }
            body["readOnly"] = .bool(false); body["state"] = .string("waiting_permission")
            body["pendingPermissions"] = .array([.object([
                "agentId": .string(h.fixture.selectedAgent), "sessionId": .string(session), "seq": .integer(12), "v": .integer(2),
                "ts": .integer(1_799_999_952_000), "type": .string("permission_request"),
                "data": .object(["requestId": .string("perm-fixture"), "toolName": .string("Bash"), "title": .string("Run ls"),
                                 "options": .array([.object(["optionId": .string("allow"), "label": .string("Allow"), "kind": .string("allow_once")])])]),
            ])])
            return .object(body)
        }
        func pendingID() -> String? {
            for case .approval(let a) in h.conversation.items where a.resolution == .pending { return a.id }
            return nil
        }
        await h.io.override(h.fixture.chatPath, status: 200, body: withApproval(h.page(reply: "Earlier run reply.", session: "sess_dispatch"), session: "sess_dispatch"))
        await h.select()
        try await h.wait("baseline") { h.usable && h.texts().contains("Earlier run reply.") }
        let baseline = pendingID()
        #expect(baseline == "perm-fixture", "setup: the approval is pending before the refusal")
        await h.io.override(h.fixture.chatPath, status: 200, body: withApproval(h.fixture.chatBody, session: "sess_dispatch"))
        let reads0 = await h.chatReads()
        await h.io.hold(h.fixture.chatPath)
        let refresh = Task { await h.store.load(h.target, force: true) }
        try await h.wait("held") { await h.io.isHeld(h.fixture.chatPath) }
        await h.io.hold(h.fixture.chatPath)   // also hold the re-read, to look at the state between
        await h.io.release(h.fixture.chatPath, status: 409, body: Self.refusal)
        try await h.wait("re-read held") { await h.io.isHeld(h.fixture.chatPath) }
        #expect(pendingID() == baseline, "pending kept after the refusal, while the re-read is in flight")
        #expect(h.conversation.isLoading && h.conversation.error == nil)
        await h.io.release(h.fixture.chatPath, status: 200, body: withApproval(h.fixture.chatBody, session: "sess_dispatch"))
        await refresh.value
        try await h.wait("current") { h.usable && h.texts().contains(h.fixture.expectedReply) }
        #expect(await h.chatReads() - reads0 == 2)
        #expect(pendingID() == baseline, "pending kept after the re-read")
        #expect(await h.io.posts == 0, "nothing approved or sent")
        await h.stop()
    }

    /// 401 peer_not_paired on the history read is not this refusal: no re-read, and the failure path as before.
    @Test func aPeerNotPairedRefusalIsNotReread() async throws {
        let (h, earlier) = try await Self.startOnEarlierRun()
        let reads0 = await h.chatReads()
        await h.io.override(h.fixture.chatPath, status: 401, body: .object(["error": .string("peer_not_paired")]))
        await h.store.load(h.target, force: true)
        await h.settle(150)
        let c = h.conversation
        #expect(await h.chatReads() - reads0 == 1, "no re-read")
        #expect(c.error == "Computer request failed (401): peer_not_paired.", "the failure text as before")
        #expect(c.requiresResync && !c.isLoading && c.items == earlier)
        #expect(await h.io.posts == 0)
        await h.stop()
    }

    @Test func otherRefusalsAreUnchanged() async throws {
        let (h, earlier) = try await Self.startOnEarlierRun()
        let reads0 = await h.chatReads()
        await h.io.override(h.fixture.chatPath, status: 409, body: .object(["error": .string("not_chat")]))
        await h.store.load(h.target, force: true)
        await h.settle(100)
        var c = h.conversation
        #expect(await h.chatReads() - reads0 == 1)
        #expect(c.error != nil && c.requiresResync && c.items == earlier)
        await h.io.override(h.fixture.chatPath, status: 500, body: .object(["error": .string("chat_failed"), "message": .string("The desktop couldn't read this chat.")]))
        await h.store.load(h.target, force: true)
        await h.settle(100)
        c = h.conversation
        #expect(await h.chatReads() - reads0 == 2)
        #expect(c.error == "The desktop couldn't read this chat." && c.requiresResync)
        await h.stop()
    }
}
