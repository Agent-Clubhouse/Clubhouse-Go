import SwiftUI
import ClubhouseTransport

/// Only the original receipt/operation is checked here. Opening or dismissing this notice never writes.
private struct CompanionRemoteRecoverySection: View {
    let store: CompanionStore
    let scope: CompanionRemoteWorkflow
    let check: () async -> Void
    var body: some View {
        if store.hasPendingRemoteWorkflow(scope) {
            Section("Unconfirmed request") {
                Text("The computer may have received this request. Check its original result before saving another one. If the computer restarted or the result is unavailable, review it on the computer.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button("Check original request", systemImage: "arrow.clockwise") { Task { await check() } }
                    .disabled(store.isRemoteWorkflowBusy(scope))
                    .accessibilityIdentifier("remote-workflow-check")
            }
        }
    }
}

struct CompanionGroupProjectsPage: View {
    @Bindable var store: CompanionStore
    let hostID: String
    private var host: CompanionHost? { store.hosts.first { $0.id == hostID } }
    var body: some View {
        List {
            if let host {
                if host.canCreateGroups {
                    Section {
                        NavigationLink { CompanionGroupCreateForm(store: store, hostID: hostID) } label: {
                            Label("Create group project", systemImage: "plus")
                        }.accessibilityIdentifier("remote-group-create")
                    }
                }
                if let groups = host.groupProjects {
                    Section("On this computer") {
                        ForEach(groups) { group in
                            if host.canManageGroupRoles, group.isNativeHost {
                                NavigationLink { CompanionGroupRolesForm(store: store, target: .init(hostID: hostID, groupID: group.id)) } label: {
                                    Text(group.name)
                                }.accessibilityIdentifier("remote-group-\(group.id)")
                            } else {
                                LabeledContent(group.name, value: "Set on computer")
                            }
                        }
                        if groups.isEmpty { Text("No group projects reported.").foregroundStyle(.secondary) }
                    }
                } else {
                    Section { Text(host.groupProjectsError ?? "Waiting for this computer's group catalog.").foregroundStyle(.secondary) }
                }
                Section {
                    Button("Refresh computer catalog", systemImage: "arrow.clockwise") { Task { await store.reconnect(hostID: hostID) } }
                        .disabled(store.pendingRemoteWorkflowScopes(hostID: hostID).contains(where: { store.isRemoteWorkflowBusy($0) }))
                        .accessibilityIdentifier("remote-group-refresh")
                } footer: { Text("Reconnects to read the computer's current catalog. It creates no group and changes no role.") }
                if !store.pendingRemoteWorkflowScopes(hostID: hostID).isEmpty {
                    Section("Unconfirmed requests") {
                        ForEach(store.pendingRemoteWorkflowScopes(hostID: hostID), id: \.self) { scope in
                            switch scope {
                            case .groupCreate:
                                NavigationLink("Group creation") { CompanionGroupCreateForm(store: store, hostID: hostID) }
                            case .groupRole(let target):
                                NavigationLink("Group role change") { CompanionGroupRolesForm(store: store, target: target) }
                            case .handoff(let target):
                                NavigationLink("Handoff request") { CompanionHandoffsPage(store: store, target: target) }
                            }
                        }
                    }
                }
            } else { ContentUnavailableView("Computer removed", systemImage: "desktopcomputer") }
        }
        .navigationTitle("Group projects").navigationBarTitleDisplayMode(.inline)
    }
}

private struct CompanionGroupCreateForm: View {
    @Bindable var store: CompanionStore
    let hostID: String
    @State private var name = ""
    @State private var projectID = ""
    @State private var reach = AnnexGroupCreate.Reach.local
    @State private var autoJoin = true
    @State private var includeLinked = false
    @State private var created: CompanionGroupCreateResult?
    @State private var error: String?
    private var host: CompanionHost? { store.hosts.first { $0.id == hostID } }
    private var scope: CompanionRemoteWorkflow { .groupCreate(hostID) }
    private var pending: Bool { store.hasPendingRemoteWorkflow(scope) }
    private var valid: Bool { !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count <= 100 }
    var body: some View {
        Form {
            CompanionRemoteRecoverySection(store: store, scope: scope) { await check() }
            if let created {
                Section {
                    Label("Created \(created.name)", systemImage: "checkmark.circle")
                        .accessibilityIdentifier("remote-group-created")
                    Text("The computer confirmed the original creation request.").foregroundStyle(.secondary)
                }
            }
            Section("Group project") {
                TextField("Name", text: $name).accessibilityIdentifier("remote-group-name")
                Picker("Scope", selection: $projectID) {
                    Text("This computer").tag("")
                    ForEach(host?.projects ?? []) { Text($0.name).tag($0.id) }
                }
                Picker("Reach", selection: $reach) {
                    Text("Local").tag(AnnexGroupCreate.Reach.local)
                    Text("Network").tag(AnnexGroupCreate.Reach.network)
                }
                Toggle("Join automatically", isOn: $autoJoin)
                Toggle("Include linked computers", isOn: $includeLinked)
            }.disabled(pending || created != nil)
            Section {
                Button("Save") {
                    Task {
                        do {
                            created = try await store.createGroup(.init(name: name, projectID: projectID.isEmpty ? nil : projectID,
                                reach: reach, autoJoin: autoJoin, includeLinkedComputers: includeLinked), hostID: hostID)
                            error = nil
                        } catch { self.error = error.localizedDescription }
                    }
                }
                .disabled(!valid || pending || created != nil || host?.canCreateGroups != true || host?.connection.canOperate != true)
                .accessibilityIdentifier("remote-group-save")
                if let error { Text(error).foregroundStyle(.red) }
            } footer: { Text("Creates on this paired computer. Membership and computer grants are checked there.") }
        }
        .pickerStyle(.menu)
        .navigationTitle("Create group project").navigationBarTitleDisplayMode(.inline)
    }
    private func check() async {
        do { created = try await store.checkGroupCreate(hostID: hostID); error = nil }
        catch { self.error = error.localizedDescription }
    }
}

private struct CompanionGroupRolesForm: View {
    @Bindable var store: CompanionStore
    let target: CompanionGroupTarget
    @State private var read: CompanionGroupRoleRead?
    @State private var agentID = ""
    @State private var role = AnnexGroupRoleChange.Role.lead
    @State private var mode = AnnexGroupRoleChange.Mode.off
    @State private var loading = false
    @State private var error: String?
    @State private var notice: String?
    private var host: CompanionHost? { store.hosts.first { $0.id == target.hostID } }
    private var scope: CompanionRemoteWorkflow { .groupRole(target) }
    private var pending: Bool { store.hasPendingRemoteWorkflow(scope) }
    private var writable: Bool { host?.canManageGroupRoles == true && host?.groupProjects?.contains(where: { $0.id == target.groupID && $0.isNativeHost }) == true }
    private var agents: [(id: String, name: String)] {
        var values: [String: String] = [:]
        for agent in host?.allAgents ?? [] where !agent.isQuick { values[agent.id.agentID] = agent.name }
        for holder in read?.view.holders ?? [] where values[holder.agentID] == nil { values[holder.agentID] = holder.agentID }
        return values.map { (id: $0.key, name: $0.value) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    private var originalMode: AnnexGroupRoleChange.Mode {
        guard let holder = read?.view.holders.first(where: { $0.agentID == agentID }) else { return .off }
        return role == .lead ? holder.lead : holder.admin
    }
    var body: some View {
        Form {
            CompanionRemoteRecoverySection(store: store, scope: scope) { await check() }
            if let view = read?.view {
                Section {
                    LabeledContent("Deliver", value: view.own.deliver == .allow ? "On" : "Off")
                    LabeledContent("Wake", value: view.own.wake == .allow ? "On" : "Off")
                    LabeledContent("Actions", value: view.own.actions == .allow ? "On" : "Off")
                } header: { Text("Group permissions") } footer: { Text("Set on computer. These permissions are separate from Lead and Admin roles.") }
                Section {
                    Picker("Agent", selection: $agentID) { ForEach(agents, id: \.id) { Text($0.name).tag($0.id) } }
                    Picker("Role", selection: $role) {
                        Text("Lead").tag(AnnexGroupRoleChange.Role.lead)
                        Text("Admin").tag(AnnexGroupRoleChange.Role.admin)
                    }
                    Picker("Mode", selection: $mode) {
                        Text("Off").tag(AnnexGroupRoleChange.Mode.off)
                        Text("Ask").tag(AnnexGroupRoleChange.Mode.ask)
                        Text("Allow").tag(AnnexGroupRoleChange.Mode.allow)
                    }.accessibilityIdentifier("remote-role-mode")
                    Button("Save") {
                        guard let read else { return }
                        Task {
                            do { apply(try await store.changeGroupRole(role, mode: mode, agentID: agentID, using: read)) }
                            catch { self.error = error.localizedDescription }
                        }
                    }
                    .disabled(pending || loading || agentID.isEmpty || mode == originalMode || host?.canManageGroupRoles != true || host?.connection.canOperate != true)
                    .accessibilityIdentifier("remote-role-save")
                } header: { Text("Human role change") } footer: {
                    Text("The computer checks group membership and current grants when you Save. Ask saves an Ask mode and answers no approval. A departed holder can only have a role removed.")
                }
                .disabled(pending || !writable)
                if !writable { Section { Text("Role changes must be made on this group's native computer.").foregroundStyle(.secondary) } }
            }
            Section {
                if loading { CompanionHostLoadingView("Loading roles…", store: store, hostID: target.hostID) }
                Button("Reload roles", systemImage: "arrow.clockwise") { Task { await load() } }.disabled(loading || pending)
                if let notice { Text(notice) }
                if let error { Text(error).foregroundStyle(.red) }
            }
        }
        .pickerStyle(.menu)
        .navigationTitle(host?.groupProjects?.first(where: { $0.id == target.groupID })?.name ?? "Group roles")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .onChange(of: agentID) { _, _ in mode = originalMode; notice = nil }
        .onChange(of: role) { _, _ in mode = originalMode; notice = nil }
    }
    private func load() async {
        loading = true; defer { loading = false }
        read = nil
        do {
            read = try await store.groupRoles(for: target)
            if !agents.contains(where: { $0.id == agentID }) {
                agentID = read?.view.holders.first(where: { holder in agents.contains(where: { $0.id == holder.agentID }) })?.agentID ?? agents.first?.id ?? ""
            }
            mode = originalMode; error = nil
        } catch { self.error = error.localizedDescription }
    }
    private func apply(_ result: CompanionGroupRoleResult) {
        read = result.current
        if result.outcome.state == .settled, let applied = result.outcome.applied {
            notice = applied ? "Role saved." : "The role was not saved. Reload and review before another Save."
            if let code = result.outcome.error { error = "Computer result: \(code)" } else { error = nil }
        } else { notice = "Role change is still unconfirmed."; error = nil }
        mode = originalMode
    }
    private func check() async {
        do { apply(try await store.checkGroupRole(target)) }
        catch { self.error = error.localizedDescription }
    }
}

struct CompanionHandoffsPage: View {
    @Bindable var store: CompanionStore
    let target: CompanionTarget
    @State private var read: CompanionHandoffListRead?
    @State private var error: String?
    @State private var loading = false
    @State private var checked: CompanionHandoffToolResult?
    @State private var visible = false
    private var scope: CompanionRemoteWorkflow { .handoff(target) }
    var body: some View {
        List {
            CompanionRemoteRecoverySection(store: store, scope: scope) {
                do { checked = try await store.checkHandoff(target); error = nil }
                catch { self.error = error.localizedDescription }
            }
            if let checked { CompanionHandoffResultSection(result: checked) }
            Section {
                NavigationLink { CompanionHandoffOfferForm(store: store, target: target) } label: { Label("Offer a handoff", systemImage: "arrow.up.right") }
                    .disabled(store.hasPendingRemoteWorkflow(scope) || store.host(for: target)?.canReadHandoffs != true)
                    .accessibilityIdentifier("remote-handoff-offer")
            }
            if let read {
                if let review = read.page.review {
                    Section("Computer transfer policy") {
                        LabeledContent("Files", value: "Up to \(review.limits.maxFiles)")
                        LabeledContent("Total", value: ByteCountFormatter.string(fromByteCount: review.limits.totalBytes, countStyle: .file))
                        LabeledContent("Per file", value: ByteCountFormatter.string(fromByteCount: review.limits.perFileBytes, countStyle: .file))
                        Text("\(review.secretExceptionCount) saved secret exceptions. Review details on the computer.").foregroundStyle(.secondary)
                    }
                }
                Section("Handoffs") {
                    ForEach(read.page.rows) { row in
                        NavigationLink { CompanionHandoffDetail(store: store, target: target, list: read, row: row) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(row.title)
                                Text(row.cancellationPending ? "Cancellation pending · \(row.state.rawValue.capitalized)" : row.state.rawValue.capitalized)
                                    .font(.subheadline).foregroundStyle(.secondary)
                                Text(row.direction == .incoming ? "Incoming" : "Outgoing").font(.caption).foregroundStyle(.secondary)
                                if row.blockers.contains("size_limit") { Text("Exceeds computer transfer limits").font(.caption).foregroundStyle(.orange) }
                            }
                        }
                    }
                    if read.page.rows.isEmpty { Text("No handoffs reported.").foregroundStyle(.secondary) }
                    if let cursor = read.page.nextCursor {
                        Button("Next page") { Task { await load(cursor: cursor) } }.disabled(loading)
                    }
                }
            }
            Section {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } }.disabled(loading)
                if loading { CompanionHostLoadingView("Loading handoffs…", store: store, hostID: target.hostID) }
                if let error { Text(error).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Handoffs").navigationBarTitleDisplayMode(.inline)
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .task {
            await load()
            while !Task.isCancelled {
                do { try await AnnexClock.live.sleep(.seconds(15)) } catch { break }
                // An offline computer can't answer; its reconnect is the next useful read.
                if visible, store.hostMetadata(for: target)?.connection != .offline { await load() }
            }
        }
    }
    private func load(cursor: String? = nil) async {
        guard !loading else { return }
        loading = true; defer { loading = false }
        do { read = try await store.handoffs(for: target, cursor: cursor); error = nil }
        catch { read = nil; self.error = error.localizedDescription }
    }
}

private struct CompanionHandoffResultSection: View {
    let result: CompanionHandoffToolResult
    var body: some View {
        Section("Computer tool result") {
            ForEach(Array(result.messages.enumerated()), id: \.offset) { Text($0.element).textSelection(.enabled) }
            if result.isError { Text("The tool reported a refusal or a request for review. This does not confirm a handoff. Review any grant request in Home or the conversation; another attempt requires your Save.").foregroundStyle(.secondary) }
        }
    }
}

private struct CompanionHandoffOfferForm: View {
    @Bindable var store: CompanionStore
    let target: CompanionTarget
    var initialTask = ""
    var initialBrief = ""
    var initialMode = AnnexHandoffIntent.Mode.worktree
    @State private var choices: CompanionHandoffChoicesRead?
    @State private var destination = ""
    @State private var task = ""
    @State private var brief = ""
    @State private var mode = AnnexHandoffIntent.Mode.worktree
    @State private var result: CompanionHandoffToolResult?
    @State private var error: String?
    @State private var initialized = false
    private var scope: CompanionRemoteWorkflow { .handoff(target) }
    var body: some View {
        Form {
            CompanionRemoteRecoverySection(store: store, scope: scope) {
                do { result = try await store.checkHandoff(target); error = nil }
                catch { self.error = error.localizedDescription }
            }
            Section("Offer") {
                Picker("To", selection: $destination) {
                    ForEach(choices?.choices.offers.filter(\.available) ?? []) { Text($0.label + ($0.requiresApproval ? " · Ask" : "")).tag($0.value) }
                }
                TextField("Task", text: $task).accessibilityIdentifier("remote-handoff-task")
                TextEditor(text: $brief).frame(minHeight: 120).accessibilityLabel("Brief").accessibilityIdentifier("remote-handoff-brief")
                Picker("Code", selection: $mode) {
                    Text("Worktree").tag(AnnexHandoffIntent.Mode.worktree)
                    Text("Branch").tag(AnnexHandoffIntent.Mode.branch)
                }.accessibilityIdentifier("remote-handoff-mode")
            }.disabled(store.hasPendingRemoteWorkflow(scope))
            if let choices, choices.choices.offers.contains(where: { !$0.available }) {
                Section("Unavailable destinations") {
                    ForEach(choices.choices.offers.filter { !$0.available }) { choice in
                        LabeledContent(choice.label, value: choice.reason ?? "Unavailable")
                    }
                }
            }
            Section {
                Button("Save") {
                    Task {
                        do {
                            result = try await store.performHandoff(.offer(to: destination, task: task, brief: brief, mode: mode), target: target, list: nil, choices: choices)
                            error = nil
                        } catch { self.error = error.localizedDescription }
                    }
                }
                .disabled(store.host(for: target)?.canReadHandoffs != true || store.host(for: target)?.connection.canOperate != true || destination.isEmpty || task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.hasPendingRemoteWorkflow(scope) || choices == nil)
                .accessibilityIdentifier("remote-handoff-save")
                if let error { Text(error).foregroundStyle(.red) }
                Button("Reload destinations", systemImage: "arrow.clockwise") { Task { await loadChoices() } }
                    .disabled(store.hasPendingRemoteWorkflow(scope))
            } footer: { Text("Destinations are advisory. Saving asks the computer to check the saved agent's grants, connection, secrets and transfer limits. Ask is answered only by a human.") }
            if let result { CompanionHandoffResultSection(result: result) }
        }
        .pickerStyle(.menu)
        .navigationTitle("Offer handoff").navigationBarTitleDisplayMode(.inline)
        .task {
            guard !initialized else { return }
            initialized = true
            task = initialTask; brief = initialBrief; mode = initialMode
            await loadChoices()
        }
    }
    private func loadChoices() async {
        choices = nil
        do {
            let fresh = try await store.handoffTargets(for: target)
            choices = fresh
            if !fresh.choices.offers.contains(where: { $0.value == destination && $0.available }) {
                destination = fresh.choices.offers.first(where: \.available)?.value ?? ""
            }
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

private struct CompanionHandoffDetail: View {
    @Bindable var store: CompanionStore
    let target: CompanionTarget
    let list: CompanionHandoffListRead
    let row: CompanionHandoffPage.Row
    @State private var choices: CompanionHandoffChoicesRead?
    @State private var accept = true
    @State private var agentID = ""
    @State private var projectID = ""
    @State private var reason = ""
    @State private var result: CompanionHandoffToolResult?
    @State private var error: String?
    private var scope: CompanionRemoteWorkflow { .handoff(target) }
    private var active: Bool { [.offered, .accepted, .transferring, .verifying, .applying].contains(row.state) }
    var body: some View {
        Form {
            CompanionRemoteRecoverySection(store: store, scope: scope) {
                do { result = try await store.checkHandoff(target); error = nil }
                catch { self.error = error.localizedDescription }
            }
            Section(row.title) {
                Text(row.brief).textSelection(.enabled)
                Text(row.cancellationPending ? "Cancellation pending · \(row.state.rawValue.capitalized)" : row.state.rawValue.capitalized)
                if row.blockers.contains("size_limit") { Text("Exceeds computer transfer limits").foregroundStyle(.orange) }
            }
            if row.state == .declined, row.direction == .outgoing {
                Section {
                    NavigationLink("Offer again") {
                        CompanionHandoffOfferForm(store: store, target: target, initialTask: row.title, initialBrief: row.brief, initialMode: row.mode)
                    }
                }
            }
            if active, !row.cancellationPending, row.direction == .outgoing || row.state == .offered {
                Section(row.direction == .incoming ? "Response" : "Request cancellation") {
                    if row.direction == .incoming {
                        Picker("Decision", selection: $accept) { Text("Accept").tag(true); Text("Decline").tag(false) }
                        if accept {
                            Picker("Receiving agent", selection: $agentID) {
                                ForEach(choices?.choices.agents.filter(\.available) ?? []) { Text($0.label + ($0.requiresApproval ? " · Ask" : "")).tag($0.value) }
                            }
                            if agentID == "new_helper" {
                                Picker("Project", selection: $projectID) {
                                    ForEach(choices?.choices.projects.filter(\.available) ?? []) { Text($0.label + ($0.requiresApproval ? " · Ask" : "")).tag($0.value) }
                                }
                            }
                        }
                    }
                    TextField("Reason (optional)", text: $reason)
                    Button(row.direction == .incoming ? "Save response" : "Save cancellation") {
                        let intent: AnnexHandoffIntent = row.direction == .incoming
                            ? .respond(id: row.id, accept: accept, reason: reason.isEmpty ? nil : reason, targetAgent: accept ? agentID : nil, targetProject: accept && agentID == "new_helper" ? projectID : nil)
                            : .cancel(id: row.id, reason: reason.isEmpty ? nil : reason)
                        Task {
                            do { result = try await store.performHandoff(intent, target: target, list: list, choices: choices); error = nil }
                            catch { self.error = error.localizedDescription }
                        }
                    }
                    .disabled(store.host(for: target)?.canReadHandoffs != true || store.host(for: target)?.connection.canOperate != true || store.hasPendingRemoteWorkflow(scope) || (row.direction == .incoming && accept && (agentID.isEmpty || agentID == "new_helper" && projectID.isEmpty)))
                }.disabled(store.hasPendingRemoteWorkflow(scope))
            }
            if let result { CompanionHandoffResultSection(result: result) }
            if let error { Section { Text(error).foregroundStyle(.red) } }
        }
        .pickerStyle(.menu)
        .navigationTitle("Handoff").navigationBarTitleDisplayMode(.inline)
        .task {
            guard row.direction == .incoming, active else { return }
            do {
                choices = try await store.handoffTargets(for: target, responseID: row.id)
                agentID = choices?.choices.agents.first(where: \.available)?.value ?? ""
                projectID = choices?.choices.projects.first(where: \.available)?.value ?? ""
            } catch { self.error = error.localizedDescription }
        }
    }
}
