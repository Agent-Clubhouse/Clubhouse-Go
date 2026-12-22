import SwiftUI
import ClubhouseTransport

/// Shared whole-session action. A stop acknowledgment is deliberately not presented as sleep completion.
struct CompanionSleepAction: View {
    @Bindable var store: CompanionStore
    let target: CompanionTarget
    var title = "Sleep agent"
    var confirm: () -> Void = {}
    @Environment(\.companionTelemetryScreen) private var screen

    var body: some View {
        if store.sleepRequests.contains(target) {
            Label("Sleep requested. Waiting for the computer to confirm.", systemImage: "moon")
                .accessibilityIdentifier("agent-sleep-pending")
            Button("Check sleep status", systemImage: "arrow.clockwise") {
                CompanionUIActions.record(.refreshSleepState, on: screen)
                Task { await store.refreshSleepState(target) }
            }
                .disabled(store.sleepRefreshes.contains(target) || store.hostMetadata(for: target)?.connection.canOperate != true)
                .accessibilityIdentifier("agent-sleep-refresh")
        } else if store.canSleep(target) {
            Button(title, systemImage: "moon") {
                CompanionUIActions.record(.sleepAgent, on: screen)
                confirm()
            }
                .accessibilityIdentifier("agent-sleep")
        }
    }
}

struct CompanionSleepConfirmation: ViewModifier {
    let store: CompanionStore
    let target: CompanionTarget
    @Binding var isPresented: Bool
    @Environment(\.companionTelemetryScreen) private var screen
    func body(content: Content) -> some View {
        content.confirmationDialog("Sleep \(store.agent(for: target)?.name ?? "agent")?", isPresented: $isPresented, titleVisibility: .visible) {
            Button("Sleep agent", role: .destructive) {
                CompanionUIActions.record(.confirm, on: screen)
                Task { await store.sleepAgent(target) }
            }
            Button("Cancel", role: .cancel) { CompanionUIActions.record(.cancel, on: screen) }
        } message: {
            Text("This stops the agent's session on \(store.hostMetadata(for: target)?.name ?? "the computer"). Wait for Sleeping before changing its provider. Starting again is a separate action.")
        }
    }
}

/// Non-menu surfaces own their confirmation here; a menu must present it from the enclosing screen.
struct CompanionSleepControl: View {
    let store: CompanionStore
    let target: CompanionTarget
    var title = "Sleep agent"
    @State private var confirming = false
    var body: some View {
        CompanionSleepAction(store: store, target: target, title: title) { confirming = true }
            .modifier(CompanionSleepConfirmation(store: store, target: target, isPresented: $confirming))
    }
}

/// Opens an agent's details, and a durable agent's settings, from anywhere: the chat header, or an agent row's long-press menu.
struct CompanionAgentSettingsAction: Equatable {
    let canOpen: @MainActor (CompanionTarget) -> Bool
    let open: @MainActor (CompanionTarget) -> Void
    /// Agent details, for any agent. Nil hides the menu item.
    let openDetails: (@MainActor (CompanionTarget) -> Void)?
    private let identity: CompanionActionIdentity

    init(canOpen: @escaping @MainActor (CompanionTarget) -> Bool,
         open: @escaping @MainActor (CompanionTarget) -> Void,
         openDetails: (@MainActor (CompanionTarget) -> Void)? = nil) {
        self.canOpen = canOpen
        self.open = open
        self.openDetails = openDetails
        self.identity = .instance(UUID())
    }

    init(identity: UUID,
         canOpen: @escaping @MainActor (CompanionTarget) -> Bool,
         open: @escaping @MainActor (CompanionTarget) -> Void,
         openDetails: (@MainActor (CompanionTarget) -> Void)? = nil) {
        self.canOpen = canOpen
        self.open = open
        self.openDetails = openDetails
        self.identity = .bridged(identity)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity && (lhs.openDetails == nil) == (rhs.openDetails == nil)
    }
}

private struct CompanionAgentSettingsActionKey: EnvironmentKey {
    static let defaultValue: CompanionAgentSettingsAction? = nil
}

extension EnvironmentValues {
    var companionAgentSettings: CompanionAgentSettingsAction? {
        get { self[CompanionAgentSettingsActionKey.self] }
        set { self[CompanionAgentSettingsActionKey.self] = newValue }
    }
}

/// Wakes a sleeping durable agent from an agent row's long-press menu.
struct CompanionAgentWakeAction: Equatable {
    /// The ways to wake it, or none when it isn't asleep.
    let choices: @MainActor (CompanionTarget) -> [CompanionWakeChoice]
    let wake: @MainActor (CompanionTarget, CompanionWakeChoice) -> Void
    private let identity: CompanionActionIdentity

    init(choices: @escaping @MainActor (CompanionTarget) -> [CompanionWakeChoice],
         wake: @escaping @MainActor (CompanionTarget, CompanionWakeChoice) -> Void) {
        self.choices = choices
        self.wake = wake
        self.identity = .instance(UUID())
    }

    init(identity: UUID,
         choices: @escaping @MainActor (CompanionTarget) -> [CompanionWakeChoice],
         wake: @escaping @MainActor (CompanionTarget, CompanionWakeChoice) -> Void) {
        self.choices = choices
        self.wake = wake
        self.identity = .bridged(identity)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity
    }
}

private struct CompanionAgentWakeActionKey: EnvironmentKey {
    static let defaultValue: CompanionAgentWakeAction? = nil
}

extension EnvironmentValues {
    var companionAgentWake: CompanionAgentWakeAction? {
        get { self[CompanionAgentWakeActionKey.self] }
        set { self[CompanionAgentWakeActionKey.self] = newValue }
    }
}

/// The long-press menu on an agent row: Wake & Resume and Start New Session for a sleeping agent,
/// Agent details, and Agent settings when its desktop offers them.
struct CompanionAgentMenu: ViewModifier {
    let target: CompanionTarget
    #if DEBUG
    @Environment(\.companionAgentSettings) private var settings
    @Environment(\.companionAgentWake) private var wake
    @Environment(\.companionTerminal) private var terminal
    @Environment(\.companionHomeBuildCounting) private var countsHomeBuilds
    #endif
    func body(content: Content) -> some View {
        #if DEBUG
        let _ = {
            if countsHomeBuilds {
                CompanionHomeBuildProbe.record?(.rowMenu)
                CompanionHomeBuildProbe.record?(.rowMenuModifier)
                CompanionHomeBuildProbe.rowActions?(target, settings, wake, terminal)
            }
        }()
        #endif
        // Apply this to the row's link or button, never its label, and always: a menu that comes and goes replaces
        // the pressed view, and one on the label can lose the long press to the link (#838, #247). With nothing to
        // offer the menu is empty and nothing is presented.
        content.contextMenu { CompanionAgentContextMenu(target: target) }
    }
}

/// Native context-menu content is mounted when presented, independently of the list row.
/// Availability and the same action callbacks remain live (or Home's captured display inputs).
struct CompanionAgentContextMenu: View {
    let target: CompanionTarget
    @Environment(\.companionAgentSettings) private var settings
    @Environment(\.companionAgentWake) private var wake
    @Environment(\.companionTelemetryScreen) private var screen
    #if DEBUG
    @Environment(\.companionHomeBuildCounting) private var countsHomeBuilds
    #endif

    var body: some View {
        #if DEBUG
        let _ = CompanionHomeBuildProbe.count(.rowMenu, when: countsHomeBuilds)
        let _ = CompanionHomeBuildProbe.count(.rowMenuNative, when: countsHomeBuilds)
        #endif
        if let wake {
            ForEach(wake.choices(target)) { choice in
                Button(choice.label, systemImage: choice.systemImage) {
                    CompanionUIActions.wake(choice, on: screen)
                    wake.wake(target, choice)
                }
            }
        }
        if let settings { CompanionAgentMenuItems(target: target, actions: settings) }
        CompanionTerminalMenuItem(scope: .agentShell(target))
    }
}

/// The wake buttons for a sleeping agent: Wake & Resume first when there's a session to resume, then Start New Session.
struct CompanionWakeButtons: View {
    @Bindable var store: CompanionStore
    let target: CompanionTarget
    @Environment(\.companionTelemetryScreen) private var screen
    var body: some View {
        let choices = store.wakeChoices(for: target)
        ForEach(Array(choices.enumerated()), id: \.element) { index, choice in
            let button = Button(choice.label, systemImage: choice.systemImage) {
                CompanionUIActions.wake(choice, on: screen)
                Task { await store.wake(target, choice) }
            }
                .disabled(!store.canWake(target))
                .accessibilityIdentifier(index == 0 ? "companion-wake" : "companion-wake-\(choice.rawValue)")
            if index == 0 {
                button.buttonStyle(.borderedProminent).companionProminentLabel().buttonBorderShape(.capsule)
            } else { button.buttonStyle(.bordered).buttonBorderShape(.capsule) }
        }
    }
}

/// Agent details and Agent settings, for the long-press menu and the chat header's menu.
struct CompanionAgentMenuItems: View {
    let target: CompanionTarget
    let actions: CompanionAgentSettingsAction
    @Environment(\.companionTelemetryScreen) private var screen
    #if DEBUG
    @Environment(\.companionHomeBuildCounting) private var countsHomeBuilds
    #endif
    var body: some View {
        #if DEBUG
        let _ = CompanionHomeBuildProbe.count(.rowMenu, when: countsHomeBuilds)
        let _ = CompanionHomeBuildProbe.count(.rowMenuItems, when: countsHomeBuilds)
        #endif
        if let openDetails = actions.openDetails {
            Button("Agent details", systemImage: "info.circle") {
                CompanionUIActions.record(.openAgentDetails, on: screen)
                openDetails(target)
            }
        }
        if actions.canOpen(target) {
            Button("Agent settings", systemImage: "slider.horizontal.3") {
                CompanionUIActions.record(.openAgentSettings, on: screen)
                actions.open(target)
            }
        }
    }
}

/// The desktop's agent colours as a row of swatches.
struct CompanionColorSwatches: View {
    let colors: [CompanionColorOption]
    @Binding var selection: String
    var disabled = false
    @Environment(\.companionPalette) private var palette
    @Environment(\.companionTelemetryScreen) private var screen
    var body: some View {
        HStack(spacing: 10) {
            ForEach(colors) { color in
                let selected = color.id == selection
                Button {
                    CompanionUIActions.record(.selectColor, on: screen)
                    selection = color.id
                } label: {
                    Circle().fill(color.rgb.map { Color($0) } ?? Color(palette.fill))
                        .frame(width: 28, height: 28)
                        .overlay { if selected { Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.white) } }
                        .padding(3)
                        .overlay { if selected { Circle().strokeBorder(Color(palette.label), lineWidth: 2) } }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(color.label)
                .accessibilityAddTraits(selected ? [.isSelected] : [])
                .accessibilityIdentifier("agent-color-\(color.id)")
            }
        }
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Color")
    }
}

/// A durable agent's settings in a sheet of their own.
struct CompanionAgentSettingsSheet: View {
    @Bindable var store: CompanionStore
    let target: CompanionTarget
    var focusContext = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            CompanionAgentSettingsForm(store: store, target: target, focusContext: focusContext)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", systemImage: "checkmark") {
                            AnnexTelemetry.shared.recordAction(screen: .agentSettings, control: .done)
                            dismiss()
                        }
                            .labelStyle(.iconOnly).buttonStyle(.glassProminent).companionProminentLabel()
                            .accessibilityIdentifier("agent-settings-done")
                    }
                }
        }
    }
}

/// A durable agent's settings, as the desktop's Details → Settings card and the General page of Agent settings.
/// Every change saves at once. Settings read at spawn wait for the agent to sleep; auto-sleep changes any time.
/// Shown in its own sheet, or pushed from Agent details.
struct CompanionAgentSettingsForm: View {
    @Bindable var store: CompanionStore
    let target: CompanionTarget
    var focusContext = false
    @Environment(\.companionPalette) private var palette
    @State private var settings: CompanionAgentSettings?
    @State private var loadedSettingsKey: String?
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var saving = false
    @State private var nameDraft = ""
    @State private var emojiDraft = ""
    @State private var dispatcherDrafts = CompanionDispatcherSettingsDrafts()
    @State private var dispatcherLoadError: String?
    @State private var confirmAccess = false
    @State private var pendingAccess: CompanionPermissionLevel?
    @State private var policyDrafts = CompanionExecutionPolicyDrafts()
    @State private var pendingPolicy: (drafts: CompanionExecutionPolicyDrafts, policy: CompanionExecutionPolicy)?
    @State private var confirmPolicy = false
    #if DEBUG
    @State private var policyProofApplyCount = 0
    private var policyCancellationProof: Bool {
        ProcessInfo.processInfo.arguments.contains("--companion-preview-policy-cancel-proof")
    }
    #endif
    @State private var confirmPolicyAcknowledgement = false

    private var agent: CompanionAgent? { store.agent(for: target) }
    /// The Dispatcher has only the settings the desktop lets you change: no identity or orchestration.
    private var isDispatcher: Bool { store.isDispatcher(target) }
    /// Settings > Dispatcher (#338) replaces its raw model and Access rows on desktops that offer it.
    private var showsDispatcherSettings: Bool { isDispatcher && store.canEditDispatcherSettings(hostID: target.hostID) }
    /// A raw row Settings > Dispatcher doesn't offer (`notHonored`), hidden to match the desktop.
    private func hides(_ setting: String, _ settings: CompanionAgentSettings) -> Bool {
        showsDispatcherSettings && settings.notHonored.contains(setting)
    }
    /// Re-read when the snapshot or a successful phone save changes the saved baseline.
    private var refreshKey: String {
        let sleeping = agent?.isSleepingOnDesktop
        let lifecycle = sleeping == true ? "asleep" : sleeping == false ? "awake" : "unknown"
        var values: [String] = [agent?.status.rawValue ?? "", agent?.name ?? "", lifecycle]
        values.append(store.host(for: target)?.connection.label ?? "")
        values.append(agent?.orchestration.map { "\($0)" } ?? "")
        values.append(agent?.parentAgentID ?? "")
        values.append(agent?.orchestrator ?? "")
        values.append(agent?.access?.rawValue ?? "")
        values.append(agent?.savedModel ?? "")
        values.append(store.settingsRevisions[target]?.uuidString ?? "")
        return values.joined(separator: "|")
    }

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                if store.hasPendingExecutionPolicyUpdate(target) { policyRecoverySection }
                if let settings { form(settings).disabled(store.sleepRequests.contains(target) || store.hasPendingExecutionPolicyUpdate(target)) }
                else if let loadError {
                    contextSection(nil)
                    ContentUnavailableView {
                        Label("Settings unavailable", systemImage: "slider.horizontal.3")
                    } description: { Text(loadError) } actions: {
                        Button("Try again") {
                            AnnexTelemetry.shared.recordAction(screen: .agentSettings, control: .retry)
                            Task { await load() }
                        }
                    }
                } else {
                    CompanionHostLoadingView("Loading settings…", store: store, hostID: target.hostID).frame(maxWidth: .infinity)
                }
                if store.host(for: target)?.canReadHandoffs == true, agent?.isQuick == false {
                    Section {
                        NavigationLink { CompanionHandoffsPage(store: store, target: target) } label: {
                            Label("Handoffs", systemImage: "arrow.triangle.swap")
                        }.accessibilityIdentifier("agent-handoffs")
                    }
                }
                if agent?.isQuick == false, !isDispatcher {
                    Section {
                        NavigationLink { CompanionManagedHooksView(store: store, target: target) } label: {
                            Label("Managed hooks", systemImage: "checkmark.shield")
                        }.accessibilityIdentifier("agent-managed-hooks")
                    }
                }
                if store.canSleep(target) || store.sleepRequests.contains(target) {
                    Section {
                        CompanionSleepControl(store: store, target: target)
                        CompanionNoticeLabel.at(.operation(target), in: store, style: .red)
                    }
                } else if store.notices[.operation(target)] != nil {
                    Section { CompanionNoticeLabel.at(.operation(target), in: store, style: .red) }
                }
            }
            .navigationTitle(agent?.name ?? "Agent settings")
            .companionTelemetryScreen(.agentSettings)
            .navigationBarTitleDisplayMode(.inline)
            .task(id: refreshKey) { await load() }
            .task(id: showsDispatcherSettings) {
                if showsDispatcherSettings { await loadDispatcherSettings() }
            }
            .onChange(of: store.dispatcherSettings(hostID: target.hostID)?.draftKey, initial: true) { _, _ in
                if let settings = store.dispatcherSettings(hostID: target.hostID) { dispatcherDrafts.receive(settings) }
            }
            .task(id: settings != nil) {
                if focusContext, settings != nil { proxy.scrollTo("agent-context-section", anchor: .top) }
            }
            // On the form, not the section: a Form drops sections scrolled out of view.
            .onDisappear { if isDispatcher { store.leaveDispatcherReset() } }
            .confirmationDialog("Use \(pendingAccess?.label ?? "elevated Access")?", isPresented: $confirmAccess, titleVisibility: .visible) {
                Button("Use \(pendingAccess?.label ?? "elevated Access")", role: .destructive) {
                    if let pendingAccess { save(.init(access: pendingAccess), control: .confirm) }
                    pendingAccess = nil
                }
                Button("Cancel", role: .cancel) {
                    AnnexTelemetry.shared.recordAction(screen: .agentSettings, control: .cancel)
                    pendingAccess = nil
                }
            } message: {
                Text(settings?.access?.choices.first { $0.id == pendingAccess }?.description ?? "")
            }
            .confirmationDialog("Apply execution policy?", isPresented: $confirmPolicy, titleVisibility: .visible) {
                Button("Apply policy", role: .destructive) {
                    if let pendingPolicy { submitPolicy(pendingPolicy.drafts, using: pendingPolicy.policy) }
                    pendingPolicy = nil
                }
                Button("Cancel", role: .cancel) { pendingPolicy = nil }
            } message: {
                if let pendingPolicy {
                    Text([policySummary(pendingPolicy.drafts, using: pendingPolicy.policy),
                          pendingPolicy.drafts.resetWarning(using: pendingPolicy.policy),
                          "These policies apply at next start."].compactMap { $0 }.joined(separator: "\n"))
                }
            }
            .confirmationDialog("Finished checking the computer?", isPresented: $confirmPolicyAcknowledgement, titleVisibility: .visible) {
                Button("I've checked the computer") {
                    store.acknowledgeExecutionPolicyOutcome(target)
                    policyDrafts = .init(); saveError = nil
                    Task { await load() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The earlier policy change may have applied. Continue only after checking the agent's current settings on the computer.")
            }
        }
    }

    /// Current usage/report stays readable even if this desktop cannot load editable agent settings.
    @ViewBuilder private func contextSection(_ settings: CompanionAgentSettings?) -> some View {
        if settings?.contextWindow != nil || agent?.chatControls?.context != nil || agent?.contextUsage != nil {
            Section("Context") {
                if let settings, let context = settings.contextWindow, !hides("contextWindow", settings) { contextWindow(context, sleeping: settings.sleeping) }
                if let usage = agent?.contextUsage {
                    CompanionSettingsContextUsage(usage: usage)
                }
                if let report = agent?.chatControls?.context {
                    VStack(alignment: .leading, spacing: 4) {
                        if !report.summary.isEmpty { Text(report.summary) }
                        if let note = report.note { Text(note) }
                    }
                    .font(.subheadline).foregroundStyle(Color(palette.secondaryLabel))
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("companion-context-report")
                }
            }
            .id("agent-context-section")
        }
    }

    @ViewBuilder private func form(_ settings: CompanionAgentSettings) -> some View {
        let sleeping = settings.sleeping
        identityHeader(settings)
        if saveError != nil || loadError != nil || settings.contextWindowReset?.message != nil {
        Section {
            if let saveError {
                Label(saveError, systemImage: "exclamationmark.circle").font(.subheadline).foregroundStyle(Color(palette.error))
                    .accessibilityIdentifier("agent-settings-error")
            }
            if let loadError {
                Label(loadError, systemImage: "exclamationmark.circle").font(.subheadline).foregroundStyle(Color(palette.error))
                    .accessibilityIdentifier("agent-settings-refresh-error")
                Button("Retry") {
                    AnnexTelemetry.shared.recordAction(screen: .agentSettings, control: .retry)
                    Task { await load() }
                }
                    .accessibilityIdentifier("agent-settings-refresh-retry")
            }
            if let contextResetNotice = settings.contextWindowReset?.message {
                Label(contextResetNotice, systemImage: "info.circle").font(.subheadline)
                    .accessibilityIdentifier("agent-settings-context-reset-notice")
            }
        }

        }

        if let routing = settings.routing, store.host(for: target)?.helperRouting != nil {
            Section("Helper routing") {
                if let summary = routing.summary { Text(summary).accessibilityIdentifier("helper-routing-summary") }
                Text(routing.reasonText(labels: store.host(for: target)?.helperRoutingLabels ?? [:]))
                    .accessibilityIdentifier("helper-routing-reason")
                if let fallback = routing.displayFallback { Text(fallback).font(.subheadline).foregroundStyle(.secondary) }
                CompanionHelperDecisionDetails(routing: routing, labels: store.host(for: target)?.helperRoutingLabels ?? [:], showsQuota: store.host(for: target)?.helperRouting?.quota == true)
            }
        }

        if let feature = store.host(for: target)?.helperRouting, feature.modes.contains("auto"), feature.scopes.contains("agent"),
           let effective = settings.orchestration?.autoHelpersEffective {
            Section("Helpers") {
                LabeledContent("Auto provider effective", value: effective ? "On" : "Off")
            }
        }
        if isDispatcher {
            Section { CompanionDispatcherSwitch(store: store, hostID: target.hostID) }
        }
        if showsDispatcherSettings {
            CompanionDispatcherSettingsSections(store: store, hostID: target.hostID, options: settings.options,
                efforts: agent?.chatControls?.efforts ?? [], drafts: $dispatcherDrafts,
                loadError: dispatcherLoadError, reload: loadDispatcherSettings)
        }

        if !isDispatcher {
        Section {
            LabeledContent {
                TextField("Name", text: $nameDraft)
                    .multilineTextAlignment(.trailing).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit {
                        let name = nameDraft.trimmingCharacters(in: .whitespaces)
                        if name.isEmpty || name == settings.name.value { nameDraft = settings.name.value } else { save(.init(name: name)) }
                    }
                    .disabled(!settings.name.canEdit(sleeping: sleeping) || saving)
                    .accessibilityIdentifier("agent-settings-name")
            } label: { settingTitle("Name", locked: settings.name.isLocked(sleeping: sleeping)) }
            VStack(alignment: .leading, spacing: 8) {
                settingTitle("Color", locked: settings.color.isLocked(sleeping: sleeping))
                CompanionColorSwatches(colors: settings.options.colors,
                                       selection: Binding(get: { settings.color.value }, set: {
                                           // The swatch button owns this intent, including a draft choice in New agent.
                                           if $0 != settings.color.value { save(.init(color: $0), recordsIntent: false) }
                                       }),
                                       disabled: !settings.color.canEdit(sleeping: sleeping) || saving)
            }
            LabeledContent {
                HStack {
                    TextField("None", text: $emojiDraft)
                        .multilineTextAlignment(.trailing).submitLabel(.done)
                        .onSubmit {
                            let emoji = emojiDraft.trimmingCharacters(in: .whitespaces)
                            guard emoji != (settings.emoji.value ?? "") else { return }
                            guard emoji.utf16.count <= 16 else { emojiDraft = settings.emoji.value ?? ""; saveError = "Use a shorter emoji."; return }
                            save(.init(emoji: emoji.isEmpty ? .clear : .set(emoji)))
                        }
                        .accessibilityIdentifier("agent-settings-emoji")
                    if settings.emoji.value != nil {
                        Button("Clear emoji", systemImage: "xmark.circle.fill") { save(.init(emoji: .clear)) }
                            .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(Color(palette.secondaryLabel))
                    }
                }
                .disabled(!settings.emoji.canEdit(sleeping: sleeping) || saving)
            } label: { settingTitle("Emoji", locked: settings.emoji.isLocked(sleeping: sleeping)) }
        } header: { Text("Identity") } footer: {
            if settings.hasImageIcon { Text("This agent has an image icon. Setting an emoji replaces it.") }
        }
        }

        Section {
            if store.host(for: target)?.providerV2Advertised == true || store.hasPendingProviderAction(target) {
                NavigationLink {
                    CompanionProviderV2Screen(store: store, target: target, settings: settings).id(target).navigationTitle("Provider")
                } label: {
                    LabeledContent(store.hasPendingProviderAction(target) ? "Check provider action" : "Runs on", value: settings.orchestratorName)
                }
                .disabled(saving)
                .accessibilityIdentifier("agent-settings-provider-flow")
            } else {
                LabeledContent("Runs on (last reported)", value: settings.orchestratorName)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("agent-settings-orchestrator")
                Text("Update Clubhouse on your computer to change this provider.")
                    .accessibilityIdentifier("agent-settings-provider-unsupported")
            }
            let models = settings.options.models(for: settings.orchestrator.value ?? settings.resolvedOrchestrator, keeping: settings.model.value)
            if !hides("model", settings) {
            let difference = loadedSettingsKey == refreshKey ? agent?.modelDifference(from: settings) : nil
            if let difference {
                LabeledContent("Session", value: difference.sessionLabel)
                    .accessibilityIdentifier("agent-settings-model-session")
            }
            Picker(selection: Binding(get: { settings.model.value }, set: { if $0 != settings.model.value { save(.init(model: $0)) } })) {
                ForEach(models) { option in
                    let label = option.id == settings.model.value ? difference?.savedLabel ?? option.label : option.label
                    Text(difference == nil ? label : "\(label) (next start)").tag(option.id)
                }
            } label: { settingTitle(difference == nil ? "Model" : "Saved", locked: settings.model.isLocked(sleeping: sleeping)) }
            .companionModelPickerStyle(count: models.count)
            .disabled(!settings.model.canEdit(sleeping: sleeping) || saving)
            .accessibilityIdentifier("agent-settings-model")
            }
            if !hides("runtime", settings) {
            Picker(selection: Binding(get: { settings.runtime.value }, set: { if $0 != settings.runtime.value { save(.init(runtime: $0)) } })) {
                Text("Provider default").tag("default")
                Text("Chat").tag("chat")
                Text("Terminal").tag("terminal")
            } label: { settingTitle("Runtime", locked: settings.runtime.isLocked(sleeping: sleeping)) }
            .disabled(!settings.runtime.canEdit(sleeping: sleeping) || saving)
            .accessibilityIdentifier("agent-settings-runtime")
            }
            accessRows(settings)
            executionPolicyRows(settings)
        } header: { Text("Runtime") } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(settings.runtime.editable == .never ? "Applied on the next wake. Chat isn't available for this CLI." : "Applied on the next wake.")
                Text("Sign-in and remaining quota aren't reported by this provider list.")
                accessFooter(settings)
                if settings.hasLockedSettings {
                    Text(CompanionAgentSettings.lockedHint)
                        .accessibilityIdentifier("agent-settings-locked-hint")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }

        Section {
            Picker("Auto-sleep", selection: Binding(get: { settings.idleSleep.value }, set: { if $0 != settings.idleSleep.value { save(.init(idleSleep: $0)) } })) {
                ForEach(CompanionIdleSleep.choices(minutes: settings.idleSleepMinutes, current: settings.idleSleep.value), id: \.self) {
                    Text($0.label(appMinutes: settings.appIdleMinutes)).tag($0)
                }
            }
            .disabled(!settings.idleSleep.canEdit(sleeping: sleeping) || saving)
            .accessibilityIdentifier("agent-settings-auto-sleep")
        } header: { Text("Behavior") } footer: {
            Text(settings.idleSleepApplies
                 ? "\(settings.autoSleepSummary). \(settings.idleSleep.value.source(appMinutes: settings.appIdleMinutes))."
                 : "Only agents running in chat sleep when idle. \(settings.idleSleep.value.source(appMinutes: settings.appIdleMinutes)).")
        }


        contextSection(settings)

        if let orchestration = orchestration(settings) {
            orchestrateSection(orchestration, name: settings.name.value, running: !sleeping,
                               isHelper: settings.parentAgentID != nil || agent?.parentAgentID != nil)
        }
    }

    @ViewBuilder private func identityHeader(_ settings: CompanionAgentSettings) -> some View {
        if let agent {
            Section {
                VStack(spacing: 8) {
                    CompanionAgentAvatar(agent: agent, size: 64)
                    Text(agent.displayName).font(.title2.weight(.semibold))
                    (Text("\(settings.orchestratorName) · \(settings.modelLabel) · ")
                        .foregroundStyle(Color(palette.secondaryLabel))
                     + Text(agent.status.label).foregroundStyle(agent.status.color(in: palette)))
                        .font(.subheadline).multilineTextAlignment(.center)
                        .accessibilityIdentifier("agent-settings-summary")
                }
                .frame(maxWidth: .infinity).padding(.vertical, 8)
            }
            .listRowBackground(Color.clear)
        }
    }

    @ViewBuilder private func settingTitle(_ title: String, locked: Bool) -> some View {
        HStack(spacing: 6) {
            Text(title)
            if locked { Image(systemName: "lock").font(.caption).foregroundStyle(Color(palette.secondaryLabel)).accessibilityHidden(true) }
        }
    }

    @ViewBuilder private func accessRows(_ settings: CompanionAgentSettings) -> some View {
        let sleeping = settings.sleeping
        if !hides("access", settings) {
            if let access = settings.access, canSetAccess {
                if access.editable == .never {
                    LabeledContent("Access", value: "Set by the CLI")
                        .accessibilityIdentifier("agent-settings-access")
                } else {
                    Picker(selection: Binding(get: { access.value }, set: { level in
                        guard level != (agent?.access ?? access.value), access.choices.contains(where: { $0.id == level }) else { return }
                        if accessNeedsConfirmation(level, saved: access) {
                            AnnexTelemetry.shared.recordAction(screen: .agentSettings, control: .selectAccess)
                            pendingAccess = level
                            confirmAccess = true
                        } else { save(.init(access: level)) }
                    })) {
                        if !access.choices.contains(where: { $0.id == access.value }) {
                            Text(access.selectedLabel).tag(access.value)
                        }
                        ForEach(access.choices) { choice in Text(choice.label).tag(choice.id) }
                    } label: { settingTitle("Access", locked: access.editable == .sleeping && !sleeping) }
                    .disabled(!access.canEdit(sleeping: sleeping) || saving)
                    .accessibilityIdentifier("agent-settings-access")
                }
            } else {
                LabeledContent("Access", value: settings.access?.selectedLabel ?? "Computer default")
                    .accessibilityIdentifier("agent-settings-access")
            }
        }
    }

    @ViewBuilder private func accessFooter(_ settings: CompanionAgentSettings) -> some View {
        if !hides("access", settings) {
            VStack(alignment: .leading, spacing: 4) {
                if let access = settings.access, canSetAccess {
                    if access.editable == .never { Text(CompanionSavedAccess.unsupported) }
                    else {
                        if let choice = access.choices.first(where: { $0.id == access.value }) { Text(choice.description) }
                        Text(CompanionSavedAccess.applicationNote)
                        if access.value != access.startsAt { Text("Starts at \(access.startsAt.label) on this CLI.") }
                        if let live = agent?.liveAccess { Text(access.applicationSummary(live: live)) }
                    }
                } else { Text("Access follows the computer default. Change it on the computer.") }
            }
        }
    }

    /// Shared by durable agents and the Dispatcher. Choices belong to the returned provider/model settings.
    private func contextWindow(_ context: CompanionContextWindow, sleeping: Bool) -> some View {
        let canEdit = context.canEdit(sleeping: sleeping) && store.canEditSettings(target)
            && store.host(for: target)?.canSetContextWindow == true && !saving
        let canReset = context.canReset(sleeping: sleeping) && store.canEditSettings(target)
            && store.host(for: target)?.canSetContextWindow == true && !saving
        return VStack(alignment: .leading, spacing: 6) {
            Picker(selection: Binding<String?>(get: { context.value }, set: {
                if let change = context.change(to: $0) { save(change) }
            })) {
                Text(context.displayDefaultLabel).tag(String?.none)
                ForEach(context.choices) { choice in
                    Text(context.isSavedNotApplied && choice.id == context.value ? context.selectedLabel : choice.label).tag(Optional(choice.id))
                }
                if let value = context.value, !context.choices.contains(where: { $0.id == value }) {
                    Text(context.selectedLabel).tag(Optional(value)).disabled(true)
                }
            } label: { settingTitle(context.displayLabel, locked: context.isLocked(sleeping: sleeping)) }
            .disabled(!canEdit)
            .accessibilityIdentifier("agent-settings-context-window")
            if let description = context.description {
                Text(description).font(.footnote).foregroundStyle(Color(palette.secondaryLabel))
            }
            Text(context.applicationNote)
                .font(.footnote).foregroundStyle(Color(palette.secondaryLabel))
            if let reason = context.availabilityReason {
                Text(reason).font(.footnote).foregroundStyle(Color(palette.secondaryLabel))
                    .accessibilityIdentifier("agent-settings-context-window-reason")
            }
            if store.host(for: target)?.canSetContextWindow != true {
                Text("This computer doesn't offer context setting changes from the device.").font(.footnote).foregroundStyle(Color(palette.secondaryLabel))
            }
            if let tokens = context.defaultTokens {
                Text("Default: \(tokens.formatted()) tokens").font(.footnote).foregroundStyle(Color(palette.secondaryLabel))
            }
            if let maximum = context.maxTokens {
                Text("Maximum: \(maximum.formatted()) tokens").font(.footnote).foregroundStyle(Color(palette.secondaryLabel))
            }
            if let costNote = context.costNote { Text(costNote).font(.footnote).foregroundStyle(Color(palette.secondaryLabel)) }
            if let notice = context.notice { Text(notice).font(.footnote).foregroundStyle(Color(palette.secondaryLabel)) }
            if context.value != nil {
                Button("Reset to Default") { if let change = context.change(to: nil) { save(change, control: .resetContextWindow) } }
                    .buttonStyle(.borderless)
                    .disabled(!canReset)
                    .accessibilityIdentifier("agent-settings-context-window-reset")
            }
        }
    }

    /// The desktop's Orchestrate card. It changes at any time, and is hidden on desktops without `orchestration` v1.
    @ViewBuilder private func orchestrateSection(_ policy: CompanionOrchestration, name: String, running: Bool, isHelper: Bool) -> some View {
        Section {
            Toggle("Let this agent orchestrate", isOn: Binding(get: { policy.orchestrate },
                                                               set: { save(.init(orchestration: .init(orchestrate: .set($0)))) }))
                .disabled(saving)
                .accessibilityIdentifier("agent-settings-orchestrate")
            if policy.orchestrate {
                Picker("Helpers get", selection: Binding(get: { policy.access },
                                                         set: { if $0 != policy.access { save(.init(orchestration: .init(access: .set($0)))) } })) {
                    ForEach(policy.accessChoices, id: \.self) { Text(CompanionOrchestration.accessLabel($0, agentName: name)).tag($0) }
                }
                .disabled(saving)
                .accessibilityIdentifier("agent-settings-orchestrate-access")
                Picker("Control", selection: Binding(get: { policy.control },
                                                     set: { if $0 != policy.control { save(.init(orchestration: .init(control: .set($0)))) } })) {
                    ForEach(policy.controlChoices, id: \.self) { Text(CompanionOrchestration.controlLabel($0)).tag($0) }
                }
                .disabled(saving)
                .accessibilityIdentifier("agent-settings-orchestrate-control")
                Stepper(value: Binding(get: { policy.maxHelpers },
                                       set: { if $0 != policy.maxHelpers { save(.init(orchestration: .init(maxHelpers: .set($0)))) } }),
                        in: policy.maxHelpersRange) {
                    LabeledContent("Helpers at once", value: "\(policy.maxHelpers)")
                }
                .disabled(saving)
                .accessibilityIdentifier("agent-settings-orchestrate-max-helpers")
            }
            if policy.sources["crossProjectHelpers"] != nil && policy.orchestrate {
                Toggle(isOn: Binding(get: { policy.crossProjectHelpers },
                                     set: { save(.init(orchestration: .init(crossProjectHelpers: .set($0)))) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Cross-project helpers")
                        Text(CompanionOrchestration.crossProjectHelp).font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                    }
                }
                .disabled(saving)
                .accessibilityLabel("Let \(name) start helpers in other projects")
                .accessibilityIdentifier("agent-settings-orchestrate-cross-project")
            }
            if policy.sources["connectToDispatcher"] != nil,
               !isHelper && store.host(for: target)?.dispatcher?.enabled == true {
                Toggle(isOn: Binding(get: { policy.connectToDispatcher },
                                     set: { save(.init(orchestration: .init(connectToDispatcher: .set($0)))) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Connect to Dispatcher")
                        Text(CompanionOrchestration.dispatcherHelp).font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                    }
                }
                .disabled(saving)
                .accessibilityLabel("Connect \(name) to the Dispatcher")
                .accessibilityIdentifier("agent-settings-orchestrate-dispatcher")
            }
        } header: { Text("Orchestrate") } footer: {
            Text(orchestrateFooter(policy, name: name, running: running))
        }
    }

    /// The desktop sends the policy with the settings; older settings routes leave it to the catalog.
    private func orchestration(_ settings: CompanionAgentSettings) -> CompanionOrchestration? {
        guard store.host(for: target)?.canOrchestrate == true, !isDispatcher else { return nil }
        return settings.orchestration ?? agent?.orchestration
    }

    /// The card's notes: what helpers get, what Control means, the cap, and when the tools appear.
    private func orchestrateFooter(_ policy: CompanionOrchestration, name: String, running: Bool) -> String {
        guard policy.orchestrate else { return CompanionOrchestration.offHelp(agentName: name) }
        var notes = [CompanionOrchestration.accessNote(agentName: name)]
        if let help = CompanionOrchestration.controlHelp(policy.control, agentName: name) { notes.append(help) }
        notes.append("Up to \(policy.maxHelpersCap) at once, your app-wide limit. Change it in Settings → Helpers on the computer.")
        if !running { notes.append(CompanionOrchestration.nextStartNote(agentName: name)) }
        return notes.joined(separator: " ")
    }

    private var canSetAccess: Bool { store.host(for: target)?.canSetAccess == true }

    func accessNeedsConfirmation(_ level: CompanionPermissionLevel, saved: CompanionSavedAccess) -> Bool {
        level.needsConfirmation(from: agent?.access ?? saved.value)
    }

    private func policySummary(_ drafts: CompanionExecutionPolicyDrafts, using policy: CompanionExecutionPolicy) -> String {
        let sandbox = drafts.sandboxValue(current: policy.sandbox.value)?.label ?? "Default"
        let approval = drafts.approvalValue(current: policy.approvalPolicy.value)?.label ?? "Default"
        return "Sandbox: \(sandbox). Approval policy: \(approval)."
    }

    private func proposePolicy(_ drafts: CompanionExecutionPolicyDrafts, using policy: CompanionExecutionPolicy) {
        guard !saving, !store.hasPendingExecutionPolicyUpdate(target) else { return }
        if drafts.needsConfirmation(using: policy) {
            pendingPolicy = (drafts, policy); confirmPolicy = true
        } else { submitPolicy(drafts, using: policy) }
    }
    private func submitPolicy(_ drafts: CompanionExecutionPolicyDrafts, using policy: CompanionExecutionPolicy) {
        #if DEBUG
        if policyCancellationProof { policyProofApplyCount += 1 }
        #endif
        policyDrafts = drafts
        save(drafts.change(using: policy), control: .selectBehavior)
    }

    @ViewBuilder private func executionPolicyRows(_ settings: CompanionAgentSettings) -> some View {
        if !isDispatcher, let policy = settings.executionPolicy {
            #if DEBUG
            if policyCancellationProof {
                Text("Policy apply count: \(policyProofApplyCount)").font(.caption)
                    .accessibilityIdentifier("agent-settings-policy-apply-count")
            }
            #endif
            Picker("Sandbox", selection: Binding(get: { policyDrafts.sandboxValue(current: policy.sandbox.value) }, set: { value in
                guard value != policyDrafts.sandboxValue(current: policy.sandbox.value) else { return }
                var next = policyDrafts
                next.sandbox = value.map { .set($0.rawValue) } ?? .clear
                proposePolicy(next, using: policy)
            })) {
                Text("Default").tag(Optional<CompanionExecutionPolicy.Sandbox>.none)
                ForEach(CompanionExecutionPolicy.Sandbox.allCases, id: \.rawValue) { Text($0.label).tag(Optional($0)) }
            }
            .disabled(saving || !policy.sandbox.canEdit(sleeping: settings.sleeping))
            .accessibilityIdentifier("agent-settings-sandbox")
            Picker("Approval policy", selection: Binding(get: { policyDrafts.approvalValue(current: policy.approvalPolicy.value) }, set: { value in
                guard value != policyDrafts.approvalValue(current: policy.approvalPolicy.value) else { return }
                var next = policyDrafts
                next.approvalPolicy = value.map { .set($0.rawValue) } ?? .clear
                proposePolicy(next, using: policy)
            })) {
                Text("Default").tag(Optional<CompanionExecutionPolicy.ApprovalPolicy>.none)
                ForEach(CompanionExecutionPolicy.ApprovalPolicy.allCases, id: \.rawValue) { Text($0.label).tag(Optional($0)) }
            }
            .disabled(saving || !policy.approvalPolicy.canEdit(sleeping: settings.sleeping))
            .accessibilityIdentifier("agent-settings-approval-policy")
            if !policyDrafts.isEmpty, saveError != nil {
                Text("Computer currently: Sandbox \(policy.sandbox.value?.label ?? "Default"); Approval policy \(policy.approvalPolicy.value?.label ?? "Default").")
                    .font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                    .accessibilityIdentifier("agent-settings-policy-current")
                Button("Save pending policy") { proposePolicy(policyDrafts, using: policy) }.disabled(saving)
                    .accessibilityIdentifier("agent-settings-policy-save-pending")
                Button("Use computer values") { policyDrafts = .init(); saveError = nil }.disabled(saving)
            }
            Text("Access, Sandbox and Approval policy are separate settings. Changes apply at the next start.")
                .font(.caption).foregroundStyle(Color(palette.secondaryLabel))
        }
    }

    private var policyRecoverySection: some View {
        Section {
            Text("The previous policy request is unconfirmed. Check its outcome before making another change.")
            if let saveError { Text(saveError).foregroundStyle(Color(palette.error)) }
            Button("Check previous policy request") {
                guard !saving else { return }
                saving = true
                Task {
                    defer { saving = false }
                    do {
                        let current = try await store.checkExecutionPolicyUpdate(target)
                        policyDrafts = .init(); saveError = nil
                        apply(current.keepingOptions(of: settings), preservingDrafts: true)
                    } catch { saveError = error.localizedDescription; await load() }
                }
            }
            .disabled(saving).accessibilityIdentifier("agent-settings-policy-check")
            Button("I've checked the computer") { confirmPolicyAcknowledgement = true }
                .disabled(saving)
        }
        .accessibilityIdentifier("agent-settings-policy-pending")
    }

    private func loadDispatcherSettings() async {
        do {
            let settings = try await store.loadDispatcherSettings(hostID: target.hostID)
            guard !Task.isCancelled else { return }
            dispatcherDrafts.receive(store.dispatcherSettings(hostID: target.hostID) ?? settings)
            dispatcherLoadError = nil
        } catch is CancellationError {
        } catch {
            if store.dispatcherSettings(hostID: target.hostID) == nil { dispatcherLoadError = error.localizedDescription }
        }
    }

    private func load() async {
        let key = refreshKey
        loadedSettingsKey = nil
        loadError = nil
        do {
            let loaded = try await store.settings(for: target)
            guard !Task.isCancelled, key == refreshKey else { return }
            apply(loaded.keepingOptions(of: settings), preservingDrafts: true)
            loadedSettingsKey = key
            loadError = nil
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, key == refreshKey else { return }
            loadError = error.localizedDescription
        }
    }

    private func save(_ change: CompanionSettingsChange, control selectedControl: AnnexUIAction.Control? = nil, recordsIntent: Bool = true) {
        guard !saving else { return }
        // Only the field's fixed control name is recorded; values, target and payload stay local.
        let control: AnnexUIAction.Control
        if change.name != nil { control = .renameAgent }
        else if change.color != nil { control = .selectColor }
        else if change.emoji != nil { control = .selectEmoji }
        else if change.orchestrator != nil { control = .selectProvider }
        else if change.model != nil { control = .selectModel }
        else if change.contextWindow != nil { control = .selectContextWindow }
        else if change.runtime != nil { control = .selectRuntime }
        else if change.access != nil { control = .selectAccess }
        else if change.idleSleep != nil { control = .selectAutoSleep }
        else { control = .selectBehavior }
        if recordsIntent { AnnexTelemetry.shared.recordAction(screen: .agentSettings, control: selectedControl ?? control) }
        saving = true
        saveError = nil
        Task {
            defer { saving = false }
            do {
                var saved = try await store.updateSettings(change, target: target)
                // A result without the policy: show the change until the catalog catches up.
                if saved.orchestration == nil, let orchestration = change.orchestration, let current = settings.flatMap(self.orchestration) {
                    saved.orchestration = orchestration.applied(to: current)
                }
                let policyChange = change.sandbox != nil || change.approvalPolicy != nil
                if policyChange { policyDrafts = .init() }
                apply(saved.keepingOptions(of: settings), preservingDrafts: policyChange)
            }
            catch {
                saveError = error.localizedDescription
                // A refused policy keeps the person's draft while a new GET shows current desktop values.
                let policyChange = change.sandbox != nil || change.approvalPolicy != nil
                if policyChange { policyDrafts.requiresReview = true }
                if let settings { apply(settings, preservingDrafts: policyChange) }
                await load()
            }
        }
    }

    private func apply(_ loaded: CompanionAgentSettings, preservingDrafts: Bool = false) {
        let keepName = preservingDrafts && settings.map { nameDraft != $0.name.value } == true
        let keepEmoji = preservingDrafts && settings.map { emojiDraft != ($0.emoji.value ?? "") } == true
        settings = loaded
        if !keepName { nameDraft = loaded.name.value }
        if !keepEmoji { emojiDraft = loaded.emoji.value ?? "" }
    }
}

/// A compact usage amount; the ring repeats no raw token string and adds no chat dependency.
private struct CompanionSettingsContextUsage: View {
    let usage: CompanionContextUsage

    private func amount(_ tokens: Int) -> String {
        tokens.formatted(.number.notation(.compactName)).lowercased()
    }

    var body: some View {
        LabeledContent("Context used") {
            HStack(spacing: 6) {
                CompanionContextRing(percent: usage.percent).accessibilityHidden(true)
                Text("\(amount(usage.used)) of \(amount(usage.size))")
                    .monospacedDigit().fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("agent-settings-context-usage")
    }
}

/// The desktop's "Turn on Dispatcher" switch (Settings › Dispatcher), disabled with the reason when it can't be turned on here.
struct CompanionDispatcherSwitch: View {
    @Bindable var store: CompanionStore
    let hostID: String
    /// The Dispatcher name and its desktop, when more than one is paired.
    var label: String?
    var settingsRow = false
    @Environment(\.companionTelemetryScreen) private var screen
    @Environment(\.companionPalette) private var palette

    var body: some View {
        if let host = store.hosts.first(where: { $0.id == hostID }), let dispatcher = host.dispatcher {
            let switching = store.dispatcherSwitching.contains(hostID)
            VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: Binding(get: { dispatcher.enabled },
                                         set: { on in
                        guard on != dispatcher.enabled else { return }
                        CompanionUIActions.record(.toggleDispatcher, on: screen)
                        Task { await store.setDispatcher(enabled: on, hostID: hostID) }
                    })) {
                        if settingsRow {
                            CompanionSettingsRowLabel("Dispatcher", symbol: "point.3.connected.trianglepath.dotted", tone: .info, value: label)
                        } else {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Turn on Dispatcher")
                                if let label { Text(label).font(.caption).foregroundStyle(Color(palette.secondaryLabel)) }
                            }
                        }
                    }
                    // Turning it off is always allowed; turning it on needs the desktop's layout.
                    .disabled(switching || !host.connection.canOperate || !dispatcher.canToggle || (!dispatcher.enabled && dispatcher.turnOnBlocker != nil))
                    .accessibilityIdentifier("dispatcher-enabled-\(hostID)")
                Text(note(dispatcher)).font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("dispatcher-enabled-note-\(hostID)")
                CompanionNoticeLabel.at(.dispatcher(hostID: hostID), in: store, style: .caption, identifier: "dispatcher-enabled-error-\(hostID)")
            }
        }
    }

    private func note(_ dispatcher: CompanionDispatcher) -> String {
        if dispatcher.enabled { return CompanionDispatcher.offNote }
        return dispatcher.turnOnBlocker ?? "One app-wide agent that sends your orchestrators work and gets their reports."
    }
}

/// Shown in a durable agent's chat right after the phone creates it: setting up, then "Wake with a message".
struct CompanionCreatedAgentNotice: View {
    @Bindable var store: CompanionStore
    let agent: CompanionAgent
    var onWakeWithMessage: () -> Void
    @Environment(\.companionTelemetryScreen) private var screen
    @Environment(\.companionPalette) private var palette

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            switch agent.status {
            case .starting:
                if store.hostMetadata(for: agent.id)?.connection == .offline {
                    Image(systemName: "wifi.slash").foregroundStyle(Color(palette.secondaryLabel))
                } else { ProgressView() }
                text("Setting up \(agent.name)", "Making its worktree and branch on your computer.")
            case .failed:
                Image(systemName: "exclamationmark.circle").foregroundStyle(Color(palette.error))
                text("\(agent.name) couldn't be set up", "Open Clubhouse on your computer to see why.")
            default:
                Image(systemName: "checkmark.circle").foregroundStyle(Color(palette.success))
                VStack(alignment: .leading, spacing: 8) {
                    text("\(agent.name) is ready", "It sleeps until you wake it.")
                    if let context = store.justCreatedContext {
                        Text("Saved Context: \(context.savedLabel). Runtime not yet confirmed.")
                            .font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                            .accessibilityIdentifier("companion-created-context")
                    }
                    Button("Wake with a message", systemImage: "text.bubble") {
                        CompanionUIActions.record(.wakeAgent, on: screen)
                        onWakeWithMessage()
                    }
                        .buttonStyle(.borderedProminent).companionProminentLabel().buttonBorderShape(.capsule)
                        .accessibilityIdentifier("companion-wake-with-message")
                    // Or wake it without one. A new agent has no session yet, so this is Start New Session.
                    ForEach(store.wakeChoices(for: agent.id)) { choice in
                        Button(choice.label, systemImage: choice.systemImage) {
                            CompanionUIActions.wake(choice, on: screen)
                            Task { await store.wake(agent.id, choice) }
                        }
                            .buttonStyle(.bordered).buttonBorderShape(.capsule).disabled(!store.mayWake(agent.id))
                            .accessibilityIdentifier("companion-created-wake-\(choice.rawValue)")
                    }
                }
            }
            Spacer(minLength: 0)
            Button("Dismiss", systemImage: "xmark") {
                CompanionUIActions.record(.close, on: screen)
                store.justCreated = nil
            }
                .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(Color(palette.secondaryLabel))
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .companionFloatingSurface()
        .padding(.horizontal, 16).padding(.bottom, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion-created-agent")
        .onChange(of: agent.status) { old, new in
            // Done being created: read its chat again so the composer can wake it with a message.
            if old == .starting && new != .starting { Task { await store.load(agent.id, force: true) } }
            if new == .working { store.justCreated = nil }
        }
    }

    private func text(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline.weight(.semibold))
            Text(detail).font(.caption).foregroundStyle(Color(palette.secondaryLabel))
        }
    }
}
