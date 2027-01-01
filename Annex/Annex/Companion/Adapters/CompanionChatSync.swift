import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// What the last read of a chat covered, so the next one can ask for only what came after it (`chatDelta`).
nonisolated struct CompanionChatBase: Sendable {
    /// Bounded pages: a first open shows the latest messages, and catching up takes them in larger steps.
    static let openLimit = 100, tailLimit = 500
    /// An older page, read as the reader nears the top. As large as the archive's.
    static let earlierLimit = 300
    /// A chat this far behind is opened again rather than caught up.
    static let maximumTailReads = 20

    /// What the transcript showed when the desktop answered. Only an unmoved transcript may be kept on a 304.
    struct Mark: Equatable, Sendable {
        let sessionID: String?
        var sequence: Int, queue: Int64, status: CompanionAgentStatus, capabilities: CompanionCapabilities
        init(_ projection: CompanionChatProjector) {
            sessionID = projection.sessionID
            sequence = projection.lastSequence; queue = projection.queueStateSequence
            status = projection.status; capabilities = projection.capabilities
        }
    }

    /// Session sequences mean something only within the desktop run that numbered them.
    var epoch: String
    var sessionID: String
    /// The desktop's last sequence, which can be past the last event it sent: some events aren't for this phone.
    var sequence: Int
    var hasEarlierMessages: Bool
    /// Where the next older page ends. Catching up leaves it alone: a tail says nothing of what came before.
    var nextBeforeSequence: Int64?
    var fileLinkRules: CompanionFileLinkRules
    var isReadOnly: Bool
    var etag: String?
    var mark: Mark
    /// The transcript from before a break in this chat's events. Live events after a break still show, but catching up
    /// starts here, so the missing ones between are asked for. Nil while nothing was missed.
    var beforeBreak: CompanionChatProjector?

    /// The cursor a page gives for the one before it. Nil at the start of the chat, from a desktop that sends none, and
    /// for a cursor that doesn't move back, which would otherwise ask for the same page for ever.
    static func cursor(in page: AnnexJSON, before: Int64? = nil) -> Int64? {
        guard page["truncated"].boolValue, let next = page["nextBeforeSeq"]?.integer, next > 0 else { return nil }
        return before.map { next < $0 } ?? true ? next : nil
    }

    enum Read: Sendable {
        /// 304: nothing happened since the last read.
        case unchanged
        /// Everything after the transcript this began from, oldest first. The last page also says how the chat stands now.
        case tail([AnnexJSON], etag: String?)
        /// The whole transcript to show, in place of any earlier one.
        case page(AnnexJSON, etag: String?)
    }

    /// Reads a chat from `start`, or its latest page when there's nothing to continue from.
    @concurrent static func read(agentID: String, from start: (base: CompanionChatBase, transcript: CompanionChatProjector)?,
                                 transport: any AnnexTransporting) async throws -> Read {
        if let start, let read = try await tail(agentID: agentID, base: start.base, transcript: start.transcript, transport: transport) { return read }
        try Task.checkCancellation()
        let page = try await transport.read(.chatHistory(agentID: agentID, sessionID: nil, beforeSeq: nil, limit: openLimit), ifNoneMatch: nil)
        guard let value = page.value else { throw AnnexTransportError.malformedResponse }
        return .page(value, etag: page.etag)
    }

    /// Nil when what came back can't be joined to `transcript`.
    private static func tail(agentID: String, base: CompanionChatBase, transcript: CompanionChatProjector,
                             transport: any AnnexTransporting) async throws -> Read? {
        var after = Int64(max(base.sequence, transcript.lastSequence))
        var highWater = after
        var validator = Mark(transcript) == base.mark ? base.etag : nil
        var pages: [AnnexJSON] = []
        while pages.count < maximumTailReads {
            try Task.checkCancellation()
            let answer = try await transport.read(.chatTail(agentID: agentID, sessionID: base.sessionID, afterSeq: after, limit: tailLimit),
                                                  ifNoneMatch: validator)
            guard let value = answer.value else { return validator == nil ? nil : .unchanged }
            validator = nil
            // The desktop couldn't continue, or is an older one that ignored the question: it sent the latest page instead.
            guard value["delta"] == .bool(true) else {
                // Then it answers from what it has at hand, which after the agent woke is only what followed. Its saved
                // history, read without `afterSeq`, has the rest.
                if value["gapReason"]?.string == "evicted" { return nil }
                if value["gap"] == .bool(true), value["truncated"].boolValue, value["events"].arrayValue.count < openLimit { return nil }
                return .page(value, etag: answer.etag)
            }
            // The projector ignores older events once a newer one is applied. Validate the entire tail before
            // committing any of it or its validator. Gaps in the numbering are legal for events not sent to phones.
            guard value["sessionId"]?.string == base.sessionID, value["epoch"]?.string == base.epoch,
                  value["agentId"] == nil || value["agentId"]?.string == agentID,
                  value["afterSeq"] == nil || value["afterSeq"]?.integer == after,
                  value["gap"] != .bool(true), case .array(let events)? = value["events"],
                  let last = value["lastSeq"]?.integer, last >= highWater,
                  case .bool(let hasMore)? = value["hasMore"] else { return nil }
            var next = after
            for event in events {
                guard event["sessionId"]?.string == base.sessionID, event["type"]?.string?.isEmpty == false,
                      let sequence = event["seq"]?.integer, sequence > next, sequence <= last else { return nil }
                next = sequence
            }
            pages.append(value)
            guard hasMore else { return .tail(pages, etag: answer.etag) }
            guard next > after else { return nil }
            after = next
            highWater = last
        }
        return nil
    }
}
