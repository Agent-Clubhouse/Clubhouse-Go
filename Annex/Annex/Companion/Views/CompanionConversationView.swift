import SwiftUI
import Combine
import ClubhouseTransport

struct CompanionConversationView: View, Equatable {
    @Bindable var store: CompanionStore
    let agent: CompanionAgent
    /// Review keeps neighbouring chats alive; only the one on screen puts its menu in the navigation bar.
    var showsActions = true
    /// A parent-managed tab supplies visibility; navigation destinations use their normal appear/disappear lifecycle.
    var isVisible: Bool? = nil
    /// Hidden idle rendering may use cached history only, with a private reading bookmark.
    var isPrewarming = false
    var readingBookmarkOverride: CompanionReadingBookmark? = nil
    /// Review's selected page owns the same identity control, with its place in the pager.
    var reviewPosition: String? = nil
    /// The full-screen Dispatcher supplies Close and Settings; do not add a third, hidden toolbar item.
    var hasExternalLeadingControls = false
    @Environment(\.companionDuoPresentation) private var duoPresentation
    @Environment(\.companionOpenArtifacts) private var openArtifacts
    private var inSplitDetail: Bool { duoPresentation != nil }
    #if DEBUG
    /// Initial value only for the recovery component's private State; normal callers leave it false.
    var initiallyShowsRecoveryDetails = false
    /// Hosted routing proof only; delivered into the same parent-owned request State as the real action.
    var debugReadingJump: CompanionDecisionChatJump? = nil
    #endif
    @State private var performanceCounter: AnnexPerformanceCounter?
    @State private var confirmCancel = false
    /// Keeps the activity line's room for a while after a turn ends (#555), so the transcript doesn't drop a line the
    /// moment the agent stops, then rise again when the next turn starts.
    @State private var activityGraceUntil: Date?
    @State private var confirmSleep = false
    private enum ConversationSheet: Identifiable {
        case dispatcherRecovery, archive, contextSettings, artifacts
        var id: Self { self }
    }
    @State private var activeSheet: ConversationSheet?
    @State private var showHeaderDetails = false
    @State private var headerDetailsLackRoom = false
    @State private var headerLeadingOrigin: CGFloat = 20
    @State private var headerTrailingInset: CGFloat = 20
    @State private var headerBarWidth: CGFloat = 0
    @State private var headerSpan = CompanionHeaderSpan()
    @State private var decisionChatJumps = CompanionDecisionChatJumps()
    // A stable, lazily created bookmark survives retained-tab content unmounts. Input State lives below.
    @State private var composerMemory = CompanionStateLifetime { CompanionComposerMemory() }
    @State private var composerFocusRequests = 0
    @State private var composerDismissals = 0
    @State private var voiceReturnBarHeight: CGFloat = 0
    @State private var footerExceedsVoiceStack = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.companionPalette) private var palette
    @Environment(\.companionAgentSettings) private var agentSettings
    @Environment(\.companionSendFeedback) private var sendFeedback
    @Environment(\.companionVoiceReturn) private var voiceReturn

    // Parent switchers can observe another desktop's arrivals. Identical inputs must not
    // rebuild this chat; its own Observation, State and environment updates still do.
    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.store === rhs.store, lhs.agent == rhs.agent, lhs.showsActions == rhs.showsActions,
              lhs.isVisible == rhs.isVisible, lhs.reviewPosition == rhs.reviewPosition,
              lhs.isPrewarming == rhs.isPrewarming, lhs.readingBookmarkOverride === rhs.readingBookmarkOverride,
              lhs.hasExternalLeadingControls == rhs.hasExternalLeadingControls else { return false }
        #if DEBUG
        return lhs.initiallyShowsRecoveryDetails == rhs.initiallyShowsRecoveryDetails
            && lhs.debugReadingJump?.id == rhs.debugReadingJump?.id
        #else
        return true
        #endif
    }

    private var readingBookmark: CompanionReadingBookmark { readingBookmarkOverride ?? store.readingBookmark(for: target) }
    private var readingViewport: CompanionReadingViewport { readingBookmark.viewport }
    private var target: CompanionTarget { agent.id }
    private var conversation: CompanionConversationChrome { store.conversationChrome(for: target) }
    private var decisions: CompanionConversationDecisionState { store.conversationDecisions(for: target) }
    private var connection: CompanionConnection { store.hostMetadata(for: target)?.connection ?? .offline }
    private var recoveryStatus: CompanionRecoveryStatus {
        .init(connection: connection, isLoading: decisions.isLoading,
              requiresResync: decisions.requiresResync, error: decisions.error,
              lastSeen: store.hostMetadata(for: target)?.lastSeen)
    }
    private var canRespond: Bool { store.canOperate(target) && agent.capabilities.contains(.approve) && !store.pendingCommands.contains(target) }
    /// A running terminal agent's own PTY takes the chat's place, when the desktop lets the phone attach to it.
    private var showsAgentTerminal: Bool { agent.runsInTerminal && store.terminalAvailability(.agentPTY(target)).isAvailable }

    /// The leading origin already includes native Back or another leading item. Both sides reserve the larger
    /// occupied span. A hidden native toolbar item still has a minimum wrapper; never request zero width.
    private var measuredHeaderSideSpan: CGFloat { max(headerLeadingOrigin + 44, headerTrailingInset + 2 * 44 + 1) }
    /// Never narrower than the widest settled span for this bar width (#554), so the name truncates once, not back and forth.
    private var headerSideSpan: CGFloat { CGFloat(headerSpan.span(measured: Double(measuredHeaderSideSpan), barWidth: Double(headerBarWidth))) }
    private var headerLeadingReservation: CGFloat { max(44, headerSideSpan - headerLeadingOrigin) }
    private var headerTrailingReservation: CGFloat { max(2 * 44 + 1, headerSideSpan - headerTrailingInset) }

    var reservesHeaderLeadingAlignment: Bool { !hasExternalLeadingControls }

    private func recordHeaderSide(_ frame: CGRect, barWidth: CGFloat, leading: Bool, settled: Bool) {
        let inset = max(0, leading ? frame.minX : barWidth - frame.maxX)
        var wroteState = false
        if leading {
            if abs(headerLeadingOrigin - inset) > 0.25 { headerLeadingOrigin = inset; wroteState = true }
        } else if abs(headerTrailingInset - inset) > 0.25 { headerTrailingInset = inset; wroteState = true }
        if abs(headerBarWidth - barWidth) > 0.25 { headerBarWidth = barWidth; wroteState = true }
        // The floor only grows, so an item still sliding in during a push would narrow the title for good (#1126).
        // Only this side's own span: the other side's State may still hold the previous bar width's inset.
        if settled {
            var span = headerSpan
            span.record(side: Double(inset), leading: leading, barWidth: Double(barWidth))
            if span != headerSpan { headerSpan = span; wroteState = true }
        }
        #if DEBUG
        if wroteState { CompanionConversationBuildProbe.recordHeaderSideStateWrite?(target) }
        #endif
    }

    func headerPrincipalWidth(_ availableWidth: CGFloat, split: Bool = false) -> CGFloat {
        // A split detail has no Back item. Mirroring the status area's large
        // trailing inset into the empty leading side can hide the agent name.
        let leading = split ? headerLeadingOrigin : headerSideSpan
        return max(44, (headerBarWidth > 0 ? headerBarWidth : availableWidth) - leading - headerSideSpan - 2 * 16)
    }

    /// The grant footer and composer, with the minimized-call capsule in the same bottom bar (#1041).
    /// The capsule stacks below the footer only when the footer's whole content still fits above it;
    /// otherwise (true landscape, large text, keyboard) it sits beside the footer, so it never takes
    /// height from the composer, its mic or the approval tray. AnyLayout keeps the composer's identity.
    private func bottomBar(available: CGSize) -> some View {
        let voiceReturn = !isPrewarming && (isVisible ?? true) ? self.voiceReturn : nil
        let placement = CompanionVoiceReturnPlacement(active: voiceReturn != nil, available: available,
            compactHeight: verticalSizeClass == .compact, capsuleHeight: voiceReturnBarHeight,
            footerExceedsStack: footerExceedsVoiceStack)
        let footerMaximumHeight = max(44, available.height - placement.reservedHeight)
        let layout = placement.beside ? AnyLayout(HStackLayout(alignment: .bottom, spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        return layout {
            GlassEffectContainer(spacing: 4) {
                // A short editing viewport must fit the composer before reserving transcript space.
                CompanionConversationGrantFooter(store: store, target: target,
                    maximumHeight: footerMaximumHeight,
                    showInChat: { decisionChatJumps.request(.init(itemID: $0)) },
                    stackLimit: voiceReturn == nil ? nil : available.height - voiceReturnBarHeight,
                    onExceedsStackLimit: { footerExceedsVoiceStack = $0 }) {
                        CompanionKeyboardMenuEnvironment(target: target) {
                            composerBar(compactHeight: footerMaximumHeight < 360)
                                .environment(\.companionPermissionMenuAvailableHeight, footerMaximumHeight)
                        }
                }
            }
            if let voiceReturn {
                CompanionVoiceReturnBar(voice: voiceReturn.voice, name: voiceReturn.name, show: voiceReturn.show)
                    .padding(.top, 2)
                    .padding(.bottom, verticalSizeClass == .compact ? 4 : 8)
                    .frame(maxWidth: placement.capsuleMaximumWidth)
                    .layoutPriority(placement.beside ? 1 : 0)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { voiceReturnBarHeight = $0 }
            }
        }
    }

    var body: some View {
        #if DEBUG
        let _ = CompanionConversationBuildProbe.record?(.body, target)
        #endif
        let _ = performanceCounter?.redraw(.chat)
        Group {
            if isVisible != false || isPrewarming { content }
            else { Color.clear }
        }
        #if DEBUG
        .transformEnvironment(\.companionLayoutProbe) { $0 = $0?.scoped(isPrewarming ? "warm:\(target.agentID)" : target.agentID) }
        #endif
        .sheet(item: $activeSheet, content: conversationSheet)
        .companionPerformanceChat(store: store, target: target, visible: !isPrewarming && (isVisible ?? true), counter: $performanceCounter)
        .onChange(of: isVisible) { _, visible in
            if visible == false {
                activeSheet = nil
                store.flushDrafts()
                readingViewport.clearGeometry()
            }
        }
        #if DEBUG
        .onChange(of: debugReadingJump, initial: true) { _, request in
            if let request { decisionChatJumps.request(request) }
        }
        #endif
    }

    private var content: some View {
        CompanionChatPerformance.measureBody(target: target, messageCount: store.untrackedItemCount(for: target)) {
        // Build the transcript outside the geometry callback: native editor layout can reevaluate
        // that callback without changing conversation data. Header measurement still uses its live geometry.
        let conversationContent = VStack(spacing: 0) {
            GlassEffectContainer(spacing: 4) {
                VStack(spacing: 0) {
                    if store.justCreated == target { CompanionCreatedAgentNotice(store: store, agent: agent) { focusComposer() } }
                    connectionBanner
                }
            }
            CompanionDecisionNoticesView(store: store, notices: store.decisionNotices(for: target))
                .padding(.horizontal)
            if store.hasPendingProviderAction(target) {
                Text("A provider action is awaiting confirmation. Open Agent settings to check its result.")
                    .font(.subheadline).padding(.horizontal)
            }
            if store.sleepRequests.contains(target) {
                HStack {
                    CompanionSleepAction(store: store, target: target)
                }
                .font(.subheadline).padding(.horizontal)
            }
            if let error = store.notices[.operation(target)] {
                CompanionNoticeCard(text: error, style: .operationCard,
                                    textIdentifier: "companion-operation-error", dismiss: { store.dismissError(for: target) }) {
                    if let other = store.otherMachineTarget(for: target), let machine = store.hostMetadata(for: other)?.name {
                        Button("Open on \(machine)", systemImage: "arrow.up.right.square") { store.openOnOtherMachine(from: target) }
                            .font(.subheadline.weight(.semibold))
                    }
                }
            }
            if showsAgentTerminal { CompanionAgentTerminalPane(store: store, target: target) }
            else {
                timeline.companionContentPreviews(store: store, target: target, renderOnly: isPrewarming)
                    .environment(\.companionSenderResolver, store.senderResolver(for: target))
            }
        }
        // The bottom bar reserves its real size before this boundary observes the safe region.
        // This boundary stays mounted while disclosure/focus/status changes.
        return GeometryReader { available in
        GeometryReader { geometry in
        conversationContent
        // Bars, not insets: the transcript gets the system scroll-edge effect under the glass instead of showing through.
        .safeAreaBar(edge: .top, spacing: 0) {
            // Keep each sampling group inside its bar's SwiftUI host.
            GlassEffectContainer(spacing: 4) {
                // The photo's name pill hangs just below the bar, like Messages; status rows and banners start under it.
                // The transcript still scrolls beneath.
                CompanionConversationHeaderBarLayout(
                    residualHeight: geometry.size.height,
                    showsDetails: showHeaderDetails,
                    accessibilityDetails: dynamicTypeSize.isAccessibilitySize
                ) {
                    // Both slots are stable, including the empty disclosure/banner cases.
                    VStack(spacing: 0) {
                        // Too short for a usable disclosure (landscape with the keyboard up): keep the choice, show nothing,
                        // so neither the screen nor VoiceOver has details squeezed behind the bar or composer.
                        if showHeaderDetails, geometry.size.height >= CompanionConversationHeaderBarLayout.minimumRoomForDetails {
                            CompanionConversationDetailsViewport(agent: agent, contextName: contextName)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .clipped()
                    VStack(spacing: 0) {
                        CompanionConversationOtherAgentBanner(
                            store: store,
                            target: target
                        )
                    }
                        .frame(maxWidth: .infinity)
                }
                .padding(.top, headerPillClearance)
            }
        }
        }
        // VoiceOver says when an expanded disclosure is hidden for lack of room, rather than "expanded".
        .onGeometryChange(for: Bool.self) { $0.size.height < CompanionConversationHeaderBarLayout.minimumRoomForDetails } action: {
            headerDetailsLackRoom = $0
        }
        .navigationTitle(agent.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            if showsActions {
                if reservesHeaderLeadingAlignment && !inSplitDetail {
                    // A semantic reservation avoids the native Back/blank-item AX snapshot stall on iOS 26.
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Header alignment", systemImage: "circle") {}
                            .frame(width: headerLeadingReservation, height: 44)
                            .hidden()
                            // Keep measurement outside the hidden content so UIKit lays out the measuring UIView.
                            .background {
                                CompanionToolbarIdentityCenter { frame, width, settled in
                                    recordHeaderSide(frame, barWidth: width, leading: true, settled: settled)
                                }
                            }
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
                // Identity and actions draw their own palette cards, independently of native bar glass.
                ToolbarItem(placement: .principal) {
                    CompanionConversationHeaderIdentity(store: store, agent: agent, contextName: contextName,
                                                        isExpanded: $showHeaderDetails,
                                                        isVisible: !isPrewarming && (isVisible ?? true),
                                                        reviewPosition: reviewPosition,
                                                        detailsLackRoom: headerDetailsLackRoom)
                        .modifier(CompanionHeaderPrincipalWidth(maximumWidth: headerPrincipalWidth(available.size.width, split: inSplitDetail)))
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 0) {
                        contextButton
                        Rectangle().fill(Color(palette.separator)).frame(width: 1, height: 20).accessibilityHidden(true)
                        Menu {
                            if store.isDispatcher(target) {
                                Button("Dispatcher recovery", systemImage: "lifepreserver") { activeSheet = .dispatcherRecovery }
                                    .accessibilityIdentifier("dispatcher-recovery-menu")
                            }
                            Button("Refresh conversation", systemImage: "arrow.clockwise") { Task { await store.load(target, force: true) } }
                            Button("Conversation archive", systemImage: "clock.arrow.circlepath") { activeSheet = .archive }
                            if store.agentArtifactScope(for: target) != nil {
                                Button("Artifacts", systemImage: "square.stack.3d.up") {
                                    if duoPresentation?.wrappedValue.presentInDetail(.artifacts(target)) != true {
                                        if let openArtifacts { openArtifacts(target) }
                                        else { activeSheet = .artifacts }
                                    }
                                }
                            }
                            Button("Context and plan limits", systemImage: "circle") { activeSheet = .contextSettings }
                                .accessibilityIdentifier("companion-context-settings-menu")
                            if let agentSettings { CompanionAgentMenuItems(target: target, actions: agentSettings) }
                            CompanionSleepAction(store: store, target: target) { confirmSleep = true }
                            CompanionTerminalMenuItem(scope: .agentShell(target))
                            if agent.capabilities.contains(.wake) {
                                ForEach(store.wakeChoices(for: target)) { choice in
                                    Button(choice.label, systemImage: choice.systemImage) { Task { await store.wake(target, choice) } }
                                        .disabled(!store.canWake(target))
                                }
                            }
                            if agent.status == .working {
                                Button("Interrupt turn", systemImage: "stop.circle", role: .destructive) { confirmCancel = true }
                                    .disabled(!store.canOperate(target) || !agent.capabilities.contains(.cancel))
                            }
                            if let sendFeedback { Button("Send feedback", systemImage: "exclamationmark.bubble", action: sendFeedback) }
                        } label: {
                            Image(systemName: "ellipsis")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                                .companionFeedbackMenuSource()
                        }
                        .menuStyle(.button)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                        .accessibilityLabel("Conversation actions")
                        .accessibilityIdentifier("conversation-actions-menu")
                    }
                    .buttonStyle(.plain)
                    .companionToolbarSecondary()
                    .companionToolbarCard()
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("companion-chat-header-actions")
                    #if DEBUG
                    .background { CompanionHeaderReflowProbe(part: .actions) }
                    #endif
                    .frame(width: headerTrailingReservation, alignment: .trailing)
                    .background {
                        CompanionToolbarIdentityCenter { frame, width, settled in
                            recordHeaderSide(frame, barWidth: width, leading: false, settled: settled)
                        }
                        .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .safeAreaBar(edge: .bottom, spacing: 0) { bottomBar(available: available.size) }
        .task(id: CompanionConversationLoadIdentity(target: target, prewarming: isPrewarming)) {
            guard !isPrewarming else { return }
            await store.loadOnOpen(target)
        }
        .task(id: scenePhase == .active && showsActions && !isPrewarming) {
            // A bounded summary while an open conversation is active. This is scheduling delay, not GPU frame time.
            guard scenePhase == .active, showsActions, !isPrewarming else { return }
            let performanceLease = CompanionChatPerformance.start(target: target)
            defer { CompanionChatPerformance.stop(performanceLease) }
            // Not AnnexClock: this measures how late the main actor resumes, and the shared clock's extra hop would count.
            let clock = ContinuousClock()
            while !Task.isCancelled {
                // Nothing is recorded while capture is off, so only check now and then whether it was turned on.
                guard AnnexTelemetry.shared.isEnabled else {
                    do { try await Task.sleep(for: .seconds(5), tolerance: .seconds(5)) } catch { return }
                    continue
                }
                let start = clock.now
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard !Task.isCancelled, scenePhase == .active else { return }
                let elapsed = start.duration(to: clock.now).components
                let ms = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
                AnnexTelemetry.shared.recordMainActorDelay(durationMs: max(0, ms - 250), messageCount: store.untrackedItemCount(for: target))
            }
        }
        // The selected conversation's reconnect reload is the store's rule (`CompanionStore.selection`): it starts once
        // the desktop can serve history, before the catalog refresh finishes. Other mounted pages, such as Review's,
        // keep waiting for the connection; skipping the selection here keeps one reload per reconnect.
        .onChange(of: connection) { _, current in
            if !isPrewarming && store.selection != target && current.canOperate && decisions.requiresResync && !decisions.isLoading {
                Task { await store.load(target, force: true) }
            }
        }
        .alert("Interrupt this turn?", isPresented: $confirmCancel) {
            Button("Interrupt turn", role: .destructive) { Task { await store.cancel(target) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This interrupts the current turn so you can give a new direction.") }
        .companionNoticeAlert("Request no longer waiting", .grantRequestGone, store: store, when: showsActions && isVisible != false && !isPrewarming, shared: true)
        .modifier(CompanionSleepConfirmation(store: store, target: target, isPresented: $confirmSleep))
        }
        // The transcript's viewport can end inside an overflowing glass footer. Draw one
        // continuous ground behind both bar hosts, including keyboard and bottom safe areas.
        .companionBackground()
        }
    }

    @ViewBuilder private func conversationSheet(_ sheet: ConversationSheet) -> some View {
        switch sheet {
        case .dispatcherRecovery:
            CompanionDispatcherRecoveryView(store: store, target: target)
        case .archive:
            CompanionArchiveView(store: store, target: target)
                .environment(\.companionRootContentPreview, nil)
        case .contextSettings:
            CompanionConversationUsageSheet(store: store, target: target)
        case .artifacts:
            NavigationStack {
                CompanionAgentArtifactListView(store: store, target: target, close: { activeSheet = nil })
            }
        }
    }

    @ViewBuilder private func composerBar(compactHeight: Bool) -> some View {
        if agent.runsInTerminal { if !showsAgentTerminal { terminalNotice } } else {
            CompanionActivityComposerLayout {
                CompanionFooterActivityVisibility(status: agent.status, reserving: reservesActivityLine) {
                    if agent.status != .approval || CompanionPendingDecision.pending(in: decisions.decisionItems).isEmpty {
                        ZStack(alignment: .leading) {
                            // One caption line of room while a turn runs, is being sent, or just ended.
                            if reservesActivityLine {
                                Text(verbatim: "Ag").font(.caption.monospacedDigit()).lineLimit(1)
                                    .hidden().accessibilityHidden(true)
                            }
                            CompanionConversationActivityLine(store: store, agent: agent)
                        }
                    }
                }
                    .onChange(of: Self.inTurn(agent.status)) { wasInTurn, inTurn in
                        activityGraceUntil = wasInTurn && !inTurn && Self.holdsGrace(agent.status)
                            ? Date().addingTimeInterval(Self.activityGrace) : nil
                    }
                    .task(id: activityGraceUntil) {
                        guard let until = activityGraceUntil else { return }
                        try? await AnnexClock.live.sleep(.seconds(max(0, until.timeIntervalSinceNow)))
                        if !Task.isCancelled, activityGraceUntil == until { activityGraceUntil = nil }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                CompanionConversationComposer(store: store, agent: agent, memory: composerMemory.value,
                    focusRequests: composerFocusRequests, isPrewarming: isPrewarming, confirmCancel: $confirmCancel, dismissals: composerDismissals)
                // Fixed text measures one caption line independently of the activity/tool string.
                Text(verbatim: "Ag").font(.caption.monospacedDigit()).lineLimit(1).fixedSize()
                    .hidden().accessibilityHidden(true).allowsHitTesting(false)
                CompanionActivityFloorReporter()
            }
            .environment(\.companionComposerCompactHeight, compactHeight)
            .modifier(CompanionOfferedWidth())
        }
    }

    /// How far the identity's name pill hangs below the navigation bar, at most.
    private var headerPillClearance: CGFloat { verticalSizeClass == .compact ? 0 : 8 }

    private var contextButton: some View {
        Button { activeSheet = .contextSettings } label: {
            HStack(spacing: 0) {
                CompanionContextRing(percent: agent.contextUsage?.percent, monochrome: true)
            }
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(minWidth: 44, minHeight: 44)
        .accessibilityLabel("Context and plan limits")
        .accessibilityValue(agent.contextUsage?.percent.map { "Latest reported context: \($0)% full" } ?? "Context usage unknown")
        .accessibilityHint("Opens this agent’s context and plan limits")
        .accessibilityIdentifier(agent.contextUsage?.percent == nil ? "companion-context-settings" : "companion-context-usage")
    }

    /// How long the activity line's room outlasts a turn. Replies usually come within this, so a back-and-forth
    /// never moves the composer; a chat left idle gives the line back.
    static var activityGrace: TimeInterval {
        #if DEBUG
        // UI tests shorten the grace to watch it expire.
        let prefix = "--companion-activity-grace="
        if let raw = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix(prefix) }),
           let seconds = TimeInterval(raw.dropFirst(prefix.count)) { return seconds }
        #endif
        return 60
    }
    static func inTurn(_ status: CompanionAgentStatus) -> Bool { [.working, .approval, .waiting].contains(status) }
    /// The line's room is kept during a turn, while a message is being sent (the turn is about to start), and for
    /// `activityGrace` after a turn ends. Idle chats otherwise reserve no line.
    private var reservesActivityLine: Bool {
        Self.inTurn(agent.status) || store.pendingCommands.contains(target)
            || (activityGraceUntil != nil && Self.holdsGrace(agent.status))
    }
    /// A sleeping agent shows the Wake bar; it holds no blank line above it.
    static func holdsGrace(_ status: CompanionAgentStatus) -> Bool { status != .sleeping }

    private var contextName: String {
        guard let host = store.hostMetadata(for: target) else { return "Computer unavailable" }
        // The Dispatcher has no project; its own name stands in.
        return "\(host.name) / \(store.projectName(for: target) ?? "Project")"
    }

    /// The production callback, also invoked directly by hosted routing tests. No presentation state is exposed.
    var recoveryRetryAction: (CompanionRecoveryStatus.RetryAction) -> Void {
        // A retained page's presented action belongs to that page, even if selection changes before its Task runs.
        let presentedTarget = target
        let presentedStore = store
        return { action in
            Task {
                switch action {
                case .reconnect: await presentedStore.reconnect(hostID: presentedTarget.hostID)
                case .refreshConversation: await presentedStore.load(presentedTarget, force: true)
                }
            }
        }
    }

    private var connectionBanner: some View {
        let presentedTarget = target
        #if DEBUG
        let banner = CompanionRecoveryStatusView(status: recoveryStatus, hostName: store.hostMetadata(for: target)?.name, initiallyShowsDetails: initiallyShowsRecoveryDetails,
                                                 onRetry: recoveryRetryAction)
        #else
        let banner = CompanionRecoveryStatusView(status: recoveryStatus, hostName: store.hostMetadata(for: target)?.name, onRetry: recoveryRetryAction)
        #endif
        // Reset only recovery presentation when a retained page becomes inactive; never reset transcript identity.
        return banner.id(CompanionRecoveryPresentationID(target: presentedTarget, isActive: showsActions && isVisible != false))
    }

    /// Read here, in this view's body, so the transcript's body never observes `store.hosts` (#1127).
    private var entryState: CompanionTranscriptEntryState {
        let pending = store.pendingCommands.contains(target)
        return .init(canRetry: store.canSend(target),
                     canRemoveQueued: store.canOperate(target) && agent.capabilities.contains(.removeQueued) && !pending,
                     canRespond: canRespond, persistentApprovals: store.canAnswerPersistentApprovals(target),
                     hostName: store.hostMetadata(for: target)?.name,
                     richContentAvailable: store.richContentAvailable(for: target),
                     richContentUnavailableMessage: store.richContentUnavailableMessage(for: target),
                     recoveryIsVisible: recoveryStatus.isVisible)
    }

    private var timeline: some View {
        let state = entryState
        return CompanionReadingSeedScope(store: store, target: target, bookmark: readingBookmarkOverride) { opening in
            CompanionConversationTranscript(store: store, target: target, opening: opening, headerClearance: headerPillClearance,
                isPrewarming: isPrewarming, bookmark: readingBookmarkOverride, composerMemory: composerMemory.value,
                decisionChatJump: decisionChatJumps.pending,
                entryCapabilities: agent.capabilities, entryState: state,
                beginDecisionChatJump: { decisionChatJumps.begin($0) },
                finishDecisionChatJump: { decisionChatJumps.finish($0) },
                dismissComposer: dismissComposer,
                header: { timelineHeader(recoveryIsVisible: state.recoveryIsVisible, showsOldestLoaded: $0, loadEarlier: $1) }).equatable()
        }
        .environment(\.companionHostOffline, connection == .offline)
        // The hidden renderer owns a private reader. Opening seeds from the current real bookmark,
        // including a reading choice made elsewhere after the idle render was prepared.
        .id(CompanionConversationLoadIdentity(target: target, prewarming: isPrewarming))
    }

    /// Recovery owns loading/errors above the transcript; earlier messages and settled empty-state content stay here.
    /// An older page goes above the oldest loaded message, so it's offered only where that message is laid out.
    @ViewBuilder private func timelineHeader(recoveryIsVisible: Bool, showsOldestLoaded: Bool, loadEarlier: @escaping () -> Void) -> some View {
        let loadsInline = conversation.canLoadEarlierInline || conversation.isLoadingEarlier || conversation.canRetryEarlier
        if loadsInline {
            if showsOldestLoaded {
                // One height for every state, so the messages below don't move as it changes.
                earlierControl(loadEarlier).font(.caption).frame(maxWidth: .infinity, minHeight: 44)
            }
        } else if conversation.hasEarlierMessages {
            Button("Read earlier messages in archive", systemImage: "clock.arrow.circlepath") { activeSheet = .archive }
                .font(.caption).frame(maxWidth: .infinity)
        }
        if (conversation.itemCount == 0) && !recoveryIsVisible {
            ContentUnavailableView("No messages yet. Send one to start.", systemImage: "bubble.left.and.text.bubble.right")
                .accessibilityIdentifier("companion-empty-conversation")
        }
    }

    @ViewBuilder private func earlierControl(_ load: @escaping () -> Void) -> some View {
        if conversation.isLoadingEarlier {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading earlier messages…").foregroundStyle(Color(palette.secondaryLabel))
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("companion-loading-earlier")
        } else if let error = conversation.earlierError {
            HStack(spacing: 8) {
                Text(error).foregroundStyle(Color(palette.secondaryLabel))
                    .accessibilityIdentifier("companion-earlier-error")
                Button("Try again", action: load)
                    .frame(minHeight: 44).contentShape(Rectangle())
                    .accessibilityIdentifier("companion-retry-earlier")
            }
        } else {
            Button("Load earlier messages", systemImage: "arrow.up.circle", action: load)
                .frame(minHeight: 44).contentShape(Rectangle())
                .accessibilityIdentifier("companion-load-earlier")
        }
    }

    private func focusComposer() { composerFocusRequests &+= 1 }

    private func dismissComposer() {
        composerDismissals &+= 1
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    /// Messages only reach chat-runtime agents (the desktop answers `not_chat` otherwise).
    private var terminalNotice: some View {
        Label("\(agent.name) runs in a terminal on your computer. Open it there to work with it.", systemImage: "terminal")
            .font(.subheadline).foregroundStyle(Color(palette.secondaryLabel))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .companionFloatingSurface()
            .padding(.horizontal, 16).padding(.vertical, 10)
    }


}


/// What transcript rows read from the Store's hosts. The conversation view derives it and the transcript compares it,
/// so another agent's status or activity no longer rebuilds every row of an open chat (#1127).
struct CompanionTranscriptEntryState: Equatable, Sendable {
    var canRetry: Bool
    var canRemoveQueued: Bool
    var canRespond: Bool
    var persistentApprovals: Bool
    var hostName: String?
    var richContentAvailable: Bool
    var richContentUnavailableMessage: String
    var recoveryIsVisible: Bool

    func equalsIgnoringCanRetry(_ other: Self) -> Bool {
        canRemoveQueued == other.canRemoveQueued
            && canRespond == other.canRespond
            && persistentApprovals == other.persistentApprovals
            && hostName == other.hostName
            && richContentAvailable == other.richContentAvailable
            && richContentUnavailableMessage == other.richContentUnavailableMessage
            && recoveryIsVisible == other.recoveryIsVisible
    }
}

/// StateObject's autoclosure computes the seed once per mounted target, not per discarded View initializer.
/// This owner retains immutable values only; composer and all mutable reading State stay outside it.
@MainActor private final class CompanionReadingSeed: ObservableObject {
    nonisolated deinit {}
    let value: CompanionReadingOpening

    init(store: CompanionStore, target: CompanionTarget, bookmark: CompanionReadingBookmark? = nil) {
        let bookmark = bookmark ?? store.readingBookmark(for: target)
        value = CompanionReadingOpening(position: bookmark.position, hasMounted: bookmark.hasMounted,
            initialLimit: Self.initialEntryLimit, rows: store.timelineRows(for: target))
        #if DEBUG
        CompanionReadingOpeningProbe.didComputeSeed?(target)
        #endif
    }
    private static var initialEntryLimit: Int {
        #if DEBUG
        // A small deterministic window exercises prepend behavior without 150 UI gestures on hosted runners.
        if ProcessInfo.processInfo.arguments.contains("--companion-preview-reading") { return 20 }
        #endif
        return CompanionTimelineWindow.pageSize
    }

}

private struct CompanionReadingSeedScope<Content: View>: View {
    @StateObject private var seed: CompanionReadingSeed
    @ViewBuilder var content: (CompanionReadingOpening) -> Content

    init(store: CompanionStore, target: CompanionTarget, bookmark: CompanionReadingBookmark? = nil,
         @ViewBuilder content: @escaping (CompanionReadingOpening) -> Content) {
        _seed = StateObject(wrappedValue: CompanionReadingSeed(store: store, target: target, bookmark: bookmark))
        self.content = content
    }
    var body: some View { content(seed.value) }
}

/// Only the transcript unmounts when a retained chat is hidden. Composer/header State stays above this boundary.
private struct CompanionConversationTranscript<Header: View>: View, Equatable {
    @Environment(\.companionPerformanceCounter) private var performanceCounter
    @Bindable var store: CompanionStore
    let target: CompanionTarget
    let opening: CompanionReadingOpening
    let headerClearance: Double
    let readingBookmarkOverride: CompanionReadingBookmark?
    let composerMemory: CompanionComposerMemory
    let entryCapabilities: CompanionCapabilities
    /// Row inputs derived from hosts, compared here instead of observed by this body (#1127).
    let entryState: CompanionTranscriptEntryState
    let isPrewarming: Bool
    let decisionChatJump: CompanionDecisionChatJump?
    let beginDecisionChatJump: (UUID) -> Bool
    let finishDecisionChatJump: (UUID) -> Void
    let dismissComposer: () -> Void
    /// Whether the oldest loaded message is laid out, and what loads the page before it.
    @ViewBuilder var header: (Bool, @escaping () -> Void) -> Header
    @State private var followLatest = true
    @State private var readingScrollPosition = ScrollPosition(edge: .bottom)
    @State private var openingWindowStartID: String?
    /// The older page this transcript is reading. It ends with the mount, which alone can keep the reader's place as it joins.
    @State private var earlierLoad: Task<Void, Never>?
    /// How many entries from `openingWindowStartID` to lay out; nil reaches the newest.
    @State private var windowEndLimit: Int?
    @ScaledMetric(relativeTo: .body) private var navigationClearance: CGFloat = 40
    @State private var transcriptLayout: CompanionTranscriptLayoutState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if DEBUG
    @State private var openingID = UUID()
    @State private var followPauseCount = 0
    @State private var followSawDeceleration = false
    #endif
    /// How many of the newest timeline entries are laid out; Show earlier messages adds a page.
    @State private var shownEntries = CompanionTimelineWindow.pageSize
    @State private var liveSnapshots = CompanionTranscriptLiveSnapshots()
    @State private var settledCache = CompanionTranscriptSectionCache(collectsScopeMetadata: true)
    @State private var tailCache = CompanionTranscriptSectionCache(collectsScopeMetadata: false)
    @State private var splitState = CompanionTranscriptSplitState()
    @State private var frameSink = CompanionLayoutFrameSink()
    @State private var frameSignal = CompanionLayoutFrameSignal()
    @State private var settledInvalidator = CompanionSettledLayoutInvalidator()
    @State private var settledHeightVersion: UInt64 = 0
    @State private var quietSettleGeneration: UInt64 = 0
    @State private var viewportVisibility = CompanionTranscriptViewportVisibility()
    @State private var renderIntent = CompanionStreamRenderIntent()
    @State private var mountToken = CompanionReadingMountRegistry.makeToken()
    @State private var hasDisappeared = false
    @State private var hasInitializedMount = false
    @State private var lastTrailingEntryID: String?

    init(store: CompanionStore, target: CompanionTarget, opening: CompanionReadingOpening, headerClearance: Double,
         isPrewarming: Bool = false, bookmark: CompanionReadingBookmark? = nil,
         composerMemory: CompanionComposerMemory,
         decisionChatJump: CompanionDecisionChatJump?, entryCapabilities: CompanionCapabilities, entryState: CompanionTranscriptEntryState,
         beginDecisionChatJump: @escaping (UUID) -> Bool,
         finishDecisionChatJump: @escaping (UUID) -> Void,
         dismissComposer: @escaping () -> Void,
         @ViewBuilder header: @escaping (Bool, @escaping () -> Void) -> Header) {
        self.store = store
        self.target = target
        self.opening = opening
        self.headerClearance = headerClearance
        self.readingBookmarkOverride = bookmark
        self.composerMemory = composerMemory
        self.entryCapabilities = entryCapabilities
        self.entryState = entryState
        self.isPrewarming = isPrewarming
        self.decisionChatJump = decisionChatJump
        self.beginDecisionChatJump = beginDecisionChatJump
        self.finishDecisionChatJump = finishDecisionChatJump
        self.dismissComposer = dismissComposer
        self.header = header
        // Repeated View initialization copies only this cached value. No Store lookup or text slicing runs here.
        _followLatest = State(initialValue: opening.followsLatest)
        _transcriptLayout = State(initialValue: CompanionTranscriptLayoutState(atLatest: opening.followsLatest))
        _shownEntries = State(initialValue: opening.shownEntries)
        _openingWindowStartID = State(initialValue: opening.entryID)
        _windowEndLimit = State(initialValue: opening.entryID == nil ? nil : opening.windowLimit)
        _readingScrollPosition = State(initialValue: ScrollPosition(edge: opening.entryID == nil ? .bottom : .top))
    }

    // Ignore generated closures, not their display inputs. Builders resolve Store values when invoked,
    // and their parent State wrappers keep the same storage. Own Observation/State/environment updates
    // still invalidate this view; only identical parent-to-child values skip the duplicate projection.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.target == rhs.target && lhs.opening == rhs.opening
            && lhs.headerClearance == rhs.headerClearance && lhs.isPrewarming == rhs.isPrewarming
            && lhs.readingBookmarkOverride === rhs.readingBookmarkOverride
            && lhs.composerMemory === rhs.composerMemory
            && lhs.decisionChatJump?.id == rhs.decisionChatJump?.id
            && lhs.entryCapabilities == rhs.entryCapabilities && lhs.entryState == rhs.entryState
    }

    private var readingBookmark: CompanionReadingBookmark { readingBookmarkOverride ?? store.readingBookmark(for: target) }
    private var readingViewport: CompanionReadingViewport { readingBookmark.viewport }
    private var conversation: CompanionConversation { store.transcriptConversation(for: target) }
    /// Only the control for earlier messages precedes actual entries.
    private var hasTimelineHeader: Bool { conversation.hasEarlierMessages }

    private var showsLatestControl: Bool { showsLatestControl(atLatest: transcriptLayout.atLatest) }

    private func showsLatestControl(atLatest: Bool) -> Bool {
        guard !conversation.items.isEmpty else { return false }
        if !followLatest && readingViewport.hasLaterEntries { return true }
        // The paused semantic choice can present Latest before layout, without saving or cancelling restoration.
        guard let metrics = readingViewport.metrics else { return !followLatest }
        return !atLatest && CompanionReadingPosition(followsLatest: followLatest).showsLatestButton(metrics)
    }

    var body: some View {
        #if DEBUG
        let _ = CompanionConversationBuildProbe.record?(.timeline, target)
        #endif
        let _ = performanceCounter?.redraw(.transcript)
        let _ = quietSettleGeneration
        let rows = store.transcriptTimelineRows(for: target, performanceCounter: performanceCounter)
        let viewport = readingViewport
        if !isPrewarming && !hasDisappeared {
            if CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: mountToken) {
                // A prior mount has not yet delivered its deferred `.onDisappear`; clear its
                // stale geometry before this mount lays out and claim ownership so that late
                // `.onDisappear` (or a late body re-evaluation) cannot wipe this mount's geometry.
                viewport.clearGeometry()
            }
        }
        if ownsReadingViewport {
            frameSink.bind(
                viewport: viewport,
                signal: frameSignal,
                visibility: viewportVisibility,
                mountToken: isPrewarming ? nil : mountToken
            )
        } else {
            frameSink.unbind()
        }
        frameSink.shouldNotifySignal = !followLatest || viewport.isRestoring || !hasInitializedMount
        let renderScope = CompanionStreamRenderIntent.Scope(target: target, sessionID: conversation.sessionID)
        let renderPresentation = renderIntent.beginFrame(scope: renderScope, receipt: liveSnapshots.scoped)
        let window = openingWindowStartID.flatMap { CompanionTimelineWindow(rows: rows, startingAt: $0, limit: windowEndLimit ?? .max, deferred: renderPresentation, intent: renderIntent) }
            ?? splitState.buildWindow(
                in: rows,
                target: target,
                limit: shownEntries,
                followLatest: followLatest,
                bookmarkEntryID: readingBookmark.position.entryID,
                allowsHold: openingWindowStartID == nil && !entryState.recoveryIsVisible,
                deferred: renderPresentation,
                intent: renderIntent
            )
        let renderInputs = renderIntent.endFrame()
        let entries = window.entries
        if ownsReadingViewport {
            viewport.hasLaterEntries = window.laterCount > 0
        }
        let hasReply = CompanionTimelineEntry.hasReply(in: entries)
        #if DEBUG
        let _ = traceOpening(.body, firstEntryID: entries.first?.id)
        #endif
        let horizontalPadding: CGFloat = dynamicTypeSize.isAccessibilitySize ? 14 : 22
        let isAccessibilitySize = dynamicTypeSize.isAccessibilitySize
        let fullEndHeight = Double(CompanionTranscriptEndSpacer.markerHeight + navigationClearance)
        return ScrollViewReader { proxy in
            let scroll = transcriptScroll(rows: rows, window: window, entries: entries, hasReply: hasReply, horizontalPadding: horizontalPadding)
            let tracked = trackingReadingPosition(scroll, rows: rows, entries: entries, proxy: proxy,
                                                  fullEndHeight: fullEndHeight, isAccessibilitySize: isAccessibilitySize)
            let decorated = decoratingTranscript(tracked, renderScope: renderScope, renderInputs: renderInputs, proxy: proxy)
            observingTranscriptLifecycle(decorated, rows: rows, entries: entries, viewport: viewport, proxy: proxy)
        }
    }

    // `body` is split into these stages, in modifier order: as one expression it took seconds to type-check.
    private func transcriptScroll(rows: [CompanionTimelineRow], window: CompanionTimelineWindow, entries: [CompanionTimelineEntry],
                                  hasReply: Bool, horizontalPadding: CGFloat) -> some View {
        // A plain stack of the newest entries, not a lazy one: it re-estimated row heights as you scrolled, adding
        // and dropping rows at the screen's edge pass after pass, and stalled the main thread (#188). A long reply
        // is a row per slice, so no row is far taller than the screen.
        // Each entry sets its own spacing, never negative.
        let items = conversation.items
        let expansion = store.transcriptExpansion(for: target)
        let hintRowID = CompanionContentReference.hintRowID(in: rows, richContentAvailable: entryState.richContentAvailable)
        let allQueuePositions = CompanionChatActivity.approvalQueuePositions(in: items)
        let structuralEntries = entries.map(\.structuralNormalized)
        let leadingRemovesTopPadding = !hasTimelineHeader && window.hiddenCount == 0
        let allowsWindowHold = followLatest && openingWindowStartID == nil && !entryState.recoveryIsVisible
        let holdTailForInteraction = (readingViewport.isInteracting || readingViewport.gesture.hasStarted || readingViewport.isRestoring)
            && openingWindowStartID == nil && !entryState.recoveryIsVisible
        let split = CompanionTranscriptSplit.split(
            structuralEntries,
            target: target,
            state: splitState,
            allowsWindowHold: allowsWindowHold,
            holdTailForInteraction: holdTailForInteraction,
            shownEntries: shownEntries
        )
        let hasTrailingLive = structuralEntries.contains(where: CompanionTranscriptSplit.isLiveTailEntry)
        let freezeUnconfirmedStat = (hasTrailingLive || splitState.pendingQuietSettle) && (allowsWindowHold || holdTailForInteraction)
        let settledHintRowID = hintRowID.flatMap { id in
            split.settled.contains(where: { $0.endsRow && $0.rowID == id }) ? id : nil
        }
        let tailHintRowID = hintRowID.flatMap { id in
            split.tail.contains(where: { $0.endsRow && $0.rowID == id }) ? id : nil
        }
        let settledQueuePositions = CompanionTranscriptSectionCache.filteredQueuePositions(allQueuePositions, for: split.settled)
        let tailQueuePositions = CompanionTranscriptSectionCache.filteredQueuePositions(allQueuePositions, for: split.tail)
        let settledRevision = settledCache.update(
            entries: split.settled,
            removesLeadingTopPadding: leadingRemovesTopPadding,
            hintRowID: settledHintRowID,
            queuePositions: settledQueuePositions,
            target: target,
            entryCapabilities: entryCapabilities,
            entryState: entryState
        )
        let tailRevision = tailCache.update(
            entries: split.tail,
            removesLeadingTopPadding: leadingRemovesTopPadding && split.settled.isEmpty,
            hintRowID: tailHintRowID,
            queuePositions: tailQueuePositions,
            target: target,
            entryCapabilities: entryCapabilities,
            entryState: entryState
        )
        if split.settled.isEmpty { frameSink.clearSettled() }
        if split.tail.isEmpty { frameSink.clearTail() }
        viewportVisibility.prune(keeping: Set(structuralEntries.map(\.id)))
        return ScrollView {
            CompanionTranscriptRootLayout(topPadding: 24, sink: frameSink, settledHeightVersion: settledHeightVersion) {
                VStack(alignment: .leading, spacing: 22) {
                    header(window.hiddenCount == 0, loadEarlier)
                    if window.hiddenCount > 0 {
                        Button("Show earlier messages", systemImage: "arrow.up.circle") {
                            showEarlier(in: rows)
                        }
                            .font(.caption).frame(maxWidth: .infinity)
                            .accessibilityIdentifier("companion-show-earlier")
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilitySortPriority(3)
                .layoutValue(key: CompanionTranscriptPartKey.self, value: .header)
                if !split.settled.isEmpty {
                    CompanionSettledHostBridge(
                        revision: settledRevision,
                        cache: settledCache,
                        store: store,
                        expansion: expansion,
                        frameSink: frameSink,
                        invalidator: settledInvalidator,
                        viewportVisibility: viewportVisibility,
                        splitState: splitState,
                        freezeUnconfirmedStatRevision: freezeUnconfirmedStat,
                        onChildHeightChanged: { settledHeightVersion &+= 1 },
                        onAccessibilityFocusInSettled: { focus in
                            guard ownsReadingViewport else { return }
                            let wasFollowing = followLatest
                            setFollowing(false, reason: .nativeUpward)
                            switch focus {
                            case .pausedInPlace(let liveNormalizedOffset):
                                // Only when transitioning from following -> paused: capture the bookmark
                                // from the live scroll position (not cached metrics) BEFORE detaching
                                // `.bottom`, so a freshly opened following chat's default (nil, 0) bookmark
                                // cannot jump to top on the next chunk. Leave already-paused state untouched
                                // so any pending layout compensation above the reader stays intact.
                                guard wasFollowing else { return }
                                let currentOffset = liveNormalizedOffset.map { max(0, $0) }
                                    ?? readingViewport.metrics.map { max(0, $0.normalizedOffset) }
                                if let currentOffset {
                                    if canRecordReadingPosition, !readingViewport.preserveBookmarkUntilUserAction {
                                        readingBookmark.position.followsLatest = false
                                        readingBookmark.position.capture(offset: currentOffset, frames: readingViewport.frames,
                                                                         headerClearance: headerClearance)
                                    }
                                    if readingScrollPosition.edge == .bottom {
                                        readingScrollPosition.scrollTo(y: currentOffset)
                                    }
                                }
                            case .revealed(let revealedNormalizedOffset):
                                let targetOffset = max(0, revealedNormalizedOffset)
                                frameSink.advancePositionGeneration()
                                readingScrollPosition.scrollTo(y: targetOffset)
                                guard canRecordReadingPosition, !readingViewport.preserveBookmarkUntilUserAction else { return }
                                readingViewport.isRestoring = false
                                readingViewport.restoreOffset = nil
                                readingBookmark.position.followsLatest = false
                                readingBookmark.position.entryID = nil
                                readingBookmark.position.distanceFromEntry = 0
                                readingBookmark.position.offset = targetOffset
                            }
                        }
                    )
                    .accessibilityElement(children: .contain)
                    .accessibilitySortPriority(2)
                    .layoutValue(key: CompanionTranscriptPartKey.self, value: .settled)
                }
                if !split.tail.isEmpty {
                    CompanionTranscriptTailSection(
                        revision: tailRevision,
                        cache: tailCache,
                        store: store,
                        expansion: expansion,
                        liveSnapshots: liveSnapshots,
                        frameSink: frameSink,
                        viewportVisibility: viewportVisibility
                    )
                    .equatable()
                    .modifier(CompanionTranscriptTailAccessibilityOrder())
                    .accessibilitySortPriority(1)
                    .layoutValue(key: CompanionTranscriptPartKey.self, value: .tail)
                }
                CompanionTranscriptLayoutReader(layout: transcriptLayout) { value in
                    CompanionTranscriptEndSpacer(horizontalPadding: horizontalPadding, navigationClearance: navigationClearance,
                                                 heightLimit: value.limit) {
                        hasReply || showsLatestControl(atLatest: value.atLatest)
                    }
                }
                .id("latest")
                .companionLayoutProbe("companion-transcript-end")
                .accessibilityElement(children: .contain)
                .accessibilitySortPriority(0)
                .layoutValue(key: CompanionTranscriptPartKey.self, value: .endSpacer)
            }
            // Group chronological sections across the child UIKit hosting boundary.
            .accessibilityElement(children: .contain)
            .scrollTargetLayout()
            .padding(.horizontal, horizontalPadding)
            .padding(.top, 24)
            .coordinateSpace(name: "companion-transcript-content")
            .background {
                CompanionNativeScrollTopObserver(requested: {
                    guard ownsReadingViewport else { return }
                    nativeScrollToTopRequested()
                },
                    pending: { ownsReadingViewport && readingViewport.isScrollingToTop },
                    repaired: {
                        guard ownsReadingViewport else { return }
                        // Pair the one-shot UIKit repair with its SwiftUI target before native delegate callbacks.
                        readingScrollPosition.scrollTo(edge: .top)
                        traceFollow(reason: .nativeTopRepair, previous: followLatest, next: followLatest)
                    },
                    geometryChanged: {
                        guard ownsReadingViewport else { return }
                        readingViewport.nativeMetrics = $0
                        if readingViewport.metrics == nil, $0.containerHeight > 0, $0.contentHeight > 0,
                           !readingViewport.frames.isEmpty {
                            Task { @MainActor in
                                guard ownsReadingViewport,
                                      readingViewport.metrics == nil,
                                      !readingViewport.frames.isEmpty else { return }
                                syncReadingFrameObservers()
                            }
                        }
                    })
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            .frame(maxWidth: 860)
            .frame(maxWidth: .infinity)
        }
    }

    private func trackingReadingPosition(_ transcript: some View, rows: [CompanionTimelineRow], entries: [CompanionTimelineEntry],
                                         proxy: ScrollViewProxy,
                                         fullEndHeight: Double, isAccessibilitySize: Bool) -> some View {
        transcript
        .scrollPosition($readingScrollPosition)
        .defaultScrollAnchor(readingScrollPosition.edge == .bottom ? .bottom : .top, for: .initialOffset)
        .defaultScrollAnchor(openingWindowStartID == nil ? .bottom : .top, for: .alignment)
        // Away from the latest, keep what you're reading still as rows resize. Anchored to the bottom there, a reply
        // taller than the screen moved the offset with each of the lazy stack's height estimates, which never settled.
        .defaultScrollAnchor(followLatest ? .bottom : .top, for: .sizeChanges)
        // Your dragging stops following and reaching the latest resumes it, rather than the end marker's appear and
        // disappear: under a reply taller than the screen the lazy stack kept realising and dropping the marker as it
        // re-estimated, and each flip re-rendered the conversation, which never settled (#180). Rows loading, the
        // keyboard and the composer resizing don't stop following.
        .onScrollPhaseChange { old, phase, context in
            readingScrollPhaseChanged(from: old, to: phase, metrics: Self.metrics(context.geometry), proxy: proxy)
        }
        // The viewport doesn't depend on the content, so limiting the end run can't feed back into this.
        .onScrollGeometryChange(for: CGFloat?.self) { geometry in
            guard geometry.containerSize.height > 0 else { return nil }
            let viewport = geometry.containerSize.height - geometry.contentInsets.top - geometry.contentInsets.bottom
            return CompanionTranscriptEnd.heightLimit(fullHeight: fullEndHeight, viewport: Double(viewport),
                                                      isAccessibilitySize: isAccessibilitySize).map { CGFloat($0) }
        } action: { _, limit in
            if transcriptLayout.limit != limit { transcriptLayout.limit = limit }
        }
        .onScrollGeometryChange(for: ScrollGeometry.self, of: { $0 }) { old, new in
            AnnexTelemetry.shared.measurePerformance(.scrollGeometry, messageCount: conversation.items.count) {
                // Nothing refreshes the row flags of a transcript that lost the viewport, so draw all of its rows.
                guard ownsReadingViewport else { return viewportVisibility.reset() }
                guard new.contentSize.height > 0 else { return }
                let metrics = Self.metrics(new)
                let hasRoom = new.containerSize.height > 0
                viewportVisibility.coveredMetrics = hasRoom ? nil : metrics
                guard hasRoom else {
                    // No room to read in between the bars and the keyboard, but rows still show through them.
                    viewportVisibility.update(frames: readingViewport.frames, metrics: metrics)
                    return
                }
                let scrolledUp = Self.scrolledUp(from: old, to: new, beforeLast: readingViewport.previousMetrics,
                                                currentViewport: readingViewport.nativeMetrics)
                traceUpwardGeometry(from: Self.metrics(old), to: metrics, recognized: scrolledUp)
                readingViewport.previousMetrics = Self.metrics(old)
                readingViewport.metrics = metrics
                #if DEBUG
                traceOpening(.geometry, firstEntryID: entries.first?.id)
                #endif
                // Process user/native scroll ownership before claiming pending layout frames so a drag,
                // native-top arrival, or non-pan upward scroll is already reflected when frames commit
                // synchronously in this same update.
                let completedNativeTop: Bool
                if canRecordReadingPosition, !readingViewport.preserveBookmarkUntilUserAction {
                    completedNativeTop = completeNativeTopArrival(metrics)
                    if !readingViewport.isScrollingToTop {
                        if readingViewport.isInteracting {
                            frameSink.advancePositionGeneration()
                            if readingViewport.gesture.movedUp(to: metrics.normalizedOffset) { setFollowing(false, reason: .gesture) }
                        }
                        if !readingViewport.isInteracting && !readingViewport.isRestoring && !completedNativeTop && scrolledUp,
                           readingViewport.restoration == nil || readingViewport.restoration?.outcome != nil {
                            frameSink.advancePositionGeneration()
                        }
                    }
                } else {
                    completedNativeTop = false
                }
                // PRIMARY frame consumer: claim any pending layout frames synchronously in the same
                // update as scroll geometry so frames and metrics form one coherent snapshot.
                let savedInFramesHandler: Bool
                // Rotation can change the bar inset in a separate pass from the row reflow.
                let clearanceChanged = !followLatest && !readingViewport.isInteracting
                    && readingBookmark.position.clearanceChange(to: headerClearance) != 0
                if frameSink.hasPendingCommit || clearanceChanged {
                    savedInFramesHandler = handleReadingFramesUpdated(rows: rows, entries: entries, fromScrollGeometry: true,
                                                                      clearanceChanged: clearanceChanged)
                } else {
                    savedInFramesHandler = false
                    syncReadingFrameObservers()
                }
                transcriptLayout.recordAtLatest(metrics.isAtTrueBottom && !readingViewport.hasLaterEntries)
                // Within a screen of a bounded window's end, add the next page below. The reading position stays put.
                if readingViewport.hasLaterEntries, !readingViewport.isRestoring,
                   metrics.maximumOffset - metrics.normalizedOffset <= metrics.containerHeight {
                    windowEndLimit = entries.count + CompanionTimelineWindow.pageSize
                }
                guard canRecordReadingPosition, !readingViewport.preserveBookmarkUntilUserAction else { return }
                if readingViewport.isScrollingToTop { return }
                // Rotation can reflow the rows, resize the inset viewport and roll back the
                // offset in separate passes, even after the first pin reached the new bottom.
                let viewportChanged = old.containerSize != new.containerSize || old.contentInsets != new.contentInsets
                if followLatest, !readingViewport.isInteracting, !readingViewport.gesture.hasStarted,
                   !readingViewport.isRestoring,
                   viewportChanged || metrics.needsBottomPin(after: Self.metrics(old), scrolledUp: scrolledUp) {
                    frameSink.advancePositionGeneration()
                    // Latest uses the proxy and can leave a previous numeric target bound.
                    // Let the edge track subsequent changes to the available height.
                    if viewportChanged, readingScrollPosition.edge != .bottom {
                        readingScrollPosition.scrollTo(edge: .bottom)
                    }
                    proxy.scrollTo("latest", anchor: .bottom)
                    let expectedGeneration = frameSink.positionGeneration
                    Task { @MainActor in
                        @MainActor func needsFollowUpBottomPin() -> Bool {
                            ownsReadingViewport
                                && followLatest
                                && !readingViewport.isInteracting
                                && !readingViewport.gesture.hasStarted
                                && !readingViewport.isRestoring
                                && !readingViewport.isScrollingToTop
                                && frameSink.positionGeneration == expectedGeneration
                                && !(liveViewportMetrics?.isAtTrueBottom ?? true)
                        }
                        if needsFollowUpBottomPin() {
                            if readingScrollPosition.edge != .bottom, let live = liveViewportMetrics {
                                readingScrollPosition.scrollTo(y: live.maximumOffset)
                            }
                            proxy.scrollTo("latest", anchor: .bottom)
                            await Task.yield()
                            if needsFollowUpBottomPin() {
                                if readingScrollPosition.edge != .bottom, let live = liveViewportMetrics {
                                    readingScrollPosition.scrollTo(y: live.maximumOffset)
                                }
                                proxy.scrollTo("latest", anchor: .bottom)
                            }
                        }
                    }
                }
                let didCompleteRestore: Bool
                if readingViewport.isRestoring {
                    guard let restoreOffset = readingViewport.restoreOffset,
                          abs((readingViewport.frameContentHeight ?? -1) - metrics.contentHeight) < 1 else { return }
                    let desired = min(restoreOffset, metrics.maximumOffset)
                    guard abs(metrics.normalizedOffset - desired) <= 1 else { return }
                    readingViewport.isRestoring = false
                    saveReadingPosition(metrics)
                    didCompleteRestore = true
                } else {
                    didCompleteRestore = false
                }
                if !didCompleteRestore && metrics.isAtTrueBottom { setFollowing(true, reason: .bottom) }
                else if !readingViewport.isInteracting && followLatest && scrolledUp { setFollowing(false, reason: .nativeUpward) }
                // Arriving at the top from the status bar isn't asking for more; scrolling on from there is.
                let pulledUp = readingViewport.isInteracting && new.contentOffset.y < old.contentOffset.y
                if !completedNativeTop, scrolledUp || pulledUp { loadEarlierNearTop(metrics) }
                if didCompleteRestore || savedInFramesHandler { return }
                // A native upward animation keeps its current bookmark even if a chunk's height preference lags.
                // Otherwise restoration can undo the jump. Layout changes still restore the existing entry first.
                // While frame and content heights mismatch, a non-interacting sample at the physical top
                // (`<= 1`, e.g. 0.8 -> 0) must not capture an entry against stale frames.
                let framesMatchContent = abs((readingViewport.frameContentHeight ?? -1) - metrics.contentHeight) < 1
                if framesMatchContent || readingViewport.isInteracting {
                    let contentHeightChanged = abs(Double(new.contentSize.height - old.contentSize.height)) >= 0.5
                    if readingViewport.isInteracting || contentHeightChanged || readingPositionWouldChange(for: metrics) {
                        saveReadingPosition(metrics)
                    }
                } else if scrolledUp {
                    if metrics.normalizedOffset <= 1 {
                        savePlainPhysicalTopBookmark()
                    } else {
                        saveReadingPosition(metrics)
                    }
                }
            }
        }
        // Fallback consumer for layouts that change row frames without changing ScrollGeometry.
        .onChange(of: frameSignal.revision, initial: true) { _, _ in
            _ = handleReadingFramesUpdated(rows: rows, entries: entries)
        }
    }

    private var liveViewportMetrics: CompanionScrollMetrics? {
        readingViewport.metrics ?? readingViewport.nativeMetrics.flatMap {
            $0.containerHeight > 0 && $0.contentHeight > 0 ? $0 : nil
        }
    }

    private func syncReadingFrameObservers() {
        let frames = readingViewport.frames
        let metrics = liveViewportMetrics
        let visibleHeight = metrics.map { max(0, $0.containerHeight - $0.topInset - $0.bottomInset) } ?? 0
        let currentOffset = metrics?.normalizedOffset ?? 0
        CompanionChatPerformance.viewport(target: target, messageCount: conversation.items.count, frames: frames,
            offset: currentOffset, height: visibleHeight)
        if let metrics { viewportVisibility.update(frames: frames, metrics: metrics) }
    }

    @discardableResult
    private func handleReadingFramesUpdated(
        rows: [CompanionTimelineRow],
        entries: [CompanionTimelineEntry],
        fromScrollGeometry: Bool = false,
        clearanceChanged: Bool = false
    ) -> Bool {
        AnnexTelemetry.shared.measurePerformance(.readingPreference, messageCount: conversation.items.count) {
            guard ownsReadingViewport else { return false }
            let previousFrames = readingViewport.frames
            let previousFrameContentHeight = readingViewport.frameContentHeight
            let commit = frameSink.commitPendingWithGeneration(to: readingViewport)
            guard commit.claimed || clearanceChanged else { return false }
            let frames = readingViewport.frames
            syncReadingFrameObservers()
            guard !frames.isEmpty else { return false }
            #if DEBUG
            traceOpening(.frames, firstEntryID: entries.first?.id)
            #endif
            guard !readingViewport.isScrollingToTop, !readingViewport.preserveBookmarkUntilUserAction,
                  readingViewport.restoration?.outcome != nil || readingViewport.restoration == nil else { return false }
            guard canRecordReadingPosition, !followLatest, !readingViewport.isInteracting else { return false }

            @MainActor func issueCompensationScroll(to offset: Double, deferOffGeometry: Bool) {
                readingViewport.holdForScroll()
                readingViewport.restoreOffset = offset
                #if DEBUG
                guard CompanionReadingRestoreProbe.deliver?(conversation.historyRevision, 0, offset, { _ in }) ?? true else { return }
                #endif
                frameSink.advancePositionGeneration()
                if deferOffGeometry {
                    // Defer fresh layout-growth compensation off the re-entrant `onScrollGeometryChange`
                    // stack so a same-frame `.bottom -> y` detach cannot drop the scroll; explicit
                    // in-flight holds (e.g. `Show earlier`) still scroll synchronously.
                    let expectedGeneration = frameSink.positionGeneration
                    Task { @MainActor in
                        guard ownsReadingViewport,
                              readingViewport.isRestoring,
                              readingViewport.restoreOffset == offset,
                              frameSink.positionGeneration == expectedGeneration,
                              !followLatest else { return }
                        readingScrollPosition.scrollTo(y: offset)
                    }
                } else {
                    readingScrollPosition.scrollTo(y: offset)
                }
            }

            let saved = readingBookmark.position
            let anchorMoved: Bool = {
                guard let entryID = saved.entryID,
                      let oldFrame = previousFrames[entryID],
                      let newFrame = frames[entryID] else { return false }
                return saved.clearanceChange(to: headerClearance) != 0 || abs(newFrame.lowerBound - oldFrame.lowerBound) >= 0.5
            }()

            // Explicit in-flight scroll hold (Show earlier prepend, jump(to:), or multi-batch compensation).
            if readingViewport.isRestoring {
                // Prepend hold (`restoreOffset == nil`) requires a current-generation batch measured after
                // `showEarlier`; an in-flight compensation (`restoreOffset != nil`) also folds in a
                // second growth batch if the saved entry moved again so multi-batch movement adds up.
                guard commit.isCurrentGeneration || (readingViewport.restoreOffset != nil && anchorMoved) else {
                    return false
                }
                if let entryID = saved.entryID, frames[entryID] == nil { return false }
                let offset = saved.restoredOffset(frames: frames, rows: rows, headerClearance: headerClearance)
                if let metrics = readingViewport.metrics,
                   abs(metrics.contentHeight - (readingViewport.frameContentHeight ?? -1)) < 1,
                   abs(metrics.normalizedOffset - min(offset, metrics.maximumOffset)) <= 1 {
                    readingViewport.isRestoring = false
                    saveReadingPosition(metrics)
                    return true
                } else if commit.claimed || readingViewport.restoreOffset != offset {
                    issueCompensationScroll(to: offset, deferOffGeometry: false)
                }
                return false
            }

            // A clearance-only update uses the current frames. An actual frame batch
            // must still belong to the current scroll generation.
            guard (!commit.claimed || commit.isCurrentGeneration) && anchorMoved else {
                if let metrics = readingViewport.metrics,
                   abs(metrics.contentHeight - (readingViewport.frameContentHeight ?? -1)) < 1 {
                    let contentHeightChanged = previousFrameContentHeight.map {
                        abs((readingViewport.frameContentHeight ?? $0) - $0) >= 0.5
                    } ?? false
                    if readingPositionWouldChange(for: metrics) || (commit.isCurrentGeneration && contentHeightChanged) {
                        saveReadingPosition(metrics)
                        return true
                    }
                }
                return false
            }

            let offset = saved.restoredOffset(frames: frames, rows: rows, headerClearance: headerClearance)
            if let metrics = readingViewport.metrics,
               abs(metrics.contentHeight - (readingViewport.frameContentHeight ?? -1)) < 1,
               abs(metrics.normalizedOffset - min(offset, metrics.maximumOffset)) <= 1 {
                saveReadingPosition(metrics)
                return true
            } else if abs(offset - (readingViewport.metrics?.normalizedOffset ?? offset)) > 1 {
                issueCompensationScroll(to: offset, deferOffGeometry: fromScrollGeometry)
            }
            return false
        }
    }

    private func decoratingTranscript(_ transcript: some View,
                                      renderScope: CompanionStreamRenderIntent.Scope, renderInputs: [CompanionDeferredMarkdown.Input],
                                      proxy: ScrollViewProxy) -> some View {
        transcript
        .background {
            CompanionReadingTouchObserver {
                guard ownsReadingViewport else { return }
                cancelNativeScrollToTop()
                cancelReadingRestoration(.touch)
            }.allowsHitTesting(false).accessibilityHidden(true)
        }
        // Soft at the top, like Messages: the transcript scrolls under the floating header instead of meeting a band.
        .scrollEdgeEffectStyle(.soft, for: .top)
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier("companion-transcript")
        .modifier(CompanionStreamingTimelineRender(
            store: store,
            scope: renderScope,
            renderIntent: renderIntent,
            inputs: renderInputs,
            snapshots: Binding(get: { liveSnapshots.scoped }, set: { liveSnapshots.scoped = $0 })
        ))
        #if DEBUG
        .onAppear {
            CompanionReadingRestoreProbe.positionController?(target, { offset in
                frameSink.advancePositionGeneration()
                readingScrollPosition.scrollTo(y: offset)
            })
            CompanionReadingRestoreProbe.latestController?(target, { jump(to: nil, forward: true, proxy: proxy) })
            CompanionReadingRestoreProbe.stopJumpController?(target, { id, forward in jump(to: id, forward: forward, proxy: proxy) })
        }
        .accessibilityValue("Following: \(followLatest ? 1 : 0); pauses: \(followPauseCount); decelerated: \(followSawDeceleration ? 1 : 0)", isEnabled: tracesFollow)
        #endif
        // Simultaneous recognition leaves links, cards and text selection in charge
        // of their own gestures. Blank transcript space also ends editing.
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { dismissComposer() })
        .overlay(alignment: .bottom) {
            CompanionTranscriptLayoutReader(layout: transcriptLayout) { value in
                if showsLatestControl(atLatest: value.atLatest) {
                    CompanionTranscriptLatest { jump(to: nil, forward: true, proxy: proxy) }.padding(8)
                }
            }
        }
    }

    private struct QuietSettleKey: Equatable {
        var target: CompanionTarget
        var needsSettle: Bool
        var itemsRevision: UUID
        var sessionID: String?
        var followLatest: Bool
        var allowsHold: Bool
    }

    private func observingTranscriptLifecycle(_ transcript: some View, rows: [CompanionTimelineRow], entries: [CompanionTimelineEntry],
                                              viewport: CompanionReadingViewport, proxy: ScrollViewProxy) -> some View {
        let allowsWindowHold = followLatest && openingWindowStartID == nil && !entryState.recoveryIsVisible
        let hasTrailingLive = entries.contains(where: CompanionTranscriptSplit.isLiveTailEntry)
        let needsQuietSettle = splitState.pendingQuietSettle && !hasTrailingLive && allowsWindowHold
        let expectedItemsRevision = conversation.itemsRevision
        let expectedSessionID = conversation.sessionID
        return transcript
        .task(id: QuietSettleKey(
            target: target,
            needsSettle: needsQuietSettle,
            itemsRevision: expectedItemsRevision,
            sessionID: expectedSessionID,
            followLatest: followLatest,
            allowsHold: allowsWindowHold
        )) {
            guard needsQuietSettle else { return }
            let quietDelay: Duration = .milliseconds(350)
            let typingCooldown: Double = 0.8
            while !Task.isCancelled {
                try? await Task.sleep(for: quietDelay)
                guard !Task.isCancelled else { return }
                guard followLatest, openingWindowStartID == nil, !entryState.recoveryIsVisible else { return }
                if readingViewport.isInteracting || readingViewport.gesture.hasStarted || readingViewport.isRestoring { continue }
                let lastEdit = composerMemory.lastTypingUptime
                if lastEdit > 0 && ProcessInfo.processInfo.systemUptime - lastEdit < typingCooldown { continue }
                // Re-check live store state right before releasing so a new turn landing just before
                // the wake (prior to task cancellation) never triggers a mid-turn settled rebuild.
                let latest = store.conversation(for: target)
                guard latest.itemsRevision == expectedItemsRevision,
                      latest.sessionID == expectedSessionID,
                      !store.timelineRows(for: target).contains(where: CompanionTranscriptSplit.isLiveRow) else {
                    return
                }
                splitState.releaseForQuietSettle()
                quietSettleGeneration &+= 1
                return
            }
        }
        .onChange(of: conversation.itemsRevision) { _, _ in
            let trailingID = entries.last?.id
            let trailingChanged = lastTrailingEntryID != trailingID
            lastTrailingEntryID = trailingID
            if followLatest && !readingViewport.isScrollingToTop && (trailingChanged || !transcriptLayout.atLatest) {
                #if DEBUG
                CompanionConversationBuildProbe.recordScrollToLatest?(target)
                #endif
                frameSink.advancePositionGeneration()
                proxy.scrollTo("latest", anchor: .bottom)
            }
        }
        // Once the history is in, pin to the latest after the layout settles. On iOS 26.5 a chat that loads during a
        // navigation transition can keep the bottom anchor's estimate with no rows laid out, which looks empty.
        // Full history can also reset the offset with unchanged estimated dimensions. Reject that preceding
        // generation's geometry/bookmark writes until this task restores the saved choice and issues its anchor.
        .task(id: CompanionReadingLayoutIdentity(revision: conversation.historyRevision, bookmark: ObjectIdentifier(readingBookmark))) {
            guard !Task.isCancelled else { return }
            claimViewportForAppear(viewport: viewport)
            guard ownsReadingViewport else { return }
            #if DEBUG
            traceOpening(.historyTask, firstEntryID: entries.first?.id)
            #endif
            let revision = conversation.historyRevision
            readingViewport.finishRestoration(.generation)
            readingViewport.preserveBookmarkUntilUserAction = false
            readingViewport.hasInitialized = false
            hasInitializedMount = false
            readingViewport.historyRevision = nil
            readingViewport.gesture.end()
            splitState.reset(for: target)
            if let start = openingWindowStartID {
                let row = rows.first { $0.contains(entryID: start) }
                let exists = row.map { CompanionTimelineEntry.entries(for: [$0]).contains { $0.id == start } } ?? false
                if !exists {
                    // A replacement generation removed this boundary. Never resurrect its old cursor later.
                    // Keep the mounted reader's position. A handles a missing entry using its saved offset.
                    openingWindowStartID = nil
                    windowEndLimit = nil
                }
            }
            if readingBookmark.hasMounted { shownEntries = max(shownEntries, readingBookmark.position.shownEntries) }
            else {
                readingBookmark.hasMounted = true
                readingBookmark.position.shownEntries = shownEntries
            }
            if let entryID = readingBookmark.position.entryID, !rows.contains(where: { $0.contains(entryID: entryID) }) {
                readingBookmark.position.entryID = nil
            }
            let saved = readingBookmark.position
            setFollowing(saved.followsLatest, reason: .restore)
            traceFollow(reason: .mount, previous: followLatest, next: followLatest)
            readingViewport.isRestoring = !saved.followsLatest && conversation.isLoaded
            readingViewport.restoreOffset = nil
            readingViewport.restoration = saved.followsLatest || !conversation.isLoaded ? nil
                : CompanionReadingRestoration(revision: revision, startedAt: ProcessInfo.processInfo.systemUptime)
            let restorationID = readingViewport.restoration?.id
            guard conversation.isLoaded else { return }
            await Task.yield()
            #if DEBUG
            await CompanionReadingRestoreProbe.beforeHistoryResume?(revision)
            #endif
            guard ownsReadingViewport else { return }
            guard !Task.isCancelled, conversation.historyRevision == revision else {
                if readingViewport.restoration?.id == restorationID { readingViewport.finishRestoration(.taskCancelled) }
                return
            }
            readingViewport.historyRevision = revision
            readingViewport.hasInitialized = true
            hasInitializedMount = true
            lastTrailingEntryID = entries.last?.id
            if frameSink.republishLastReportedIfMissing(to: readingViewport) {
                syncReadingFrameObservers()
            }
            if readingViewport.restoration?.outcome != nil, let metrics = readingViewport.metrics {
                saveReadingPosition(metrics)
            }
            if saved.followsLatest && followLatest && !readingViewport.isScrollingToTop {
                frameSink.advancePositionGeneration()
                proxy.scrollTo("latest", anchor: .bottom)
            } else if saved.followsLatest && !followLatest && !readingViewport.isScrollingToTop,
                      canRecordReadingPosition, !readingViewport.preserveBookmarkUntilUserAction,
                      let metrics = readingViewport.metrics {
                // Following was paused during the initial history yield (e.g. VoiceOver focus)
                // before `canRecordReadingPosition` became true; commit pending frames and capture
                // the live position so the default (entryID: nil, offset: 0) bookmark cannot jump to top.
                if frameSink.commitPending(to: readingViewport) {
                    syncReadingFrameObservers()
                }
                saveReadingPosition(metrics)
            }
            else if let restorationID { await restoreReadingPosition(saved, id: restorationID) }
            guard ownsReadingViewport else { return }
            // If native scroll-to-top already reached offset <= 1 during the history yield (e.g. a
            // short/empty chat replacement or completed repair while `hasInitialized == false`),
            // release ownership immediately so saves and auto-follow cannot stay blocked.
            if readingViewport.isScrollingToTop, canRecordReadingPosition, !readingViewport.preserveBookmarkUntilUserAction,
               let metrics = readingViewport.metrics, completeNativeTopArrival(metrics) {
                if metrics.isAtTrueBottom { setFollowing(true, reason: .bottom) }
                if abs((readingViewport.frameContentHeight ?? -1) - metrics.contentHeight) < 1 {
                    saveReadingPosition(metrics)
                }
            }
        }
        .onChange(of: followLatest) { _, follows in
            guard ownsReadingViewport else { return }
            readingBookmark.position.followsLatest = follows
        }
        .onChange(of: shownEntries) { _, count in
            guard ownsReadingViewport else { return }
            readingBookmark.position.shownEntries = count
        }
        // A window that reaches the newest entry stays open to it, as an unbounded one does.
        .onChange(of: windowEndLimit != nil && !viewport.hasLaterEntries, initial: true) { _, complete in
            if complete { windowEndLimit = nil }
        }
        .task(id: decisionChatJump?.id) {
            guard !Task.isCancelled, ownsReadingViewport, let request = decisionChatJump else { return }
            guard let entryID = CompanionTimelineWindow.jumpEntryID(for: request.itemID, in: store.timelineRows(for: target)) else {
                // A loaded history without the item can't show it. Left pending, it would replay on a later mount.
                if conversation.isLoaded && beginDecisionChatJump(request.id) { finishDecisionChatJump(request.id) }
                return
            }
            guard beginDecisionChatJump(request.id) else { return }
            defer { finishDecisionChatJump(request.id) }
            #if DEBUG
            traceOpening(.jump, firstEntryID: entries.first?.id)
            #endif
            setFollowing(false, reason: .messageJump)
            frameSink.advancePositionGeneration()
            let saved = CompanionReadingPosition(followsLatest: false, entryID: entryID,
                offset: readingBookmark.position.offset, shownEntries: shownEntries)
            readingBookmark.position = saved
            readingViewport.isRestoring = true
            readingViewport.restoreOffset = nil
            // A target outside the laid-out rows opens one page from it, not everything from there to the newest.
            if !entries.contains(where: { $0.id == entryID }) {
                openingWindowStartID = entryID
                windowEndLimit = CompanionTimelineWindow.pageSize
            }
            let restoration = CompanionReadingRestoration(revision: conversation.historyRevision,
                startedAt: ProcessInfo.processInfo.systemUptime)
            readingViewport.restoration = restoration
            await restoreReadingPosition(saved, id: restoration.id)
        }
        .onAppear {
            claimViewportForAppear(viewport: viewport)
        }
        .onDisappear {
            #if DEBUG
            traceOpening(.unmounted, firstEntryID: entries.first?.id)
            #endif
            hasDisappeared = true
            earlierLoad?.cancel()
            earlierLoad = nil
            hasInitializedMount = false
            splitState.reset(for: target)
            // Monotonic registry ownership fences late TabView/navigation disappears after a newer mount has
            // already claimed the shared viewport; when this mount is still the active owner, always clear
            // stale geometry and visibility so a subsequent mount cannot inherit it.
            if !isPrewarming, CompanionReadingMountRegistry.release(viewport: viewport, mountToken: mountToken) {
                viewport.clearGeometry()
                viewportVisibility.reset()
            }
            frameSink.unbind()
        }
    }

    private func claimViewportForAppear(viewport: CompanionReadingViewport) {
        if !isPrewarming {
            if hasDisappeared {
                mountToken = CompanionReadingMountRegistry.makeToken()
                hasDisappeared = false
            }
            if CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: mountToken, allowReappear: true) {
                viewport.clearGeometry()
            }
        }
        if ownsReadingViewport {
            frameSink.bind(
                viewport: viewport,
                signal: frameSignal,
                visibility: viewportVisibility,
                mountToken: isPrewarming ? nil : mountToken
            )
            if frameSink.republishLastReportedIfMissing(to: readingViewport) {
                syncReadingFrameObservers()
            }
        } else {
            frameSink.unbind()
        }
    }

    /// Only an explicit earlier-page action can move the mounted opening boundary toward older history.
    private func showEarlier(in rows: [CompanionTimelineRow]) {
        setFollowing(false, reason: .earlier)
        if let metrics = readingViewport.metrics { saveReadingPosition(metrics) }
        // Guard geometry saves BEFORE either State value can prepend content.
        frameSink.advancePositionGeneration()
        readingViewport.holdForScroll()
        readingViewport.restoreOffset = nil
        splitState.activeTurnWindowStartID = nil
        splitState.pendingQuietSettle = false
        if let start = openingWindowStartID {
            // A stale/oldest boundary has no predecessor: fall back to the normal widened window.
            openingWindowStartID = CompanionTimelineWindow.precedingStart(in: rows, before: start)
            // The earlier page goes on top; a bounded window keeps its end.
            windowEndLimit = windowEndLimit.map { $0 + CompanionTimelineWindow.pageSize }
        }
        shownEntries += CompanionTimelineWindow.pageSize
    }

    /// Reads the page before this one as the reader nears the top, so scrolling up carries on.
    private func loadEarlierNearTop(_ metrics: CompanionScrollMetrics) {
        guard !followLatest, !isPrewarming, !hasDisappeared, ownsReadingViewport, canRecordReadingPosition,
              !readingViewport.isRestoring, !readingViewport.isScrollingToTop else { return }
        let visibleHeight = metrics.containerHeight - metrics.topInset - metrics.bottomInset
        guard metrics.normalizedOffset <= max(240, visibleHeight * 0.5) else { return }
        let chat = store.conversationChrome(for: target)
        guard chat.canLoadEarlierInline, !chat.isLoading, !chat.requiresResync,
              let oldest = store.timelineRows(for: target).first, isLaidOut(oldest) else { return }
        loadEarlier()
    }

    private func loadEarlier() {
        guard !isPrewarming, !hasDisappeared, ownsReadingViewport, !store.conversationChrome(for: target).isLoadingEarlier else { return }
        // Scrolling without a finger, as VoiceOver does, can leave the bottom as SwiftUI's target. The loading row's
        // layout would then return the reader there.
        if !followLatest, !readingScrollPosition.isPositionedByUser, readingScrollPosition.edge == .bottom,
           let metrics = readingViewport.metrics {
            readingScrollPosition.scrollTo(y: metrics.normalizedOffset)
        }
        earlierLoad?.cancel()
        earlierLoad = Task {
            await store.loadEarlier(for: target, whenReady: { try await readerToSettle() }, joined: { earlierJoined(above: $0) })
        }
    }

    /// Rows can't be added above a finger or a fling without moving what's under it, so a page waits for the scroll to end.
    /// A chat that left the screen drops it: whatever shows the chat next has its own place to keep.
    private func readerToSettle() async throws {
        while true {
            try Task.checkCancellation()
            guard !hasDisappeared, ownsReadingViewport else { throw CancellationError() }
            guard readingViewport.isInteracting || readingViewport.gesture.hasStarted
                    || readingViewport.isRestoring || readingViewport.isScrollingToTop else { return }
            try await AnnexClock.live.sleep(.milliseconds(30))
        }
    }

    /// Every laid-out entry reports a frame. A reply's first slice has its row's ID.
    private func isLaidOut(_ row: CompanionTimelineRow) -> Bool {
        readingViewport.frames[row.id] != nil
            || CompanionTimelineEntry.row(row).frameIDs.contains { readingViewport.frames[$0] != nil }
    }

    /// Runs in the same update as the new rows: lays them out above `previous` and keeps the reader where they are.
    private func earlierJoined(above previous: [CompanionTimelineRow]) {
        // With rows still hidden above, "Show earlier messages" leads to the new ones.
        guard !hasDisappeared, ownsReadingViewport, let oldest = previous.first, isLaidOut(oldest) else { return }
        let rows = store.timelineRows(for: target)
        let added = CompanionTimelineEntry.entries(for: Array(rows.prefix(max(0, rows.count - previous.count)))).count
        let laidOut = readingViewport.frames.count
        if !followLatest {
            setFollowing(false, reason: .earlier)
            if let metrics = readingViewport.metrics { saveReadingPosition(metrics) }
            anchorBelowJoin(oldest, rows: rows)
            // A page that only completed a row may not change the layout, and a hold would wait for it. If the row grows,
            // the reader keeps their place as for any other row that does.
            if rows.map(\.id) != previous.map(\.id) {
                // As for Show earlier, guard geometry saves before the rows arrive.
                frameSink.advancePositionGeneration()
                readingViewport.holdForScroll()
                readingViewport.restoreOffset = nil
            }
            splitState.activeTurnWindowStartID = nil
            splitState.pendingQuietSettle = false
        }
        if openingWindowStartID != nil {
            openingWindowStartID = rows.first.flatMap { CompanionTimelineEntry.entries(for: $0).first?.id }
            windowEndLimit = windowEndLimit.map { $0 + added }
        }
        // A page to spare, so replies arriving meanwhile don't push the oldest rows back out of the window.
        shownEntries = max(shownEntries, laidOut + added + CompanionTimelineWindow.pageSize)
    }

    /// The oldest row can change as a page joins it: tool calls fold into one run, and a reply gets its beginning. Keep the
    /// reader's place by the entry after it, which can't.
    private func anchorBelowJoin(_ oldest: CompanionTimelineRow, rows: [CompanionTimelineRow]) {
        guard let entryID = readingBookmark.position.entryID, oldest.contains(entryID: entryID) else { return }
        let below = readingViewport.frames.filter { !oldest.contains(entryID: $0.key) }.min { $0.value.lowerBound < $1.value.lowerBound }
        if let below {
            readingBookmark.position.entryID = below.key
            readingBookmark.position.distanceFromEntry = readingBookmark.position.offset - below.value.lowerBound
        } else if case .activity? = rows.last(where: { $0.contains(entryID: entryID) }) {
            readingBookmark.position.entryID = rows.last { $0.contains(entryID: entryID) }?.id
        }
    }

    private static func metrics(_ geometry: ScrollGeometry) -> CompanionScrollMetrics {
        .init(offset: geometry.contentOffset.y, contentHeight: geometry.contentSize.height,
              availableHeight: geometry.containerSize.height, topInset: geometry.contentInsets.top,
              bottomInset: geometry.contentInsets.bottom)
    }
    private var canRecordReadingPosition: Bool {
        hasInitializedMount && readingViewport.acceptsGeometry(historyRevision: conversation.historyRevision, isLoaded: conversation.isLoaded)
    }
    private func readingScrollPhaseChanged(from old: ScrollPhase, to phase: ScrollPhase, metrics: CompanionScrollMetrics,
                                           proxy: ScrollViewProxy? = nil) {
        guard ownsReadingViewport else { return }
        #if DEBUG
        traceOpening(.phaseChanged, firstEntryID: nil, detail: String(describing: phase))
        #endif
        let userPhase = phase == .tracking || phase == .interacting || phase == .decelerating
        if userPhase {
            // Advance generation only on actual scroll movement (`.interacting` / `.decelerating`),
            // never on finger-down `.tracking`, so a touch without movement cannot drop compensation
            // for Show earlier or a growing preview.
            if phase != .tracking {
                frameSink.advancePositionGeneration()
            }
            cancelNativeScrollToTop()
            cancelReadingRestoration(.scrollPhase)
        }
        traceScrollPhase(phase, metrics: metrics)
        CompanionChatPerformance.scroll(target: target, isUserScrolling: userPhase)
        if phase == .tracking {
            readingViewport.gesture.begin(at: metrics.normalizedOffset)
        } else if phase == .interacting && old != .tracking {
            readingViewport.gesture.begin(at: metrics, last: readingViewport.metrics, beforeLast: readingViewport.previousMetrics)
        }
        readingViewport.isInteracting = phase == .interacting || phase == .decelerating
        if phase == .idle {
            let hadGesture = readingViewport.gesture.hasStarted
            if hadGesture, canRecordReadingPosition,
               !readingViewport.preserveBookmarkUntilUserAction, !readingViewport.isRestoring {
                if readingViewport.gesture.movedUp(to: metrics.normalizedOffset) { setFollowing(false, reason: .gesture) }
                transcriptLayout.recordAtLatest(metrics.isAtTrueBottom)
                if metrics.isAtTrueBottom { setFollowing(true, reason: .bottom) }
                saveReadingPosition(metrics)
                loadEarlierNearTop(metrics)
            }
            readingViewport.gesture.end()
            if old == .animating, !hadGesture, followLatest,
               !readingViewport.isInteracting, !readingViewport.isRestoring, !readingViewport.isScrollingToTop,
               !metrics.isAtTrueBottom {
                frameSink.advancePositionGeneration()
                if readingScrollPosition.edge != .bottom {
                    readingScrollPosition.scrollTo(y: metrics.maximumOffset)
                }
                proxy?.scrollTo("latest", anchor: .bottom)
            }
            // If a post-turn tail hold was kept alive while the user dragged up to pause, settle
            // the tail now that the gesture has finished (leaving `activeTurnWindowStartID` intact).
            if splitState.pendingQuietSettle && !followLatest {
                quietSettleGeneration &+= 1
            }
        }
    }

    /// True when this mount is allowed to write geometry/frames to `readingViewport`.
    /// Blocks a tearing-down prior mount whose deferred callbacks arrive after a newer mount
    /// has already claimed the shared viewport, and blocks a prewarmer without a private
    /// `readingBookmarkOverride` from polluting a visibly-owned shared viewport.
    private var ownsReadingViewport: Bool {
        (isPrewarming && readingBookmarkOverride != nil)
            || CompanionReadingMountRegistry.isOwner(of: readingViewport, mountToken: mountToken)
    }

    /// True when capturing `metrics` against the current frames would change the saved bookmark
    /// (follow state, entry identity, entry-relative distance, or offset by >= 0.5 pt).
    private func readingPositionWouldChange(for metrics: CompanionScrollMetrics) -> Bool {
        let current = readingBookmark.position
        var candidate = current
        candidate.followsLatest = followLatest
        candidate.capture(offset: metrics.normalizedOffset, frames: readingViewport.frames, headerClearance: headerClearance)
        return candidate.followsLatest != current.followsLatest
            || candidate.entryID != current.entryID
            || candidate.headerClearance != current.headerClearance
            || abs(candidate.distanceFromEntry - current.distanceFromEntry) >= 0.5
            || abs(candidate.offset - current.offset) >= 0.5
    }

    private func saveReadingPosition(_ metrics: CompanionScrollMetrics) {
        guard canRecordReadingPosition, !readingViewport.preserveBookmarkUntilUserAction,
              !readingViewport.isScrollingToTop,
              readingViewport.restoration == nil || readingViewport.restoration?.outcome != nil else { return }
        readingBookmark.position.followsLatest = followLatest
        readingBookmark.position.capture(offset: metrics.normalizedOffset, frames: readingViewport.frames, headerClearance: headerClearance)
        #if DEBUG
        traceOpening(.saved, firstEntryID: nil)
        #endif
    }
    private func cancelReadingRestoration(_ outcome: CompanionReadingRestoration.Outcome) {
        #if DEBUG
        traceOpening(.cancelled, firstEntryID: nil)
        #endif
        guard readingViewport.preserveBookmarkUntilUserAction || readingViewport.isRestoring
                || (readingViewport.restoration != nil && readingViewport.restoration?.outcome == nil) else { return }
        readingViewport.finishRestoration(outcome)
        readingViewport.preserveBookmarkUntilUserAction = false
        // A touch owns the current position immediately; a later frame preference must
        // not resurrect the old bookmark while the user's gesture is getting started.
        // Navigation cancels delivery, but its pre-arrival geometry is not a new bookmark.
        if (outcome == .touch || outcome == .scrollPhase), let metrics = readingViewport.metrics {
            saveReadingPosition(metrics)
        }
    }

    private func restoreReadingPosition(_ saved: CompanionReadingPosition, id: UUID) async {
        while ownsReadingViewport, readingViewport.restoration?.id == id {
            guard !Task.isCancelled else {
                guard ownsReadingViewport else { return }
                readingViewport.finishRestoration(.taskCancelled)
                return
            }
            guard var attempt = readingViewport.restoration, attempt.outcome == nil else { return }
            guard !readingViewport.isScrollingToTop else { readingViewport.finishRestoration(.navigation); return }
            if frameSink.commitPending(to: readingViewport)
                || frameSink.republishLastReportedIfMissing(to: readingViewport) {
                syncReadingFrameObservers()
            }
            let liveMetrics = liveViewportMetrics
            let hasEntry = saved.entryID == nil || readingViewport.frames[saved.entryID ?? ""] != nil
            if !hasEntry, frameSink.hasSettledSection, !frameSink.hasSettledLocalFrames {
                settledInvalidator.invalidate()
            }
            let step = attempt.next(now: ProcessInfo.processInfo.systemUptime, revision: conversation.historyRevision,
                followsLatest: followLatest, metrics: liveMetrics, frameContentHeight: readingViewport.frameContentHeight,
                proposedOffset: hasEntry ? saved.restoredOffset(frames: readingViewport.frames, rows: store.timelineRows(for: target),
                                                               headerClearance: headerClearance) : nil,
                entryLowerBound: saved.entryID.flatMap { readingViewport.frames[$0]?.lowerBound })
            readingViewport.restoration = attempt
            switch step {
            case .finish(let outcome):
                readingViewport.finishRestoration(outcome)
                if outcome == .arrived, let metrics = liveMetrics {
                    if readingViewport.metrics == nil { readingViewport.metrics = metrics }
                    frameSink.advancePositionGeneration()
                    #if DEBUG
                    traceOpening(.arrived, firstEntryID: nil)
                    #endif
                    if metrics.isAtTrueBottom { setFollowing(true, reason: .bottom) }
                    saveReadingPosition(metrics)
                }
                return
            case .scroll(let offset):
                readingViewport.isRestoring = true
                readingViewport.restoreOffset = offset
                frameSink.advancePositionGeneration()
                #if DEBUG
                var priorPhase = ScrollPhase.idle
                let deliver = CompanionReadingRestoreProbe.deliver?(attempt.revision, attempt.attempts, offset, { phase in
                    if let metrics = readingViewport.metrics ?? liveMetrics { readingScrollPhaseChanged(from: priorPhase, to: phase, metrics: metrics) }
                    priorPhase = phase
                }) ?? true
                if deliver {
                    readingScrollPosition.scrollTo(y: offset)
                    traceOpening(.scroll, firstEntryID: nil)
                }
                #else
                readingScrollPosition.scrollTo(y: offset)
                #endif
            case .wait: break
            }
            do { try await AnnexClock.live.sleep(.milliseconds(50)) }
            catch {
                guard ownsReadingViewport else { return }
                if readingViewport.restoration?.id == id { readingViewport.finishRestoration(.taskCancelled) }
                return
            }
        }
    }

    private func jump(to id: String?, forward: Bool, proxy: ScrollViewProxy) {
        if frameSink.commitPending(to: readingViewport) {
            syncReadingFrameObservers()
        }
        guard let id else {
            if !forward { showEarlier(in: store.timelineRows(for: target)) }
            else {
                setFollowing(true, reason: .latest)
                frameSink.advancePositionGeneration()
                openingWindowStartID = nil
                windowEndLimit = nil
                readingBookmark.position.followsLatest = true
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { proxy.scrollTo("latest", anchor: .bottom) }
            }
            return
        }
        setFollowing(false, reason: .messageJump)
        frameSink.advancePositionGeneration()
        let resolvedFrameID: String = {
            if readingViewport.frames[id] != nil { return id }
            if let sliced = settledCache.entries.first(where: { $0.rowID == id || $0.frameIDs.contains(id) }) {
                return sliced.id
            }
            return id
        }()
        if let frame = readingViewport.frames[resolvedFrameID] {
            let maxOffset = readingViewport.metrics?.maximumOffset ?? .greatestFiniteMagnitude
            let targetOffset = min(max(0, frame.lowerBound), max(0, maxOffset))
            let saved = CompanionReadingPosition(followsLatest: false, entryID: resolvedFrameID,
                offset: targetOffset, shownEntries: shownEntries)
            readingBookmark.position = saved
            readingViewport.holdForScroll()
            readingViewport.restoreOffset = targetOffset
            readingScrollPosition.scrollTo(y: targetOffset)
        } else if settledCache.rowSnapshots[resolvedFrameID] != nil
            || settledCache.entries.contains(where: { $0.id == id || $0.rowID == id || $0.frameIDs.contains(id) }) {
            let saved = CompanionReadingPosition(followsLatest: false, entryID: resolvedFrameID,
                offset: readingBookmark.position.offset, shownEntries: shownEntries)
            readingBookmark.position = saved
            readingViewport.isRestoring = true
            readingViewport.restoreOffset = nil
            let restoration = CompanionReadingRestoration(revision: conversation.historyRevision,
                startedAt: ProcessInfo.processInfo.systemUptime)
            readingViewport.restoration = restoration
            Task { @MainActor in
                await restoreReadingPosition(saved, id: restoration.id)
            }
        } else {
            proxy.scrollTo(id, anchor: .top)
        }
    }

    private func savePlainPhysicalTopBookmark() {
        readingBookmark.position.followsLatest = followLatest
        readingBookmark.position.entryID = nil
        readingBookmark.position.distanceFromEntry = 0
        readingBookmark.position.offset = 0
    }

    /// Completes pending native scroll-to-top immediately once the scroll view reaches physical top
    /// (`normalizedOffset <= 1`), replacing any pre-arrival entry-relative bookmark with a plain
    /// physical-top position (`offset = 0`, `entryID = nil`) so a lagging or mismatched
    /// `frameContentHeight` cannot either trap `isScrollingToTop` or restore a shifted pre-header entry.
    /// Returns `true` iff native-top ownership was active and completed here.
    @discardableResult
    private func completeNativeTopArrival(_ metrics: CompanionScrollMetrics) -> Bool {
        guard readingViewport.isScrollingToTop, metrics.normalizedOffset <= 1 else { return false }
        readingViewport.isScrollingToTop = false
        // Pair completed native-top arrival with SwiftUI's target so a stale bottom/bookmark
        // ScrollPosition cannot reclaim the viewport on a subsequent streaming chunk (#462, #777).
        if !readingScrollPosition.isPositionedByUser, readingScrollPosition.edge != .top {
            readingScrollPosition.scrollTo(edge: .top)
        }
        savePlainPhysicalTopBookmark()
        return true
    }

    private func nativeScrollToTopRequested() {
        setFollowing(false, reason: .nativeTop)
        frameSink.advancePositionGeneration()
        readingViewport.isScrollingToTop = true
        readingBookmark.position.followsLatest = false
        readingBookmark.position.capture(offset: 0, frames: readingViewport.frames)
    }

    private func cancelNativeScrollToTop() {
        guard readingViewport.isScrollingToTop else { return }
        readingViewport.isScrollingToTop = false
        frameSink.advancePositionGeneration()
        if let metrics = readingViewport.metrics { saveReadingPosition(metrics) }
    }

    private enum FollowReason: String { case earlier, gesture, bottom, nativeTop, nativeTopRepair, nativeUpward, latest, restore, messageJump, mount }

    private func setFollowing(_ follows: Bool, reason: FollowReason) {
        if reason == .bottom {
            guard !readingViewport.hasLaterEntries, !readingViewport.isScrollingToTop, !readingViewport.preserveBookmarkUntilUserAction, !readingViewport.isRestoring,
                  readingViewport.restoration == nil || readingViewport.restoration?.outcome != nil else { return }
        } else if reason != .restore && reason != .mount {
            cancelNativeScrollToTop()
            cancelReadingRestoration(.navigation)
        }
        let previous = followLatest
        followLatest = follows
        if previous != follows { traceFollow(reason: reason, previous: previous, next: follows) }
    }

    #if DEBUG
    private func traceOpening(_ phase: CompanionReadingOpeningProbe.Phase, firstEntryID: String?, detail: String? = nil) {
        guard let record = CompanionReadingOpeningProbe.record else { return }
        record(.init(phase: phase, mountID: openingID, target: target, requestID: decisionChatJump?.id, detail: detail, followsLatest: followLatest,
            shownEntries: shownEntries, requestedEntryID: readingScrollPosition.viewID(type: String.self),
            requestedBottom: readingScrollPosition.edge == .bottom, requestedTop: readingScrollPosition.edge == .top,
            windowStartID: openingWindowStartID, savedDistanceFromEntry: readingBookmark.position.distanceFromEntry,
            pointY: readingScrollPosition.y.map(Double.init), positionedByUser: readingScrollPosition.isPositionedByUser, windowFirstID: firstEntryID,
            historyRevision: conversation.historyRevision, offset: readingViewport.metrics?.normalizedOffset,
            entryLowerBound: readingBookmark.position.entryID.flatMap { readingViewport.frames[$0]?.lowerBound },
            latestVisible: showsLatestControl))
    }
    #endif

    /// Opt-in preview diagnostics for CI. Closed reasons and numbers only; never draft or transcript text.
    #if DEBUG
    private var tracesFollow: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.contains("--companion-preview") && arguments.contains("--companion-preview-follow-trace")
    }
    #endif

    private func traceFollow(reason: FollowReason, previous: Bool, next: Bool) {
        #if DEBUG
        guard tracesFollow else { return }
        // Retain every pause: a later recovery must not hide a transient false state from UI checks.
        if previous && !next { followPauseCount += 1 }
        let metrics = readingViewport.metrics
        NSLog("%@", "CHAT_FOLLOW reason=\(reason.rawValue) from=\(previous ? 1 : 0) to=\(next ? 1 : 0) userPositioned=\(readingScrollPosition.isPositionedByUser ? 1 : 0) interacting=\(readingViewport.isInteracting ? 1 : 0) offset=\(metrics?.normalizedOffset ?? -1) contentHeight=\(metrics?.contentHeight ?? -1) containerHeight=\(metrics?.containerHeight ?? -1) messageCount=\(conversation.items.count)")
        #endif
    }

    private func traceUpwardGeometry(from old: CompanionScrollMetrics, to new: CompanionScrollMetrics, recognized: Bool) {
        #if DEBUG
        guard tracesFollow,
              new.normalizedOffset < old.normalizedOffset else { return }
        let prior = readingViewport.previousMetrics
        let native = readingViewport.nativeMetrics
        NSLog("%@", "CHAT_NATIVE_VIEWPORT container=\(native?.containerHeight ?? -1) topInset=\(native?.topInset ?? -1) bottomInset=\(native?.bottomInset ?? -1)")
        NSLog("%@", "CHAT_UP oldOffset=\(old.normalizedOffset) newOffset=\(new.normalizedOffset) oldContent=\(old.contentHeight) newContent=\(new.contentHeight) oldContainer=\(old.containerHeight) newContainer=\(new.containerHeight) oldTopInset=\(old.topInset) newTopInset=\(new.topInset) oldBottomInset=\(old.bottomInset) newBottomInset=\(new.bottomInset) priorOffset=\(prior?.normalizedOffset ?? -1) priorContent=\(prior?.contentHeight ?? -1) priorContainer=\(prior?.containerHeight ?? -1) priorTopInset=\(prior?.topInset ?? -1) priorBottomInset=\(prior?.bottomInset ?? -1) recognized=\(recognized ? 1 : 0) following=\(followLatest ? 1 : 0) userPositioned=\(readingScrollPosition.isPositionedByUser ? 1 : 0) interacting=\(readingViewport.isInteracting ? 1 : 0) initialized=\(readingViewport.hasInitialized ? 1 : 0) historyReady=\(canRecordReadingPosition ? 1 : 0) restoring=\(readingViewport.isRestoring ? 1 : 0) messageCount=\(conversation.items.count)")
        #endif
    }

    private func traceScrollPhase(_ phase: ScrollPhase, metrics: CompanionScrollMetrics) {
        #if DEBUG
        guard tracesFollow else { return }
        if phase == .decelerating { followSawDeceleration = true }
        let value: Int
        switch phase {
        case .idle: value = 0
        case .tracking: value = 1
        case .interacting: value = 2
        case .decelerating: value = 3
        case .animating: value = 4
        @unknown default: value = 5
        }
        NSLog("%@", "CHAT_PHASE phase=\(value) following=\(followLatest ? 1 : 0) userPositioned=\(readingScrollPosition.isPositionedByUser ? 1 : 0) offset=\(metrics.normalizedOffset)")
        #endif
    }

    /// Pause on the first native upward sample, before another chunk can cancel
    /// the jump. Width/inset/keyboard changes and shrinking content are excluded.
    private static func scrolledUp(from old: ScrollGeometry, to new: ScrollGeometry, beforeLast: CompanionScrollMetrics?,
                                   currentViewport: CompanionScrollMetrics?) -> Bool {
        old.containerSize == new.containerSize
            && metrics(new).didScrollUp(from: metrics(old), beforeLast: beforeLast, currentViewport: currentViewport)
    }

}

private struct CompanionTranscriptEndSpacer: View {
    private static let markerLine: CGFloat = 1
    private static let markerSpacing: CGFloat = 22
    static var markerHeight: CGFloat { markerLine + markerSpacing }

    let horizontalPadding: CGFloat
    let navigationClearance: CGFloat
    let heightLimit: CGFloat?
    let showsControls: @MainActor () -> Bool

    var body: some View {
        CompanionTranscriptEndLayout(horizontalPadding: horizontalPadding, navigationClearance: navigationClearance,
                                     showsControls: showsControls(), heightLimit: heightLimit) {
            Color.clear.frame(height: Self.markerLine).padding(.top, Self.markerSpacing)
        }
    }
}

/// Restore the transcript's outer insets when applying the window-width breakpoint.
/// Choosing during measurement avoids a post-layout compact-mode transition.
private struct CompanionTranscriptEndLayout: Layout {
    let horizontalPadding: CGFloat
    let navigationClearance: CGFloat
    let showsControls: Bool
    let heightLimit: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let marker = subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) ?? .zero
        let compact = proposal.width.map { $0 > 0 && $0 + horizontalPadding * 2 < 390 } ?? false
        let clearance = compact ? (showsControls ? max(0, navigationClearance - 8) : 0) : navigationClearance
        return CGSize(width: marker.width, height: min(marker.height + clearance, heightLimit ?? .infinity))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

/// Reports exactly the offered width. The bottom bar's measured width carried floating-point noise
/// (402.00000000000017), which rounded up a pixel and widened the whole conversation; the transcript then
/// wrapped at a different width from its scroll content, and reading restoration never saw them agree.
private struct CompanionOfferedWidth: ViewModifier {
    func body(content: Content) -> some View { OfferedWidthLayout { content } }
    private struct OfferedWidthLayout: Layout {
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let size = subviews.first?.sizeThatFits(proposal) ?? .zero
            return CGSize(width: proposal.width ?? size.width, height: size.height)
        }
        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
        }
    }
}

private struct CompanionTranscriptLatest: View {
    let action: () -> Void
    @Environment(\.companionPalette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text("Latest")
                Image(systemName: "arrow.down")
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 14)
            .frame(minWidth: 44, minHeight: 44)
            .background {
                Capsule().fill(.clear)
                    .glassEffect(CompanionFloatingGlass.recipe(palette: palette, interactive: true), in: Capsule())
            }
            .contentShape(Capsule())
            .environment(\.colorScheme, palette.isDark ? .dark : .light)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color(palette.label))
        .accessibilityLabel("Latest")
        .accessibilityValue("Reading earlier messages")
        .accessibilityHint("Jumps to the end and follows new replies")
        .accessibilityIdentifier("companion-latest")
    }
}

/// Observable holder for deferred streaming Markdown receipts so only live streaming slice rows
/// subscribe to render updates while settled rows stay untouched (#1229, #1313).
@MainActor @Observable final class CompanionTranscriptLiveSnapshots {
    var scoped: CompanionDeferredMarkdown.ScopedPresentation = .init()
    nonisolated deinit {}
}

/// Non-observable structural snapshot holder for transcript sections (#1149, #1229, #1313).
/// Keeps every stored field of `CompanionTranscriptEntryRow` bit-for-bit identical (pure POD/pointer
/// fields plus reused canonical row IDs) and caches referenced file/HTML/sender keys for the settled
/// section so live-tail tool upserts and bystander `store.hosts` publishes never rebuild the settled host.
@MainActor final class CompanionTranscriptSectionCache {
    static func filteredQueuePositions(_ all: [String: String], for entries: [CompanionTimelineEntry]) -> [String: String] {
        guard !all.isEmpty else { return [:] }
        var result: [String: String] = [:]
        for entry in entries {
            if let id = entry.approvalID, let position = all[id] { result[id] = position }
        }
        return result
    }

    struct ScopeMetadata: Sendable {
        var contentIDs: [CompanionRawPath] = []
        var statUnix: [CompanionRawPath] = []
        var statWindows: [CompanionRawPath] = []
        var htmlKeys: [String] = []
        var senderIDs: [String] = []
        var senderNames: [String] = []
    }

    struct RowSnapshot: Sendable {
        let id: String
        let revision: UInt64
        let entry: CompanionTimelineEntry
        let removesTopPadding: Bool
        let showsContentHint: Bool
        let approvalQueuePosition: String?
        let scopeMetadata: ScopeMetadata?
    }

    let collectsScopeMetadata: Bool
    var revision: UInt64 = 0
    var nextRowRevision: UInt64 = 0
    var entries: [CompanionTimelineEntry] = []
    var removesLeadingTopPadding: Bool = false
    var hintRowID: String? = nil
    var queuePositions: [String: String] = [:]
    var target: CompanionTarget? = nil
    var entryCapabilities: CompanionCapabilities = []
    var entryState: CompanionTranscriptEntryState? = nil
    var rowOrder: [String] = []
    var rowSnapshots: [String: RowSnapshot] = [:]
    var referencedContentIDs: Set<CompanionRawPath> = []
    var referencedStatPathsUnix: Set<CompanionRawPath> = []
    var referencedStatPathsWindows: Set<CompanionRawPath> = []
    var referencedHTMLKeys: Set<String> = []
    var referencedSenderAgentIDs: Set<String> = []
    var referencedSenderNames: Set<String> = []
    nonisolated deinit {}

    init(collectsScopeMetadata: Bool = false) {
        self.collectsScopeMetadata = collectsScopeMetadata
    }

    func update(entries: [CompanionTimelineEntry], removesLeadingTopPadding: Bool,
                hintRowID: String?, queuePositions: [String: String],
                target: CompanionTarget, entryCapabilities: CompanionCapabilities,
                entryState: CompanionTranscriptEntryState) -> UInt64 {
        let canRetryOnlyChanged = self.target == target
            && self.entryCapabilities == entryCapabilities
            && self.entryState != entryState
            && self.entryState?.equalsIgnoringCanRetry(entryState) == true
        let sharedChanged = self.target != target
            || self.entryCapabilities != entryCapabilities
            || (self.entryState != entryState && !canRetryOnlyChanged)
        let entriesMatch = self.entries == entries
            && zip(self.entries, entries).allSatisfy { $0.hasRawEqualFileInputs(to: $1) }
        let anyFailedEntry = canRetryOnlyChanged && entries.contains(where: Self.hasFailedMessage)
        if !sharedChanged
            && !anyFailedEntry
            && entriesMatch
            && self.removesLeadingTopPadding == removesLeadingTopPadding
            && self.hintRowID == hintRowID
            && self.queuePositions == queuePositions {
            self.entryState = entryState
            return revision
        }

        let previousRows = rowSnapshots
        var nextOrder: [String] = []
        nextOrder.reserveCapacity(entries.count)
        var nextRows: [String: RowSnapshot] = [:]
        nextRows.reserveCapacity(entries.count)

        for (index, entry) in entries.enumerated() {
            let removesTop = removesLeadingTopPadding && index == 0
            let showsHint = entry.endsRow && entry.rowID == hintRowID
            let queuePosition = entry.approvalID.flatMap { queuePositions[$0] }
            let previous = previousRows[entry.id]
            let entryUnchanged = previous.map {
                $0.entry == entry && $0.entry.hasRawEqualFileInputs(to: entry)
            } ?? false
            let rowRetryChanged = canRetryOnlyChanged && Self.hasFailedMessage(entry)
            if !sharedChanged,
               !rowRetryChanged,
               let previous,
               entryUnchanged,
               previous.removesTopPadding == removesTop,
               previous.showsContentHint == showsHint,
               previous.approvalQueuePosition == queuePosition {
                nextOrder.append(previous.id)
                nextRows[previous.id] = previous
            } else {
                nextRowRevision &+= 1
                let canonicalID = previous?.id ?? entry.id
                let metadata: ScopeMetadata?
                if collectsScopeMetadata {
                    metadata = (entryUnchanged ? previous?.scopeMetadata : nil) ?? Self.extractScopeMetadata(for: entry)
                } else {
                    metadata = nil
                }
                let snapshot = RowSnapshot(
                    id: canonicalID,
                    revision: nextRowRevision,
                    entry: entry,
                    removesTopPadding: removesTop,
                    showsContentHint: showsHint,
                    approvalQueuePosition: queuePosition,
                    scopeMetadata: metadata
                )
                nextOrder.append(canonicalID)
                nextRows[canonicalID] = snapshot
            }
        }

        self.entries = entries
        self.removesLeadingTopPadding = removesLeadingTopPadding
        self.hintRowID = hintRowID
        self.queuePositions = queuePositions
        self.target = target
        self.entryCapabilities = entryCapabilities
        self.entryState = entryState
        self.rowOrder = nextOrder
        self.rowSnapshots = nextRows
        if collectsScopeMetadata && !entriesMatch {
            rebuildScopeMetadata(from: nextRows, order: nextOrder)
        }
        revision &+= 1
        return revision
    }

    private static func hasFailedMessage(_ entry: CompanionTimelineEntry) -> Bool {
        switch entry {
        case .slice(let message, _):
            if case .failed = message.delivery { return true }
            return false
        case .row(let row):
            switch row {
            case .item(.message(let message)), .routed(let message, _):
                if case .failed = message.delivery { return true }
                return false
            default:
                return false
            }
        }
    }

    private static func extractScopeMetadata(for entry: CompanionTimelineEntry) -> ScopeMetadata {
        var meta = ScopeMetadata()

        func collectReferences(_ refs: [CompanionContentReference]) {
            for ref in refs {
                meta.contentIDs.append(CompanionRawPath(ref.id))
                if ["html", "htm"].contains((ref.label as NSString).pathExtension.lowercased()) {
                    meta.htmlKeys.append(CompanionHTMLThumbnailState.rawKey(ref.id + ":false"))
                    meta.htmlKeys.append(CompanionHTMLThumbnailState.rawKey(ref.id + ":true"))
                }
                for path in ref.statPaths(windows: false) { meta.statUnix.append(CompanionRawPath(path)) }
                for path in ref.statPaths(windows: true) { meta.statWindows.append(CompanionRawPath(path)) }
            }
        }

        func collectSender(_ sender: CompanionRoutedMessagePart.Sender?) {
            guard let sender else { return }
            if let aid = sender.agentID, !aid.isEmpty { meta.senderIDs.append(aid) }
            if !sender.name.isEmpty { meta.senderNames.append(sender.name) }
        }

        switch entry {
        case .slice(let message, let slice):
            if slice.isLast && message.role == .assistant {
                collectReferences(CompanionContentReference.references(in: .message(message)))
            }
        case .row(let row):
            switch row {
            case .item(let item):
                switch item {
                case .message(let message):
                    if message.role == .assistant {
                        collectReferences(CompanionContentReference.references(in: .message(message)))
                    }
                    if case .others(let parts) = message.display {
                        for part in parts { collectSender(part.sender) }
                    }
                case .tool(let tool):
                    collectReferences(CompanionContentReference.references(in: .tool(tool)))
                case .approval, .question, .notice, .voiceCall:
                    break
                }
            case .tools(let tools):
                for tool in tools {
                    collectReferences(CompanionContentReference.references(in: .tool(tool)))
                }
            case .activity(let parts):
                for part in parts {
                    switch part {
                    case .empty: break
                    case .tool(let tool):
                        collectReferences(CompanionContentReference.references(in: .tool(tool)))
                    case .routed(let message, let index):
                        if case .others(let routed) = message.display, routed.indices.contains(index) {
                            collectSender(routed[index].sender)
                        }
                    }
                }
            case .routed(let message, let index):
                if case .others(let routed) = message.display, routed.indices.contains(index) {
                    collectSender(routed[index].sender)
                }
            case .desktopQuestions:
                break
            }
        }
        return meta
    }

    private func rebuildScopeMetadata(from rows: [String: RowSnapshot], order: [String]) {
        var contentIDs = Set<CompanionRawPath>()
        var statUnix = Set<CompanionRawPath>()
        var statWindows = Set<CompanionRawPath>()
        var htmlKeys = Set<String>()
        var senderIDs = Set<String>()
        var senderNames = Set<String>()

        for id in order {
            guard let meta = rows[id]?.scopeMetadata else { continue }
            contentIDs.formUnion(meta.contentIDs)
            statUnix.formUnion(meta.statUnix)
            statWindows.formUnion(meta.statWindows)
            htmlKeys.formUnion(meta.htmlKeys)
            senderIDs.formUnion(meta.senderIDs)
            senderNames.formUnion(meta.senderNames)
        }

        referencedContentIDs = contentIDs
        referencedStatPathsUnix = statUnix
        referencedStatPathsWindows = statWindows
        referencedHTMLKeys = htmlKeys
        referencedSenderAgentIDs = senderIDs
        referencedSenderNames = senderNames
    }
}

/// Renders an assistant reply slice in-place across both live streaming and settled states without
/// changing view identity (#1229). Only while `isLive` is true does it read the live message from
/// `store.conversation(for:)` and deferred Markdown snapshots from `liveSnapshots`.
private struct CompanionLiveSliceRow: View {
    let store: CompanionStore
    let target: CompanionTarget
    let baseMessage: CompanionMessage
    let baseSlice: CompanionMessageSlice
    let isLive: Bool
    let entryCapabilities: CompanionCapabilities
    let entryState: CompanionTranscriptEntryState
    let expansion: CompanionTranscriptExpansion
    let liveSnapshots: CompanionTranscriptLiveSnapshots?

    var body: some View {
        let resolved = resolve()
        let canRemoveQueued = entryState.canRemoveQueued
        let hasRemoveQueuedAction = entryCapabilities.contains(.removeQueued)
        #if DEBUG
        let _ = CompanionTranscriptActionProbe.record?(target, resolved.message.id,
            .queued(canRemove: canRemoveQueued, hasAction: hasRemoveQueuedAction))
        #endif
        CompanionMessageView(
            message: resolved.message,
            canRetry: entryState.canRetry,
            canRemoveQueued: canRemoveQueued,
            actions: .live(store: store, target: target, hasRemoveQueuedAction: hasRemoveQueuedAction),
            slice: resolved.slice,
            expansion: expansion
        ).equatable()
        .modifier(CompanionMessageImageLinks(resolved.message))
        if resolved.slice.isLast && resolved.message.role == .assistant {
            CompanionContentLinks(references: CompanionContentReference.references(in: .message(resolved.message)))
        }
    }

    private func resolve() -> (message: CompanionMessage, slice: CompanionMessageSlice) {
        guard isLive, let liveSnapshots else { return (baseMessage, baseSlice) }
        let conversation = store.transcriptConversation(for: target)
        let liveMessage = conversation.lastMessage(withID: baseMessage.id) ?? baseMessage
        let rowID = CompanionTimelineItem.message(liveMessage).id
        let scope = CompanionStreamRenderIntent.Scope(target: target, sessionID: conversation.sessionID)
        let scoped = liveSnapshots.scoped
        let presentation = scoped.scope == scope ? scoped.value : .init()
        if let snapshot = presentation.snapshots[rowID],
           snapshot.key.source.generation == liveMessage.streamRevision.generation,
           let matched = snapshot.slices.first(where: { $0.id == baseSlice.id }) {
            var slice = matched
            if matched.isLast && (snapshot.key.source != liveMessage.streamRevision || snapshot.key.streaming != liveMessage.isStreaming) {
                slice.awaitingUpdate = true
            }
            return (liveMessage, slice)
        }
        let pending = CompanionMessageSlice(
            id: baseSlice.id,
            index: baseSlice.index,
            isLast: baseSlice.isLast,
            continuesBlock: baseSlice.continuesBlock,
            blocks: [],
            awaitingUpdate: true
        )
        return (liveMessage, pending)
    }
}

/// Closure-free `Equatable` wrapper for a single transcript entry, its content links, and hint (#1229, #1313).
/// Reading frames are reported directly by `CompanionSettledVStackLayout` / `CompanionTailVStackLayout`
/// instead of per-row `GeometryReader`s and `PreferenceKey` merges.
struct CompanionTranscriptEntryRow: View, Equatable {
    let id: String
    let revision: UInt64
    let cache: CompanionTranscriptSectionCache
    let store: CompanionStore
    let expansion: CompanionTranscriptExpansion
    let liveSnapshots: CompanionTranscriptLiveSnapshots?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision
            && lhs.id == rhs.id
            && lhs.cache === rhs.cache
            && lhs.store === rhs.store
            && lhs.expansion === rhs.expansion
            && lhs.liveSnapshots === rhs.liveSnapshots
    }

    var body: some View {
        if let row = cache.rowSnapshots[id],
           let target = cache.target,
           let entryState = cache.entryState {
            let entryCapabilities = cache.entryCapabilities
            VStack(alignment: .leading, spacing: 22) {
                entryContent(row: row, target: target, entryCapabilities: entryCapabilities, entryState: entryState)
                    .modifier(CompanionPerformanceRow(target: target))
                if row.showsContentHint { CompanionContentHint(message: entryState.richContentUnavailableMessage) }
            }
            .padding(.top, row.removesTopPadding ? 0 : row.entry.spacingBefore)
        }
    }

    @ViewBuilder private func entryContent(
        row: CompanionTranscriptSectionCache.RowSnapshot,
        target: CompanionTarget,
        entryCapabilities: CompanionCapabilities,
        entryState: CompanionTranscriptEntryState
    ) -> some View {
        switch row.entry {
        case .row(let timeline):
            timelineRow(timeline, target: target, entryCapabilities: entryCapabilities,
                        entryState: entryState, approvalQueuePosition: row.approvalQueuePosition)
        case .slice(let message, let slice):
            CompanionLiveSliceRow(
                store: store,
                target: target,
                baseMessage: message,
                baseSlice: slice,
                isLive: message.isStreaming || slice.awaitingUpdate,
                entryCapabilities: entryCapabilities,
                entryState: entryState,
                expansion: expansion,
                liveSnapshots: liveSnapshots
            )
        }
    }

    private func messageView(
        _ message: CompanionMessage,
        slice: CompanionMessageSlice? = nil,
        target: CompanionTarget,
        entryCapabilities: CompanionCapabilities,
        entryState: CompanionTranscriptEntryState
    ) -> some View {
        let canRemoveQueued = entryState.canRemoveQueued
        let hasRemoveQueuedAction = entryCapabilities.contains(.removeQueued)
        #if DEBUG
        CompanionTranscriptActionProbe.record?(target, message.id,
            .queued(canRemove: canRemoveQueued, hasAction: hasRemoveQueuedAction))
        #endif
        return CompanionMessageView(
            message: message,
            canRetry: entryState.canRetry,
            canRemoveQueued: canRemoveQueued,
            actions: .live(store: store, target: target, hasRemoveQueuedAction: hasRemoveQueuedAction),
            slice: slice,
            expansion: expansion
        ).equatable()
        .modifier(CompanionMessageImageLinks(message))
    }

    @ViewBuilder private func timelineRow(
        _ row: CompanionTimelineRow,
        target: CompanionTarget,
        entryCapabilities: CompanionCapabilities,
        entryState: CompanionTranscriptEntryState,
        approvalQueuePosition: String?
    ) -> some View {
        switch row {
        case .item(let item):
            timelineItem(item, target: target, entryCapabilities: entryCapabilities,
                         entryState: entryState, approvalQueuePosition: approvalQueuePosition)
        case .desktopQuestions(let group):
            CompanionDesktopQuestionsCard(group: group, hostName: entryState.hostName)
        case .tools(let tools): CompanionToolGroupCard(tools: tools, store: store, target: target).equatable()
        case .activity(let parts): CompanionActivityCard(parts: parts, expansion: expansion).equatable()
        case .routed(let message, let index):
            CompanionRoutedFragmentView(message: message, index: index, expansion: expansion)
                .modifier(CompanionMessageImageLinks(message))
        }
    }

    @ViewBuilder private func timelineItem(
        _ item: CompanionTimelineItem,
        target: CompanionTarget,
        entryCapabilities: CompanionCapabilities,
        entryState: CompanionTranscriptEntryState,
        approvalQueuePosition: String?
    ) -> some View {
        switch item {
        case .message(let message):
            messageView(message, target: target, entryCapabilities: entryCapabilities, entryState: entryState)
            if message.role == .assistant {
                CompanionContentLinks(references: CompanionContentReference.references(in: item))
            }
        case .tool(let tool):
            CompanionToolCard(tool: tool, expansion: expansion.state(key: "tool:\(tool.id)")).equatable()
            CompanionContentLinks(references: CompanionContentReference.references(in: item))
        case .approval(let approval):
            let rowCanRespond = entryState.canRespond
            #if DEBUG
            let _ = CompanionTranscriptActionProbe.record?(target, approval.id, .approval(canRespond: rowCanRespond))
            #endif
            CompanionApprovalCard(approval: approval, queuePosition: approvalQueuePosition,
                                  canRespond: rowCanRespond, actionsArePinned: true,
                                  persistentApprovals: entryState.persistentApprovals,
                                  expansion: expansion.state(key: "approval:\(approval.id)"),
                                  actionSource: .init(storeIdentity: ObjectIdentifier(store), target: target)) { option in
                Task { await store.respond(approval, option: option, target: target) }
            }.equatable()
        case .question(let question):
            CompanionQuestionCard(question: question, canRespond: false, actionsArePinned: true) { answers in
                Task { await store.answer(question, answers: answers, target: target) }
            }
        case .notice(_, let text):
            Text(text).font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("companion-notice-\(item.id)")
        case .voiceCall(let card): CompanionVoiceCallCardView(card: card)
        }
    }
}

/// Monotonic per-mount token allocated once per transcript mount so ownership comparisons never
/// rely on a pruned side-table of generation numbers.
struct CompanionReadingMountToken: Equatable, Hashable {
    let id: UUID
    let generation: UInt64
}

/// Tracks the latest active transcript mount and layout frame sink per shared `CompanionReadingViewport`
/// with monotonic per-mount tokens so a tearing-down prior mount's late body pass, layout pass, task,
/// scroll-phase/touch callback, or `.onDisappear` after a fast back-and-reopen push cannot reclaim
/// ownership, write stale frames, or cancel/erase the fresh mount's geometry/restoration.
@MainActor enum CompanionReadingMountRegistry {
    private struct WeakSinkBinding {
        weak var sink: CompanionLayoutFrameSink?
        weak var viewport: CompanionReadingViewport?
    }

    private static var nextGeneration: UInt64 = 0
    static var active: [ObjectIdentifier: CompanionReadingMountToken] = [:]
    private static var activeSinks: [ObjectIdentifier: WeakSinkBinding] = [:]
    private static var releasedTokenSet: Set<UUID> = []
    private static var releasedTokenOrder: [UUID] = []

    static func makeToken() -> CompanionReadingMountToken {
        nextGeneration &+= 1
        return CompanionReadingMountToken(id: UUID(), generation: nextGeneration)
    }

    /// Claims ownership of `viewport` for `mountToken` iff no newer mount currently owns it.
    /// A token that has already been released on `.onDisappear` cannot re-claim from a late
    /// teardown `body` pass unless `allowReappear` is true (genuine `.onAppear`).
    /// Immediately unbinds any previously bound sink on `viewport` when ownership changes.
    /// Returns `true` if `viewport` was previously owned by an older mount.
    @discardableResult
    static func claim(
        viewport: CompanionReadingViewport,
        mountToken: CompanionReadingMountToken,
        allowReappear: Bool = false
    ) -> Bool {
        let key = ObjectIdentifier(viewport)
        if let current = active[key] {
            guard current != mountToken else { return false }
            guard mountToken.generation > current.generation else { return false }
        }
        if releasedTokenSet.contains(mountToken.id) {
            guard allowReappear else { return false }
            releasedTokenSet.remove(mountToken.id)
            if let index = releasedTokenOrder.firstIndex(of: mountToken.id) {
                releasedTokenOrder.remove(at: index)
            }
        }
        let hadPreviousOwner = active[key] != nil
        active[key] = mountToken
        if let previous = activeSinks.removeValue(forKey: key), previous.viewport === viewport {
            previous.sink?.unbind()
        }
        return hadPreviousOwner
    }

    static func isOwner(of viewport: CompanionReadingViewport, mountToken: CompanionReadingMountToken) -> Bool {
        active[ObjectIdentifier(viewport)] == mountToken
    }

    /// Registers `sink` as the active layout sink for `viewport`.
    /// When `mountToken` is provided, registration succeeds iff `mountToken` owns `viewport`.
    /// When `mountToken` is nil (e.g. unit tests or private-override prewarmers), registration
    /// succeeds iff no visible mount currently owns `viewport`.
    @discardableResult
    static func bindSink(
        _ sink: CompanionLayoutFrameSink,
        to viewport: CompanionReadingViewport,
        mountToken: CompanionReadingMountToken? = nil
    ) -> Bool {
        let key = ObjectIdentifier(viewport)
        if let mountToken {
            guard isOwner(of: viewport, mountToken: mountToken) else { return false }
        } else if active[key] != nil {
            return false
        }
        if activeSinks.count > 64 {
            activeSinks = activeSinks.filter { $0.value.sink != nil && $0.value.viewport != nil }
        }
        if let previous = activeSinks[key], previous.viewport === viewport,
           let previousSink = previous.sink, previousSink !== sink {
            activeSinks.removeValue(forKey: key)
            previousSink.unbind()
        }
        activeSinks[key] = WeakSinkBinding(sink: sink, viewport: viewport)
        return true
    }

    static func unbindSink(_ sink: CompanionLayoutFrameSink, from viewport: CompanionReadingViewport) {
        let key = ObjectIdentifier(viewport)
        guard let current = activeSinks[key] else { return }
        if current.sink == nil || current.viewport == nil
            || (current.viewport === viewport && current.sink === sink) {
            activeSinks.removeValue(forKey: key)
        }
    }

    /// True when `sink` is authorized to write directly to `viewport` (or update visibility/signal).
    static func canSinkWrite(_ sink: CompanionLayoutFrameSink, to viewport: CompanionReadingViewport) -> Bool {
        let key = ObjectIdentifier(viewport)
        if let current = activeSinks[key], current.viewport === viewport, let registered = current.sink {
            return registered === sink
        }
        if active[key] != nil {
            return false
        }
        return true
    }

    /// Releases ownership if `mountToken` is still the active owner, and marks `mountToken`
    /// as released so a teardown `body` re-evaluation cannot re-claim an unclaimed viewport.
    @discardableResult
    static func release(viewport: CompanionReadingViewport, mountToken: CompanionReadingMountToken) -> Bool {
        if releasedTokenSet.insert(mountToken.id).inserted {
            releasedTokenOrder.append(mountToken.id)
            if releasedTokenOrder.count > 256 {
                let evicted = releasedTokenOrder.removeFirst()
                releasedTokenSet.remove(evicted)
            }
        }
        let key = ObjectIdentifier(viewport)
        guard active[key] == mountToken else { return false }
        active.removeValue(forKey: key)
        if let current = activeSinks.removeValue(forKey: key), current.viewport === viewport {
            current.sink?.unbind()
        }
        return true
    }
}

private struct CompanionRecoveryPresentationID: Hashable {
    let target: CompanionTarget
    let isActive: Bool
}

#if DEBUG
@MainActor enum CompanionReadingRestoreProbe {
    /// Synthetic command loss/phase injection in bounded hosted tests and the opt-in UI fixture.
    static var deliver: ((UUID, Int, Double, @escaping (ScrollPhase) -> Void) -> Bool)?
    /// Opt-in hosted scheduling gate. Nil in normal Debug use; absent from Release.
    static var beforeHistoryResume: ((UUID) async -> Void)?
    /// Let hosted fixtures pair synthetic UIKit moves with the same SwiftUI command production restoration uses.
    static var positionController: ((CompanionTarget, @escaping (Double) -> Void) -> Void)?
    /// The Latest control's action, for hosted tests.
    static var latestController: ((CompanionTarget, @escaping () -> Void) -> Void)?
    /// Previous/Next stop jump action, for hosted tests (Refs #1313).
    static var stopJumpController: ((CompanionTarget, @escaping (String?, Bool) -> Void) -> Void)?
}
#endif

private struct CompanionConversationLoadIdentity: Hashable {
    let target: CompanionTarget
    let prewarming: Bool
}

private struct CompanionReadingLayoutIdentity: Hashable {
    let revision: UUID
    let bookmark: ObjectIdentifier
}

/// Yields a single entry when not ticking (zero timers) and delegates to a 1 s periodic schedule
/// while ticking, keeping `CompanionConversationIdentityButton` in one unconditional `TimelineView`
/// so working/idle, live/offline, `scenePhase`, and visibility transitions preserve structural identity (#1279).
nonisolated private struct CompanionHeaderElapsedSchedule: TimelineSchedule, Equatable, Sendable {
    let isTicking: Bool

    nonisolated enum Entries: Sequence, IteratorProtocol {
        case single(Date?)
        case periodic(PeriodicTimelineSchedule.Entries)

        mutating func next() -> Date? {
            switch self {
            case .single(let date):
                self = .single(nil)
                return date
            case .periodic(var entries):
                let date = entries.next()
                self = .periodic(entries)
                return date
            }
        }
    }

    func entries(from startDate: Date, mode: Mode) -> Entries {
        if isTicking {
            return .periodic(PeriodicTimelineSchedule(from: startDate, by: 1).entries(from: startDate, mode: mode))
        }
        return .single(startDate)
    }
}

/// Keeps `conversationChrome.activity` observation inside the toolbar identity button so tool/message
/// activity changes do not invalidate `CompanionConversationView.body` or its footer/composer/previews.
private struct CompanionConversationHeaderIdentity: View {
    @Bindable var store: CompanionStore
    let agent: CompanionAgent
    let contextName: String
    @Binding var isExpanded: Bool
    let isVisible: Bool
    var reviewPosition: String?
    var detailsLackRoom: Bool
    @Environment(\.scenePhase) private var scenePhase

    private func accessibilityLabel(activity: CompanionChatActivity.Snapshot, now: Date) -> String {
        CompanionChatActivity.headerAccessibilityLabel(
            displayName: agent.displayName,
            contextName: contextName,
            status: agent.status,
            turnStartedAt: agent.turnStartedAt,
            activity: activity,
            accessLabel: agent.displayedChatAccess.map { "Access: \($0.label)" },
            now: now
        )
    }

    var body: some View {
        // Review ignores `accessibilityLabel`, so skip chrome and host-metadata observation there.
        let chrome = reviewPosition == nil ? store.conversationChrome(for: agent.id) : nil
        let isLive: Bool = {
            guard let chrome else { return false }
            let connection = store.hostMetadata(for: agent.id)?.connection ?? .offline
            return connection.canOperate && !chrome.requiresResync && !chrome.isLoading
        }()
        let isTicking = chrome != nil && CompanionChatActivity.headerNeedsElapsedTick(
            status: agent.status,
            turnStartedAt: agent.turnStartedAt,
            isLive: isLive,
            isSceneActive: scenePhase == .active,
            isChatVisible: isVisible
        )
        TimelineView(CompanionHeaderElapsedSchedule(isTicking: isTicking)) { context in
            let label = chrome.map { accessibilityLabel(activity: $0.activity, now: context.date) } ?? ""
            CompanionConversationIdentityButton(agent: agent, isExpanded: $isExpanded,
                                                accessibilityLabel: label,
                                                reviewPosition: reviewPosition,
                                                detailsLackRoom: detailsLackRoom)
        }
    }
}

/// Keeps `conversationChrome.activity` observation inside the single-line activity caption so tool
/// and message updates do not invalidate `CompanionConversationView.body` or `CompanionConversationComposer`.
private struct CompanionConversationActivityLine: View {
    @Bindable var store: CompanionStore
    let agent: CompanionAgent
    @Environment(\.companionPalette) private var palette

    private var target: CompanionTarget { agent.id }

    private func rawActivity(at date: Date, snapshot: CompanionChatActivity.Snapshot) -> String? {
        CompanionChatActivity.line(status: agent.status, turnStartedAt: agent.turnStartedAt, snapshot: snapshot,
                                   now: date, friendlyTools: false)
    }

    var body: some View {
        let chrome = store.conversationChrome(for: target)
        let connection = store.hostMetadata(for: target)?.connection ?? .offline
        let live = connection.canOperate && !chrome.requiresResync && !chrome.isLoading
        let ticking = live && agent.status == .working && agent.turnStartedAt != nil
        TimelineView(.periodic(from: .now, by: ticking ? 1 : 60)) { context in
            if let activity = CompanionChatActivity.line(status: agent.status, turnStartedAt: agent.turnStartedAt, snapshot: chrome.activity, now: context.date) {
                HStack(spacing: 4) {
                    Text(agent.displayName).lineLimit(1).truncationMode(.tail).layoutPriority(-1)
                    Text("·")
                    Text(live ? activity : "Last seen \(agent.status.label.lowercased())")
                        .lineLimit(1).truncationMode(.tail)
                }
                .font(.caption.monospacedDigit()).foregroundStyle(Color(palette.secondaryLabel))
                // One element for VoiceOver: who is working and on what, without the separator.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(agent.displayName), \(live ? (rawActivity(at: context.date, snapshot: chrome.activity) ?? activity) : "Last seen \(agent.status.label.lowercased())")")
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("companion-chat-activity")
            }
        }
    }
}

/// While the app is open there are no system banners, so another agent that needs you shows here.
/// Isolated from `CompanionConversationView.body` so `store.needsYouBannerAgents` updates render immediately
/// without rebuilding the conversation, composer, or content previews.
private struct CompanionConversationOtherAgentBanner: View {
    @Bindable var store: CompanionStore
    let target: CompanionTarget
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.companionOpenAgent) private var openAgent
    @State private var keyboardVisible = CompanionKeyboardVisibility.shared.isVisible

    var body: some View {
        Group { banner }
            .onReceive(CompanionKeyboardVisibility.shared.changes) { _ in
                keyboardVisible = CompanionKeyboardVisibility.shared.isVisible
            }
    }

    @ViewBuilder private var banner: some View {
        // Compare by agent, not list entry: a desktop can list one agent under more than one project.
        if let other = store.needsYouBannerAgents.first(where: { $0.id.agentID != target.agentID || $0.id.hostID != target.hostID }) {
            #if DEBUG
            let _ = CompanionConversationBuildProbe.recordOtherAgentBanner?(other.id)
            #endif
            let compactAccessibilityHeader = dynamicTypeSize.isAccessibilitySize && keyboardVisible
            #if DEBUG
            let _ = CompanionConversationBuildProbe.recordKeyboardConsumer?(.header, target, compactAccessibilityHeader)
            #endif
            if compactAccessibilityHeader {
                // Keep the other chat actionable without letting its banner consume this chat's viewport.
                Button { openAgent(other.id) } label: {
                    Label("\(other.name) \(other.status == .failed ? "hit an error" : "needs you")", systemImage: other.status.symbol)
                        .font(.caption).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).frame(minHeight: 44)
                        .companionFloatingSurface(interactive: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("View \(other.name), \(other.status == .failed ? "hit an error" : "needs you")")
                .padding(.horizontal, 16).padding(.bottom, 6)
            } else {
                CompanionGlassBanner(systemImage: other.status.symbol,
                                     text: Text("**\(other.name)** \(other.status == .failed ? "hit an error" : "needs you")")) {
                    Button("View") { openAgent(other.id) }
                        .accessibilityLabel("View \(other.name)")
                }
                .padding(.bottom, 6)
            }
        }
    }
}
