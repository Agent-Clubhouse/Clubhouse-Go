import Foundation
import Observation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Shared layout budget; this token does not depend on Markdown rendering.
nonisolated enum CompanionTranscriptWindow { static let pageSize = 150 }

/// Insets participate in the scrollable range, including when the content is shorter than the viewport.
struct CompanionScrollMetrics: Equatable, Sendable {
    var offset: Double
    var contentHeight: Double
    var containerHeight: Double
    var topInset: Double = 0
    var bottomInset: Double = 0
    var normalizedOffset: Double { offset + topInset }
    var maximumOffset: Double { max(0, contentHeight + topInset + bottomInset - containerHeight) }
    var isAtLatest: Bool { normalizedOffset >= maximumOffset - 16 }
    var isAtTrueBottom: Bool { normalizedOffset >= maximumOffset - 1 }

    /// While following, a resize can publish the new bottom and then restore the old
    /// offset with unchanged dimensions. Repair that loss of the pin once, leaving
    /// native upward scrolling and intermediate samples of a jump to Latest alone.
    func needsBottomPin(after old: Self, scrolledUp: Bool) -> Bool {
        guard !isAtTrueBottom, !scrolledUp else { return false }
        return old.isAtTrueBottom || abs(contentHeight - old.contentHeight) >= 0.5
    }

    /// Unexplained upward motion covers non-pan input, but concurrent layout is not user intent.
    func didScrollUp(from old: Self, beforeLast: Self? = nil, currentViewport: Self? = nil) -> Bool {
        guard old.containerHeight == containerHeight, old.topInset == topInset, old.bottomInset == bottomInset,
              old.maximumOffset > 0, contentHeight >= old.contentHeight, normalizedOffset < old.normalizedOffset else { return false }
        if let currentViewport,
           abs(containerHeight - currentViewport.containerHeight) > 1 || abs(topInset - currentViewport.topInset) > 1
            || abs(bottomInset - currentViewport.bottomInset) > 1 { return false }
        // Content, keyboard and safe-area layout can publish a new bottom, then briefly roll back to the
        // pre-layout offset in a separate sample whose dimensions are unchanged. That is not a native jump.
        if let beforeLast,
           beforeLast.contentHeight != old.contentHeight || beforeLast.containerHeight != old.containerHeight
            || beforeLast.topInset != old.topInset || beforeLast.bottomInset != old.bottomInset,
           abs(normalizedOffset - beforeLast.normalizedOffset) <= 1 { return false }
        return true
    }
}

extension CompanionScrollMetrics {
    /// SwiftUI's available container height already excludes its content insets. Convert it to full bounds before
    /// applying the scroll-range formula, otherwise keyboard/composer insets are counted twice at the bottom.
    init(offset: Double, contentHeight: Double, availableHeight: Double, topInset: Double, bottomInset: Double) {
        self.init(offset: offset, contentHeight: contentHeight, containerHeight: availableHeight + topInset + bottomInset,
                  topInset: topInset, bottomInset: bottomInset)
    }
}

/// Measure a gesture cumulatively: a slow drag can move over a point through many subpixel geometry samples.
struct CompanionReadingGesture {
    private var highestOffset: Double?
    var hasStarted: Bool { highestOffset != nil }
    mutating func begin(at offset: Double) { highestOffset = offset }
    mutating func begin(at current: CompanionScrollMetrics, last: CompanionScrollMetrics?, beforeLast: CompanionScrollMetrics?) {
        // Geometry and phase callbacks can arrive in either order. Retain the first pan delta in both cases.
        let before = last == current ? beforeLast : last
        if let before, before.contentHeight == current.contentHeight, before.containerHeight == current.containerHeight,
           before.topInset == current.topInset, before.bottomInset == current.bottomInset {
            begin(at: max(before.normalizedOffset, current.normalizedOffset))
        } else { begin(at: current.normalizedOffset) }
    }
    mutating func movedUp(to offset: Double) -> Bool {
        guard let highestOffset else { begin(at: offset); return false }
        self.highestOffset = max(highestOffset, offset)
        return offset < highestOffset - 1
    }
    mutating func end() { highestOffset = nil }
}

/// Content coordinates avoid depending on estimates of row heights. One visible entry and its pixel offset survive
/// prepends, grouping changes above it, and keyboard/composer resizing. Stored per conversation outside snapshots.
struct CompanionReadingPosition: Equatable, Sendable {
    /// Ignore an edge that is effectively at the viewport top, including floating-point rounding noise.
    static let minimumVisibleExtent: Double = 0.5
    var followsLatest = true
    var entryID: String?
    var distanceFromEntry: Double = 0
    var offset: Double = 0
    var shownEntries = CompanionTranscriptWindow.pageSize
    /// Decorative space between the navigation bar and the scroll origin at capture.
    /// Explicit jumps and physical-top bookmarks have no screen position to preserve.
    private(set) var headerClearance: Double?

    func showsLatestButton(_ metrics: CompanionScrollMetrics) -> Bool { !followsLatest && !metrics.isAtTrueBottom }

    mutating func capture(offset: Double, frames: [String: ClosedRange<Double>], headerClearance: Double? = nil) {
        self.offset = offset
        var first: (key: String, value: ClosedRange<Double>)?
        for entry in frames where entry.value.upperBound > offset + Self.minimumVisibleExtent {
            if first == nil || entry.value.lowerBound < first!.value.lowerBound { first = entry }
        }
        if let first {
            entryID = first.key
            distanceFromEntry = offset - first.value.lowerBound
            self.headerClearance = offset > 1 ? headerClearance : nil
        }
    }

    func clearanceChange(to newClearance: Double?) -> Double {
        guard entryID != nil, let headerClearance, let newClearance else { return 0 }
        return newClearance - headerClearance
    }

    func restoredOffset(frames: [String: ClosedRange<Double>], rows: [CompanionTimelineRow] = [],
                        headerClearance: Double? = nil) -> Double {
        guard let entryID, let frame = frames[entryID] else { return offset }
        // Row Y relative to the bar is clearance + rowTop - normalizedOffset.
        // Keep that Y through reflow without folding keyboard or banner insets into it.
        let restored = max(0, frame.lowerBound + distanceFromEntry + clearanceChange(to: headerClearance))
        // A legacy individual-question bookmark now aliases a shorter summary card.
        // Ordinary rows retain their existing entry-relative restoration behavior.
        let isSummary = rows.contains { row in
            if case .desktopQuestions(let group) = row { return group.contains(entryID: entryID) }
            return false
        }
        return isSummary ? min(max(restored, frame.lowerBound), frame.upperBound) : restored
    }
}

@Observable @MainActor final class CompanionReadingBookmark {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    /// Only this semantic edge is observable. Geometry and bookmark writes stay off the view invalidation path.
    private(set) var followsLatest = true
    @ObservationIgnored var position = CompanionReadingPosition() {
        didSet {
            if followsLatest != position.followsLatest { followsLatest = position.followsLatest }
        }
    }
    @ObservationIgnored var hasMounted = false
    // One holder per target, rather than a discarded actor-isolated allocation on every View init.
    @ObservationIgnored let viewport = CompanionReadingViewport()
}

/// Pixel samples do not invalidate the conversation. Only bottom/follow state redraws controls.
@MainActor final class CompanionReadingViewport {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    var gesture = CompanionReadingGesture()
    var frames: [String: ClosedRange<Double>] = [:]
    var metrics: CompanionScrollMetrics?
    var previousMetrics: CompanionScrollMetrics?
    var nativeMetrics: CompanionScrollMetrics?
    var frameContentHeight: Double?
    var isInteracting = false
    var isScrollingToTop = false
    var isRestoring = false
    var hasInitialized = false
    /// Only the mounted history generation may save geometry or infer native scrolling.
    var historyRevision: UUID?
    func acceptsGeometry(historyRevision: UUID, isLoaded: Bool) -> Bool {
        hasInitialized && isLoaded && self.historyRevision == historyRevision
    }
    var restoreOffset: Double?
    var restoration: CompanionReadingRestoration?
    var preserveBookmarkUntilUserAction = false
    /// The mounted window stops short of the newest entry, so its bottom is not the latest.
    var hasLaterEntries = false

    func finishRestoration(_ outcome: CompanionReadingRestoration.Outcome, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard var value = restoration, value.outcome == nil else {
            isRestoring = false
            restoreOffset = nil
            return
        }
        value.outcome = outcome
        restoration = value
        if outcome == .exhausted { preserveBookmarkUntilUserAction = true }
        isRestoring = false
        restoreOffset = nil
        #if DEBUG
        print("READING_RESTORE outcome=\(outcome.rawValue) attempts=\(value.attempts) durationMs=\((now - value.startedAt) * 1_000)")
        #endif
    }

    private var scrollHold: UUID?

    /// Waits for a scroll that has no `restoration` of its own, for no longer than a restoration may take. A dropped
    /// or equal `scrollTo(y:)` produces no geometry change, which left the flag set until a touch (#833).
    @discardableResult func holdForScroll(clock: AnnexClock = .live) -> Task<Void, Never>? {
        guard !isRestoring else { return nil }
        isRestoring = true
        let hold = UUID()
        scrollHold = hold
        return clock.after(.seconds(CompanionReadingRestoration.maximumDuration)) { [weak self] in
            guard let self, scrollHold == hold, restoration == nil || restoration?.outcome != nil else { return }
            isRestoring = false
            restoreOffset = nil
        }
    }

    /// Geometry belongs to one mounted transcript; the entry-relative bookmark survives unmounting.
    func clearGeometry() {
        finishRestoration(.unmounted)
        gesture.end()
        frames = [:]
        metrics = nil
        previousMetrics = nil
        nativeMetrics = nil
        frameContentHeight = nil
        isInteracting = false
        isScrollingToTop = false
        isRestoring = false
        hasInitialized = false
        historyRevision = nil
        restoreOffset = nil
        restoration = nil
        preserveBookmarkUntilUserAction = false
    }
}

/// One remount's bounded delivery. Tail growth cannot move its target; a measured shift of
/// the saved entry can, without extending the original deadline or delivery budget.
struct CompanionReadingRestoration {
    enum Outcome: String { case arrived, touch, scrollPhase, navigation, generation, unmounted, taskCancelled, exhausted }
    enum Step: Equatable { case wait, scroll(Double), finish(Outcome) }
    static let maximumAttempts = 20
    /// Post-layout delivery window once SwiftUI reports matching scroll metrics and content frames.
    static let maximumDuration: TimeInterval = 2
    /// Pre-layout wait ceiling so slow remount layout on a loaded device can complete without
    /// allowing a late-arriving layout to jump the reader long after the screen appeared (#1208).
    static let maximumLayoutWait: TimeInterval = 8
    let id = UUID()
    let revision: UUID
    let startedAt: TimeInterval
    private(set) var deliveryStartedAt: TimeInterval?
    private(set) var offset: Double?
    private var entryLowerBound: Double?
    private(set) var attempts = 0
    var outcome: Outcome?

    init(revision: UUID, startedAt: TimeInterval) {
        self.revision = revision
        self.startedAt = startedAt
    }

    mutating func next(now: TimeInterval, revision: UUID, followsLatest: Bool,
                       metrics: CompanionScrollMetrics?, frameContentHeight: Double?, proposedOffset: Double?,
                       entryLowerBound: Double? = nil) -> Step {
        if let outcome { return .finish(outcome) }
        guard self.revision == revision else { return .finish(.generation) }
        guard !followsLatest else { return .finish(.navigation) }
        let layoutReady = metrics.map { abs($0.contentHeight - (frameContentHeight ?? -1)) < 1 } ?? false
        if let deliveryStartedAt {
            guard now - deliveryStartedAt < Self.maximumDuration else { return .finish(.exhausted) }
        } else {
            guard now - startedAt < Self.maximumLayoutWait else { return .finish(.exhausted) }
            guard layoutReady else { return .wait }
            deliveryStartedAt = now
        }
        guard layoutReady, let metrics else { return .wait }
        if offset == nil {
            offset = proposedOffset
            if offset != nil { self.entryLowerBound = entryLowerBound }
        } else if let prior = self.entryLowerBound, let entryLowerBound,
                  abs(entryLowerBound - prior) > 1, let proposedOffset {
            // A prefix trim/prepend can move the same semantic entry after the first pin.
            // Height growth or a changed proposal alone must never chase the live tail.
            offset = proposedOffset
            self.entryLowerBound = entryLowerBound
        }
        guard let offset else { return .wait }
        if abs(metrics.normalizedOffset - min(offset, metrics.maximumOffset)) <= 1 { return .finish(.arrived) }
        guard attempts < Self.maximumAttempts else { return .finish(.exhausted) }
        attempts += 1
        return .scroll(offset)
    }
}

/// The blank run after the last row keeps it clear of the floating controls. It grows with the text
/// size, so in a short viewport it could be taller than the viewport, which put the latest message
/// above the visible strip and made the chat look empty (#1066).
enum CompanionTranscriptEnd {
    static let viewportShare = 0.25

    /// The most the end run may take, or nil when all of `fullHeight` fits. Only accessibility text
    /// sizes are limited; the other sizes keep their spacing.
    static func heightLimit(fullHeight: Double, viewport: Double, isAccessibilitySize: Bool) -> Double? {
        guard isAccessibilitySize else { return nil }
        // Whole points, and never zero: the end row is the "latest" scroll target.
        let limit = max(1, (viewport * viewportShare).rounded(.down))
        return limit < fullHeight ? limit : nil
    }
}
