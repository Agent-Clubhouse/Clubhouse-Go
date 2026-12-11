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

enum CompanionAssistantNavigation {
    static func targets(in entries: [CompanionTimelineEntry]) -> [String] {
        var seen: Set<String> = []
        return entries.compactMap { entry in
            let message: CompanionMessage
            switch entry {
            case .row(.item(.question)), .row(.desktopQuestions): return entry.id
            case .row(.item(.message(let value))), .slice(let value, _): message = value
            default: return nil
            }
            // A long reply has an entry per slice; read its text once, and only as far as its first visible character.
            guard message.isUserFacingAssistant, case .you = message.display, !seen.contains(message.id),
                  CompanionMessageRouting.stripTaskMarker(message.text).unicodeScalars
                    .contains(where: { !CharacterSet.whitespacesAndNewlines.contains($0) }),
                  seen.insert(message.id).inserted else { return nil }
            return entry.id
        }
    }
    static func destination(in targets: [String], frames: [String: ClosedRange<Double>], viewportTop: Double, forward: Bool) -> String? {
        if forward { return targets.first { (frames[$0]?.lowerBound ?? -.infinity) > viewportTop + 1 } }
        return targets.last { (frames[$0]?.lowerBound ?? .infinity) < viewportTop - 1 }
    }

    static func nextDestination(in targets: [String], frames: [String: ClosedRange<Double>], metrics: CompanionScrollMetrics) -> String? {
        guard !metrics.isAtTrueBottom,
              let id = destination(in: targets, frames: frames, viewportTop: metrics.normalizedOffset, forward: true),
              let frame = frames[id] else { return nil }
        let visibleBottom = metrics.normalizedOffset + max(0, metrics.containerHeight - metrics.topInset - metrics.bottomInset)
        let destinationOffset = min(max(0, frame.lowerBound), metrics.maximumOffset)
        guard frame.upperBound > visibleBottom + 1, abs(destinationOffset - metrics.normalizedOffset) > 1 else { return nil }
        return id
    }

    static func previous(in targets: [String], before current: String?) -> String? {
        guard let current, let index = targets.firstIndex(of: current) else { return targets.last }
        return index > 0 ? targets[index - 1] : nil
    }
    static func next(in targets: [String], after current: String?) -> String? {
        guard let current, let index = targets.firstIndex(of: current) else { return nil }
        return index + 1 < targets.count ? targets[index + 1] : nil
    }
}
#endif
