import Foundation

/// #554: the chat header's side span only grows while the bar keeps its width.
///
/// Both sides reserve the larger occupied span, so the identity stays screen-centred. That span comes from measured
/// side frames, and those depend on the identity's width: a wider identity squeezes the native leading items (a Back
/// label, a second control), which moves the measured leading origin, which narrows the identity again. On a device
/// the origin flipped between two values and the truncated name re-truncated each time, so it bounced.
///
/// Keeping the largest span seen for the current bar width breaks that loop. The identity settles at the narrower
/// width once and stays there. A new bar width (rotation, resize) starts again from its own measurements.
struct CompanionHeaderSpan: Equatable, Sendable {
    private(set) var barWidth: Double = 0
    private(set) var floor: Double = 0

    /// Records a measured span for a bar width. A span wider than ~40% of the bar is a mid-transition frame, not a
    /// settled layout; it never raises the floor.
    mutating func record(measured: Double, barWidth: Double) {
        if abs(barWidth - self.barWidth) > 0.5 { self.barWidth = barWidth; floor = 0 }
        guard measured <= barWidth * 0.4 else { return }
        floor = max(floor, measured)
    }

    /// Records one side's own sample: the leading origin plus one control, or the trailing inset plus two controls and
    /// their gap. A sample never pairs with the other side's stored value, which may still be from the previous bar
    /// width (a landscape leading inset read back in portrait would latch a floor too wide for the new bar).
    mutating func record(side inset: Double, leading: Bool, barWidth: Double) {
        record(measured: Self.ownSpan(inset: inset, leading: leading), barWidth: barWidth)
    }
    static func ownSpan(inset: Double, leading: Bool) -> Double { leading ? inset + 44 : inset + 2 * 44 + 1 }

    /// The span to lay out with: the measured one, or the largest settled one for this bar width.
    func span(measured: Double, barWidth: Double) -> Double {
        abs(barWidth - self.barWidth) > 0.5 ? measured : max(measured, floor)
    }
}

/// Tracks navigation-bar transition quiet time and frame stability for one header anchor (#1126, #1157).
///
/// A sample is reported as `settled` only once:
/// 1. No navigation transition is active and at least `transitionQuietSeconds` have elapsed since the
///    anchor mounted or last saw an active transition;
/// 2. The anchor's frame lies inside `[-0.5, barWidth + 0.5]`; and
/// 3. The same `(minX, maxX, barWidth)` (within `0.25 pt`) has remained unchanged for at least
///    `stabilityWindowSeconds`.
///
/// Until `settled` is reached (including while off-screen during a push), `needsFollowUp` stays true
/// so the anchor keeps re-sampling until UIKit finishes sliding the bar item into its final frame.
struct CompanionHeaderSampleGate: Equatable, Sendable {
    static let transitionQuietSeconds: Double = 0.5
    static let stabilityWindowSeconds: Double = 0.15
    static let followUpIntervalSeconds: Double = 0.16
    static let maximumOffscreenFollowUpSeconds: Double = 5.0

    struct Decision: Equatable, Sendable {
        var emit: Bool
        var settled: Bool
        var needsFollowUp: Bool
    }

    private var movingUntil: Double = 0
    private var offscreenDeadline: Double? = nil
    private var stableMinX: Double? = nil
    private var stableMaxX: Double? = nil
    private var stableBarWidth: Double = 0
    private var stableSince: Double? = nil

    /// Arms the post-mount quiet window so a frame sampled before UIKit attaches a transition
    /// coordinator cannot latch a mid-push position into `CompanionHeaderSpan.floor`.
    mutating func resetForMount(at now: Double) {
        movingUntil = now + Self.transitionQuietSeconds
        offscreenDeadline = nil
        clearStability()
    }

    mutating func evaluate(minX: Double, maxX: Double, barWidth: Double,
                           transitioning: Bool, now: Double) -> Decision {
        guard barWidth > 0 else {
            clearStability()
            return Decision(emit: false, settled: false, needsFollowUp: false)
        }
        if transitioning {
            movingUntil = max(movingUntil, now + Self.transitionQuietSeconds)
            offscreenDeadline = nil
            clearStability()
        }
        let inBounds = minX >= -0.5 && maxX <= barWidth + 0.5
        guard inBounds else {
            clearStability()
            if offscreenDeadline == nil {
                offscreenDeadline = now + Self.maximumOffscreenFollowUpSeconds
            }
            let keepPolling = transitioning || now < (offscreenDeadline ?? now)
            return Decision(emit: false, settled: false, needsFollowUp: keepPolling)
        }
        offscreenDeadline = nil
        if transitioning {
            return Decision(emit: true, settled: false, needsFollowUp: true)
        }

        let unchanged: Bool
        if let prevMinX = stableMinX, let prevMaxX = stableMaxX {
            unchanged = abs(prevMinX - minX) <= 0.25
                && abs(prevMaxX - maxX) <= 0.25
                && abs(stableBarWidth - barWidth) <= 0.25
        } else {
            unchanged = false
        }

        if !unchanged {
            stableMinX = minX
            stableMaxX = maxX
            stableBarWidth = barWidth
            stableSince = now
            return Decision(emit: true, settled: false, needsFollowUp: true)
        }

        let quietElapsed = !transitioning && now >= movingUntil
        let stableElapsed = stableSince.map { now - $0 >= Self.stabilityWindowSeconds } ?? false
        if quietElapsed && stableElapsed {
            return Decision(emit: true, settled: true, needsFollowUp: false)
        }

        return Decision(emit: true, settled: false, needsFollowUp: true)
    }

    private mutating func clearStability() {
        stableMinX = nil
        stableMaxX = nil
        stableBarWidth = 0
        stableSince = nil
    }
}
