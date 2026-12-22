import SwiftUI
import UIKit
import ClubhouseTransport

extension EnvironmentValues {
    @Entry var companionComposerCompactHeight = false
    @Entry var companionPermissionMenuAvailableHeight: CGFloat = .infinity
    @Entry var companionPermissionMenuKeyboardVisible = false
}

/// A retained tab's editing bookmark. Plain values only; never UIKit or SwiftUI handles.
@MainActor final class CompanionComposerMemory {
    nonisolated deinit {}
    var selection: CompanionComposerSelection?
    var selectionDraft: String?
    var slashHighlight = 0
    var slashDismissedAt: Int?
    /// Monotonic uptime of the latest literal draft edit so quiet post-turn settled-host trims wait
    /// until the user pauses typing (non-observable; never invalidates the transcript, Refs #1313).
    var lastTypingUptime: Double = 0
}

/// Input observation and layout stop at this subtree. The transcript never reads the draft or slash word.
struct CompanionConversationComposer: View {
    @Bindable var store: CompanionStore
    let agent: CompanionAgent
    let memory: CompanionComposerMemory
    let focusRequests: Int
    var isPrewarming = false
    @FocusState private var composerFocused: Bool
    @State private var composerSelection: TextSelection?
    /// A restored String.Index is meaningful only in the exact draft that produced it.
    @State private var restoredSelectionDraft: String?
    @State private var selectionRestoration: CompanionComposerPasteHook.SelectionRestoration?
    @State private var slashHighlight = 0
    @State private var slashDismissedAt: Int?
    @State private var slashTokenCache = CompanionSlashTokenCache()
    @Binding var confirmCancel: Bool
    let dismissals: Int
    @State private var showRefreshing = false
    @State private var pendingLevel: CompanionPermissionLevel?
    @State private var modelSettings: CompanionAgentSettings?
    @State private var savedModelError: String?
    @State private var loadedModelSettingsKey: [String]?
    @State private var modelSettingsRetry = 0
    @State private var savingContext = false
    @State private var contextSaveError: String?
    @State private var contextReceipt: CompanionAgentSettings?
    @State private var modelSettingsIdentity: [String]?
    @State private var modelSettingsScopeGeneration = UUID()
    @State private var modelSettingsReadGeneration = UUID()
    @State private var behavior: CompanionDispatcherSettings.Behavior?
    @State private var behaviorScope: [String]?
    @State private var behaviorGeneration = UUID()
    @State private var behaviorLoading = false
    @State private var behaviorSaving = false
    @State private var behaviorError: String?
    @State private var behaviorRetry = 0
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControlEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.companionComposerFitsGrantFooter) private var fitsGrantFooter
    @Environment(\.companionComposerCompactHeight) private var compactHeight
    @Environment(\.companionPermissionMenuAvailableHeight) private var permissionMenuAvailableHeight
    @Environment(\.companionPermissionMenuKeyboardVisible) private var permissionMenuKeyboardVisible
    @Environment(\.companionDispatcherFocus) private var externalDispatcherFocus
    @Environment(\.companionPalette) private var palette
    @Environment(\.companionVoiceStart) private var voiceStart
    /// A generous estimate of the composer's line height, so one line can be centred in the send row at every text size.
    @ScaledMetric(relativeTo: .body) private var composerLineHeight: CGFloat = 24

    private var target: CompanionTarget { agent.id }
    private var conversation: CompanionConversationDecisionState { store.conversationDecisions(for: target) }
    private var connection: CompanionConnection { store.hostMetadata(for: target)?.connection ?? .offline }
    private var isAsleep: Bool { agent.capabilities.contains(.wake) && (agent.status == .sleeping || agent.status == .stopped) }
    private var isVoiceLocked: Bool { store.isDispatcherVoiceLocked(target) }
    private var attachmentLimits: CompanionAttachmentLimits? { store.attachmentLimits(for: target) }
    /// Text, images, or both.
    private var hasMessage: Bool {
        !draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !(store.attachmentDrafts[target] ?? []).isEmpty
    }
    private var sendEnabled: Bool { store.canSend(target) && hasMessage }
    private var draft: Binding<String> {
        Binding(get: { store.drafts[target] ?? "" }, set: { store.setDraft($0, for: target) })
    }
    /// Text edits, including undo/redo, always preserve their literal text. Return completion is an input action.
    private var composerText: Binding<String> {
        Binding(get: { draft.wrappedValue }, set: { text in
            guard !isVoiceLocked else { return }
            // SwiftUI can invoke the setter twice with the same value for one native edit.
            if text != draft.wrappedValue {
                memory.lastTypingUptime = ProcessInfo.processInfo.systemUptime
                CompanionChatPerformance.edit(target: target, messageCount: store.untrackedItemCount(for: target))
            }
            #if DEBUG
            if CompanionImagePaste.tracesPreviewTyping {
                print("COMPOSER_BINDING length=\(text.utf16.count) focused=\(composerFocused)")
            }
            #endif
            // A native text edit owns its updated selection (including marked text). Only an
            // external draft replacement should retire the initial restored bookmark.
            if !text.utf8.elementsEqual(draft.wrappedValue.utf8) { restoredSelectionDraft = nil }
            draft.wrappedValue = text
        })
    }
    private var editingSelection: Binding<TextSelection?> {
        Binding(get: {
            // onChange runs after view updates. Gate the binding itself so a mid-mount draft
            // replacement can never hand SwiftUI old indices, even for canonically equal text.
            if let restoredSelectionDraft, !restoredSelectionDraft.utf8.elementsEqual(draft.wrappedValue.utf8) {
                return TextSelection(insertionPoint: draft.wrappedValue.endIndex)
            }
            return composerSelection
        }, set: { composerSelection = $0 })
    }

    var body: some View {
        #if DEBUG
        let _ = CompanionConversationBuildProbe.recordChrome?(.composer, target)
        #endif
        let caretToken = caretSlashToken
        let matches = slashMatches(for: composerFocused ? caretToken : nil)
        #if DEBUG
        let _ = VoiceLockProbe.onRender?(.init(
            target: target,
            isVoiceLocked: isVoiceLocked,
            sendEnabled: sendEnabled,
            attachDisabled: !store.canSend(target),
            slashCommandsVisible: matches.map(\.name),
            placeholder: composerPlaceholder,
            caption: composerCaptionText
        ))
        #endif
        let layout = composerLayout(showsSlashMenu: !matches.isEmpty)
        layout {
            if isAsleep {
                VStack(alignment: .leading, spacing: 8) {
                    Label(agent.hasSession == false ? "\(agent.name) is sleeping. Start a new session, or send a message to start one."
                                                     : "\(agent.name) is sleeping. Choose how its first message starts.", systemImage: "moon.zzz")
                        .font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
                    CompanionWakeSessionPicker(hasSession: agent.hasSession, selection: Binding(
                        get: { store.wakeMessageChoices[target] }, set: { store.wakeMessageChoices[target] = $0 }))
                        .disabled(store.pendingCommands.contains(target))
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { CompanionWakeButtons(store: store, target: target) }
                        VStack(alignment: .leading, spacing: 8) { CompanionWakeButtons(store: store, target: target) }
                    }
                }
                .padding(12)
                .companionFloatingSurface()
                .accessibilityElement(children: .contain)
            }
            CompanionAttachmentStrip(store: store, target: target)
            if !matches.isEmpty {
                CompanionSlashMenuView(commands: matches, highlighted: min(slashHighlight, matches.count - 1), pick: pickSlashCommand)
                    .layoutValue(key: CompanionComposerFlexibleHeight.self, value: true)
            }
            inputRowLayout {
                HStack(alignment: .bottom, spacing: 6) {
                    // The theme's secondary label keeps the prompt at 4.5:1 on the composer card; the system placeholder
                    // colour followed a light trait on the dark card (1.13:1).
                    TextField(composerPlaceholder, text: composerText, selection: editingSelection,
                              prompt: Text(composerPlaceholder).foregroundStyle(Color(palette.secondaryLabel)), axis: .vertical)
                        // Leave room for attachments and actions above a narrow keyboard. The native field
                        // scrolls to the caret; every line remains in the draft at its normal text size.
                        .lineLimit(1...(dynamicTypeSize.isAccessibilitySize ? (composerFocused ? 1 : 3) : 8))
                        // Size to the text view's own line height. Otherwise one line is laid out ~1.7pt shorter
                        // than its content (20.33 vs 22pt at Large), and the text bobs as it scrolls to the caret.
                        // A grant footer instead offers a bounded height so Review and the actions stay visible.
                        .fixedSize(horizontal: false, vertical: !fitsGrantFooter)
                        .padding(.vertical, (compactHeight ? 6 : 12) - actionInsetFromEditor / 2).padding(.horizontal, 16)
                        // The draft keeps the full text row as it grows; actions stay in their own row below.
                        .frame(minHeight: composerRowHeight - actionInsetFromEditor)
                        .focused($composerFocused)
                        .disabled(isVoiceLocked)
                        .accessibilityLabel(agent.status == .working ? (agent.capabilities.contains(.steer) ? "Steering message" : "Queued message") : "Message")
                        .accessibilityHint(isVoiceLocked
                            ? CompanionDispatcher.voiceCallInlineLockReason
                            : "Runs on your computer. With a hardware keyboard, Return sends, Shift Return inserts a new line, and Command Return also sends.")
                        .accessibilityIdentifier("companion-composer")
                        // Pasted or dropped images join the attachments; text pastes as usual. Added after the
                        // accessibility modifiers so the hook doesn't appear as a second composer element.
                        .background(composerInputHook.accessibilityHidden(true))
                        .onKeyPress(keys: [.upArrow, .downArrow, .tab, .escape], phases: .down, action: slashKey)
                }
                .frame(maxWidth: .infinity)
                HStack(alignment: .bottom, spacing: dynamicTypeSize.isAccessibilitySize ? 2 : 6) {
                    if let limits = attachmentLimits {
                        // Small, left-justified inside the full-width composer card, below the text row
                        // so typed text, placeholder, and multi-line wrapping never overlap or crowd it.
                        CompanionAttachButton(store: store, target: target, limits: limits)
                            .frame(height: actionRowHeight)
                    }
                    chatControls.frame(height: actionRowHeight)
                    Spacer(minLength: 0)
                    if let voiceStart, store.isDispatcher(target),
                       voiceStart.availability.showsCallButton(hostID: target.hostID, enabledLocally: true) {
                        // Voice calls (#1024): only on the Dispatcher, only with the setting on, and only
                        // while its computer says it can take the call (#1061).
                        if let subtitle = voiceStart.availability.callSubtitle(hostID: target.hostID) {
                            VStack {
                                CompanionVoiceMicButton(target: target, name: agent.displayName, action: voiceStart)
                                    .frame(height: actionRowHeight)
                                Text(verbatim: subtitle).font(.caption).foregroundStyle(.secondary)
                            }
                            .disabled(true)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel(Text(verbatim: "Talk to \(agent.displayName). \(subtitle)"))
                            .accessibilityIdentifier("voice-mic")
                        } else {
                            CompanionVoiceMicButton(target: target, name: agent.displayName, action: voiceStart)
                                .frame(height: actionRowHeight)
                        }
                    }
                    HStack(alignment: .bottom, spacing: dynamicTypeSize.isAccessibilitySize ? 0 : 6) {
                        if agent.status == .working {
                            // Interrupt remains a separate confirmed action beside Send, never a replacement for it.
                            Button { confirmCancel = true } label: {
                                Image(systemName: "stop.fill").font(.system(size: 18, weight: .semibold))
                            }
                            .buttonStyle(CompanionComposerActionButtonStyle(isInterrupt: true))
                            .frame(minWidth: 44, maxWidth: dynamicTypeSize.isAccessibilitySize ? 44 : nil, minHeight: 44)
                            .contentShape(.circle)
                            .disabled(!store.canOperate(target) || !agent.capabilities.contains(.cancel) || store.pendingCommands.contains(target))
                            .accessibilityLabel("Interrupt")
                            .accessibilityHint("Asks before interrupting the current turn. Keeps your draft.")
                            .accessibilityIdentifier("companion-interrupt")
                            .frame(height: actionRowHeight)
                        }
                        Button(action: sendMessage) {
                            Image(systemName: agent.status == .working ? "arrow.turn.up.right" : "arrow.up")
                                .font(.system(size: 20, weight: .bold))
                                .frame(width: 30, height: 30)
                        }
                        .buttonStyle(CompanionComposerActionButtonStyle())
                        // Keep Send's 44pt circle and shared row inset at every text size.
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                        .disabled(!sendEnabled)
                        .keyboardShortcut(.return, modifiers: .command)
                        .accessibilityLabel(agent.status == .working ? (agent.capabilities.contains(.steer) ? "Send steering message" : "Queue message") : "Send message")
                        .accessibilityHint(isVoiceLocked
                            ? CompanionDispatcher.voiceCallInlineLockReason
                            : (conversation.isLoading ? "Refreshing the conversation. You can send in a moment." : sendOutcomeHint))
                        .accessibilityIdentifier("companion-send")
                        .frame(height: actionRowHeight)
                    }
                    keyboardDismissButton
                }
                // Equal insets for leading action and Send; keep glass away from the card's
                // bottom corners even when accessibility text uses the compact row.
                .padding(.horizontal, 6)
                .padding(.bottom, actionBottomInset)
            }
            // One native lens for the draft and actions. Its palette-owned appearance keeps
            // the field and keyboard dark with a dark theme, without layering glass controls.
            .companionFloatingSurface()
            #if DEBUG
            // The native editor/region AX frames omit padding. Expose the actual glass-card
            // bounds only to UI tests so edge clearance is measured, not inferred from text.
            .background {
                if ProcessInfo.processInfo.arguments.contains("--ui-testing-fast") {
                    Color.clear
                        .allowsHitTesting(false)
                        .accessibilityElement()
                        .accessibilityLabel("Composer card bounds")
                        .accessibilityValue(compactHeight && !dynamicTypeSize.isAccessibilitySize ? "Compact" : "Regular")
                        .accessibilityIdentifier("companion-composer-card-bounds")
                }
            }
            #endif
            // Images dragged in on iPad join the attachments like pasted ones.
            .onDrop(of: CompanionPastedImages.acceptedTypes, isTargeted: nil) { providers in
                guard !isVoiceLocked else { return false }
                Task { _ = await pasteImages(providers) }
                return true
            }
            composerCaption
        }
        // Large-text controls can extend beyond the 44pt row; retain their keyboard clearance.
        .padding(.horizontal, 16).padding(.vertical, composerVerticalPadding)
        .frame(maxWidth: composerMaximumWidth)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion-composer-region")
        .companionLayoutProbe("companion-composer-region")
        // Opening a Dispatcher chat, and its connection coming or going, asks whether it can take a call (#1061).
        .modifier(CompanionVoiceProbeModifier(availability: voiceStart?.availability,
                                              hostID: store.isDispatcher(target) ? target.hostID : nil,
                                              watched: connection == .connected))
        .confirmationDialog(pendingLevel.map { "Switch to \($0.label)?" } ?? "", isPresented: Binding(get: { pendingLevel != nil }, set: { if !$0 { pendingLevel = nil } }),
                            titleVisibility: .visible, presenting: pendingLevel) { level in
            Button("Switch to \(level.label)") { Task { await store.setLevel(level, target: target) } }
        } message: { level in
            Text(level == .fullAccess
                 ? "\(agent.name) will edit files and run commands without asking you first."
                 : "\(agent.name) will decide for itself what needs your approval.")
        }
        .onAppear {
            #if DEBUG
            CompanionComposerFocusProbe.record?(.appeared, target, composerFocused)
            #endif
            slashHighlight = memory.slashHighlight
            slashDismissedAt = memory.slashDismissedAt
            // A restore/send/external clear can change text while this subtree is unmounted.
            // Drop changed drafts, including canonically equal strings with different UTF-16 offsets.
            selectionRestoration = nil
            restoredSelectionDraft = nil
            if memory.selectionDraft?.utf8.elementsEqual(draft.wrappedValue.utf8) == true, let selection = memory.selection {
                restoredSelectionDraft = draft.wrappedValue
                let range = selection.range(in: draft.wrappedValue)
                composerSelection = range.isEmpty ? TextSelection(insertionPoint: range.lowerBound) : TextSelection(range: range)
                if !range.isEmpty {
                    selectionRestoration = .init(draft: draft.wrappedValue, selection: selection)
                }
            } else { composerSelection = nil }
            memory.selectionDraft = nil
        }
        .onDisappear {
            store.flushDrafts()
            #if DEBUG
            CompanionComposerFocusProbe.record?(.disappeared, target, composerFocused)
            #endif
            memory.selection = CompanionComposerSelection.capture(selectedRange, in: draft.wrappedValue)
            memory.selectionDraft = memory.selection == nil ? nil : draft.wrappedValue
            memory.slashHighlight = slashHighlight
            memory.slashDismissedAt = slashDismissedAt
            composerFocused = false
        }
        #if DEBUG
        .onChange(of: composerFocused) { _, focused in
            CompanionComposerFocusProbe.record?(.focusChanged, target, focused)
        }
        #endif
        .onChange(of: isVoiceLocked) { _, locked in
            if locked && composerFocused { dismissKeyboard() }
        }
        .onChange(of: focusRequests) { _, _ in
            guard !isVoiceLocked else { return }
            #if DEBUG
            CompanionComposerFocusProbe.record?(.focusRequested, target, composerFocused)
            #endif
            // iOS 26 can place an initially nil selection inside the first grapheme on focus.
            // Supply a real String boundary before focusing; retain any existing editing selection.
            if composerSelection == nil {
                composerSelection = TextSelection(insertionPoint: draft.wrappedValue.endIndex)
            }
            composerFocused = true
        }
        .onChange(of: externalDispatcherFocus.request, initial: true) { _, request in
            guard let request, request.target == target else { return }
            if !isVoiceLocked {
                // Match the existing focus path: preserve the draft and any valid editing selection.
                if composerSelection == nil { composerSelection = TextSelection(insertionPoint: draft.wrappedValue.endIndex) }
                composerFocused = true
            }
            externalDispatcherFocus.handled(request.id)
        }
        .onChange(of: dismissals) { _, _ in
            #if DEBUG
            CompanionComposerFocusProbe.record?(.dismissalRequested, target, composerFocused)
            #endif
            // The parent has already cleared focus. Use the caret independently to keep this word closed.
            if let token = caretSlashToken, let commands = agent.slashCommands,
               !CompanionSlashMenu.matches(commands, text: draft.wrappedValue, token: token).isEmpty {
                slashDismissedAt = token.start
            }
            composerFocused = false
        }
        .onChange(of: caretToken?.start) { _, start in if start != slashDismissedAt { slashDismissedAt = nil } }
        .onChange(of: matches.map(\.name)) { slashHighlight = 0 }
        .onChange(of: draft.wrappedValue) { selectionRestoration = nil }
        .onChange(of: restoredSelectionDraft == nil ? nil : CompanionComposerText(text: draft.wrappedValue)) { _, _ in
            guard let restoredSelectionDraft, !restoredSelectionDraft.utf8.elementsEqual(draft.wrappedValue.utf8) else { return }
            composerSelection = TextSelection(insertionPoint: draft.wrappedValue.endIndex)
            self.restoredSelectionDraft = nil
        }
        // Quick refreshes finish before the indicator would appear, so they don't flash.
        .task(id: conversation.isLoading) {
            guard conversation.isLoading else { showRefreshing = false; return }
            guard (try? await AnnexClock.live.sleep(.milliseconds(300))) != nil else { return }
            showRefreshing = true
        }
        .layoutValue(key: CompanionComposerFlexibleHeight.self, value: !matches.isEmpty || fitsGrantFooter)
    }

    /// Keep the full-width draft above one action row at every text size and focus state.
    /// Retain the field subtree; typing does not select a different layout or control placement.
    private var inputRowLayout: AnyLayout {
        // Move the former 4pt inter-row gap below the actions; the editor retains its own text padding.
        AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
    }

    private func composerLayout(showsSlashMenu: Bool) -> AnyLayout {
        !showsSlashMenu
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: compactHeight ? 8 : 10))
            : AnyLayout(CompanionComposerLayout(spacing: compactHeight ? 8 : 10))
    }

    private var composerVerticalPadding: CGFloat { compactHeight && !dynamicTypeSize.isAccessibilitySize ? 4 : 10 }
    private var actionBottomInset: CGFloat { min(6, composerVerticalPadding) }
    // The first 4pt come from the former row gap. Reserve the remaining 2pt from the
    // editor's vertical padding/minimum together, preserving the card's exact height
    // and outer keyboard clearance even in the tight AX XXXL + attachment state.
    private var actionInsetFromEditor: CGFloat { max(0, actionBottomInset - 4) }

    /// Icon-only actions keep a bounded glyph and a full target; the editor and textual labels scale normally.
    private var actionRowHeight: CGFloat { dynamicTypeSize.isAccessibilitySize ? 44 : composerRowHeight }

    @ViewBuilder private var keyboardDismissButton: some View {
        if composerFocused && showsKeyboardDismissButton {
            Button(action: dismissKeyboard) {
                Image(systemName: "keyboard.chevron.compact.down").font(.system(size: 20))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss Keyboard")
            .accessibilityIdentifier("companion-dismiss-keyboard")
            .frame(height: actionRowHeight)
        }
    }

    private var showsDispatcherBehaviorControl: Bool {
        dispatcherBehaviorScope != nil
            && (store.canEditDispatcherSettings(hostID: target.hostID) || displayedBehavior != nil || behaviorLoading || behaviorError != nil)
    }

    /// Keep configuration collapsed while reading as well as editing, independent of the running turn.
    /// Tests can observe the composer's behavior retry action and displayed behavior without mutating production state (#1224).
    #if DEBUG
    @MainActor enum BehaviorProbe {
        static var onRetryAction: (@MainActor (@escaping @MainActor () -> Void) -> Void)?
        static var onDisplayedBehavior: (@MainActor (String?) -> Void)?
    }

    @MainActor enum VoiceLockProbe {
        struct Snapshot: Equatable {
            var target: CompanionTarget
            var isVoiceLocked: Bool
            var sendEnabled: Bool
            var attachDisabled: Bool
            var slashCommandsVisible: [String]
            var placeholder: String
            var caption: String?
        }
        static var onRender: (@MainActor (Snapshot) -> Void)?
    }
    #endif

    @ViewBuilder private var chatControls: some View {
        if store.isDispatcher(target) ? showsDispatcherBehaviorControl : (agent.chatControls != nil || isAsleep) {
            let hasCurrentSettings = loadedModelSettingsKey == modelSettingsKey
            let receipt = modelSettingsIdentity == modelSettingsIdentityKey ? contextReceipt : nil
            let settings = receipt ?? (hasCurrentSettings ? modelSettings : nil)
            let retryBehaviorAction: @MainActor () -> Void = { behaviorRetry += 1 }
            #if DEBUG
            let _ = {
                BehaviorProbe.onRetryAction?(retryBehaviorAction)
                BehaviorProbe.onDisplayedBehavior?(displayedBehavior?.value)
            }()
            #endif
            CompanionChatControlsBar(agentName: agent.name, controls: composerChatControls(settings: settings),
                enabled: store.canChangeChatControls(target) && !isAsleep && !savingContext,
                setLevel: { level in Task { await store.setLevel(level, target: target) } },
                setModel: { model, effort in Task { await store.setModel(model, effort: effort, target: target) } },
                controlTarget: target, isDispatcher: store.isDispatcher(target),
                dispatcherBehavior: displayedBehavior, canSetBehavior: canSetBehavior,
                behaviorLoading: behaviorLoading, behaviorError: behaviorScope == dispatcherBehaviorScope ? behaviorError : nil,
                setBehavior: { value in Task { await saveBehavior(value) } },
                retryBehavior: retryBehaviorAction,
                compact: true, availableHeight: permissionMenuAvailableHeight,
                keyboardVisible: permissionMenuKeyboardVisible, requestLevel: { pendingLevel = $0 },
                modelDifference: agent.modelDifference(from: settings),
                savedModelError: hasCurrentSettings ? savedModelError : nil,
                retrySavedModel: { modelSettingsRetry += 1 },
                contextWindow: settings?.contextWindow,
                sleeping: settings?.sleeping ?? isAsleep,
                canSetContext: !savingContext && connection.canOperate && store.hostMetadata(for: target)?.canSetContextWindow == true
                    && settings?.contextWindow?.canEdit(sleeping: settings?.sleeping ?? false) == true,
                canResetContext: !savingContext && connection.canOperate && store.hostMetadata(for: target)?.canSetContextWindow == true
                    && settings?.contextWindow?.canReset(sleeping: settings?.sleeping ?? false) == true,
                contextLoading: canReadModelSettings && !hasCurrentSettings && receipt == nil,
                contextError: contextSaveError ?? (hasCurrentSettings ? savedModelError : nil),
                setContext: { value in Task { await saveContext(value) } })
                .equatable()
                .task(id: isPrewarming ? nil : modelSettingsKey) { if !isPrewarming { await loadModelSettings() } }
                .task(id: isPrewarming ? nil : behaviorReadKey) { if !isPrewarming { await loadBehavior() } }
                .onChange(of: store.dispatcherSettings(hostID: target.hostID)?.behavior) { _, updated in
                    if let updated, behaviorScope == dispatcherBehaviorScope, !behaviorSaving {
                        behavior = updated
                        behaviorError = nil
                    }
                }
                #if DEBUG
                .background {
                    if CompanionComposerInputFixture.enabled {
                        Color.clear.allowsHitTesting(false).accessibilityElement()
                            .accessibilityLabel("Sample input command evidence")
                            .accessibilityValue("refresh failures: \(CompanionComposerInputFixture.refreshFailures); \(CompanionComposerInputFixture.commandJSON)")
                            .accessibilityIdentifier("companion-input-command-evidence")
                    }
                    if CompanionChatContextFixture.enabled {
                        Color.clear.allowsHitTesting(false).accessibilityElement()
                            .accessibilityLabel("Sample context command evidence")
                            .accessibilityValue("\(CompanionChatContextFixture.commandCount): \(CompanionChatContextFixture.commandJSON); refresh failures: \(CompanionChatContextFixture.failedRefreshReads)")
                            .accessibilityIdentifier("companion-chat-context-command")
                    }
                }
                #endif
        }
    }

    private var dispatcherBehaviorScope: [String]? {
        guard store.isDispatcher(target), let host = store.hostMetadata(for: target),
              host.dispatcherAgentID == target else { return nil }
        return [target.hostID, target.projectID, target.agentID, host.controlEpoch ?? "", host.connection.label,
                String(store.canEditDispatcherSettings(hostID: target.hostID))]
    }

    /// Key for `.task(id:)` driving `loadBehavior()` (#1224). Deliberately omits the cached
    /// `store.dispatcherSettings?.behavior` output so populating the cache does not immediately
    /// trigger a second identical read; external cache updates sync via `.onChange` instead.
    struct BehaviorReadKey: Equatable {
        var scope: [String]?
        var retry: Int
    }
    private var behaviorReadKey: BehaviorReadKey {
        .init(scope: dispatcherBehaviorScope, retry: behaviorRetry)
    }
    private var displayedBehavior: CompanionDispatcherSettings.Behavior? {
        guard dispatcherBehaviorScope != nil else { return nil }
        return behaviorScope == dispatcherBehaviorScope ? behavior : store.dispatcherSettings(hostID: target.hostID)?.behavior
    }
    private var canSetBehavior: Bool {
        dispatcherBehaviorScope != nil && connection.canOperate && store.canEditDispatcherSettings(hostID: target.hostID)
            && displayedBehavior?.editable == true && !behaviorLoading && !behaviorSaving && !store.pendingCommands.contains(target)
    }

    private func loadBehavior() async {
        let scope = dispatcherBehaviorScope
        if behaviorScope != scope {
            behaviorScope = scope
            behaviorGeneration = UUID()
            behavior = scope == nil ? nil : store.dispatcherSettings(hostID: target.hostID)?.behavior
            behaviorError = nil
            behaviorLoading = false
            behaviorSaving = false
        }
        guard scope != nil, !behaviorSaving, connection.canOperate,
              store.canEditDispatcherSettings(hostID: target.hostID) else { return }
        let generation = UUID()
        behaviorGeneration = generation
        behaviorLoading = true
        defer { if behaviorGeneration == generation { behaviorLoading = false } }
        do {
            let settings = try await store.loadDispatcherSettings(hostID: target.hostID)
            guard !Task.isCancelled, dispatcherBehaviorScope == scope, behaviorGeneration == generation,
                  settings.agentID == target.agentID else { return }
            behavior = settings.behavior
            behaviorError = nil
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, dispatcherBehaviorScope == scope, behaviorGeneration == generation else { return }
            // Never replace a confirmed value with a failed refresh's error.
            if behavior == nil { behaviorError = error.localizedDescription }
        }
    }

    private func saveBehavior(_ value: String) async {
        guard canSetBehavior, let current = displayedBehavior, current.value != value,
              current.choices.contains(where: { $0.id == value }), let scope = dispatcherBehaviorScope else { return }
        let generation = UUID()
        behaviorGeneration = generation
        behaviorSaving = true
        behaviorError = nil
        defer {
            if behaviorGeneration == generation { behaviorSaving = false }
        }
        do {
            let receipt = try await store.updateDispatcher(AnnexDispatcherUpdate(behavior: value), hostID: target.hostID)
            guard dispatcherBehaviorScope == scope, behaviorGeneration == generation, receipt.agentID == target.agentID else { return }
            behavior = receipt.behavior
            behaviorScope = scope
            behaviorSaving = false
            // Reconcile later, retaining the authoritative receipt if this read fails.
            behaviorRetry += 1
        } catch {
            guard dispatcherBehaviorScope == scope, behaviorGeneration == generation else { return }
            behaviorError = error.localizedDescription
        }
    }

    private var canReadModelSettings: Bool {
        // Dispatcher composer only exposes Behavior, not agent model/context controls.
        guard !store.isDispatcher(target) else { return false }
        // Context belongs to the saved next-start settings, including while asleep and
        // before a live session has reported a model. This is a read, never a launch.
        return store.canEditSettings(target) && connection.canOperate
    }

    private var modelSettingsIdentityKey: [String] {
        // Read the current catalog even in a suspended task's older View value.
        let current = store.agent(for: target) ?? agent
        return [target.hostID, target.projectID, target.agentID, conversation.sessionID ?? "", current.chatControls?.model ?? "",
                current.chatControls?.startModel ?? "", current.orchestrator ?? "", connection.label, String(canReadModelSettings),
                String(current.status == .sleeping || current.status == .stopped), String(describing: current.isSleepingOnDesktop),
                store.hostMetadata(for: target)?.controlEpoch ?? ""]
    }

    private var modelSettingsKey: [String] {
        modelSettingsIdentityKey + [String(modelSettingsRetry), store.settingsRevisions[target]?.uuidString ?? ""]
    }

    private func loadModelSettings() async {
        let identity = modelSettingsIdentityKey
        if modelSettingsIdentity != identity {
            modelSettingsIdentity = identity
            modelSettingsScopeGeneration = UUID()
            contextReceipt = nil
        }
        let generation = UUID()
        modelSettingsReadGeneration = generation
        modelSettings = nil
        savedModelError = nil
        contextSaveError = nil
        loadedModelSettingsKey = nil
        guard canReadModelSettings else { return }
        let key = modelSettingsKey
        do {
            let settings = try await store.settings(for: target)
            guard !Task.isCancelled, key == modelSettingsKey, generation == modelSettingsReadGeneration else { return }
            modelSettings = settings
            contextReceipt = nil
            loadedModelSettingsKey = key
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, key == modelSettingsKey, generation == modelSettingsReadGeneration else { return }
            // A failed refresh cannot retract a confirmed save receipt. Keep its
            // authoritative value; a successful later read will reconcile it.
            if contextReceipt == nil { savedModelError = error.localizedDescription }
            loadedModelSettingsKey = key
        }
    }

    private func composerChatControls(settings: CompanionAgentSettings?) -> CompanionChatControls {
        var controls = agent.chatControls ?? .init()
        if agent.chatControls == nil {
            controls.level = agent.displayedChatAccess
            controls.effort = agent.session?.effort
            controls.effortReported = agent.session?.effort != nil
        }
        if isAsleep, let settings {
            controls.model = settings.model.value
            controls.models = settings.options.models(for: settings.resolvedOrchestrator).map { .init(id: $0.id, label: $0.label) }
            controls.level = settings.access?.value ?? agent.displayedChatAccess
        }
        return controls
    }

    private var composerMaximumWidth: CGFloat {
        #if DEBUG
        CompanionChatContextFixture.maximumWidth
        #else
        900
        #endif
    }

    private func saveContext(_ value: String?) async {
        guard !savingContext else { return }
        savingContext = true
        contextSaveError = nil
        let identity = modelSettingsIdentityKey
        let scopeGeneration = modelSettingsScopeGeneration
        defer { savingContext = false }
        do {
            let receipt = try await store.setChatContextWindow(value, target: target)
            guard identity == modelSettingsIdentityKey, scopeGeneration == modelSettingsScopeGeneration else { return }
            // The receipt, not the requested choice, is authoritative. Fence any
            // read started by settingsRevisions before installing it, then refresh.
            modelSettingsReadGeneration = UUID()
            contextReceipt = receipt
            modelSettings = receipt
            savedModelError = nil
            loadedModelSettingsKey = modelSettingsKey
            modelSettingsRetry += 1
        } catch {
            guard identity == modelSettingsIdentityKey, scopeGeneration == modelSettingsScopeGeneration else { return }
            contextSaveError = error.localizedDescription
        }
    }

    private var composerInputHook: some View {
        let dismissal: (@MainActor () -> Void)?
        if composerFocused { dismissal = { @MainActor in self.dismissKeyboard() } }
        else { dismissal = nil }
        return CompanionComposerPasteHook(handle: pasteImages, dismissKeyboard: dismissal,
            selectionRestoration: selectionRestoration.flatMap {
                $0.draft.utf8.elementsEqual(draft.wrappedValue.utf8) ? $0 : nil
            }, returnActions: .init(
            canSubmit: { !isVoiceLocked && (returnSlashCommand != nil || sendEnabled) },
            submit: {
                guard !isVoiceLocked else { return }
                if !completeReturnSlashCommand() { sendMessage() }
            },
            completeSlashCommand: {
                guard !isVoiceLocked else { return false }
                return completeReturnSlashCommand()
            }
        ), isDisabled: isVoiceLocked)
    }

    private func completeReturnSlashCommand() -> Bool {
        guard let command = returnSlashCommand else { return false }
        pickSlashCommand(command)
        return true
    }

    private func sendMessage() {
        guard sendEnabled else { return }
        let choice = isAsleep ? store.firstMessageChoice(for: target) : nil
        Task { await store.sendDraft(to: target, wakeChoice: choice) }
    }

    private var showsKeyboardDismissButton: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--companion-preview"),
           ProcessInfo.processInfo.arguments.contains("--companion-preview-assistive-keyboard") { return true }
        #endif
        return voiceOverEnabled || switchControlEnabled
    }

    private func dismissKeyboard() {
        #if DEBUG
        CompanionComposerFocusProbe.record?(.keyboardDismissed, target, composerFocused)
        #endif
        // Keep this word closed on refocus, just like a transcript tap. Input state remains in this subtree.
        if let token = caretSlashToken, let commands = agent.slashCommands,
           !CompanionSlashMenu.matches(commands, text: draft.wrappedValue, token: token).isEmpty {
            slashDismissedAt = token.start
        }
        composerFocused = false
        // Clearing SwiftUI focus alone failed on the retained Dispatcher's empty chat (#264).
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    /// Adds the images among pasted or dropped items, or explains why it can't, and returns which items it used.
    private func pasteImages(_ providers: [NSItemProvider]) async -> [Bool] {
        guard !isVoiceLocked else { return Array(repeating: false, count: providers.count) }
        let limits = attachmentLimits
        let remaining = (limits?.maxCount ?? 0) - (store.attachmentDrafts[target]?.count ?? 0)
        let batch = await CompanionPastedImages.attachments(from: providers, limits: limits, remaining: remaining)
        guard !store.isDispatcherVoiceLocked(target) else { return Array(repeating: false, count: providers.count) }
        store.addAttachments(batch.images, to: target)
        if let problem = batch.problem { store.reportAttachmentProblem(problem, target: target) }
        return batch.tookItem
    }

    private var selectedRange: Range<String.Index>? {
        if case .selection(let range)? = editingSelection.wrappedValue?.indices { return range }
        return nil
    }

    /// The `/word` at the caret while the composer is focused and the session has commands.
    private var slashToken: CompanionSlashToken? { composerFocused ? caretSlashToken : nil }

    /// The `/word` at the caret, focused or not, so a tap on the menu that ends editing still picks. Without a known
    /// caret (before the first edit), the end of the draft.
    private var caretSlashToken: CompanionSlashToken? {
        guard let commands = agent.slashCommands, !commands.isEmpty else { return nil }
        let text = draft.wrappedValue
        let caret: CompanionSlashTokenCache.Caret
        if case .selection(let range)? = composerSelection?.indices {
            caret = .selection(range)
        } else { caret = composerSelection == nil ? .end : .unavailable }
        return slashTokenCache.token(in: text, caret: caret)
    }

    private var slashMatches: [CompanionSlashCommand] { slashMatches(for: slashToken) }

    private func slashMatches(for token: CompanionSlashToken?) -> [CompanionSlashCommand] {
        guard !isVoiceLocked, let token, token.start != slashDismissedAt, let commands = agent.slashCommands else { return [] }
        return CompanionSlashMenu.matches(commands, text: draft.wrappedValue, token: token)
    }

    private var returnSlashCommand: CompanionSlashCommand? {
        let matches = slashMatches
        guard let token = slashToken, !matches.isEmpty else { return nil }
        let command = matches[min(slashHighlight, matches.count - 1)]
        return CompanionSlashMenu.returnPicks(token, highlighted: command) ? command : nil
    }

    /// Replaces the word with `/name ` and leaves the caret after it.
    private func pickSlashCommand(_ command: CompanionSlashCommand) {
        guard !isVoiceLocked, let token = caretSlashToken else { return }
        let picked = CompanionSlashMenu.pick(command, text: draft.wrappedValue, token: token)
        restoredSelectionDraft = nil
        draft.wrappedValue = picked.text
        composerSelection = TextSelection(insertionPoint: picked.text.index(picked.text.startIndex, offsetBy: picked.caret))
        composerFocused = true
    }

    /// Closes the menu for the word being typed. Returns whether a menu was open.
    @discardableResult private func dismissSlashMenu() -> Bool {
        guard !slashMatches.isEmpty, let token = slashToken else { return false }
        slashDismissedAt = token.start
        return true
    }

    /// A hardware keyboard drives the menu like the desktop's: arrows move, Tab picks, Esc closes.
    /// Return completion is shared with the native input hook, not inferred from text changes.
    private func slashKey(_ press: KeyPress) -> KeyPress.Result {
        guard !isVoiceLocked else { return .ignored }
        let matches = slashMatches
        guard !matches.isEmpty else { return .ignored }
        let highlighted = min(slashHighlight, matches.count - 1)
        switch press.key {
        case .downArrow: slashHighlight = (highlighted + 1) % matches.count
        case .upArrow: slashHighlight = (highlighted - 1 + matches.count) % matches.count
        // Picked on the next turn: the text view is still handling the key and would put its own text back.
        case .tab: Task { pickSlashCommand(matches[highlighted]) }
        case .escape: dismissSlashMenu()
        default: return .ignored
        }
        return .handled
    }

    /// The send button with its padding, or one line of text with the field's padding if that is taller.
    private var composerRowHeight: CGFloat { max(compactHeight ? 44 : 48, composerLineHeight + (compactHeight ? 12 : 24)) }

    /// Reserve a caption only for information that changes what sending will do.
    @ViewBuilder private var composerCaption: some View {
        if let caption = composerCaptionText {
            Group {
                if isShowingRefresh {
                    Label {
                        Text(caption)
                    } icon: {
                        Image(systemName: "arrow.trianglehead.2.clockwise")
                            .symbolEffect(.rotate, options: .repeat(.continuous), isActive: !reduceMotion)
                    }
                    .labelStyle(.titleAndIcon)
                } else {
                    Text(caption)
                }
            }
            .font(.caption).foregroundStyle(Color(palette.secondaryLabel))
            .lineLimit(isVoiceLocked || dynamicTypeSize.isAccessibilitySize ? nil : 1)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("companion-composer-caption")
        }
    }

    /// Only for a transcript already on screen: a first load has its own indicator in the transcript.
    private var isShowingRefresh: Bool { showRefreshing && connection != .offline && conversation.isLoading && store.untrackedItemCount(for: target) > 0 }

    private var composerCaptionText: String? {
        if !connection.canOperate { return "Draft saved while you reconnect" }
        if isVoiceLocked { return CompanionDispatcher.voiceCallInlineLockReason }
        // Loading disables Send; say why rather than implying chat is unsupported.
        if isShowingRefresh {
            return "Refreshing… you can send in a moment"
        }
        if conversation.isLoading { return nil }
        if !store.canSend(target) && connection.canOperate && !store.pendingCommands.contains(target) && !conversation.requiresResync {
            return "This computer does not support chat control for this agent yet."
        }
        return defaultCaption
    }

    private var defaultCaption: String? {
        // Steer is already named in the field and Send's hint; queue-only delivery still needs explaining.
        agent.status == .working && !agent.capabilities.contains(.steer) ? "Your message will wait for the next turn." : nil
    }

    private var sendOutcomeHint: String {
        if agent.status == .working {
            return agent.capabilities.contains(.steer) ? "Your direction will be sent to the running agent." : "Your message will wait for the next turn."
        }
        return "Sends your message to \(agent.displayName)."
    }

    /// The desktop's "Message {name}…". Mid-turn, the desktop's send actions name what happens: Steer or Queue.
    private var composerPlaceholder: String {
        if isVoiceLocked { return CompanionDispatcher.voiceCallInlineLockReason }
        let steers = agent.capabilities.contains(.steer)
        if dynamicTypeSize.isAccessibilitySize {
            return agent.status == .working ? (steers ? "Steer…" : "Queue…") : "Message…"
        }
        if agent.status == .working { return steers ? "Steer \(agent.displayName)…" : "Queue a message for \(agent.displayName)…" }
        return agent.slashCommands == nil ? "Message \(agent.displayName)…" : "Message \(agent.displayName)… / for commands"
    }
}

private struct CompanionComposerActionButtonStyle: ButtonStyle {
    var isInterrupt = false
    func makeBody(configuration: Configuration) -> some View { SendCircle(configuration: configuration, isInterrupt: isInterrupt) }

    private struct SendCircle: View {
        let configuration: Configuration
        let isInterrupt: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.companionPalette) private var palette

        var body: some View {
            let tint = isInterrupt ? palette.warning : palette.tint
            configuration.label
                .frame(width: 44, height: 44)
                // label's higher contrast leaves room for rendered sRGB rounding on the neutral disabled card.
                .foregroundStyle(Color(isEnabled ? (isInterrupt ? CompanionPalette.glyph(on: tint) : palette.onTint) : palette.label))
                .background(Color(isEnabled ? tint : palette.card), in: Circle())
                .overlay {
                    Circle().strokeBorder(Color(isEnabled ? tint : palette.separator), lineWidth: 1)
                }
                .contentShape(Circle())
                .scaleEffect(configuration.isPressed ? 0.96 : 1)
        }
    }
}

struct CompanionComposerFlexibleHeight: LayoutValueKey {
    static let defaultValue = false
}

/// Measure fixed controls first, then offer the menu only the remaining keyboard-safe height.
/// The outer activity/composer stack uses the same allocation without remounting the native editor.
struct CompanionComposerLayout: Layout {
    let spacing: CGFloat
    var maximumHeight: CGFloat = .infinity

    private func sizes(proposal: ProposedViewSize, subviews: Subviews) -> [CGSize] {
        var sizes = subviews.map { $0.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) }
        if let flexible = subviews.firstIndex(where: { $0[CompanionComposerFlexibleHeight.self] }) {
            let gaps = CGFloat(max(0, sizes.filter { $0.height > 0 }.count - 1)) * spacing
            let fixedHeight = sizes.indices.filter { $0 != flexible }.reduce(gaps) { $0 + sizes[$1].height }
            let budget = max(0, min(maximumHeight, proposal.height ?? .infinity) - fixedHeight)
            sizes[flexible] = subviews[flexible].sizeThatFits(ProposedViewSize(width: proposal.width, height: budget))
        }
        return sizes
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = sizes(proposal: proposal, subviews: subviews)
        let gaps = CGFloat(max(0, sizes.filter { $0.height > 0 }.count - 1)) * spacing
        return CGSize(width: proposal.width ?? sizes.map(\.width).max() ?? 0,
                      height: sizes.reduce(gaps) { $0 + $1.height })
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = sizes(proposal: ProposedViewSize(width: bounds.width, height: bounds.height), subviews: subviews)
        var y = bounds.minY
        for index in subviews.indices {
            subviews[index].place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: ProposedViewSize(sizes[index]))
            if sizes[index].height > 0 { y += sizes[index].height + spacing }
        }
    }
}

struct CompanionComposerApprovalReviewSelection: Equatable {
    let target: CompanionTarget
    let approvalID: String
    var presentation: CompanionDecisionPresentation? = nil
}

/// Review presentation and actions always resolve the selected request against the current conversation.
/// Kept separate so synthetic event tests exercise the same methods used by the actual sheet buttons.
struct CompanionComposerApprovalReviewSheet: View {
    @Bindable var store: CompanionStore
    let target: CompanionTarget
    @Binding var selection: CompanionComposerApprovalReviewSelection?
    @Environment(\.companionPalette) private var palette

    var currentApproval: CompanionApproval? {
        guard let selection, selection.target == target else { return nil }
        let decisions = store.conversationDecisions(for: target)
        if let presentation = selection.presentation,
           store.hostMetadata(for: target)?.controlEpoch != presentation.epoch
            || decisions.sessionID != presentation.sessionID { return nil }
        return decisions.approvalsByID[selection.approvalID]
    }

    var currentDecision: CompanionPendingDecision? {
        guard let selection, selection.target == target else { return nil }
        let decisions = store.conversationDecisions(for: target)
        if let presentation = selection.presentation {
            guard store.hostMetadata(for: target)?.controlEpoch == presentation.epoch,
                  decisions.sessionID == presentation.sessionID else { return nil }
            return decisions.decisionItems.compactMap { item -> CompanionPendingDecision? in
                switch item {
                case .approval(let approval): .approval(approval)
                case .question(let question): .question(question)
                default: nil
                }
            }.first { $0.id == presentation.decision.id }
        }
        return currentApproval.map(CompanionPendingDecision.approval)
    }

    var queuePosition: String? {
        guard let approval = currentApproval else { return nil }
        return CompanionChatActivity.queuePosition(of: approval, in: store.conversationDecisions(for: target).decisionItems)
    }

    var canRespond: Bool {
        store.canOperate(target) && store.agent(for: target)?.capabilities.contains(.approve) == true
            && !store.pendingCommands.contains(target)
    }

    func close() { selection = nil }

    /// Called inside the UI callback's Task. Do not resolve before enqueueing or remap an old option by ID.
    func respond(to originalRequestID: String, option originalOption: CompanionApprovalOption) async {
        guard selection?.target == target, selection?.approvalID == originalRequestID, let approval = currentApproval else { return }
        await store.respond(approval, option: originalOption, target: target)
    }

    func respond(_ presentation: CompanionDecisionPresentation, option: CompanionApprovalOption) async {
        guard selection?.target == target, selection?.presentation?.decision.id == presentation.decision.id else { return }
        await store.respond(presentation, option: option)
    }

    func answer(_ presentation: CompanionDecisionPresentation, answers: [String: CompanionAnswer]) async {
        guard selection?.target == target, selection?.presentation?.decision.id == presentation.decision.id else { return }
        await store.answer(presentation, answers: answers)
    }

    var body: some View {
        NavigationStack {
            GeometryReader { viewport in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        CompanionDecisionNoticesView(store: store, notices: store.decisionNotices(for: target))
                        if let decision = currentDecision {
                            let presentation = store.decisionPresentation(decision, target: target)
                            switch decision {
                            case .approval(let approval):
                            CompanionApprovalCard(approval: approval, queuePosition: queuePosition,
                                canRespond: canRespond, persistentApprovals: store.canAnswerPersistentApprovals(target),
                                respond: { option in Task {
                                    if selection?.presentation != nil { await respond(presentation, option: option) }
                                    else { await respond(to: approval.id, option: option) }
                                } })
                            case .question(let question):
                                CompanionQuestionCard(question: question,
                                    canRespond: store.canOperate(target) && store.agent(for: target)?.capabilities.contains(.answer) == true
                                        && !store.pendingCommands.contains(target)) { answers in
                                    Task { await answer(presentation, answers: answers) }
                                }
                                .id(question.id)
                                .accessibilityElement(children: .contain)
                                .accessibilityIdentifier("companion-approval-review-question-card")
                            }
                        } else {
                            Text("This approval is no longer available.")
                                .accessibilityIdentifier("companion-approval-review-unavailable")
                        }
                        CompanionNoticeLabel.at(.operation(target), in: store, style: .composerWarning)
                    }
                    .padding()
                    // Keep keyboard-driven detent changes from proposing the error's
                    // ideal text width to the whole card instead of the sheet viewport.
                    .frame(width: viewport.size.width, alignment: .leading)
                }
                .accessibilityIdentifier("companion-approval-review-scroll")
            }
            // The card's Allow and full-event review use the same store.canApprove gate as the transcript.
            .companionContentPreviews(store: store, target: target)
            .navigationTitle(isQuestion ? "Review question" : "Review approval")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark", action: close).companionToolbarClose()
                        .accessibilityIdentifier("companion-approval-review-close")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
    private var isQuestion: Bool {
        if case .question = selection?.presentation?.decision { return true }
        return false
    }
}

/// Independent minimums for the footer's activity policy. Actual activity text is never an input.
nonisolated struct CompanionActivityFloor: Equatable, Sendable {
    var editor: CGFloat
    var line: CGFloat
    static let zero = Self(editor: 0, line: 0)
}

struct CompanionActivityFloorPreference: PreferenceKey {
    static let defaultValue = CompanionActivityFloor.zero
    static func reduce(value: inout CompanionActivityFloor, nextValue: () -> CompanionActivityFloor) {
        let next = nextValue()
        value.editor = max(value.editor, next.editor)
        value.line = max(value.line, next.line)
    }
}

struct CompanionActivityFloorReporter: View {
    @State private var floor = CompanionActivityFloor.zero
    var body: some View {
        Color.clear
            .accessibilityHidden(true).allowsHitTesting(false)
            .onGeometryChange(for: CompanionActivityFloor.self) {
                CompanionActivityFloor(editor: $0.size.height, line: $0.size.width)
            } action: { floor = $0 }
            .preference(key: CompanionActivityFloorPreference.self, value: floor)
    }
}

struct CompanionFooterActivityVisibility<Content: View>: View {
    let status: CompanionAgentStatus
    /// Whether the footer is holding the line's room. Held room follows the same space policy as Working, so a
    /// footer without room for the line never shows it in one state and drops it in the next.
    var reserving = false
    @ViewBuilder var content: Content
    @Environment(\.companionWorkingActivityVisible) private var showsWorkingActivity
    var body: some View {
        VStack(spacing: 0) {
            if (status != .working && !reserving) || showsWorkingActivity { content }
        }
    }
}

/// Place the activity and native composer as before; two hidden measurement slots add no layout/AX area.
/// The editor's zero-height proposal reports its irreducible image/action/one-line floor. Its natural
/// height, capped height, current draft length and activity visibility do not feed the activity policy.
struct CompanionActivityComposerLayout: Layout {
    private struct Sizes {
        let activity: CGSize
        let editor: CGSize
        let floor: CompanionActivityFloor
    }

    private func sizes(_ proposal: ProposedViewSize, _ subviews: Subviews) -> Sizes? {
        guard subviews.count == 4 else { assertionFailure("Activity composer requires four slots"); return nil }
        let width = proposal.width
        let activity = subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil))
        let ideal = subviews[1].sizeThatFits(ProposedViewSize(width: width, height: nil))
        let budget = proposal.height.map { max(0, $0 - activity.height) } ?? .infinity
        let editor = ideal.height <= budget ? ideal
            : subviews[1].sizeThatFits(ProposedViewSize(width: width, height: budget))
        let minimum = subviews[1].sizeThatFits(ProposedViewSize(width: width, height: 0))
        let line = subviews[2].sizeThatFits(.unspecified)
        return Sizes(activity: activity, editor: editor,
                     floor: CompanionActivityFloor(editor: minimum.height, line: line.height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let s = sizes(proposal, subviews) else { return .zero }
        return CGSize(width: proposal.width ?? max(s.activity.width, s.editor.width),
                      height: s.activity.height + s.editor.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let s = sizes(ProposedViewSize(bounds.size), subviews) else { return }
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(s.activity))
        subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + s.activity.height),
                          anchor: .topLeading, proposal: ProposedViewSize(s.editor))
        subviews[2].place(at: bounds.origin, anchor: .topLeading, proposal: .unspecified)
        subviews[3].place(at: bounds.origin, anchor: .topLeading,
                          proposal: ProposedViewSize(width: s.floor.line, height: s.floor.editor))
    }
}
