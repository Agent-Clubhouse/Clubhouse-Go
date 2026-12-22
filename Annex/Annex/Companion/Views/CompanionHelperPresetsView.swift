import SwiftUI
import ClubhouseTransport

struct CompanionHelperPresetsLink: View {
    @Bindable var store: CompanionStore
    var body: some View {
        if store.hosts.contains(where: { $0.helperRouting != nil }) {
            NavigationLink { CompanionHelperPresetsView(store: store) } label: {
                CompanionSettingsRowLabel("Smart routing", symbol: "point.topleft.down.to.point.bottomright.curvepath", tone: .info)
            }
            .accessibilityIdentifier("settings-helper-presets")
        }
    }
}

/// Read-only: each computer's Auto status and presets, beside public benchmarks. Presets are edited on the computer.
struct CompanionHelperPresetsView: View {
    @Bindable var store: CompanionStore
    @State private var hostID: String?
    private var hosts: [CompanionHost] { store.hosts.filter { $0.helperRouting != nil } }

    var body: some View {
        Group {
            if let host = hosts.first(where: { $0.id == hostID }) ?? hosts.first {
                CompanionHostHelperPresets(store: store, host: host, hosts: hosts, hostID: $hostID).id(host.id)
            } else {
                ContentUnavailableView("No presets", systemImage: "desktopcomputer",
                                       description: Text("No paired computer reports helper presets."))
            }
        }
        .navigationTitle("Smart routing")
        .navigationBarTitleDisplayMode(.inline)
        .companionTelemetryScreen(.helperPresets)
    }
}

private struct CompanionHostHelperPresets: View {
    @Bindable var store: CompanionStore
    let host: CompanionHost
    let hosts: [CompanionHost]
    @Binding var hostID: String?
    @State private var screen = CompanionHelperPresetsScreen()
    @Environment(\.scenePhase) private var scenePhase
    private var refreshKey: String { "\(scenePhase == .active)|\(host.connection)|\(host.helperRoutingRevision ?? "")" }

    var body: some View {
        List {
            Section {
                if hosts.count > 1 {
                    Picker("Computer", selection: Binding(get: { host.id }, set: { hostID = $0 })) {
                        ForEach(hosts) { Text($0.name).tag($0.id) }
                    }
                    .accessibilityIdentifier("helper-presets-computer")
                }
                if !host.connection.canOperate {
                    Text(host.connection.sentence(hostName: host.name)).foregroundStyle(.secondary)
                } else if let error = screen.error {
                    Text(error).foregroundStyle(.red).accessibilityIdentifier("helper-presets-error")
                } else if screen.settings == nil {
                    ProgressView("Checking presets…")
                }
                if let page = screen.settings { status(page) }
            } header: {
                Text("Auto on \(host.name)")
            }
            if let page = screen.settings {
                let providers = CompanionHelperParetoView.providers(in: page)
                if providers.isEmpty {
                    Section { Text("This computer has no helper presets.").foregroundStyle(.secondary) }
                }
                ForEach(providers, id: \.id) { item in presets(item.id, item.provider, page: page) }
                if !providers.isEmpty { CompanionHelperParetoChartView(routing: page, computerName: host.name) }
            }
        }
        .accessibilityIdentifier("helper-presets-list")
        .task(id: refreshKey) { await load() }
        .refreshable {
            CompanionUIActions.record(.refresh, on: .helperPresets)
            await load()
        }
    }

    private func load() async {
        guard scenePhase == .active, host.connection.canOperate else { return }
        let id = host.id
        await screen.load { try await store.helperRouting(hostID: id) }
    }

    @ViewBuilder private func status(_ page: CompanionHelperRouting) -> some View {
        if let auto = page.auto {
            LabeledContent("Auto routing", value: auto.effective ? "On" : "Off").accessibilityIdentifier("helper-presets-auto")
            if let reason = auto.reasonText(labels: page.labels) { Text(reason).font(.subheadline).foregroundStyle(.secondary) }
        } else {
            Text("This computer doesn’t report whether Auto is on.").foregroundStyle(.secondary)
                .accessibilityIdentifier("helper-presets-auto")
        }
    }

    private func presets(_ id: String, _ provider: CompanionHelperRouting.Provider, page: CompanionHelperRouting) -> some View {
        Section {
            ForEach(CompanionHelperLevel.allCases) { level in
                if let cell = provider.cells[level.rawValue] {
                    LabeledContent {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(cell.effective?.summary ?? "No valid choice").foregroundStyle(.primary)
                            Text(cell.choiceSource).font(.caption)
                            if cell.state != "valid" {
                                Text(page.label("cell", cell.state)).font(.caption).foregroundStyle(.orange)
                            }
                        }
                        .multilineTextAlignment(.trailing)
                    } label: { Text(level.title) }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("helper-preset-\(id)-\(level.rawValue)")
                }
            }
        } header: {
            Text(CompanionProviderIdentity.label(id))
        } footer: {
            if let text = availability(id, provider, page: page) { Text(text) }
        }
    }

    /// Why Auto skips this provider or ranks it last. Nothing is shown when it is an ordinary choice.
    private func availability(_ id: String, _ provider: CompanionHelperRouting.Provider, page: CompanionHelperRouting) -> String? {
        var notes: [String] = []
        if provider.enabled == false { notes.append("Turned off in Agents & providers.") }
        if provider.available == false { notes.append("Its CLI isn’t available on this computer.") }
        if !provider.autoCandidate || (id == "copilot-cli" && page.copilotAuto == false) {
            notes.append("Auto doesn’t pick this provider.")
        } else if host.helperRouting?.lastResortCandidates?.contains(id) == true {
            notes.append("Auto uses this provider last.")
        }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }
}
