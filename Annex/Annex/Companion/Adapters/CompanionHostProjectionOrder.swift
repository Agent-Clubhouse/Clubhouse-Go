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
        var hostSequence: Int64?
    }
    private var chats: [CompanionTarget: Chat] = [:]

    var observedSequence: Int64? {
        if let snapshotSequence, let eventSequence { return max(snapshotSequence, eventSequence) }
        return snapshotSequence ?? eventSequence
    }

    mutating func invalidateReads() { token = UUID() }

    mutating func resetForServerRestart() {
        token = UUID()
        snapshotSequence = nil
        eventSequence = nil
        chats = [:]
    }

    mutating func resetChats() {
        chats = [:]
    }

    mutating func observeControlEpoch(_ epoch: String?) -> Bool {
        guard let epoch else { return true }
        guard !retiredControlEpochs.contains(epoch) else { return false }
        if let old = controlEpoch, old != epoch {
            retiredControlEpochs.insert(old)
            if let oldStream = streamEpoch {
                retiredStreamEpochs.insert(oldStream)
                streamEpoch = nil
            }
            token = UUID(); chats = [:]; snapshotSequence = nil; eventSequence = nil
        }
        controlEpoch = epoch
        return true
    }

    /// Events after `sequence` were announced but never applied, and are coming again.
    mutating func rewindEvents(to sequence: Int64) {
        if let last = eventSequence, last > sequence { eventSequence = sequence }
    }

    mutating func admitSnapshot(_ envelope: AnnexEnvelope) -> Bool {
        if let epoch = envelope.controlEpoch, retiredControlEpochs.contains(epoch) { return false }
        if let epoch = envelope.epoch, retiredStreamEpochs.contains(epoch) { return false }
        let controlChanged = envelope.controlEpoch != nil && controlEpoch != nil && envelope.controlEpoch != controlEpoch
        let streamChanged = envelope.epoch != nil && streamEpoch != nil && envelope.epoch != streamEpoch
        if !controlChanged && !streamChanged, let sequence = envelope.snapshotSequence {
            guard sequence >= max(snapshotSequence ?? 0, eventSequence ?? 0) else { return false }
        } else if let sequence = envelope.snapshotSequence, sequence < 0 {
            return false
        }
        if controlChanged || streamChanged {
            if let old = controlEpoch, old != envelope.controlEpoch {
                retiredControlEpochs.insert(old)
                controlEpoch = nil
            }
            if let old = streamEpoch, old != envelope.epoch {
                retiredStreamEpochs.insert(old)
                streamEpoch = nil
            }
            token = UUID(); chats = [:]; snapshotSequence = nil; eventSequence = nil
        }
        if let epoch = envelope.controlEpoch { controlEpoch = epoch }
        if let epoch = envelope.epoch { streamEpoch = epoch }
        if let sequence = envelope.snapshotSequence { snapshotSequence = sequence }
        snapshotRevision = UUID()
        return true
    }

    func matches(_ envelope: AnnexEnvelope) -> Bool {
        if let epoch = envelope.controlEpoch, retiredControlEpochs.contains(epoch) { return false }
        if let epoch = envelope.epoch, retiredStreamEpochs.contains(epoch) { return false }
        return (envelope.controlEpoch == nil || controlEpoch == nil || envelope.controlEpoch == controlEpoch)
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

    static func isWellFormedChatEvent(_ event: AnnexJSON) -> Bool {
        guard event["sessionId"]?.string != nil, let sequence = event["seq"]?.integer, sequence > 0,
              event["type"]?.string != nil else { return false }
        return true
    }

    func hasKnownSession(for target: CompanionTarget, projectedSession: String?) -> Bool {
        (chats[target]?.session ?? projectedSession) != nil
    }

    mutating func admitChat(_ event: AnnexJSON, target: CompanionTarget, projectedSession: String?, hostSequence: Int64? = nil) -> Bool {
        guard let session = event["sessionId"]?.string, let sequence = event["seq"]?.integer, sequence > 0,
              event["type"]?.string != nil else { return false }
        var chat = chats[target] ?? Chat(session: projectedSession)
        if chat.retired.contains(session) {
            // An explicit, newer journaled start may deliberately resume an older
            // session. Ordinary late data/end events never acquire that authority.
            guard event["type"]?.string == "session_started", let hostSequence,
                  chat.hostSequence.map({ hostSequence > $0 }) ?? true else { return false }
            chat.retired.remove(session)
        }
        if chat.session != session {
            // A start or lifecycle state can announce a session whose start was missed. A
            // previously unseen old session's end/chunk cannot claim the timeline.
            guard chat.session == nil || event["type"]?.string == "session_started" || event["type"]?.string == "session_state" else { return false }
            if let hostSequence, let previous = chat.hostSequence, hostSequence <= previous { return false }
            if let old = chat.session { chat.retired.insert(old) }
            chat.session = session; chat.revision = UUID()
            chat.hostSequence = hostSequence ?? chat.hostSequence
        }
        if event["type"]?.string == "session_started" {
            if let hostSequence {
                if chat.hostSequence.map({ hostSequence > $0 }) ?? true {
                    chat.hostSequence = hostSequence; chat.revision = UUID()
                }
            } else { chat.revision = UUID() }
        }
        chats[target] = chat
        return true
    }

    func isRetiredSession(_ session: String?, target: CompanionTarget) -> Bool {
        session.map { chats[target]?.retired.contains($0) == true } ?? false
    }

    func chatRevision(_ target: CompanionTarget) -> UUID? { chats[target]?.revision }

    func canInstallHistory(_ session: String?, target: CompanionTarget, since revision: UUID?) -> Bool {
        guard let chat = chats[target] else { return true }
        return chat.revision == revision || chat.session == session
    }

    mutating func installHistory(_ session: String?, target: CompanionTarget, observedBeforeRead: Int64? = nil) {
        var chat = chats[target] ?? Chat(session: nil)
        if let session { chat.retired.remove(session) }
        if chat.session != session {
            if let old = chat.session { chat.retired.insert(old) }
            chat.session = session; chat.revision = UUID()
        }
        if let observedBeforeRead { chat.hostSequence = max(chat.hostSequence ?? observedBeforeRead, observedBeforeRead) }
        chats[target] = chat
    }
}
