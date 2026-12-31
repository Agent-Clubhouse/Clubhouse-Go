import SwiftUI
import ClubhouseTransport

struct CompanionProviderV2Screen: View {
    let store: CompanionStore
    let target: CompanionTarget
    let settings: CompanionAgentSettings
    @State private var flow: CompanionProviderV2Flow?

    var body: some View {
        Group {
            if let flow, flow.target == target {
                CompanionProviderV2Form(store: store, target: target, settings: settings, flow: flow)
            } else { ProgressView() }
        }
        .task(id: target) { flow = store.providerV2Flow(for: target, requestedRuntime: settings.runtime.value) }
    }
}

private struct CompanionProviderV2Form: View {
    let store: CompanionStore
    let target: CompanionTarget
    let settings: CompanionAgentSettings
    @Bindable var flow: CompanionProviderV2Flow
    @State private var confirmStart = false

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                Section {
                    LabeledContent("Agent", value: store.agent(for: target)?.name ?? settings.name.value)
                    LabeledContent("Computer", value: store.host(for: target)?.name ?? "Computer")
                    LabeledContent("Last reported agent state", value: reportedState)
                    LabeledContent("Requested runtime (last loaded)", value: settings.runtime.value)
                    LabeledContent("Current session", value: "Not verified by this screen")
                        .accessibilityIdentifier("provider-session-unverified")
                    LabeledContent("Last loaded saved model", value: settings.model.value == "default" ? "Provider default (saved setting)" : settings.modelLabel)
                    Text("Saved effort shows in the preview.")
                    Text("Choose a provider to preview it. Apply saves it for the next start. Starting is a separate step you confirm.")
                    if store.agent(for: target)?.isSleepingOnDesktop != true || store.sleepRequests.contains(target) {
                        CompanionSleepControl(store: store, target: target)
                    }
                }
                Section("Review change") {
                    if let saved = flow.reportedSaved { nextWake(saved, title: "Last reported saved settings", prefix: "provider-v2-saved") }
                    else { Text("Saved model and effort have not been reported by this flow yet.") }
                    LabeledContent("Proposed provider", value: flow.selectedProvider.map(name) ?? "Choose below")
                        .accessibilityIdentifier("provider-proposed-value")
                    if let value = flow.preview?.value {
                        nextWake(value.contract.proposed, title: "Previewed next start", prefix: "provider-v2-proposed")
                        if !value.preview.outcome.settingsReset.isEmpty {
                            Text("Applying resets: \(value.preview.outcome.settingsReset.joined(separator: ", ")).")
                                .accessibilityIdentifier("provider-reset-impacts")
                        }
                        Text("No model or effort is sent. Values above show what's kept and the computer's defaults.")
                        Text("The new provider won't have earlier context. Chat history: \(value.preview.outcome.historyRetained ? "kept" : "not confirmed").")
                        if value.preview.outcome.instructionScope == "managed_composition" {
                            Text("Instructions are set up on Apply and checked at Start. Skills aren't supported; MCP uses launch flags. This doesn't confirm the provider is running.")
                        } else {
                            Text("Only the main instruction file was compared. Skills, nested instructions and MCP weren't checked.")
                        }
                    }
                    if let receipt = flow.lastApply {
                        Text("Saved \(name(receipt.value.contract.saved.provider)) (historical). Apply started no session. Current runtime unverified.")
                            .accessibilityIdentifier("provider-saved")
                        nextWake(receipt.value.contract.saved, title: "Saved in that receipt", prefix: "provider-v2-receipt")
                        Button("Start new session") { confirmStart = true }
                            .disabled(!flow.canStart)
                            .accessibilityIdentifier("provider-start-new")
                        Text(startReason)
                            .accessibilityIdentifier("provider-start-reason")
                    }
                    if let conflict = flow.conflict {
                        Text("Your choice wasn't saved: the computer reported a different change. Start isn't allowed.")
                        if let actual = conflict.saved { nextWake(actual, title: "Computer-reported differing saved settings", prefix: "provider-v2-conflict") }
                        else { Text("The saved provider is unknown.") }
                    }
                }
                .id("provider-v2-review")
                if let start = flow.lastStart {
                    Section {
                        Text(start.start.wasObserved ? "The computer started a session with \(name(start.start.providerSelection ?? "unknown")). This doesn't confirm the provider connected." : "It's unknown whether a session started.")
                            .accessibilityIdentifier("provider-v2-start-creation")
                        LabeledContent("Command outcome", value: start.result.status)
                        LabeledContent("Observed at", value: start.start.observedAt ?? "Not reported")
                        LabeledContent("Running at that command", value: start.running.state)
                        LabeledContent("App session ID", value: start.running.appSessionId ?? "Not reported")
                        LabeledContent("Native provider session ID", value: start.running.nativeProviderSessionId ?? "Not reported")
                        Text("The current provider, model and effort are unverified. The result above is from earlier.")
                    } header: {
                        Text("Historical Start evidence")
                            .accessibilityIdentifier("provider-v2-start-evidence")
                    }
                }
                Section("Choose a provider") {
                    ForEach(settings.options.orchestrators, id: \.id) { provider in
                        Button { Task { await flow.select(provider.id) } } label: {
                            VStack(alignment: .leading) {
                                Text(provider.displayName)
                                if !provider.available { Text(provider.unavailableReason ?? "Unavailable on this computer").font(.caption) }
                            }
                        }
                        .disabled(!provider.available || !flow.canChoose)
                        .accessibilityIdentifier("provider-choice-\(provider.id)")
                        .accessibilityAddTraits(flow.selectedProvider == provider.id ? .isSelected : [])
                    }
                }
                if flow.busy { Section { CompanionHostLoadingView("Checking with computer…", store: store, hostID: target.hostID) } }
                if let error = flow.error { Section { Text(error).foregroundStyle(.red).accessibilityIdentifier("provider-flow-error") } }
                if flow.blocksMutations {
                    Section {
                        Text("This action is unconfirmed or needs review. Apply and Start stay locked, even after reopening or reconnecting. Matching settings don't prove what happened.")
                        Button("Review held result") { flow.reviewHeldResult() }
                            .accessibilityIdentifier("provider-review-held-result")
                        Text("Reviewing sends nothing. Check the computer; this device won't resend the action.")
                    }
                }
                if flow.selectedProvider != nil {
                    Section {
                        Button("Refresh reported settings") { Task { await flow.refresh() } }
                            .disabled(flow.busy || store.host(for: target)?.connection.canOperate != true)
                            .accessibilityIdentifier("provider-refresh")
                        Text("Read-only. This cannot confirm an unresolved Apply or Start.")
                    }
                }
                Section { Text("Resume isn't available here. If the computer can't keep the same runtime, you can't make this change. Provider sign-in and quota aren't checked.") }
            }
            .accessibilityIdentifier("provider-flow")
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            .safeAreaBar(edge: .bottom, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Button("Review change") { proxy.scrollTo("provider-v2-review", anchor: .top) }
                            .buttonStyle(.bordered).accessibilityIdentifier("provider-review-change")
                        Button("Apply provider") { Task { await flow.apply() } }
                            .buttonStyle(.borderedProminent).disabled(!flow.canApply)
                            .accessibilityIdentifier("provider-save").accessibilityHint(applyReason)
                    }
                    Text(applyReason).font(.caption).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("provider-apply-reason")
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
        }
        .confirmationDialog("Start a new session?", isPresented: $confirmStart, titleVisibility: .visible) {
            Button("Start new session") { Task { await flow.startNew() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Start \(store.agent(for: target)?.name ?? "this agent") on \(store.host(for: target)?.name ?? "the computer") with the applied settings? The computer checks them again first. This can use provider quota, and earlier context isn't carried over.")
        }
    }
    @ViewBuilder private func nextWake(_ value: AnnexProviderNextWakeV2, title: String, prefix: String) -> some View {
        Text(title).font(.headline)
        LabeledContent("Provider", value: name(value.provider))
            .accessibilityElement(children: .combine).accessibilityIdentifier(prefix + "-provider")
        LabeledContent("Provider override", value: value.providerOverride ?? "Inherited computer default")
            .accessibilityElement(children: .combine).accessibilityIdentifier(prefix + "-override")
        LabeledContent("Model", value: setting(value.model))
            .accessibilityElement(children: .combine).accessibilityIdentifier(prefix + "-model")
        LabeledContent("Effort", value: setting(value.effort))
            .accessibilityElement(children: .combine).accessibilityIdentifier(prefix + "-effort")
    }
    private func setting(_ value: AnnexProviderNextWakeV2.Value) -> String {
        value.source == .providerDefault ? "Provider default (computer reported)" : "\(value.value ?? "Unknown") (saved agent override)"
    }
    private func name(_ value: String) -> String { settings.options.orchestrators.first { $0.id == value }?.displayName ?? value }
    private var reportedState: String {
        guard let sleeping = store.agent(for: target)?.isSleepingOnDesktop else { return "Unknown" }
        return sleeping ? "Sleeping" : "Awake"
    }
    private var startReason: String {
        if flow.blocksMutations { return "The last action is unconfirmed. Start won't be sent again." }
        guard store.host(for: target)?.providerStartV2?.isSupported == true else { return "This computer doesn't support Start from here." }
        guard flow.lastApply?.value.nextWake?.readyToken != nil else { return "Apply didn't allow Start. Check the agent on the computer." }
        return "You'll confirm, then the computer checks the saved settings. Starting doesn't confirm the provider connected."
    }
    private var applyReason: String {
        guard store.host(for: target)?.connection.canOperate == true else { return "Reconnect to preview. Settings shown are last reported." }
        guard store.host(for: target)?.providerApplyV2?.isSupported == true else { return "Update Clubhouse on the computer to Apply." }
        if flow.blocksMutations { return "Check the computer first. Apply and Start are locked." }
        if flow.busy { return "Checking with computer…" }
        guard store.agent(for: target)?.isSleepingOnDesktop == true else { return "Sleep the agent and wait for computer confirmation." }
        guard flow.selectedProvider != nil else { return "Choose a provider to preview. Apply doesn't start it." }
        if flow.lastApply != nil && flow.preview == nil { return "Showing an earlier Apply. Choose again to preview another." }
        guard let preview = flow.preview else { return "Refresh and review the proposal before Apply." }
        guard flow.preservesRuntime else { return "This would change the runtime, which isn't supported." }
        guard preview.value.permitsApply(capability: preview.capability) else { return CompanionProviderReason.message(preview.value.preview.outcome.blocked) }
        return flow.canApply ? "Apply saves this provider, model, effort and resets for the next start. It starts no session." : "Something is pending or has changed. Refresh first."
    }
}
