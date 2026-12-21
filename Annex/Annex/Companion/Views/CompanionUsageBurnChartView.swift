import Charts
import SwiftUI

struct CompanionUsageBurnChartView: View {
    let provider: CompanionUsageSummaryProvider
    let reserveCeiling: Int?
    @State private var selectedWindowKey: String?
    @ScaledMetric(relativeTo: .body) private var chartHeight = 180.0

    private var series: [CompanionProviderQuotaHistorySeries] { provider.quotaHistory ?? [] }
    private var selected: CompanionProviderQuotaHistorySeries? {
        series.first { $0.windowKey == selectedWindowKey }
            ?? series.first { $0.samples.count >= 2 }
            ?? series.first
    }

    var body: some View {
        if provider.quotaKind == .unknown {
            Text("Burn history is unavailable because \(provider.name) doesn’t report plan limits.")
                .foregroundStyle(.secondary)
        } else if let selected {
            VStack(alignment: .leading, spacing: 12) {
                if series.count > 1 {
                    Picker("Burn history window", selection: Binding(
                        get: { selected.windowKey }, set: { selectedWindowKey = $0 }
                    )) {
                        ForEach(series) { Text($0.title).tag($0.windowKey) }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("usage-burn-window")
                } else {
                    Text(selected.title).font(.subheadline.weight(.medium))
                }
                plot(CompanionUsageBurnHistory(samples: selected.samples))
            }
        } else {
            emptyHistory
        }
    }

    private var emptyHistory: some View {
        Text("At least two readings are needed to plot burn history.")
            .foregroundStyle(.secondary)
    }

    @ViewBuilder private func plot(_ history: CompanionUsageBurnHistory) -> some View {
        let points = history.points
        if points.count >= 2, let first = points.first, let last = points.last,
           let minUsed = points.map(\.usedPercent).min(), let maxUsed = points.map(\.usedPercent).max() {
            let end = max(last.at, first.at.addingTimeInterval(1))
            Chart {
                ForEach(Array(history.resetMarkers.enumerated()), id: \.offset) { _, at in
                    RuleMark(x: .value("Reset", at))
                        .foregroundStyle(Color.secondary)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
                if let reserveCeiling {
                    RuleMark(y: .value("Auto reserve ceiling", Double(reserveCeiling)))
                        .foregroundStyle(Color.orange)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
                }
                ForEach(Array(history.segments.enumerated()), id: \.offset) { segmentIndex, segment in
                    ForEach(Array(segment.enumerated()), id: \.offset) { _, point in
                        if segment.count > 1 {
                            LineMark(x: .value("Date", point.at), y: .value("Percent used", point.usedPercent),
                                     series: .value("Quota window", segmentIndex))
                                .foregroundStyle(Color.accentColor)
                        } else {
                            PointMark(x: .value("Date", point.at), y: .value("Percent used", point.usedPercent))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                }
                PointMark(x: .value("Date", last.at), y: .value("Latest percent used", last.usedPercent))
                    .foregroundStyle(Color.accentColor)
            }
            .chartXScale(domain: first.at...end)
            .chartYScale(domain: 0.0...100.0)
            .chartYAxis {
                AxisMarks(values: [0.0, 50.0, 100.0]) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let used = value.as(Double.self) { Text("\(percent(used))%") }
                    }
                }
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 3)) {
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                }
            }
            .frame(height: chartHeight)
            .accessibilityHidden(true)
            .accessibilityIdentifier("usage-burn-chart")

            Text(summary(count: points.count, latest: last.usedPercent, minUsed: minUsed, maxUsed: maxUsed,
                         resets: history.resetMarkers.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("usage-burn-summary")

            NavigationLink {
                readings(history)
            } label: {
                Text("History readings")
            }
        } else {
            emptyHistory
        }
    }

    private func summary(count: Int, latest: Double, minUsed: Double, maxUsed: Double, resets: Int) -> String {
        var text = "\(count) readings · Latest \(percent(latest))% used · Range \(percent(minUsed))% to \(percent(maxUsed))% used"
        if resets > 0 { text += " · \(resets) \(resets == 1 ? "reset" : "resets")" }
        if let reserveCeiling { text += " · Auto reserve ceiling at \(reserveCeiling)% used" }
        return text
    }

    private func readings(_ history: CompanionUsageBurnHistory) -> some View {
        List {
            ForEach(Array(history.segments.enumerated()), id: \.offset) { index, segment in
                Section {
                    ForEach(Array(segment.enumerated()), id: \.offset) { _, point in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(point.at.formatted(date: .abbreviated, time: .shortened))
                            Text("\(percent(point.usedPercent))% used" + (point.limitReached ? " (Limit reached)" : ""))
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    if index > 0 {
                        Text("Reset \(history.resetMarkers[index - 1].formatted(date: .abbreviated, time: .shortened))")
                    }
                }
            }
        }
        .navigationTitle("History readings")
    }

    private func percent(_ value: Double) -> Int { Int(value.rounded()) }
}
