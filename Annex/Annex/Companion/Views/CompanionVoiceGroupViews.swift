import SwiftUI

// Group calls UI (Agent-Clubhouse/Clubhouse#5189). Experimental and off by default behind Settings > Voice > Group calls,
// which needs Voice on. The only entry point is the call screen's Add control: a live 1:1 call adds one more Dispatcher
// in place. There is no separate start, banner or bar.

enum CompanionVoiceGroupSetting {
    /// Mirrors the desktop's `voiceGroupCalls` experimental flag, kept locally on this phone.
    static let key = "companion.voice.groupCalls"
    /// Group calls count only while voice itself is on.
    static var isEnabled: Bool {
        #if DEBUG
        if CompanionVoiceGroupMockScenario.isRequested { return CompanionVoiceSetting.isEnabled }
        #endif
        return CompanionVoiceSetting.isEnabled && UserDefaults.standard.bool(forKey: key)
    }
}

extension EnvironmentValues {
    /// The app's group-call controller. Nil in previews and tests that don't install one.
    @Entry var companionGroupCall: CompanionGroupCallController? = nil
}

/// The "Group calls" switch, under Voice. Shown only while Voice is on. It is still experimental; Voice itself isn't.
struct CompanionVoiceGroupSettingToggle: View {
    @AppStorage(CompanionVoiceGroupSetting.key) private var enabled = false
    var body: some View {
        Toggle(isOn: $enabled) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Group calls")
                    Text("Experimental").font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.quaternary, in: .capsule)
                }
                Text("Adds an Add button to a call, to bring in one more Dispatcher. You confirm where your audio goes first.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("settings-voice-group-calls")
    }
}

// MARK: Add control

/// The call screen's Add, between Mute and Hang up, like a phone's "add call".
struct CompanionVoiceAddControl: View {
    @Bindable var group: CompanionGroupCallController
    var compact = false
    var body: some View {
        let style = CompanionVoiceControlStyle.self
        CompanionVoiceRoundControl(title: "Add", systemImage: style.systemName("person.badge.plus"), fill: style.neutralFill,
                                   foreground: style.neutralForeground, id: "voice-add", compact: compact) {
            Task { await group.beginAdd() }
        }
        .disabled(!group.canAdd)
        .opacity(group.canAdd ? 1 : 0.4)
        .accessibilityLabel("Add a Dispatcher")
        .accessibilityHint(group.addUnavailableReason ?? "Lists who can join this call. Nothing connects until you confirm.")
    }
}

// MARK: Consent sheet

struct CompanionVoiceGroupAddSheet: View {
    @Bindable var group: CompanionGroupCallController
    /// The current participant, before the upgrade (the 1:1 call's Dispatcher and computer).
    let currentName: String
    let currentComputer: String

    var body: some View {
        NavigationStack {
            Group {
                switch group.sheet {
                case .loading?, .joining?:
                    ProgressView(group.sheet == .joining ? "Adding…" : "Checking who can join…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("voice-group-progress")
                case .choose(let hosts)?: choose(hosts)
                case .confirming(let consent)?: confirm(consent)
                case .failed(let message)?: failed(message)
                case nil: EmptyView()
                }
            }
            .navigationTitle("Add to call")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { group.cancelSheet() }.accessibilityIdentifier("voice-group-cancel")
                }
                // In the bar, so it is always on screen at any text size and orientation without taking list space.
                ToolbarItem(placement: .confirmationAction) {
                    switch group.sheet {
                    case .choose?:
                        Button("Next") { Task { await group.review() } }
                            .disabled(group.selectedHostID == nil)
                            .accessibilityIdentifier("voice-group-next")
                    case .confirming(let consent)?:
                        // Confirming is the only way anything connects.
                        Button("Add") { Task { await group.addParticipant(consent: consent) } }
                            .accessibilityLabel("Add \(consent.participants.last?.label ?? "Dispatcher") to the call")
                            .accessibilityHint("Connects them to this call.")
                            .accessibilityIdentifier("voice-group-confirm")
                    default:
                        EmptyView()
                    }
                }
            }
        }
        .interactiveDismissDisabled(group.sheet == .joining)
    }

    private func choose(_ hosts: CompanionGroupCallHosts) -> some View {
        List {
            Section("In this call") {
                VStack(alignment: .leading, spacing: 2) {
                    Text(currentName).font(.headline)
                    Text("On \(currentComputer)").font(.subheadline).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            Section {
                if hosts.eligible.isEmpty {
                    Text("No other Dispatcher can join from this phone right now. Your call continues as it is.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("voice-group-none-eligible")
                }
                ForEach(hosts.eligible) { candidate in
                    Button { group.select(candidate.hostID) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(candidate.label).font(.headline).foregroundStyle(.primary)
                                Text("\(candidate.providerLabel) · \(candidate.voiceLabel)").font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if group.selectedHostID == candidate.hostID {
                                Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true)
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(group.selectedHostID == candidate.hostID ? [.isButton, .isSelected] : .isButton)
                    .accessibilityIdentifier("voice-group-candidate-\(candidate.hostID)")
                }
                ForEach(hosts.unavailable) { host in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(host.label).font(.headline)
                        Text(host.reason.message).font(.subheadline)
                    }
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 44, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .accessibilityHint("Can't be added.")
                    .accessibilityIdentifier("voice-group-unavailable-\(host.hostID)")
                }
            } header: {
                Text("Add one Dispatcher")
            } footer: {
                Text("A group call has at most \(CompanionGroupCall.maximumParticipants) Dispatchers. Nothing connects until you confirm on the next screen.")
            }
        }
    }

    private func confirm(_ consent: CompanionGroupCallConsentRequest) -> some View {
        List {
            Section {
                Text("Your voice will go to every Dispatcher below, all the time, until you mute yourself. One speaks at a time.")
            }
            ForEach(consent.participants) { participant in
                Section(participant.label) {
                    LabeledContent("Voice service", value: participant.providerLabel)
                        .accessibilityIdentifier("voice-group-consent-\(participant.hostID)")
                    LabeledContent("Voice", value: participant.voiceLabel)
                    LabeledContent("Hears your audio", value: participant.audioRecipient)
                    LabeledContent("Price", value: participant.priceText)
                        .accessibilityIdentifier("voice-group-consent-price-\(participant.hostID)")
                }
            }
            if let relay = consent.relay {
                // §18: the host's own words, shown verbatim as plain text (never Markdown).
                Section {
                    Text(verbatim: relay.line)
                        .accessibilityIdentifier("voice-group-consent-relay")
                }
            }
            Section {
                LabeledContent("Call ends after", value: CompanionGroupCall.capText(consent.capSeconds))
                    .accessibilityIdentifier("voice-group-consent-cap")
                Text("Approvals still need a tap. Nothing said on the call can approve anything.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func failed(_ message: String) -> some View {
        VStack(spacing: 16) {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.headline).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("voice-group-failed")
            Button { group.cancelSheet() } label: { Text("Close").frame(maxWidth: .infinity, minHeight: 44) }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("voice-group-failed-close")
        }
        .padding(20)
        .onAppear { AccessibilityNotification.Announcement(message).post() }
    }
}

// MARK: Group call screen

/// The call screen once the call is a group: per-participant chips, the one transcript, and the controls.
struct CompanionVoiceGroupCallContent: View {
    @Bindable var group: CompanionGroupCallController
    @Bindable var voice: CompanionVoiceController
    @Bindable var store: CompanionStore
    var openChat: (CompanionTarget) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var confirmingEnd: CompanionGroupParticipant?
    /// The call view's own size: the faces scale with it (Agent-Clubhouse/Clubhouse#5639).
    @State private var viewSize: CGSize = .zero

    private var landscape: Bool { verticalSizeClass == .compact }
    private var faceSide: CGFloat { Self.faceSide(in: viewSize, landscape: landscape) }

    /// Each Dispatcher's face side, from the call view's size only, never from the transcript or text.
    static func faceSide(in container: CGSize, landscape: Bool) -> CGFloat {
        guard container.width > 0, container.height > 0 else { return 56 }
        let side = landscape ? min(container.height * 0.2, container.width * 0.1) : min(container.width * 0.2, container.height * 0.1)
        return min(landscape ? 72 : 96, max(landscape ? 44 : 56, side)).rounded()
    }

    /// The participants' area in portrait: room for both faces and their controls, never more than half the view.
    static func participantsHeight(in container: CGSize, faceSide: CGFloat, accessibilityText: Bool) -> CGFloat {
        let wanted = max(accessibilityText ? 320 : 280, faceSide * 2 + (accessibilityText ? 280 : 200))
        return container.height > 0 ? min(wanted, max(accessibilityText ? 320 : 280, container.height * 0.5)) : wanted
    }

    /// The participant's Dispatcher, for its picture. This computer's (the primary) is its own Dispatcher, as in a
    /// 1:1 call. A peer's is the snapshot's `agentId` (delta 4) looked up in that computer's catalog through this
    /// phone's own pairing, so its picture shows the same way. Nil (no `agentId`, or not found) falls back to initials.
    static func dispatcher(for participant: CompanionGroupParticipant, in hosts: [CompanionHost]) -> CompanionAgent? {
        guard let host = hosts.first(where: { $0.id == participant.hostID }) else { return nil }
        if participant.isPrimary { return host.dispatcherAgent }
        guard let agentID = participant.agentID else { return nil }
        if let dispatcher = host.dispatcherAgent, dispatcher.id.agentID == agentID { return dispatcher }
        return host.projects.lazy.flatMap(\.agents).first { $0.id.agentID == agentID }
    }
    private var compactControls: Bool { landscape || dynamicTypeSize.isAccessibilitySize }

    var body: some View {
        let layout = landscape ? AnyLayout(HStackLayout(alignment: .top, spacing: 12)) : AnyLayout(VStackLayout(spacing: 0))
        layout {
            ScrollView {
                VStack(spacing: 10) {
                    header
                    ForEach(group.participants) { participant in
                        CompanionVoiceGroupLegChip(group: group, participant: participant,
                                                   agent: Self.dispatcher(for: participant, in: store.hosts),
                                                   faceSide: faceSide) { confirmingEnd = participant }
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
            .frame(maxWidth: landscape ? 360 : .infinity)
            .frame(maxHeight: landscape ? .infinity
                   : Self.participantsHeight(in: viewSize, faceSide: faceSide, accessibilityText: dynamicTypeSize.isAccessibilitySize))
            .scrollBounceBehavior(.basedOnSize)
            VStack(spacing: 0) {
                Divider()
                CompanionVoiceGroupTranscript(group: group, voice: voice, store: store, openChat: openChat)
                Divider()
                controls.padding(.horizontal, 16).padding(.vertical, 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { viewSize = $0 }
        .confirmationDialog(endTitle, isPresented: Binding(get: { confirmingEnd != nil }, set: { if !$0 { confirmingEnd = nil } }),
                            titleVisibility: .visible, presenting: confirmingEnd) { participant in
            Button(group.endingEndsCall(participant.id) ? "End call" : "End \(participant.label)", role: .destructive) {
                group.endLeg(participant.id)
            }
            .accessibilityIdentifier("voice-group-end-confirm")
            // A cancel-role action is omitted in a regular-width popover; Keep must remain available there too.
            Button("Keep") { confirmingEnd = nil }
                .accessibilityIdentifier("voice-group-end-keep")
        }
        .onChange(of: group.isDegraded) { _, degraded in
            if degraded { AccessibilityNotification.Announcement("Reconnecting to the group call").post() }
        }
    }

    private var endTitle: String {
        guard let participant = confirmingEnd else { return "" }
        return Self.endTitle(participant.label, endsCall: group.endingEndsCall(participant.id))
    }

    /// The desktop's wording when removing the starting computer ends the call.
    static func endTitle(_ name: String, endsCall: Bool) -> String {
        endsCall ? "Removing \(name) ends the call for everyone." : "\(name) leaves the call. The call continues."
    }

    /// §18: the existing status line says the Dispatchers hear each other ("Live · Hear each other"); no new bar.
    static func withRelay(_ status: String, relay: Bool) -> String {
        relay ? "\(status) · Hear each other" : status
    }

    private var header: some View {
        VStack(spacing: 2) {
            Text("Group call").font(.title2.weight(.semibold))
            Text(Self.withRelay(status, relay: group.snapshot?.relay == true)).font(.subheadline).foregroundStyle(.secondary)
                .accessibilityIdentifier("voice-group-status")
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits([.isHeader, .updatesFrequently])
    }

    private var status: String {
        if group.isDegraded { return "Reconnecting…" }
        if voice.isOnHold { return "On hold" }
        if voice.isMuted { return "You're muted" }
        guard let remaining = group.snapshot?.remainingSeconds else { return "Connecting…" }
        return "\(Int((Double(remaining) / 60).rounded(.up))) min left"
    }

    private var controls: some View {
        let style = CompanionVoiceControlStyle.self
        return HStack(alignment: .top, spacing: compactControls ? 12 : 20) {
            if voice.isInterrupted {
                CompanionVoiceRoundControl(title: "Resume", systemImage: style.resumeIcon, fill: style.neutralFill,
                                           foreground: style.neutralForeground, id: "voice-resume", compact: compactControls) { voice.resumeAfterInterruption() }
            } else {
                CompanionVoiceRoundControl(title: voice.isMuted ? "Unmute" : "Mute",
                                           systemImage: voice.isMuted ? style.mutedIcon : style.muteIcon,
                                           fill: voice.isMuted ? style.activeFill : style.neutralFill,
                                           foreground: voice.isMuted ? style.activeForeground : style.neutralForeground,
                                           id: "voice-mute", compact: compactControls) { voice.toggleMute() }
                    .accessibilityLabel("Mute")
                    .accessibilityValue(voice.isMuted ? "Muted" : "Not muted")
                    .accessibilityHint("Turns your microphone off or on for everyone. The call continues.")
            }
            CompanionVoiceAddControl(group: group, compact: compactControls)
            CompanionVoiceRouteControl(route: voice.route, compact: compactControls) { voice.setSpeaker($0) }
            CompanionVoiceRoundControl(title: "End all", systemImage: style.hangUpIcon, fill: style.hangUpFill,
                                       foreground: style.hangUpForeground, id: "voice-end", compact: compactControls) { group.endAll() }
                .accessibilityLabel("End call")
                .accessibilityHint("Ends the call with every Dispatcher.")
        }
        .frame(maxWidth: .infinity)
    }
}

/// One participant: name, service and voice, status, queue badge, and its Talk, Mute and End controls.
struct CompanionVoiceGroupLegChip: View {
    @Bindable var group: CompanionGroupCallController
    let participant: CompanionGroupParticipant
    /// That computer's Dispatcher, for its picture. Nil shows the default face.
    var agent: CompanionAgent? = nil
    var faceSide: CGFloat = 56
    let askEnd: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var isFloorHolder: Bool { group.snapshot?.audibleID == participant.id && participant.status == .speaking }
    private var isAddressed: Bool { group.snapshot?.addressedID == participant.id }
    /// §17: kept answering each time until a new pick, Back to auto, or it's muted or leaves.
    private var isPinned: Bool { group.snapshot?.pinnedID == participant.id }
    /// §19: answers when the one speaking finishes.
    private var answersNext: Bool { group.snapshot?.nextID == participant.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            summary
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityText)
                .accessibilityAddTraits(.updatesFrequently)
                .accessibilityIdentifier("voice-group-leg-\(participant.id)")
            if participant.status.isPresent {
                let buttons = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                                                                  : AnyLayout(HStackLayout(spacing: 8))
                buttons { actions }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(isFloorHolder ? 0.9 : 0.4), in: .rect(cornerRadius: 14))
        .overlay {
            // The floor-holder is outlined, so who is heard shows without colour alone (it also reads "Speaking").
            RoundedRectangle(cornerRadius: 14).strokeBorder(.tint, lineWidth: isFloorHolder ? 3 : 0)
        }
    }

    private var summary: some View {
        HStack(alignment: .center, spacing: 12) {
            face
            VStack(alignment: .leading, spacing: 2) {
                // As on the desktop: name, then "<provider>, voice <voice>", then status. No badge on the starting computer.
                Text(participant.label).font(.headline)
                Text(Self.serviceLine(participant)).font(.footnote).foregroundStyle(.secondary)
                Text(statusText).font(.subheadline)
                if let problem = group.legProblems[participant.id] {
                    Text(problem).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if participant.queued > 0 {
                Text("\(participant.queued)")
                    .font(.footnote.weight(.bold)).monospacedDigit()
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.tint, in: .capsule).foregroundStyle(.white)
                    .accessibilityHidden(true)
            }
        }
    }

    /// The Dispatcher's picture, the same face the 1:1 call uses, with the status as a small badge. The one being
    /// heard is ringed, as its chip is outlined.
    private var face: some View {
        CompanionVoiceFace(agent: agent, name: participant.label, size: faceSide)
            .overlay { Circle().strokeBorder(.tint, lineWidth: isFloorHolder ? 3 : 0) }
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: icon)
                    .font(.system(size: max(11, faceSide * 0.18), weight: .semibold))
                    .foregroundStyle(isFloorHolder ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .padding(max(3, faceSide * 0.06))
                    .background(.background, in: .circle)
                    .accessibilityHidden(true)
            }
            .frame(width: faceSide, height: faceSide)
            .companionLayoutProbe("voice-group-face-\(participant.hostID)")
    }

    @ViewBuilder private var actions: some View {
        if participant.status.isReachable, !isAddressed || isPinned {
            Button("Talk to \(participant.label)") { group.address(participant.id, scope: .turn) }
                .accessibilityIdentifier("voice-group-address-\(participant.id)")
                .accessibilityHint("\(participant.label) answers next, then turns go back to auto. Everyone in the call hears you.")
        }
        if participant.status.isReachable, !isPinned {
            Button("Keep asking \(participant.label)") { group.address(participant.id, scope: .keep) }
                .accessibilityIdentifier("voice-group-pin-\(participant.id)")
                .accessibilityHint("\(participant.label) answers each time until you pick someone else or go back to auto.")
        }
        if isPinned {
            Button("Back to auto") { group.backToAuto() }
                .accessibilityIdentifier("voice-group-auto")
        }
        if participant.status == .muted {
            Button("Unmute") { group.setMuted(participant.id, muted: false) }
                .accessibilityLabel("Unmute \(participant.label)")
                .accessibilityIdentifier("voice-group-mute-\(participant.id)")
        } else if participant.status.isReachable {
            Button("Mute") { group.setMuted(participant.id, muted: true) }
                .accessibilityLabel("Mute \(participant.label)")
                .accessibilityHint("\(participant.label) still hears you but isn't voiced.")
                .accessibilityIdentifier("voice-group-mute-\(participant.id)")
        }
        Button("End", role: .destructive) { askEnd() }
            .accessibilityLabel(group.endingEndsCall(participant.id) ? "End call" : "End \(participant.label)")
            .accessibilityIdentifier("voice-group-end-\(participant.id)")
    }

    private var statusText: String {
        let base = switch participant.status {
        case .listening: "Listening, you're talking to them"
        case .speaking: "Speaking"
        default: participant.status.label
        }
        let next = answersNext ? "\(base), answers next" : base
        return isPinned ? "\(next), answers each time" : next
    }

    private var icon: String {
        switch participant.status {
        case .speaking: "waveform"
        case .listening: "mic.fill"
        case .muted: "speaker.slash.fill"
        case .paused: "wifi.exclamationmark"
        case .connecting: "ellipsis"
        case .left, .ended: "person.crop.circle.badge.xmark"
        case .waiting: "hourglass"
        case .unknown: "questionmark.circle"
        }
    }

    /// The desktop's second row: "<provider>, voice <voice>".
    static func serviceLine(_ participant: CompanionGroupParticipant) -> String {
        "\(participant.providerLabel), voice \(participant.voiceLabel)"
    }

    private var accessibilityText: String {
        var parts: [String?] = [participant.label, Self.serviceLine(participant), statusText]
        if participant.queued > 0 { parts.append(participant.queued == 1 ? "1 reply waiting" : "\(participant.queued) replies waiting") }
        if let problem = group.legProblems[participant.id] { parts.append(problem) }
        return parts.compactMap { $0 }.joined(separator: ", ")
    }
}

/// The ONE transcript, with speaker labels and joined/left notices inline; approval cards stay on top.
struct CompanionVoiceGroupTranscript: View {
    @Bindable var group: CompanionGroupCallController
    @Bindable var voice: CompanionVoiceController
    @Bindable var store: CompanionStore
    var openChat: (CompanionTarget) -> Void

    var body: some View {
        let rows = group.transcriptRows
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(voice.attention) { item in
                    CompanionVoiceApprovalCard(voice: voice, store: store, item: item, openChat: openChat)
                }
                ForEach(rows) { row in
                    switch row {
                    case .entry(let entry):
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.speaker).font(.footnote.weight(.semibold))
                                .foregroundStyle(entry.participantID == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                            Text(entry.text).fixedSize(horizontal: false, vertical: true)
                                .opacity(entry.isFinal ? 1 : 0.75)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(entry.speaker): \(entry.text)")
                        .accessibilityIdentifier("voice-group-line-\(entry.id)")
                    case .notice(let notice):
                        Text(notice.text(in: group.participants))
                            .font(.footnote).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .accessibilityIdentifier("voice-group-notice-\(notice.id)")
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .defaultScrollAnchor(.bottom)
        .accessibilityIdentifier("voice-group-transcript")
    }
}
