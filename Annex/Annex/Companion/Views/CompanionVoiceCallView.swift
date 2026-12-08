import AVKit
import SwiftUI

// Voice prototype UI (#1024). Off by default behind Settings > Experimental > Voice (prototype).
// The voice speaks as the computer's Dispatcher, so every label uses that Dispatcher's name.

enum CompanionVoiceSetting {
    static let key = "companion.voice.prototype"
}

/// Starts a voice call with this Dispatcher. Present only when the setting is on.
struct CompanionVoiceStartAction {
    let start: @MainActor (CompanionTarget) -> Void
}

extension EnvironmentValues {
    @Entry var companionVoiceStart: CompanionVoiceStartAction? = nil
}

struct CompanionVoiceSettingsSection: View {
    @AppStorage(CompanionVoiceSetting.key) private var enabled = false
    var body: some View {
        Section {
            Toggle("Voice (prototype)", isOn: $enabled)
                .accessibilityIdentifier("settings-voice-prototype")
        } header: {
            Text("Experimental")
        } footer: {
            Text("Adds a microphone button to your Dispatcher. Your computer keeps the voice service key and starts each call; audio goes from this device straight to the voice service. Approvals still need a tap.")
        }
    }
}

/// The Dispatcher composer's mic button, 44pt like Send.
struct CompanionVoiceMicButton: View {
    let target: CompanionTarget
    let name: String
    let action: CompanionVoiceStartAction
    var body: some View {
        Button { action.start(target) } label: {
            Image(systemName: "mic.fill").font(.system(size: 18, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tint)
        .accessibilityLabel("Talk to \(name)")
        .accessibilityHint("Starts a voice call with \(name). Approvals still need a tap.")
        .accessibilityIdentifier("voice-mic")
    }
}

/// Full-screen call UI. It is on screen whenever the mic can capture, except after Hide or Open in chat;
/// then the return bar stays visible above the app.
struct CompanionVoiceCallView: View {
    @Bindable var voice: CompanionVoiceController
    @Bindable var store: CompanionStore
    /// The Dispatcher being called.
    let target: CompanionTarget?
    /// Opens an agent's chat (full review) while the call continues.
    var openChat: (CompanionTarget) -> Void
    var minimize: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var dispatcher: CompanionAgent? { target.flatMap { store.agent(for: $0) } }
    private var name: String { dispatcher?.displayName ?? voice.targetName }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                switch voice.phase {
                case .disclosure: disclosure
                case .failed(let failure): finished(failure.message, failure: failure)
                case .ended(let reason): finished(reason.message, failure: nil, canRetry: reason == .lostConnection)
                default: call
                }
            }
            .navigationTitle(name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if voice.phase.holdsMicrophone {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Hide", action: minimize).accessibilityIdentifier("voice-minimize")
                            .accessibilityHint("Keeps the call going and shows the app.")
                    }
                }
            }
        }
        .interactiveDismissDisabled()
    }

    private var status: String {
        switch voice.phase {
        case .connecting: "Connecting…"
        case .reconnecting: "Reconnecting…"
        case .live: voice.isInterrupted ? "Paused for another call" : voice.isStandby ? "Standby" : voice.isMuted ? "Muted" : "Live"
        default: ""
        }
    }

    private var call: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 12) {
                        CompanionVoiceAvatar(voice: voice, agent: dispatcher, name: name)
                            .padding(.top, 12)
                        VStack(spacing: 2) {
                            Text(name).font(.title3.weight(.semibold))
                            Text([voice.hostName.isEmpty ? nil : "On \(voice.hostName)", status].compactMap { $0 }.joined(separator: " · "))
                                .font(.subheadline).foregroundStyle(.secondary)
                                .accessibilityIdentifier("voice-call-status")
                        }
                        .multilineTextAlignment(.center)
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.updatesFrequently)
                        ForEach(voice.attention) { item in
                            CompanionVoiceApprovalCard(voice: voice, store: store, item: item, openChat: openChat)
                                .id(item.id)
                        }
                        transcript
                    }
                    .padding(.horizontal, 16).padding(.bottom, 12)
                }
                .onChange(of: voice.lines.last?.text) { _, _ in
                    guard voice.attention.isEmpty, let last = voice.lines.last else { return }
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
                .onChange(of: voice.attention.count) { old, new in
                    // A new approval scrolls into view by the avatar; the call carries on.
                    if new > old, let item = voice.attention.last { proxy.scrollTo(item.id, anchor: .center) }
                }
            }
            Divider()
            controls.padding(.horizontal, 16).padding(.vertical, 12)
        }
        .onChange(of: voice.phase) { _, phase in
            if phase == .reconnecting { AccessibilityNotification.Announcement("Reconnecting").post() }
            if phase == .live { AccessibilityNotification.Announcement("\(name) is listening").post() }
        }
    }

    private var transcript: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            if voice.lines.isEmpty {
                Text("Talk to \(name). What you say and \(name)'s replies appear here during the call.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(voice.lines) { line in
                VStack(alignment: .leading, spacing: 2) {
                    Text(line.speaker == .person ? "You" : name).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(line.text).frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)
                .id(line.id)
            }
        }
        .accessibilityIdentifier("voice-transcript")
    }

    @ViewBuilder private var controls: some View {
        let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            if voice.isInterrupted {
                control("Resume", systemImage: "play.fill", id: "voice-resume") { voice.resumeAfterInterruption() }
            } else {
                control(voice.isMuted ? "Unmute" : "Mute", systemImage: voice.isMuted ? "mic.slash.fill" : "mic.fill", id: "voice-mute") { voice.toggleMute() }
            }
            // The system picker lists iPhone, Speaker, AirPods and car audio.
            HStack(spacing: 6) {
                CompanionVoiceRoutePicker().frame(width: 28, height: 28).accessibilityHidden(true)
                Text("Route")
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Color.secondary.opacity(0.15), in: .rect(cornerRadius: 10))
            .overlay { CompanionVoiceRoutePicker().opacity(0.02) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Route")
            .accessibilityValue(voice.route.label)
            .accessibilityHint("Choose iPhone, Speaker, AirPods or car audio.")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("voice-route")
            control("End", systemImage: "phone.down.fill", id: "voice-end", role: .destructive) { voice.end() }
            #if DEBUG
            if CompanionVoiceMockScenario.isRequested {
                control("Switch network", systemImage: "antenna.radiowaves.left.and.right", id: "voice-switch-network") {
                    CompanionVoiceMockScenario.mockPath?.change()
                }
            }
            #endif
        }
    }

    private func control(_ title: String, systemImage: String, id: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Label(title, systemImage: systemImage).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered).buttonBorderShape(.roundedRectangle(radius: 10))
        .tint(role == .destructive ? .red : nil)
        .accessibilityIdentifier(id)
    }

    private var disclosure: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    CompanionVoiceFace(agent: dispatcher, name: name, size: 56)
                    Text("Talk to \(name)").font(.title3.weight(.semibold))
                }
                Text(CompanionVoiceController.disclosureText)
                Text("This is a prototype. \(name) answers in its own voice session on your computer's voice service account.").foregroundStyle(.secondary)
                Button { Task { await voice.acceptDisclosure() } } label: {
                    Text("Start call").frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent).buttonBorderShape(.roundedRectangle(radius: 10))
                .accessibilityIdentifier("voice-disclosure-continue")
                Button { voice.end() } label: { Text("Not now").frame(maxWidth: .infinity, minHeight: 44) }
                    .buttonStyle(.bordered).buttonBorderShape(.roundedRectangle(radius: 10))
                    .accessibilityIdentifier("voice-disclosure-cancel")
            }
            .padding(20)
        }
    }

    private func finished(_ message: String, failure: CompanionVoiceFailure?, canRetry: Bool = false) -> some View {
        let retryable = canRetry || {
            switch failure {
            case .network?, .unknown?, .sessionGone?, .resumeRefused?, .renegotiateUnsupported?, .audioUnavailable?: true
            case .rateLimited?: voice.canStart
            default: false
            }
        }()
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

/// Avatar with an activity ring in the Dispatcher's colour. The ring follows the remote audio level while it
/// talks, with faint outer rings; under Reduce Motion it only changes opacity, without scaling.
struct CompanionVoiceAvatar: View {
    @Bindable var voice: CompanionVoiceController
    let agent: CompanionAgent?
    let name: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 112
    @State private var level: Double = 0

    var body: some View {
        let color = Color(CompanionIdentityColor.agentRGB(agent?.color))
        let speaking = level > 0.05
        ZStack {
            if !reduceMotion {
                ForEach(0..<2) { ring in
                    Circle().stroke(color.opacity(speaking ? 0.18 - Double(ring) * 0.07 : 0), lineWidth: 2)
                        .frame(width: size + 28 + CGFloat(ring) * 22, height: size + 28 + CGFloat(ring) * 22)
                        .scaleEffect(1 + level * (0.08 + Double(ring) * 0.05))
                }
            }
            Circle().stroke(color.opacity(voice.phase == .live ? 0.35 + level * 0.65 : 0.25), lineWidth: 4 + (reduceMotion ? 0 : level * 4))
                .frame(width: size + 14, height: size + 14)
                .scaleEffect(reduceMotion ? 1 : 1 + level * 0.06)
            CompanionVoiceFace(agent: agent, name: name, size: size)
        }
        .frame(width: size + 80, height: size + 80)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: level)
        .accessibilityElement()
        .accessibilityLabel(name)
        .accessibilityValue(speaking ? "Talking" : "Listening")
        .accessibilityIdentifier("voice-avatar")
        .task(id: voice.phase == .live) {
            guard voice.phase == .live else { level = 0; return }
            while !Task.isCancelled {
                level = await voice.remoteAudioLevel()
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            level = 0
        }
    }
}

/// `voice.attention`: the pending approval for that agent with its one-off Deny / Allow once, answered through
/// the store's existing tap-only path. Voice never answers it, and answering doesn't touch the call.
struct CompanionVoiceApprovalCard: View {
    @Bindable var voice: CompanionVoiceController
    @Bindable var store: CompanionStore
    let item: CompanionVoiceAttention
    var openChat: (CompanionTarget) -> Void
    @State private var sending = false
    @State private var outcome: String?

    private var target: CompanionTarget? {
        store.hosts.first { $0.id == item.hostID }?.allAgents.first { $0.id.agentID == item.agentID }?.id
    }
    private var agentName: String {
        target.flatMap { store.agent(for: $0)?.displayName } ?? item.agentID
    }
    private var approval: CompanionApproval? {
        guard let target else { return nil }
        for decision in CompanionPendingDecision.pending(in: store.conversationChrome(for: target).decisionItems) {
            if case .approval(let value) = decision { return value }
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(approval.map { "\(agentName) asks: \($0.title ?? $0.toolName)" } ?? "\(agentName) needs your approval")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: { Image(systemName: "hand.raised.fill") }
                .font(.headline)
            if let summary = approval?.summary, !summary.isEmpty {
                Text(summary).font(.callout).foregroundStyle(.secondary).lineLimit(4)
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
        .task(id: target) {
            // The card needs that agent's current request, not the transcript tail the phone happens to hold.
            if let target { await store.loadOnOpen(target) }
        }
        .onChange(of: approval == nil) { _, gone in
            // Answered here, on the computer or in the chat: the card goes away; the call stays.
            if gone && outcome == nil && target != nil && !sending { voice.clearAttention(item) }
        }
    }

    @ViewBuilder private var actions: some View {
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
struct CompanionVoiceRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.prioritizesVideoDevices = false
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// Shown above the app while a call continues behind the app (Hide, or Open in chat).
struct CompanionVoiceReturnBar: View {
    @Bindable var voice: CompanionVoiceController
    let name: String
    var show: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Button(action: show) {
                Label(voice.phase == .reconnecting ? "\(name) call reconnecting… Return to call"
                      : voice.attention.isEmpty ? "Call with \(name). Return to call" : "Approval waiting. Return to call",
                      systemImage: voice.attention.isEmpty ? "waveform" : "hand.raised.fill")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .accessibilityIdentifier("voice-return")
            Button(role: .destructive) { voice.end() } label: {
                Label("End call", systemImage: "phone.down.fill").labelStyle(.iconOnly).frame(width: 44, height: 44)
            }
            .accessibilityLabel("End call with \(name)")
            .accessibilityIdentifier("voice-return-end")
        }
        .padding(.horizontal, 12)
        .background(.regularMaterial, in: .rect(cornerRadius: 12))
        .padding(.horizontal, 12)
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
    /// Runs on the mic tap, before the call starts (notification permission in the live app).
    var willStart: () -> Void = {}

    private var name: String {
        target.flatMap { store.agent(for: $0)?.displayName } ?? voice.targetName
    }

    func body(content: Content) -> some View {
        content
            .environment(\.companionVoiceStart, enabled ? CompanionVoiceStartAction { requested in
                guard !voice.phase.holdsMicrophone else { minimized = false; return }
                target = requested; minimized = false
                willStart()
                let host = store.hosts.first { $0.id == requested.hostID }
                let agentName = store.agent(for: requested)?.displayName ?? host?.dispatcherDisplayName ?? CompanionDispatcher.name
                let hostName = host?.name ?? ""
                Task { await voice.start(hostID: requested.hostID, hostName: hostName, targetName: agentName) }
            } : nil)
            .fullScreenCover(isPresented: Binding(get: { voice.isPresented && !minimized }, set: { if !$0 { minimized = true } })) {
                CompanionVoiceCallView(voice: voice, store: store, target: target,
                                       openChat: { chat in minimized = true; store.selection = chat },
                                       minimize: { minimized = true })
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if voice.phase.holdsMicrophone && minimized {
                    CompanionVoiceReturnBar(voice: voice, name: name, show: { minimized = false })
                }
            }
            .onChange(of: enabled) { _, on in if !on { voice.settingDisabled() } }
            .onChange(of: voice.phase.isFinished) { _, finished in
                // Show how the call ended even if it was running behind the app.
                if finished { minimized = false }
            }
    }
}
