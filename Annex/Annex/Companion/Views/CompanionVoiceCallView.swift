import AVKit
import SwiftUI

// Voice prototype UI (#1024). Off by default behind Settings > Experimental > Voice (prototype).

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
            Text("Adds a microphone button to the Dispatcher. Your computer keeps the voice service key and starts each call; audio goes from this phone straight to the voice service. Approvals still need a tap.")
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
        .accessibilityHint("Starts a voice call. Your computer starts the call; approvals still need a tap.")
        .accessibilityIdentifier("voice-mic")
    }
}

/// Full-screen call UI. It is always on screen while the mic can capture, except when the person chose
/// Review for an approval; then the return bar stays visible above the app.
struct CompanionVoiceCallView: View {
    @Bindable var voice: CompanionVoiceController
    var agentName: (CompanionVoiceAttention) -> String
    var review: (CompanionVoiceAttention) -> Void
    var minimize: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                switch voice.phase {
                case .disclosure: disclosure
                case .failed(let failure): finished(failure.message, failure: failure)
                case .ended(let reason): finished(reason.message, failure: nil)
                default: call
                }
            }
            .navigationTitle(voice.targetName)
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
            VStack(spacing: 4) {
                Text(voice.hostName.isEmpty ? "On your computer" : "On \(voice.hostName)")
                    .font(.subheadline).foregroundStyle(.secondary)
                Text(status).font(.headline)
                    .accessibilityIdentifier("voice-call-status")
                    .accessibilityAddTraits(.updatesFrequently)
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .combine)
            Divider()
            transcript
            ForEach(voice.attention) { item in
                attentionRow(item)
            }
            Divider()
            controls.padding(.horizontal, 16).padding(.vertical, 12)
        }
        .onChange(of: voice.phase) { _, phase in
            if phase == .reconnecting { AccessibilityNotification.Announcement("Reconnecting").post() }
            if phase == .live { AccessibilityNotification.Announcement("Call is live").post() }
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if voice.lines.isEmpty {
                        Text("Start talking. What you say and the replies appear here.")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(voice.lines) { line in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(line.speaker == .person ? "You" : voice.targetName).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Text(line.text).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .accessibilityElement(children: .combine)
                        .id(line.id)
                    }
                }
                .padding(16)
            }
            .accessibilityIdentifier("voice-transcript")
            .onChange(of: voice.lines.last?.text) { _, _ in
                if let last = voice.lines.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
    }

    private func attentionRow(_ item: CompanionVoiceAttention) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { attentionText(item); Spacer(minLength: 0); reviewButton(item) }
            VStack(alignment: .leading, spacing: 8) { attentionText(item); reviewButton(item) }
        }
        .padding(12)
        .background(.orange.opacity(0.15), in: .rect(cornerRadius: 12))
        .padding(.horizontal, 16).padding(.bottom, 8)
        .accessibilityElement(children: .contain)
    }

    private func attentionText(_ item: CompanionVoiceAttention) -> some View {
        Label("\(agentName(item)) needs your approval", systemImage: "hand.raised.fill")
            .fixedSize(horizontal: false, vertical: true)
    }

    private func reviewButton(_ item: CompanionVoiceAttention) -> some View {
        Button("Review") { review(item) }
            .buttonStyle(.borderedProminent).buttonBorderShape(.roundedRectangle(radius: 10))
            .frame(minHeight: 44)
            .accessibilityHint("Opens the request. Voice can't approve or deny.")
            .accessibilityIdentifier("voice-attention-review")
    }

    @ViewBuilder private var controls: some View {
        let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            if voice.isInterrupted {
                control("Resume", symbol: "play.fill", id: "voice-resume") { voice.resumeAfterInterruption() }
            } else {
                control(voice.isMuted ? "Unmute" : "Mute", symbol: voice.isMuted ? "mic.slash.fill" : "mic.fill", id: "voice-mute") { voice.toggleMute() }
            }
            control(voice.route == .speaker ? "Speaker on" : "Speaker", symbol: voice.route == .speaker ? "speaker.wave.3.fill" : "speaker.fill",
                    id: "voice-speaker") { voice.setSpeaker(voice.route != .speaker) }
                .accessibilityValue(voice.route == .speaker ? "On" : "Off, \(voice.route.label)")
            CompanionVoiceRoutePicker()
                .frame(minWidth: 44, maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : 60, minHeight: 44)
                .accessibilityLabel("Audio route")
                .accessibilityValue(voice.route.label)
                .accessibilityIdentifier("voice-route")
            control("End", symbol: "phone.down.fill", id: "voice-end", role: .destructive) { voice.end() }
            #if DEBUG
            if CompanionVoiceMockScenario.isRequested {
                control("Switch network", symbol: "antenna.radiowaves.left.and.right", id: "voice-switch-network") {
                    CompanionVoiceMockScenario.mockPath?.change()
                }
            }
            #endif
        }
    }

    private func control(_ title: String, symbol: String, id: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Label(title, systemImage: symbol).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered).buttonBorderShape(.roundedRectangle(radius: 10))
        .tint(role == .destructive ? .red : nil)
        .accessibilityIdentifier(id)
    }

    private var disclosure: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label("Voice with \(voice.targetName)", systemImage: "waveform").font(.title3.weight(.semibold))
                Text(CompanionVoiceController.disclosureText)
                Text("This is a prototype. Calls use your computer's voice service account.").foregroundStyle(.secondary)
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

    private func finished(_ message: String, failure: CompanionVoiceFailure?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label(message, systemImage: failure == nil ? "phone.down" : "exclamationmark.triangle")
                    .font(.headline).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("voice-finished-message")
                if failure == .microphoneDenied, let url = URL(string: UIApplication.openSettingsURLString) {
                    Link(destination: url) { Text("Open Settings").frame(maxWidth: .infinity, minHeight: 44) }
                        .buttonStyle(.bordered).buttonBorderShape(.roundedRectangle(radius: 10))
                }
                if !voice.lines.isEmpty {
                    ForEach(voice.lines) { line in
                        Text("\(line.speaker == .person ? "You" : voice.targetName): \(line.text)").font(.callout)
                    }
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

/// System route picker: AirPods, car, other Bluetooth and the built-in routes.
struct CompanionVoiceRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.prioritizesVideoDevices = false
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// Shown above the app while a call continues behind an approval review.
struct CompanionVoiceReturnBar: View {
    @Bindable var voice: CompanionVoiceController
    var show: () -> Void
    var body: some View {
        HStack(spacing: 12) {
            Button(action: show) {
                Label(voice.phase == .reconnecting ? "Call reconnecting… Return to call" : "Call with \(voice.targetName). Return to call",
                      systemImage: "waveform")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .accessibilityIdentifier("voice-return")
            Button(role: .destructive) { voice.end() } label: {
                Image(systemName: "phone.down.fill").frame(width: 44, height: 44)
            }
            .accessibilityLabel("End call")
            .accessibilityIdentifier("voice-return-end")
        }
        .padding(.horizontal, 12)
        .background(.green.opacity(0.2), in: .rect(cornerRadius: 12))
        .padding(.horizontal, 12)
    }
}
