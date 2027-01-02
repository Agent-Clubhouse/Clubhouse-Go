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
    @State private var presentationHeight: CGFloat = 0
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
        // The presentation bar is one compact row: the requests share what is left after it.
        let trayBudget = max(0, maximumHeight - idealComposerHeight - presentationHeight)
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
                    CompanionArtifactPresentationBar(store: store, target: target).equatable()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { presentationHeight = $0 }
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
                                requests: requestFloorHeight, hasRequests: hasGrantRequests || hasPendingDecisions || hasArtifactPresentation),
                  initial: true) { _, fit in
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
    private var hasArtifactPresentation: Bool { store.artifactPresentation(for: target) != nil }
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
            if hasArtifactPresentation {
                // The presentation bar's smallest form: its one-line prompt beside 44pt controls.
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "Ag").font(.caption.weight(.semibold))
                        Text(verbatim: "Ag").font(.caption)
                    }
                    .lineLimit(1).fixedSize()
                    Text("Open").font(.subheadline.weight(.semibold)).fixedSize()
                        .frame(minHeight: 44)
                }
                .padding(.vertical, 10)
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
    /// The requests whose raw details are open in the review.
    @State private var openRawDetails: Set<String> = []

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
        .sheet(isPresented: $showsReview, onDismiss: { openRawDetails = [] }) {
            CompanionGrantReviewSheet(content: cards(requests, inReview: true), close: { showsReview = false })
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

    /// Raw details never grow the tray over the composer: opening them in chat opens the review with them shown.
    private func rawDetails(_ request: CompanionGrantRequest, inReview: Bool) -> Binding<Bool> {
        Binding(get: { inReview && openRawDetails.contains(request.slot) }, set: { open in
            if open {
                openRawDetails.insert(request.slot)
                showsReview = true
            } else {
                openRawDetails.remove(request.slot)
            }
        })
    }

    private func cards(_ requests: [CompanionGrantRequest], inReview: Bool = false) -> some View {
        VStack(spacing: 12) {
            ForEach(requests) { request in
                VStack(alignment: .leading, spacing: 8) {
                    Label("Clubhouse permission request", systemImage: "hand.raised")
                        .font(.caption.weight(.semibold))
                    Text(request.agentName).font(.subheadline.weight(.semibold))
                    Text(request.summary).font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    CompanionGrantRequestActions(request: request, store: store, showsOpenChat: false,
                                                 rawDetails: rawDetails(request, inReview: inReview))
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

/// What Allow covers: the structured reviews in plain words, with the request as sent closed below them. A call with no
/// structured review shows its arguments directly, so a plain call hides nothing.
struct CompanionGrantReviewContent: View {
    let request: CompanionGrantRequest
    @Binding var showsRawDetails: Bool
    @Environment(\.companionPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let sections = CompanionGrantReviewSection.sections(for: request)
        let details = request.additionalDetails
        let arguments = request.isAppUpdate ? nil : request.arguments
        ForEach(sections) { section in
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
        if sections.isEmpty {
            if let details { detailsText(details).companionGrantReviewSurface(palette) }
            if let arguments { argumentsText(arguments).companionGrantReviewSurface(palette) }
        } else {
            let raw = CompanionGrantReviewSection.rawReview(for: request)
            if raw != nil || details != nil || arguments != nil {
                rawDetails(raw: raw, details: details, arguments: arguments)
            }
        }
    }

    private func rawDetails(raw: String?, details: String?, arguments: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { showsRawDetails.toggle() } label: {
                HStack(spacing: 8) {
                    Text("Raw details").font(.subheadline.weight(.semibold))
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(showsRawDetails ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(.primary)
                .padding(10)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            // Borderless, so a tap elsewhere on a list row can't fire it.
            .buttonStyle(.borderless)
            .accessibilityValue(showsRawDetails ? "Expanded" : "Collapsed")
            .accessibilityHint("Shows or hides the exact raw request data covered by Allow.")
            .accessibilityIdentifier("grant-review-raw-toggle")
            if showsRawDetails {
                VStack(alignment: .leading, spacing: 8) {
                    if let raw {
                        heading("Complete review")
                        Text(raw).font(.caption.monospaced()).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("grant-review-code-complete")
                    }
                    if let details {
                        heading("Details")
                        detailsText(details)
                    }
                    if let arguments {
                        heading("Arguments")
                        argumentsText(arguments)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .bottom], 10)
            }
        }
        .background(Color(palette.raisedCard), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(Color(palette.secondaryLabel))
            .accessibilityAddTraits(.isHeader)
    }

    private func detailsText(_ details: String) -> some View {
        Text(details).font(.caption.monospaced()).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel("Details: \(details)")
            .accessibilityIdentifier("grant-request-details")
    }

    private func argumentsText(_ arguments: String) -> some View {
        Text(arguments).font(.caption.monospaced()).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel("Arguments: \(arguments)")
            .accessibilityIdentifier("grant-request-arguments")
    }

    private func line(_ row: CompanionGrantReviewSection.Row) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        return layout {
            Text(row.label).foregroundStyle(Color(palette.secondaryLabel))
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
            // A long address or path wraps whole: it is what gets approved, so it is never cut off.
            Text(row.value).textSelection(.enabled)
                .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
                .fixedSize(horizontal: false, vertical: true)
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
