import SwiftUI

/// Renders one normalized plan-limit window: remaining text, remaining-budget bar with even-pace tick, and reset time.
struct CompanionQuotaBarView: View {
    let bar: CompanionQuotaBar
    let now: Date
    var showsProgress = false
    var tint: Color = .accentColor
    /// Only when `now` is the computer's clock (serverNow): projections expire on that clock.
    var showsProjections = false

    var body: some View {
        let remaining = bar.remainingFill(now: now)
        let valueText = bar.remainingText(now: now)
        let paceRemaining = bar.paceRemainingPercent(now: now)
        let paceNote = bar.paceNote(now: now)
        let resets = bar.resetText(now: now)
        let projections = showsProjections ? bar.projectionTexts(now: now) : []
        let accessibilityLabelText = ([bar.group, bar.label, resets, paceNote].compactMap { $0 } + projections).joined(separator: ", ")

        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(bar.label)
                        .font(.subheadline)
                    Spacer(minLength: 8)
                    Text(valueText)
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(remaining == nil ? .secondary : .primary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(bar.label)
                        .font(.subheadline)
                    Text(valueText)
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(remaining == nil ? .secondary : .primary)
                }
            }
            if showsProgress {
                GeometryReader { proxy in
                    let width = max(0, proxy.size.width)
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Color.secondary.opacity(0.2))
                            .frame(height: 6)
                        if let remaining {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(tint)
                                .frame(width: width * CGFloat(remaining) / 100.0, height: 6)
                        }
                        if let paceRemaining {
                            let x = min(max(0, width * CGFloat(paceRemaining) / 100.0), max(0, width - 2))
                            Rectangle()
                                .fill(Color.primary)
                                .frame(width: 2, height: 10)
                                .offset(x: x)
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
            // The computer may repeat a lookback or a sentence; keep every line, as it does, with unique IDs.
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
}

/// Renders ungrouped windows and model groups, surfacing the most-limiting model group first.
struct CompanionPlanBarsView: View {
    let grouped: CompanionGroupedQuotaBars
    let now: Date
    var showsProgress = false
    var tint: Color = .accentColor
    var showsProjections = false

    @State private var expandedOthers = false

    private var toggleLabel: String {
        grouped.others.count == 1 ? "1 other model group" : "\(grouped.others.count) other model groups"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(grouped.ungrouped) { bar in
                CompanionQuotaBarView(bar: bar, now: now, showsProgress: showsProgress, tint: tint, showsProjections: showsProjections)
            }
            if let limiting = grouped.limiting {
                groupView(limiting)
            }
            if !grouped.others.isEmpty {
                Button {
                    expandedOthers.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Text(expandedOthers ? "Hide \(toggleLabel)" : "Show \(toggleLabel)")
                            .font(.subheadline)
                            .foregroundStyle(.tint)
                        Spacer(minLength: 4)
                        Image(systemName: expandedOthers ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("quota-other-groups-toggle")
                if expandedOthers {
                    ForEach(grouped.others) { group in
                        groupView(group)
                    }
                }
            }
        }
    }

    private func groupView(_ group: CompanionQuotaBarGroup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(group.group)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            ForEach(group.bars) { bar in
                CompanionQuotaBarView(bar: bar, now: now, showsProgress: showsProgress, tint: tint, showsProjections: showsProjections)
            }
        }
    }
}
