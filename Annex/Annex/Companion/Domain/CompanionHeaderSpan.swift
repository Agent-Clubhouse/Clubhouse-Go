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
