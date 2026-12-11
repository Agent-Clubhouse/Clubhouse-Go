import XCTest
import SwiftUI
@testable import ClubhouseGo

/// One notice model and one presentation (#1131). One test per notice kind: each sets its notice the way the store
/// does, draws it the way its place does, and checks it shows only while set, wraps, and goes when dismissed.
@MainActor final class CompanionNoticeTests: XCTestCase {
    private let target = CompanionTarget(hostID: "host", projectID: "project", agentID: "agent")
    private let long = String(repeating: "This computer didn't take that change. ", count: 6)

    // MARK: Inline notices

    func testOperationNoticeIsAnErrorCardTheChatDismisses() {
        let store = CompanionStore(service: CompanionPreviewService())
        assertInline(.operation(target), tone: .error, store: store)
        store.notices[.operation(target)] = "Couldn't send."
        assertCard(text: "Couldn't send.", tone: CompanionNotice.Key.operation(target).tone)
        store.dismissError(for: target)
        XCTAssertNil(store.notices[.operation(target)], "Dismiss takes the chat's notice down")
    }
    func testHelperAnswerNotice() { assertInline(.helperAnswer(slot: "host:helper"), tone: .error) }
    func testGrantAnswerNotice() { assertInline(.grantAnswer(slot: "host:grant"), tone: .error) }
    func testAppUpdateNotice() { assertInline(.appUpdate(hostID: "host"), tone: .error) }
    func testAppUpdateCheckNotice() { assertInline(.appUpdateCheck(hostID: "host"), tone: .error) }
    func testDispatcherNotice() { assertInline(.dispatcher(hostID: "host"), tone: .error) }
    func testDispatcherResetNoticeReadsAsAnOutcome() { assertInline(.dispatcherReset(hostID: "host"), tone: .outcome) }
    func testSpawnNotice() { assertInline(.spawn, tone: .error) }
    func testCreateNotice() { assertInline(.create, tone: .error) }
    func testProjectStateNoticeIsAWarningInlineAndAnAlertOnHome() async throws {
        assertInline(.projectState, tone: .warning)
        try await assertAlert(.projectState, title: "Couldn't change the project", text: "Reconnect to your computer to change this project.")
    }
    func testFinishedNotice() { assertInline(.finished, tone: .warning) }

    func testFullReviewNoticesAreKeptPerApprovalAndClearedTogether() {
        let store = CompanionStore(service: CompanionPreviewService())
        XCTAssertEqual(CompanionNotice.Key.fullReview(target, approvalID: "a").tone, .error)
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
        XCTAssertEqual(CompanionNotice.Key.notSent(decision("first").id).tone, .warning)
        XCTAssertEqual(store.notices.notice(.notSent(decision("second").id))?.text, "Not sent — Allow second was blocked while reconnecting. Answer again.")
        assertCard(text: decision("second").message, tone: .warning)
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

    func testEveryKeyHasOneTone() {
        let keys: [(CompanionNotice.Key, CompanionNotice.Tone)] = [
            (.operation(target), .error), (.helperAnswer(slot: "s"), .error), (.grantAnswer(slot: "s"), .error),
            (.appUpdate(hostID: "h"), .error), (.appUpdateCheck(hostID: "h"), .error), (.dispatcher(hostID: "h"), .error),
            (.dispatcherReset(hostID: "h"), .outcome), (.spawn, .error), (.create, .error), (.projectState, .warning),
            (.finished, .warning), (.fullReview(target, approvalID: "a"), .error), (.fullReviewFetch(target, approvalID: "a"), .error),
            (.helperRequestRefused, .error), (.helperStartWarning, .error), (.grantRequestGone, .error),
        ]
        for (key, tone) in keys { XCTAssertEqual(key.tone, tone, "\(key)") }
    }

    /// Nothing while unset; the words, wrapping at phone widths, while set; nothing again once dismissed.
    private func assertInline(_ key: CompanionNotice.Key, tone: CompanionNotice.Tone,
                              store given: CompanionStore? = nil,
                              file: StaticString = #filePath, line: UInt = #line) {
        let store = given ?? CompanionStore(service: CompanionPreviewService())
        XCTAssertEqual(key.tone, tone, file: file, line: line)
        let controller = UIHostingController(rootView: CompanionNoticeLabel.at(key, in: store, identifier: "notice"))
        XCTAssertLessThanOrEqual(controller.sizeThatFits(in: CGSize(width: 320, height: 800)).height, 1, "Nothing shows while unset", file: file, line: line)
        store.notices[key] = "Short."
        let short = UIHostingController(rootView: CompanionNoticeLabel.at(key, in: store, identifier: "notice"))
            .sizeThatFits(in: CGSize(width: 320, height: 800))
        XCTAssertGreaterThan(short.height, 1, "The notice shows while set", file: file, line: line)
        store.notices[key] = long
        let wrapped = UIHostingController(rootView: CompanionNoticeLabel.at(key, in: store, identifier: "notice"))
            .sizeThatFits(in: CGSize(width: 320, height: 2_000))
        XCTAssertLessThanOrEqual(wrapped.width, 320, file: file, line: line)
        XCTAssertGreaterThan(wrapped.height, short.height * 2, "Long notices wrap instead of truncating", file: file, line: line)
        store.dismissNotice(key)
        XCTAssertNil(store.notices[key], file: file, line: line)
    }

    private func assertCard(text: String, tone: CompanionNotice.Tone, file: StaticString = #filePath, line: UInt = #line) {
        var dismissed = false
        let card = CompanionNoticeCard(text, tone: tone, dismissLabel: "Dismiss notice", identifier: "card") { dismissed = true }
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
