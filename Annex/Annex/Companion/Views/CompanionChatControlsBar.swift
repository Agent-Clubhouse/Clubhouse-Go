import SwiftUI

/// One small composer button for access, model, context and reasoning effort.
/// Changes show once the session's own event arrives, from the phone or the desktop alike.
/// Equatable on its inputs, so streamed transcript updates don't rebuild the menus (each rebuild is costly mid-stream).
struct CompanionChatControlsBar: View, Equatable {
    let agentName: String
    let controls: CompanionChatControls
    let enabled: Bool
    let setLevel: @MainActor (CompanionPermissionLevel) -> Void
    let setModel: @MainActor (String, CompanionEffortChoice?) -> Void
    var controlTarget: CompanionTarget?
    var isDispatcher = false
    var dispatcherBehavior: CompanionDispatcherSettings.Behavior?
    var canSetBehavior = false
    var behaviorLoading = false
    var behaviorError: String?
    var setBehavior: @MainActor (String) -> Void = { _ in }
    var retryBehavior: @MainActor () -> Void = {}
    var compact = false
    var availableHeight: CGFloat = .infinity
    var keyboardVisible = false
    let requestLevel: @MainActor (CompanionPermissionLevel) -> Void
    var modelDifference: CompanionModelDifference?
    var savedModelError: String?
    var retrySavedModel: @MainActor () -> Void = {}
    var contextWindow: CompanionContextWindow?
    var sleeping = false
    var canSetContext = false
    var canResetContext = false
    var contextLoading = false
    var contextError: String?
    var setContext: @MainActor (String?) -> Void = { _ in }
    @Environment(\.companionPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.controlTarget == rhs.controlTarget && lhs.isDispatcher == rhs.isDispatcher
            && lhs.dispatcherBehavior == rhs.dispatcherBehavior && lhs.canSetBehavior == rhs.canSetBehavior
            && lhs.behaviorLoading == rhs.behaviorLoading && lhs.behaviorError == rhs.behaviorError
            && lhs.agentName == rhs.agentName && lhs.controls == rhs.controls && lhs.enabled == rhs.enabled && lhs.compact == rhs.compact
            && lhs.keyboardVisible == rhs.keyboardVisible
            && lhs.usesCompactPermissionHeader == rhs.usesCompactPermissionHeader
            && lhs.modelDifference == rhs.modelDifference && lhs.savedModelError == rhs.savedModelError
            && lhs.contextWindow == rhs.contextWindow && lhs.sleeping == rhs.sleeping
            && lhs.canSetContext == rhs.canSetContext && lhs.contextLoading == rhs.contextLoading
            && lhs.canResetContext == rhs.canResetContext
            && lhs.contextError == rhs.contextError
    }

    private var usesSingleLinePermissionRows: Bool {
        // UIKit caps the anchored pane below the full keyboard-safe container height.
        // At XL its five two-line rows alone need 316pt, overflowing that pane.
        usesCompactPermissionHeader || (compact && keyboardVisible && dynamicTypeSize >= .xLarge)
    }

    private var usesCompactPermissionHeader: Bool {
        // Short editing windows also need to reclaim the section/back-header space.
        // Keep the current-level title in roomier windows, independently of row detail.
        compact && keyboardVisible && availableHeight < 100.5 + CGFloat(controls.levels.count) * 58 + 20
    }

    var body: some View {
        Group {
            if isDispatcher {
                dispatcherBehaviorControl
            } else if compact {
                HStack(spacing: 4) {
                    Menu {
                        levelMenu
                        modelMenu(controls.modelLabel ?? "Model not reported")
                        contextMenu
                        effortMenu
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 20))
                            .frame(width: 44, height: 44)
                            .background(Color(palette.fill), in: Circle())
                    }
                    // This control lives on the composer lens; a second glass lens doubles its edges.
                    .buttonStyle(.plain)
                    // Keep choices before explanatory notes in every submenu. Automatic proximity
                    // ordering reverses them at this bottom anchor and hides Low below XXXL's viewport.
                    .menuOrder(.fixed)
                    .foregroundStyle(Color(controls.currentLevel >= .auto ? palette.warning : palette.secondaryLabel))
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
                    .accessibilityLabel(["Chat controls", "Permissions: \(controls.currentLevel.label)", controls.modelLabel.map { "Model: \($0)" }]
                        .compactMap { $0 }.joined(separator: ", "))
                    .accessibilityInputLabels(["Chat controls", "Options"])
                    .accessibilityValue([contextAccessibilityValue ?? "Context: Not reported", "Reasoning effort: \(spokenEffortValue)"].joined(separator: ", "))
                    .accessibilityHint("Permissions, model, context and reasoning effort")
                    .accessibilityIdentifier("companion-level-menu")
                    if !valueSummary.isEmpty {
                        // A plain caption beside the circle, never another pill or a wide glass button.
                        // Keep the full spoken values on the 44pt menu target. Native text still scales;
                        // the shorter spelling wins when the full words don't fit at accessibility sizes.
                        ViewThatFits(in: .horizontal) {
                            Text(valueSummary).fixedSize(horizontal: true, vertical: false)
                            // Keep the effort initial when AX text exhausts the row.
                            // Context values remain in the menu, never in the input caption.
                            Text(shortValueSummary).lineLimit(1).minimumScaleFactor(0.5)
                        }
                        .font(.caption2.weight(.medium)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.75)
                        .foregroundStyle(Color(palette.secondaryLabel))
                        .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? 104 : 84, maxHeight: 44, alignment: .leading)
                        .layoutPriority(-1)
                        .accessibilityHidden(true)
                        .accessibilityIdentifier("companion-chat-controls-summary")
                    }
                }
            } else {
                HStack(spacing: 8) {
                    levelMenu
                    if let label = controls.modelLabel { modelMenu(label) }
                    if controls.showsEffortChip { effortMenu }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        #if DEBUG
        .background {
            if compact && CompanionChatContextFixture.enabled {
                Color.clear.allowsHitTesting(false).accessibilityElement()
                    .accessibilityLabel("Chat controls layout")
                    .accessibilityValue(valueSummary)
                    .accessibilityIdentifier("companion-chat-controls-bounds")
            }
        }
        #endif
    }

    private var contextTokens: Int? {
        let saved = contextWindow.flatMap { context in
            if let value = context.value { return context.choices.first { $0.id == value }?.tokens }
            return context.defaultTokens
        }
        return sleeping ? saved ?? controls.context?.effectiveTokens : controls.context?.effectiveTokens ?? saved
    }

    private var contextValue: String? {
        contextTokens.map { $0.formatted(.number.notation(.compactName)).lowercased() }
            ?? contextWindow?.selectedLabel
    }

    private var effortValue: String {
        guard controls.effortReported else { return "Not reported" }
        guard let effort = controls.effort else { return "Default" }
        return CompanionChatControls.effortWord(effort) + (controls.effortIsDefault ? " (default)" : "")
    }

    private var valueSummary: String {
        isDispatcher ? behaviorValue : (controls.effortReported ? effortValue : "")
    }

    private var spokenEffortValue: String {
        let value = controls.effortReported ? controls.effortLabel : "Not reported"
        return sleeping && controls.effortReported ? "Last reported \(value)" : value
    }

    private var shortValueSummary: String {
        if isDispatcher { return String(dispatcherBehaviorDisplayTitle.prefix(1)) }
        return controls.effortReported ? (controls.effort == "xhigh" ? "XH" : String(effortValue.prefix(1))) : ""
    }

    private var contextAccessibilityValue: String? {
        let reported: String? = controls.context?.summary.nonEmpty
        let facts = [reported.map { sleeping ? "Last reported session: \($0)" : $0 },
                     contextWindow.map { "Saved for next start: \($0.selectedLabel)" }].compactMap { $0 }
        return facts.isEmpty ? nil : "Context: " + facts.joined(separator: "; ")
    }

    private var contextMenu: some View {
        Menu {
            if let context = contextWindow {
                Section("Saved for next start: \(context.selectedLabel)") {
                    Button { if context.value != nil { setContext(nil) } } label: {
                        if context.value == nil { Label(context.displayDefaultLabel, systemImage: "checkmark") }
                        else { Text(context.displayDefaultLabel) }
                    }
                    .disabled(!canSetContext && !canResetContext)
                    .accessibilityAddTraits(context.value == nil ? .isSelected : [])
                    .accessibilityIdentifier("companion-context-default")
                    ForEach(context.choices) { choice in
                        Button { if choice.id != context.value { setContext(choice.id) } } label: {
                            if choice.id == context.value { Label(choice.label, systemImage: "checkmark") }
                            else { Text(choice.label) }
                        }
                        .disabled(!canSetContext)
                        .accessibilityAddTraits(choice.id == context.value ? .isSelected : [])
                        .accessibilityIdentifier("companion-context-choice-\(choice.id)")
                    }
                }
                Section {
                    if !sleeping && context.editable == .sleeping {
                        Text("Sleep \(agentName) to change context. Your choice applies the next time it starts.")
                    } else { Text(context.applicationNote) }
                    if let reason = context.availabilityReason { Text(reason) }
                    if let notice = context.notice { Text(notice) }
                }
            } else if contextLoading { Text("Loading saved context…") }
            else if contextError == nil { Text("No saved context setting reported by this computer.") }
            if let context = controls.context {
                Section(sleeping ? "Last reported session" : "Current session") {
                    if let tokens = context.effectiveTokens { Text("Effective context: \(tokens.formatted()) tokens") }
                    if let tokens = context.compactAtTokens { Text("Auto-compaction at: \(tokens.formatted()) tokens") }
                    if let tokens = context.reservedTokens { Text("Reserved: \(tokens.formatted()) tokens") }
                    if let note = context.note { Text(note) }
                }
            }
            if let contextError {
                Section {
                    Text(contextError)
                    Button("Try again", action: retrySavedModel)
                }
            }
        } label: {
            Label(dynamicTypeSize.isAccessibilitySize ? "Context" : "Context: \(contextValue ?? "Not reported")",
                  systemImage: "square.stack.3d.up")
        }
        .accessibilityLabel(contextAccessibilityValue ?? "Context: Not reported")
        .accessibilityIdentifier("companion-context-menu")
    }

    private var levelMenu: some View {
        let current = controls.currentLevel
        return Menu {
            if usesCompactPermissionHeader {
                // Avoid repeating the section heading in the short keyboard-up pane.
                permissionChoices
            } else {
                Section("Permissions") { permissionChoices }
            }
        } label: {
            if compact && dynamicTypeSize.isAccessibilitySize {
                // Four native rows must fit on SE height even at AX XXXL. Current
                // values remain on the circle and the submenu's checked choices.
                Label("Access", systemImage: "shield")
            } else if usesCompactPermissionHeader {
                // Native nested menus ignore custom AX names, so name the context
                // directly. A subtitle also consumes the back-header budget at XL.
                // The circle's AX label and selected choice retain the current level.
                Text("Permissions")
            } else if compact { Label(current.label, systemImage: "shield") }
            else {
                chip(current.label, systemImage: "shield", menu: controls.canChangeLevel)
            }
        }
        .disabled(!enabled || !controls.canChangeLevel)
        .accessibilityLabel("Permissions: \(current.label)")
        .accessibilityHint(controls.canChangeLevel ? "Changes the permission level" : "This agent can't change permission level mid-session")
        .accessibilityIdentifier(compact ? "companion-permissions-menu" : "companion-level-menu")
    }

    private var permissionChoices: some View {
        ForEach(controls.levels, id: \.self) { level in
            Button {
                guard level != controls.currentLevel else { return }
                if level.needsConfirmation(from: controls.currentLevel) { requestLevel(level) }
                else { setLevel(level) }
            } label: {
                Label(level.label, systemImage: level == controls.currentLevel ? "checkmark" : level.symbol)
                // Full meaning remains in the AX label and escalation confirmation.
                if !usesSingleLinePermissionRows { Text(permissionSummary(level)) }
            }
            // Menus don't read subtitles aloud; the label carries them.
            .accessibilityLabel("\(level.label), \(subtitle(level))")
            .accessibilityAddTraits(level == controls.currentLevel ? .isSelected : [])
            .accessibilityIdentifier("companion-level-\(level.rawValue)")
        }
    }

    private func modelDetail(_ model: CompanionChatModel) -> String? {
        [model.description, model.costHint].compactMap { $0 }.joined(separator: " · ").nonEmpty
    }

    /// What the level does, then the driver's own name for it.
    private func subtitle(_ level: CompanionPermissionLevel) -> String {
        controls.levelNames[level].map { "\(level.detail) · \($0)" } ?? level.detail
    }

    /// Keep native menu rows to one subtitle line; VoiceOver retains the complete description and driver name.
    private func permissionSummary(_ level: CompanionPermissionLevel) -> String {
        switch level {
        case .plan: "Read only"
        case .ask: "Edits and commands"
        case .autoEdit: "Ask for commands"
        case .auto: "Chooses when to ask"
        case .fullAccess: "No prompts"
        }
    }

    private func modelMenu(_ label: String) -> some View {
        Menu {
            Section(modelSectionTitle) {
                ForEach(controls.models) { model in
                    Button {
                        guard model.id != controls.model else { return }
                        setModel(model.id, isDispatcher ? nil : controls.keptEffort)
                    } label: {
                        if model.id == controls.model { Label(model.label, systemImage: "checkmark") } else { Text(model.label) }
                        if let detail = modelDetail(model) { Text(detail) }
                    }
                    .accessibilityLabel([model.label, modelDetail(model)].compactMap { $0 }.joined(separator: ", "))
                    .accessibilityAddTraits(model.id == controls.model ? .isSelected : [])
                }
                if savedModelError != nil {
                    Button("Try again", action: retrySavedModel)
                }
            }
            if !isDispatcher { note }
        } label: {
            if compact { Label(dynamicTypeSize.isAccessibilitySize ? "Model" : label, systemImage: "cpu") }
            else { chip(label, systemImage: "cpu", menu: controls.showsModelMenu) }
        }
        .disabled(!enabled || !controls.showsModelMenu)
        .accessibilityLabel("Model: \(label)")
        .accessibilityIdentifier("companion-model-menu")
    }

    private var modelSectionTitle: String {
        if let modelDifference {
            return "Model\nSession: \(modelDifference.sessionLabel)\nSaved: \(modelDifference.savedLabel) (next start)"
        }
        if let savedModelError { return "Model\nSaved model unavailable. \(savedModelError)" }
        return "Model"
    }

    private var behaviorValue: String { dispatcherBehavior?.selected?.label ?? "Not reported" }
    private var dispatcherBehaviorDisplayTitle: String { dispatcherBehavior?.selected?.label ?? "Behavior" }

    // Its own typed builder: inline, the behavior menu took over a second to type-check on CI.
    @ViewBuilder private func behaviorChoice(_ choice: CompanionDispatcherSettings.Choice, selected: Bool) -> some View {
        let spoken: [String?] = [choice.label, choice.description]
        let spokenLabel: String = spoken.compactMap { (part: String?) -> String? in part }.joined(separator: ", ")
        let traits: AccessibilityTraits = selected ? .isSelected : []
        Button {
            if !selected { setBehavior(choice.id) }
        } label: {
            if selected { Label(choice.label, systemImage: "checkmark") }
            else { Text(choice.label) }
            if !dynamicTypeSize.isAccessibilitySize, let description = choice.description {
                Text(description)
            }
        }
        .disabled(!canSetBehavior)
        .accessibilityLabel(spokenLabel)
        .accessibilityAddTraits(traits)
        .accessibilityIdentifier("companion-dispatcher-behavior-\(choice.id)")
    }

    /// Single compact Dispatcher behavior control — no pills, no regular agent model/effort/context controls (#756).
    /// The host owns these choices and their descriptions, including models-by-hand notes.
    private var dispatcherBehaviorControl: some View {
        Menu {
            if let behavior = dispatcherBehavior {
                ForEach(behavior.choices) { choice in behaviorChoice(choice, selected: choice.id == behavior.value) }
                if let note = behavior.note {
                    Section {
                        Button(note) {}.disabled(true)
                            .accessibilityIdentifier("companion-dispatcher-behavior-note")
                    }
                }
            } else if behaviorLoading { Text("Loading Dispatcher behavior…") }
            else if behaviorError == nil { Text("Dispatcher behavior is not reported by this computer.") }
            if let behaviorError {
                Section {
                    Text(behaviorError)
                    Button("Try again", action: retryBehavior)
                }
            }
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    Image(systemName: "gauge.with.dots.needle.50percent").imageScale(.small)
                    Text(dispatcherBehaviorDisplayTitle).fixedSize()
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                }
                HStack(spacing: 4) {
                    Text(dispatcherBehaviorDisplayTitle).fixedSize()
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                }
                HStack(spacing: 3) {
                    Text(shortValueSummary).lineLimit(1).minimumScaleFactor(0.5)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                }
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(Color(palette.secondaryLabel))
            .padding(.horizontal, 8)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .menuOrder(.fixed)
        .accessibilityLabel("Dispatcher behavior")
        .accessibilityInputLabels(["Behavior", "Dispatcher behavior"])
        .accessibilityValue(behaviorValue)
        .accessibilityHint("Changes how the Dispatcher chooses models and checks in")
        .accessibilityIdentifier("companion-dispatcher-behavior-menu")
    }

    private var effortMenu: some View {
        Menu {
            if let model = controls.model, controls.effortDefault || !controls.offeredEfforts.isEmpty {
                Section("Effort") {
                    if controls.effortDefault {
                        Button {
                            if !controls.isOnDefaultEffort { setModel(model, .providerDefault) }
                        } label: {
                            if controls.isOnDefaultEffort { Label("Default", systemImage: "checkmark") } else { Text("Default") }
                            Text("The model's own default")
                        }
                        .accessibilityLabel("Default, the model's own default")
                        .accessibilityAddTraits(controls.isOnDefaultEffort ? .isSelected : [])
                    }
                    ForEach(controls.offeredEfforts, id: \.self) { effort in
                        let word = CompanionChatControls.effortWord(effort)
                        Button {
                            // Choosing the level the default resolved to pins it, so it isn't a no-op.
                            if effort != controls.chosenEffort { setModel(model, .set(effort)) }
                        } label: {
                            if effort == controls.chosenEffort { Label(word, systemImage: "checkmark") } else { Text(word) }
                            if controls.effortIsDefault && effort == controls.effort { Text("Default") }
                        }
                        .accessibilityAddTraits(effort == controls.chosenEffort ? .isSelected : [])
                    }
                }
            } else {
                // An empty native submenu is omitted entirely by SwiftUI. Keep its
                // read-only row while asleep, even without a reported session model.
                Button(controls.effortReported ? "Last reported reasoning effort: \(effortValue)" : "No live reasoning effort is reported for this agent.") {}
                    .disabled(true)
            }
            note
        } label: {
            if compact {
                // Native menu titles grow with accessibility text. Keep the field name
                // and value concise so the fourth row remains reachable on SE height.
                // The circular control always speaks the full "Reasoning effort" value.
                Label(dynamicTypeSize.isAccessibilitySize ? "Effort" : "Reasoning effort: \(effortValue)",
                      systemImage: "gauge.with.dots.needle.50percent")
            }
            else { chip(controls.effortLabel, systemImage: "gauge.with.dots.needle.50percent", menu: controls.showsEffortMenu) }
        }
        .disabled(!enabled || !controls.showsEffortMenu)
        .accessibilityLabel("Reasoning effort: \(spokenEffortValue)")
        .accessibilityHint(sleeping ? "Changes are available while the agent is awake." : "Changes reasoning effort")
        .accessibilityIdentifier("companion-effort-menu")
    }

    /// When a change applies, under the menu's choices.
    @ViewBuilder private var note: some View {
        if let note = controls.switchNote { Section { Text(note) } }
    }

    private func chip(_ text: String, systemImage: String, menu: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage).imageScale(.small).foregroundStyle(Color(palette.secondaryLabel))
            Text(text).lineLimit(1)
            if menu { Image(systemName: "chevron.down").imageScale(.small).foregroundStyle(Color(palette.secondaryLabel)) }
        }
        .font(.footnote)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .companionFloatingSurface(Capsule(), interactive: true)
        .contentShape(.capsule)
    }
}

/// The current permission level, for the chat header.
struct CompanionLevelBadge: View {
    let level: CompanionPermissionLevel
    @Environment(\.companionPalette) private var palette
    var body: some View {
        Text(level.label)
            .font(.caption)
            .foregroundStyle(level >= .auto ? Color(palette.warning) : Color(palette.secondaryLabel))
            .lineLimit(nil)
            .accessibilityLabel("Permissions: \(level.label)")
            .accessibilityIdentifier("companion-header-level")
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
