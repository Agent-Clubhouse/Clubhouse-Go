import SwiftUI
import ClubhouseTransport

struct CompanionPlanLimitsLink: View {
    @Bindable var store: CompanionStore
    var settingsRows = false
    var body: some View {
        if !store.hosts.isEmpty {
            let row = NavigationLink { CompanionPlanLimitsView(store: store) } label: {
                if settingsRows { CompanionSettingsRowLabel("Plan limits", symbol: "chart.bar", tone: .success) }
                else { Label("Plan limits", systemImage: "chart.bar") }
            }.accessibilityIdentifier("settings-plan-limits")
            if settingsRows { row } else { Section { row } }
        }
    }
}

struct CompanionPlanLimitsView: View {
    private struct UsageRead {
        var requestID = UUID()
        var summary: CompanionUsageSummary?
        var usesLegacyLimits = false
        var failed = false
        var retainedProviderIDs: Set<String> = []
    }

    @Bindable var store: CompanionStore
    @State private var screen = CompanionPlanLimitsScreen()
    @State private var usageByHost: [String: UsageRead] = [:]
    @State private var days = 1
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var textSize
    private var groups: [CompanionPlanLimitsGroup] { CompanionPlanLimitsGroup.groups(store.hosts) }
    private var refreshKey: String {
        "\(scenePhase == .active)|\(days)|" + store.hosts.map {
            "\($0.id):\($0.connection):\($0.helperRouting?.quota == true):\($0.helperRoutingRevision ?? "")"
        }.joined(separator: "|")
    }

    var body: some View {
        List {
            if groups.contains(where: { $0.host.connection.canOperate && usageByHost[$0.id]?.summary != nil }) {
                Section {
                    let period = Picker("Usage period", selection: $days) {
                        Text("Today").tag(1)
                        Text("7 days").tag(7)
                    }
                    Group {
                        if textSize.isAccessibilitySize { period.pickerStyle(.inline) }
                        else { period.pickerStyle(.segmented) }
                    }
                    .accessibilityIdentifier("usage-period")
                }
            }
            if groups.isEmpty {
                Text("No computers paired.").foregroundStyle(.secondary)
            }
            ForEach(groups) { group in
                let reading = usageByHost[group.id]
                if group.host.connection.canOperate, let summary = reading?.summary {
                    CompanionUsageMachine(group: group, showsMachineName: groups.count > 1,
                                          summary: summary, days: days, refreshFailed: reading?.failed == true,
                                          retainedProviderIDs: reading?.retainedProviderIDs ?? [],
                                          routing: screen.readings[group.id])
                } else {
                    Section {
                        if !group.host.connection.canOperate || reading?.usesLegacyLimits == true {
                            CompanionPlanLimitsMachine(store: store, group: group, reading: screen.readings[group.id])
                        } else if reading?.failed == true {
                            usageError(group.id)
                        } else {
                            ProgressView("Checking usage…")
                        }
                    } header: {
                        if groups.count > 1 { Text(group.host.name) }
                    }
                }
            }
        }
        .navigationTitle("Plan limits")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: refreshKey) {
            guard scenePhase == .active else { return }
            let period = days
            await withTaskGroup(of: Void.self) { tasks in
                for group in groups where group.host.connection.canOperate {
                    tasks.addTask { @MainActor in await poll(group, days: period) }
                }
            }
        }
        .refreshable {
            guard scenePhase == .active else { return }
            CompanionUIActions.record(.refresh, on: .planLimits)
            let period = days
            await withTaskGroup(of: Void.self) { tasks in
                for group in groups {
                    if group.host.connection.canOperate {
                        tasks.addTask { @MainActor in await load(group, days: period, refreshQuota: true) }
                    } else if group.canRetryConnection {
                        // Returns once the attempt has started; its brief Connecting state shows in the section.
                        // Its own task: closing this screen cancels the refresh, never a reconnect under way.
                        tasks.addTask { @MainActor in await Task { await store.reconnect(hostID: group.id) }.value }
                    }
                }
            }
        }
    }

    private func load(_ group: CompanionPlanLimitsGroup, days period: Int, refreshQuota: Bool) async {
        guard days == period, !Task.isCancelled else { return }
        async let metadata: Void = loadHelperRouting(group)
        await loadUsage(hostID: group.id, days: period, refreshQuota: refreshQuota)
        await metadata
    }

    private func loadHelperRouting(_ group: CompanionPlanLimitsGroup) async {
        guard group.canRead else { return }
        await screen.load(hostID: group.id) { try await store.helperRouting(hostID: $0) }
    }

    private func loadUsage(hostID: String, days period: Int, refreshQuota: Bool) async {
        guard days == period, !Task.isCancelled else { return }
        let id = UUID()
        usageByHost[hostID, default: UsageRead()].requestID = id
        usageByHost[hostID]?.failed = false
        do {
            let summary = try await store.usageSummary(hostID: hostID, days: period, refreshQuota: refreshQuota)
            guard !Task.isCancelled, days == period, usageByHost[hostID]?.requestID == id else { return }
            if let summary {
                let result = summary.retainingPlanLimits(from: usageByHost[hostID]?.summary)
                usageByHost[hostID] = UsageRead(requestID: id, summary: result.summary, retainedProviderIDs: result.retainedProviderIDs)
            } else {
                usageByHost[hostID] = UsageRead(requestID: id, usesLegacyLimits: true)
            }
        } catch {
            guard !(error is CancellationError), !Task.isCancelled, days == period,
                  usageByHost[hostID]?.requestID == id else { return }
            usageByHost[hostID]?.failed = true
        }
    }

    private func poll(_ group: CompanionPlanLimitsGroup, days period: Int) async {
        await load(group, days: period, refreshQuota: false)
        while !Task.isCancelled, days == period, let reading = usageByHost[group.id] {
            let delay = reading.usesLegacyLimits
                ? screen.readings[group.id]?.settings?.nextRefreshDelay
                : CompanionHelperQuota.nextRefreshDelay(reading.summary?.providers.compactMap(\.quota) ?? [])
            guard let delay else { return }
            do { try await AnnexClock.live.sleep(.seconds(delay)) } catch { return }
            if reading.usesLegacyLimits && usageByHost[group.id]?.usesLegacyLimits == true {
                await screen.poll(hostID: group.id) { try await store.helperRouting(hostID: $0) }
                return
            }
            await loadUsage(hostID: group.id, days: period, refreshQuota: false)
        }
    }
}

private func usageError(_ hostID: String) -> some View {
    Text("Couldn’t refresh usage. Pull to try again.")
        .foregroundStyle(.red)
        .accessibilityIdentifier("plan-limits-error-\(hostID)")
}

private struct CompanionUsageMachine: View {
    let group: CompanionPlanLimitsGroup
    let showsMachineName: Bool
    let summary: CompanionUsageSummary
    let days: Int
    let refreshFailed: Bool
    let retainedProviderIDs: Set<String>
    let routing: CompanionHelperPresetsScreen?
    @State private var providerID: String?
    @Environment(\.dynamicTypeSize) private var textSize

    private var activeProvider: CompanionUsageSummaryProvider? { summary.providers.first { $0.id == providerID } }
    private var providers: [CompanionUsageSummaryProvider] {
        summary.providers.filter { $0.quotaKind == .reader } + summary.providers.filter { $0.quotaKind == .unknown }
    }
    private var visibleProviders: [CompanionUsageSummaryProvider] { activeProvider.map { [$0] } ?? providers }

    var body: some View {
        Section {
            Group {
                if textSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) { providerTabs }
                } else {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) { providerTabs }
                    }
                    .scrollIndicators(.hidden)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Usage providers")
            if refreshFailed { usageError(group.id) }
        } header: {
            if showsMachineName { Text(group.host.name) }
        }
        Section("Plan limits") {
            if visibleProviders.isEmpty {
                Text("No providers reported by this computer.").foregroundStyle(.secondary)
            }
            ForEach(visibleProviders) { provider in
                VStack(alignment: .leading, spacing: 8) {
                    Text(provider.name).font(.headline)
                    if provider.quotaKind == .reader, let quota = provider.quota {
                        if retainedProviderIDs.contains(provider.id) {
                            Text("Last reading · refresh failed")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("usage-quota-refresh-missed-\(group.id)-\(provider.id)")
                        }
                        CompanionQuotaView(quota: quota, labels: routing?.settings?.labels ?? [:],
                                           providerID: provider.id, reserveCeiling: reserveCeiling(for: provider.id),
                                           serverTime: routing?.settings?.serverTime, receivedAt: routing?.receivedAt,
                                           referenceDate: .now, showsProgress: true, showsReadingDate: false)
                    } else {
                        Text("unknown").foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("plan-limits-\(group.id)-\(provider.id)")
            }
        }
        if let provider = activeProvider {
            Section("Burn history · Last 15 days") {
                CompanionUsageBurnChartView(provider: provider, reserveCeiling: reserveCeiling(for: provider.id))
                    .id(provider.id)
            }
        }
        tokens
        if summary.days == days, !summary.noLines { attribution }
    }

    @ViewBuilder private var providerTabs: some View {
        tab("Summary", provider: nil)
        ForEach(providers) { provider in tab(provider.name, provider: provider.id) }
    }

    private func tab(_ label: String, provider: String?) -> some View {
        let selected = activeProvider?.id == provider
        return Button {
            providerID = provider
        } label: {
            Text(label)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .frame(minWidth: 44, minHeight: 44)
                .background(selected ? Color.accentColor.opacity(0.16) : Color.clear,
                            in: RoundedRectangle(cornerRadius: textSize.isAccessibilitySize ? 12 : 22))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(showsMachineName ? "\(label) on \(group.host.name)" : label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("usage-tab-\(group.id)-\(provider ?? "summary")")
    }

    private func reserveCeiling(for provider: String) -> Int? {
        routing?.settings?.autoBudgetPolicy?.ceiling(for: provider)
    }

    private var tokens: some View {
        Section {
            if summary.days != days {
                if refreshFailed {
                    Text("No reading for this period.").foregroundStyle(.secondary)
                } else {
                    ProgressView("Checking token usage…")
                }
            } else if summary.noLines {
                Text("No usage recorded for this period.")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("usage-no-lines")
            } else {
                ForEach(visibleProviders) { provider in
                    usageRow(provider.name, totals: provider.usage)
                        .accessibilityIdentifier("usage-tokens-\(group.id)-\(provider.id)")
                }
                if activeProvider == nil {
                    ForEach(summary.otherProviders) { row in usageRow(row.provider, totals: row.totals) }
                }
            }
            if summary.days == days, let partial = summary.partialHistoryText {
                Text(partial)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("usage-partial-history")
            }
            if summary.days == days, !summary.linesRecorded {
                Text("Usage logging is off. Recording requires Logging and core:usage at Info or more detail.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            if summary.days == days { Text("Tokens used · \(summary.periodText)") }
            else { Text("Tokens used") }
        } footer: {
            if summary.days == days, !summary.noLines {
                Text("Input includes cached input. Copilot and Antigravity terminal runs aren’t counted.")
            }
        }
    }

    private var attribution: some View {
        Section(activeProvider.map { "By role · \($0.name)" } ?? "By role · All providers") {
            if let provider = activeProvider, provider.roles == nil {
                Text("Provider-specific role attribution is unavailable. Global role totals are in Summary.").foregroundStyle(.secondary)
            } else {
                let roles = activeProvider?.roles ?? summary.roles
                if roles.isEmpty {
                    Text(activeProvider.map { "No role-attributed turns logged for \($0.name) in this period." }
                         ?? "No role-attributed turns logged in this period.").foregroundStyle(.secondary)
                }
                ForEach(roles) { roleRow($0) }
            }
        }
    }

    private func roleRow(_ row: CompanionUsageRoleRow) -> some View {
        usageRow(row.label, totals: row.totals)
            .accessibilityIdentifier("usage-role-\(group.id)-\(row.role)")
    }

    private func usageRow(_ title: String, totals: CompanionUsageRollupTotals?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.semibold))
            Text(totals?.summaryText ?? "No usage logged").font(.subheadline).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct CompanionPlanLimitsUnavailableText: View {
    let group: CompanionPlanLimitsGroup
    var body: some View {
        CompanionLastSeenClock(isActive: group.host.connection == .offline && group.host.lastSeen != nil) { now in
            Text(group.unavailableText(now: now) ?? "").foregroundStyle(.secondary)
        }
    }
}

/// The Settings page and the agent sheet share unknown, offline and stale-reading presentation.
private struct CompanionPlanLimitsMachine: View {
    let store: CompanionStore
    let group: CompanionPlanLimitsGroup
    let reading: CompanionHelperPresetsScreen?
    var providerID: String? = nil

    private func providerIDs(in page: CompanionHelperRouting) -> [String] {
        providerID.map { [$0] } ?? group.providerIDs(in: page)
    }
    @ViewBuilder var body: some View {
        if group.unavailableText != nil {
            CompanionPlanLimitsUnavailableText(group: group)
                .accessibilityIdentifier("plan-limits-unavailable-\(group.id)")
            if case .failed(let message) = group.host.connection { Text(message).font(.subheadline) }
            if group.canRetryConnection { CompanionConnectionRetryButton(store: store, hostID: group.id) }
        } else {
            if let error = reading?.error {
                Text(error).foregroundStyle(.red).accessibilityIdentifier("plan-limits-error-\(group.id)")
            }
            if let page = reading?.settings {
                if providerIDs(in: page).isEmpty { Text("No connected providers reported by this computer.").foregroundStyle(.secondary) }
                ForEach(providerIDs(in: page), id: \.self) { id in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(CompanionProviderIdentity.label(id, reported: group.host.providers.first { $0.id == id }?.name)).font(.headline)
                        if let quota = page.providers[id]?.quota {
                            if reading?.error == nil || quota.asOf != nil {
                                if reading?.error != nil { Text("Last reading · refresh failed").font(.caption).foregroundStyle(.secondary) }
                                CompanionQuotaView(quota: quota, labels: page.labels, providerID: id,
                                                   reserveCeiling: page.autoBudgetPolicy?.ceiling(for: id),
                                                   serverTime: page.serverTime, receivedAt: reading?.receivedAt,
                                                   showsProgress: true, showsReadingDate: reading?.error != nil)
                            } else { Text("No dated reading available.").foregroundStyle(.secondary) }
                        } else {
                            Text("unknown").font(.subheadline).foregroundStyle(.secondary)
                            Text(page.label("unknown", "not_read")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("plan-limits-\(group.id)-\(id)")
                }
            } else if reading?.error == nil { ProgressView("Checking plan limits…") }
        }
    }
}

/// Only the current agent's provider on its desktop. The endpoint returns a desktop page;
/// filtering is explicit and never turns a missing provider into another account's reading.
struct CompanionAgentPlanLimitsSection: View {
    @Bindable var store: CompanionStore
    let scope: CompanionAgentPlanLimitsScope
    @State private var screen = CompanionPlanLimitsScreen()
    @Environment(\.scenePhase) private var scenePhase

    private var group: CompanionPlanLimitsGroup? { scope.group(in: store.hosts) }
    private var refreshKey: String {
        "\(scenePhase == .active)|\(scope.hostID)|\(scope.providerID ?? "")|\(String(describing: group?.host.connection))|\(group?.canRead == true)|\(group?.host.helperRoutingRevision ?? "")"
    }

    var body: some View {
        Section {
            if let group {
                if let providerID = scope.providerID {
                    CompanionPlanLimitsMachine(store: store, group: group, reading: screen.readings[group.id], providerID: providerID)
                } else {
                    Text("This agent’s provider is unknown.").foregroundStyle(.secondary)
                        .accessibilityIdentifier("companion-context-provider-unknown")
                    if group.unavailableText != nil { CompanionPlanLimitsUnavailableText(group: group) }
                    if group.canRetryConnection { CompanionConnectionRetryButton(store: store, hostID: group.id) }
                }
            } else {
                Text("Computer unavailable. Reported values may be out of date.").foregroundStyle(.secondary)
                    .accessibilityIdentifier("companion-context-desktop-unavailable")
            }
        } header: {
            Text(group.map { "Agent plan · \($0.host.name)" } ?? "Agent plan")
        }
        .task(id: refreshKey) {
            guard scenePhase == .active, let host = scope.readableHosts(in: store.hosts).first else { return }
            await screen.poll(hostID: host.id) { try await store.helperRouting(hostID: $0) }
        }
    }
}
