import SwiftUI
import ClubhouseTransport

/// A reading's age uses the computer's clock plus continuous elapsed time, including time the phone was suspended.
struct CompanionQuotaView: View {
    let quota: CompanionHelperQuota
    let labels: CompanionHelperRouting.Labels
    var serverTime: Date? = nil
    var receivedAt: ContinuousClock.Instant? = nil // age stamp, not a timer
    /// Explicit reference time for historical snapshots (such as saved routing decisions).
    var referenceDate: Date? = nil
    var showsProgress = false
    var showsReadingDate = true

    private func label(_ family: String, _ code: String) -> String {
        CompanionHelperRouting.label(labels, family: family, code: code)
    }

    var body: some View {
        if let receivedAt, let serverTime {
            TimelineView(.periodic(from: .now, by: 30)) { _ in
                let instant = ContinuousClock.Instant.now // age stamp, not a timer
                let now = CompanionHelperQuota.serverNow(serverTime: serverTime, receivedAt: receivedAt, currentInstant: instant) ?? serverTime
                content(now: now, instant: instant)
            }
        } else {
            content(now: referenceDate ?? quota.asOf ?? .distantPast, instant: .now)
        }
    }

    // `instant` ages the reading; nothing waits on it.
    @ViewBuilder private func content(now: Date, instant: ContinuousClock.Instant) -> some View {
        let grouped = quota.groupedPlanBars(now: now)
        let timestamp = CompanionHelperQuota.timestampLine(
            asOf: quota.asOf, serverTime: serverTime, receivedAt: receivedAt,
            showsReadingDate: showsReadingDate, currentInstant: instant
        )
        VStack(alignment: .leading, spacing: 8) {
            if quota.state != "known" {
                Text(quota.state == "unknown" && grouped.isEmpty ? "unknown" : label("quota", quota.state))
                    .font(.subheadline)
                    .foregroundStyle(stateColor)
                    .accessibilityIdentifier("helper-quota-state-\(quota.state)")
            }
            if let reason = quota.unknownReason {
                Text(label("unknown", reason))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if !grouped.isEmpty {
                // Projections need the computer's clock: never for saved or undated readings.
                CompanionPlanBarsView(grouped: grouped, now: now, showsProgress: showsProgress, tint: warningColor ?? .accentColor,
                                      showsProjections: serverTime != nil && receivedAt != nil)
            } else if quota.state == "known" {
                Text("unknown")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            switch timestamp {
            case .asOf(let text):
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("helper-quota-age")
            case .readAt(let text):
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .ageUnavailable:
                Text("Reading age unavailable")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case nil:
                EmptyView()
            }
        }
        .fixedSize(horizontal: false, vertical: showsProgress)
        .accessibilityElement(children: .contain)
    }

    private var stateColor: Color {
        guard showsProgress else { return .primary }
        return warningColor ?? .secondary
    }

    /// Quota tiers belong to the computer; the phone does not infer tiers from percentages.
    private var warningColor: Color? {
        switch quota.state { case "exhausted": return .red; case "near_limit", "low": return .orange; default: return nil }
    }
}

struct CompanionHelperWarningView: View {
    let warning: CompanionHelperStartWarning
    let phase: String
    var message: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(phase).font(.caption).foregroundStyle(.secondary)
            Text(message ?? warning.message).font(.subheadline)
            Text(warning.knownAtText).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A saved decision is historical. Never refresh it or turn diagnostic quotaBasis into a health label.
struct CompanionHelperDecisionDetails: View {
    let routing: CompanionHelperRoutingDecision
    let labels: CompanionHelperRouting.Labels
    let showsQuota: Bool
    var body: some View {
        if let decidedAt = routing.decidedAt { Text("Decided \(decidedAt.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary) }
        if let warning = routing.warning {
            CompanionHelperWarningView(warning: warning, phase: "Warning saved with this start", message: routing.displayWarning)
                .accessibilityIdentifier("helper-routing-warning")
        }
        ForEach(routing.skipped.keys.sorted(), id: \.self) { provider in
            Text("\(provider): \(CompanionHelperRouting.label(labels, family: "skipped", code: routing.skipped[provider] ?? ""))")
                .font(.subheadline).accessibilityIdentifier("helper-routing-skipped-\(provider)")
        }
        ForEach(routing.load.keys.sorted(), id: \.self) { provider in
            LabeledContent(provider + " helpers at decision", value: String(routing.load[provider] ?? 0)).font(.subheadline)
        }
        if showsQuota {
            ForEach(routing.quota.keys.sorted(), id: \.self) { provider in
                if let quota = routing.quota[provider] {
                    DisclosureGroup(provider + " limit at decision") {
                        CompanionQuotaView(quota: quota, labels: labels, referenceDate: routing.decidedAt ?? quota.asOf)
                    }
                }
            }
        }
    }
}

struct CompanionHelperStartAlerts: ViewModifier {
    @Bindable var store: CompanionStore
    func body(content: Content) -> some View {
        content
            .alert("Helper couldn't start", isPresented: Binding(get: { store.helperRequestNotice != nil }, set: { if !$0 { store.helperRequestNotice = nil } })) {
                Button("OK", role: .cancel) { }
            } message: { Text(store.helperRequestNotice ?? "") }
            .alert("Helper start warning", isPresented: Binding(get: { store.helperStartWarning != nil }, set: { if !$0 { store.helperStartWarning = nil } })) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(store.helperStartWarning.map { "At approval: \($0.message)\n\($0.knownAtText)" } ?? "")
            }
    }
}

private struct CompanionHelperLabelsKey: EnvironmentKey {
    static let defaultValue: [String: CompanionHelperRouting.Labels] = [:]
}
extension EnvironmentValues {
    var companionHelperLabels: [String: CompanionHelperRouting.Labels] {
        get { self[CompanionHelperLabelsKey.self] }
        set { self[CompanionHelperLabelsKey.self] = newValue }
    }
}
