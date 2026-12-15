import SwiftUI
import ClubhouseTransport

/// Dispatch has no All scope or machine labels. Home/project desktop-chip APIs remain unchanged.
struct CompanionDispatcherSwitcher<Content: View>: View {
    let desktops: [CompanionDispatcherDesktop]
    let dispatcherAgents: [String: CompanionAgent]
    let selectedHostID: String?
    let replies: Set<String>
    var select: (String) -> Void
    var openSettings: () -> Void
    let content: Content
    @Environment(\.companionPalette) private var palette
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    init(desktops: [CompanionDispatcherDesktop], hosts: [CompanionHost], selectedHostID: String?,
         replies: Set<String>, select: @escaping (String) -> Void,
         openSettings: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.init(desktops: desktops,
                  dispatcherAgents: Dictionary(uniqueKeysWithValues: hosts.compactMap { host in
                      host.dispatcherAgent.map { (host.id, $0) }
                  }),
                  selectedHostID: selectedHostID, replies: replies, select: select,
                  openSettings: openSettings, content: content)
    }

    init(desktops: [CompanionDispatcherDesktop], dispatcherAgents: [String: CompanionAgent], selectedHostID: String?,
         replies: Set<String>, select: @escaping (String) -> Void,
         openSettings: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.desktops = desktops
        self.dispatcherAgents = dispatcherAgents
        self.selectedHostID = selectedHostID
        self.replies = replies
        self.select = select
        self.openSettings = openSettings
        self.content = content()
    }

    private func agent(_ desktop: CompanionDispatcherDesktop) -> CompanionAgent? {
        dispatcherAgents[desktop.id]
    }
    private func label(_ desktop: CompanionDispatcherDesktop) -> String {
        let duplicates = desktops.filter { $0.displayName == desktop.displayName }
        let ordinal = duplicates.count > 1 ? ", \((duplicates.firstIndex { $0.id == desktop.id } ?? 0) + 1) of \(duplicates.count)" : ""
        return desktop.displayName + ordinal + (replies.contains(desktop.id) ? ", New reply" : "")
    }
    private func choose(_ desktop: CompanionDispatcherDesktop) {
        CompanionUIActions.record(.selectDesktop, on: .dispatcher)
        select(desktop.id)
    }
    var body: some View {
        // The chips are a bar over the conversation rather than a row above it: the conversation's wash runs
        // up behind the header and chips, and the transcript scrolls under one header (#529).
        // The row and the Settings gear stay put whether the Dispatcher is working or resting: nothing in the header
        // appears, disappears or moves with a turn (#806).
        // One container: a bar on a multi-view builder would be applied to each of its views.
        VStack(spacing: 0) { content }
        .safeAreaBar(edge: .top, spacing: 0) {
            if desktops.count > 1 {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(desktops) { desktop in
                            Button { choose(desktop) } label: {
                                HStack(spacing: 7) {
                                    avatar(desktop, size: 26)
                                    Text(desktop.displayName).multilineTextAlignment(.leading)
                                        .frame(maxWidth: textSize.isAccessibilitySize ? 280 : 240)
                                        .fixedSize(horizontal: false, vertical: true)
                                    if replies.contains(desktop.id) {
                                        Circle().fill(Color(selectedHostID == desktop.id ? palette.onTint : palette.tint)).frame(width: 7, height: 7).accessibilityHidden(true)
                                    }
                                }
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color(selectedHostID == desktop.id ? palette.onTint : palette.label))
                                .padding(.horizontal, 12).padding(.vertical, 7).frame(minHeight: 44)
                                .background(Color(selectedHostID == desktop.id ? palette.tint : palette.card), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(label(desktop))
                            .accessibilityAddTraits(selectedHostID == desktop.id ? [.isSelected] : [])
                            .accessibilityIdentifier("dispatcher-desktop-\(desktop.id)")
                        }
                    }.padding(.horizontal).padding(.vertical, 4)
                    // The header's photo-over-name chip hangs below the bar; keep the chips clear of it. A short
                    // (landscape) bar lays the chip out beside the photo and needs no room.
                    .padding(.top, verticalSizeClass == .compact ? 0 : CompanionConversationIdentityButton.overflowBelowBar)
                }
                .scrollIndicators(.hidden)
                .accessibilityIdentifier("dispatcher-chips")
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: openSettings) {
                    Image(systemName: "gearshape").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("dispatcher-settings")
                .companionToolbarSecondary()
            }
        }
    }

    @ViewBuilder private func avatar(_ desktop: CompanionDispatcherDesktop, size: CGFloat) -> some View {
        if let agent = agent(desktop) { CompanionAgentAvatar(agent: agent, size: size).accessibilityHidden(true) }
        else {
            CompanionIdentityFace(name: desktop.displayName, color: desktop.color,
                                  emoji: desktop.emoji, icon: desktop.icon, size: size, cachedOnly: true)
                .accessibilityHidden(true)
        }
    }
}

#if DEBUG
/// Explicit synthetic reports for the preview-only interaction probe; absent from normal previews and Release.
struct CompanionDispatcherPreviewReports: View {
    let store: CompanionStore
    let desktops: [CompanionDispatcherDesktop]
    let selectedHostID: String?
    var body: some View {
        VStack(spacing: 4) {
          HStack {
            Button("Report other reply") {
                guard let target = desktops.first(where: { $0.id != selectedHostID })?.target else { return }
                store.apply(.upsert(target, .message(.init(id: UUID().uuidString, role: .assistant,
                    text: "A cached reply from the other Dispatcher.")), sequence: nil))
            }.accessibilityIdentifier("dispatcher-preview-other-reply")
            Button("Start reply") {
                guard let target = desktops.first(where: { $0.id == selectedHostID })?.target else { return }
                store.apply(.upsert(target, .message(.init(id: "dispatcher-preview-stream", role: .assistant,
                    text: "A reply is streaming.", isStreaming: true)), sequence: nil))
            }.accessibilityIdentifier("dispatcher-preview-start-reply")
            Button("Finish reply") {
                guard let target = desktops.first(where: { $0.id == selectedHostID })?.target else { return }
                store.apply(.streamFinished(target, messageID: "dispatcher-preview-stream", sequence: nil))
            }.accessibilityIdentifier("dispatcher-preview-finish-reply")
          }
          HStack {
            // A turn spans several streamed messages; the Dispatcher stays working between them.
            Button("Start turn") { report(status: .working) }.accessibilityIdentifier("dispatcher-preview-start-turn")
            Button("Finish turn") { report(status: .idle) }.accessibilityIdentifier("dispatcher-preview-finish-turn")
            Button("Ask permission") { report(status: .approval) }.accessibilityIdentifier("dispatcher-preview-ask-permission")
            Button("Resume turn") { report(status: .working) }.accessibilityIdentifier("dispatcher-preview-resume-turn")
          }
          HStack {
            Button("Disconnect computer") { report(connection: .offline) }.accessibilityIdentifier("dispatcher-preview-disconnect")
            Button("Reconnect computer") { report(connection: .connected) }.accessibilityIdentifier("dispatcher-preview-reconnect")
            Button("Report Dispatcher off") { report(enabled: false) }.accessibilityIdentifier("dispatcher-preview-off")
          }
          HStack {
            Button("Report reconnecting") { report(connection: .reconnecting) }.accessibilityIdentifier("dispatcher-preview-reconnecting")
            Button("Report connecting") { report(connection: .connecting) }.accessibilityIdentifier("dispatcher-preview-connecting")
          }
        }.font(.caption).buttonStyle(.bordered).padding(.horizontal)
    }
    private func report(connection: CompanionConnection? = nil, enabled: Bool? = nil, status: CompanionAgentStatus? = nil) {
        var next = store.hosts
        guard let index = next.firstIndex(where: { $0.id == selectedHostID }) else { return }
        if let connection { next[index].connection = connection }
        if let status {
            next[index].dispatcher?.agent?.status = status
            let started = next[index].dispatcher?.agent?.turnStartedAt
            next[index].dispatcher?.agent?.turnStartedAt = status == .idle ? nil : started ?? .now
        }
        if let enabled { next[index].dispatcher?.enabled = enabled }
        store.apply(.hosts(next))
    }
}
#endif
