#if canImport(Darwin)
import Foundation

/// Value-only initial transcript window. Pixel alignment still belongs to the bounded restore.
struct CompanionReadingOpening: Equatable, Sendable {
    let followsLatest: Bool
    let shownEntries: Int
    let entryID: String?
    /// Set when more than a page of rows follows the bookmark: the window then stops there until read (#831).
    let windowLimit: Int?

    init(position: CompanionReadingPosition, hasMounted: Bool, initialLimit: Int, rows: [CompanionTimelineRow]) {
        followsLatest = position.followsLatest
        // Match the existing history task: only an already mounted bookmark owns an expanded window.
        shownEntries = hasMounted ? max(initialLimit, position.shownEntries) : initialLimit
        guard !position.followsLatest, let id = position.entryID,
              let index = rows.firstIndex(where: { $0.contains(entryID: id) }) else { entryID = nil; windowLimit = nil; return }
        let row = rows[index]
        windowLimit = rows.count - index > CompanionTranscriptWindow.pageSize ? CompanionTranscriptWindow.pageSize : nil
        // The paused opening window begins at this row's canonical entry. Do not prepare hidden Markdown.
        // Reuse the existing grouped-question alias rule, while keeping the original semantic bookmark intact.
        entryID = CompanionTimelineEntry.jumpTarget(for: id, in: CompanionTimelineEntry.entries(for: [row]))?.id
    }
}

extension CompanionTimelineEntry {
    /// Whether the transcript has a question or a visible reply from the main agent. Stops at the first one.
    static func hasReply(in entries: [CompanionTimelineEntry]) -> Bool {
        entries.contains { entry in
            let message: CompanionMessage
            switch entry {
            case .row(.item(.question)), .row(.desktopQuestions): return true
            case .row(.item(.message(let value))), .slice(let value, _): message = value
            default: return false
            }
            guard message.isUserFacingAssistant, case .you = message.display else { return false }
            return CompanionMessageRouting.stripTaskMarker(message.text).unicodeScalars
                .contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
        }
    }
}
#endif
