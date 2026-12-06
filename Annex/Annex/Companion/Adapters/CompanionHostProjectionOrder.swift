import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Value-only admission for one authenticated host. Session sequence numbers are local
/// to a chat, so neither a larger old-session sequence nor a later callback grants ownership.
nonisolated struct CompanionHostProjectionOrder: Sendable {
    private(set) var token = UUID()
    private(set) var snapshotRevision = UUID()
    private var controlEpoch: String?
    private var streamEpoch: String?
    private var retiredControlEpochs: Set<String> = []
    private var retiredStreamEpochs: Set<String> = []
    private var snapshotSequence: Int64?
    private var eventSequence: Int64?
    private struct Chat: Sendable {
        var session: String?
        var retired: Set<String> = []
        var revision = UUID()
    }
    private var chats: [CompanionTarget: Chat] = [:]

    mutating func invalidateReads() { token = UUID() }

    mutating func observeControlEpoch(_ epoch: String?) -> Bool {
        guard let epoch else { return true }
        guard !retiredControlEpochs.contains(epoch) else { return false }
        if let old = controlEpoch, old != epoch {
            retiredControlEpochs.insert(old)
            token = UUID(); chats = [:]; snapshotSequence = nil; eventSequence = nil
        }
        controlEpoch = epoch
        return true
    }

    mutating func admitSnapshot(_ envelope: AnnexEnvelope) -> Bool {
        if let epoch = envelope.controlEpoch, retiredControlEpochs.contains(epoch) { return false }
        if let epoch = envelope.epoch, retiredStreamEpochs.contains(epoch) { return false }
        // First validate the epoch before comparing its sequence with another epoch.
        guard observeControlEpoch(envelope.controlEpoch) else { return false }
        if let epoch = envelope.epoch {
            if let old = streamEpoch, old != epoch {
                retiredStreamEpochs.insert(old)
                token = UUID(); chats = [:]; snapshotSequence = nil; eventSequence = nil
            }
            streamEpoch = epoch
        }
        if let sequence = envelope.snapshotSequence {
            guard sequence >= max(snapshotSequence ?? 0, eventSequence ?? 0) else { return false }
            snapshotSequence = sequence
        }
        snapshotRevision = UUID()
        return true
    }

    func matches(_ envelope: AnnexEnvelope) -> Bool {
        (envelope.controlEpoch == nil || controlEpoch == nil || envelope.controlEpoch == controlEpoch)
            && (envelope.epoch == nil || streamEpoch == nil || envelope.epoch == streamEpoch)
    }

    mutating func admitEvent(_ envelope: AnnexEnvelope) -> Bool {
        guard matches(envelope) else { return false }
        if let sequence = envelope.seq {
            // Snapshots cover the catalog, not a chat transcript. Replayed chat events
            // still reach their own session-local sequence fence, including another
            // agent's events below this host's latest observed sequence.
            if envelope.type != "chat:event", sequence <= max(snapshotSequence ?? -1, eventSequence ?? -1) { return false }
            eventSequence = max(eventSequence ?? sequence, sequence)
        }
        return true
    }

    mutating func admitChat(_ event: AnnexJSON, target: CompanionTarget, projectedSession: String?) -> Bool {
        guard let session = event["sessionId"]?.string, let sequence = event["seq"]?.integer, sequence > 0,
              event["type"]?.string != nil else { return false }
        var chat = chats[target] ?? Chat(session: projectedSession)
        guard !chat.retired.contains(session) else { return false }
        if chat.session != session {
            // Only an explicit start can replace an already-known live session. A
            // previously unseen old session's end/chunk cannot claim the timeline.
            guard chat.session == nil || event["type"]?.string == "session_started" else { return false }
            if let old = chat.session { chat.retired.insert(old) }
            chat.session = session; chat.revision = UUID()
        }
        chats[target] = chat
        return true
    }

    func chatRevision(_ target: CompanionTarget) -> UUID? { chats[target]?.revision }

    func canInstallHistory(_ session: String?, target: CompanionTarget, since revision: UUID?) -> Bool {
        guard let chat = chats[target] else { return true }
        if let session, chat.retired.contains(session) { return false }
        return chat.revision == revision || chat.session == session
    }

    mutating func installHistory(_ session: String?, target: CompanionTarget) {
        var chat = chats[target] ?? Chat(session: nil)
        if chat.session != session {
            if let old = chat.session { chat.retired.insert(old) }
            chat.session = session; chat.revision = UUID()
        }
        chats[target] = chat
    }
}
