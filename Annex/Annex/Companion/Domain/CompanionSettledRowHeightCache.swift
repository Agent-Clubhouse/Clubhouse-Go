import Foundation

/// Only snapshot-driven text can opt in. A section revision, an expansion version and even a
/// visibility flag together cannot tell whether a child has just changed its own intrinsic size.
nonisolated struct CompanionSettledRowHeightKey: Hashable, Sendable {
    let id: String
    let revision: UInt64

    /// The section's scope metadata lists *possible* chips, before file confirmation, thumbnail
    /// lookup or viewport gating. Missing metadata is not proof that an assistant row is text-only.
    @MainActor init?(id: String, revision: UInt64, entry: CompanionTimelineEntry, hasNoContentReferences: Bool) {
        switch entry {
        case .row(.item(.notice)):
            break
        case .row(.item(.message(let message))):
            guard message.role == .user, case .you = message.display, message.images.isEmpty,
                  !message.isStreaming, message.delivery == .confirmed, message.queueState == nil else { return nil }
        case .slice(let message, let slice):
            guard message.role != .user, !message.isStreaming, !slice.awaitingUpdate, message.images.isEmpty,
                  hasNoContentReferences, slice.blocks.allSatisfy(Self.isText) else { return nil }
        default:
            // Questions, tool output, approvals, routed disclosures and future cards measure live.
            return nil
        }
        self.id = id
        self.revision = revision
    }

    private static func isText(_ block: CompanionMarkdownBlock) -> Bool {
        switch block {
        case .paragraph, .plain, .heading, .rule: true
        case .quote(let children): children.allSatisfy(isText)
        case .list(let list): list.items.allSatisfy { $0.blocks.allSatisfy(isText) }
        case .code, .table: false
        }
    }
}

/// One constrained pass of a settled stack. Both sizing and placement walk the current children:
/// dynamic rows are measured even when placement follows a size query with the same row count.
/// Only heights survive, never indices, subviews, messages or the results of intrinsic-size probes.
nonisolated struct CompanionSettledRowHeightCache<Traits: Equatable> {
    typealias Key = CompanionSettledRowHeightKey
    private var heights: [Key: CGFloat] = [:]
    private var width: CGFloat?
    private var traits: Traits?
    private let capacity: Int

    init(capacity: Int = 600) {
        self.capacity = max(0, capacity)
    }

    mutating func layout<Rows: Collection>(
        _ rows: Rows, width: CGFloat?, expectedWidth: CGFloat, traits: Traits,
        key: (Rows.Element) -> Key?, measure: (Rows.Element) -> CGSize,
        place: (Rows.Element, CGFloat, CGFloat) -> Void = { _, _, _ in }
    ) -> CGSize {
        // Exact widths only. Even a fractional point can change wrapping at a line boundary.
        let constrained = width == expectedWidth && expectedWidth > 0 && expectedWidth < .greatestFiniteMagnitude
        let reuse = constrained && self.width == width && self.traits == traits
        var next: [Key: CGFloat] = [:]
        if constrained { next.reserveCapacity(min(capacity, rows.count)) }
        var total: CGFloat = 0
        var widest: CGFloat = 0
        for row in rows {
            let rowKey = constrained ? key(row) : nil
            let height: CGFloat
            if reuse, let rowKey, let cached = heights[rowKey] {
                height = cached
            } else {
                let size = measure(row)
                height = size.height
                widest = max(widest, size.width)
            }
            if let rowKey, next.count < capacity, height.isFinite, height > 0 {
                next[rowKey] = height
            }
            place(row, total, height)
            total += height
        }
        if constrained {
            // Evict removed rows and superseded revisions without accumulating scroll history.
            self.width = width
            self.traits = traits
            heights = next
        }
        return CGSize(width: width ?? widest, height: total)
    }
}
