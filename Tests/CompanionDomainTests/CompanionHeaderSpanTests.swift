import Testing
@testable import CompanionDomain

/// #554: a device report's header samples flipped between two leading origins (98.7 and 89pt, trailing insets 5.3
/// and 0.3pt) on a 402pt bar, and the truncated name re-truncated each time.
struct CompanionHeaderSpanTests {
    private let bar = 402.0
    private let samples: [(leading: Double, trailing: Double)] = Array(repeating: [(98.7, 5.3), (89, 0.3)], count: 10).flatMap { $0 }
    private func measured(_ sample: (leading: Double, trailing: Double)) -> Double { max(sample.leading + 44, sample.trailing + 2 * 44 + 1) }
    private func principal(_ span: Double) -> Double { max(44, bar - 2 * (span + 16)) }

    @Test func alternatingSamplesSettleTheIdentityWidthOnce() {
        var raw: [Double] = [], held: [Double] = []
        var span = CompanionHeaderSpan()
        for sample in samples {
            raw.append(principal(measured(sample)))
            span.record(measured: measured(sample), barWidth: bar)
            held.append(principal(span.span(measured: measured(sample), barWidth: bar)))
        }
        func changes(_ widths: [Double]) -> Int { zip(widths, widths.dropFirst()).filter { abs($0 - $1) > 0.25 }.count }
        print("HEADER_SPAN_WIDTH_CHANGES samples=\(samples.count) measured=\(changes(raw)) held=\(changes(held))")
        #expect(changes(raw) == samples.count - 1, "Without the floor the identity width follows every flip")
        #expect(changes(held) == 0, "With it the identity keeps the narrower width")
        #expect(held.allSatisfy { abs($0 - principal(142.7)) < 0.01 })
    }

    @Test func aNewBarWidthStartsFromItsOwnMeasurements() {
        var span = CompanionHeaderSpan()
        span.record(measured: 142.7, barWidth: bar)
        #expect(span.span(measured: 133, barWidth: bar) == 142.7)
        #expect(span.span(measured: 133, barWidth: 874) == 133, "A rotated bar ignores the portrait floor")
        span.record(measured: 120, barWidth: 874)
        #expect(span.span(measured: 110, barWidth: 874) == 120)
    }

    @Test func midTransitionSpansNeverRaiseTheFloor() {
        var span = CompanionHeaderSpan()
        span.record(measured: 133, barWidth: bar)
        span.record(measured: 300, barWidth: bar)
        #expect(span.span(measured: 100, barWidth: bar) == 133)
    }

    /// Rotating from landscape to portrait: each side reports separately, and the first portrait sample can arrive
    /// while the other side's stored inset is still landscape's. Pairing them latched landscape's wide leading inset
    /// into portrait's floor and roughly halved the title. Each sample records only its own side.
    @Test func rotationDoesNotCarryTheOtherSidesStaleInset() {
        let landscape = 874.0, portrait = 402.0
        // Landscape: a wide leading inset (safe area + Back); portrait: the usual insets.
        let landscapeLeading = 100.0, portraitLeading = 16.0, portraitTrailing = 16.0
        var span = CompanionHeaderSpan(), paired = CompanionHeaderSpan()
        var storedLeading = 0.0, storedTrailing = 0.0
        func sample(_ inset: Double, leading: Bool, bar: Double) {
            // The view's stored side insets, read back as the old pairing did.
            let otherLeading = storedLeading, otherTrailing = storedTrailing
            if leading { storedLeading = inset } else { storedTrailing = inset }
            span.record(side: inset, leading: leading, barWidth: bar)
            let pairedLeading = leading ? inset : otherLeading, pairedTrailing = leading ? otherTrailing : inset
            paired.record(measured: max(pairedLeading + 44, pairedTrailing + 2 * 44 + 1), barWidth: bar)
        }
        sample(landscapeLeading, leading: true, bar: landscape)
        sample(portraitTrailing, leading: false, bar: landscape)
        // Rotation: the trailing side reports first in portrait, the leading side's stored inset is still landscape's.
        sample(portraitTrailing, leading: false, bar: portrait)
        sample(portraitLeading, leading: true, bar: portrait)
        let settled = max(portraitLeading + 44, portraitTrailing + 2 * 44 + 1)
        #expect(span.span(measured: settled, barWidth: portrait) == settled, "Portrait lays out from its own sides")
        #expect(paired.span(measured: settled, barWidth: portrait) == landscapeLeading + 44,
                "The old pairing latched landscape's leading inset (shown for contrast)")
        func title(_ side: Double) -> Double { max(44, portrait - 2 * (side + 16)) }
        print("HEADER_SPAN_ROTATION title own=\(title(span.span(measured: settled, barWidth: portrait))) paired=\(title(paired.span(measured: settled, barWidth: portrait)))")
        #expect(title(span.span(measured: settled, barWidth: portrait)) > title(paired.span(measured: settled, barWidth: portrait)))
    }

    /// #1157: a mid-push frame sampled right after mount (before UIKit attaches a transition coordinator)
    /// must not be marked settled or latch a narrow title floor in `CompanionHeaderSpan`.
    @Test func midPushSampleBeforeTransitionCoordinatorDoesNotLatchFloor() {
        var gate = CompanionHeaderSampleGate()
        var span = CompanionHeaderSpan()
        let bar = 375.0
        gate.resetForMount(at: 10.0)

        // Frame 0 arrives while leading is still at mid-push x=98.5 and transitionCoordinator is nil.
        let premature = gate.evaluate(minX: 98.5, maxX: 142.5, barWidth: bar, transitioning: false, now: 10.02)
        #expect(premature.emit && !premature.settled && premature.needsFollowUp)
        if premature.settled { span.record(side: 98.5, leading: true, barWidth: bar) }
        #expect(span.floor == 0, "A transient post-mount sample must never latch the floor")

        // Item slides to its settled x=76.0 before the quiet window ends, then holds steady past it.
        let moved = gate.evaluate(minX: 76.0, maxX: 120.0, barWidth: bar, transitioning: false, now: 10.20)
        #expect(moved.emit && !moved.settled && moved.needsFollowUp)
        let stillWaiting = gate.evaluate(minX: 76.0, maxX: 120.0, barWidth: bar, transitioning: false, now: 10.40)
        #expect(!stillWaiting.settled && stillWaiting.needsFollowUp)
        let settled = gate.evaluate(minX: 76.0, maxX: 120.0, barWidth: bar, transitioning: false, now: 10.55)
        #expect(settled.emit && settled.settled && !settled.needsFollowUp)
        span.record(side: 76.0, leading: true, barWidth: bar)
        let principalWidth = max(44, bar - 2 * (span.span(measured: 120.0, barWidth: bar) + 16))
        #expect(abs(principalWidth - 103.0) < 0.01, "Settled title keeps the full 103 pt slot instead of latching 58 pt")
    }

    /// #1157: if a slow device or main-thread hitch delays the bar slide past the initial 0.5 s quiet
    /// window, a newly moved frame must still require stability before reporting settled.
    @Test func slowPushMovingPastQuietWindowWaitsForFrameStability() {
        var gate = CompanionHeaderSampleGate()
        gate.resetForMount(at: 0.0)

        let duringPush = gate.evaluate(minX: 121.0, maxX: 165.0, barWidth: 375.0, transitioning: true, now: 0.05)
        #expect(!duringPush.settled && duringPush.needsFollowUp)

        // Transition coordinator cleared after a slow stall, while the leading item is still at 121.0.
        let postStallTransient = gate.evaluate(minX: 121.0, maxX: 165.0, barWidth: 375.0, transitioning: false, now: 0.80)
        #expect(postStallTransient.emit && !postStallTransient.settled && postStallTransient.needsFollowUp)

        // Next follow-up observes the settled x=76.0; still not settled until it stays stable for 0.15 s.
        let arrived = gate.evaluate(minX: 76.0, maxX: 120.0, barWidth: 375.0, transitioning: false, now: 0.96)
        #expect(arrived.emit && !arrived.settled && arrived.needsFollowUp)
        let confirmed = gate.evaluate(minX: 76.0, maxX: 120.0, barWidth: 375.0, transitioning: false, now: 1.12)
        #expect(confirmed.emit && confirmed.settled && !confirmed.needsFollowUp)
    }

    /// An anchor still sliding in from off-screen must keep requesting follow-up samples even if
    /// `transitionCoordinator` is nil, while stopping after the bounded off-screen ceiling.
    @Test func offscreenSampleKeepsPollingUntilInBoundsWithBoundedCeiling() {
        var gate = CompanionHeaderSampleGate()
        gate.resetForMount(at: 0.0)

        let offscreen = gate.evaluate(minX: 451.0, maxX: 495.0, barWidth: 375.0, transitioning: false, now: 0.60)
        #expect(!offscreen.emit && !offscreen.settled && offscreen.needsFollowUp)

        let arrived = gate.evaluate(minX: 76.0, maxX: 120.0, barWidth: 375.0, transitioning: false, now: 0.76)
        #expect(arrived.emit && !arrived.settled && arrived.needsFollowUp)
        let settled = gate.evaluate(minX: 76.0, maxX: 120.0, barWidth: 375.0, transitioning: false, now: 0.92)
        #expect(settled.emit && settled.settled && !settled.needsFollowUp)

        // A genuinely permanently off-screen bar stops polling after the bounded ceiling.
        var stuck = CompanionHeaderSampleGate()
        stuck.resetForMount(at: 0.0)
        _ = stuck.evaluate(minX: 500.0, maxX: 544.0, barWidth: 375.0, transitioning: false, now: 1.0)
        let expired = stuck.evaluate(minX: 500.0, maxX: 544.0, barWidth: 375.0, transitioning: false, now: 6.1)
        #expect(!expired.emit && !expired.settled && !expired.needsFollowUp)
    }
}
