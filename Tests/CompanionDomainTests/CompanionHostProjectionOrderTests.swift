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

    @Test func authoritativeHistoryCanResumeAndUnretireARetiredSession() {
        var order = CompanionHostProjectionOrder()
        order.installHistory("S1", target: target, observedBeforeRead: 10)
        _ = order.admitChat(event("S2"), target: target, projectedSession: "S1", hostSequence: 20)
        let afterS2 = order.chatRevision(target)
        #expect(order.isRetiredSession("S1", target: target))
        #expect(order.canInstallHistory("S1", target: target, since: afterS2), "A fresh read after S2 can authoritatively resume S1")
        order.installHistory("S1", target: target, observedBeforeRead: 30)
        #expect(!order.isRetiredSession("S1", target: target), "Installing resumed history must un-retire S1")
        #expect(order.isRetiredSession("S2", target: target))
        let resumedLive = order.admitChat(event("S1", "agent_message_chunk", sequence: 2), target: target, projectedSession: "S1", hostSequence: 31)
        #expect(resumedLive, "Live events for an un-retired session must be admitted")
    }

    @Test func controlEpochChangeRetiresOldStreamEpochAndViceVersa() {
        func envelope(type: String, seq: Int64? = nil, lastSeq: Int64? = nil, epoch: String? = nil, controlEpoch: String? = nil) -> AnnexEnvelope {
            var value = AnnexEnvelope(type: type, seq: seq, lastSeq: lastSeq, epoch: epoch)
            value.controlEpoch = controlEpoch
            return value
        }

        var order = CompanionHostProjectionOrder()
        let first = order.admitSnapshot(envelope(type: "snapshot", lastSeq: 10, epoch: "S1", controlEpoch: "C1"))
        #expect(first)
        let observedC2 = order.observeControlEpoch("C2")
        #expect(observedC2)
        let lateStreamEvent = order.admitEvent(envelope(type: "agent:status", seq: 11, epoch: "S1"))
        #expect(!lateStreamEvent, "Late old-stream WS event must be rejected after control epoch changes")
        let lateStreamSnapshot = order.admitSnapshot(envelope(type: "snapshot", lastSeq: 12, epoch: "S1"))
        #expect(!lateStreamSnapshot, "Late old-stream snapshot must be rejected after control epoch changes")
        let freshStreamSnapshot = order.admitSnapshot(envelope(type: "snapshot", lastSeq: 1, epoch: "S2"))
        #expect(freshStreamSnapshot)

        var symmetric = CompanionHostProjectionOrder()
        let symFirst = symmetric.admitSnapshot(envelope(type: "snapshot", lastSeq: 10, epoch: "S1", controlEpoch: "C1"))
        #expect(symFirst)
        let symNextStream = symmetric.admitSnapshot(envelope(type: "snapshot", lastSeq: 1, epoch: "S2"))
        #expect(symNextStream)
        let lateControl = symmetric.observeControlEpoch("C1")
        #expect(!lateControl, "Late old control epoch must be rejected after stream epoch changes")
        let lateControlEvent = symmetric.admitEvent(envelope(type: "agent:status", seq: 2, controlEpoch: "C1"))
        #expect(!lateControlEvent, "Late old-control WS event must be rejected after stream epoch changes")
        let freshControl = symmetric.observeControlEpoch("C2")
        #expect(freshControl)
        #expect(symmetric.observedSequence == 1)
    }

    @Test func serverRestartResetsSequencesAndChatsWithoutRetiringCurrentEpoch() {
        var order = CompanionHostProjectionOrder()
        let first = order.admitSnapshot(.init(type: "snapshot", lastSeq: 50, epoch: "E1"))
        #expect(first)
        let ev = order.admitEvent(.init(type: "agent:status", seq: 55, epoch: "E1"))
        #expect(ev)
        order.installHistory("S1", target: target, observedBeforeRead: 55)
        let switched = order.admitChat(event("S2"), target: target, projectedSession: "S1", hostSequence: 60)
        #expect(switched)
        let beforeToken = order.token

        order.resetForServerRestart()
        #expect(order.token != beforeToken)
        #expect(order.observedSequence == nil)
        #expect(!order.isRetiredSession("S1", target: target))
        let postSnap = order.admitSnapshot(.init(type: "snapshot", lastSeq: 1, epoch: "E1"))
        #expect(postSnap)
        let postEvent = order.admitEvent(.init(type: "agent:status", seq: 2, epoch: "E1"))
        #expect(postEvent)
        let postChat = order.admitChat(event("S1", sequence: 1), target: target, projectedSession: nil, hostSequence: 3)
        #expect(postChat)
    }

    @Test func realWireSnapshotsAndEventsEnforceWatermarksWithoutTopLevelEpoch() throws {
        let controlEpoch = try #require(try ContractFixtures.body("capabilities.json")["epoch"]?.string)
        func realWireSnapshot(lastSeq: Int64) throws -> AnnexEnvelope {
            guard case .object(var frame)? = try ContractFixtures.json("snapshot.json")["frame"],
                  case .object(var payload)? = frame["payload"] else {
                throw AnnexTransportError.malformedResponse
            }
            payload["lastSeq"] = .integer(lastSeq)
            frame["payload"] = .object(payload)
            var envelope = try JSONDecoder().decode(AnnexEnvelope.self, from: JSONEncoder().encode(AnnexJSON.object(frame)))
            #expect(envelope.epoch == nil && envelope.lastSeq == nil && envelope.snapshotSequence == lastSeq)
            envelope.controlEpoch = controlEpoch
            return envelope
        }
        func realWireEvent(seq: Int64, revision: String = "r1.3") throws -> AnnexEnvelope {
            guard case .object(var frame)? = try ContractFixtures.json("helper-routing-changed.json")["frames"].arrayValue.first,
                  case .object(var payload)? = frame["payload"] else {
                throw AnnexTransportError.malformedResponse
            }
            frame["seq"] = .integer(seq)
            payload["revision"] = .string(revision)
            frame["payload"] = .object(payload)
            let envelope = try JSONDecoder().decode(AnnexEnvelope.self, from: JSONEncoder().encode(AnnexJSON.object(frame)))
            #expect(envelope.epoch == nil && envelope.controlEpoch == nil && envelope.seq == seq)
            return envelope
        }
        func realWireChatStart(session: String, seq: Int64, replayed: Bool = true) throws -> (AnnexEnvelope, AnnexJSON) {
            guard case .object(var frame)? = try ContractFixtures.json("chat-events.json")["frames"].arrayValue.first,
                  case .object(var payload)? = frame["payload"],
                  case .object(var chatEvent)? = payload["event"] else {
                throw AnnexTransportError.malformedResponse
            }
            chatEvent["sessionId"] = .string(session)
            chatEvent["seq"] = .integer(1)
            payload["event"] = .object(chatEvent)
            frame["payload"] = .object(payload)
            frame["seq"] = .integer(seq)
            frame["replayed"] = .bool(replayed)
            let envelope = try JSONDecoder().decode(AnnexEnvelope.self, from: JSONEncoder().encode(AnnexJSON.object(frame)))
            #expect(envelope.epoch == nil && envelope.controlEpoch == nil && envelope.seq == seq)
            return (envelope, .object(chatEvent))
        }

        var order = CompanionHostProjectionOrder()
        let first = order.admitSnapshot(try realWireSnapshot(lastSeq: 50))
        #expect(first && order.observedSequence == 50)
        let olderSnap = order.admitSnapshot(try realWireSnapshot(lastSeq: 40))
        #expect(!olderSnap, "Older payload.lastSeq snapshot without top-level epoch must be rejected")
        let negativeSnap = order.admitSnapshot(try realWireSnapshot(lastSeq: -1))
        #expect(!negativeSnap)

        let freshEvent = order.admitEvent(try realWireEvent(seq: 55, revision: "r2.0"))
        #expect(freshEvent && order.observedSequence == 55)
        let duplicateEvent = order.admitEvent(try realWireEvent(seq: 55, revision: "r1.9"))
        #expect(!duplicateEvent, "Duplicate-seq WS event without top-level epoch must be rejected")
        let staleEvent = order.admitEvent(try realWireEvent(seq: 54, revision: "r1.3"))
        #expect(!staleEvent, "Stale WS event without top-level epoch must be rejected")
        let staleSnapAfterEvent = order.admitSnapshot(try realWireSnapshot(lastSeq: 54))
        #expect(!staleSnapAfterEvent, "Snapshot older than observed WS event without top-level epoch must be rejected")

        order.installHistory("sess_live", target: target, observedBeforeRead: order.observedSequence)
        let (replayedEnvelope, replayedStart) = try realWireChatStart(session: "sess_old", seq: 45, replayed: true)
        let replayedEventAdmitted = order.admitEvent(replayedEnvelope)
        #expect(replayedEventAdmitted, "Replayed chat events still reach their chat fence")
        let oldStart = order.admitChat(replayedStart, target: target, projectedSession: "sess_live", hostSequence: replayedEnvelope.seq)
        #expect(!oldStart, "Observed sequence seeded into installHistory must block an older replayed session_started")
        let (newerEnvelope, newerStart) = try realWireChatStart(session: "sess_next", seq: 56, replayed: false)
        let newerEventAdmitted = order.admitEvent(newerEnvelope)
        #expect(newerEventAdmitted)
        let newerStartAdmitted = order.admitChat(newerStart, target: target, projectedSession: "sess_live", hostSequence: newerEnvelope.seq)
        #expect(newerStartAdmitted)

        order.resetForServerRestart()
        #expect(order.observedSequence == nil)
        let postSnap = order.admitSnapshot(try realWireSnapshot(lastSeq: 1))
        #expect(postSnap)
        let postEvent = order.admitEvent(try realWireEvent(seq: 2))
        #expect(postEvent)
    }

}
