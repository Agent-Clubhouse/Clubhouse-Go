import SwiftUI
import ClubhouseTransport

/// Read-only links for each computer a project is on. Actions and imports belong to the computer, not the project copy.
struct CompanionComputerStatusSections: View {
    let store: CompanionStore
    let hosts: [CompanionHost]

    init(store: CompanionStore, members: [CompanionProjectMember]) {
        self.store = store
        var seen: Set<String> = []
        hosts = members.map(\.host).filter { seen.insert($0.id).inserted }
    }

    var body: some View {
        ForEach(hosts, id: \.id) { host in
            Section {
                NavigationLink { CompanionActionsView(store: store, hostID: host.id) } label: { Label("Actions", systemImage: "bolt") }
                    .accessibilityLabel("Actions on \(host.name)")
                    .accessibilityIdentifier("project-info-actions-\(host.id)")
                NavigationLink { CompanionProjectImportsView(store: store, hostID: host.id) } label: {
                    Label("Repository imports", systemImage: "square.and.arrow.down")
                }
                .accessibilityLabel("Repository imports on \(host.name)")
                .accessibilityIdentifier("project-info-imports-\(host.id)")
            } header: { Text("On \(host.name)") }
            .listRowBackground(CompanionCardBackground())
        }
    }
}

// MARK: - Shared reading

/// One computer's connection as a read sees it. A change starts a fresh read.
private struct CompanionHostReadContext: Equatable {
    let endpoint: String?
    let epoch: String?
    let connected: Bool
    let active: Bool
}

private struct CompanionHostReadRepeat: Equatable {
    let context: CompanionHostReadContext
    let repeats: Bool
}

/// Reads when shown, on pull to refresh, and every five seconds while `repeatsWhile` holds. Offline and older computers get a calm
/// explanation; a failed refresh keeps the last rows.
private struct CompanionHostReadList<Value: Sendable, Rows: View>: View {
    let store: CompanionStore
    let hostID: String
    let title: String
    let noun: String
    let symbol: String
    let read: () async throws -> CompanionHostRead<Value>
    var repeatsWhile: (Value) -> Bool = { _ in false }
    /// The value, and whether the computer is connected now.
    @ViewBuilder let rows: (Value, Bool) -> Rows
    @State private var state = CompanionHostReadState<Value>()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.companionPalette) private var palette

    private var host: CompanionHost? { store.hosts.first { $0.id == hostID } }
    private var context: CompanionHostReadContext {
        .init(endpoint: host?.endpoint, epoch: host?.controlEpoch, connected: host?.connection.canOperate == true, active: scenePhase == .active)
    }
    /// Changes, and so starts or stops the repeating reads, whenever any read changes whether something is running.
    private var repeating: CompanionHostReadRepeat {
        let context = context
        return .init(context: context, repeats: state.repeats(connected: context.connected, active: context.active, while: repeatsWhile))
    }

    var body: some View {
        let connected = context.connected
        List {
            if let value = state.value {
                if !connected || state.error != nil {
                    Section { notice(connected ? state.error ?? "" : "This computer is offline. Showing what was last read.", retries: connected) }
                }
                rows(value, connected)
            } else if !connected {
                Section { notice("Connect to this computer to read its \(noun).", retries: false) }
            } else if let unavailable = state.unavailable {
                Section { ContentUnavailableView(title, systemImage: symbol, description: Text(unavailable)) }
                    .listRowBackground(Color.clear)
                    .accessibilityIdentifier("host-read-unavailable")
            } else if let error = state.error {
                Section { notice(error, retries: true) }
            } else {
                Section { ProgressView("Reading \(noun)…").listRowBackground(CompanionCardBackground()) }
            }
        }
        .companionListStyle()
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: context) { if context.active { await load() } }
        .task(id: repeating) {
            guard repeating.repeats else { return }
            while (try? await Task.sleep(for: .seconds(5))) != nil { await load() }
        }
        .refreshable {
            AnnexTelemetry.shared.recordAction(screen: .projectInfo, control: .refresh)
            // Pull to refresh ends its task when the list redraws; finish the read regardless.
            await Task { await load() }.value
        }
    }

    @ViewBuilder private func notice(_ message: String, retries: Bool) -> some View {
        Text(message).foregroundStyle(Color(palette.secondaryLabel)).listRowBackground(CompanionCardBackground())
        if retries {
            Button("Try again") {
                AnnexTelemetry.shared.recordAction(screen: .projectInfo, control: .retry)
                Task { await load() }
            }
            .listRowBackground(CompanionCardBackground())
        }
    }

    private func load() async {
        let request = context
        guard request.connected else { return }
        do {
            let result = try await read()
            guard !Task.isCancelled, sameConnection(request) else { return }
            state.apply(result)
        } catch {
            guard !Task.isCancelled, sameConnection(request) else { return }
            state.fail(error is CancellationError ? "The connection changed while reading. Try again." : error.localizedDescription)
        }
    }

    private func sameConnection(_ request: CompanionHostReadContext) -> Bool {
        let now = context
        return now.endpoint == request.endpoint && now.epoch == request.epoch && now.connected
    }
}

private struct CompanionRemoteBadge: View {
    let label: String
    let tone: CompanionRemoteTone
    @Environment(\.companionPalette) private var palette

    private var color: Color {
        switch tone {
        case .neutral: Color(palette.secondaryLabel)
        case .active: Color(palette.tint)
        case .success: Color(palette.success)
        case .warning: Color(palette.warning)
        case .failure: Color(palette.error)
        }
    }
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(label).font(.caption.weight(.medium)).foregroundStyle(Color(palette.label))
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Color(palette.fill), in: .capsule)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A title with its badge, stacked when text is large.
private struct CompanionRemoteTitleRow: View {
    let title: String
    let badge: String
    let tone: CompanionRemoteTone

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline).lineLimit(1)
                Spacer(minLength: 8)
                CompanionRemoteBadge(label: badge, tone: tone)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
                CompanionRemoteBadge(label: badge, tone: tone)
            }
        }
    }
}

private func remoteTime(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }

// MARK: - Actions

struct CompanionActionsView: View {
    let store: CompanionStore
    let hostID: String

    var body: some View {
        CompanionHostReadList(store: store, hostID: hostID, title: "Actions", noun: "Actions", symbol: "bolt",
                              read: { try await store.readActionsCatalog(hostID: hostID) }) { catalog, _ in
            Section {
                if catalog.actions.isEmpty { Text("No Actions on this computer.").foregroundStyle(.secondary) }
                ForEach(catalog.actions) { action in
                    NavigationLink { CompanionActionHistoryView(store: store, hostID: hostID, action: action) } label: {
                        CompanionActionRow(action: action)
                    }
                    .accessibilityIdentifier("action-\(action.id)")
                }
            } footer: { Text("Schedule times use the computer's clock. Change Actions on your computer.") }
            .listRowBackground(CompanionCardBackground())
        }
    }
}

private struct CompanionActionRow: View {
    let action: CompanionActionSummary
    @Environment(\.companionPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            CompanionRemoteTitleRow(title: action.name, badge: action.stateLabel, tone: action.stateTone)
            Text(action.trigger.summary).font(.subheadline)
            Group {
                if let limits = action.limits { Text(limits) }
                if let scope = action.scope { Text("Made by \(scope)") }
                if let run = action.lastRun {
                    Text("Last run: \(run.outcome.label)\(run.startedAt.map { ", \(remoteTime($0))" } ?? "")")
                } else { Text("No recent runs") }
            }
            .font(.footnote).foregroundStyle(Color(palette.secondaryLabel))
            if let problem = action.offReason ?? action.problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(Color(palette.warning))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

struct CompanionActionHistoryView: View {
    let store: CompanionStore
    let hostID: String
    let action: CompanionActionSummary
    @Environment(\.companionPalette) private var palette

    var body: some View {
        CompanionHostReadList(store: store, hostID: hostID, title: action.name, noun: "run history", symbol: "clock.arrow.circlepath",
                              read: { try await store.readActionHistory(hostID: hostID, actionID: action.id) }) { history, _ in
            Section("Action") {
                LabeledContent("Status", value: action.stateLabel)
                LabeledContent("Trigger", value: action.trigger.summary)
                if let limits = action.limits { LabeledContent("Limits", value: limits) }
                if let steps = action.steps { LabeledContent("Steps", value: steps) }
                if let scope = action.scope { LabeledContent("Made by", value: scope) }
                if action.enabled, let next = action.nextRunAt { LabeledContent("Next run", value: remoteTime(next)) }
            }
            .listRowBackground(CompanionCardBackground())
            Section {
                if history.runs.isEmpty { Text("No recent runs.").foregroundStyle(Color(palette.secondaryLabel)) }
                ForEach(history.runs) { CompanionActionRunRow(run: $0) }
            } header: { Text("Recent runs") } footer: { Text("The computer keeps only recent runs.") }
            .listRowBackground(CompanionCardBackground())
        }
    }
}

private struct CompanionActionRunRow: View {
    let run: CompanionActionRun
    @Environment(\.companionPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            CompanionRemoteTitleRow(title: run.startedAt.map(remoteTime) ?? "Time not provided", badge: run.outcome.label, tone: run.outcome.tone)
            Text([run.trigger, run.triggerDetail].compactMap(\.self).joined(separator: ": "))
                .font(.footnote).foregroundStyle(Color(palette.secondaryLabel))
            if let reason = run.reason { Text(reason).font(.subheadline) }
            ForEach(Array(run.steps.enumerated()), id: \.offset) { _, step in
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(step.label): \(step.outcome.label)\(step.delivery.map { " (\($0))" } ?? "")").font(.footnote.weight(.medium))
                    if let detail = step.detail { Text(detail).font(.footnote).foregroundStyle(Color(palette.secondaryLabel)) }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("action-run-\(run.id)")
    }
}

// MARK: - Repository imports

struct CompanionProjectImportsView: View {
    let store: CompanionStore
    let hostID: String

    var body: some View {
        CompanionHostReadList(store: store, hostID: hostID, title: "Repository imports", noun: "repository imports",
                              symbol: "square.and.arrow.down",
                              read: { try await store.readProjectImports(hostID: hostID) },
                              repeatsWhile: { $0.contains(where: \.isRunning) }) { imports, connected in
            if imports.isEmpty {
                Section { Text("No repository imports on this computer.").foregroundStyle(.secondary) }
                    .listRowBackground(CompanionCardBackground())
            }
            ForEach(imports) { item in
                Section { CompanionProjectImportRows(item: item, connected: connected) }
                    .listRowBackground(CompanionCardBackground())
            }
            Section {} footer: { Text("Start, cancel or release imports on your computer.") }
        }
    }
}

private struct CompanionProjectImportRows: View {
    let item: CompanionProjectImport
    let connected: Bool
    @Environment(\.companionPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            CompanionRemoteTitleRow(title: item.name, badge: item.statusLabel, tone: item.statusTone)
            if let url = item.plan.url { Text(url).font(.footnote).foregroundStyle(Color(palette.secondaryLabel)) }
            // Only a running import on a connected computer shows progress; otherwise the badge stands alone.
            if item.showsProgress(connected: connected) {
                if let progress = item.progress {
                    ProgressView(value: Double(progress), total: 100) { Text("\(progress)%").font(.footnote) }
                        .accessibilityLabel("Import progress").accessibilityValue("\(progress)%")
                } else {
                    ProgressView().accessibilityLabel("Import in progress")
                }
            }
            if let updated = item.updatedAt {
                Text("Updated \(remoteTime(updated))").font(.footnote).foregroundStyle(Color(palette.secondaryLabel))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("import-\(item.id)")
        if let branch = item.plan.branch { LabeledContent("Branch", value: branch) }
        if let commit = item.shortCommit {
            LabeledContent("Commit") { Text(commit).font(.subheadline.monospaced()) }
        }
        if let destination = item.plan.destination {
            LabeledContent("Folder") {
                Text(destination).font(.subheadline.monospaced()).multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
        LabeledContent("Repository cloned", value: item.cloneCompleted ? "Yes" : "No")
        if item.retirement != nil { LabeledContent("Original result", value: item.phase.label) }
        if let failedAt = item.failedAt { LabeledContent("Stopped at", value: failedAt.label) }
        LabeledContent("Agent creation", value: item.agentOutcome)
        if let message = item.message ?? item.reason.map(CompanionRemoteCopy.label(forUnknown:)) {
            detail("Details", message)
        }
        if let recovery = item.recovery { detail("What to do next", recovery) }
        if let recovery = item.agentRecovery { detail("About the agent", recovery) }
    }

    private func detail(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.footnote.weight(.semibold))
            Text(text).font(.footnote).foregroundStyle(Color(palette.secondaryLabel)).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
