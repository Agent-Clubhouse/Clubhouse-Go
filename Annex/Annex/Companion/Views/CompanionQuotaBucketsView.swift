import SwiftUI

/// One normalized plan-limit window with count-up usage, even pace and reset time.
struct CompanionQuotaBarView: View {
    let bar: CompanionQuotaBar
    let now: Date
    var showsProgress = false
    var reserveCeiling: Int?
    /// Only when `now` is the computer's clock: projections expire on that clock.
    var showsProjections = false

    var body: some View {
        let used = bar.usedFill(now: now)
        let valueText = bar.usedText(now: now)
        let pace = bar.paceElapsedPercent(now: now)
        let resets = bar.resetText(now: now)
        let ceiling = used == nil ? nil : reserveCeiling
        let reserveNote = ceiling.map { "Auto reserve ceiling at \($0)% used, \(100 - $0)% kept for manual CLI" }
        let projections = showsProjections ? bar.projectionTexts(now: now) : []
        let details = [bar.group, bar.label, resets, bar.paceNote(now: now), reserveNote]
        let accessibilityLabelText = (details.compactMap { $0 } + projections).joined(separator: ", ")

        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(bar.label)
                        .font(.subheadline)
                    Spacer(minLength: 8)
                    usageLabel(valueText, available: used != nil)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(bar.label)
                        .font(.subheadline)
                    usageLabel(valueText, available: used != nil)
                }
            }
            if showsProgress {
                GeometryReader { proxy in
                    let width = max(0, proxy.size.width)
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.secondary.opacity(0.2))
                            .frame(height: 6)
                        if let used, used > 0 {
                            Capsule()
                                .fill(fillColor(used))
                                .frame(width: width * CGFloat(used) / 100, height: 6)
                        }
                        if let ceiling {
                            marker(at: Double(ceiling), width: width, color: .orange, strokeWidth: 1)
                        }
                        if let pace {
                            marker(at: pace, width: width, color: .primary, strokeWidth: 2)
                        }
                    }
                    .frame(height: 10, alignment: .center)
                }
                .frame(height: 10)
                .accessibilityHidden(true)
            }
            if let resets {
                Text(resets)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // The computer may repeat a lookback or a sentence. Keep each line with a unique ID.
            ForEach(Array(projections.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityValue(valueText)
        .accessibilityIdentifier("quota-bar-\(bar.key)")
    }

    private func usageLabel(_ text: String, available: Bool) -> some View {
        Text(text).font(.subheadline).monospacedDigit()
            .foregroundStyle(available ? .primary : .secondary)
    }

    private func marker(at percent: Double, width: CGFloat, color: Color, strokeWidth: CGFloat) -> some View {
        Rectangle().fill(color)
            .frame(width: strokeWidth, height: 10)
            .offset(x: min(width * CGFloat(percent) / 100, max(0, width - strokeWidth)))
    }

    private func fillColor(_ used: Int) -> Color {
        switch CompanionQuotaBar.Severity(used: used, reserveCeiling: reserveCeiling) {
        case .normal: .green
        case .warning: .orange
        case .reached: .red
        }
    }
}

/// Provider-ordered windows. Secondary Antigravity pools are individually collapsed.
struct CompanionPlanBarsView: View {
    let grouped: CompanionGroupedQuotaBars
    let now: Date
    var showsProgress = false
    var reserveCeiling: Int?
    var showsProjections = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(grouped.ungrouped) { bar in barView(bar) }
            ForEach(grouped.groups) { group in
                if group.tier == .secondary {
                    DisclosureGroup {
                        bars(group)
                            .padding(.top, 4)
                    } label: {
                        Text(group.group)
                            .font(.subheadline)
                    }
                    .disclosureGroupStyle(CompanionQuotaPoolDisclosureStyle(
                        identifier: group.id == grouped.groups.first { $0.tier == .secondary }?.id
                            ? "quota-other-groups-toggle" : "quota-other-groups-toggle-\(group.id)"
                    ))
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(group.group)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                        bars(group)
                    }
                }
            }
        }
    }

    private func bars(_ group: CompanionQuotaBarGroup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(group.bars) { bar in barView(bar) }
        }
    }

    private func barView(_ bar: CompanionQuotaBar) -> some View {
        CompanionQuotaBarView(bar: bar, now: now, showsProgress: showsProgress,
                              reserveCeiling: reserveCeiling, showsProjections: showsProjections)
    }
}

/// Keep the disclosure header's full row available as a touch target.
private struct CompanionQuotaPoolDisclosureStyle: DisclosureGroupStyle {
    let identifier: String

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    configuration.label
                    Spacer(minLength: 4)
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier(identifier)
            if configuration.isExpanded { configuration.content }
        }
    }
}
