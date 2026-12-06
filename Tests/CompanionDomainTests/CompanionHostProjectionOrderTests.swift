import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

struct CompanionHostProjectionOrderTests {
    private let target = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
    private func event(_ session: String, _ type: String = "session_started", sequence: Int64 = 1) -> AnnexJSON {
        .object(["sessionId": .string(session), "seq": .integer(sequence), "type": .string(type)])
    }
    @Test func retiredEpochsAndLowerSnapshotsCannotClaimTheHost() {
        var order = CompanionHostProjectionOrder()
        let first = order.admitSnapshot(.init(type: "snapshot", lastSeq: 50, epoch: "E1"))
        #expect(first)
        let token = order.token, revision = order.snapshotRevision
        let older = order.admitSnapshot(.init(type: "snapshot", lastSeq: 49, epoch: "E1"))
        #expect(!older && order.token == token && order.snapshotRevision == revision)
        let nextEpoch = order.admitSnapshot(.init(type: "snapshot", lastSeq: 1, epoch: "E2"))
        #expect(nextEpoch && order.token != token)
        let oldEpoch = order.admitSnapshot(.init(type: "snapshot", lastSeq: 999, epoch: "E1"))
        #expect(!oldEpoch)
        let oldEvent = order.admitEvent(.init(type: "chat:event", seq: 1_000, epoch: "E1"))
        #expect(!oldEvent)
        let fresh = order.admitEvent(.init(type: "agent:status", seq: 3, epoch: "E2"))
        #expect(fresh)
        let staleCatalog = order.admitSnapshot(.init(type: "snapshot", lastSeq: 2, epoch: "E2"))
        #expect(!staleCatalog)
        let replayedChat = order.admitEvent(.init(type: "chat:event", seq: 2, replayed: true, epoch: "E2"))
        #expect(replayedChat, "A catalog watermark must not discard missing chat replay")
        let staleStatus = order.admitEvent(.init(type: "agent:status", seq: 2, epoch: "E2"))
        #expect(!staleStatus)
    }
    @Test func hostScopeRetiresOldSessionsButAllowsSequenceRestartAfterEpochChange() {
        var order = CompanionHostProjectionOrder()
        _ = order.admitSnapshot(.init(type: "snapshot", lastSeq: 0, epoch: "E1"))
        order.installHistory("S1", target: target)
        let oldRead = order.chatRevision(target)
        let started = order.admitChat(event("S2"), target: target, projectedSession: "S1")
        #expect(started)
        let late = order.admitChat(event("S1", "session_ended", sequence: 999), target: target, projectedSession: "S2")
        #expect(!late)
        #expect(!order.canInstallHistory("S1", target: target, since: oldRead))
        #expect(order.canInstallHistory("S2", target: target, since: oldRead))
        let beforeEpoch = order.token
        _ = order.admitSnapshot(.init(type: "snapshot", lastSeq: 0, epoch: "E2"))
        #expect(order.token != beforeEpoch)
        let reused = order.admitChat(event("S1"), target: target, projectedSession: "S2")
        #expect(reused)
        let revision = order.chatRevision(target)
        _ = order.admitChat(event("S1", "agent_message_chunk", sequence: 2), target: target, projectedSession: "S1")
        #expect(order.canInstallHistory("S3", target: target, since: revision), "A current HTTP read can discover a genuinely newer session")
    }
    @Test func unseenForeignEndAndMalformedStartsCannotAdvanceOwnership() {
        var order = CompanionHostProjectionOrder()
        order.installHistory("S2", target: target)
        let revision = order.chatRevision(target)
        let unseen = order.admitChat(event("unseen-S1", "session_ended"), target: target, projectedSession: "S2")
        #expect(!unseen && order.chatRevision(target) == revision)
        let malformed = order.admitChat(event("S3", sequence: 0), target: target, projectedSession: "S2")
        #expect(!malformed && order.chatRevision(target) == revision)
    }
    @Test func onlyANewerExplicitStartCanResumeARetiredSession() {
        var order = CompanionHostProjectionOrder()
        order.installHistory("S1", target: target)
        _ = order.admitChat(event("S2"), target: target, projectedSession: "S1", hostSequence: 20)
        let inFlight = order.chatRevision(target)
        _ = order.admitChat(event("S2", sequence: 2), target: target, projectedSession: "S2", hostSequence: 50)
        #expect(!order.canInstallHistory("other-session", target: target, since: inFlight))
        let oldStart = order.admitChat(event("S1"), target: target, projectedSession: "S2", hostSequence: 40)
        #expect(!oldStart)
        let lateData = order.admitChat(event("S1", "agent_message_chunk", sequence: 999), target: target, projectedSession: "S2", hostSequence: 55)
        #expect(!lateData)
        let resumed = order.admitChat(event("S1"), target: target, projectedSession: "S2", hostSequence: 60)
        #expect(resumed)
        let resumedData = order.admitChat(event("S1", "agent_message_chunk", sequence: 2), target: target, projectedSession: "S1", hostSequence: 61)
        #expect(resumedData)
        order.installHistory("S3", target: target, observedBeforeRead: 100)
        let beforeRead = order.admitChat(event("S1"), target: target, projectedSession: "S3", hostSequence: 90)
        #expect(!beforeRead, "A start older than an authoritative read cannot reclaim its timeline")
    }

}
