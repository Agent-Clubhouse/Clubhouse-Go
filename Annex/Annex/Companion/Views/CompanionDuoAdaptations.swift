import SwiftUI

extension EnvironmentValues {
    @Entry var companionDuoDetail = false
}

extension CompanionNavigation {
    /// Keep one canonical path. Only project the top chat into the second pane,
    /// so folding, deep links and Back all see the same project ancestry.
    func stackPath(_ which: CompanionTab, split: Bool) -> [CompanionRoute] {
        let path = paths[which] ?? []
        guard split, path.last?.agent != nil else { return path }
        return Array(path.dropLast())
    }
}

/// Choose the presentation when opening. An inspector stays mounted as a
/// full-width overlay after folding, so resizing never restarts a shell or
/// re-fetches a file. Compact launches still use the original modal presenters.
struct CompanionDuoPresentation {
    enum Inspector {
        case terminal(CompanionTarget)
        case file(CompanionRootContentPreviewRequest)

        var target: CompanionTarget {
            switch self {
            case .terminal(let target): target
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
        guard split, !navigation.isDispatcherPresented, item.target == navigation.visibleAgent else { return false }
        // Do not tear down a live shell when opening a file from chat.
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
    init(proxy: GeometryProxy, regularWidth: Bool) {
        let bounds = CGRect(origin: .zero, size: proxy.size)
        #if compiler(>=6.4.4)
        if #available(iOS 27.1, *) {
            self.init(safeBounds: bounds, regularWidth: regularWidth,
                      divisions: proxy.reservedRegions(kind: .division, options: .includeInactive).map(\.frame),
                      occlusions: proxy.reservedRegions(kind: .occlusion).map(\.frame))
            return
        }
        #endif
        self.init(safeBounds: bounds, regularWidth: regularWidth)
    }
}

private extension View {
    @ViewBuilder func paneChrome() -> some View {
        #if compiler(>=6.4.4)
        if #available(iOS 27.3, *) {
            toolbarContainerBehavior(.local).toolbarVerticalBehavior(.disabled)
        } else if #available(iOS 27.1, *) {
            toolbarVerticalBehavior(.disabled)
        } else { self }
        #else
        self
        #endif
    }

    func pane(_ rect: CGRect) -> some View {
        // Native navigation and tab bars extend into the safe-area margins.
        // Clipping to the proposal hides them, including their hit regions.
        // Each navigation controller already clips scrolling to its own bounds.
        paneChrome()
            .environment(\.horizontalSizeClass, rect.width < 600 ? .compact : .regular)
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
    }
}

extension View {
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

    /// Modal and hosted surfaces (including Dispatcher) have their own
    /// coordinate spaces. A sheet entirely on one side needs no extra inset.
    /// Keep content in one structural branch so rotation cannot end a shell.
    @ViewBuilder func companionDuoSurface() -> some View {
        #if compiler(>=6.4.4)
        if #available(iOS 27.1, *) {
            GeometryReader { proxy in
                let layout = CompanionDuoLayout(proxy: proxy, regularWidth: false)
                let frame = layout.detail ?? layout.primary
                self.frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
            }
        } else { self }
        #else
        self
        #endif
    }
}

/// A local bar can remove the native prominent background along with the
/// shared glass. Keep both the fill and its matching glyph inside the label.
struct CompanionDuoNewAgentButton: View {
    @Environment(\.companionPalette) private var palette
    let action: () -> Void

    var body: some View {
        if #available(iOS 27.1, *) {
            HStack(spacing: 0) {
                Button(action: action) {
                    ZStack {
                        Circle().fill(Color(palette.tint))
                        Image(systemName: "plus").font(.title3.weight(.medium))
                            .foregroundStyle(Color(palette.onTint))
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
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.companionPalette) private var palette
    @Environment(\.displayScale) private var scale
    @Binding var presentation: CompanionDuoPresentation
    let store: CompanionStore
    let preferences: CompanionPreferences
    @ViewBuilder let tabs: (Bool) -> Tabs
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        GeometryReader { proxy in
            let layout = CompanionDuoLayout(proxy: proxy, regularWidth: widthClass == .regular)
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
                    NavigationStack { detail().environment(\.companionDuoDetail, true) }.pane(frame)
                }
                Group {
                    if split {
                        tabs(true).pane(layout.primary)
                    } else {
                        // A compact vertical bar can change the safe proposal as
                        // it appears. Never use that change to replace TabView
                        // or toggle the bar policy during a layout pass.
                        tabs(false)
                            .frame(width: layout.primary.width, height: layout.primary.height)
                            .position(x: layout.primary.midX, y: layout.primary.midY)
                    }
                }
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
        case .file(let request):
            CompanionContentView(reference: request.reference, store: store, target: request.target,
                                 archiveLinkRules: request.archiveLinkRules, loaded: request.loaded) {
                presentation.inspector = nil
            }
            .id(request.id)
            .companionTheme(preferences.theme(forHost: request.target.hostID, metadata: store.hostMetadata(forHostID: request.target.hostID)))
        }
    }
}
