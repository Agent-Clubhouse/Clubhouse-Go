import SwiftUI
import UIKit

/// Uses the same versioned custom image/cache and fallback identity as agent rows and details.
struct CompanionConversationIdentityButton: View {
    let agent: CompanionAgent
    @Binding var isExpanded: Bool
    let accessibilityLabel: String
    var reviewPosition: String? = nil
    /// Expanded, but there's no room to show the details (landscape with the keyboard up).
    var detailsLackRoom = false

    @Environment(\.companionPalette) private var palette
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var namePill: some View {
        HStack(spacing: 3) {
            Text(agent.displayName)
                .font(.caption.weight(.semibold)).lineLimit(1).truncationMode(.tail)
            if let reviewPosition {
                Text(reviewPosition).font(.caption2.monospacedDigit()).foregroundStyle(Color(palette.secondaryLabel))
            }
            Image(systemName: isExpanded ? "chevron.up" : "chevron.right")
                .font(.system(size: 9, weight: .bold)).foregroundStyle(Color(palette.secondaryLabel))
        }
        .foregroundStyle(Color(palette.label))
        .padding(.horizontal, 9).padding(.vertical, 3)
        .companionToolbarCard()
    }

    /// How far the stacked photo-over-name chip hangs below the 44pt navigation bar. The bar centres it, so half of
    /// its excess height shows below; the name is capped at xxLarge, so this is its tallest. A bar's own row of
    /// controls, such as the Dispatcher's chips, starts this far lower, or the two collide (#642).
    static let overflowBelowBar: CGFloat = {
        let traits = UITraitCollection(preferredContentSizeCategory: .extraExtraLarge)
        let line = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits).lineHeight
        let stacked = 44 - 2 + line.rounded(.up) + 6
        return max(0, (stacked - 44) / 2).rounded(.up)
    }()

    /// Like Messages: the photo centred over a small name pill, floating over the transcript. A short (landscape)
    /// bar has no room for that, so the photo shrinks and sits beside the pill.
    var body: some View {
        let compact = verticalSizeClass == .compact
        Button { isExpanded.toggle() } label: {
            let layout = compact ? AnyLayout(HStackLayout(spacing: 4)) : AnyLayout(VStackLayout(alignment: .center, spacing: -2))
            layout {
                CompanionAgentAvatar(agent: agent, size: compact ? 30 : 44)
                    // Lifted off whatever scrolls behind it.
                    .shadow(color: .black.opacity(0.18), radius: 4, y: 1)
                namePill
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Bar controls cap their size, like the system's; the Large Content Viewer shows the name at accessibility
        // sizes, and the details card shows it in full.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .accessibilityShowsLargeContentViewer {
            Label(agent.displayName, systemImage: "person.crop.circle")
        }
        .accessibilityLabel(reviewPosition.map { "\(agent.displayName), \($0)" } ?? accessibilityLabel)
        .accessibilityValue(isExpanded ? (detailsLackRoom ? "Details hidden, no room while editing" : "Details expanded") : "Details collapsed")
        .accessibilityHint("Shows or hides conversation details")
        .accessibilityIdentifier(reviewPosition == nil ? "companion-chat-header" : "review-title")
        #if DEBUG
        .background { CompanionHeaderReflowProbe(part: .identity) }
        #endif
    }
}

/// The side measurements are asynchronous and can still describe a wider bar during a transition.
/// Treat that width as a ceiling/ideal, never an uncompressible requirement: the native title slot
/// must be able to narrow the name immediately while Back and the trailing actions keep their space.
struct CompanionHeaderPrincipalWidth: ViewModifier {
    let maximumWidth: CGFloat

    func body(content: Content) -> some View {
        content.frame(minWidth: 44, idealWidth: maximumWidth, maxWidth: maximumWidth)
    }
}

/// Toolbar hosts have separate SwiftUI coordinate roots. Measure the side reservations in the actual bar;
/// the caller balances their fixed origins without moving the identity outside the native title's hit area.
struct CompanionToolbarIdentityCenter: UIViewRepresentable {
    let correct: (CGRect, CGFloat) -> Void
    /// Every settled sample, in or out of the bar, for the #554 overflow check. Not called during a navigation
    /// transition, when items slide across the bar's edges by design.
    var observe: ((CGRect, CGFloat) -> Void)? = nil

    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ uiView: Anchor, context: Context) {
        uiView.correct = correct
        uiView.observe = observe
        uiView.requestSample()
    }

    static func dismantleUIView(_ uiView: Anchor, coordinator: ()) {
        uiView.correct = nil
        uiView.observe = nil
    }

    final class Anchor: UIView {
        var correct: ((CGRect, CGFloat) -> Void)?
        var observe: ((CGRect, CGFloat) -> Void)?
        private var sampleQueued = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            requestSample()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            requestSample()
        }

        func requestSample() {
            guard !sampleQueued else { return }
            sampleQueued = true
            // Read after UIKit's enclosing bar layout; never publish State during a layout/update pass.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                sampleQueued = false
                guard window != nil, bounds.width > 0 else { return }
                var ancestor = superview
                while let view = ancestor {
                    if let bar = view as? UINavigationBar {
                        let frame = convert(bounds, to: bar)
                        if bar.bounds.width > 0, (bar.delegate as? UINavigationController)?.transitionCoordinator == nil {
                            observe?(frame, bar.bounds.width)
                        }
                        guard bar.bounds.width > 0, frame.minX >= -0.5,
                              frame.maxX <= bar.bounds.width + 0.5 else { return }
                        correct?(frame, bar.bounds.width)
                        return
                    }
                    ancestor = view.superview
                }
            }
        }
    }
}

/// #554: the header's latest item extents, and one `headerOverflow` record per occurrence. A reference holder, so
/// observing never invalidates the view.
@MainActor final class CompanionHeaderOverflowMonitor {
    enum Part { case leading, principal, trailing }
    private var gate = CompanionHeaderOverflowGate()
    private var extents: [Part: CompanionHeaderOverflow.Extent] = [:]
    /// When the side reservations last took a sample inside the bar.
    private var sampledAt: Date = .distantPast

    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}

    func sampleAccepted(at now: Date = .now) { sampledAt = now }

    func observe(_ part: Part, frame: CGRect, layout: CompanionHeaderOverflow.Layout, working: Bool, keyboardVisible: Bool,
                 now: Date = .now) {
        extents[part] = .init(minX: Double(frame.minX), maxX: Double(frame.maxX), barWidth: layout.barWidth)
        let finding = CompanionHeaderOverflow.detect(layout, leading: extents[.leading], principal: extents[.principal],
                                                     trailing: extents[.trailing])
        guard gate.shouldReport(finding), let finding else { return }
        let age = sampledAt == .distantPast ? 0 : max(0, now.timeIntervalSince(sampledAt) * 1_000)
        finding.record(layout, sampleAgeMs: age, working: working, keyboardVisible: keyboardVisible)
    }
}

extension View {
    /// Glass behind the content, over the theme's opaque card. Bare glass took on the brightness of the transcript
    /// scrolled beneath it (the dark theme's label fell to 1.5:1), and content inside a glass effect is restyled,
    /// which dimmed avatars and status colours. Here the content is untouched, and the palette keeps its label and
    /// secondary label at 4.5:1 or better against the card.
    func companionCardGlass<S: Shape>(_ shape: S, interactive: Bool = false) -> some View {
        background { CompanionCardGlass(shape: shape, interactive: interactive, scrim: 1) }
    }

    /// The chat chrome's glass (#642): the system glass over a see-through scrim of the theme's card, so the surface
    /// reads as glass while the card colour under the label keeps it at the palette's 7:1 label contrast (#534/#633).
    /// The glass is drawn behind the content, in the palette's own colour scheme, so it never takes the system
    /// appearance's light glass under a dark theme.
    func companionChromeGlass<S: Shape>(_ shape: S, interactive: Bool = false) -> some View {
        background { CompanionCardGlass(shape: shape, interactive: interactive, scrim: CompanionChromeGlass.scrim) }
    }

    /// The two toolbar pills (#534) draw the chrome glass over the palette's card colour (#642). They appeared white on
    /// a dark palette after #548 pinned the appearance; the platform cause is unproven. The labels stay outside the
    /// glass rendering and in the palette's own scheme. Other card glass, native bar buttons and the controls'
    /// actions/targets are unchanged.
    func companionToolbarCard() -> some View { modifier(CompanionToolbarCard()) }
}

enum CompanionChromeGlass {
    /// How much of the theme's card colour sits under chrome glass. Enough that the label's 7:1 against the card
    /// holds above 4.5:1 over the brightest transcript content the glass can pick up, measured in CompanionGlassSchemeUITests.
    static let scrim = 0.55
}

private struct CompanionToolbarCard: ViewModifier {
    @Environment(\.companionPalette) private var palette
    func body(content: Content) -> some View {
        content
            .companionChromeGlass(Capsule())
            .background {
                Capsule().strokeBorder(Color(palette.separator), lineWidth: 0.5)
            }
            .environment(\.colorScheme, palette.isDark ? .dark : .light)
    }
}

private struct CompanionCardGlass<S: Shape>: View {
    let shape: S
    let interactive: Bool
    let scrim: Double
    @Environment(\.companionPalette) private var palette
    var body: some View {
        let glass = shape.fill(Color(palette.card).opacity(scrim))
            .glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        if scrim < 1 { glass.environment(\.colorScheme, palette.isDark ? .dark : .light) } else { glass }
    }
}

/// Stacks the details disclosure above the other-agent banner. The banner keeps its natural height; the
/// disclosure takes at most a third of what's left above the composer and scrolls within that.
/// Nothing measured is stored in State or fed back into the disclosure's own reservation.
struct CompanionConversationHeaderBarLayout: Layout {
    /// The details' 50pt minimum (44pt of content plus 6pt padding) and as much again for the transcript.
    static let minimumRoomForDetails: CGFloat = 100
    /// The height between the top of the screen and the composer, which already reserves its own space.
    let residualHeight: CGFloat
    let showsDetails: Bool

    private func sizes(width: CGFloat, subviews: Subviews) -> (details: CGSize, banner: CGSize)? {
        guard subviews.count == 2 else {
            assertionFailure("Header bar requires its two concrete disclosure/banner containers")
            return nil
        }
        let banner = subviews[1].sizeThatFits(.init(width: width, height: nil))
        guard showsDetails else { return (.init(width: width, height: 0), banner) }
        let ideal = subviews[0].sizeThatFits(.init(width: width, height: nil))
        let remaining = residualHeight - banner.height
        guard remaining.isFinite else { return (ideal, banner) }
        // Normally a third of the room above the composer, but never less than 50pt (44pt of content plus the 6pt
        // bottom padding) while that fits. In a short window, such as landscape with the keyboard up, the details get
        // only what's left and scroll there; they never cover the navigation bar or the composer.
        let budget = min(ideal.height, remaining >= 50 ? max(50, remaining / 3) : max(0, remaining))
        let details = subviews[0].sizeThatFits(.init(width: width, height: budget))
        // The viewport's padding has a minimum; the slot clips to the budget rather than overflow it.
        return (.init(width: details.width, height: min(details.height, budget)), banner)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        guard let result = sizes(width: width, subviews: subviews) else { return .zero }
        return .init(width: width, height: result.details.height + result.banner.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let result = sizes(width: bounds.width, subviews: subviews) else { return }
        subviews[0].place(at: bounds.origin, anchor: .topLeading,
                          proposal: .init(width: bounds.width, height: result.details.height))
        subviews[1].place(at: .init(x: bounds.minX, y: bounds.minY + result.details.height), anchor: .topLeading,
                          proposal: .init(width: bounds.width, height: result.banner.height))
    }
}

/// ViewThatFits exposes one card: its full ideal height when it fits, otherwise a clipped
/// scroll viewport. The proposal includes all horizontal/bottom padding, not just the text.
struct CompanionConversationDetailsViewport: View {
    let agent: CompanionAgent
    let contextName: String

    private var card: some View {
        CompanionConversationDetailsCard(agent: agent, contextName: contextName)
            .fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            card
            ScrollView(.vertical) { card }
                .scrollDismissesKeyboard(.never)
                .scrollBounceBehavior(.basedOnSize)
                .accessibilityIdentifier("companion-chat-details-scroll")
        }
        .clipped()
        .padding(.horizontal, 16).padding(.bottom, 6)
    }
}

/// Secondary state is disclosed on demand; actionable warnings keep their independent surfaces.
struct CompanionConversationDetailsCard: View {
    let agent: CompanionAgent
    let contextName: String
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.companionPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(agent.displayName).font(.headline).foregroundStyle(Color(palette.label))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("companion-chat-details-name")
            Text(contextName).font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                .accessibilityIdentifier("companion-chat-host-tag")
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(spacing: 8))
            layout {
                CompanionStatusText(status: agent.status).font(.caption.weight(.semibold))
                    .accessibilityIdentifier("companion-chat-details-status")
                if let level = agent.displayedChatAccess { CompanionLevelBadge(level: level) }
                else if agent.freeAgentMode { CompanionElevatedAccessBadge(label: CompanionFreeAgentMode.title) }
            }
            if let model = agent.model {
                Text(model).font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                    .accessibilityIdentifier("companion-chat-details-model")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .companionCardGlass(RoundedRectangle(cornerRadius: 20))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion-chat-details")
    }
}

/// A read-only summary for one agent; the existing editor remains an explicit navigation.
struct CompanionConversationUsageSheet: View {
    @Bindable var store: CompanionStore
    let target: CompanionTarget
    @Environment(\.dismiss) private var dismiss

    private var agent: CompanionAgent? { store.agent(for: target) }
    private var scope: CompanionAgentPlanLimitsScope { .init(target: target, agent: agent) }
    private func tokens(_ count: Int) -> String {
        count.formatted(.number.notation(.compactName)).lowercased()
    }
    private var closeButton: some View {
        Button("Close", systemImage: "xmark") { dismiss() }
            .companionToolbarClose()
            .accessibilityIdentifier("companion-context-close")
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 16) {
                        CompanionContextRing(percent: agent?.contextUsage?.percent)
                            .padding(8)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 6) {
                            if let usage = agent?.contextUsage {
                                Text("\(tokens(usage.used)) of \(tokens(usage.size)) tokens")
                                    .font(.headline).monospacedDigit()
                                    .accessibilityIdentifier("companion-context-token-count")
                            } else {
                                Text("Context usage unknown").font(.headline)
                            }
                            Text("\(agent?.displayName ?? "Agent")’s context").font(.subheadline).foregroundStyle(.secondary)
                            Group {
                                if let reportedAt = agent?.contextUsage?.reportedAt {
                                    (Text("Reported ") + Text(reportedAt, format: .dateTime.month(.abbreviated).day().hour().minute()))
                                } else { Text("Report time unknown") }
                            }
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("companion-context-reading-note")
                        }
                    }
                    .padding(.vertical, 8)
                    if store.host(for: target)?.connection.canOperate != true {
                        Text("Desktop unavailable. Reported values may be out of date.")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .accessibilityIdentifier("companion-context-offline-note")
                    }
                    NavigationLink {
                        CompanionAgentSettingsForm(store: store, target: target, focusContext: true)
                            .toolbar { ToolbarItem(placement: .cancellationAction) { closeButton } }
                    } label: {
                        Label("Context settings", systemImage: "slider.horizontal.3")
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("companion-context-settings-row")
                }
                CompanionAgentPlanLimitsSection(store: store, scope: scope)
                Section {
                    Text("Every desktop and provider: Settings › Plan limits.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("companion-context-plan-limits-footer")
                }
            }
            .navigationTitle("Context and limits")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    closeButton
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
