import SwiftUI
import ClubhouseTransport

extension EnvironmentValues {
    @Entry var companionComposerFitsGrantFooter = false
    @Entry var companionWorkingActivityVisible = true
}

/// Footer measurements stay out of the conversation's observation boundary, just like draft edits.
struct CompanionConversationGrantFooter<Composer: View>: View {
    @Environment(\.companionPerformanceCounter) private var performanceCounter
    @Bindable var store: CompanionStore
    let target: CompanionTarget
    let maximumHeight: CGFloat
    var showInChat: (String) -> Void = { _ in }
    /// Height the content must fit for a minimized-call capsule to stack below it; nil without one.
    /// Only a change of fit is reported, so typing never rebuilds the conversation (#1041).
    var stackLimit: CGFloat? = nil
    var onExceedsStackLimit: (Bool) -> Void = { _ in }
    @ViewBuilder var composer: Composer
    @State private var idealComposerHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0
    @State private var activityFloor = CompanionActivityFloor.zero
    @State private var requestFloorHeight: CGFloat = 0
    @State private var showsWorkingActivity = true
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private struct ActivityFit: Equatable {
        let available: CGFloat
        let composer: CompanionActivityFloor
        let requests: CGFloat
        let hasRequests: Bool
        var measured: Bool { composer.editor > 0 && composer.line > 0 && (!hasRequests || requests > 0) }
        var needed: CGFloat { composer.editor + composer.line + requests }
    }

    var body: some View {
        let _ = performanceCounter?.redraw(.footer)
        #if DEBUG
        let _ = CompanionConversationBuildProbe.recordChrome?(.grantFooter, target)
        let _ = CompanionConversationBuildProbe.recordFooterAvailableHeight?(target, Double(maximumHeight))
        let _ = CompanionConversationBuildProbe.tracePendingDecisions ? Self._printChanges() : ()
        let _ = CompanionConversationBuildProbe.tracePendingDecisions ? print("PENDING_DECISIONS_TRACE where=grantFooter agent=\(target.agentID) maxH=\(maximumHeight) idealComposerH=\(idealComposerHeight) footerH=\(footerHeight) showsActivity=\(showsWorkingActivity)") : ()
        #endif
        let trayBudget = max(0, maximumHeight - idealComposerHeight)
        // Keep the composer mounted across fit/keyboard changes. When the keyboard leaves less
        // room than this footer, Review stays first and the rest remains reachable by scrolling.
        ScrollView(.vertical) {
            FooterLayout(maximumHeight: maximumHeight) {
                // Concrete slots survive the final request disappearing during footer removal.
                VStack(spacing: 0) {
                    CompanionConversationGrantRequests(store: store, target: target, maximumHeight: trayBudget / 2).equatable()
                    CompanionConversationPendingDecisions(store: store, target: target,
                        // An empty tray has no fit decision. Keep its sheet host mounted, but do not
                        // invalidate its body as the keyboard moves the unused budget across a threshold.
                        maximumHeight: hasPendingDecisions ? trayBudget / (hasGrantRequests ? 2 : 1) : 0,
                        // The tray shares this room with the composer. An expanded text-action row must
                        // not consume the transcript/editor space just because the whole viewport is tall.
                        compactHeight: hasPendingDecisions && trayBudget < 360,
                        showInChat: showInChat).equatable()
                }
                VStack(spacing: 0) { composer }
                .environment(\.companionComposerFitsGrantFooter, true)
                .environment(\.companionWorkingActivityVisible, showsWorkingActivity)
                // Measure the ideal proposal through a separate transparent slot, not the placed
                // editor. A capped editor must never feed its smaller height back into tray fit.
                Color.clear.frame(width: 0)
                    .allowsHitTesting(false).accessibilityHidden(true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { idealComposerHeight = $0 }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { footerHeight = $0 }
        }
        .scrollDisabled(footerHeight <= maximumHeight)
        .onChange(of: stackLimit.map { footerHeight > $0 + 0.5 } ?? false, initial: true) { _, exceeds in onExceedsStackLimit(exceeds) }
        .scrollDismissesKeyboard(.never)
        .scrollBounceBehavior(.basedOnSize)
        // A fixed-content container, not a reading surface. Its frame reaches under the keyboard and tab bar,
        // so system edge effects would paint their own band from the footer's top edge (#533).
        .scrollEdgeEffectHidden(true)
        .frame(height: min(footerHeight, maximumHeight))
        .accessibilityIdentifier("companion-grant-footer-scroll")
        .background {
            minimumRequestControls
                .hidden().accessibilityHidden(true).allowsHitTesting(false)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { requestFloorHeight = $0 }
        }
        .onPreferenceChange(CompanionActivityFloorPreference.self) { value in
            if activityFloor != value { activityFloor = value }
        }
        .onChange(of: ActivityFit(available: maximumHeight, composer: activityFloor,
                                requests: requestFloorHeight, hasRequests: hasGrantRequests || hasPendingDecisions), initial: true) { _, fit in
            // The editor minimum includes its image row, actions, inset and one native line.
            // Neither this floor nor the caption metric depends on the current tool text,
            // the line's visibility, the placed editor, or expanded/collapsed tray state.
            if fit.measured && showsWorkingActivity && fit.needed > fit.available {
                showsWorkingActivity = false
            } else if fit.measured && !showsWorkingActivity && fit.needed + 8 <= fit.available {
                // Keep an 8pt reappearance band so fractional geometry cannot toggle the line.
                showsWorkingActivity = true
            }
            #if DEBUG
            print("ACTIVITY_FIT available=\(fit.available) editor=\(fit.composer.editor) line=\(fit.composer.line) requests=\(fit.requests) needed=\(fit.needed) measured=\(fit.measured) shown=\(showsWorkingActivity)")
            #endif
        }
        #if DEBUG
        // Classify capped vs naturally sized footers without adding another AX element.
        .accessibilityValue(String(format: "%.2f", maximumHeight),
                            isEnabled: ProcessInfo.processInfo.arguments.contains("--ui-testing-fast")
                                && ProcessInfo.processInfo.arguments.contains("--companion-ui-test-fit-metrics"))
        #endif
    }

    private var hasGrantRequests: Bool { !store.grantRequests(for: target).isEmpty }
    private var hasPendingDecisions: Bool {
        !CompanionPendingDecision.pending(in: store.conversationDecisions(for: target).decisionItems).isEmpty
    }

    /// Measure only minimum Review controls, never the currently chosen full request rows.
    /// These use the same native labels, 44pt targets and outer insets as the actual controls.
    private var minimumRequestControls: some View {
        VStack(spacing: 0) {
            if hasGrantRequests {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "Ag").font(.caption.weight(.semibold))
                        Text(verbatim: "Ag").font(.caption)
                    }
                    .lineLimit(1).fixedSize()
                    Text("Review").font(.subheadline.weight(.semibold)).fixedSize()
                        .frame(minHeight: 44)
                }
                .padding(.vertical, 10)
            }
            if hasPendingDecisions {
                Image(systemName: "checklist").font(.system(size: 20, weight: .semibold)).fixedSize()
                    .frame(minHeight: 44)
                    .padding(.vertical, dynamicTypeSize.isAccessibilitySize && verticalSizeClass == .regular
                             && maximumHeight - activityFloor.editor - activityFloor.line < 360 ? 1 : 8)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private struct FooterLayout: Layout {
        let maximumHeight: CGFloat
        private typealias Sizes = (requests: CGSize, idealComposer: CGSize, placedComposer: CGSize)

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let sizes = sizes(width: proposal.width, subviews: subviews) else { return .zero }
            return CGSize(width: proposal.width ?? max(sizes.requests.width, sizes.placedComposer.width),
                          height: sizes.requests.height + sizes.placedComposer.height)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            guard let sizes = sizes(width: bounds.width, subviews: subviews) else { return }
            subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(sizes.requests))
            subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + sizes.requests.height),
                             proposal: ProposedViewSize(sizes.placedComposer))
            // This noninteractive geometry carrier reports only the IDEAL height. It adds no
            // content size, creates no second editor and does not mutate state during layout.
            subviews[2].place(at: bounds.origin, anchor: .topLeading,
                             proposal: ProposedViewSize(width: 0, height: sizes.idealComposer.height))
        }

        private func sizes(width: CGFloat?, subviews: Subviews) -> Sizes? {
            guard subviews.count == 3 else {
                assertionFailure("Conversation footer requires requests, composer and its ideal-height carrier")
                return nil
            }
            let idealComposer = subviews[1].sizeThatFits(ProposedViewSize(width: width, height: nil))
            let requests = subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil))
            let budget = max(0, maximumHeight - requests.height)
            // Review/requests stay first. The editor gets the remainder and scrolls internally,
            // reserving its fixed action row, inset and one native line. Preserve natural growth
            // whenever it fits. Below that floor the composer refuses further compression;
            // the existing whole-footer scroll remains the fallback, with Review at its start.
            let placedComposer = idealComposer.height <= budget ? idealComposer
                : subviews[1].sizeThatFits(ProposedViewSize(width: width, height: budget))
            return (requests, idealComposer, placedComposer)
        }
    }
}

/// Clubhouse grants stay above the composer; requests that cannot fit open in a full, scrollable review.
struct CompanionConversationGrantRequests: View, Equatable {
    @Bindable var store: CompanionStore
    let target: CompanionTarget
    let maximumHeight: CGFloat
    @State private var cardsHeight: CGFloat?
    @State private var showsReview = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.target == rhs.target && lhs.maximumHeight == rhs.maximumHeight
    }

    var body: some View {
        let requests = store.grantRequests(for: target)
        Group {
            if !requests.isEmpty {
                Group {
                    if let cardsHeight, cardsHeight <= maximumHeight {
                        cards(requests)
                    } else {
                        compactRow(requests)
                    }
                }
                .background(alignment: .top) {
                    // Measure the full content at the offered width, not a clipped scroll viewport.
                    cards(requests).hidden().accessibilityHidden(true).allowsHitTesting(false)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardsHeight = $0 }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("companion-chat-grant-requests")
            }
        }
        .sheet(isPresented: $showsReview) {
            CompanionGrantReviewSheet(content: cards(requests), close: { showsReview = false })
        }
        .onChange(of: requests.isEmpty) { _, empty in
            if empty { showsReview = false }
        }
    }

    private func compactRow(_ requests: [CompanionGrantRequest]) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(requests[0].agentName).font(.caption.weight(.semibold))
                Text(requests.count == 1 ? requests[0].summary : "\(requests.count) Clubhouse permission requests")
                    .font(.caption)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { showsReview = true } label: {
                Text("Review")
                    .font(.subheadline.weight(.semibold))
                    .fixedSize()
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityHint("Opens the complete Clubhouse permission requests and their decisions. Opening sends nothing.")
            .accessibilityIdentifier("companion-grant-review")
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
        .companionFloatingSurface()
        .padding(.horizontal, 16).padding(.vertical, 6)
    }

    private func cards(_ requests: [CompanionGrantRequest]) -> some View {
        VStack(spacing: 12) {
            ForEach(requests) { request in
                VStack(alignment: .leading, spacing: 8) {
                    Label("Clubhouse permission request", systemImage: "hand.raised")
                        .font(.caption.weight(.semibold))
                    Text(request.agentName).font(.subheadline.weight(.semibold))
                    Text(request.summary).font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    CompanionGrantRequestActions(request: request, store: store, showsOpenChat: false)
                }
                .padding(12)
                .companionFloatingSurface()
                .accessibilityElement(children: .contain)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 16).padding(.vertical, 6)
    }
}

struct CompanionGrantReviewSheet<Content: View>: View {
    let content: Content
    let close: () -> Void
    var body: some View {
        NavigationStack {
            ScrollView(.vertical) { content }
                .scrollBounceBehavior(.basedOnSize)
                .accessibilityIdentifier("companion-grant-review-scroll")
                .navigationTitle("Review permission")
                .navigationBarTitleDisplayMode(.inline)
                .companionSheetChrome(kind: .readOnly, dismissIdentifier: "companion-grant-review-close", onDismiss: close)
        }
    }
}

/// Why Allow isn't here, for a request this device can't show whole.
struct CompanionGrantReviewUnavailable: View {
    let request: CompanionGrantRequest
    @Environment(\.companionPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Review on computer", systemImage: "desktopcomputer").font(.subheadline.weight(.semibold))
            Text(request.reviewUnavailableReason == "newer_client"
                 ? "This version can’t show the whole request. Answer it on the computer, or update Clubhouse Go."
                 : "This device can’t show the whole request, so it can’t allow it. Answer it on the computer.")
                .font(.caption).foregroundStyle(Color(palette.secondaryLabel))
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .companionGrantReviewSurface(palette)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("grant-request-review-unavailable")
    }
}

/// The structured reviews a request carries and the host's extra text, all of it: Allow covers everything shown here.
struct CompanionGrantReviewContent: View {
    let request: CompanionGrantRequest
    @Environment(\.companionPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ForEach(CompanionGrantReviewSection.sections(for: request)) { section in
            VStack(alignment: .leading, spacing: 8) {
                Text(section.title).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                ForEach(Array(section.rows.enumerated()), id: \.offset) { _, row in line(row) }
                ForEach(Array(section.warnings.enumerated()), id: \.offset) { _, warning in
                    Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Color(palette.warning))
                }
                ForEach(Array(section.notes.enumerated()), id: \.offset) { _, note in
                    Text(note).font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                }
                if let code = section.code {
                    Text(code).font(.caption.monospaced()).textSelection(.enabled)
                        .accessibilityIdentifier("grant-review-code-\(section.id)")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .companionGrantReviewSurface(palette)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("grant-review-\(section.id)")
        }
        if let details = request.additionalDetails {
            Text(details).font(.caption.monospaced()).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .companionGrantReviewSurface(palette)
                .accessibilityLabel("Details: \(details)")
                .accessibilityIdentifier("grant-request-details")
        }
    }

    private func line(_ row: CompanionGrantReviewSection.Row) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        return layout {
            Text(row.label).foregroundStyle(Color(palette.secondaryLabel))
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
            Text(row.value).textSelection(.enabled)
                .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }
}

private extension View {
    /// The card a request's arguments already sit on.
    func companionGrantReviewSurface(_ palette: CompanionPalette) -> some View {
        padding(10).background(Color(palette.raisedCard), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
