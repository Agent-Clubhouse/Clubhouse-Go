import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Archive reads never replace the live projection or its command session.
@MainActor final class CompanionArchiveReader: CompanionArchiveReading {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    private let transport: any AnnexTransporting
    private let target: CompanionTarget
    private let sessionID: String
    private let windows: Bool
    private var eventsBySequence: [Int64: AnnexJSON] = [:]
    private var readOnly = false

    init(transport: any AnnexTransporting, target: CompanionTarget, sessionID: String, windows: Bool = false) {
        self.transport = transport; self.target = target; self.sessionID = sessionID; self.windows = windows
    }

    /// Load one page at a time: each adds to the pages read when it began, so overlapping loads would lose one.
    func load(before: Int64?) async throws -> CompanionArchivePage {
        let snapshot = try await transport.read(.chatHistory(agentID: target.agentID, sessionID: sessionID, beforeSeq: before, limit: 300))
        guard snapshot["sessionId"]?.string == sessionID else {
            throw CompanionServiceError.unavailable("This saved session is no longer available.")
        }
        var accumulated = before == nil ? [:] : eventsBySequence
        for event in snapshot["events"].arrayValue {
            guard event["sessionId"]?.string == sessionID, let sequence = event["seq"]?.integer, sequence > 0 else { continue }
            accumulated[sequence] = event
        }
        // Keep the latest page's dead-session signal when an older page omits it.
        let dead: Bool
        if case .bool(let value)? = snapshot["readOnly"] { dead = value }
        else { dead = before == nil ? false : readOnly }
        let projection = await CompanionChatProjector.replayingSaved(accumulated, settlingQueue: dead)
        readOnly = dead
        eventsBySequence = accumulated
        let next = snapshot["nextBeforeSeq"]?.integer
        // A non-advancing cursor must never trap the user in an endless load loop.
        let cursor = next.flatMap { value in value > 0 && (before == nil || value < before!) ? value : nil }
        return .init(items: projection.items, nextBeforeSequence: cursor,
                     fileLinkRules: CompanionFileLinkRules.from(snapshot: snapshot, windows: windows))
    }
}
