import SwiftUI

/// The desktop's New agent page: Durable (the default where the desktop supports it) or Quick.
/// Quick is task first: what the agent should do, with project, desktop and options as chips under it.
/// Older desktops can only start quick agents, so the sheet is "New quick agent" there.
struct CompanionSpawnSheet: View {
    enum Kind: Hashable { case durable, quick }
    @Bindable var store: CompanionStore
    let initialProject: CompanionProjectTarget
    /// A Home desktop scope constrains this launch; nil retains the linked-machine chooser.
    var initialHostID: String? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.companionPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var project: CompanionProjectTarget?
    @State private var entryID: CompanionProjectTarget?
    @State private var prompt = ""
    @State private var provider = ""
    @State private var model = ""
    @State private var quickAccess: CompanionPermissionLevel?
    @State private var quickParentID: String?
    @State private var pendingQuickAccess: CompanionPermissionLevel?
    @State private var confirmQuickAccess = false
    @State private var showOptions = false
    @State private var confirmReviewedSpawn = false
    @State private var confirmReviewedCreate = false
    @State private var confirmAccess = false
    @State private var pendingAccess: CompanionPermissionLevel?
    @State private var kind: Kind = .durable
    @State private var durable = DurableForm()
    @State private var optionsRetry = 0
    @FocusState private var promptFocused: Bool

    #if DEBUG
    /// Hosted tests drive the mounted sheet without depending on SwiftUI's private AX tree.
    /// Real picker/button reachability is covered by CompanionManagedSpawnUITests.
    struct HostedTestSeam {
        let optionsLoaded: Bool
        let loading: Bool
        let selection: CompanionManagedSelection?
        let name: String
        let optionsFailed: Bool
        let createDisabled: Bool
        let showsUnavailable: Bool
        let createHint: String
        let selectTemplate: (CompanionManagedSelection) -> Void
        let selectProject: (CompanionProjectTarget) -> Void
        let retryOptions: () -> Void
        let setName: (String) -> Void
        let create: () -> Void
    }
    var hostedTestSeam: ((HostedTestSeam) -> Void)? = nil
    #endif

    var body: some View {
        #if DEBUG
        let _ = hostedTestSeam?(HostedTestSeam(
            optionsLoaded: durable.options != nil, loading: durable.loading,
            selection: durable.managedSelection, name: durable.name, optionsFailed: durable.error != nil,
            createDisabled: createDisabled,
            showsUnavailable: showsManagedUnavailable, createHint: createAccessibilityHint,
            selectTemplate: { durable.selectTemplate($0) }, selectProject: selectEntry,
            retryOptions: retryOptions, setName: { durable.name = $0 },
            create: createDurableAgent))
        #endif
        NavigationStack {
            formContent
            .companionBackground()
            .tint(Color(palette.tint))
            .navigationTitle(supportsDurable ? "New agent" : "New quick agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }.companionToolbarClose().disabled(store.spawnInProgress || store.createInProgress)
                }
                if effectiveKind == .durable {
                    ToolbarItem(placement: .confirmationAction) { createButton }
                }
            }
            .interactiveDismissDisabled(store.spawnInProgress || store.createInProgress || !prompt.isEmpty)
            .confirmationDialog("Finish reviewing the previous request?", isPresented: $confirmReviewedSpawn, titleVisibility: .visible) {
                Button("Continue with a new task") {
                    store.acknowledgeReviewedSpawn()
                    prompt = ""
                }
            } message: { Text("The earlier agent may still be running. Continue only after checking the desktop's agent list; starting a new task does not cancel it.") }
            .confirmationDialog("Finish reviewing the previous request?", isPresented: $confirmReviewedCreate, titleVisibility: .visible) {
                Button("Create another agent") { store.acknowledgeReviewedCreate() }
            } message: { Text("The earlier agent may already be on your desktop. Continue only after checking its agent list.") }
            .confirmationDialog("Use \(pendingQuickAccess?.label ?? "elevated Access")?", isPresented: $confirmQuickAccess, titleVisibility: .visible) {
                Button("Use \(pendingQuickAccess?.label ?? "elevated Access")", role: .destructive) {
                    quickAccess = pendingQuickAccess; pendingQuickAccess = nil
                }
                Button("Cancel", role: .cancel) { pendingQuickAccess = nil }
            } message: {
                Text(durable.options?.options.accessLevels.first { $0.id == pendingQuickAccess }?.description ?? "")
            }
            .confirmationDialog("Use \(pendingAccess?.label ?? "elevated Access")?", isPresented: $confirmAccess, titleVisibility: .visible) {
                Button("Use \(pendingAccess?.label ?? "elevated Access")", role: .destructive) {
                    durable.access = pendingAccess
                    pendingAccess = nil
                }
                Button("Cancel", role: .cancel) { pendingAccess = nil }
            } message: {
                Text(durable.options?.options.accessLevels.first { $0.id == pendingAccess }?.description ?? "")
            }
        }
        // The form reappears after Workspace and tools; only a new sheet should initialize it.
        .onAppear {
            selectEntry(initialProject)
            if store.uncertainSpawnRequest == nil { store.spawnError = nil }
            if store.uncertainCreateRequest == nil { store.createError = nil }
            kind = supportsDurable ? .durable : .quick
            promptFocused = kind == .quick
        }
        .task(id: OptionsReadID(project: durableProject, retry: optionsRetry)) { [project = durableProject] in
            await loadOptions(for: project)
        }
        .presentationDetents([.large])
        .onChange(of: store.projectEntries) { reconcileSelection($1) }
        .onChange(of: project) { _, _ in
            quickAccess = nil; quickParentID = nil; pendingQuickAccess = nil; confirmQuickAccess = false
        }
    }

    @ViewBuilder private var formContent: some View {
        if project == nil {
            Form {
                Section("Project") { projectMenu }
                Section("Machine") { machinePicker }
            }
            .scrollContentBackground(.hidden)
        } else if effectiveKind == .durable { durableForm } else { quickForm }
    }

    private func reconcileSelection(_ entries: [CompanionProjectEntry]) {
        guard let project else { return }
        if let entry = availableEntries.first(where: { $0.members.contains { $0.id == project } }) { entryID = entry.id }
        else { self.project = nil }
    }

    /// Durable or Quick, with the desktop's help text.
    private var kindPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Kind", selection: $kind) {
                Text("Durable").tag(Kind.durable)
                Text("Quick").tag(Kind.quick)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("new-agent-kind")
            Text(kind == .durable ? "Keeps its name, settings and history. You start it and talk to it whenever you like."
                                  : "Runs one mission, reports back, and finishes.")
                .font(.caption).foregroundStyle(Color(palette.secondaryLabel))
        }
    }

    private var quickForm: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if supportsDurable { kindPicker }
                    TextField("What should this agent accomplish?", text: $prompt, axis: .vertical)
                        .lineLimit(6...12).font(.title3).focused($promptFocused).accessibilityLabel("Agent task")
                        .padding(16)
                        .background(Color(palette.card), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    chips
                    if showOptions {
                        VStack(spacing: 0) {
                            if let providers = selectedHost?.providers, !providers.isEmpty {
                                choiceMenu("Runs on", value: providers.first { $0.id == provider }?.name ?? "Project default", selection: $provider) {
                                    Text("Project default").tag("")
                                    ForEach(providers) { Text($0.name).tag($0.id) }
                                }
                                .padding(.horizontal, 14).padding(.vertical, 6)
                            } else {
                                TextField("Runs on: project default", text: $provider).textInputAutocapitalization(.never).autocorrectionDisabled()
                                    .accessibilityLabel("Runs on, optional").padding(14)
                            }
                            Divider().padding(.leading, 14)
                            TextField("Model default", text: $model).textInputAutocapitalization(.never).autocorrectionDisabled()
                                .accessibilityLabel("Model, optional").padding(14)
                            if supportsQuickSpawnV2 { quickSpawnChoices }
                        }
                        .background(Color(palette.card), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        Text("Leave these blank to use the project's default CLI and model.")
                            .font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                    }
                    if let host = selectedHost, !host.connection.canOperate {
                        Label("\(host.connection.sentence(hostName: host.name)). Retry before starting an agent.", systemImage: "wifi.exclamationmark")
                            .font(.subheadline).foregroundStyle(Color(palette.warning))
                    }
                    if let error = store.spawnError {
                        Label(error, systemImage: "exclamationmark.circle").font(.subheadline).foregroundStyle(Color(palette.error))
                    }
                    if let request = store.uncertainSpawnRequest { uncertain(request) }
                    startButton
                    Text("The agent runs in this project on your desktop. You can follow its progress and steer it from the conversation.")
                        .font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
    }

    private var supportsQuickSpawnV2: Bool { durable.options?.supportsQuickSpawnV2 == true }
    private var quickParents: [CompanionAgent] {
        selectedHost?.projects.first { $0.id == project?.projectID }?.agents.filter { !$0.isQuick && !$0.isDispatcher } ?? []
    }
    private var quickProvider: String {
        nonempty(provider) ?? quickParents.first { $0.id.agentID == quickParentID }?.orchestrator ?? durable.options?.defaultOrchestrator ?? ""
    }
    private var quickAccessChoices: [CompanionAccessChoice] { durable.options?.accessChoices(for: quickProvider) ?? [] }
    private var invalidQuickSelection: Bool {
        (quickAccess != nil && !quickAccessChoices.contains { $0.id == quickAccess }) ||
        (quickParentID != nil && !quickParents.contains { $0.id.agentID == quickParentID })
    }
    private var quickSpawnChoices: some View {
        VStack(spacing: 0) {
            Divider().padding(.leading, 14)
            choiceMenu("Access", value: quickAccess?.label ?? "Desktop default", selection: Binding(get: { quickAccess }, set: { level in
                if let level, level.needsConfirmation(from: quickAccess ?? .ask) {
                    pendingQuickAccess = level; confirmQuickAccess = true
                } else { quickAccess = level }
            })) {
                Text("Desktop default").tag(Optional<CompanionPermissionLevel>.none)
                if let quickAccess, !quickAccessChoices.contains(where: { $0.id == quickAccess }) {
                    Text("\(quickAccess.label) (not available for this CLI)").tag(Optional(quickAccess)).disabled(true)
                }
                ForEach(quickAccessChoices) { Text($0.label).tag(Optional($0.id)) }
            }.padding(14).accessibilityIdentifier("quick-agent-access")
            Divider().padding(.leading, 14)
            choiceMenu("Under agent", value: quickParents.first { $0.id.agentID == quickParentID }?.displayName ?? (quickParentID == nil ? "None" : "Unavailable"), selection: $quickParentID) {
                Text("None").tag(Optional<String>.none)
                if let quickParentID, !quickParents.contains(where: { $0.id.agentID == quickParentID }) {
                    Text("Unavailable").tag(Optional(quickParentID)).disabled(true)
                }
                ForEach(quickParents) { Text($0.displayName).tag(Optional($0.id.agentID)) }
            }.padding(14).accessibilityIdentifier("quick-agent-parent")
        }
    }

    private var chips: some View {
        VStack(alignment: .leading, spacing: 8) {
            projectMenu
                .padding(14)
                .background(Color(palette.card), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            Button { showOptions.toggle() } label: {
                chip(systemImage: "slider.horizontal.3", text: optionsLabel)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Runs on and model, \(optionsLabel)")
            if selectedEntry?.isLinked == true { machinePicker }
        }
    }

    private var projectMenu: some View {
            Menu {
                Picker("Project", selection: Binding(get: { selectedEntry?.id }, set: { if let id = $0 { selectEntry(id) } })) {
                    ForEach(availableEntries) { entry in
                        Text(entry.isLinked ? entry.project.name : "\(entry.project.name) · \(entry.host.name)").tag(Optional(entry.id))
                    }
                }
            } label: {
                pickerRow("Project", value: selectedProjectName)
            }
            .accessibilityLabel("Project, \(selectedProjectName)")
            .accessibilityIdentifier("spawn-project-picker")
    }

    private var availableEntries: [CompanionProjectEntry] {
        guard let initialHostID else { return store.projectEntries }
        // A removed launch desktop must not broaden this sheet back to All.
        guard store.hosts.contains(where: { $0.id == initialHostID }) else { return [] }
        return CompanionHomeScope(hosts: store.hosts, selectedHostID: initialHostID).projects(store.projectEntries)
    }

    private var selectedEntry: CompanionProjectEntry? {
        availableEntries.first { $0.members.contains { $0.id == (entryID ?? initialProject) } }
    }

    private func selectEntry(_ id: CompanionProjectTarget) {
        let entry = availableEntries.first { $0.members.contains { $0.id == id } }
        entryID = entry?.id
        project = entry?.isLinked == true ? nil : entry?.id
        provider = ""
        model = ""
    }

    private var machinePicker: some View {
        Picker("Machine", selection: $project) {
            Text("Choose a machine").tag(Optional<CompanionProjectTarget>.none)
            ForEach(selectedEntry?.members ?? []) { member in
                Text((selectedEntry?.label(for: member) ?? member.host.name) + (member.host.connection.canOperate ? "" : " · Offline"))
                    .tag(Optional(member.id))
                    .disabled(!member.host.connection.canOperate || !member.host.canSpawn)
            }
        }
        .accessibilityIdentifier("spawn-machine-picker")
    }

    private func chip(systemImage: String, text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
            Text(text).lineLimit(1)
            Image(systemName: "chevron.down").font(.caption2.weight(.bold))
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(Color(palette.label))
        .padding(.horizontal, 12).frame(minHeight: 36)
        .background(Color(palette.fill), in: Capsule())
    }

    private var startButton: some View {
        Button {
            guard let project else { return }
            Task { if await store.spawn(project: project, prompt: prompt, provider: nonempty(provider), model: nonempty(model),
                contractVersion: supportsQuickSpawnV2 ? 2 : nil, access: supportsQuickSpawnV2 ? quickAccess : nil,
                parentAgentID: supportsQuickSpawnV2 ? quickParentID : nil) { dismiss() } }
        } label: {
            Group {
                if store.spawnInProgress { ProgressView().accessibilityLabel("Starting agent") }
                else { Text("Start agent") }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent).companionProminentLabel().controlSize(.large)
        .disabled(invalidQuickSelection || store.spawnInProgress || store.uncertainSpawnRequest != nil || selectedHost?.connection.canOperate != true || selectedHost?.canSpawn != true || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .keyboardShortcut(.return, modifiers: .command)
    }

    private func uncertain(_ request: CompanionSpawnRequest) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("We couldn't confirm the agent started", systemImage: "exclamationmark.triangle").font(.headline)
                .foregroundStyle(Color(palette.warning))
            Text("Your desktop may already have started it. Check before trying again, so you don't get two.").font(.subheadline)
            Text(request.prompt).font(.subheadline).foregroundStyle(Color(palette.secondaryLabel))
            HStack {
                Button("Check previous request") { Task { if await store.checkSpawnOutcome() { dismiss() } } }
                    .disabled(store.spawnInProgress)
                Button("View agents") { dismiss() }
                Button("I've checked the agents") { confirmReviewedSpawn = true }
            }
            .buttonStyle(.bordered).buttonBorderShape(.capsule).font(.subheadline)
        }
        .padding(16)
        .background(Color(palette.card), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: Durable

    /// The New agent page's fields, from the project's create options.
    struct DurableForm {
        var managedOn = false
        var managedSelection: CompanionManagedSelection?
        var managedOrchestratorOverride: String?
        var managedModelOverride: String?
        var managedContextOverride: CompanionSettingsChange.Clearable?
        var options: CompanionCreateOptions?
        var loading = false
        var error: String?
        var name = ""
        var color = "indigo"
        var orchestrator = ""
        var model = "default"
        var useWorktree = true
        var mcpIDs: Set<String> = []
        var access: CompanionPermissionLevel?
        /// Off leaves it to the default, so only on is sent.
        var orchestrate = false

        mutating func reset(to options: CompanionCreateOptions, supportsManaged: Bool = false) {
            self.options = options
            managedOn = supportsManaged && options.managed?.defaultOn == true
            managedSelection = nil
            managedOrchestratorOverride = nil
            managedModelOverride = nil
            managedContextOverride = nil
            name = options.suggestedName.isEmpty ? CompanionAgentName.random() : options.suggestedName
            color = options.defaultColor
            orchestrator = options.defaultOrchestrator ?? options.options.orchestrators.first?.id ?? ""
            model = options.defaultModel
            useWorktree = options.isGitRepo && options.defaultUseWorktree
            mcpIDs = Set(options.mcpDefaults)
            access = nil
            orchestrate = false
        }
        mutating func selectTemplate(_ selection: CompanionManagedSelection?) {
            managedSelection = selection
            guard let options else { return }
            let template: CompanionManagedTemplate?
            if case .template(let id)? = selection { template = options.managed?.templates.first { $0.id == id } }
            else { template = nil }
            // Explicit runtime choices win; otherwise the template fills them, then desktop defaults.
            orchestrator = managedOrchestratorOverride ?? template?.orchestrator ?? options.defaultOrchestrator ?? options.options.orchestrators.first?.id ?? ""
            model = managedModelOverride ?? template?.model ?? options.defaultModel
        }
        var contextOptions: CompanionContextWindow? {
            options?.options.orchestrator(orchestrator)?.models.first { $0.id == model }?.contextWindow
        }
        var contextValue: String? {
            if let managedContextOverride {
                if case .set(let value) = managedContextOverride { return value }
                return nil
            }
            guard case .template(let id)? = managedSelection else { return nil }
            return options?.managed?.templates.first { $0.id == id }?.contextWindow
        }
        var contextChange: CompanionSettingsChange.Clearable? {
            guard contextOptions?.configurable == true else { return nil }
            return managedContextOverride ?? contextValue.map(CompanionSettingsChange.Clearable.set)
        }
        var invalidContext: Bool {
            contextOptions?.configurable == true && contextValue.map { value in
                contextOptions?.choices.contains { $0.id == value } != true
            } == true
        }
        var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
        /// Managed setup and worktrees use the name for a folder, so it's checked as the desktop does.
        var nameProblem: String? {
            if trimmedName.isEmpty { return "Enter a name for the agent." }
            return managedOn || useWorktree ? CompanionAgentName.problem(trimmedName) : nil
        }
    }

    private var supportsDurable: Bool {
        selectedHost?.canCreateDurable ?? (selectedEntry?.members.contains { $0.host.canCreateDurable } == true)
    }
    private var effectiveKind: Kind { supportsDurable ? kind : .quick }
    /// The project to read create options for, while the durable form is offered.
    private var durableProject: CompanionProjectTarget? { supportsDurable ? project : nil }

    private struct OptionsReadID: Equatable {
        let project: CompanionProjectTarget?
        let retry: Int
    }

    private func loadOptions(for project: CompanionProjectTarget?) async {
        guard !Task.isCancelled, durableProject == project else { return }
        guard let project else { durable = DurableForm(); return }
        let hadManagedIntent = durable.managedOn
        durable.loading = true
        durable.options = nil
        durable.error = nil
        defer {
            if !Task.isCancelled, durableProject == project { durable.loading = false }
        }
        do {
            let options = try await store.createOptions(for: project)
            guard !Task.isCancelled, durableProject == project else { return }
            durable.reset(to: options, supportsManaged: selectedHost?.canCreateManaged == true)
            if hadManagedIntent && !offersManaged { durable.managedOn = true }
        } catch {
            guard !Task.isCancelled, durableProject == project else { return }
            durable.options = nil
            durable.error = error.localizedDescription
        }
    }

    private func retryOptions() {
        optionsRetry += 1
    }

    private var durableForm: some View {
        Form {
            Section { kindPicker }
            if durable.options == nil {
                Section {
                    projectMenu
                    if selectedEntry?.isLinked == true { machinePicker }
                }
            }
            // Problems show at the top, next to Create in the toolbar, rather than below a long form.
            if showsManagedUnavailable || (selectedHost.map { !$0.connection.canOperate } ?? false) || store.createError != nil || store.uncertainCreateRequest != nil {
                Section {
                    if showsManagedUnavailable {
                        Label(managedUnavailableMessage, systemImage: "exclamationmark.triangle")
                            .font(.subheadline).foregroundStyle(Color(palette.warning))
                            .accessibilityIdentifier("new-agent-managed-unavailable")
                    }
                    if let host = selectedHost, !host.connection.canOperate {
                        Label("\(host.connection.sentence(hostName: host.name)). Retry before creating an agent.", systemImage: "wifi.exclamationmark")
                            .font(.subheadline).foregroundStyle(Color(palette.warning))
                    }
                    if let error = store.createError {
                        Label(error, systemImage: "exclamationmark.circle").font(.subheadline).foregroundStyle(Color(palette.error))
                            .accessibilityIdentifier("new-agent-error")
                    }
                    if store.uncertainCreateRequest != nil { uncertainCreate }
                }
            }
            if let options = durable.options {
                durableFields(options)
            } else if let error = durable.error {
                Section {
                    Label(error, systemImage: "exclamationmark.circle").foregroundStyle(Color(palette.error))
                    Button("Try again", action: retryOptions)
                }
            } else {
                Section { ProgressView("Loading the desktop's options…").frame(maxWidth: .infinity) }
            }
            Section {
                EmptyView()
            } footer: {
                Text("There's no mission for a durable agent. Once it's created, wake it with a message.")
            }
        }
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    /// All menus use the same label/value row, including long model catalogs.
    private func pickerRow(_ label: String, value: String) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    Text(label).foregroundStyle(Color(palette.label))
                    HStack {
                        Spacer(minLength: 0)
                        pickerValue(value)
                    }
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(label).foregroundStyle(Color(palette.label)).fixedSize()
                    Spacer(minLength: 12)
                    pickerValue(value)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func pickerValue(_ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(value).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
            Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold))
                .accessibilityHidden(true)
        }
        .foregroundStyle(Color(palette.tint))
    }

    private func choiceMenu<Value: Hashable, Choices: View>(_ label: String, value: String, selection: Binding<Value>,
                                                           @ViewBuilder choices: () -> Choices) -> some View {
        Menu { Picker(label, selection: selection) { choices() } } label: { pickerRow(label, value: value) }
            .buttonStyle(.plain)
            .accessibilityLabel("\(label), \(value)")
    }

    @ViewBuilder private func durableFields(_ options: CompanionCreateOptions) -> some View {
        Section {
            projectMenu
            if selectedEntry?.isLinked == true { machinePicker }
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Name")
                    nameInput
                }
            } else {
                HStack(spacing: 10) {
                    Text("Name")
                    nameInput
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text("Color")
                    Spacer(minLength: 12)
                    CompanionColorSwatches(colors: options.options.colors, selection: $durable.color)
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 12) {
                    Text("Color")
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), alignment: .leading, spacing: 10) {
                        ForEach(options.options.colors) { color in
                            CompanionColorSwatches(colors: [color], selection: $durable.color)
                        }
                    }
                }
            }
        } footer: {
            if let problem = durable.nameProblem {
                Text(problem).foregroundStyle(Color(palette.error)).accessibilityIdentifier("new-agent-name-error")
            }
        }
        Section {
            if offersManaged {
                Toggle("Clubhouse managed", isOn: $durable.managedOn)
                    .accessibilityIdentifier("new-agent-managed")
                    .onChange(of: durable.managedOn) { _, enabled in
                        if enabled { durable.selectTemplate(durable.managedSelection) }
                    }
            }
            choiceMenu("Runs on", value: options.options.orchestrator(durable.orchestrator)?.displayName ?? durable.orchestrator,
                       selection: Binding(get: { durable.orchestrator }, set: { id in
                           durable.orchestrator = id
                           if isManaged {
                               durable.managedOrchestratorOverride = id
                               durable.model = "default"
                               durable.managedModelOverride = "default"
                           }
                       })) {
                ForEach(options.options.orchestrators) { option in
                    Text(option.badge.map { "\(option.displayName) · \($0)" } ?? option.displayName).tag(option.id)
                }
            }
            .accessibilityIdentifier("new-agent-orchestrator")
            .onChange(of: durable.orchestrator) { _, id in
                if !isManaged && !options.options.models(for: id).contains(where: { $0.id == durable.model }) { durable.model = "default" }
                if let access = durable.access, !options.accessChoices(for: id).contains(where: { $0.id == access }) {
                    durable.access = nil
                }
            }
            let models = options.options.models(for: durable.orchestrator, keeping: durable.model)
            choiceMenu("Model", value: models.first { $0.id == durable.model }?.label ?? durable.model, selection: Binding(get: { durable.model }, set: { model in
                durable.model = model
                if isManaged { durable.managedModelOverride = model }
            })) {
                ForEach(models) { Text($0.label).tag($0.id) }
            }
            .accessibilityIdentifier("new-agent-model")
            if isManaged, selectedHost?.canSetContextWindow == true, let context = durable.contextOptions {
                if context.configurable {
                    choiceMenu("Context", value: context.choices.first { $0.id == durable.contextValue }?.label
                               ?? durable.contextValue.map { "\($0) (not available)" } ?? context.displayDefaultLabel,
                               selection: Binding(get: { durable.contextValue }, set: { value in
                                   durable.managedContextOverride = value.map(CompanionSettingsChange.Clearable.set) ?? .clear
                               })) {
                        Text(context.displayDefaultLabel).tag(Optional<String>.none)
                        ForEach(context.choices) { Text($0.label).tag(Optional($0.id)) }
                    }
                    .accessibilityIdentifier("new-agent-context")
                } else {
                    LabeledContent("Context", value: context.availabilityReason ?? "Unavailable for this model")
                }
            }
        } footer: {
            if let warning = options.options.orchestrator(durable.orchestrator)?.warning {
                Text(warning).foregroundStyle(Color(palette.warning))
            }
        }
        if isManaged {
            managedTemplates(options)
        } else {
            Section {
                accessPicker(options)
                if options.isGitRepo || offersOrchestration || !options.mcpCatalog.isEmpty {
                    NavigationLink {
                        workspaceAndTools(options)
                    } label: {
                        LabeledContent("Workspace and tools", value: workspaceSummary(options))
                    }
                    .accessibilityIdentifier("new-agent-workspace-tools")
                }
            } footer: {
                if selectedHost?.canSetAccess == true, options.options.orchestrator(durable.orchestrator)?.permissions == true {
                    let selected = durable.access ?? options.defaultAccess
                    if let choice = options.options.accessLevels.first(where: { $0.id == selected }) { Text(choice.description) }
                }
            }
        }
    }

    private var nameInput: some View {
        HStack(spacing: 10) {
            TextField("Name", text: $durable.name)
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .accessibilityIdentifier("new-agent-name")
            Button("Randomize name", systemImage: "shuffle") { durable.name = CompanionAgentName.random() }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                .accessibilityIdentifier("new-agent-randomize")
        }
    }

    @ViewBuilder private func accessPicker(_ options: CompanionCreateOptions) -> some View {
        if selectedHost?.canSetAccess == true {
            if options.options.orchestrator(durable.orchestrator)?.permissions == true {
                let current = durable.access ?? options.defaultAccess
                choiceMenu("Access", value: current.map { level in
                    options.options.accessLevels.first { $0.id == level }?.label ?? level.label
                } ?? "Desktop default", selection: Binding(get: { durable.access ?? options.defaultAccess }, set: { level in
                    let current = durable.access ?? options.defaultAccess ?? .ask
                    if let level, level.needsConfirmation(from: current) {
                        pendingAccess = level
                        confirmAccess = true
                    } else { durable.access = level }
                })) {
                    if !options.accessChoices(for: durable.orchestrator).contains(where: { $0.id == current }) {
                        Text(current.map { "\($0.label) (not available for this CLI)" } ?? "Desktop default")
                            .tag(current).disabled(true)
                    }
                    ForEach(options.accessChoices(for: durable.orchestrator)) { choice in
                        Text(choice.label).tag(Optional(choice.id))
                    }
                }
                .accessibilityIdentifier("new-agent-access")
            } else {
                LabeledContent("Access", value: "Set by the CLI").accessibilityIdentifier("new-agent-access")
            }
        } else {
            LabeledContent("Access", value: "Desktop default").accessibilityIdentifier("new-agent-access")
        }
    }

    private func workspaceSummary(_ options: CompanionCreateOptions) -> String {
        let workspace = options.isGitRepo && durable.useWorktree ? "Worktree" : "Project folder"
        let count = durable.mcpIDs.count
        return options.mcpCatalog.isEmpty ? workspace : "\(workspace) · \(count) MCP\(count == 1 ? "" : "s")"
    }

    private func workspaceAndTools(_ options: CompanionCreateOptions) -> some View {
        Form {
            if options.isGitRepo {
                Section {
                    Toggle("Own worktree and branch", isOn: $durable.useWorktree)
                        .accessibilityIdentifier("new-agent-worktree")
                } footer: {
                    Text(durable.useWorktree
                         ? "Branch \(durable.trimmedName)/standby from the current branch, checked out in .clubhouse/agents/\(durable.trimmedName)."
                         : "Works in the project folder, on whatever branch is checked out there.")
                }
            }
            if offersOrchestration {
                Section {
                    Toggle("Can start helpers", isOn: $durable.orchestrate)
                        .accessibilityIdentifier("new-agent-orchestrate")
                } footer: {
                    Text("Gives the agent tools to start, message and dispose of helper agents. Change how in its settings.")
                }
            }
            if !options.mcpCatalog.isEmpty {
                Section("MCP servers") {
                    ForEach(options.mcpCatalog) { server in
                        Toggle(isOn: Binding(get: { durable.mcpIDs.contains(server.id) },
                                             set: { if $0 { durable.mcpIDs.insert(server.id) } else { durable.mcpIDs.remove(server.id) } })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(server.name)
                                if let description = server.description { Text(description).font(.caption).foregroundStyle(Color(palette.secondaryLabel)) }
                            }
                        }
                        .accessibilityIdentifier("new-agent-mcp-\(server.id)")
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .companionBackground()
        .tint(Color(palette.tint))
        .navigationTitle("Workspace and tools")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var offersManaged: Bool { selectedHost?.canCreateManaged == true && durable.options?.managed != nil }
    private var isManaged: Bool { offersManaged && durable.managedOn }
    // Preserve the open form's intent if a desktop withdraws support; a fresh old-host form is plain.
    private var managedUnavailable: Bool { durable.managedOn && !offersManaged }
    private var showsManagedUnavailable: Bool { managedUnavailable && !durable.loading && durable.options != nil }
    private var managedUnavailableMessage: String {
        "This desktop no longer offers templates. Close and reopen New agent to create a plain agent."
    }

    @ViewBuilder private func managedTemplates(_ options: CompanionCreateOptions) -> some View {
        Section {
            templateRow(selection: .blank, name: "Blank", description: "Identity and Clubhouse tools only. Add parts later on the desktop.")
        } header: {
            Text("Template")
        } footer: {
            if durable.managedSelection == nil { Text("Choose Blank or a template to continue.") }
        }
        if let managed = options.managed {
            if !managed.builtinTemplates.isEmpty {
                Section("Built-in") {
                    ForEach(managed.builtinTemplates) { template in
                        templateRow(selection: .template(template.id), name: template.name, description: template.description)
                    }
                }
            }
            if !managed.userTemplates.isEmpty {
                Section("Your templates") {
                    ForEach(managed.userTemplates) { template in
                        templateRow(selection: .template(template.id), name: template.name, description: template.description)
                    }
                }
            }
        }
    }

    private func templateRow(selection: CompanionManagedSelection, name: String, description: String) -> some View {
        Button { durable.selectTemplate(selection) } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).foregroundStyle(Color(palette.label))
                    Text(description).font(.subheadline).foregroundStyle(Color(palette.secondaryLabel))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if durable.managedSelection == selection {
                    Image(systemName: "checkmark").foregroundStyle(Color(palette.tint)).accessibilityHidden(true)
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(durable.managedSelection == selection ? [.isSelected] : [])
        .accessibilityIdentifier({
            switch selection { case .blank: "new-agent-template-blank"; case .template(let id): "new-agent-template-\(id)" }
        }())
    }

    private var createDisabled: Bool {
        managedUnavailable || store.createInProgress || store.uncertainCreateRequest != nil || selectedHost?.connection.canOperate != true
            || durable.options == nil || durable.nameProblem != nil || (isManaged && durable.managedSelection == nil)
            || (isManaged && selectedHost?.canSetContextWindow == true && durable.invalidContext)
    }

    private var createAccessibilityHint: String {
        showsManagedUnavailable ? managedUnavailableMessage : (isManaged && durable.managedSelection == nil ? "Choose Blank or a template to enable Create." : "")
    }

    private func createDurableAgent() {
        guard !createDisabled, !managedUnavailable, let project, let options = durable.options,
              !isManaged || durable.managedSelection != nil else { return }
        let request = CompanionCreateRequest(
            project: project, name: durable.trimmedName, color: durable.color,
            orchestrator: isManaged ? durable.managedOrchestratorOverride : nonempty(durable.orchestrator),
            model: isManaged ? durable.managedModelOverride : (durable.model == "default" ? nil : durable.model),
            access: !isManaged && selectedHost?.canSetAccess == true && options.options.orchestrator(durable.orchestrator)?.permissions == true ? durable.access : nil,
            useWorktree: !isManaged && options.isGitRepo ? durable.useWorktree : nil,
            mcpIDs: isManaged || options.mcpCatalog.isEmpty ? nil : options.mcpCatalog.map(\.id).filter(durable.mcpIDs.contains),
            orchestrate: !isManaged && offersOrchestration && durable.orchestrate ? true : nil,
            managedSelection: isManaged ? durable.managedSelection : nil,
            contextWindow: isManaged && selectedHost?.canSetContextWindow == true ? durable.contextChange : nil,
            contextWindowChoice: durable.contextOptions?.choices.first { $0.id == durable.contextValue },
            clientCommandID: UUID().uuidString)
        Task { if await store.create(request) { dismiss() } }
    }

    private var createButton: some View {
        Button(action: createDurableAgent) {
            if store.createInProgress { ProgressView().accessibilityLabel("Creating agent") }
            else { Text("Create") }
        }
        .buttonStyle(.glassProminent).companionProminentLabel()
        .disabled(createDisabled)
        .opacity(managedUnavailable || (isManaged && durable.managedSelection == nil) ? 0.45 : 1)
        .keyboardShortcut(.return, modifiers: .command)
        .accessibilityHint(createAccessibilityHint)
        .accessibilityIdentifier("new-agent-create")
    }

    private var uncertainCreate: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("We couldn't confirm the agent was created", systemImage: "exclamationmark.triangle").font(.headline)
                .foregroundStyle(Color(palette.warning))
            Text("Your desktop may already have it. Check before trying again, so you don't get two.").font(.subheadline)
            HStack {
                Button("Check again") { Task { if await store.checkCreateOutcome() { dismiss() } } }
                    .disabled(store.createInProgress)
                Button("I've checked the agents") { confirmReviewedCreate = true }
            }
            .buttonStyle(.bordered).buttonBorderShape(.capsule).font(.subheadline)
        }
    }

    /// The desktop takes an orchestration policy (`orchestration` v1).
    private var offersOrchestration: Bool { selectedHost?.canOrchestrate == true }
    private var selectedHost: CompanionHost? { store.hosts.first { $0.id == project?.hostID } }
    private var selectedProjectName: String {
        selectedEntry?.project.name ?? "Choose a project"
    }
    private var optionsLabel: String {
        let providerName = selectedHost?.providers.first { $0.id == provider }?.name ?? nonempty(provider)
        let parts = [providerName, nonempty(model)].compactMap { $0 }
        return parts.isEmpty ? "Default model" : parts.joined(separator: " · ")
    }
    private func nonempty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
