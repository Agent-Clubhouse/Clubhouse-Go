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
}
