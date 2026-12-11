import XCTest
import SwiftUI
@testable import ClubhouseGo

/// One notice model and one presentation (#1131). One test per notice kind: each sets its notice the way the store
/// does, draws it the way its place does, and checks it shows only while set, wraps, and goes when dismissed. The
/// pixel tests draw each place's pre-#1131 code beside the shared view in that place's style: nothing visible changes.
@MainActor final class CompanionNoticeTests: XCTestCase {
    private let target = CompanionTarget(hostID: "host", projectID: "project", agentID: "agent")
    private let long = String(repeating: "This computer didn't take that change. ", count: 6)

    // MARK: Inline notices

    func testOperationNoticeIsAnErrorCardTheChatDismisses() {
        let store = CompanionStore(service: CompanionPreviewService())
        assertInline(.operation(target), style: .composerWarning, store: store)
        store.notices[.operation(target)] = "Couldn't send."
        assertCard(text: "Couldn't send.", style: .operationCard)
        store.dismissError(for: target)
        XCTAssertNil(store.notices[.operation(target)], "Dismiss takes the chat's notice down")
    }
    func testHelperAnswerNotice() { assertInline(.helperAnswer(slot: "host:helper"), style: .caption) }
    func testGrantAnswerNotice() { assertInline(.grantAnswer(slot: "host:grant"), style: .caption) }
    func testAppUpdateNotice() { assertInline(.appUpdate(hostID: "host"), style: .red) }
    func testAppUpdateCheckNotice() { assertInline(.appUpdateCheck(hostID: "host"), style: .red) }
    func testDispatcherNotice() {
        for style in [CompanionNoticeStyle.caption, .red, .footnote] { assertInline(.dispatcher(hostID: "host"), style: style) }
    }
    func testDispatcherResetNoticeReadsAsAnOutcome() {
        for style in [CompanionNoticeStyle.outcome, .plain] { assertInline(.dispatcherReset(hostID: "host"), style: style) }
    }
    func testSpawnNotice() { assertInline(.spawn, style: .sheetError) }
    func testCreateNotice() { assertInline(.create, style: .sheetError) }
    func testProjectStateNoticeIsAWarningInlineAndAnAlertOnHome() async throws {
        assertInline(.projectState, style: .warning)
        try await assertAlert(.projectState, title: "Couldn't change the project", text: "Reconnect to your computer to change this project.")
    }
    func testFinishedNotice() { assertInline(.finished, style: .warning) }

    func testFullReviewNoticesAreKeptPerApprovalAndClearedTogether() {
        let store = CompanionStore(service: CompanionPreviewService())
        store.notices[.fullReview(target, approvalID: "a")] = "Review the full request before allowing it, or review it on the computer."
        store.notices[.fullReviewFetch(target, approvalID: "b")] = "The full request couldn't be read."
        XCTAssertNil(store.notices[.fullReview(target, approvalID: "b")], "One approval's notice never shows on another")
        XCTAssertEqual(store.notices[.fullReviewFetch(target, approvalID: "b")], "The full request couldn't be read.")
        XCTAssertTrue(store.notices.contains { if case .fullReview(target, _) = $0 { true } else { false } })
    }

    // MARK: Show-once alerts

    func testHelperRequestRefusedIsAnAlert() async throws {
        try await assertAlert(.helperRequestRefused, title: "Helper couldn't start", text: "This computer is at its helper limit.")
    }
    func testHelperStartWarningIsAnAlertWithTheTimeItWasKnown() async throws {
        let warning = CompanionHelperStartWarning(code: "quota_low", asOf: nil, message: "Quota is low.")
        let notice = CompanionNotice(warning)
        XCTAssertEqual(notice.text, "At approval: Quota is low.\nTime not provided", "The words the alert showed before #1131")
        XCTAssertEqual(notice.helperStartWarning, warning)
        try await assertAlert(.helperStartWarning, title: "Helper start warning", notice: notice)
    }
    func testGrantRequestGoneIsAnAlert() async throws {
        try await assertAlert(.grantRequestGone, title: "Request no longer waiting", text: "This request expired before your answer arrived.")
    }

    // MARK: Not sent

    func testNotSentNoticesKeepTheirOrderAndMoveToTheEndWhenRecordedAgain() {
        let store = CompanionStore(service: CompanionPreviewService())
        func decision(_ id: String) -> CompanionDecisionNotice {
            .init(hostID: "host", target: target, action: .approval(id), cause: .reconnecting, epoch: nil, sessionID: nil,
                  label: "Allow \(id)", detail: "was blocked while reconnecting. Answer again.")
        }
        for id in ["first", "second", "third"] { store.notices.set(.init(decision(id)), for: .notSent(decision(id).id)) }
        XCTAssertEqual(store.decisionNotices(for: target).map(\.label), ["Allow first", "Allow second", "Allow third"])
        store.notices.set(.init(decision("first")), for: .notSent(decision("first").id))
        XCTAssertEqual(store.decisionNotices(for: target).map(\.label), ["Allow second", "Allow third", "Allow first"],
                       "Recording a notice again moves it to the end, as appending to its computer's list did")
        XCTAssertEqual(store.attentionDecisionNotices.count, 0, "Needs you lists only the notices of known computers")
        XCTAssertEqual(store.notices.notice(.notSent(decision("second").id))?.text, "Not sent — Allow second was blocked while reconnecting. Answer again.")
        assertCard(text: decision("second").message, style: .notSentCard)
        store.dismissDecisionNotice(decision("second"))
        XCTAssertEqual(store.decisionNotices(for: target).map(\.label), ["Allow third", "Allow first"])
    }

    // MARK: Observation

    /// Most actions clear their notice as they start. One property serves every place that draws a notice, so a clear
    /// that changes nothing must not invalidate them all.
    func testOnlyARealChangeNotifiesThePlacesThatDrawNotices() {
        final class Flag: @unchecked Sendable { var changed = false }
        let store = CompanionStore(service: CompanionPreviewService())
        let flag = Flag()
        withObservationTracking { _ = store.notices[.spawn] } onChange: { flag.changed = true }
        store.notices[.operation(target)] = nil
        store.dismissNotice(.create)
        store.notices.removeAll { _, _ in true }
        XCTAssertFalse(flag.changed, "Clearing notices that aren't there notifies nobody")
        store.notices[.operation(target)] = "Couldn't send."
        XCTAssertTrue(flag.changed, "A real change notifies")
    }

    // MARK: Presentation

    // MARK: Nothing visible changes

    /// Each place's notice, drawn by its pre-#1131 code (copied from main) and by the shared view in that place's
    /// style, at the narrowest and widest phone widths, light and dark, short and wrapping: the pixels are identical.
    func testEveryPlaceDrawsItsNoticeExactlyAsBefore() throws {
        var compared = 0
        for site in NoticeSite.allCases {
            for text in ["Couldn't send.", long] {
                for width in [CGFloat(320), 402] {
                    for dark in [false, true] {
                        let before = try render(NoticeSiteView(site: site, text: text, shared: false), width: width, dark: dark)
                        let after = try render(NoticeSiteView(site: site, text: text, shared: true), width: width, dark: dark)
                        let context = "\(site) at \(Int(width)) pt, \(dark ? "dark" : "light"), \(text.count) characters"
                        XCTAssertEqual(before.size, after.size, "Same frame: \(context)")
                        XCTAssertTrue(before.drawsSomething, "The comparison draws the notice: \(context)")
                        XCTAssertTrue(before.pixels == after.pixels, "Same pixels: \(context)")
                        compared += 1
                    }
                }
            }
        }
        XCTAssertEqual(compared, NoticeSite.allCases.count * 8)
        // The comparison sees a change of color alone: the warning color where system red was is different pixels.
        let red = try render(NoticeSiteView(site: .red, text: "Couldn't send.", shared: false), width: 320, dark: false)
        let warning = try render(NoticeSiteView(site: .warning, text: "Couldn't send.", shared: true), width: 320, dark: false)
        XCTAssertEqual(red.size, warning.size)
        XCTAssertFalse(red.pixels == warning.pixels, "A color change alone fails the comparison")
    }

    private struct Rendered { let size: CGSize; let pixels: Data; let drawsSomething: Bool }

    private func render(_ view: some View, width: CGFloat, dark: Bool) throws -> Rendered {
        let renderer = ImageRenderer(content: view
            .modifier(CompanionThemed(theme: .clubhouse))
            .environment(\.colorScheme, dark ? .dark : .light)
            .frame(width: width)
            .background(dark ? Color.black : Color.white))
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.cgImage)
        let data = try XCTUnwrap(image.dataProvider?.data as Data?)
        let first = data.prefix(4)
        var drawsSomething = false
        for offset in stride(from: 0, to: data.count - 3, by: 4) where data[data.startIndex + offset ..< data.startIndex + offset + 4] != first {
            drawsSomething = true; break
        }
        return Rendered(size: CGSize(width: image.width, height: image.height), pixels: data, drawsSomething: drawsSomething)
    }

    /// Nothing while unset; the words, wrapping at phone widths, while set; nothing again once dismissed.
    private func assertInline(_ key: CompanionNotice.Key, style: CompanionNoticeStyle,
                              store given: CompanionStore? = nil,
                              file: StaticString = #filePath, line: UInt = #line) {
        let store = given ?? CompanionStore(service: CompanionPreviewService())
        let controller = UIHostingController(rootView: CompanionNoticeLabel.at(key, in: store, style: style, identifier: "notice"))
        XCTAssertLessThanOrEqual(controller.sizeThatFits(in: CGSize(width: 320, height: 800)).height, 1, "Nothing shows while unset", file: file, line: line)
        store.notices[key] = "Short."
        let short = UIHostingController(rootView: CompanionNoticeLabel.at(key, in: store, style: style, identifier: "notice"))
            .sizeThatFits(in: CGSize(width: 320, height: 800))
        XCTAssertGreaterThan(short.height, 1, "The notice shows while set", file: file, line: line)
        store.notices[key] = long
        let wrapped = UIHostingController(rootView: CompanionNoticeLabel.at(key, in: store, style: style, identifier: "notice"))
            .sizeThatFits(in: CGSize(width: 320, height: 2_000))
        XCTAssertLessThanOrEqual(wrapped.width, 320, file: file, line: line)
        XCTAssertGreaterThan(wrapped.height, short.height * 2, "Long notices wrap instead of truncating", file: file, line: line)
        store.dismissNotice(key)
        XCTAssertNil(store.notices[key], file: file, line: line)
    }

    private func assertCard(text: String, style: CompanionNoticeStyle, file: StaticString = #filePath, line: UInt = #line) {
        var dismissed = false
        let card = CompanionNoticeCard(text, style: style, dismissLabel: "Dismiss notice", identifier: "card") { dismissed = true }
        let size = UIHostingController(rootView: card).sizeThatFits(in: CGSize(width: 320, height: 800))
        XCTAssertGreaterThan(size.height, 44, "Room for the words and a tappable Dismiss", file: file, line: line)
        XCTAssertLessThanOrEqual(size.width, 320.5, "Fits the width, give or take pixel rounding", file: file, line: line)
        card.dismiss()
        XCTAssertTrue(dismissed, file: file, line: line)
    }

    private func assertAlert(_ key: CompanionNotice.Key, title: String, text: String) async throws {
        try await assertAlert(key, title: title, notice: CompanionNotice(text))
    }

    /// The alert shows the notice's title and words with one OK, and dismissing it takes the notice down.
    private func assertAlert(_ key: CompanionNotice.Key, title: String, notice: CompanionNotice,
                             file: StaticString = #filePath, line: UInt = #line) async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let root = UIHostingController(rootView: Color.clear.companionNoticeAlert(title, key, store: store))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }

        store.notices.set(notice, for: key)
        var presented: UIAlertController?
        await waitForCondition(timeout: 5, "the \(title) alert finishes appearing", file: file, line: line) {
            guard let alert = root.presentedViewController as? UIAlertController, !alert.isBeingPresented,
                  alert.transitionCoordinator == nil else { return false }
            presented = alert
            return true
        }
        let alert = try XCTUnwrap(presented, file: file, line: line)
        XCTAssertEqual(alert.title, title, file: file, line: line)
        XCTAssertEqual(alert.message, notice.text, file: file, line: line)
        XCTAssertEqual(alert.actions.map(\.title), ["OK"], file: file, line: line)
        XCTAssertEqual(alert.actions.first?.style, .cancel, file: file, line: line)
        alert.dismiss(animated: false)
        await waitForCondition(timeout: 5, "dismissing the alert takes the notice down", file: file, line: line) { store.notices[key] == nil }
    }
}

/// The places a notice is drawn, for the pixel comparison.
private enum NoticeSite: CaseIterable {
    case sheetError, plain, outcome, composer, red, caption, warning, footnote, operationCard, operationCardWithAction, notSentCard
}

/// One place's notice: `shared` draws it with the #1131 views; otherwise with the code that place had on main before #1131.
private struct NoticeSiteView: View {
    let site: NoticeSite
    let text: String
    let shared: Bool
    @Environment(\.companionPalette) private var palette

    var body: some View {
        if shared { after } else { before }
    }

    @ViewBuilder private var after: some View {
        switch site {
        case .sheetError: CompanionNoticeLabel(text, style: .sheetError)
        case .plain: CompanionNoticeLabel(text, style: .plain)
        case .outcome: CompanionNoticeLabel(text, style: .outcome)
        case .composer: CompanionNoticeLabel(text, style: .composerWarning)
        case .red: CompanionNoticeLabel(text, style: .red)
        case .caption: CompanionNoticeLabel(text, style: .caption)
        case .warning: CompanionNoticeLabel(text, style: .warning)
        case .footnote: CompanionNoticeLabel(text, style: .footnote)
        case .operationCard, .operationCardWithAction:
            CompanionNoticeCard(text: text, style: .operationCard, textIdentifier: "companion-operation-error", dismiss: {}) {
                if site == .operationCardWithAction {
                    Button("Open on Studio", systemImage: "arrow.up.right.square") {}.font(.subheadline.weight(.semibold))
                }
            }
        case .notSentCard:
            CompanionNoticeCard(text, style: .notSentCard, spacerMinLength: 8, cornerRadius: 12,
                                dismissLabel: "Dismiss Allow notice", identifier: "companion-not-sent-notice") {}
        }
    }

    @ViewBuilder private var before: some View {
        switch site {
        case .sheetError:
            Label(text, systemImage: "exclamationmark.circle").font(.subheadline).foregroundStyle(Color(palette.error))
        case .plain: Text(text)
        case .outcome: Text(text).font(.subheadline).foregroundStyle(Color(palette.secondaryLabel))
        case .composer: Label(text, systemImage: "exclamationmark.circle").foregroundStyle(Color(palette.warning))
        case .red: Text(text).foregroundStyle(.red)
        case .caption: Text(text).font(.caption).foregroundStyle(Color(palette.error)).fixedSize(horizontal: false, vertical: true)
        case .warning: Text(text).foregroundStyle(Color(palette.warning))
        case .footnote: Text(text).font(.footnote)
        case .operationCard, .operationCardWithAction:
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    Label(text, systemImage: "exclamationmark.circle").font(.subheadline)
                        .accessibilityIdentifier("companion-operation-error")
                    if site == .operationCardWithAction {
                        Button("Open on Studio", systemImage: "arrow.up.right.square") {}.font(.subheadline.weight(.semibold))
                    }
                }
                Spacer()
                Button("Dismiss", systemImage: "xmark") {}.labelStyle(.iconOnly)
            }
            .padding().background(Color(palette.warning).opacity(0.12))
            .accessibilityElement(children: .contain)
        case .notSentCard:
            HStack(alignment: .top) {
                Label(text, systemImage: "exclamationmark.circle").font(.subheadline).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Dismiss", systemImage: "xmark") {}.labelStyle(.iconOnly).accessibilityLabel("Dismiss Allow notice")
            }
            .padding().background(Color(palette.warning).opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("companion-not-sent-notice")
        }
    }
}
