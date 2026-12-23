import Foundation
import Observation

// MARK: - Settled / Tail Split

/// Deterministic split of the mounted transcript window into a settled prefix (hosted in a child
/// `UIHostingController`) and an active tail (rendered in the outer `ScrollView`).
///
/// Rules:
/// - Every entry in `entries` appears in either `settled` or `tail` (`settled.count + tail.count == entries.count`).
/// - Slices of the same `rowID` are never split across the boundary.
/// - While any trailing entry is actively streaming or running, the trailing live run stays in `tail`
///   and all preceding entries live in `settled`.
/// - When idle, the newest row (all slices of the last `rowID`) stays in `tail` so a streaming reply
///   does not remount when `isStreaming` flips to `false`, and typing/keyboard updates never touch `settled`.
/// - Tiny transcripts (`entries.count <= 2` or single `rowID`) stay entirely in `tail` with zero child host overhead.
/// Tracks the active turn's tail start and bounded window start so running->completed tools and new
/// mid-turn tool insertions stay in `tail` without evicting `settled[0]` or rebuilding the settled
/// hosting controller mid-turn (Refs #1313).
@MainActor final class CompanionTranscriptSplitState {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    /// Hard upper bound on extra rows retained above `shownEntries` during a live turn so a runaway
    /// or uncleanly terminated turn can never grow the mounted window unboundedly.
    static let maxWindowHoldGrowth = 32
    var target: CompanionTarget? = nil
    var activeTurnTailStartID: String? = nil
    var activeTurnWindowStartID: String? = nil
    var wasLiveTurn: Bool = false
    /// Set once a turn finishes (or while the tail/window grew above its idle baseline) until a
    /// quiet post-turn pass promotes finished rows and trims the window back to `shownEntries`.
    var pendingQuietSettle: Bool = false
    /// Frozen `statRevision` captured while a live turn (or its quiet-settle window) is active so
    /// unrelated tail tool `advanceFileStats` bumps never rebuild the settled host mid-turn.
    /// Cleared on quiet settle, disconnect/recovery, error, scope change, or target switch.
    var frozenStatScope: CompanionFileStatScope? = nil
    var frozenStatRevision: UInt64? = nil

    func reset(for nextTarget: CompanionTarget? = nil) {
        target = nextTarget
        activeTurnTailStartID = nil
        activeTurnWindowStartID = nil
        wasLiveTurn = false
        pendingQuietSettle = false
        frozenStatScope = nil
        frozenStatRevision = nil
    }

    /// Releases the deferred turn hold during a quiet post-turn moment so one single pass promotes
    /// finished rows, trims the window back to `shownEntries`, and catches up any frozen `statRevision`.
    func releaseForQuietSettle() {
        activeTurnTailStartID = nil
        activeTurnWindowStartID = nil
        wasLiveTurn = false
        pendingQuietSettle = false
        frozenStatScope = nil
        frozenStatRevision = nil
    }

    func effectiveSettledStatRevision(
        for scope: CompanionFileStatScope?,
        current: UInt64,
        freeze: Bool
    ) -> UInt64? {
        guard freeze, let scope else {
            frozenStatScope = nil
            frozenStatRevision = nil
            return nil
        }
        if frozenStatScope == scope, let frozenStatRevision {
            return frozenStatRevision
        }
        frozenStatScope = scope
        frozenStatRevision = current
        return current
    }

    /// Fast pre-check resolving which entry ID `CompanionTimelineWindow` should retain without expanding
    /// any rows or parsing Markdown:
    /// - Checks `allowsHold`, `activeTurnWindowStartID`, live-turn presence (while following), and the
    ///   fast row-count lower bound (`rows.count - heldRowIndex <= limit + maxWindowHoldGrowth`) first.
    /// - Exact expanded entry-count capping for multi-slice rows is enforced during `buildWindow`'s single
    ///   `CompanionTimelineWindow` walk using the active `deferred` + `intent` view.
    func retainedWindowStartID(
        in rows: [CompanionTimelineRow],
        target nextTarget: CompanionTarget,
        limit: Int,
        followLatest: Bool,
        bookmarkEntryID: String?,
        allowsHold: Bool
    ) -> String? {
        if target != nextTarget {
            reset(for: nextTarget)
        }
        guard allowsHold else {
            activeTurnWindowStartID = nil
            activeTurnTailStartID = nil
            wasLiveTurn = false
            pendingQuietSettle = false
            frozenStatScope = nil
            frozenStatRevision = nil
            return followLatest ? nil : bookmarkEntryID
        }
        guard let held = activeTurnWindowStartID else {
            return followLatest ? nil : bookmarkEntryID
        }
        guard let heldRowIndex = rows.lastIndex(where: { $0.contains(entryID: held) }) else {
            activeTurnWindowStartID = nil
            pendingQuietSettle = false
            return followLatest ? nil : bookmarkEntryID
        }
        // Fast lower bound: every row expands to >= 1 entry, so exceeding the cap by row count alone
        // always exceeds the entry cap without expanding any row.
        let entryCap = max(0, limit) + Self.maxWindowHoldGrowth
        guard rows.count - heldRowIndex <= entryCap else {
            activeTurnWindowStartID = nil
            pendingQuietSettle = false
            return followLatest ? nil : bookmarkEntryID
        }
        if !followLatest {
            if let bookmarkEntryID,
               let bookmarkRowIndex = rows.lastIndex(where: { $0.contains(entryID: bookmarkEntryID) }),
               bookmarkRowIndex <= heldRowIndex {
                return bookmarkEntryID
            }
            return held
        }
        return held
    }

    /// Builds `CompanionTimelineWindow` in a single pass with the active `deferred` + `intent` view,
    /// enforcing the exact expanded-entry hold cap (`limit + maxWindowHoldGrowth`) with zero extra
    /// Markdown parses, zero duplicate window builds, and zero duplicate intent reservations.
    /// A paused reader's own `bookmarkEntryID` is never capped or trimmed away.
    func buildWindow(
        in rows: [CompanionTimelineRow],
        target nextTarget: CompanionTarget,
        limit: Int,
        followLatest: Bool,
        bookmarkEntryID: String?,
        allowsHold: Bool,
        deferred: CompanionDeferredMarkdown.Presentation? = nil,
        intent: CompanionStreamRenderIntent? = nil
    ) -> CompanionTimelineWindow {
        let retained = retainedWindowStartID(
            in: rows,
            target: nextTarget,
            limit: limit,
            followLatest: followLatest,
            bookmarkEntryID: bookmarkEntryID,
            allowsHold: allowsHold
        )
        let bookmarkMatchesRetained = !followLatest && bookmarkEntryID != nil && retained == bookmarkEntryID
        let retainingActiveHold = retained != nil && retained == activeTurnWindowStartID && !bookmarkMatchesRetained
        let maxEntries = retainingActiveHold ? (max(0, limit) + Self.maxWindowHoldGrowth) : nil
        let fallbackBookmark = (retainingActiveHold && !followLatest) ? bookmarkEntryID : nil
        let window = CompanionTimelineWindow(
            rows: rows,
            limit: limit,
            retaining: retained,
            maxRetainedEntries: maxEntries,
            fallbackRetaining: fallbackBookmark,
            deferred: deferred,
            intent: intent
        )
        if retainingActiveHold && window.didExceedRetainedEntryCap {
            activeTurnWindowStartID = nil
            pendingQuietSettle = false
        }
        return window
    }
}

enum CompanionTranscriptSplit {
    struct Result: Sendable {
        var settled: [CompanionTimelineEntry]
        var tail: [CompanionTimelineEntry]
    }

    nonisolated static func isLiveRow(_ row: CompanionTimelineRow) -> Bool {
        switch row {
        case .item(let item):
            switch item {
            case .message(let message):
                return message.isStreaming
            case .tool(let tool):
                return tool.state == .running
            case .approval, .question, .notice, .voiceCall:
                return false
            }
        case .tools(let tools):
            return tools.contains { $0.state == .running }
        case .activity(let parts):
            return parts.contains { $0.isRunning }
        case .routed(let message, _):
            return message.isStreaming
        case .desktopQuestions:
            return false
        }
    }

    nonisolated static func isLiveTailEntry(_ entry: CompanionTimelineEntry) -> Bool {
        switch entry {
        case .slice(let message, _):
            return message.isStreaming
        case .row(let row):
            return isLiveRow(row)
        }
    }

    private static func entry(_ entry: CompanionTimelineEntry, matchesHeldID heldID: String) -> Bool {
        if entry.id == heldID || entry.rowID == heldID { return true }
        guard case .row(let row) = entry else { return false }
        if row.contains(entryID: heldID) { return true }
        switch row {
        case .tools(let tools):
            return tools.contains { "tool:\($0.id)" == heldID || "tools:\($0.id)" == heldID }
        case .activity(let parts):
            return parts.contains { $0.id == heldID || "activity:\($0.id)" == heldID }
        case .item, .routed, .desktopQuestions:
            return false
        }
    }

    @MainActor
    static func split(
        _ entries: [CompanionTimelineEntry],
        target: CompanionTarget? = nil,
        state: CompanionTranscriptSplitState? = nil,
        allowsWindowHold: Bool = false,
        holdTailForInteraction: Bool = false,
        shownEntries: Int = CompanionTimelineWindow.pageSize
    ) -> Result {
        if let state, state.target != target {
            state.reset(for: target)
        }
        guard entries.count > 2 else {
            state?.reset(for: target)
            return Result(settled: [], tail: entries)
        }
        // Guarantee that NO live entry (streaming slice or running tool) ever enters the settled host,
        // regardless of how many non-live entries (e.g. >= 5 coalesced routed parts) follow it.
        let earliestLiveIndex = entries.firstIndex(where: isLiveTailEntry)
        let hasTrailingLive = earliestLiveIndex != nil
        var naturalTailStart = earliestLiveIndex ?? (entries.count - 1)
        let naturalBoundaryRowID = entries[naturalTailStart].rowID
        while naturalTailStart > 0 && entries[naturalTailStart - 1].rowID == naturalBoundaryRowID {
            naturalTailStart -= 1
        }
        var tailStart = naturalTailStart
        let mayHoldTail = allowsWindowHold || holdTailForInteraction
        // Hold the tail start across turn start (keeping the previous newest idle row in `tail`),
        // across mid-turn tool completions/folds, while awaiting a quiet post-turn settle, and while
        // the user is actively dragging/interacting (so dragging inside the quiet window never promotes
        // mid-drag), bounded by `maxWindowHoldGrowth` entries so long turns stay bounded.
        if let state,
           let previousID = state.activeTurnTailStartID,
           let previousIndex = entries.firstIndex(where: { Self.entry($0, matchesHeldID: previousID) }),
           entries.count - previousIndex <= CompanionTranscriptSplitState.maxWindowHoldGrowth {
            if hasTrailingLive || (mayHoldTail && (state.wasLiveTurn || state.pendingQuietSettle || previousIndex < naturalTailStart)) {
                tailStart = min(tailStart, previousIndex)
            }
        }
        // Never split slices of the same row across settled and tail.
        let boundaryRowID = entries[tailStart].rowID
        while tailStart > 0 && entries[tailStart - 1].rowID == boundaryRowID {
            tailStart -= 1
        }
        if let state {
            if hasTrailingLive {
                state.wasLiveTurn = true
                state.pendingQuietSettle = false
                state.activeTurnTailStartID = entries[tailStart].id
                if allowsWindowHold && state.activeTurnWindowStartID == nil {
                    state.activeTurnWindowStartID = entries.first?.id
                }
            } else {
                let hadLiveTurn = state.wasLiveTurn
                state.wasLiveTurn = false
                if mayHoldTail {
                    let tailGrew = tailStart < naturalTailStart
                    let windowGrew = allowsWindowHold && state.activeTurnWindowStartID != nil && entries.count > max(0, shownEntries)
                    if hadLiveTurn || state.pendingQuietSettle || tailGrew || windowGrew {
                        state.pendingQuietSettle = true
                        state.activeTurnTailStartID = entries[tailStart].id
                        if allowsWindowHold && state.activeTurnWindowStartID == nil {
                            state.activeTurnWindowStartID = entries.first?.id
                        }
                    } else if allowsWindowHold {
                        // Anchor idle window start and tail start so the next turn's first chunk
                        // causes 0 prefix evictions and 0 settled-host promotions.
                        state.pendingQuietSettle = false
                        state.activeTurnWindowStartID = entries.first?.id
                        state.activeTurnTailStartID = entries[tailStart].id
                    } else {
                        state.pendingQuietSettle = false
                        state.activeTurnTailStartID = nil
                    }
                } else {
                    state.pendingQuietSettle = false
                    state.activeTurnTailStartID = nil
                }
            }
        }
        guard tailStart > 0 else {
            return Result(settled: [], tail: entries)
        }
        return Result(
            settled: Array(entries[..<tailStart]),
            tail: Array(entries[tailStart...])
        )
    }
}

// MARK: - Viewport Visibility

/// Per-entry visibility token driven by the outer transcript viewport rather than `.onScrollVisibilityChange`
/// inside a nested `UIHostingController`. Only HTML chips and `CompanionFarRowDrawing` observe their own row's
/// token, so scrolling causes zero unrelated row rebuilds.
@MainActor @Observable final class CompanionEntryVisibilityToken: Equatable {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    var isVisible: Bool
    /// More than a screen away from the viewport, so its drawing can be dropped. False until a measured frame says so.
    var isFar: Bool

    init(isVisible: Bool = false, isFar: Bool = false) {
        self.isVisible = isVisible
        self.isFar = isFar
    }

    nonisolated static func == (lhs: CompanionEntryVisibilityToken, rhs: CompanionEntryVisibilityToken) -> Bool {
        lhs === rhs
    }
}

/// Maps transcript entry IDs to stable per-entry visibility tokens and updates only entries whose
/// viewport intersection actually changed.
@MainActor final class CompanionTranscriptViewportVisibility {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    private var tokens: [String: CompanionEntryVisibilityToken] = [:]
    private var visibleIDs: Set<String> = []
    private var farIDs: Set<String> = []
    /// Where the transcript is while the bars and the keyboard leave no room to read in. The reading position keeps
    /// the last metrics that had room, so layouts meanwhile would otherwise judge the rows by an old offset.
    var coveredMetrics: CompanionScrollMetrics?

    func token(for entryID: String) -> CompanionEntryVisibilityToken {
        if let existing = tokens[entryID] { return existing }
        let created = CompanionEntryVisibilityToken(isVisible: visibleIDs.contains(entryID), isFar: farIDs.contains(entryID))
        tokens[entryID] = created
        return created
    }

    func isVisible(_ entryID: String) -> Bool {
        visibleIDs.contains(entryID)
    }

    /// Updates visibility from layout-derived row frames and the scroll view's position.
    /// Returns true if any entry flipped visibility.
    @discardableResult
    func update(frames: [String: ClosedRange<Double>], metrics: CompanionScrollMetrics, margin: Double = 40) -> Bool {
        let metrics = coveredMetrics ?? metrics
        let screen = metrics.containerHeight
        guard screen > 0, !frames.isEmpty else { return false }
        let visibleTop = metrics.normalizedOffset
        let visibleBottom = metrics.offset + screen - metrics.bottomInset
        var next = Set<String>()
        var nextFar = Set<String>()
        for (id, row) in frames {
            if row.upperBound > visibleTop - margin && row.lowerBound < visibleBottom + margin {
                next.insert(id)
            }
            // From the whole scroll view: rows also show through the bars, and behind a keyboard while it closes.
            if row.upperBound < metrics.offset - screen || row.lowerBound > metrics.offset + 2 * screen {
                nextFar.insert(id)
            }
        }
        if nextFar != farIDs {
            for id in farIDs.subtracting(nextFar) { tokens[id]?.isFar = false }
            for id in nextFar.subtracting(farIDs) { tokens[id]?.isFar = true }
            farIDs = nextFar
        }
        // With no room between the bars and the keyboard, what you were reading stays marked.
        guard visibleBottom > visibleTop, next != visibleIDs else { return false }
        let turnedOff = visibleIDs.subtracting(next)
        let turnedOn = next.subtracting(visibleIDs)
        visibleIDs = next
        for id in turnedOff { tokens[id]?.isVisible = false }
        for id in turnedOn { tokens[id]?.isVisible = true }
        return true
    }

    func prune(keeping validIDs: Set<String>) {
        guard tokens.count > validIDs.count + 64 else { return }
        for key in tokens.keys where !validIDs.contains(key) {
            tokens.removeValue(forKey: key)
        }
        visibleIDs.formIntersection(validIDs)
        farIDs.formIntersection(validIDs)
    }

    func reset() {
        coveredMetrics = nil
        for id in visibleIDs { tokens[id]?.isVisible = false }
        visibleIDs.removeAll()
        for id in farIDs { tokens[id]?.isFar = false }
        farIDs.removeAll()
    }
}
