import AVKit
import SwiftUI

// Voice calls UI (#1024). On by default under Settings > Voice; the call button still shows only when the computer
// offers voice. The voice speaks as the computer's Dispatcher, so every label uses that Dispatcher's name.

enum CompanionVoiceSetting {
    /// The stored key keeps its original name, so a choice made while Voice was experimental carries over.
    static let key = "companion.voice.prototype"
    /// The switch's label, in one place: it matches the desktop's wording.
    static let label = "Voice"
    /// On unless the person turned it off. Only an explicitly stored value overrides this.
    static let defaultValue = true
    /// A stored `true` or `false` is kept as it is; a phone that never touched the switch has nothing stored, which
    /// means on. `bool(forKey:)` alone reads a missing key as off, so presence is checked first.
    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) == nil ? defaultValue : defaults.bool(forKey: key)
    }
    /// For code outside a view; views watch `key` through `@AppStorage` with `defaultValue`.
    static var isEnabled: Bool {
        #if DEBUG
        if CompanionVoiceMockScenario.isRequested { return true }
        #endif
        return isEnabled(in: .standard)
    }
}

/// Starts a voice call with this Dispatcher. Present only when the setting is on.
struct CompanionVoiceStartAction {
    /// Whether a computer can take a call now; a button shows only when it says so (#1061).
    let availability: CompanionVoiceAvailability
    let start: @MainActor (CompanionTarget) -> Void
}

/// Asks the computer whether it can take a call when a screen that offers Call opens, and again when
/// `watched` (the connection or call under it) or the pairing changes. A nil `availability` (voice off on this
/// phone) or `hostID` (not a Dispatcher) asks nothing.
struct CompanionVoiceProbeModifier<Watched: Equatable>: ViewModifier {
    let availability: CompanionVoiceAvailability?
    let hostID: String?
    let watched: Watched

    private struct Key: Equatable {
        let hostID: String?
        let watched: Watched
        let pairing: Int
    }

    func body(content: Content) -> some View {
        let asked = availability == nil ? nil : hostID
        content.task(id: Key(hostID: asked, watched: watched,
                             pairing: asked.flatMap { availability?.pairingRevision(hostID: $0) } ?? 0)) {
            guard let asked else { return }
            availability?.screenOpened(hostID: asked, enabledLocally: true)
        }
    }
}

extension EnvironmentValues {
    @Entry var companionVoiceStart: CompanionVoiceStartAction? = nil
    /// The app's voice controller, for the voice settings.
    @Entry var companionVoiceController: CompanionVoiceController? = nil
    @Entry var companionVoiceReturn: CompanionVoiceReturnAffordance? = nil
    /// Mounted layout tests read the unclipped window frames of the return capsule and the controls it must clear.
    @Entry var companionLayoutProbe: CompanionLayoutProbe? = nil
    /// Negative-control seam: always stack the capsule below the footer, as c5686b68 did. Never set by the app.
    @Entry var companionVoiceReturnForcesStackedPlacement = false
    #if DEBUG
    /// Observes the mounted `CompanionVoiceRouteControl` Speaker button action in hosted tests.
    @Entry var companionVoiceRouteToggleProbe: (@MainActor (@escaping @MainActor () -> Void) -> Void)? = nil
    #endif
}

struct CompanionLayoutProbe {
    let report: @MainActor (String, CGRect) -> Void
    /// A conversation prefixes its frames so stacked and prewarmed chats never alias each other.
    func scoped(_ scope: String) -> CompanionLayoutProbe {
        let report = report
        return .init { id, frame in report("\(scope)/\(id)", frame) }
    }
}

extension View {
    /// Reports this view's window frame to a test-installed probe. Release builds attach nothing.
    func companionLayoutProbe(_ id: String) -> some View {
        #if DEBUG
        modifier(CompanionLayoutProbeModifier(id: id))
        #else
        self
        #endif
    }
}

#if DEBUG
private struct CompanionLayoutProbeModifier: ViewModifier {
    let id: String
    @Environment(\.companionLayoutProbe) private var probe
    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { probe?.report(id, $0) }
    }
}
#endif

struct CompanionVoiceSettingsSection: View {
    @Bindable var store: CompanionStore
    @AppStorage(CompanionVoiceSetting.key) private var enabled = CompanionVoiceSetting.defaultValue
    @Environment(\.companionVoiceController) private var voice

    var body: some View {
        Section {
            Toggle(CompanionVoiceSetting.label, isOn: $enabled)
                .accessibilityIdentifier("settings-voice-calls")
            // Only when the computer offers a voice catalog (DEBUG mock today); otherwise nothing more shows.
            // Group calls (#5189): only while Voice is on.
            if enabled { CompanionVoiceGroupSettingToggle() }
            if enabled, let voice, voice.settings.isAvailable {
                CompanionVoiceChoices(settings: voice.settings, store: store, callInProgress: voice.phase.holdsMicrophone,
                                      hostID: voice.hostID ?? store.hosts.first?.id)
            }
        } header: {
            Text("Voice")
        } footer: {
            Text("Talk with your Dispatcher by voice. Calls start from the waveform button beside Send. The microphone is used only during a call. Your computer keeps the voice service key and starts each call; audio goes from this device straight to the voice service. Approvals still need a tap.")
        }
    }
}

/// Voice service and voice for the next call, plus "Test this voice". The computer supplies every choice.
struct CompanionVoiceChoices: View {
    @Bindable var settings: CompanionVoiceSettingsModel
    @Bindable var store: CompanionStore
    let callInProgress: Bool
    let hostID: String?

    private var dispatcherName: String {
        hostID.flatMap { id in store.hosts.first { $0.id == id }?.dispatcherDisplayName } ?? CompanionDispatcher.name
    }

    var body: some View {
        Group {
            switch settings.state {
            case .unavailable: EmptyView()
            case .loading: ProgressView().frame(maxWidth: .infinity, minHeight: 44)
            case .failed:
                Button("Couldn't load voices from your computer. Try again") { Task { await load() } }
                    .frame(minHeight: 44)
            case .loaded(let catalog):
                Picker("Voice service", selection: Binding(get: { settings.providerID ?? "" }, set: { settings.selectProvider($0) })) {
                    ForEach(catalog.visibleProviders) { provider in
                        Text(provider.isAvailable ? provider.name : "\(provider.name) — \(provider.unavailableReason ?? "unavailable")")
                            .tag(provider.id)
                            .selectionDisabled(!provider.isAvailable)
                    }
                }
                .accessibilityIdentifier("settings-voice-provider")
                if let providerID = settings.providerID {
                    Picker("Voice", selection: Binding(get: { settings.voiceID ?? "" }, set: { settings.selectVoice($0) })) {
                        ForEach(catalog.voices(for: providerID)) { Text($0.name).tag($0.id) }
                    }
                    .accessibilityIdentifier("settings-voice-voice")
                }
                if callInProgress {
                    Text("Changes apply to your next call.").font(.footnote).foregroundStyle(.secondary)
                }
                Button { Task { await test() } } label: {
                    Text("Test this voice").frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .disabled(settings.nextCallVoiceID == nil || settings.intro == .loading || hostID == nil)
                .accessibilityIdentifier("settings-voice-test")
                switch settings.intro {
                case .ready(let text): Text(text).accessibilityIdentifier("settings-voice-intro")
                case .failed: Text("Couldn't test this voice.").foregroundStyle(.secondary)
                case .loading: ProgressView()
                case .idle: EmptyView()
                }
            }
        }
        .task(id: hostID) { await load() }
    }

    private func load() async {
        guard let hostID else { return }
        await settings.load(hostID: hostID)
    }
    /// TODO(contract): the Dispatcher's personality and custom instructions aren't on this device; only its name is used.
    private func test() async {
        guard let hostID else { return }
        await settings.testVoice(hostID: hostID, dispatcherName: dispatcherName, personality: nil)
    }
}

/// The Dispatcher composer's mic button, 44pt like Send.
struct CompanionVoiceMicButton: View {
    let target: CompanionTarget
    let name: String
    let action: CompanionVoiceStartAction
    var body: some View {
        Button { action.start(target) } label: {
            Image(systemName: "waveform").font(.system(size: 18, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tint)
        .accessibilityLabel("Talk to \(name)")
        .accessibilityHint("Starts a voice call with \(name). Approvals still need a tap.")
        .accessibilityIdentifier("voice-mic")
        .companionLayoutProbe("voice-mic")
    }
}

/// Full-screen call UI. It is on screen whenever the mic can capture, except after Minimize or Open in chat;
/// then the return bar stays visible above the app.
struct CompanionVoiceCallView: View {
    @Bindable var voice: CompanionVoiceController
    @Bindable var store: CompanionStore
    /// The Dispatcher being called.
    let target: CompanionTarget?
    /// Opens an agent's chat (full review) while the call continues.
    var openChat: (CompanionTarget) -> Void
    var minimize: () -> Void
    /// Gates Retry, which starts a new call. Without it there is no Retry.
    var availability: CompanionVoiceAvailability? = nil
    var enabled = true
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.companionGroupCall) private var group
    @State private var showsFullTranscript = false

    private var dispatcher: CompanionAgent? { target.flatMap { store.agent(for: $0) } }
    private var name: String { dispatcher?.displayName ?? voice.targetName }
    private var computerName: String { target.flatMap { store.host(for: $0)?.name } ?? "your computer" }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                switch voice.phase {
                case .disclosure: disclosure
                case .failed(let failure): finished(failure.message, failure: failure)
                case .ended(let reason): finished(reason.message, failure: nil, canRetry: reason == .lostConnection)
                default:
                    // Group calls (#5189): the same call, upgraded in place, draws as a group while it has an added participant.
                    if let group, group.showsGroupLayout {
                        CompanionVoiceGroupCallContent(group: group, voice: voice, store: store, openChat: openChat)
                    } else {
                        call
                    }
                }
            }
            // The live call shows the name in its own header, like a phone call; other phases keep the title.
            .navigationTitle(voice.phase.holdsMicrophone ? "" : name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if voice.phase.holdsMicrophone {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Minimize", action: minimize).accessibilityIdentifier("voice-minimize")
                            .accessibilityHint("Keeps the call going and shows the app.")
                    }
                }
            }
        }
        .interactiveDismissDisabled()
        .sheet(isPresented: Binding(get: { group?.sheet != nil }, set: { if !$0 { group?.cancelSheet() } })) {
            if let group {
                CompanionVoiceGroupAddSheet(group: group, currentName: name, currentComputer: computerName)
            }
        }
        .modifier(CompanionVoiceProbeModifier(availability: enabled ? availability : nil, hostID: voice.hostID,
                                              watched: [voice.phase.isFinished, store.hosts.first { $0.id == voice.hostID }?.connection == .connected]))
    }

    private var status: String {
        switch voice.phase {
        case .connecting: "Connecting…"
        case .reconnecting: "Reconnecting…"
        case .live: voice.isHangingUp ? "Hanging up…" : voice.isOnHold ? "On hold" : voice.isInterrupted ? "Paused for another call" : voice.isStandby ? "Standby" : voice.isMuted ? "Muted" : "Live"
        default: ""
        }
    }

    private var constrainedCallLayout: Bool { verticalSizeClass == .compact || dynamicTypeSize.isAccessibilitySize }

    /// The call screen (#1043): a fixed-size Cosmic stage the screen owns, its name and status, then a bounded
    /// transcript area and the controls. The stage's size comes only from the screen's own size, orientation,
    /// text-size class and whether an approval is up (#1065), never from the transcript, so streaming text can't
    /// move, resize or remount it.
    private var call: some View {
        let lines = voice.lines
        // The Dispatcher's own latest reply (never an added participant's words).
        let reply = voice.attention.isEmpty ? nil : lines.last { $0.speaker == .voice && $0.speakerName == nil }
        return GeometryReader { geo in
            let landscape = verticalSizeClass == .compact
            let stage = CompanionVoiceCallStage.size(in: geo.size, landscape: landscape,
                                                    accessibilityText: dynamicTypeSize.isAccessibilitySize,
                                                    approvalPending: !voice.attention.isEmpty)
            let layout = landscape ? AnyLayout(HStackLayout(alignment: .top, spacing: 12))
                                   : AnyLayout(VStackLayout(alignment: .center, spacing: 0))
            layout {
                // Native call layout (#1047): the name and status on top, then the Cosmic hero where a caller's
                // photo would be (the Dispatcher's picture or initials live inside it).
                VStack(spacing: 8) {
                    identity
                    CompanionVoiceCallStage(voice: voice, agent: dispatcher, name: name, size: stage)
                }
                .padding(.top, 4)
                .frame(width: landscape ? stage.width : nil)
                VStack(spacing: 0) {
                    CompanionVoiceCallTranscriptArea(voice: voice, store: store, name: name, lines: lines,
                                                     approvalReplyID: reply?.id, openChat: openChat)
                    // Approval insertion changes the scroll content's height while auto-follow is paused.
                    // Reserve a reply preview outside that viewport: neither card layout nor scroll timing
                    // can move it below the fold. The full line remains in the capped history.
                    if let reply {
                        Text(reply.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .lineLimit(constrainedCallLayout ? 1 : 3, reservesSpace: true)
                            .truncationMode(.head)
                            .accessibilityLabel(reply.text)
                            .padding(.horizontal, 16).padding(.vertical, 8)
                    }
                    Divider()
                    controls.padding(.horizontal, 16).padding(.vertical, 12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showsFullTranscript = true } label: {
                    Label("Transcript", systemImage: "text.bubble").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityIdentifier("voice-full-transcript")
                .accessibilityHint("Shows the call's recent conversation. The call continues.")
            }
        }
        .sheet(isPresented: $showsFullTranscript) {
            CompanionVoiceLiveTranscriptSheet(voice: voice, name: name)
        }
        .onChange(of: voice.phase) { _, phase in
            if phase == .reconnecting { AccessibilityNotification.Announcement("Reconnecting").post() }
            if phase == .live { AccessibilityNotification.Announcement("\(name) is listening").post() }
        }
    }

    /// Name and status in fixed single lines, so a status change never moves what sits below.
    private var identity: some View {
        VStack(spacing: 0) {
            VStack(spacing: 2) {
                Text(name).font(.title2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.6)
                Text([voice.hostName.isEmpty ? nil : "On \(voice.hostName)", status].compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
                    .accessibilityIdentifier("voice-call-status")
            }
            .multilineTextAlignment(.center)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
            .companionLayoutProbe("voice-identity")
            #if DEBUG
            if CompanionVoiceMockScenario.isRequested, let session = voice.sessionID {
                // Mock-only marker so UI tests can prove hide/return keeps the same session.
                Text(session).font(.caption2).foregroundStyle(.clear).frame(height: 1)
                    .accessibilityIdentifier("voice-debug-session")
            }
            #endif
        }
        .padding(.horizontal, 16)
    }

    @ViewBuilder private var controls: some View {
        let style = CompanionVoiceControlStyle.self
        VStack(spacing: 10) {
            let layout = AnyLayout(HStackLayout(alignment: .top, spacing: constrainedCallLayout ? 16 : style.spacing))
            layout {
                if voice.isInterrupted {
                    CompanionVoiceRoundControl(title: "Resume", systemImage: style.resumeIcon, fill: style.neutralFill,
                                               foreground: style.neutralForeground, id: "voice-resume", compact: constrainedCallLayout) { voice.resumeAfterInterruption() }
                        .accessibilityHint("Turns the microphone back on after the other call.")
                } else {
                    // Mute only disables the outgoing mic track; the call carries on.
                    CompanionVoiceRoundControl(title: voice.isMuted ? "Unmute" : "Mute",
                                               systemImage: voice.isMuted ? style.mutedIcon : style.muteIcon,
                                               fill: voice.isMuted ? style.activeFill : style.neutralFill,
                                               foreground: voice.isMuted ? style.activeForeground : style.neutralForeground,
                                               id: "voice-mute", compact: constrainedCallLayout) { voice.toggleMute() }
                        .accessibilityLabel("Mute")
                        .accessibilityValue(voice.isMuted ? "Muted" : "Not muted")
                        .accessibilityAddTraits(voice.isMuted ? [.isToggle, .isSelected] : .isToggle)
                        .accessibilityHint("Turns your microphone off or on. The call continues.")
                }
                // Group calls (#5189): Add sits between Mute and Hang up; never shown with the setting off.
                if let group, group.showsAdd {
                    CompanionVoiceAddControl(group: group, compact: constrainedCallLayout)
                }
                CompanionVoiceRouteControl(route: voice.route, compact: constrainedCallLayout) { voice.setSpeaker($0) }
                CompanionVoiceRoundControl(title: "End", systemImage: style.hangUpIcon, fill: style.hangUpFill,
                                           foreground: style.hangUpForeground, id: "voice-end", compact: constrainedCallLayout) { voice.end() }
                    .accessibilityLabel("End call")
                    .accessibilityHint("Hangs up the call with \(name).")
            }
            #if DEBUG
            if CompanionVoiceMockScenario.isRequested {
                Button { CompanionVoiceMockScenario.mockPath?.change() } label: {
                    Label("Switch network", systemImage: "antenna.radiowaves.left.and.right").frame(minHeight: 44)
                }
                .accessibilityIdentifier("voice-switch-network")
            }
            #endif
        }
        .frame(maxWidth: .infinity)
    }

    private var disclosure: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    CompanionVoiceFace(agent: dispatcher, name: name, size: 56)
                    Text(CompanionVoiceController.disclosureTitle(name: name)).font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                }
                ForEach(Array(CompanionVoiceController.disclosureLines(name: name, computer: computerName).enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•").accessibilityHidden(true)
                        Text(line).fixedSize(horizontal: false, vertical: true)
                    }
                }
                // The microphone is asked for only after Start voice (connect), never before.
                Button { Task { await voice.acceptDisclosure() } } label: {
                    Text("Start voice").frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent).buttonBorderShape(.roundedRectangle(radius: 10))
                .accessibilityIdentifier("voice-disclosure-continue")
                Button { voice.end() } label: { Text("Cancel").frame(maxWidth: .infinity, minHeight: 44) }
                    .buttonStyle(.bordered).buttonBorderShape(.roundedRectangle(radius: 10))
                    .accessibilityIdentifier("voice-disclosure-cancel")
            }
            .padding(20)
        }
    }

    private func finished(_ message: String, failure: CompanionVoiceFailure?, canRetry: Bool = false) -> some View {
        let retryable = (canRetry || CompanionVoiceFailure.offersRetry(failure, canStart: voice.canStart))
            && voice.hostID.map { availability?.showsCall(hostID: $0, enabledLocally: enabled) } == true
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label {
                    Text(message)
                } icon: {
                    if failure == nil { Label("Call ended", systemImage: "phone.down").labelStyle(.iconOnly) }
                    else { Image(systemName: "exclamationmark.triangle") }
                }
                    .font(.headline).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("voice-finished-message")
                if let card = voice.afterCall.card {
                    CompanionVoiceSummaryCard(afterCall: voice.afterCall, card: card, name: name)
                }
                if failure == .microphoneDenied, let url = URL(string: UIApplication.openSettingsURLString) {
                    Link(destination: url) { Text("Open Settings").frame(maxWidth: .infinity, minHeight: 44) }
                        .buttonStyle(.bordered).buttonBorderShape(.roundedRectangle(radius: 10))
                }
                if retryable {
                    Button { Task { await voice.retry() } } label: { Text("Retry").frame(maxWidth: .infinity, minHeight: 44) }
                        .buttonStyle(.bordered).buttonBorderShape(.roundedRectangle(radius: 10))
                        .accessibilityIdentifier("voice-retry")
                }
                Button { voice.dismiss() } label: { Text("Close").frame(maxWidth: .infinity, minHeight: 44) }
                    .buttonStyle(.borderedProminent).buttonBorderShape(.roundedRectangle(radius: 10))
                    .accessibilityIdentifier("voice-close")
            }
            .padding(20)
        }
        .onAppear { AccessibilityNotification.Announcement(message).post() }
    }
}

#if DEBUG
/// Hosted tests observe the call stage's mounts: each mount reports a token that lives as long as that mount's state.
struct CompanionVoiceStageProbe {
    let mounted: @MainActor (UUID) -> Void
    let unmounted: @MainActor (UUID) -> Void
}

extension EnvironmentValues {
    @Entry var companionVoiceStageProbe: CompanionVoiceStageProbe? = nil
    /// Hosted tests inject the renderer's state to watch its clock, seed and palette. Never set by the app.
    @Entry var companionVoiceStageRenderState: CompanionCosmicV2RenderState? = nil
}
#endif

/// The call screen's Cosmic stage (#1043): a fixed frame the call screen owns. Nothing in the transcript feeds its
/// size, so streaming never resizes it, remounts it or restarts its animation clock, seed or palette.
struct CompanionVoiceCallStage: View {
    @Bindable var voice: CompanionVoiceController
    let agent: CompanionAgent?
    let name: String
    let size: CGSize
    #if DEBUG
    @Environment(\.companionVoiceStageProbe) private var probe
    @Environment(\.companionVoiceStageRenderState) private var injectedRenderState
    @State private var mountToken = UUID()
    #endif

    /// The Cosmic renderer draws at most 300 pt tall.
    static let maximumSide: CGFloat = 300

    /// The stage's size from the screen's own geometry and traits only. `approvalPending` keeps #1065's compact
    /// stage, so the latest reply and the card's actions stay on screen.
    static func size(in container: CGSize, landscape: Bool, accessibilityText: Bool, approvalPending: Bool) -> CGSize {
        if approvalPending {
            let side: CGFloat = landscape || accessibilityText ? 48 : 80
            return CGSize(width: landscape ? side * 2.5 : max(0, container.width - 32), height: side)
        }
        if landscape {
            // Beside the transcript and controls: square, leaving room for the name and status under it.
            let side = max(48, min(maximumSide, container.height - 64, container.width * 0.4)).rounded()
            return CGSize(width: side, height: side)
        }
        let share: CGFloat = accessibilityText ? 0.3 : 0.38
        let height = max(120, min(maximumSide, (container.height * share).rounded()))
        return CGSize(width: max(0, container.width - 32), height: height)
    }

    var body: some View {
        // A non-scrolling scroll container gives the renderer its viewport visibility (it pauses offscreen)
        // without the stage ever sitting inside the transcript's scroll.
        ScrollView(.vertical) {
            stage.frame(width: size.width, height: size.height)
        }
        .scrollDisabled(true)
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: size.width, height: size.height)
        .companionLayoutProbe("voice-stage")
        #if DEBUG
        .onAppear { probe?.mounted(mountToken) }
        .onDisappear { probe?.unmounted(mountToken) }
        #endif
    }

    @ViewBuilder private var stage: some View {
        #if DEBUG
        if let injectedRenderState {
            CompanionCosmicV2View(voice: voice, agent: agent, name: name, renderState: injectedRenderState)
        } else {
            CompanionVoiceIndicatorView(voice: voice, agent: agent, name: name)
        }
        #else
        CompanionVoiceIndicatorView(voice: voice, agent: agent, name: name)
        #endif
    }
}

/// The bounded area under the stage: approval cards, then the live transcript. It follows new text from the first
/// line with no gesture (#1059), pauses when the person scrolls up and keeps their place, and resumes once they
/// are back at the bottom. While a card is up, following pauses so the card stays in view (#1065).
struct CompanionVoiceCallTranscriptArea: View {
    @Bindable var voice: CompanionVoiceController
    @Bindable var store: CompanionStore
    let name: String
    let lines: [CompanionVoiceLine]
    let approvalReplyID: Int?
    var openChat: (CompanionTarget) -> Void
    /// Scroll targets are the approval cards' String IDs (lines are tagged "line-<n>"), so `scrollTo(id:)` matches.
    @State private var position = ScrollPosition(idType: String.self)
    @State private var following = true
    @State private var personScrolling = false

    /// Within this distance of the end counts as "at the bottom".
    static let bottomSlack: CGFloat = 24

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                ForEach(voice.attention) { item in
                    CompanionVoiceApprovalCard(voice: voice, store: store, item: item, openChat: openChat)
                        .id(item.id)
                }
                transcript
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            // The cards are direct children here, so `scrollTo(id:)` can find and reveal a late approval.
            .scrollTargetLayout()
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .onScrollPhaseChange { _, phase in
            personScrolling = phase == .interacting || phase == .tracking || phase == .decelerating
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.containerSize.height
                >= geometry.contentSize.height + geometry.contentInsets.bottom - Self.bottomSlack
        } action: { _, atBottom in
            // Only the person's own scrolling pauses following; content growth never does.
            if atBottom { following = true } else if personScrolling { following = false }
        }
        .onChange(of: lines.last?.text) { _, _ in follow() }
        .onChange(of: lines.count) { _, _ in follow() }
        .onChange(of: voice.attention.count) { old, new in
            // A new approval scrolls into view; the call carries on.
            if new > old, let item = voice.attention.last { position.scrollTo(id: item.id, anchor: .top) }
            if new == 0 { following = true; follow() }
        }
        .companionLayoutProbe("voice-transcript-area")
    }

    private func follow() {
        guard following, voice.attention.isEmpty, !lines.isEmpty else { return }
        position.scrollTo(edge: .bottom)
    }

    private var transcript: some View {
        VStack(alignment: .leading, spacing: 12) {
            if lines.isEmpty {
                Text("Talk to \(name). What you say and \(name)'s replies appear here during the call.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(lines) { line in
                CompanionVoiceTranscriptLine(line: line, name: name)
                    // The pinned preview is the single accessible copy while approval is pending.
                    .accessibilityHidden(line.id == approvalReplyID)
                    .id("line-\(line.id)")
            }
        }
        .accessibilityIdentifier("voice-transcript")
    }
}

struct CompanionVoiceTranscriptLine: View {
    let line: CompanionVoiceLine
    let name: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(line.speakerLabel(dispatcherName: name)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(line.text).frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The call's recent conversation (the phone's in-memory call transcript keeps the latest 200 lines). The call carries on underneath;
/// nothing is stored, and the sheet closes when the call ends (its transcript is cleared then).
struct CompanionVoiceLiveTranscriptSheet: View {
    @Bindable var voice: CompanionVoiceController
    let name: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if voice.lines.isEmpty {
                    Text("Nothing said yet.").foregroundStyle(.secondary)
                }
                ForEach(voice.lines) { CompanionVoiceTranscriptLine(line: $0, name: name) }
            }
            .accessibilityIdentifier("voice-full-transcript-sheet")
            .navigationTitle("Transcript")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .onChange(of: voice.phase.holdsMicrophone) { _, holds in if !holds { dismiss() } }
    }
}

/// The Dispatcher's own picture or initials (the shared identity face), without the status dot.
struct CompanionVoiceFace: View {
    let agent: CompanionAgent?
    let name: String
    var size: CGFloat
    var body: some View {
        CompanionIdentityFace(name: agent?.name ?? name, color: agent?.color, emoji: agent?.emoji, icon: agent?.icon, size: size)
            .accessibilityHidden(true)
    }
}

/// `voice.attention`: the pending approval for that agent or Dispatcher helper with its one-off Deny / Allow once,
/// answered through the store's existing tap-only path. Voice never answers it, and answering doesn't touch the call.
struct CompanionVoiceApprovalCard: View {
    @Bindable var voice: CompanionVoiceController
    @Bindable var store: CompanionStore
    let item: CompanionVoiceAttention
    var openChat: (CompanionTarget) -> Void
    @State private var sending = false
    @State private var outcome: String?
    @State private var sawHelperPermission = false

    private var host: CompanionHost? {
        store.hosts.first { $0.id == item.hostID }
    }
    private var resolved: CompanionVoiceAttention.Resolution {
        item.resolve(on: host)
    }
    private var target: CompanionTarget? { resolved.target }
    private var helperPermission: CompanionDispatcherHelperPermission? { resolved.helperPermission }
    private var agentName: String { resolved.agentName }
    private var approval: CompanionApproval? {
        if let target {
            for decision in CompanionPendingDecision.pending(in: store.conversationChrome(for: target).decisionItems) {
                if case .approval(let value) = decision { return value }
            }
            return nil
        }
        return helperPermission?.approval
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(approval.map { "\(agentName) asks: \($0.displayTitle)" } ?? "\(agentName) needs your approval")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: { Image(systemName: "hand.raised.fill") }
                .font(.headline)
            if let summary = approval?.displaySummary, !summary.isEmpty {
                Text(summary).font(.callout).foregroundStyle(.secondary).lineLimit(4)
            }
            if let helperPermission, !helperPermission.canAllow {
                Text(CompanionDispatcherHelperPermission.denyOnlyReason)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("voice-approval-deny-only")
            }
            if let outcome {
                Text(outcome).font(.callout).accessibilityIdentifier("voice-approval-outcome")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { actions }
                VStack(spacing: 10) { actions }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.14), in: .rect(cornerRadius: 14))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice-approval-card")
        .companionLayoutProbe("voice-approval-card")
        .task(id: target) {
            // The card needs that agent's current request, not the transcript tail the phone happens to hold.
            if let target { await store.loadOnOpen(target) }
        }
        .onChange(of: helperPermission != nil, initial: true) { _, present in
            if present { sawHelperPermission = true }
        }
        .onChange(of: approval == nil) { _, gone in
            // Answered here, on the computer or in the chat: the card goes away; the call stays.
            if gone && outcome == nil && (target != nil || sawHelperPermission) && !sending { voice.clearAttention(item) }
        }
    }

    @ViewBuilder private var actions: some View {
        if let helperPermission {
            Button(role: .destructive) { answerHelper(helperPermission, allow: false) } label: {
                Text(helperPermission.denyLabel).frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered).buttonBorderShape(.roundedRectangle(radius: 10))
            .tint(.red)
            .disabled(sending || !store.canAnswer(helperPermission))
            .accessibilityHint("Answers \(agentName)'s request. The call continues.")
            .accessibilityIdentifier("voice-approval-deny")
            if helperPermission.canAllow {
                Button { answerHelper(helperPermission, allow: true) } label: {
                    Text(helperPermission.allowLabel).frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered).buttonBorderShape(.roundedRectangle(radius: 10))
                .tint(.green)
                .disabled(sending || !store.canAnswer(helperPermission))
                .accessibilityHint("Answers \(agentName)'s request. The call continues.")
                .accessibilityIdentifier("voice-approval-allow")
            }
        } else {
            if let approval, let target {
                let options = approval.options.filter { $0.kind == .rejectOnce || $0.kind == .allowOnce }
                    .sorted { $0.kind == .rejectOnce && $1.kind != .rejectOnce }
                ForEach(options) { option in
                    Button(role: option.allows ? nil : .destructive) { answer(approval, option, target) } label: {
                        Text(option.label).frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered).buttonBorderShape(.roundedRectangle(radius: 10))
                    .tint(option.allows ? .green : .red)
                    .disabled(sending)
                    .accessibilityHint("Answers \(agentName)'s request. The call continues.")
                    .accessibilityIdentifier(option.allows ? "voice-approval-allow" : "voice-approval-deny")
                }
            }
            Button { if let target { openChat(target) } } label: {
                Text("Open in chat").frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered).buttonBorderShape(.roundedRectangle(radius: 10))
            .disabled(target == nil)
            .accessibilityHint("Shows the full request. The call continues.")
            .accessibilityIdentifier("voice-approval-open")
        }
    }

    private func answerHelper(_ permission: CompanionDispatcherHelperPermission, allow: Bool) {
        sending = true
        Task {
            await store.answer(permission, allow: allow)
            sending = false
            let stillPending = store.hosts.first { $0.id == permission.hostID }?
                .dispatcherHelperPermissions.contains { $0.slot == permission.slot } == true
            if !stillPending {
                outcome = nil
                voice.clearAttention(item)
            } else {
                let action = CompanionDecisionNotice.Action.helper(permission.slot)
                outcome = store.notices[.helperAnswer(slot: permission.slot)]
                    ?? store.attentionDecisionNotices.last { $0.hostID == permission.hostID && $0.action == action }?.message
                    ?? "\(allow ? permission.allowLabel : permission.denyLabel) could not be sent."
            }
        }
    }

    private func answer(_ approval: CompanionApproval, _ option: CompanionApprovalOption, _ target: CompanionTarget) {
        sending = true
        let presentation = store.decisionPresentation(.approval(approval), target: target)
        Task {
            let result = await store.respond(presentation, option: option)
            sending = false
            switch result {
            case .attempted:
                outcome = nil
                voice.clearAttention(item)
            case .notSent(let reason):
                outcome = "\(option.label) \(reason.detail)"
            }
        }
    }
}

/// System route picker: AirPods, car, other Bluetooth and the built-in routes.
/// After-call card: the computer's summary of this call and its transcript, read on demand. Shown only when the
/// summary source is available (DEBUG mock today); nothing is stored on this device.
struct CompanionVoiceSummaryCard: View {
    @Bindable var afterCall: CompanionVoiceAfterCall
    let card: CompanionVoiceAfterCall.Card
    let name: String
    @State private var showTranscript = false

    private var summaryText: String {
        switch card.summary {
        case .loading, .pending: "\(name) is writing a summary on your computer…"
        case .written(let text): text
        case .unavailable: "No summary for this call. The transcript is still on your computer."
        case .gone: "This call is no longer on your computer."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Call summary").font(.headline)
            Text(summaryText).foregroundStyle(card.summary == .pending || card.summary == .loading ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("voice-summary-text")
            if card.summary != .gone {
                Button { showTranscript = true } label: {
                    Text("View transcript").frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered).buttonBorderShape(.roundedRectangle(radius: 10))
                .accessibilityIdentifier("voice-view-transcript")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.1), in: .rect(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice-summary-card")
        .sheet(isPresented: $showTranscript) {
            CompanionVoiceTranscriptSheet(afterCall: afterCall, name: name)
        }
    }
}

struct CompanionVoiceTranscriptSheet: View {
    @Bindable var afterCall: CompanionVoiceAfterCall
    let name: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                switch afterCall.transcript {
                case .notLoaded, .loading:
                    ProgressView().frame(maxWidth: .infinity)
                case .failed:
                    Text("Couldn't load the transcript from your computer.")
                    Button("Try again") { Task { await afterCall.loadTranscript() } }
                case .loaded(let turns, let next):
                    ForEach(Array(turns.enumerated()), id: \.offset) { _, turn in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(turn.speaker == .person ? "You" : name).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Text(turn.text)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if next != nil {
                        Button("Show more") { Task { await afterCall.loadTranscript() } }
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("voice-transcript-more")
                    }
                }
            }
            .accessibilityIdentifier("voice-transcript-sheet")
            .navigationTitle("Transcript")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task { if afterCall.transcript == .notLoaded { await afterCall.loadTranscript() } }
    }
}

/// Call-control styling in one place. Sizes, colours and icons are placeholders until design supplies them
/// (the desktop uses about 64 px round controls); restyle here, not at call sites. No brand assets.
enum CompanionVoiceControlStyle {
    static let diameter: CGFloat = 72
    /// Large text scales the circles up to this; compact layouts (landscape, accessibility sizes) use `compactDiameter`.
    static let maximumDiameter: CGFloat = 96
    static let compactDiameter: CGFloat = 56
    static let iconSize: CGFloat = 24
    static let spacing: CGFloat = 32
    static let neutralFill = Color.secondary.opacity(0.18)
    static let neutralForeground = Color.primary
    /// A toggled-on control (Muted, Speaker): inverted so the state is visible without colour alone.
    static let activeFill = Color.primary
    static let activeForeground = Color(uiColor: .systemBackground)
    static let hangUpFill = Color.red
    static let hangUpForeground = Color.white
    /// SF Symbol names (not copy), spelled through `systemName(_:)` so they read as symbols.
    static func systemName(_ name: String) -> String { name }
    static let muteIcon = systemName("mic.fill")
    static let mutedIcon = systemName("mic.slash.fill")
    static let hangUpIcon = systemName("phone.down.fill")
    static let resumeIcon = systemName("play.fill")
    static func routeIcon(_ route: CompanionVoiceRoute) -> String {
        switch route {
        case .receiver: CompanionDeviceKind.current.symbol
        case .speaker: systemName("speaker.wave.2.fill")
        case .headphones, .bluetooth: systemName("headphones")
        case .car: systemName("car.fill")
        case .other: systemName("speaker.fill")
        }
    }
}

/// A round call control with its title underneath. The circle scales with Dynamic Type and never drops below 44 pt.
struct CompanionVoiceRoundControl: View {
    let title: String
    let systemImage: String
    let fill: Color
    let foreground: Color
    let id: String
    var compact = false
    let action: () -> Void
    @ScaledMetric(relativeTo: .title2) private var diameter = CompanionVoiceControlStyle.diameter
    @ScaledMetric(relativeTo: .title2) private var iconSize = CompanionVoiceControlStyle.iconSize

    var body: some View {
        Button(action: action) {
            CompanionVoiceRoundFace(title: title, systemImage: systemImage, fill: fill, foreground: foreground,
                                    diameter: compact ? CompanionVoiceControlStyle.compactDiameter : min(diameter, CompanionVoiceControlStyle.maximumDiameter), iconSize: compact ? 24 : iconSize, compact: compact)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier(id)
        .companionLayoutProbe(id)
    }
}

struct CompanionVoiceRoundFace: View {
    let title: String
    let systemImage: String
    let fill: Color
    let foreground: Color
    let diameter: CGFloat
    let iconSize: CGFloat
    var compact = false
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(foreground)
                .frame(width: max(44, diameter), height: max(44, diameter))
                .background(fill, in: .circle)
            if !compact { Text(title).font(.caption).foregroundStyle(.primary).lineLimit(2).multilineTextAlignment(.center) }
        }
        .contentShape(.rect)
    }
}

/// Dependable Speaker toggle plus visible native system route picker (#1045).
/// `AVRoutePickerView` does not expose built-in Speaker under `.playAndRecord` + `.voiceChat`, so the
/// primary round button directly toggles Speaker via `CompanionVoiceController.setSpeaker(_:)` while
/// showing the active route, and the adjacent native `AVRoutePickerView` stays visible and >= 44 pt
/// for AirPods, Bluetooth and car audio.
struct CompanionVoiceRouteControl: View {
    let route: CompanionVoiceRoute
    var compact = false
    let onSetSpeaker: (Bool) -> Void
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #if DEBUG
    @Environment(\.companionVoiceRouteToggleProbe) private var toggleProbe
    #endif
    @ScaledMetric(relativeTo: .title2) private var diameter = CompanionVoiceControlStyle.diameter
    @ScaledMetric(relativeTo: .title2) private var iconSize = CompanionVoiceControlStyle.iconSize

    private var isSpeaker: Bool { route == .speaker }
    private var isExternal: Bool { route == .bluetooth || route == .car || route == .headphones }
    private var device: CompanionDeviceKind { .current }
    private var active: Bool { route != .receiver }

    private var faceTitle: String {
        route == .receiver ? "Speaker" : route.label(for: device)
    }

    private var faceIcon: String {
        isExternal ? CompanionVoiceControlStyle.routeIcon(route) : CompanionVoiceControlStyle.routeIcon(.speaker)
    }

    private var speakerAccessibilityValue: String {
        switch route {
        case .speaker: "On, Speaker"
        case .receiver: "Off, \(route.label(for: device))"
        default: route.label(for: device)
        }
    }

    private var speakerAccessibilityHint: String {
        isSpeaker ? "Returns audio to \(device.displayName) or a connected audio device." : "Switches call audio to Speaker."
    }

    var body: some View {
        let layout = compact || verticalSizeClass == .compact
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 14))
            : AnyLayout(VStackLayout(spacing: 6))
        layout {
            speakerButton
            routePickerButton
        }
    }

    private var speakerButton: some View {
        let style = CompanionVoiceControlStyle.self
        let toggle: @MainActor () -> Void = { onSetSpeaker(!isSpeaker) }
        return Button(action: toggle) {
            CompanionVoiceRoundFace(
                title: faceTitle,
                systemImage: faceIcon,
                fill: active ? style.activeFill : style.neutralFill,
                foreground: active ? style.activeForeground : style.neutralForeground,
                diameter: compact ? CompanionVoiceControlStyle.compactDiameter : min(diameter, CompanionVoiceControlStyle.maximumDiameter),
                iconSize: compact ? 24 : iconSize,
                compact: compact
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isExternal ? "Audio route" : "Speaker")
        .accessibilityValue(speakerAccessibilityValue)
        .accessibilityHint(speakerAccessibilityHint)
        .accessibilityAddTraits(isSpeaker ? [.isToggle, .isSelected] : .isToggle)
        .accessibilityIdentifier("voice-route")
        .companionLayoutProbe("voice-route")
        #if DEBUG
        .onChange(of: route, initial: true) { _, _ in
            toggleProbe?(toggle)
        }
        #endif
    }

    private var routePickerButton: some View {
        CompanionVoiceRoutePicker()
            .frame(width: 44, height: 44)
            .background(CompanionVoiceControlStyle.neutralFill, in: .circle)
    }
}

struct CompanionVoiceRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.prioritizesVideoDevices = false
        view.tintColor = .label
        view.activeTintColor = .systemBlue
        view.accessibilityIdentifier = "voice-route-picker"
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// Root-owned call state injected into the actual navigation stacks, never a root overlay.
struct CompanionVoiceReturnAffordance: Equatable {
    let voice: CompanionVoiceController
    let name: String
    /// Per-call token from `CompanionVoiceController.callInstanceID` so two calls served by
    /// the same controller never share a scope.
    let callID: UUID
    /// Per-presentation token rotated whenever the minimized return capsule hides or resets.
    let presentationID: UUID
    let show: () -> Void
    private let identity: CompanionActionIdentity

    init(voice: CompanionVoiceController,
         name: String,
         callID: UUID? = nil,
         presentationID: UUID = UUID(),
         show: @escaping () -> Void) {
        self.voice = voice
        self.name = name
        self.callID = callID ?? voice.callInstanceID
        self.presentationID = presentationID
        self.show = show
        self.identity = .instance(UUID())
    }

    init(voice: CompanionVoiceController,
         name: String,
         callID: UUID,
         presentationID: UUID,
         identity: UUID,
         show: @escaping () -> Void) {
        self.voice = voice
        self.name = name
        self.callID = callID
        self.presentationID = presentationID
        self.show = show
        self.identity = .bridged(identity)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.voice === rhs.voice
            && lhs.name == rhs.name
            && lhs.callID == rhs.callID
            && lhs.presentationID == rhs.presentationID
            && lhs.identity == rhs.identity
    }
}

/// A bounded capsule in the current stack's bottom safe-area inset, above its tab bar.
struct CompanionVoiceReturnBar: View {
    @Bindable var voice: CompanionVoiceController
    let name: String
    var show: () -> Void
    var body: some View {
        // Leave a 2pt margin around the 44pt minimum on both actions. Window/AX
        // coordinate conversion can round an exactly 44pt frame slightly below 44.
        HStack(spacing: 8) {
            Button(action: show) {
                Label {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(voice.phase == .reconnecting ? "\(name) reconnecting…"
                             : voice.attention.isEmpty ? "Call with \(name)" : "Approval waiting")
                            .lineLimit(1)
                        Text("Return to call").fontWeight(.semibold).lineLimit(1)
                    }
                } icon: {
                    Image(systemName: voice.attention.isEmpty ? "waveform" : "hand.raised.fill")
                }
                .frame(minWidth: 48, minHeight: 48, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("voice-return")
            .companionLayoutProbe("voice-return")
            Button(role: .destructive) { voice.end() } label: {
                Label("End call", systemImage: "phone.down.fill").labelStyle(.iconOnly)
                    .frame(minWidth: 48, minHeight: 48)
                    .contentShape(Rectangle())
                    .foregroundStyle(.red)
            }
            .accessibilityLabel("End call with \(name)")
            .accessibilityIdentifier("voice-return-end")
            .companionLayoutProbe("voice-return-end")
        }
        .font(.subheadline)
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial, in: Capsule())
        .contentShape(Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice-return-pill")
        .companionLayoutProbe("voice-return-pill")
        .padding(.horizontal, 12)
    }
}

/// Where a conversation's bottom bar puts the minimized-call capsule (#1041).
/// Stacked below the footer costs the footer the capsule's height, so it is chosen only when the footer's
/// whole measured content still fits above the capsule. True landscape (compact height), and overflow on a
/// wide regular-height layout, put the capsule beside the footer instead, where it takes width, never height.
/// Narrow portrait always stacks: half its width cannot hold the composer's action row, so an overflowing
/// footer scrolls within the height left above the capsule instead.
struct CompanionVoiceReturnPlacement: Equatable {
    let beside: Bool
    /// Height the footer must leave for a stacked capsule.
    let reservedHeight: CGFloat
    /// Beside the footer the capsule keeps at most half the width; its texts truncate, its 44pt targets stay.
    let capsuleMaximumWidth: CGFloat?
    /// Below this width in regular height, half the width is too narrow for the composer's action row
    /// (up to six 44pt controls with VoiceOver, plus its paddings), so the capsule stacks.
    static let minimumBesideWidth: CGFloat = 680

    /// `footerExceedsStack`: the footer's content is taller than `available.height - capsuleHeight`.
    init(active: Bool, available: CGSize, compactHeight: Bool, capsuleHeight: CGFloat, footerExceedsStack: Bool,
         forcesStacked: Bool = false) {
        let fitsStacked = !compactHeight && !footerExceedsStack
        let roomBeside = compactHeight || available.width >= Self.minimumBesideWidth
        beside = active && !forcesStacked && !fitsStacked && roomBeside
        reservedHeight = active && !beside ? capsuleHeight : 0
        capsuleMaximumWidth = beside ? min(420, max(132, available.width * 0.5)) : nil
    }
}

/// Non-conversation stack roots and pages reserve a bottom safe-area inset for the return capsule.
/// Conversations and Needs you place the capsule inside their own bottom `.safeAreaBar` so the
/// composer, grant footer, and undo banners stack cleanly above it.
struct CompanionVoiceReturnInsetModifier: ViewModifier {
    @Environment(\.companionVoiceReturn) private var voiceReturn
    var active = true

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if active, let voiceReturn {
                CompanionVoiceReturnBar(voice: voiceReturn.voice, name: voiceReturn.name, show: voiceReturn.show)
                    .padding(.vertical, 8)
            }
        }
    }
}

extension View {
    func companionVoiceReturnInset(active: Bool = true) -> some View {
        modifier(CompanionVoiceReturnInsetModifier(active: active))
    }
}

/// Presents the call over the app, offers the mic button to Dispatcher composers while the setting is on,
/// and keeps a return bar visible while the call runs behind the app.
struct CompanionVoiceHost: ViewModifier {
    @Bindable var voice: CompanionVoiceController
    @Bindable var store: CompanionStore
    let enabled: Bool
    @Binding var target: CompanionTarget?
    @Binding var minimized: Bool
    let availability: CompanionVoiceAvailability
    /// Runs on the mic tap. Must not put anything on screen: the tap starts the call (#1061).
    var willStart: () -> Void = {}
    /// Runs once the call is connected (the live app asks for notification permission here, not before).
    var didGoLive: () -> Void = {}
    /// Group calls (#5189). Nil leaves the call screen exactly as before.
    var group: CompanionGroupCallController? = nil
    var groupEnabled: Bool = false
    @State private var coverShown = false
    @State private var returnPresentationID = UUID()

    private var name: String {
        target.flatMap { store.agent(for: $0)?.displayName } ?? voice.targetName
    }

    func body(content: Content) -> some View {
        #if DEBUG
        let _ = CompanionAppRootBuildProbe.recordVoiceHostBody?()
        #endif
        let showingVoiceReturn = voice.phase.holdsMicrophone && minimized
        let activeCallID = voice.callInstanceID
        let activePresentationID = returnPresentationID
        let presentationBinding = $returnPresentationID
        let minimizedBinding = $minimized
        content
            .environment(\.companionVoiceStart, enabled ? CompanionVoiceStartAction(availability: availability) { requested in
                guard !voice.phase.holdsMicrophone else { minimized = false; return }
                target = requested; minimized = false
                returnPresentationID = UUID()
                willStart()
                let host = store.hosts.first { $0.id == requested.hostID }
                let agentName = store.agent(for: requested)?.displayName ?? host?.dispatcherDisplayName ?? CompanionDispatcher.name
                let hostName = host?.name ?? ""
                Task { await voice.start(hostID: requested.hostID, hostName: hostName, targetName: agentName) }
            } : nil)
            .fullScreenCover(isPresented: Binding(get: { coverShown }, set: { if !$0 { minimized = true } })) {
                CompanionVoiceCallView(voice: voice, store: store, target: target,
                                       openChat: { chat in minimized = true; store.selection = chat },
                                       minimize: { minimized = true },
                                       availability: availability, enabled: enabled)
                    .environment(\.companionGroupCall, group)
            }
            .environment(\.companionVoiceReturn, showingVoiceReturn
                ? CompanionVoiceReturnAffordance(
                    voice: voice,
                    name: name,
                    callID: activeCallID,
                    presentationID: activePresentationID,
                    show: {
                        guard voice.callInstanceID == activeCallID,
                              presentationBinding.wrappedValue == activePresentationID,
                              voice.phase.holdsMicrophone,
                              minimizedBinding.wrappedValue else { return }
                        minimizedBinding.wrappedValue = false
                    }
                ) : nil)
            .environment(\.companionVoiceController, voice)
            // A rename during the call reaches the call screen and the system call UI, like the chat header.
            .onChange(of: name) { _, renamed in voice.updateTargetName(renamed) }
            .onChange(of: enabled) { _, on in if !on { group?.settingDisabled(); voice.settingDisabled() } }
            .onChange(of: groupEnabled) { _, on in if !on { group?.settingDisabled() } }
            .onChange(of: voice.phase) { _, phase in if phase == .live { didGoLive() } }
            .onChange(of: voice.phase.isFinished) { _, finished in
                // Show how the call ended even if it was running behind the app.
                if finished { minimized = false }
            }
            .onChange(of: showingVoiceReturn) { _, showing in
                if !showing { returnPresentationID = UUID() }
            }
            .onChange(of: voice.callInstanceID) { _, _ in
                returnPresentationID = UUID()
            }
            .onChange(of: voice.isPresented, initial: true) { _, presented in
                // The person's End returns straight to idle (#1070): nothing to return to, so no capsule is
                // left minimized for the next call.
                if !presented {
                    minimized = false
                    returnPresentationID = UUID()
                }
                // A call starting or ending swaps the screen at once, like a phone call: no slide-in on connect
                // and no slide-out after End (#1047).
                syncCover(animated: false)
            }
            .onChange(of: minimized) { _, _ in syncCover(animated: true) }
    }

    /// Minimize and Return keep the system's cover animation; starting and ending a call don't.
    private func syncCover(animated: Bool) {
        let show = voice.isPresented && !minimized
        guard show != coverShown else { return }
        if animated { coverShown = show; return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { coverShown = show }
    }
}
