import Charts
import SwiftUI

/// Cost against score for one computer's presets and offered models. Returns list sections.
struct CompanionHelperParetoChartView: View {
    let routing: CompanionHelperRouting
    let computerName: String
    @State private var datasetID: String?
    @State private var hiddenProviders: Set<String> = []
    @State private var selectedID: String?
    @State private var showsData = false
    @Environment(\.companionPalette) private var palette
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo: .body) private var chartHeight = 260.0

    private let catalog = CompanionBenchmarkCatalog.bundled
    private var dataset: CompanionBenchmarkDataset? { catalog.benchmarks.first { $0.id == datasetID } ?? catalog.benchmarks.first }

    var body: some View {
        if let dataset {
            let view = CompanionHelperParetoView(routing: routing, dataset: dataset, hiddenProviders: hiddenProviders)
            let selected = view.marks.first { $0.id == selectedID }
            Section {
                Picker("Benchmark", selection: Binding(get: { dataset.id }, set: { datasetID = $0; selectedID = nil })) {
                    ForEach(catalog.benchmarks) { Text($0.title).tag($0.id) }
                }
                .accessibilityIdentifier("helper-pareto-dataset")
                ForEach(CompanionHelperParetoView.providers(in: routing), id: \.id) { item in providerToggle(item.id) }
                VStack(alignment: .leading, spacing: 12) {
                    if !view.marks.isEmpty {
                        Text("\(dataset.metricLabel) (%) by cost per task").font(.subheadline.weight(.medium))
                        plot(view, selected: selected)
                        key
                    }
                    Text(view.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("helper-pareto-summary")
                }
                .padding(.vertical, 4)
            } header: {
                Text("Cost and \(dataset.metricLabel.lowercased())")
            } footer: {
                Text("Compares \(computerName) with benchmarks saved in this app on \(catalog.asOf). They’re advisory and don’t affect what Auto picks.")
            }
            if let selected { inspection(selected, in: view) }
            Section {
                Button(showsData ? "Hide data" : "Show data") { showsData.toggle() }
                    .accessibilityIdentifier("helper-pareto-data-toggle")
                if showsData { table(view) }
            }
            about(dataset)
        } else {
            Section("Benchmarks") { Text("No benchmark data is available.").foregroundStyle(.secondary) }
        }
    }

    // MARK: Plot

    private func plot(_ view: CompanionHelperParetoView, selected: CompanionHelperParetoView.Mark?) -> some View {
        let scale = CompanionParetoAxis(costs: view.marks.map(\.cost), compact: textSize.isAccessibilitySize)
        let top = view.marks.map { $0.score + ($0.entry.uncertaintyPct ?? 0) }.max() ?? 100
        return Chart {
            ForEach(Array(view.frontiers.enumerated()), id: \.offset) { index, line in
                ForEach(line) { mark in
                    LineMark(x: .value("Cost", mark.cost), y: .value(view.dataset.metricLabel, mark.score),
                             series: .value("Frontier", index))
                        .foregroundStyle(Set(line.map(\.entry.provider)).count == 1 ? color(mark.entry.provider) : .secondary)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                        .accessibilityHidden(true)
                }
            }
            ForEach(view.marks.filter { $0.isAssigned || $0.id == selected?.id }) { mark in
                if let range = mark.entry.uncertaintyPct {
                    RuleMark(x: .value("Cost", mark.cost), yStart: .value("Low", max(0, mark.score - range)),
                             yEnd: .value("High", min(100, mark.score + range)))
                        .foregroundStyle(color(mark.entry.provider))
                        .lineStyle(StrokeStyle(lineWidth: 1))
                        .accessibilityHidden(true)
                }
            }
            // Assigned presets are drawn last, so an offered model never covers one.
            ForEach(view.marks.filter { !$0.isAssigned } + view.marks.filter(\.isAssigned)) { mark in
                PointMark(x: .value("Cost", mark.cost), y: .value(view.dataset.metricLabel, mark.score))
                    .symbol(shape(mark.entry.provider))
                    .symbolSize(mark.isAssigned ? 130 : 36)
                    .foregroundStyle(color(mark.entry.provider).opacity(mark.isAssigned || mark.id == selected?.id ? 1 : 0.55))
                    .annotation(position: .top, spacing: 2, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        if mark.isAssigned, !textSize.isAccessibilitySize {
                            Text(mark.levelText).font(.caption2.weight(.semibold)).foregroundStyle(.primary)
                        }
                    }
                    .accessibilityLabel(label(mark))
                    .accessibilityValue(value(mark, in: view))
            }
            if let selected {
                PointMark(x: .value("Cost", selected.cost), y: .value(view.dataset.metricLabel, selected.score))
                    .symbol { Circle().strokeBorder(Color.primary, lineWidth: 2).frame(width: 24, height: 24) }
                    .accessibilityHidden(true)
            }
        }
        .chartXScale(domain: scale.domain, type: scale.isLogarithmic ? .log : .linear)
        .chartYScale(domain: 0...min(100, ((top + 5) / 10).rounded(.up) * 10))
        .chartXAxisLabel("Approximate USD per task\(scale.isLogarithmic ? " (log scale)" : "")")
        .chartXAxis {
            AxisMarks(values: scale.ticks) { tick in
                AxisGridLine()
                AxisValueLabel {
                    if let cost = tick.as(Double.self) { Text(CompanionParetoAxis.label(cost)) }
                }
            }
        }
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 5)) { tick in
                AxisGridLine()
                AxisValueLabel {
                    if let score = tick.as(Double.self) { Text("\(Int(score))%") }
                }
            }
        }
        .chartLegend(.hidden)
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onTapGesture { location in select(at: location, view: view, proxy: proxy, geometry: geometry) }
                    .accessibilityHidden(true)
            }
        }
        .frame(height: chartHeight)
        .accessibilityIdentifier("helper-pareto-chart")
    }

    /// Picks the nearest mark within a finger's reach; a tap on empty space clears the choice.
    private func select(at location: CGPoint, view: CompanionHelperParetoView, proxy: ChartProxy, geometry: GeometryProxy) {
        guard let frame = proxy.plotFrame.map({ geometry[$0] }) else { return }
        let nearest = view.marks.compactMap { mark -> (id: String, distance: CGFloat)? in
            guard let point = proxy.position(for: (x: mark.cost, y: mark.score)) else { return nil }
            return (mark.id, hypot(point.x + frame.minX - location.x, point.y + frame.minY - location.y))
        }.min { $0.distance < $1.distance }
        selectedID = nearest.flatMap { $0.distance <= 32 ? $0.id : nil }
    }

    private var key: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Large marks are assigned presets. Small marks are other models this computer offers.")
            Text("Lines join the best score at each cost, for each test harness. Tap a mark for details.")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func providerToggle(_ id: String) -> some View {
        Toggle(isOn: Binding(get: { !hiddenProviders.contains(id) }, set: { shown in
            if shown { hiddenProviders.remove(id) } else { hiddenProviders.insert(id) }
        })) {
            HStack(spacing: 10) {
                shape(id).fill(color(id)).frame(width: 12, height: 12).accessibilityHidden(true)
                Text(CompanionProviderIdentity.label(id))
            }
        }
        .accessibilityIdentifier("helper-pareto-provider-\(id)")
    }

    // MARK: Details

    private func inspection(_ mark: CompanionHelperParetoView.Mark, in view: CompanionHelperParetoView) -> some View {
        Section("Selected") {
            VStack(alignment: .leading, spacing: 4) {
                Text(mark.entry.canonicalModelID).font(.headline)
                Text("\(CompanionProviderIdentity.label(mark.entry.provider)) · \(mark.entry.effort) effort").font(.subheadline)
                Text(mark.isAssigned ? "Assigned to \(mark.levelText)" : "Offered, not assigned").font(.subheadline).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("helper-pareto-selected")
            LabeledContent(view.dataset.metricLabel, value: CompanionBenchmarkFormat.score(mark.entry))
            LabeledContent("Approx. cost per task", value: CompanionBenchmarkFormat.cost(mark.cost))
            LabeledContent("Cost basis", value: mark.entry.costBasis.label)
            LabeledContent("Harness", value: mark.entry.harness)
            if view.isOnFrontier(mark) {
                Label("No comparable model here is both cheaper and better", systemImage: "checkmark.circle")
                    .font(.subheadline)
            }
            warnings(view.warnings(for: mark))
            if let url = URL(string: mark.entry.sourceURL) { Link("Benchmark source", destination: url) }
            Button("Clear selection") { selectedID = nil }
        }
    }

    private func warnings(_ warnings: [String]) -> some View {
        ForEach(warnings, id: \.self) { warning in
            Label { Text(warning) } icon: {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(Color(palette.warning))
            }
            .font(.subheadline)
        }
    }

    // MARK: Table

    @ViewBuilder private func table(_ view: CompanionHelperParetoView) -> some View {
        if !textSize.isAccessibilitySize {
            row(Text("Model"), Text(view.dataset.metricLabel), Text("Cost / task"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true) // Every row speaks its own column names.
        }
        ForEach(view.presets) { preset in
            let mark = view.mark(for: preset)
            let entry = preset.match.entry
            let provenance = preset.match.provenance(metricLabel: view.dataset.metricLabel)
            let warnings = mark.map { view.warnings(for: $0) } ?? []
            dataRow(id: preset.id, title: "\(CompanionProviderIdentity.label(preset.provider)) \(preset.level.title)",
                    details: [preset.modelText, provenance] + warnings, entry: entry, dataset: view.dataset, mark: mark)
        }
        ForEach(view.marks.filter { !$0.isAssigned }.sorted { ($0.cost, $0.id) < ($1.cost, $1.id) }) { mark in
            dataRow(id: mark.id, title: mark.entry.canonicalModelID,
                    details: ["\(CompanionProviderIdentity.label(mark.entry.provider)) · \(mark.entry.effort) effort", "Offered, not assigned"],
                    entry: mark.entry, dataset: view.dataset, mark: mark)
        }
    }

    private func dataRow(id: String, title: String, details: [String], entry: CompanionBenchmarkEntry?,
                         dataset: CompanionBenchmarkDataset, mark: CompanionHelperParetoView.Mark?) -> some View {
        let score = CompanionBenchmarkFormat.score(entry)
        let cost = CompanionBenchmarkFormat.cost(entry?.costUSDPerTask)
        let accessible = textSize.isAccessibilitySize
        return Button { selectedID = mark?.id } label: {
            row(VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                ForEach(details, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
            }, Text(accessible ? "\(dataset.metricLabel): \(score)" : score).foregroundStyle(.primary),
                Text(accessible ? "Cost per task: \(cost)" : cost).foregroundStyle(.primary))
            .font(.subheadline)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(mark == nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([title] + details + ["\(dataset.metricLabel) \(score)", "Cost per task \(cost)"]).joined(separator: ", "))
        .accessibilityAddTraits(mark == nil ? [] : .isButton)
        .accessibilityAction { selectedID = mark?.id }
        .accessibilityIdentifier("helper-pareto-row-\(id)")
    }

    private func row(_ model: some View, _ score: some View, _ cost: some View) -> some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        return layout {
            model.frame(maxWidth: .infinity, alignment: .leading)
            score.frame(width: textSize.isAccessibilitySize ? nil : 92, alignment: .trailing)
            cost.frame(width: textSize.isAccessibilitySize ? nil : 80, alignment: .trailing)
        }
    }

    private func about(_ dataset: CompanionBenchmarkDataset) -> some View {
        Section("About \(dataset.title)") {
            VStack(alignment: .leading, spacing: 6) {
                Text("\(dataset.metric) · \(dataset.taskCount) tasks · Snapshot \(dataset.snapshotDate)")
                Text(dataset.attribution)
                Text("Harness: \(dataset.harnessSummary)")
                Text("Cost: \(dataset.costMethodology), per \(dataset.costDenominator)")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            ForEach(dataset.sources, id: \.url) { source in
                if let url = URL(string: source.url) { Link(source.label, destination: url) }
            }
        }
    }

    // MARK: Identity

    private func label(_ mark: CompanionHelperParetoView.Mark) -> String {
        mark.isAssigned ? "\(mark.levelText) preset, \(mark.name)" : mark.name
    }
    private func value(_ mark: CompanionHelperParetoView.Mark, in view: CompanionHelperParetoView) -> String {
        "\(view.dataset.metricLabel) \(CompanionBenchmarkFormat.score(mark.entry)), \(CompanionBenchmarkFormat.cost(mark.cost)) per task"
            + (view.isOnFrontier(mark) ? ", on the frontier" : "")
    }
    /// Shape and color both identify a provider, so neither has to work alone.
    private func shape(_ provider: String) -> AnyChartSymbolShape {
        switch provider {
        case "claude-code": .init(.circle)
        case "codex-cli": .init(.square)
        case "antigravity-cli": .init(.triangle)
        default: .init(.diamond)
        }
    }
    private func color(_ provider: String) -> Color {
        let hex: (light: String, dark: String)? = switch provider {
        case "claude-code": ("#f47230", "#e76624")
        case "codex-cli": ("#257de0", "#338ced")
        case "antigravity-cli": ("#00b894", "#00a888")
        default: nil
        }
        return hex.flatMap { CompanionRGB(hex: palette.isDark ? $0.dark : $0.light) }.map { Color($0) } ?? .secondary
    }
}

/// The cost axis. Costs span three orders of magnitude, so it is logarithmic unless something is free.
private struct CompanionParetoAxis {
    let isLogarithmic: Bool
    let domain: ClosedRange<Double>
    let ticks: [Double]

    init(costs: [Double], compact: Bool) {
        let low = costs.min() ?? 0
        let high = max(costs.max() ?? 1, 0.01)
        isLogarithmic = low > 0
        guard isLogarithmic else {
            domain = 0...high * 1.1
            ticks = [0, high / 2, high]
            return
        }
        let range = low / 1.6...high * 1.6
        domain = range
        let decades = [0.001, 0.01, 0.1, 1, 10, 100, 1_000].filter(range.contains)
        let halves = [0.003, 0.03, 0.3, 3, 30, 300].filter(range.contains)
        let all = (decades + halves).sorted()
        ticks = decades.count >= 2 && (compact || all.count > 5) ? decades : all.isEmpty ? [low, high] : all
    }

    static func label(_ cost: Double) -> String {
        cost >= 1 && cost == cost.rounded() ? "$\(Int(cost))" : CompanionBenchmarkFormat.cost(cost)
    }
}
