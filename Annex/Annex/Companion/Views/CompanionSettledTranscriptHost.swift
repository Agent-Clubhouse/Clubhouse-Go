import SwiftUI
import UIKit
import os
import ClubhouseTransport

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

// MARK: - Viewport Visibility & Layout Invalidation

/// Per-entry visibility token driven by the outer transcript viewport rather than `.onScrollVisibilityChange`
/// inside a nested `UIHostingController`. Only HTML chips observe their own row's token, so scrolling causes
/// zero unrelated row rebuilds.
@MainActor @Observable final class CompanionEntryVisibilityToken: Equatable {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    var isVisible: Bool

    init(isVisible: Bool = false) {
        self.isVisible = isVisible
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

    func token(for entryID: String) -> CompanionEntryVisibilityToken {
        if let existing = tokens[entryID] { return existing }
        let created = CompanionEntryVisibilityToken(isVisible: visibleIDs.contains(entryID))
        tokens[entryID] = created
        return created
    }

    func isVisible(_ entryID: String) -> Bool {
        visibleIDs.contains(entryID)
    }

    /// Updates visibility from layout-derived row frames and scroll viewport metrics.
    /// Returns true if any entry flipped visibility.
    @discardableResult
    func update(frames: [String: ClosedRange<Double>], offset: Double, viewportHeight: Double, margin: Double = 40) -> Bool {
        guard viewportHeight > 0, !frames.isEmpty else { return false }
        let top = offset - margin
        let bottom = offset + viewportHeight + margin
        var next = Set<String>()
        for (id, range) in frames where range.upperBound > top && range.lowerBound < bottom {
            next.insert(id)
        }
        guard next != visibleIDs else { return false }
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
    }

    func reset() {
        for id in visibleIDs { tokens[id]?.isVisible = false }
        visibleIDs.removeAll()
    }
}

/// Non-observable invalidation bridge called when asynchronous row content inside the settled section
/// changes height (HTML thumbnail loaded, image decoded, or details loaded). Routes straight to the
/// settled host controller's remeasure path without re-evaluating `CompanionSettledHostedRoot.body`.
@MainActor final class CompanionSettledLayoutInvalidator {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    weak var controller: CompanionSettledHostViewController? = nil

    func invalidate() {
        controller?.invalidateChildLayout()
    }
}

extension EnvironmentValues {
    @Entry var companionEntryViewportVisibility: CompanionEntryVisibilityToken? = nil
    @Entry var companionSettledLayoutInvalidator: CompanionSettledLayoutInvalidator? = nil
    @Entry var companionTranscriptViewportVisibility: CompanionTranscriptViewportVisibility? = nil
}

// MARK: - Layout-Derived Reading Frame Sink

/// Observable revision bumped only when the outer transcript needs to run `handleReadingFramesUpdated`
/// (e.g. bookmark restoration, `Show earlier`, jumps, or non-following geometry shifts). Stays silent
/// during pinned streaming chunks so tail height changes do not trigger a second transcript pass.
@MainActor @Observable final class CompanionLayoutFrameSignal {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    var revision: UInt64 = 0

    func bump() {
        revision &+= 1
        #if DEBUG
        CompanionSettledEnvironmentProbe.onFrameSignalBump?(revision)
        #endif
    }
}

/// Non-observable bridge between `CompanionSettledVStackLayout`, `CompanionTailVStackLayout`,
/// `CompanionTranscriptRootLayout`, and `CompanionReadingViewport`.
///
/// Writes `readingViewport.frames` and `readingViewport.frameContentHeight` synchronously during
/// `placeSubviews` so restoration and jumps immediately see exact coordinates, while coalescing
/// asynchronous signal notifications outside the SwiftUI layout pass.
@MainActor final class CompanionLayoutFrameSink {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    private var settledLocalFrames: [String: ClosedRange<Double>] = [:]
    private var tailLocalFrames: [String: ClosedRange<Double>] = [:]
    private var settledOriginY: Double = 0
    private var tailOriginY: Double = 0
    private var topPadding: Double = 24
    private var contentHeight: Double = 0
    private var hasSettled: Bool = false
    private var hasTail: Bool = false
    private var pendingNotify: Bool = false
    /// Whether the queued post-layout task should bump `signal` on wake.
    private var pendingWake: Bool = false
    /// Whether a layout update requiring `handleReadingFramesUpdated` has not yet been claimed
    /// by either `handleReadingFramesUpdated` or a synchronous consumer (`jump`).
    private var hasUnhandledSignalUpdate: Bool = false
    struct CommitResult: Equatable {
        let claimed: Bool
        let isCurrentGeneration: Bool
    }

    private var pendingFrames: [String: ClosedRange<Double>]? = nil
    private var pendingContentHeight: Double? = nil
    private var lastReportedFrames: [String: ClosedRange<Double>] = [:]
    private var lastReportedContentHeight: Double = -1
    private(set) var positionGeneration: UInt64 = 0
    private var pendingGeneration: UInt64 = 0
    private var lastReportedGeneration: UInt64 = 0
    var shouldNotifySignal: Bool = true
    weak var viewport: CompanionReadingViewport? = nil
    weak var signal: CompanionLayoutFrameSignal? = nil
    weak var viewportVisibility: CompanionTranscriptViewportVisibility? = nil

    /// Advances the scroll-position/intent generation whenever any writer moves or claims the
    /// viewport (restoration, jump, Latest, native top, Show earlier, drag, rotation compensation,
    /// or test positionController). Already-staged deferred frame batches measured under an older
    /// generation still update `viewport.frames` and observers on commit, but `handleReadingFramesUpdated`
    /// will not scroll or overwrite the newer command from that stale batch.
    func advancePositionGeneration() {
        positionGeneration &+= 1
    }

    func bind(
        viewport: CompanionReadingViewport,
        signal: CompanionLayoutFrameSignal,
        visibility: CompanionTranscriptViewportVisibility,
        mountToken: CompanionReadingMountToken? = nil
    ) {
        if let previousViewport = self.viewport, previousViewport !== viewport {
            CompanionReadingMountRegistry.unbindSink(self, from: previousViewport)
        }
        guard CompanionReadingMountRegistry.bindSink(self, to: viewport, mountToken: mountToken) else {
            unbind()
            return
        }
        self.viewport = viewport
        self.signal = signal
        self.viewportVisibility = visibility
        #if DEBUG
        CompanionSettledEnvironmentProbe.onFrameSinkBind?(self, signal)
        #endif
    }

    func unbind() {
        if let viewport {
            CompanionReadingMountRegistry.unbindSink(self, from: viewport)
        }
        self.viewport = nil
        self.signal = nil
        self.viewportVisibility = nil
        self.pendingWake = false
    }

    /// True when deferred frames/height or an unhandled layout update are waiting to be committed.
    /// Checked as a single O(1) flag on every `onScrollGeometryChange` frame during steady scrolling.
    var hasPendingCommit: Bool {
        pendingFrames != nil || pendingContentHeight != nil || hasUnhandledSignalUpdate
    }

    /// True when the root layout includes a settled section (`settledOriginY != nil`).
    var hasSettledSection: Bool { hasSettled }

    /// True when `CompanionSettledVStackLayout.placeSubviews` has reported at least one settled row frame.
    var hasSettledLocalFrames: Bool { !settledLocalFrames.isEmpty }

    /// Commits any deferred layout frames into `viewport` atomically and claims the unhandled
    /// layout-update bit. Returns `true` iff this caller claimed an unhandled layout update
    /// (deferred frames/height or a direct-write settled change). Whichever consumer runs first
    /// (`handleReadingFramesUpdated` or a synchronous `jump`) claims the bit; a later `.onChange`
    /// delivery for an already-claimed revision receives `false` and skips duplicate save/`scrollTo`
    /// work. Any subsequent layout `recompute` after this call sets the bit again and notifies.
    @discardableResult
    func commitPending(to viewport: CompanionReadingViewport) -> Bool {
        commitPendingWithGeneration(to: viewport).claimed
    }

    @discardableResult
    func commitPendingWithGeneration(to viewport: CompanionReadingViewport) -> CommitResult {
        var claimed = false
        var batchGeneration = lastReportedGeneration
        var hadPendingPayload = false
        #if DEBUG
        if let frames = pendingFrames {
            CompanionSettledEnvironmentProbe.onBeforePendingFrameCommit?(frames)
        }
        #endif
        if let frames = pendingFrames {
            viewport.frames = frames
            pendingFrames = nil
            claimed = true
            hadPendingPayload = true
        }
        if let height = pendingContentHeight {
            viewport.frameContentHeight = height
            pendingContentHeight = nil
            claimed = true
            hadPendingPayload = true
        }
        if hadPendingPayload {
            batchGeneration = pendingGeneration
        }
        if hasUnhandledSignalUpdate {
            hasUnhandledSignalUpdate = false
            claimed = true
        }
        pendingWake = false
        guard claimed else { return CommitResult(claimed: false, isCurrentGeneration: false) }
        return CommitResult(claimed: true, isCurrentGeneration: batchGeneration == positionGeneration)
    }

    /// Re-publishes this sink's most recently measured layout into `viewport` if the viewport's
    /// frames or content height are currently missing (e.g. cleared after `pending*` was already
    /// consumed) without re-triggering layout or bumping `frameSignal`.
    @discardableResult
    func republishLastReportedIfMissing(to viewport: CompanionReadingViewport) -> Bool {
        guard lastReportedContentHeight >= 0 else { return false }
        let needsHeight = viewport.frameContentHeight == nil
        let needsFrames = viewport.frames.isEmpty && !lastReportedFrames.isEmpty
        guard needsHeight || needsFrames else { return false }
        if needsFrames { viewport.frames = lastReportedFrames }
        if needsHeight { viewport.frameContentHeight = lastReportedContentHeight }
        return true
    }

    func updateSettled(localFrames: [String: ClosedRange<Double>]) {
        guard settledLocalFrames != localFrames else { return }
        settledLocalFrames = localFrames
        recompute(settledChanged: true)
    }

    func clearSettled() {
        guard !settledLocalFrames.isEmpty else { return }
        settledLocalFrames.removeAll()
        recompute(settledChanged: true)
    }

    func updateTail(localFrames: [String: ClosedRange<Double>]) {
        guard tailLocalFrames != localFrames else { return }
        tailLocalFrames = localFrames
        recompute(settledChanged: false)
    }

    func clearTail() {
        guard !tailLocalFrames.isEmpty else { return }
        tailLocalFrames.removeAll()
        recompute(settledChanged: false)
    }

    func updateRoot(topPadding: Double, settledOriginY: Double?, tailOriginY: Double?, contentHeight: Double) {
        let nextHasSettled = settledOriginY != nil
        let nextHasTail = tailOriginY != nil
        let nextSettledY = settledOriginY ?? 0
        let nextTailY = tailOriginY ?? 0
        let settledMoved = hasSettled != nextHasSettled || abs(self.settledOriginY - nextSettledY) >= 0.5
        let changed = settledMoved
            || hasTail != nextHasTail
            || abs(self.tailOriginY - nextTailY) >= 0.5
            || abs(self.topPadding - topPadding) >= 0.5
            || abs(self.contentHeight - contentHeight) >= 0.5
        guard changed else { return }
        self.topPadding = topPadding
        self.hasSettled = nextHasSettled
        self.settledOriginY = nextSettledY
        self.hasTail = nextHasTail
        self.tailOriginY = nextTailY
        self.contentHeight = contentHeight
        recompute(settledChanged: settledMoved)
    }

    private func recompute(settledChanged: Bool) {
        var combined: [String: ClosedRange<Double>] = [:]
        combined.reserveCapacity((hasSettled ? settledLocalFrames.count : 0) + (hasTail ? tailLocalFrames.count : 0))
        if hasSettled {
            let offset = topPadding + settledOriginY
            for (id, range) in settledLocalFrames {
                combined[id] = (range.lowerBound + offset)...(range.upperBound + offset)
            }
        }
        if hasTail {
            let offset = topPadding + tailOriginY
            for (id, range) in tailLocalFrames {
                combined[id] = (range.lowerBound + offset)...(range.upperBound + offset)
            }
        }
        let totalHeight = topPadding + contentHeight
        let framesChanged = combined != lastReportedFrames
        let heightChanged = abs(totalHeight - lastReportedContentHeight) >= 0.5
        guard framesChanged || heightChanged else { return }
        lastReportedFrames = combined
        lastReportedContentHeight = totalHeight

        let canWriteToBoundViewport: Bool = {
            guard let viewport else { return false }
            return CompanionReadingMountRegistry.canSinkWrite(self, to: viewport)
        }()

        if shouldNotifySignal {
            // Hold frames until `handleReadingFramesUpdated` commits them atomically with restoration,
            // matching `.onPreferenceChange(CompanionReadingFrames.self)` ordering.
            pendingFrames = combined
            pendingContentHeight = totalHeight
            pendingGeneration = positionGeneration
            hasUnhandledSignalUpdate = true
            if canWriteToBoundViewport {
                schedulePostLayoutUpdate(notifySignal: true)
            }
            return
        }

        pendingFrames = nil
        pendingContentHeight = nil
        guard canWriteToBoundViewport, let viewport else { return }
        viewport.frames = combined
        viewport.frameContentHeight = totalHeight
        if settledChanged {
            lastReportedGeneration = positionGeneration
            hasUnhandledSignalUpdate = true
        }

        // In steady-state following mode, update viewport visibility asynchronously outside layout.
        if viewportVisibility != nil || settledChanged {
            schedulePostLayoutUpdate(notifySignal: settledChanged)
        }
    }

    private func schedulePostLayoutUpdate(notifySignal: Bool) {
        if notifySignal { pendingWake = true }
        guard !pendingNotify else { return }
        pendingNotify = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pendingNotify = false
            let shouldBump = self.pendingWake && self.hasUnhandledSignalUpdate
            self.pendingWake = false
            guard let viewport = self.viewport,
                  CompanionReadingMountRegistry.canSinkWrite(self, to: viewport) else {
                return
            }
            if let metrics = viewport.metrics, let visibility = self.viewportVisibility {
                let activeFrames = self.pendingFrames ?? viewport.frames
                let height = max(0, metrics.containerHeight - metrics.topInset - metrics.bottomInset)
                visibility.update(frames: activeFrames, offset: metrics.normalizedOffset, viewportHeight: height)
            }
            if shouldBump {
                #if DEBUG
                if let deferWake = CompanionSettledEnvironmentProbe.deferFrameSignalWake,
                   deferWake({ [weak self] in
                       guard let self, let viewport = self.viewport,
                             CompanionReadingMountRegistry.canSinkWrite(self, to: viewport) else { return }
                       self.signal?.bump()
                   }) {
                    return
                }
                #endif
                self.signal?.bump()
            }
        }
    }
}

// MARK: - Layout Keys & Stack Layouts

nonisolated enum CompanionTranscriptPartKind: Equatable, Sendable {
    case header
    case settled
    case tail
    case endSpacer
}

nonisolated struct CompanionTranscriptPartKey: LayoutValueKey {
    static let defaultValue: CompanionTranscriptPartKind = .header
}

nonisolated struct CompanionEntryFrameIDsKey: LayoutValueKey {
    static let defaultValue: [String] = []
}

/// On iOS 26.5, XCUITest enumerates matching elements by AX depth. The child hosting boundary adds three
/// containers around settled rows; give direct SwiftUI tail rows the same depth so indexed
/// queries retain chronological order. Containers also keep VoiceOver within each section.
struct CompanionTranscriptTailAccessibilityOrder: ViewModifier {
    func body(content: Content) -> some View {
        content
            .accessibilityElement(children: .contain)
            .modifier(CompanionTranscriptAccessibilityContainer())
            .modifier(CompanionTranscriptAccessibilityContainer())
            .modifier(CompanionTranscriptAccessibilityContainer())
    }
}

/// Adds an AX container without changing layout. The empty container forces SwiftUI to
/// create a parent even when content already consists of a single container with children.
/// It has no label, traits, size, or focusable content.
private struct CompanionTranscriptAccessibilityContainer: ViewModifier {
    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            content
            Color.clear.frame(width: 0, height: 0)
                .accessibilityElement(children: .contain)
        }
        .accessibilityElement(children: .contain)
    }
}

/// Top-level vertical stack inside the transcript `ScrollView` that records the exact `minY` of the
/// settled host and live tail plus total content height into `CompanionLayoutFrameSink`.
struct CompanionTranscriptRootLayout: Layout {
    let topPadding: Double
    let sink: CompanionLayoutFrameSink
    let settledHeightVersion: UInt64

    struct Cache {
        var sizes: [CGSize] = []
        var totalHeight: CGFloat = 0
        var width: CGFloat = -1
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.width = -1
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width = proposal.width ?? 0
        var total: CGFloat = 0
        var sizes: [CGSize] = []
        sizes.reserveCapacity(subviews.count)
        let childProposal = ProposedViewSize(width: proposal.width, height: nil)
        for subview in subviews {
            let size = subview.sizeThatFits(childProposal)
            sizes.append(size)
            total += size.height
        }
        cache.sizes = sizes
        cache.totalHeight = total
        cache.width = width
        return CGSize(width: proposal.width ?? (sizes.map(\.width).max() ?? 0), height: total)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let childProposal = ProposedViewSize(width: bounds.width, height: nil)
        var y = bounds.minY
        var settledOriginY: Double? = nil
        var tailOriginY: Double? = nil
        for (index, subview) in subviews.enumerated() {
            let size: CGSize
            if cache.sizes.count == subviews.count, abs(cache.width - bounds.width) < 0.5 {
                size = cache.sizes[index]
            } else {
                size = subview.sizeThatFits(childProposal)
            }
            let localY = Double(y - bounds.minY)
            switch subview[CompanionTranscriptPartKey.self] {
            case .settled: settledOriginY = localY
            case .tail: tailOriginY = localY
            case .header, .endSpacer: break
            }
            subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: size.height))
            y += size.height
        }
        let totalHeight = Double(y - bounds.minY)
        MainActor.assumeIsolated {
            sink.updateRoot(topPadding: topPadding, settledOriginY: settledOriginY, tailOriginY: tailOriginY, contentHeight: totalHeight)
        }
    }
}

/// Weak observer bridge so `CompanionSettledVStackLayout` inside the child `UIHostingController` can notify
/// `CompanionSettledHostViewController` synchronously when an expansion toggle or late media load changes height.
@MainActor final class CompanionSettledHostHeightObserver {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    weak var controller: CompanionSettledHostViewController? = nil

    func acceptsLayoutWidth(_ width: CGFloat) -> Bool {
        guard width > 0 else { return false }
        guard let controller, controller.expectedLayoutWidth > 0 else { return true }
        return abs(width - controller.expectedLayoutWidth) < 0.5
    }

    func noteMeasuredHeight(_ height: CGFloat) {
        controller?.noteChildLayoutHeightChanged(height)
    }
}

/// Vertical stack for settled rows inside the child `UIHostingController`. Computes exact row frames for
/// `CompanionLayoutFrameSink` and notifies `CompanionSettledHostHeightObserver` when total height changes.
struct CompanionSettledVStackLayout: Layout {
    let sink: CompanionLayoutFrameSink
    let heightObserver: CompanionSettledHostHeightObserver
    let expansion: CompanionTranscriptExpansion
    let settledRevision: UInt64

    struct Cache {
        var sizes: [CGSize] = []
        var totalHeight: CGFloat = 0
        var width: CGFloat = -1
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.width = -1
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width = proposal.width ?? 0
        let childProposal = ProposedViewSize(width: proposal.width, height: nil)
        var sizes: [CGSize] = []
        sizes.reserveCapacity(subviews.count)
        var total: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(childProposal)
            sizes.append(size)
            total += size.height
        }
        cache.sizes = sizes
        cache.totalHeight = total
        cache.width = width > 0 ? width : -1
        return CGSize(width: proposal.width ?? (sizes.map(\.width).max() ?? 0), height: total)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let childProposal = ProposedViewSize(width: bounds.width, height: nil)
        var y = bounds.minY
        var localFrames: [String: ClosedRange<Double>] = [:]
        localFrames.reserveCapacity(subviews.count)
        let reuseCache = cache.sizes.count == subviews.count
            && abs(cache.width - bounds.width) < 0.5
            && bounds.width > 0
        for (index, subview) in subviews.enumerated() {
            let size = reuseCache ? cache.sizes[index] : subview.sizeThatFits(childProposal)
            let localMinY = Double(y - bounds.minY)
            let localMaxY = localMinY + Double(size.height)
            for id in subview[CompanionEntryFrameIDsKey.self] {
                localFrames[id] = localMinY...localMaxY
            }
            subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: size.height))
            y += size.height
        }
        // Single-pass handoff from `sizeThatFits` -> `placeSubviews`; never reuse stale sizes across later passes.
        cache.width = -1
        let totalHeight = y - bounds.minY
        MainActor.assumeIsolated {
            // Ignore unconstrained-width intrinsic-sizing probes from `UIHostingController` so they
            // never overwrite width-constrained settled row frames or cached height with single-line metrics.
            guard heightObserver.acceptsLayoutWidth(bounds.width) else { return }
            sink.updateSettled(localFrames: localFrames)
            heightObserver.noteMeasuredHeight(totalHeight)
        }
    }
}

/// Uncached vertical stack for the small live streaming tail in the outer `ScrollView`.
struct CompanionTailVStackLayout: Layout {
    let sink: CompanionLayoutFrameSink

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let childProposal = ProposedViewSize(width: proposal.width, height: nil)
        var total: CGFloat = 0
        var maxWidth: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(childProposal)
            total += size.height
            maxWidth = max(maxWidth, size.width)
        }
        return CGSize(width: proposal.width ?? maxWidth, height: total)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let childProposal = ProposedViewSize(width: bounds.width, height: nil)
        var y = bounds.minY
        var localFrames: [String: ClosedRange<Double>] = [:]
        localFrames.reserveCapacity(subviews.count)
        for subview in subviews {
            let size = subview.sizeThatFits(childProposal)
            let localMinY = Double(y - bounds.minY)
            let localMaxY = localMinY + Double(size.height)
            for id in subview[CompanionEntryFrameIDsKey.self] {
                localFrames[id] = localMinY...localMaxY
            }
            subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: size.height))
            y += size.height
        }
        MainActor.assumeIsolated {
            sink.updateTail(localFrames: localFrames)
        }
    }
}

// MARK: - Equatable Environment Bridge

/// Single `Equatable` snapshot of every environment value bridged across the child `UIHostingController`
/// boundary. Any change in any listed key updates the child host; unchanged streaming/typing ticks skip
/// child host updates completely.
struct CompanionSettledEnvironmentSnapshot: Equatable {
    var colorScheme: ColorScheme
    var dynamicTypeSize: DynamicTypeSize
    var reduceMotion: Bool
    var legibilityWeight: LegibilityWeight?
    var layoutDirection: LayoutDirection
    var scenePhase: ScenePhase
    var palette: CompanionPalette
    var contentPresenter: CompanionContentPresenter?
    var fullEventPresenter: CompanionFullEventPresenter?
    var markdownBlockPresenter: CompanionMarkdownBlockPresenter?
    var senderResolver: CompanionSenderResolver
    var performanceCounterID: ObjectIdentifier?
    var openURLRelayID: ObjectIdentifier?
    /// Used only when no `CompanionOpenURLRelay` is in the environment (e.g. standalone test mounts).
    var standaloneOpenURLToken: UInt64 = 0
}

/// Non-`Equatable` object references paired with `CompanionSettledEnvironmentSnapshot` so the child
/// host receives live object instances without breaking value equality.
struct CompanionSettledEnvironmentRefs {
    var performanceCounter: AnnexPerformanceCounter?
    var openURLRelay: CompanionOpenURLRelay?
    var fallbackOpenURL: OpenURLAction?
    var invalidator: CompanionSettledLayoutInvalidator
    var viewportVisibility: CompanionTranscriptViewportVisibility
}

#if DEBUG
@MainActor enum CompanionSettledEnvironmentProbe {
    struct Observed: Equatable {
        var colorScheme: ColorScheme
        var dynamicTypeSize: DynamicTypeSize
        var reduceMotion: Bool
        var legibilityWeight: LegibilityWeight?
        var layoutDirection: LayoutDirection
        var scenePhase: ScenePhase
        var palette: CompanionPalette
        var hasContentPresenter: Bool
        var hasFullEventPresenter: Bool
        var hasMarkdownBlockPresenter: Bool
        var senderResolver: CompanionSenderResolver
        var performanceCounterID: ObjectIdentifier?
        var openURLRelayID: ObjectIdentifier?
        var hasInvalidator: Bool
        var hasViewportVisibility: Bool
    }
    static var onSettledRow: (@MainActor (Observed, @escaping @MainActor (URL) -> Void) -> Void)?
    static var onSettledImageTile: (@MainActor (_ imageID: String, _ open: @escaping @MainActor () -> Void) -> Void)?
    static var onHostLifecycle: (@MainActor (_ event: String, _ hasParentVC: Bool, _ childHasParent: Bool) -> Void)?
    static var onHostUpdate: (@MainActor (_ settledRevision: UInt64) -> Void)?
    static var onFrameSignalBump: (@MainActor (_ revision: UInt64) -> Void)?
    static var onBeforePendingFrameCommit: (@MainActor (_ pendingFrames: [String: ClosedRange<Double>]) -> Void)?
    static var deferFrameSignalWake: (@MainActor (_ release: @escaping @MainActor () -> Void) -> Bool)?
    static var onFrameSinkBind: (@MainActor (_ sink: CompanionLayoutFrameSink, _ signal: CompanionLayoutFrameSignal) -> Void)?
}
#endif

/// Child `UIHostingController` for settled transcript rows that severs its link to any ancestor
/// `UINavigationController`, `UITabBarController`, or `UISplitViewController` while preserving real
/// UIKit parent/child containment (`addChild` / `didMove(toParent:)`) for text selection, edit and
/// context menus, keyboard handling, and VoiceOver focus.
///
/// Without this isolation, SwiftUI's `UIHostingController.resolveRequiredBridges`, `ToolbarBridge`,
/// `_UIHostingView.isPresentedInNavigationController`, and `_willMove(toParent:)` discover the
/// enclosing `NavigationStack`'s `UIKitNavigationController` via `self.navigationController`.
///
/// Main-actor UIKit lifecycle; reviewed in `docs/isolated-deinit.md` (`main_actor` policy).
@MainActor private final class CompanionSettledChildHostingController: UIHostingController<CompanionSettledHostedRoot> {
    override var navigationController: UINavigationController? { nil }
    override var tabBarController: UITabBarController? { nil }
    override var splitViewController: UISplitViewController? { nil }
}

// MARK: - Child Hosting Controller & UIViewControllerRepresentable Bridge

/// Root view mounted inside the child `UIHostingController` for settled transcript rows.
/// Applies all bridged environment values above an `.equatable()` `CompanionSettledRowsList` so
/// environment-only updates (e.g. an HTML thumbnail finishing or a theme/palette change) propagate
/// straight to interested leaf rows without re-evaluating `ForEach(cache.rowOrder)`.
struct CompanionSettledHostedRoot: View {
    let revision: UInt64
    let cache: CompanionTranscriptSectionCache
    let store: CompanionStore
    let expansion: CompanionTranscriptExpansion
    let frameSink: CompanionLayoutFrameSink
    let heightObserver: CompanionSettledHostHeightObserver
    let environment: CompanionSettledEnvironmentSnapshot
    let refs: CompanionSettledEnvironmentRefs

    var body: some View {
        let content = CompanionSettledRowsList(
            revision: revision,
            cache: cache,
            store: store,
            expansion: expansion,
            frameSink: frameSink,
            heightObserver: heightObserver,
            viewportVisibility: refs.viewportVisibility
        )
        .equatable()
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.colorScheme, environment.colorScheme)
        .environment(\.dynamicTypeSize, environment.dynamicTypeSize)
        .environment(\.legibilityWeight, environment.legibilityWeight)
        .environment(\.layoutDirection, environment.layoutDirection)
        .environment(\.scenePhase, environment.scenePhase)
        .environment(\.companionPalette, environment.palette)
        .environment(\.companionContentPresenter, environment.contentPresenter)
        .environment(\.companionFullEventPresenter, environment.fullEventPresenter)
        .environment(\.companionMarkdownBlockPresenter, environment.markdownBlockPresenter)
        .environment(\.companionSenderResolver, environment.senderResolver)
        .environment(\.companionPerformanceCounter, refs.performanceCounter)
        .environment(\.companionSettledLayoutInvalidator, refs.invalidator)
        .environment(\.companionTranscriptViewportVisibility, refs.viewportVisibility)

        if let relay = refs.openURLRelay {
            content.modifier(CompanionStableOpenURLModifier(relay: relay))
        } else if let fallbackOpenURL = refs.fallbackOpenURL {
            content.environment(\.openURL, fallbackOpenURL)
        } else {
            content
        }
    }
}

private struct CompanionSettledRowsList: View, Equatable {
    let revision: UInt64
    let cache: CompanionTranscriptSectionCache
    let store: CompanionStore
    let expansion: CompanionTranscriptExpansion
    let frameSink: CompanionLayoutFrameSink
    let heightObserver: CompanionSettledHostHeightObserver
    let viewportVisibility: CompanionTranscriptViewportVisibility

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision
            && lhs.cache === rhs.cache
            && lhs.store === rhs.store
            && lhs.expansion === rhs.expansion
            && lhs.frameSink === rhs.frameSink
            && lhs.heightObserver === rhs.heightObserver
            && lhs.viewportVisibility === rhs.viewportVisibility
    }

    var body: some View {
        #if DEBUG
        if let target = cache.target {
            let _ = CompanionConversationBuildProbe.recordSettledSection?(target, cache.rowOrder.count)
        }
        #endif
        CompanionSettledVStackLayout(
            sink: frameSink,
            heightObserver: heightObserver,
            expansion: expansion,
            settledRevision: revision
        ) {
            ForEach(cache.rowOrder, id: \.self) { id in
                if let row = cache.rowSnapshots[id] {
                    CompanionTranscriptEntryRow(
                        id: id,
                        revision: row.revision,
                        cache: cache,
                        store: store,
                        expansion: expansion,
                        liveSnapshots: nil
                    )
                    .equatable()
                    .environment(\.companionEntryViewportVisibility, viewportVisibility.token(for: id))
                    .layoutValue(key: CompanionEntryFrameIDsKey.self, value: row.entry.frameIDs)
                    #if DEBUG
                    .background {
                        if CompanionSettledEnvironmentProbe.onSettledRow != nil, id == cache.rowOrder.first {
                            CompanionSettledEnvironmentReader()
                        }
                    }
                    #endif
                }
            }
        }
    }
}

#if DEBUG
private struct CompanionSettledEnvironmentReader: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.legibilityWeight) private var legibilityWeight
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.companionPalette) private var palette
    @Environment(\.companionContentPresenter) private var contentPresenter
    @Environment(\.companionFullEventPresenter) private var fullEventPresenter
    @Environment(\.companionMarkdownBlockPresenter) private var markdownBlockPresenter
    @Environment(\.companionSenderResolver) private var senderResolver
    @Environment(\.companionPerformanceCounter) private var performanceCounter
    @Environment(\.companionOpenURLRelay) private var openURLRelay
    @Environment(\.companionSettledLayoutInvalidator) private var invalidator
    @Environment(\.companionTranscriptViewportVisibility) private var viewportVisibility
    @Environment(\.openURL) private var openURL

    var body: some View {
        let observed = CompanionSettledEnvironmentProbe.Observed(
            colorScheme: colorScheme,
            dynamicTypeSize: dynamicTypeSize,
            reduceMotion: reduceMotion,
            legibilityWeight: legibilityWeight,
            layoutDirection: layoutDirection,
            scenePhase: scenePhase,
            palette: palette,
            hasContentPresenter: contentPresenter != nil,
            hasFullEventPresenter: fullEventPresenter != nil,
            hasMarkdownBlockPresenter: markdownBlockPresenter != nil,
            senderResolver: senderResolver,
            performanceCounterID: performanceCounter.map(ObjectIdentifier.init),
            openURLRelayID: openURLRelay.map(ObjectIdentifier.init),
            hasInvalidator: invalidator != nil,
            hasViewportVisibility: viewportVisibility != nil
        )
        let action = openURL
        let _ = CompanionSettledEnvironmentProbe.onSettledRow?(observed, { url in action(url) })
        return Color.clear.allowsHitTesting(false).accessibilityHidden(true)
    }
}
#endif

enum CompanionSettledAccessibilityFocus: Equatable, Sendable {
    /// VoiceOver focused a settled row without moving the scroll view (already visible or top-aligned).
    /// Carries the live `UIScrollView` normalized offset (`contentOffset.y + adjustedContentInset.top`) when available.
    case pausedInPlace(liveNormalizedOffset: Double?)
    /// VoiceOver revealed an offscreen settled row by moving synchronously to `normalizedOffset`.
    case revealed(normalizedOffset: Double)
}

/// Container `UIViewController` that embeds the settled transcript `UIHostingController` with real UIKit
/// parent/child containment (`addChild`/`didMove(toParent:)`) so text selection edit menus, context menus,
/// and VoiceOver accessibility focus work seamlessly inside the outer SwiftUI `ScrollView`.
///
/// Main-actor UIKit lifecycle; reviewed in `docs/isolated-deinit.md` (`main_actor` policy).
@MainActor final class CompanionSettledHostViewController: UIViewController {
    private(set) var hostingController: UIHostingController<CompanionSettledHostedRoot>?
    private let heightObserver = CompanionSettledHostHeightObserver()
    private var lastSettledRevision: UInt64 = 0
    private var lastCacheID: ObjectIdentifier?
    private var lastStoreID: ObjectIdentifier?
    private var lastExpansionID: ObjectIdentifier?
    private var lastEnvironment: CompanionSettledEnvironmentSnapshot?
    private var activeLayoutWidth: CGFloat = 0
    /// Pairs the last measured height with the exact width it was measured at so a layout-width
    /// transition can never return a cached height belonging to a different width.
    private var cachedMeasuredSize: CGSize? = nil
    var expectedLayoutWidth: CGFloat {
        if activeLayoutWidth > 0 { return activeLayoutWidth }
        return viewIfLoaded?.bounds.width ?? 0
    }
    private var needsRemeasure: Bool = true
    private var pendingOuterResize: Bool = false
    private var pendingLayoutInvalidation: Bool = false
    private var needsChildLayoutSync: Bool = true
    private var accessibilityObserver: NSObjectProtocol?
    #if DEBUG
    private(set) var layoutInvalidationMeasureCount: Int = 0
    private(set) var windowChildLayoutSyncCount: Int = 0
    #endif
    var onChildHeightChanged: (@MainActor () -> Void)?
    var onAccessibilityFocusInSettled: (@MainActor (CompanionSettledAccessibilityFocus) -> Void)?

    init(
        revision: UInt64,
        cache: CompanionTranscriptSectionCache,
        store: CompanionStore,
        expansion: CompanionTranscriptExpansion,
        frameSink: CompanionLayoutFrameSink,
        environment: CompanionSettledEnvironmentSnapshot,
        refs: CompanionSettledEnvironmentRefs
    ) {
        super.init(nibName: nil, bundle: nil)
        heightObserver.controller = self
        refs.invalidator.controller = self
        let root = CompanionSettledHostedRoot(
            revision: revision,
            cache: cache,
            store: store,
            expansion: expansion,
            frameSink: frameSink,
            heightObserver: heightObserver,
            environment: environment,
            refs: refs
        )
        let hosting = CompanionSettledChildHostingController(rootView: root)
        // Keep `.intrinsicContentSize` so UIKit/SwiftUI keeps accessibility and hit-testing geometry
        // synchronized when settled rows resize dynamically (e.g. disclosure toggles), but omit
        // `.preferredContentSize` and guard `placeSubviews` by `expectedLayoutWidth` so unconstrained
        // intrinsic-size probes never overwrite width-constrained frames or cached height.
        hosting.sizingOptions = [.intrinsicContentSize]
        hosting.safeAreaRegions = []
        hosting.view.backgroundColor = .clear
        Self.applyEnvironmentTraits(environment, to: hosting)
        self.hostingController = hosting
        self.lastSettledRevision = revision
        self.lastCacheID = ObjectIdentifier(cache)
        self.lastStoreID = ObjectIdentifier(store)
        self.lastExpansionID = ObjectIdentifier(expansion)
        self.lastEnvironment = environment
        refs.performanceCounter?.redraw(.transcript)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Sever the ancestor navigation/tab/split controller link so UIKit scroll-edge heuristics and
    /// SwiftUI's child `UIHostingController` bridges never touch the enclosing `NavigationStack`'s
    /// navigation bar, while keeping real `parent` containment for selection, menus, keyboard, and
    /// accessibility.
    override var navigationController: UINavigationController? { nil }
    override var tabBarController: UITabBarController? { nil }
    override var splitViewController: UISplitViewController? { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        guard let hosting = hostingController else { return }
        addChild(hosting)
        hosting.view.frame = view.bounds
        view.addSubview(hosting.view)
        hosting.didMove(toParent: self)
        #if DEBUG
        CompanionSettledEnvironmentProbe.onHostLifecycle?("viewDidLoad", parent != nil, hosting.parent === self)
        #endif
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if needsChildLayoutSync {
            viewIfLoaded?.setNeedsLayout()
        }
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent != nil {
            startObservingAccessibilityFocus()
            if needsChildLayoutSync {
                viewIfLoaded?.setNeedsLayout()
            }
        } else {
            stopObservingAccessibilityFocus()
        }
        #if DEBUG
        CompanionSettledEnvironmentProbe.onHostLifecycle?(parent != nil ? "didMoveToParent" : "removedFromParent", parent != nil, hostingController?.parent === self)
        #endif
    }

    private var isMissingSettledFrames: Bool {
        guard let hosting = hostingController else { return false }
        return !hosting.rootView.cache.rowOrder.isEmpty && !hosting.rootView.frameSink.hasSettledLocalFrames
    }

    private func syncChildHostingLayout(
        to targetFrame: CGRect,
        hosting: UIHostingController<CompanionSettledHostedRoot>,
        onWindow: Bool,
        scheduleInvalidationIfMissing: Bool
    ) {
        UIView.performWithoutAnimation {
            hosting.view.frame = targetFrame
            hosting.view.setNeedsLayout()
            hosting.view.layoutIfNeeded()
            if onWindow && isMissingSettledFrames {
                // UIHostingController can skip `CompanionSettledVStackLayout.placeSubviews` when
                // `hosting.view.frame` was already equal to `targetFrame`. Nudging height by 0.25 pt
                // (preserving exact width) forces a real bounds-change layout pass without altering
                // any row height or tripping the 0.5 pt height-change threshold.
                hosting.view.frame = CGRect(x: 0, y: 0, width: targetFrame.width, height: targetFrame.height + 0.25)
                hosting.view.setNeedsLayout()
                hosting.view.layoutIfNeeded()
                hosting.view.frame = targetFrame
            }
        }
        guard onWindow else { return }
        if isMissingSettledFrames {
            needsChildLayoutSync = true
            if scheduleInvalidationIfMissing {
                invalidateChildLayout()
            }
        } else {
            needsChildLayoutSync = false
            #if DEBUG
            windowChildLayoutSyncCount += 1
            #endif
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let hosting = hostingController else { return }
        if view.bounds.width > 0 {
            if let cached = cachedMeasuredSize, abs(cached.width - view.bounds.width) >= 0.5 {
                cachedMeasuredSize = nil
                needsRemeasure = true
            }
            activeLayoutWidth = view.bounds.width
        }
        let targetFrame = CGRect(origin: .zero, size: view.bounds.size)
        if hosting.view.frame != targetFrame || needsChildLayoutSync || isMissingSettledFrames {
            let onWindow = view.window != nil && view.bounds.width > 0 && view.bounds.height > 0
            syncChildHostingLayout(
                to: targetFrame,
                hosting: hosting,
                onWindow: onWindow,
                scheduleInvalidationIfMissing: true
            )
        }
    }

    func update(
        revision: UInt64,
        cache: CompanionTranscriptSectionCache,
        store: CompanionStore,
        expansion: CompanionTranscriptExpansion,
        frameSink: CompanionLayoutFrameSink,
        environment: CompanionSettledEnvironmentSnapshot,
        refs: CompanionSettledEnvironmentRefs
    ) {
        guard let hosting = hostingController else { return }
        refs.invalidator.controller = self
        let cacheID = ObjectIdentifier(cache)
        let storeID = ObjectIdentifier(store)
        let expansionID = ObjectIdentifier(expansion)
        let unchanged = lastSettledRevision == revision
            && lastCacheID == cacheID
            && lastStoreID == storeID
            && lastExpansionID == expansionID
            && lastEnvironment == environment
        guard !unchanged else { return }

        lastSettledRevision = revision
        lastCacheID = cacheID
        lastStoreID = storeID
        lastExpansionID = expansionID
        lastEnvironment = environment
        needsRemeasure = true
        refs.performanceCounter?.redraw(.transcript)

        #if DEBUG
        CompanionSettledEnvironmentProbe.onHostUpdate?(revision)
        #endif

        let root = CompanionSettledHostedRoot(
            revision: revision,
            cache: cache,
            store: store,
            expansion: expansion,
            frameSink: frameSink,
            heightObserver: heightObserver,
            environment: environment,
            refs: refs
        )
        UIView.performWithoutAnimation {
            Self.applyEnvironmentTraits(environment, to: hosting)
            hosting.rootView = root
            // Synchronously size and lay out in the same CoreAnimation transaction so tail -> settled
            // promotion produces <= 1 pt jump and immediately updates layout-derived reading frames.
            let measureWidth = activeLayoutWidth > 0 ? activeLayoutWidth : view.bounds.width
            if measureWidth > 0 {
                let measured = hosting.sizeThatFits(in: CGSize(width: measureWidth, height: .greatestFiniteMagnitude)).height
                let previous = cachedMeasuredSize?.height ?? 0
                activeLayoutWidth = measureWidth
                cachedMeasuredSize = CGSize(width: measureWidth, height: measured)
                needsRemeasure = false
                hosting.view.frame = CGRect(x: 0, y: 0, width: measureWidth, height: measured)
                hosting.view.layoutIfNeeded()
                if abs(measured - previous) >= 0.5 {
                    view.invalidateIntrinsicContentSize()
                    scheduleOuterResize()
                }
            } else {
                view.invalidateIntrinsicContentSize()
            }
        }
    }

    func measureSize(forWidth width: CGFloat) -> CGSize {
        let clamped = max(1, width)
        activeLayoutWidth = clamped
        if !needsRemeasure, let cached = cachedMeasuredSize, abs(cached.width - clamped) < 0.5 {
            return CGSize(width: clamped, height: cached.height)
        }
        guard let hosting = hostingController else {
            return CGSize(width: clamped, height: 0)
        }
        let measured = hosting.sizeThatFits(in: CGSize(width: clamped, height: .greatestFiniteMagnitude)).height
        cachedMeasuredSize = CGSize(width: clamped, height: measured)
        needsRemeasure = false
        return CGSize(width: clamped, height: measured)
    }

    private static func applyEnvironmentTraits(
        _ environment: CompanionSettledEnvironmentSnapshot,
        to hosting: UIHostingController<CompanionSettledHostedRoot>
    ) {
        // Sync UIKit trait overrides with the bridged SwiftUI environment so UIKit-backed context
        // menus, text-selection callouts/handles, RTL layout, Dynamic Type, and Bold Text stay
        // consistent inside the child `UIHostingController`.
        hosting.traitOverrides.userInterfaceStyle = (environment.colorScheme == .dark) ? .dark : .light
        hosting.traitOverrides.layoutDirection = (environment.layoutDirection == .rightToLeft) ? .rightToLeft : .leftToRight
        hosting.traitOverrides.preferredContentSizeCategory = UIContentSizeCategory(environment.dynamicTypeSize)
        if let weight = environment.legibilityWeight {
            hosting.traitOverrides.legibilityWeight = (weight == .bold) ? .bold : .regular
        } else {
            hosting.traitOverrides.remove(UITraitLegibilityWeight.self)
        }
    }

    private func scheduleOuterResize() {
        guard !pendingOuterResize else { return }
        pendingOuterResize = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pendingOuterResize = false
            if let hosting = self.hostingController, let cached = self.cachedMeasuredSize, cached.width > 0 {
                let targetFrame = CGRect(origin: .zero, size: cached)
                if hosting.view.frame != targetFrame || self.needsChildLayoutSync || self.isMissingSettledFrames {
                    let onWindow = self.view.window != nil && self.view.bounds.width > 0 && self.view.bounds.height > 0
                    self.syncChildHostingLayout(
                        to: targetFrame,
                        hosting: hosting,
                        onWindow: onWindow,
                        scheduleInvalidationIfMissing: false
                    )
                }
            }
            self.view.invalidateIntrinsicContentSize()
            self.onChildHeightChanged?()
        }
    }

    func invalidateChildLayout() {
        needsRemeasure = true
        guard !pendingLayoutInvalidation else { return }
        pendingLayoutInvalidation = true
        // Coalesce bursts of invalidation callbacks into one measurement on the next main-actor turn
        // so `@State` updates (e.g. an HTML thumbnail finishing inside a settled chip) commit first.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pendingLayoutInvalidation = false
            guard let hosting = self.hostingController else { return }
            let width = self.activeLayoutWidth > 0 ? self.activeLayoutWidth : self.view.bounds.width
            guard width > 0 else { return }
            #if DEBUG
            self.layoutInvalidationMeasureCount += 1
            #endif
            let measured = hosting.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
            let previousHeight = self.cachedMeasuredSize?.height ?? 0
            if abs(measured - previousHeight) >= 0.5 {
                self.noteChildLayoutHeightChanged(measured)
            } else {
                let targetFrame = CGRect(x: 0, y: 0, width: width, height: measured)
                let onWindow = self.view.window != nil && self.view.bounds.width > 0 && self.view.bounds.height > 0
                if self.isMissingSettledFrames || self.needsChildLayoutSync {
                    self.syncChildHostingLayout(
                        to: targetFrame,
                        hosting: hosting,
                        onWindow: onWindow,
                        scheduleInvalidationIfMissing: false
                    )
                } else {
                    UIView.performWithoutAnimation {
                        hosting.view.setNeedsLayout()
                        hosting.view.layoutIfNeeded()
                    }
                }
            }
        }
    }

    func noteChildLayoutHeightChanged(_ height: CGFloat) {
        let previousHeight = cachedMeasuredSize?.height ?? 0
        guard height >= 0, abs(height - previousHeight) >= 0.5 else { return }
        let width = activeLayoutWidth > 0 ? activeLayoutWidth : (viewIfLoaded?.bounds.width ?? 0)
        cachedMeasuredSize = width > 0 ? CGSize(width: width, height: height) : nil
        needsRemeasure = true
        needsChildLayoutSync = true
        scheduleOuterResize()
    }

    func teardown() {
        stopObservingAccessibilityFocus()
        pendingOuterResize = false
        pendingLayoutInvalidation = false
        needsChildLayoutSync = false
        onChildHeightChanged = nil
        onAccessibilityFocusInSettled = nil
        heightObserver.controller = nil
        if let hosting = hostingController {
            hosting.willMove(toParent: nil)
            hosting.view.removeFromSuperview()
            hosting.removeFromParent()
            hostingController = nil
        }
        #if DEBUG
        CompanionSettledEnvironmentProbe.onHostLifecycle?("teardown", parent != nil, false)
        #endif
    }

    // MARK: - VoiceOver Focus Scrolling

    private func startObservingAccessibilityFocus() {
        guard accessibilityObserver == nil else { return }
        accessibilityObserver = NotificationCenter.default.addObserver(
            forName: UIAccessibility.elementFocusedNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self,
                      let element = notification.userInfo?[UIAccessibility.focusedElementUserInfoKey] else { return }
                _ = self.handleAccessibilityFocus(element: element)
            }
        }
    }

    private func stopObservingAccessibilityFocus() {
        if let observer = accessibilityObserver {
            NotificationCenter.default.removeObserver(observer)
            accessibilityObserver = nil
        }
    }

    /// Scrolls the enclosing `UIScrollView` to reveal a VoiceOver-focused element inside the child
    /// `UIHostingController` when UIKit's built-in scroll-to-visible does not cross the hosting boundary.
    @discardableResult
    func handleAccessibilityFocus(element: Any, in explicitScrollView: UIScrollView? = nil) -> Bool {
        guard let hostView = hostingController?.view,
              Self.element(element, belongsTo: hostView) else { return false }
        guard let scrollView = explicitScrollView ?? enclosingScrollView() else {
            onAccessibilityFocusInSettled?(.pausedInPlace(liveNormalizedOffset: nil))
            return false
        }
        let liveNormalizedOffset = Double(scrollView.contentOffset.y + scrollView.adjustedContentInset.top)
        let screenFrame = Self.accessibilityScreenFrame(of: element)
        guard !screenFrame.isNull, !screenFrame.isEmpty, screenFrame.height > 0 else {
            onAccessibilityFocusInSettled?(.pausedInPlace(liveNormalizedOffset: liveNormalizedOffset))
            return false
        }

        let targetRect: CGRect
        if let window = scrollView.window {
            let windowRect = window.convert(screenFrame, from: nil)
            targetRect = scrollView.convert(windowRect, from: window)
        } else {
            targetRect = scrollView.convert(screenFrame, from: nil)
        }
        guard !targetRect.isNull, !targetRect.isEmpty else {
            onAccessibilityFocusInSettled?(.pausedInPlace(liveNormalizedOffset: liveNormalizedOffset))
            return false
        }

        let insets = scrollView.adjustedContentInset
        let visibleTop = scrollView.contentOffset.y + insets.top
        let visibleBottom = scrollView.contentOffset.y + scrollView.bounds.height - insets.bottom
        let visibleHeight = visibleBottom - visibleTop
        guard visibleHeight > 0 else {
            onAccessibilityFocusInSettled?(.pausedInPlace(liveNormalizedOffset: liveNormalizedOffset))
            return false
        }

        let visibleBounds = CGRect(x: scrollView.bounds.minX, y: visibleTop, width: scrollView.bounds.width, height: visibleHeight)
        guard !visibleBounds.contains(targetRect) else {
            // Pause auto-follow whenever VoiceOver lands on an already-visible settled row so
            // incoming streaming chunks do not pull the focused row away, without advancing
            // generation (keeping layout compensation intact).
            onAccessibilityFocusInSettled?(.pausedInPlace(liveNormalizedOffset: liveNormalizedOffset))
            return false
        }

        let minOffsetY = -insets.top
        let maxOffsetY = max(minOffsetY, scrollView.contentSize.height - scrollView.bounds.height + insets.bottom)
        var desiredOffsetY = scrollView.contentOffset.y
        if targetRect.height >= visibleHeight {
            // A row taller than the visible viewport cannot fit whole; align its TOP with the
            // unobscured viewport top so reading starts at the beginning, and re-focusing while
            // already top-aligned is a no-op.
            desiredOffsetY = targetRect.minY - insets.top
        } else {
            let margin: CGFloat = min(24, max(0, (visibleHeight - targetRect.height) * 0.5))
            if targetRect.minY < visibleTop {
                desiredOffsetY = targetRect.minY - insets.top - margin
            } else if targetRect.maxY > visibleBottom {
                desiredOffsetY = targetRect.maxY - (scrollView.bounds.height - insets.bottom) + margin
            }
        }
        let clampedY = min(max(desiredOffsetY, minOffsetY), maxOffsetY)
        guard abs(clampedY - scrollView.contentOffset.y) >= 0.5 else {
            onAccessibilityFocusInSettled?(.pausedInPlace(liveNormalizedOffset: liveNormalizedOffset))
            return false
        }
        // Advance generation, pair SwiftUI's bound `readingScrollPosition`, and record the reveal
        // destination ONLY when the VoiceOver reveal actually moves the scroll view. Move
        // instantaneously (`animated: false`) so there is no multi-frame animation window where a
        // concurrent streaming chunk can run `handleReadingFramesUpdated` against an intermediate
        // sample and pull focus away.
        let normalizedTargetY = Double(clampedY + insets.top)
        onAccessibilityFocusInSettled?(.revealed(normalizedOffset: normalizedTargetY))
        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: clampedY), animated: false)
        return true
    }

    private func enclosingScrollView() -> UIScrollView? {
        var current = view.superview
        while let candidate = current {
            if let scroll = candidate as? UIScrollView { return scroll }
            current = candidate.superview
        }
        return nil
    }

    private static func element(_ element: Any, belongsTo hostView: UIView) -> Bool {
        if let uiView = element as? UIView {
            return uiView.isDescendant(of: hostView)
        }
        var current: Any? = (element as? UIAccessibilityElement)?.accessibilityContainer
        var depth = 0
        while let container = current, depth < 32 {
            if let uiView = container as? UIView {
                return uiView.isDescendant(of: hostView)
            }
            current = (container as? UIAccessibilityElement)?.accessibilityContainer
            depth += 1
        }
        return false
    }

    private static func accessibilityScreenFrame(of element: Any) -> CGRect {
        if let uiView = element as? UIView {
            let axFrame = uiView.accessibilityFrame
            if !axFrame.isEmpty { return axFrame }
            if let window = uiView.window {
                return window.convert(uiView.bounds, from: uiView)
            }
            return uiView.bounds
        }
        if let object = element as? NSObject {
            return object.accessibilityFrame
        }
        return .null
    }
}

/// Tail transcript section rendered inside the outer `ScrollView` for the active turn so streaming
/// chunks and typing stay decoupled from the child `UIHostingController` (Refs #1313).
struct CompanionTranscriptTailSection: View, Equatable {
    let revision: UInt64
    let cache: CompanionTranscriptSectionCache
    let store: CompanionStore
    let expansion: CompanionTranscriptExpansion
    let liveSnapshots: CompanionTranscriptLiveSnapshots
    let frameSink: CompanionLayoutFrameSink
    let viewportVisibility: CompanionTranscriptViewportVisibility

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision
            && lhs.cache === rhs.cache
            && lhs.store === rhs.store
            && lhs.expansion === rhs.expansion
            && lhs.liveSnapshots === rhs.liveSnapshots
            && lhs.frameSink === rhs.frameSink
            && lhs.viewportVisibility === rhs.viewportVisibility
    }

    var body: some View {
        let rowOrder = cache.rowOrder
        CompanionTailVStackLayout(sink: frameSink) {
            ForEach(rowOrder, id: \.self) { rowID in
                if let row = cache.rowSnapshots[rowID] {
                    CompanionTranscriptEntryRow(
                        id: rowID,
                        revision: row.revision,
                        cache: cache,
                        store: store,
                        expansion: expansion,
                        liveSnapshots: liveSnapshots
                    )
                    .equatable()
                    .environment(\.companionEntryViewportVisibility, viewportVisibility.token(for: rowID))
                    .layoutValue(key: CompanionEntryFrameIDsKey.self, value: row.entry.frameIDs)
                    .id(rowID)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// SwiftUI `View` bridge reading every settled-row `@Environment` key once and handing a single
/// `Equatable` snapshot to `CompanionSettledHostRepresentable` (`UIViewControllerRepresentable`).
struct CompanionSettledHostBridge: View {
    let revision: UInt64
    let cache: CompanionTranscriptSectionCache
    let store: CompanionStore
    let expansion: CompanionTranscriptExpansion
    let frameSink: CompanionLayoutFrameSink
    let invalidator: CompanionSettledLayoutInvalidator
    let viewportVisibility: CompanionTranscriptViewportVisibility
    var splitState: CompanionTranscriptSplitState? = nil
    var freezeUnconfirmedStatRevision: Bool = false
    let onChildHeightChanged: @MainActor @Sendable () -> Void
    let onAccessibilityFocusInSettled: @MainActor @Sendable (CompanionSettledAccessibilityFocus) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.legibilityWeight) private var legibilityWeight
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.companionPalette) private var palette
    @Environment(\.companionContentPresenter) private var contentPresenter
    @Environment(\.companionFullEventPresenter) private var fullEventPresenter
    @Environment(\.companionMarkdownBlockPresenter) private var markdownBlockPresenter
    @Environment(\.companionSenderResolver) private var senderResolver
    @Environment(\.companionPerformanceCounter) private var performanceCounter
    @Environment(\.companionOpenURLRelay) private var openURLRelay
    @Environment(\.openURL) private var openURL

    @MainActor final class Coordinator {
        // ARC-only teardown; reviewed in docs/isolated-deinit.md.
        nonisolated deinit {}
        var standaloneOpenURLToken: UInt64 = 0
    }

    var body: some View {
        let frozenStatRevision = splitState?.effectiveSettledStatRevision(
            for: contentPresenter?.statScope,
            current: contentPresenter?.statRevision ?? 0,
            freeze: freezeUnconfirmedStatRevision
        )
        let scopedContentPresenter = contentPresenter?.scopedForSettled(
            referenceIDs: cache.referencedContentIDs,
            statPaths: contentPresenter?.contentRoots.windows == true ? cache.referencedStatPathsWindows : cache.referencedStatPathsUnix,
            htmlKeys: cache.referencedHTMLKeys,
            frozenStatRevision: frozenStatRevision
        )
        let scopedSenderResolver = senderResolver.scoped(
            agentIDs: cache.referencedSenderAgentIDs,
            names: cache.referencedSenderNames
        )
        let snapshot = CompanionSettledEnvironmentSnapshot(
            colorScheme: colorScheme,
            dynamicTypeSize: dynamicTypeSize,
            reduceMotion: reduceMotion,
            legibilityWeight: legibilityWeight,
            layoutDirection: layoutDirection,
            scenePhase: scenePhase,
            palette: palette,
            contentPresenter: scopedContentPresenter,
            fullEventPresenter: fullEventPresenter,
            markdownBlockPresenter: markdownBlockPresenter,
            senderResolver: scopedSenderResolver,
            performanceCounterID: performanceCounter.map(ObjectIdentifier.init),
            openURLRelayID: openURLRelay.map(ObjectIdentifier.init),
            standaloneOpenURLToken: 0
        )
        let refs = CompanionSettledEnvironmentRefs(
            performanceCounter: performanceCounter,
            openURLRelay: openURLRelay,
            fallbackOpenURL: openURLRelay == nil ? openURL : nil,
            invalidator: invalidator,
            viewportVisibility: viewportVisibility
        )
        CompanionSettledHostRepresentable(
            revision: revision,
            cache: cache,
            store: store,
            expansion: expansion,
            frameSink: frameSink,
            environment: snapshot,
            refs: refs,
            usesFallbackOpenURL: openURLRelay == nil,
            onChildHeightChanged: onChildHeightChanged,
            onAccessibilityFocusInSettled: onAccessibilityFocusInSettled
        )
    }
}

private struct CompanionSettledHostRepresentable: UIViewControllerRepresentable {
    let revision: UInt64
    let cache: CompanionTranscriptSectionCache
    let store: CompanionStore
    let expansion: CompanionTranscriptExpansion
    let frameSink: CompanionLayoutFrameSink
    let environment: CompanionSettledEnvironmentSnapshot
    let refs: CompanionSettledEnvironmentRefs
    let usesFallbackOpenURL: Bool
    let onChildHeightChanged: @MainActor @Sendable () -> Void
    let onAccessibilityFocusInSettled: @MainActor @Sendable (CompanionSettledAccessibilityFocus) -> Void

    func makeCoordinator() -> CompanionSettledHostBridge.Coordinator { .init() }

    func makeUIViewController(context: Context) -> CompanionSettledHostViewController {
        let token: UInt64 = usesFallbackOpenURL ? 1 : 0
        context.coordinator.standaloneOpenURLToken = token
        var resolved = environment
        resolved.standaloneOpenURLToken = token
        let controller = CompanionSettledHostViewController(
            revision: revision,
            cache: cache,
            store: store,
            expansion: expansion,
            frameSink: frameSink,
            environment: resolved,
            refs: refs
        )
        controller.onChildHeightChanged = onChildHeightChanged
        controller.onAccessibilityFocusInSettled = onAccessibilityFocusInSettled
        return controller
    }

    func updateUIViewController(_ controller: CompanionSettledHostViewController, context: Context) {
        controller.onChildHeightChanged = onChildHeightChanged
        controller.onAccessibilityFocusInSettled = onAccessibilityFocusInSettled
        if usesFallbackOpenURL {
            context.coordinator.standaloneOpenURLToken &+= 1
        } else {
            context.coordinator.standaloneOpenURLToken = 0
        }
        var resolved = environment
        resolved.standaloneOpenURLToken = context.coordinator.standaloneOpenURLToken
        controller.update(
            revision: revision,
            cache: cache,
            store: store,
            expansion: expansion,
            frameSink: frameSink,
            environment: resolved,
            refs: refs
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: CompanionSettledHostViewController, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        return uiViewController.measureSize(forWidth: width)
    }

    static func dismantleUIViewController(_ controller: CompanionSettledHostViewController, coordinator: CompanionSettledHostBridge.Coordinator) {
        controller.teardown()
    }
}
