import SwiftUI

extension EnvironmentValues {
    @Entry var companionDuoPresentation: Binding<CompanionDuoPresentation>?
    @Entry var companionDuoSidebarPath: Binding<[CompanionRoute]>?
}

/// In a split, agent rows select a detail instead of pushing the sidebar.
/// A NavigationLink can commit a local push when the app ignores an identical
/// selection. Write the projected binding directly so that never happens.
struct CompanionAgentLink<RowLabel: View>: View {
    @Environment(\.companionDuoSidebarPath) private var sidebar
    let value: CompanionTarget
    @ViewBuilder let label: RowLabel

    var body: some View {
        if let sidebar {
            Button {
                sidebar.wrappedValue.append(.agent(value))
            } label: {
                label.frame(minHeight: 44).contentShape(Rectangle())
            }
        } else {
            NavigationLink(value: CompanionRoute.agent(value)) { label }
        }
    }
}

extension CompanionNavigation {
    /// Keep one canonical path. Only projects belong to the sidebar. The
    /// selected conversation remains the last route for folding and deep links.
    func stackPath(_ which: CompanionTab, split: Bool) -> [CompanionRoute] {
        let path = paths[which] ?? []
        return split ? path.filter(\.isProject) : path
    }

    /// A sidebar push or pop edits only the project ancestry. A chat link
    /// replaces the detail, including when SwiftUI echoes the selected link.
    /// Ignore equal write-backs before triggering any navigation side effects.
    mutating func setStackPath(_ path: [CompanionRoute], for which: CompanionTab,
                               split: Bool, hosts: [CompanionHost]) -> Bool {
        var next = path
        if split {
            let current = paths[which] ?? []
            next = path.filter(\.isProject)
            if let selection = path.last?.agent ?? current.last?.agent {
                next.append(.agent(selection))
            }
            guard next != current else { return false }
        }
        setPath(next, for: which, hosts: hosts)
        return true
    }
}

/// Choose the presentation when opening. An inspector stays mounted as a
/// full-width overlay after folding, so resizing never restarts a shell or
/// re-fetches a file. Compact launches still use the original modal presenters.
struct CompanionDuoPresentation {
    enum Inspector {
        case terminal(CompanionTarget)
        case artifacts(CompanionTarget)
        case file(CompanionRootContentPreviewRequest)

        var target: CompanionTarget {
            switch self {
            case .terminal(let target), .artifacts(let target): target
            case .file(let request): request.target
            }
        }
    }

    var split = false
    var inspector: Inspector?
    var preview: CompanionRootContentPreviewRequest? {
        if case .file(let request) = inspector { return request }
        return nil
    }

    mutating func present(_ item: Inspector, in navigation: CompanionNavigation) -> Bool {
        guard !navigation.isDispatcherPresented, item.target == navigation.visibleAgent else { return false }
        return presentInDetail(item)
    }

    /// The split detail already owns the visible conversation. Keep a live
    /// shell mounted and let other requests use their modal fallback.
    mutating func presentInDetail(_ item: Inspector) -> Bool {
        guard split else { return false }
        if case .terminal = inspector {
            if case .terminal = item { return true }
            return false
        }
        inspector = item
        return true
    }
}

extension CompanionDuoLayout {
    /// GeometryReader's proposal is already inside the window's safe area
    /// (including keyboard and side bars). Subtracting safeAreaInsets again
    /// would double-inset. SwiftUI mirrors the region coordinates in RTL.
    init(proxy: GeometryProxy) {
        let bounds = CGRect(origin: .zero, size: proxy.size)
        #if compiler(>=6.4.4)
        if #available(iOS 27.1, *) {
            self.init(safeBounds: bounds,
                      divisions: proxy.reservedRegions(kind: .division, options: .includeInactive).map(\.frame),
                      occlusions: proxy.reservedRegions(kind: .occlusion).map(\.frame))
            return
        }
        #endif
        self.init(safeBounds: bounds)
    }
}

extension View {
    /// Use horizontal bars on a divided display. In a full-screen pager the
    /// vertical bar's trailing inset would reveal the edge of the next chat.
    /// Changing bar policy never resizes a cover to either workspace pane.
    @ViewBuilder func companionDuoChrome(split: Bool) -> some View {
        #if compiler(>=6.4.4)
        if #available(iOS 27.3, *) {
            toolbarContainerBehavior(split ? .local : .automatic)
                .toolbarVerticalBehavior(split ? .disabled : .automatic)
        } else if #available(iOS 27.1, *) {
            toolbarVerticalBehavior(split ? .disabled : .automatic)
        } else { self }
        #else
        self
        #endif
    }

    fileprivate func pane(_ rect: CGRect, split: Bool = true) -> some View {
        // Native navigation and tab bars extend into the safe-area margins.
        // Clipping to the proposal hides them, including their hit regions.
        // Each navigation controller already clips scrolling to its own bounds.
        companionDuoChrome(split: split)
            .transformEnvironment(\.horizontalSizeClass) { widthClass in
                if split { widthClass = rect.width < 600 ? .compact : .regular }
            }
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
    }

    /// Size the label itself. Applying the same frame outside Button leaves
    /// VoiceOver and direct touches with the smaller intrinsic label bounds.
    @ViewBuilder func companionDuoHitTarget() -> some View {
        if #available(iOS 27.1, *) {
            frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        } else { contentShape(Rectangle()) }
    }

    /// The Duo's native bar-item substitution reduces even framed buttons to
    /// 40 points. Use a SwiftUI button host, as in CompanionSheetChrome.
    @ViewBuilder func companionDuoToolbarTarget() -> some View {
        if #available(iOS 27.1, *) {
            HStack(spacing: 0) {
                self.labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .controlSize(.extraLarge)
                    .buttonSizing(.flexible)
                    .frame(minWidth: 48, minHeight: 48)
                    .contentShape(Rectangle())
            }
        } else { self }
    }
}

/// A local bar can remove the native prominent background along with the
/// shared glass. Keep both the fill and its matching glyph inside the label.
struct CompanionDuoNewAgentButton: View {
    @Environment(\.companionPalette) private var palette
    @Environment(\.isEnabled) private var isEnabled
    let action: () -> Void

    var body: some View {
        if #available(iOS 27.1, *) {
            HStack(spacing: 0) {
                Button(action: action) {
                    ZStack {
                        Circle().fill(Color(palette.tint).opacity(isEnabled ? 1 : 0.12))
                        Image(systemName: "plus").font(.title3.weight(.medium))
                            .foregroundStyle(Color(isEnabled ? palette.onTint : palette.secondaryLabel))
                    }
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New agent")
            }
        } else {
            Button("New agent", systemImage: "plus", action: action)
                .labelStyle(.iconOnly).buttonStyle(.glassProminent).buttonBorderShape(.circle)
                .companionProminentLabel()
        }
    }
}

extension ToolbarContent {
    @ToolbarContentBuilder func companionDuoToolbarBackground() -> some ToolbarContent {
        if #available(iOS 27.1, *) {
            sharedBackgroundVisibility(.hidden)
        } else { self }
    }
}

/// The same live Home, Needs You and Search stacks drive both layouts.
/// Only the leading pane is covered by an inspector. The chat keeps its
/// identity, scroll position, composer and content presenter.
struct CompanionDuoWorkspace<Tabs: View, Detail: View>: View {
    @Environment(\.companionPalette) private var palette
    @Environment(\.displayScale) private var scale
    @Binding var presentation: CompanionDuoPresentation
    let store: CompanionStore
    let preferences: CompanionPreferences
    @ViewBuilder let tabs: (Bool) -> Tabs
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        GeometryReader { proxy in
            let layout = CompanionDuoLayout(proxy: proxy)
            let split = layout.detail != nil
            let covered = presentation.inspector != nil
            ZStack(alignment: .topLeading) {
                if let frame = layout.detail {
                    Color(palette.background).ignoresSafeArea()
                    if layout.primary.maxX <= frame.minX {
                        Color(palette.separator).frame(width: 1 / max(1, scale), height: proxy.size.height)
                            .position(x: (layout.primary.maxX + frame.minX) / 2, y: proxy.size.height / 2)
                            .allowsHitTesting(false)
                    }
                    NavigationStack { detail().environment(\.companionDuoPresentation, $presentation) }.pane(frame)
                }
                // Keep one TabView and its mounted roots across hinge changes.
                // Only the projected paths, frame and bar preferences change.
                tabs(split)
                    .pane(layout.primary, split: split)
                    .opacity(covered ? 0 : 1)
                    .allowsHitTesting(!covered)
                    .accessibilityHidden(covered)
                if let inspector = presentation.inspector {
                    accessory(inspector).pane(layout.primary)
                }
            }
            .onChange(of: split, initial: true) { _, value in presentation.split = value }
        }
    }

    @ViewBuilder private func accessory(_ inspector: CompanionDuoPresentation.Inspector) -> some View {
        switch inspector {
        case .terminal(let target):
            CompanionTerminalScreenView(store: store, scope: .agentShell(target), closeInspector: { presentation.inspector = nil })
                .companionTheme(preferences.theme(forHost: target.hostID, metadata: store.hostMetadata(for: target)))
        case .artifacts(let target):
            NavigationStack {
                CompanionAgentArtifactListView(store: store, target: target, close: { presentation.inspector = nil })
            }
            .id(target)
            .companionTheme(preferences.theme(forHost: target.hostID, metadata: store.hostMetadata(for: target)))
        case .file(let request):
            CompanionContentView(reference: request.reference, store: store, target: request.target,
                                 archiveLinkRules: request.archiveLinkRules, gallery: request.gallery, loaded: request.loaded) {
                presentation.inspector = nil
            }
            .id(request.id)
            .companionTheme(preferences.theme(forHost: request.target.hostID, metadata: store.hostMetadata(forHostID: request.target.hostID)))
        }
    }
}
