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
}
