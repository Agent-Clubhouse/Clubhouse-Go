import SwiftUI
import ClubhouseTransport

/// One project scope, with shared desktop chips, one action row, and one quiet disclosure.
struct CompanionProjectPage: View {
    @Bindable var store: CompanionStore
    var preferences: CompanionPreferences
    let project: CompanionProjectTarget
    var onNewAgent: (CompanionProjectTarget) -> Void
    @State private var hold: [CompanionTarget]?
    @State private var desktop: CompanionDesktopSelection
    @State private var showingInfo = false
    @State private var actions = CompanionProjectActionFlow()
    @State private var finishedActionError: String?
    @Environment(\.companionPalette) private var palette
    @Environment(\.companionTerminal) private var terminal
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(store: CompanionStore, preferences: CompanionPreferences, project: CompanionProjectTarget,
         initialDesktopSelection: CompanionDesktopSelection = .all,
         onNewAgent: @escaping (CompanionProjectTarget) -> Void) {
        self.store = store
        self.preferences = preferences
        self.project = project
        self.onNewAgent = onNewAgent
        _desktop = State(initialValue: initialDesktopSelection)
    }

    var body: some View {
        let entry = store.projectEntry(containing: project)
        Group {
            if let entry { content(entry) }
            else {
                ContentUnavailableView("Project unavailable", systemImage: "folder",
                                       description: Text("This project is no longer in the computer catalog."))
            }
        }
        .navigationTitle(entry?.project.name ?? "Project")
        .toolbar {
            if let entry {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        CompanionProjectMenuItems(store: store, entry: entry,
                                                  canWake: scopedMembers(entry).contains { CompanionProjectMachineAction.wake.isAvailable($0, store: store, terminal: terminal) },
                                                  onWake: { begin(.wake, entry: entry) }, onInfo: { showingInfo = true })
                        if entry.isLinked {
                            if store.linkedProjectState(entry) != nil {
                                CompanionLinkedProjectStateMenuItems(store: store, entry: entry, isIdle: linkedIsIdle(entry))
                            } else {
                                // Until a computer sends the group's shared state, each copy has its own actions.
                                ForEach(entry.members) { member in
                                    Menu(entry.label(for: member)) {
                                        CompanionSingleProjectStateMenuItems(store: store,
                                            entry: .init(host: member.host, project: member.project), legacyLinkID: entry.linkID)
                                    }
                                }
                            }
                        }
                    } label: { Label("Project options", systemImage: "ellipsis") }
                    .companionToolbarSecondary()
                    .accessibilityIdentifier("project-page-options")
                }
            }
        }
        .sheet(isPresented: $showingInfo) { CompanionProjectInfoSheet(store: store, project: project) }
        .modifier(CompanionProjectActionSheets(store: store, flow: $actions, screen: .project))
        .onChange(of: desktop) { _, _ in hold = nil }
        .companionTelemetryScreen(.project)
    }

    private func linkedIsIdle(_ entry: CompanionProjectEntry) -> Bool {
        // Use Home's full-group idle policy even when this page filters to one desktop.
        CompanionHomeLayout.isIdle(entry, shared: store.sharedProjectState)
    }

    private func scopedMembers(_ entry: CompanionProjectEntry) -> [CompanionProjectMember] {
        entry.members.filter { desktop.hostID == nil || $0.host.id == desktop.hostID }
    }

    private func content(_ entry: CompanionProjectEntry) -> some View {
        let members = scopedMembers(entry)
        // Retained exited runs are historical, and are rendered once in the shared quiet fold.
        let agents = members.filter(\.host.showsCurrentWork).flatMap(\.project.agents)
            .filter { !CompanionFinishedRuns.hasFinished($0) }
        let tree = CompanionAgentTree.build(agents, sort: preferences.projectSort, held: hold, lastActivity: store.lastActivity(of:))
        let sections = CompanionProjectAgentSections(tree: tree)
        let parentLines = CompanionAgentTree.parentLines(hosts: store.hosts)
        // Newest first, ties in member order. Typed steps: as one chain this took over a second to type-check.
        typealias Numbered = (offset: Int, element: CompanionFinishedRun)
        let finished: [CompanionFinishedRun] = members.flatMap { member -> [CompanionFinishedRun] in store.finished(in: member.id) }
        let numbered: [Numbered] = Array(finished.enumerated())
        let ordered: [Numbered] = numbered.sorted { (first: Numbered, second: Numbered) -> Bool in
            if first.element.completedAt == second.element.completedAt { return first.offset < second.offset }
            return first.element.completedAt > second.element.completedAt
        }
        let runs: [CompanionFinishedRun] = ordered.map { (run: Numbered) -> CompanionFinishedRun in run.element }
        return List {
            Section {
                actionRow(entry)
                // Keep the scope owner mounted even when its visible chips disappear. It must
                // reconcile a removed selection before this page filters the remaining agents.
                CompanionDesktopChips(members: entry.members, selection: $desktop)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }
            if !sections.needsYou.isEmpty {
                Section {
                    CompanionAgentTreeRows(tree: tree, rows: sections.needsYou, preferences: preferences, parentLines: parentLines)
                } header: { Text("Needs you") }
            }
            Section {
                CompanionAgentTreeRows(tree: tree, rows: sections.agents, preferences: preferences, parentLines: parentLines)
                CompanionAgentTreeQuietFold(projectID: "\(entry.id.hostID)-\(entry.id.projectID)", tree: tree,
                                           preferences: preferences, parentLines: parentLines, finishedRuns: runs,
                                           onDismissFinished: dismissFinished,
                                           onClearFinished: { clearFinished(members.filter { !store.finished(in: $0.id).isEmpty }.map(\.id)) },
                                           canOpenFinished: { store.agent(for: $0) != nil })
                if tree.all.isEmpty && runs.isEmpty && members.contains(where: { $0.host.connection.canOperate && $0.host.hasLoadedCatalog }) {
                    Text("No agents yet").foregroundStyle(Color(palette.secondaryLabel))
                        .listRowBackground(CompanionCardBackground())
                }
                ForEach(members.filter { !$0.host.showsCurrentWork }) { member in
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(entry.label(for: member)) · \(projectMachineDetail(member.host))")
                        Button {
                            AnnexTelemetry.shared.recordAction(screen: .project, control: .retry)
                            Task { await store.reconnect(hostID: member.host.id) }
                        } label: {
                            Text("Retry").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        }
                        .accessibilityLabel("Retry connection to \(entry.label(for: member))")
                    }
                    .listRowBackground(CompanionCardBackground())
                    .accessibilityIdentifier("project-offline-\(member.host.id)-\(member.project.id)")
                }
            } header: {
                Text(members.contains(where: \.host.isFreshening) ? "Agents · \(CompanionHomeSummary.fresheningLabel)" : "Agents")
            } footer: {
                if let error = finishedActionError ?? store.notices[.finished] {
                    CompanionNoticeLabel(error, style: .warning).accessibilityIdentifier("finished-error")
                }
                CompanionNoticeLabel.at(.projectState, in: store, style: .warning)
            }
        }
        .companionListStyle()
        .companionAgentRows(store: store, impliedHostID: desktop.hostID ?? (entry.isLinked ? nil : entry.host.id))
        .onScrollPhaseChange { _, phase in
            if phase == .idle { hold = nil }
            else if hold == nil { hold = agents.map(\.id) }
        }
    }

    private func actionRow(_ entry: CompanionProjectEntry) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 10) { actionButtons(entry) }
            } else { HStack(spacing: 10) { actionButtons(entry) } }
        }
        .buttonBorderShape(.capsule).controlSize(.large)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
    }

    @ViewBuilder private func actionButtons(_ entry: CompanionProjectEntry) -> some View {
        let members = scopedMembers(entry)
        Button {
            AnnexTelemetry.shared.recordAction(screen: .project, control: .newAgent)
            onNewAgent(entry.isLinked ? entry.id : members.first?.id ?? entry.id)
        } label: {
            Label("New agent", systemImage: "plus").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent).companionProminentLabel()
        .disabled(!members.contains { $0.host.connection.canOperate && $0.host.canControl })
        .accessibilityIdentifier("project-new-agent")
        if members.contains(where: { terminal?.availability(.project($0.id)).isShown == true }) {
            Button {
                AnnexTelemetry.shared.recordAction(screen: .project, control: .openProjectTerminal)
                begin(.terminal, entry: entry)
            } label: {
                Label("Terminal", systemImage: "terminal").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!members.contains { CompanionProjectMachineAction.terminal.isAvailable($0, store: store, terminal: terminal) })
            .accessibilityIdentifier("project-terminal")
        }
    }

    private func begin(_ action: CompanionProjectMachineAction, entry: CompanionProjectEntry) {
        actions.begin(action, entry: entry, selection: desktop, store: store, terminal: terminal)
    }

    private func dismissFinished(_ run: CompanionFinishedRun) {
        finishedActionError = nil
        Task {
            await store.dismissFinished(run.target)
            finishedActionError = store.notices[.finished]
        }
    }

    private func clearFinished(_ projects: [CompanionProjectTarget]) {
        finishedActionError = nil
        Task {
            var firstError: String?
            for project in projects {
                await store.clearFinished(in: project)
                if firstError == nil { firstError = store.notices[.finished] }
            }
            finishedActionError = firstError
        }
    }
}

/// Shared Wake/Info and single-project actions for the Project toolbar and Home long-press menu.
/// Both owners use CompanionLinkedProjectStateMenuItems for authoritative linked group changes.
struct CompanionProjectMenuItems: View {
    @Bindable var store: CompanionStore
    let entry: CompanionProjectEntry
    var canWake: Bool
    var capturedDisplay: CompanionProjectMenuDisplay? = nil
    var onWake: () -> Void
    var onInfo: () -> Void

    @Environment(\.companionTelemetryScreen) private var screen

    #if DEBUG
    @Environment(\.companionHomeBuildCounting) private var countsHomeBuilds
    #endif

    var body: some View {
        #if DEBUG
        let _ = CompanionHomeBuildProbe.count(.projectMenu, when: countsHomeBuilds)
        #endif
        Button("Wake with a message", systemImage: "sun.max") {
            CompanionUIActions.record(.wakeAgent, on: screen)
            onWake()
        }
            .disabled(!canWake).accessibilityIdentifier("project-wake")
        if !entry.isLinked { CompanionSingleProjectStateMenuItems(store: store, entry: entry, capturedDisplay: capturedDisplay) }
        Button("Project info", systemImage: "info.circle") {
            CompanionUIActions.record(.openProjectInfo, on: screen)
            onInfo()
        }
    }
}

/// The same authoritative linked-state actions in Home and the Project toolbar.
/// Entry must be the full catalog group, including when the visible page is desktop-scoped.
struct CompanionLinkedProjectStateMenuItems: View {
    @Bindable var store: CompanionStore
    let entry: CompanionProjectEntry
    let isIdle: Bool
    var capturedDisplay: CompanionProjectMenuDisplay? = nil

    func setPinned(_ pinned: Bool) async {
        guard let current = store.resolveProjectActionEntry(containing: entry.id, expectedLinkID: entry.linkID),
              store.canChangeLinkedProjectState(current) else { return }
        await store.setLinkedProject(current, pinned: pinned)
    }

    func setInactive(_ inactive: Bool) async {
        guard let current = store.resolveProjectActionEntry(containing: entry.id, expectedLinkID: entry.linkID),
              store.canChangeLinkedProjectState(current) else { return }
        await store.setLinkedProject(current, inactive: inactive)
    }

    #if DEBUG
    @Environment(\.companionHomeBuildCounting) private var countsHomeBuilds
    #endif

    var body: some View {
        #if DEBUG
        let _ = CompanionHomeBuildProbe.count(.projectMenu, when: countsHomeBuilds)
        #endif
        let state = if let capturedDisplay { capturedDisplay.state } else { store.linkedProjectState(entry) }
        if let shared = state {
            Button(shared.pinned ? "Unpin project" : "Pin project", systemImage: shared.pinned ? "pin.slash" : "pin") {
                Task { await setPinned(!shared.pinned) }
            }
            .disabled(!(capturedDisplay?.canChange ?? store.canChangeLinkedProjectState(entry)))
            if isIdle || shared.inactive {
                Button("Mark active", systemImage: "sun.max") {
                    Task { await setInactive(false) }
                }
                .disabled(!(capturedDisplay?.canChange ?? store.canChangeLinkedProjectState(entry)))
            } else if !shared.pinned {
                Button("Mark inactive", systemImage: "moon.zzz") {
                    Task { await setInactive(true) }
                }
                .disabled(!(capturedDisplay?.canChange ?? store.canChangeLinkedProjectState(entry)))
            }
            let hint = if let capturedDisplay { capturedDisplay.connectionHint } else { store.linkedProjectStateConnectionHint(entry) }
            if let hint { Text(hint) }
        }
    }
}

struct CompanionSingleProjectStateMenuItems: View {
    @Bindable var store: CompanionStore
    let entry: CompanionProjectEntry
    var legacyLinkID: String? = nil
    var capturedDisplay: CompanionProjectMenuDisplay? = nil

    @Environment(\.companionTelemetryScreen) private var screen

    #if DEBUG
    @Environment(\.companionHomeBuildCounting) private var countsHomeBuilds
    #endif

    var body: some View {
        #if DEBUG
        let _ = CompanionHomeBuildProbe.count(.projectMenu, when: countsHomeBuilds)
        #endif
        let state = if let capturedDisplay { capturedDisplay.state } else { store.sharedProjectState(entry.id) }
        let pinned = state?.pinned == true
        // A captured menu keeps its captured state; the agents are the entry's own.
        let idle = CompanionHomeLayout.isIdle(entry) { _ in state }
        Group {
            Button(pinned ? "Unpin from Home" : "Pin to top of Home", systemImage: pinned ? "pin.slash" : "pin") {
                CompanionUIActions.record(pinned ? .unpinProject : .pinProject, on: screen)
                change { await store.setProject(entry.id, pinned: !pinned) }
            }
            if idle || state?.inactive == true {
                Button("Mark active", systemImage: "sun.max") {
                    CompanionUIActions.record(.markProjectActive, on: screen)
                    change { await store.setProject(entry.id, inactive: false) }
                }
            } else if !pinned {
                Button("Mark inactive", systemImage: "moon.zzz") {
                    CompanionUIActions.record(.markProjectInactive, on: screen)
                    change { await store.setProject(entry.id, inactive: true) }
                }
            }
        }
        .disabled(state == nil || !entry.host.connection.canOperate
            || capturedDisplay == nil && store.pendingProjectStates[entry.id] != nil)
    }

    func change(_ send: @escaping () async -> Void) {
        guard let current = store.resolveProjectActionEntry(containing: entry.id,
            expectedLinkID: legacyLinkID ?? entry.linkID) else { return }
        if current.isLinked {
            // Only the explicitly rendered old-host group may use per-copy state. Recheck
            // authority and identity at the action, so a stale menu cannot bypass migration.
            guard let legacyLinkID, current.linkID == legacyLinkID,
                  store.linkedProjectState(current) == nil else { return }
        }
        Task { await send() }
    }
}

enum CompanionProjectMachineAction: String, Identifiable {
    case terminal, wake
    var id: Self { self }
    var title: String { self == .terminal ? "Terminal" : "Wake with a message" }

    func isAvailable(_ member: CompanionProjectMember, store: CompanionStore, terminal: CompanionTerminalAction?) -> Bool {
        guard member.host.connection.canOperate else { return false }
        switch self {
        case .terminal: return terminal?.availability(.project(member.id)).isAvailable == true
        case .wake: return !store.sleepingAgents(in: member.id).isEmpty
        }
    }
}

/// Opens a project's terminal or its Wake sheet, asking which computer first when `selection` holds
/// more than one copy of it.
/// Home and the project page each keep one, and present it with `CompanionProjectActionSheets`.
struct CompanionProjectActionFlow {
    struct Question: Identifiable {
        let project: CompanionProjectTarget
        let selection: CompanionDesktopSelection
        let action: CompanionProjectMachineAction
        var id: CompanionProjectTarget { project }
    }
    fileprivate var question: Question?
    fileprivate var answer: (action: CompanionProjectMachineAction, project: CompanionProjectTarget)?
    fileprivate var wakingProject: CompanionProjectTarget?
    fileprivate var wake: (target: CompanionTarget, message: String, choice: CompanionWakeChoice)?

    /// `rendered` may be out of date, so the project is looked up again before anything opens.
    @MainActor mutating func begin(_ action: CompanionProjectMachineAction, entry rendered: CompanionProjectEntry,
                                   selection: CompanionDesktopSelection, store: CompanionStore, terminal: CompanionTerminalAction?) {
        guard let entry = store.resolveProjectActionEntry(containing: rendered.id, expectedLinkID: rendered.linkID, hostID: selection.hostID),
              entry.members.contains(where: { action.isAvailable($0, store: store, terminal: terminal) }) else { return }
        if entry.isLinked { question = .init(project: entry.id, selection: selection, action: action) }
        else if let target = entry.members.first?.id { perform(action, on: target, store: store, terminal: terminal) }
    }

    @MainActor fileprivate mutating func perform(_ action: CompanionProjectMachineAction, on target: CompanionProjectTarget,
                                                 store: CompanionStore, terminal: CompanionTerminalAction?) {
        guard let member = store.projectEntry(containing: target)?.members.first(where: { $0.id == target }),
              action.isAvailable(member, store: store, terminal: terminal) else { return }
        switch action {
        case .terminal: terminal?.open(.project(target))
        case .wake: wakingProject = target
        }
    }
}

/// The flow's two sheets. Each result waits until its sheet is fully dismissed: iOS loses the keyboard focus of
/// whatever opens before that.
struct CompanionProjectActionSheets: ViewModifier {
    let store: CompanionStore
    @Binding var flow: CompanionProjectActionFlow
    let screen: AnnexUIAction.Screen
    @Environment(\.companionTerminal) private var terminal

    func body(content: Content) -> some View {
        content
            .sheet(item: $flow.question) {
                guard let answer = flow.answer else { return }
                flow.answer = nil
                flow.perform(answer.action, on: answer.project, store: store, terminal: terminal)
            } content: { question in
                CompanionProjectMachineChooser(store: store, project: question.project, selection: question.selection,
                                               action: question.action, screen: screen) { target in
                    flow.answer = (question.action, target)
                    flow.question = nil
                }
            }
            .sheet(item: $flow.wakingProject) {
                guard let wake = flow.wake else { return }
                flow.wake = nil
                Task { await store.wake(wake.target, message: wake.message, choice: wake.choice) }
            } content: { project in
                CompanionWakeSheet(store: store, project: project) { flow.wake = ($0, $1, $2) }
            }
    }
}

struct CompanionProjectMachineChooser: View {
    @Bindable var store: CompanionStore
    let project: CompanionProjectTarget
    let selection: CompanionDesktopSelection
    let action: CompanionProjectMachineAction
    var screen: AnnexUIAction.Screen = .project
    var onChoose: (CompanionProjectTarget) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.companionTerminal) private var terminal
    @Environment(\.companionPalette) private var palette

    var body: some View {
        NavigationStack {
            List {
                if let entry = store.projectEntry(containing: project) {
                    Section(action.title) {
                        ForEach(entry.members.filter { selection.hostID == nil || $0.host.id == selection.hostID }) { member in
                            Button {
                                AnnexTelemetry.shared.recordAction(screen: screen, control: .selectDesktop)
                                guard let current = store.resolveProjectActionEntry(containing: member.id, expectedLinkID: entry.linkID),
                                      let fresh = current.members.first(where: { $0.id == member.id }),
                                      action.isAvailable(fresh, store: store, terminal: terminal) else { return }
                                onChoose(member.id)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.label(for: member))
                                    Text(detail(member)).font(.subheadline).foregroundStyle(Color(palette.secondaryLabel))
                                }
                            }
                            .disabled(!action.isAvailable(member, store: store, terminal: terminal))
                            .accessibilityIdentifier("project-machine-choice-\(member.host.id)-\(member.project.id)")
                            .listRowBackground(CompanionCardBackground())
                        }
                    }
                }
            }
            .companionListStyle()
            .navigationTitle("Choose a computer")
            .navigationBarTitleDisplayMode(.inline)
            .companionSheetChrome(kind: .readOnly, size: .compact, onDismiss: {
                AnnexTelemetry.shared.recordAction(screen: screen, control: .cancel)
                dismiss()
            })
        }
        .accessibilityIdentifier("project-machine-chooser")
    }

    private func detail(_ member: CompanionProjectMember) -> String {
        if !member.host.connection.canOperate { return projectMachineDetail(member.host) }
        if action == .wake, store.sleepingAgents(in: member.id).isEmpty { return "No sleeping agents" }
        if action == .terminal {
            switch terminal?.availability(.project(member.id)) {
            case .unavailable(let reason): return reason
            case .hidden, nil: return "Terminal unavailable"
            default: break
            }
        }
        return member.host.connection.label
    }
}

private func projectMachineDetail(_ host: CompanionHost) -> String {
    guard case .failed = host.connection, host.connection != .desktopTooOld else { return host.connectionLabel() }
    return "\(host.connection.label)\nCan't reach from this device"
}

/// A finished run: its mission, when it finished, and how it ended.
struct CompanionFinishedRow: View {
    let run: CompanionFinishedRun
    let now: Date
    @Environment(\.companionPalette) private var palette
    @Environment(\.dynamicTypeSize) private var textSize
    var body: some View {
        let heading = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        VStack(alignment: .leading, spacing: 2) {
            heading {
                Text(run.title).lineLimit(textSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                if !textSize.isAccessibilitySize { Spacer(minLength: 4) }
                Text(CompanionFinishedRun.ago(run.completedAt, now: now))
                    .font(.footnote).foregroundStyle(Color(palette.secondaryLabel))
            }
            Text(run.detail).font(.subheadline)
                .foregroundStyle(Color(run.failed ? palette.error : palette.secondaryLabel))
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// The desktop composer's "Wake a sleeping agent": choose one, say what it should do, and its chat opens.
struct CompanionWakeSheet: View {
    @Bindable var store: CompanionStore
    let project: CompanionProjectTarget
    /// Called with the chosen agent and the message as the sheet closes; the page wakes it once the sheet has gone.
    var onWake: (CompanionTarget, String, CompanionWakeChoice) -> Void
    @State private var selection: CompanionTarget?
    @State private var message = ""
    @State private var sessionChoice: CompanionWakeChoice?
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    private var sleeping: [CompanionAgent] { store.sleepingAgents(in: project) }
    private var chosen: CompanionAgent? { sleeping.first { $0.id == selection } }
    private var canWake: Bool {
        chosen != nil && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && store.hosts.first { $0.id == project.hostID }?.connection.canOperate == true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Agent", selection: $selection) {
                        ForEach(sleeping) { agent in Text(agent.name).tag(Optional(agent.id)) }
                    }
                    .accessibilityIdentifier("wake-agent-picker")
                }
                Section {
                    CompanionWakeSessionPicker(hasSession: chosen?.hasSession, selection: $sessionChoice)
                    TextField("What should \(chosen?.name ?? "it") do?", text: $message, axis: .vertical)
                        .lineLimit(4...10)
                        .focused($focused)
                        .accessibilityIdentifier("wake-message")
                } header: {
                    Text("First message")
                } footer: {
                    Text("It wakes and starts with this message. Its chat opens so you can follow along.")
                }
            }
            .companionBackground()
            .scrollContentBackground(.hidden)
            .navigationTitle("Wake with a message")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") {
                        AnnexTelemetry.shared.recordAction(screen: .wakeAgent, control: .cancel)
                        dismiss()
                    }.companionToolbarClose()
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Wake", systemImage: "checkmark") {
                        guard let target = selection else { return }
                        AnnexTelemetry.shared.recordAction(screen: .wakeAgent, control: .wakeAgent)
                        let choices = CompanionWakeChoice.firstMessageChoices(hasSession: chosen?.hasSession)
                        let choice = sessionChoice.flatMap { choices.contains($0) ? $0 : nil } ?? choices[0]
                        onWake(target, message, choice)
                        dismiss()
                    }
                    .labelStyle(.iconOnly).buttonStyle(.glassProminent).companionProminentLabel()
                    .disabled(!canWake)
                    .accessibilityIdentifier("wake-send")
                }
            }
            .interactiveDismissDisabled(!message.isEmpty)
            .onChange(of: selection) { _, _ in sessionChoice = nil }
            .onAppear {
                if selection == nil { selection = sleeping.first?.id }
                #if DEBUG
                CompanionWakeFocusDiagnostics.begin()
                #endif
                focused = true
                #if DEBUG
                CompanionWakeFocusDiagnostics.snapshot(.focusRequested(focused))
                #endif
            }
            #if DEBUG
            .onChange(of: focused) { _, value in
                CompanionWakeFocusDiagnostics.snapshot(.focusChanged(value))
            }
            .onDisappear { CompanionWakeFocusDiagnostics.end() }
            #endif
        }
        .presentationDetents([.medium, .large])
    }
}


/// First-message intent, using only the declared agent.start resume flag.
struct CompanionWakeSessionPicker: View {
    let hasSession: Bool?
    @Binding var selection: CompanionWakeChoice?
    @Environment(\.dynamicTypeSize) private var textSize
    private var choices: [CompanionWakeChoice] { CompanionWakeChoice.firstMessageChoices(hasSession: hasSession) }
    var body: some View {
        let selected = Binding<CompanionWakeChoice>(get: { selection.flatMap { choices.contains($0) ? $0 : nil } ?? choices[0] },
                                                     set: { selection = $0 })
        let picker = Picker("First message", selection: selected) {
            ForEach(choices) { Text($0.messageLabel).tag($0) }
        }
        Group {
            if textSize.isAccessibilitySize {
                Menu {
                    picker.pickerStyle(.inline)
                } label: {
                    Label(selected.wrappedValue.messageLabel, systemImage: "chevron.up.chevron.down")
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("First message")
                .accessibilityValue(selected.wrappedValue.messageLabel)
            } else {
                picker.pickerStyle(.segmented)
            }
        }.accessibilityIdentifier("wake-first-message-session")
    }
}
