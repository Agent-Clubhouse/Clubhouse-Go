import XCTest
import SwiftUI
@testable import ClubhouseGo

@MainActor final class CompanionUnicodeFocusTests: XCTestCase {
    private static let drafts = [
        "\u{1F642}", "\u{1F469}\u{200D}\u{1F4BB}", "\u{1F1FA}\u{1F1F3}",
        "\u{1F44D}\u{1F3FD}", "\u{20000}"
    ]

    @MainActor @Observable final class FocusRequest {
        nonisolated deinit {}
        var value = 0
        var dismissals = 0
        var mounted = true
        var appearances = 0
        var disappearances = 0
    }

    private struct Composer: View {
        let store: CompanionStore
        let agent: CompanionAgent
        let request: FocusRequest
        var memory = CompanionComposerMemory()
        var body: some View {
            if request.mounted {
                CompanionConversationComposer(store: store, agent: agent, memory: memory,
                    focusRequests: request.value, confirmCancel: .constant(false), dismissals: request.dismissals)
                    .onAppear { request.appearances += 1 }
                    .onDisappear { request.disappearances += 1 }
            }
        }
    }

    /// No conditional mount wrapper: the outer onAppear must follow the composer's own restore.
    private struct DraftReplacementComposer: View {
        let store: CompanionStore
        let agent: CompanionAgent
        let memory: CompanionComposerMemory
        let request: FocusRequest
        var body: some View {
            CompanionConversationComposer(store: store, agent: agent, memory: memory,
                focusRequests: request.value, confirmCancel: .constant(false), dismissals: request.dismissals)
        }
    }

    /// A typed edit reaches the store at once, but SwiftUI's field commits it through a render; a person's Send tap is
    /// a later event, after that render. Sending in the same turn as `insertText` leaves the field holding the sent
    /// text (#975: it stayed "🙂q" once 10 ms condition polling removed the old ~1 s predicate gap). 250 ms is several
    /// frames even on a loaded hosted simulator, a quarter of the gap that always held.
    private func renderTypedEdit() async throws {
        try await Task.sleep(for: .milliseconds(250))
    }

    private func findInput(_ view: UIView) -> UITextView? {
        (view as? UITextView) ?? view.subviews.lazy.compactMap(findInput).first
    }

    func testRemountedComposerReplacesRestoredGraphemeSelection() async throws {
        for grapheme in Self.drafts {
            let draft = "a" + grapheme + "b"
            try await exerciseRemount(draft: draft, savedDraft: draft,
                bookmark: .init(lowerUTF16: 1, upperUTF16: 1 + grapheme.utf16.count),
                expectedSelection: NSRange(location: 1, length: grapheme.utf16.count), expectedEdit: "aqb")
        }
    }

    func testRemountedComposerDropsSelectionWhenDraftBytesChanged() async throws {
        for (saved, current) in [("a\u{1F642}b", "\u{1F469}\u{200D}\u{1F4BB}"), ("a\u{E9}b", "ae\u{301}b")] {
            try await exerciseRemount(draft: current, savedDraft: saved,
                bookmark: .init(lowerUTF16: 1, upperUTF16: 3),
                expectedSelection: NSRange(location: current.utf16.count, length: 0), expectedEdit: current + "q")
        }
    }

    func testRemountedComposerRestoresInsertionPoint() async throws {
        let draft = "a\u{1F642}b"
        try await exerciseRemount(draft: draft, savedDraft: draft,
            bookmark: .init(lowerUTF16: 1, upperUTF16: 1),
            expectedSelection: NSRange(location: 1, length: 0), expectedEdit: "aq\u{1F642}b")
    }

    func testRestorationDoesNotOverrideSubsequentUserCaretOnRefocus() async throws {
        let draft = "a\u{1F642}b"
        try await exerciseRemount(draft: draft, savedDraft: draft,
            bookmark: .init(lowerUTF16: 1, upperUTF16: 3),
            expectedSelection: NSRange(location: 1, length: 2), expectedEdit: "q" + draft, userCaret: 0)
    }

    func testDraftChangedAfterBookmarkRestoreBeforeNativeMountPreservesGraphemeBytes() async throws {
        for changed in Self.drafts {
            try await exerciseDraftChangeDuringMount(saved: "a\u{1F642}b", changed: changed,
                bookmark: .init(lowerUTF16: 1, upperUTF16: 3))
        }
    }

    func testDraftChangedAfterInsertionPointRestoreBeforeNativeMountPreservesGraphemeBytes() async throws {
        try await exerciseDraftChangeDuringMount(saved: "a\u{1F642}b", changed: "\u{1F469}\u{200D}\u{1F4BB}",
            bookmark: .init(lowerUTF16: 1, upperUTF16: 1))
    }

    func testUserCaretAfterMidMountDraftReplacementRemainsAuthoritative() async throws {
        try await exerciseDraftChangeDuringMount(saved: "a\u{1F642}b", changed: "\u{1F469}\u{200D}\u{1F4BB}",
            bookmark: .init(lowerUTF16: 1, upperUTF16: 3), userCaret: 0)
    }

    private func exerciseDraftChangeDuringMount(saved: String, changed: String, bookmark: CompanionComposerSelection,
                                                userCaret: Int? = nil) async throws {
        let service = UnicodeService()
        let store = CompanionStore(service: service)
        let hosts = CompanionPreviewService.hosts(now: .now)
        let target = CompanionPreviewService.target
        store.apply(.hosts(hosts))
        await store.load(target)
        store.drafts[target] = saved
        let agent = try XCTUnwrap(hosts[0].agent(for: target))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let request = FocusRequest()
        let memory = CompanionComposerMemory()
        memory.selection = bookmark
        memory.selectionDraft = saved
        let appeared = expectation(description: "Draft replaced after the bookmark was consumed")
        window.frame = scene.screen.bounds
        window.rootViewController = UIHostingController(rootView:
            DraftReplacementComposer(store: store, agent: agent, memory: memory, request: request)
                .onAppear {
                    XCTAssertNil(memory.selectionDraft, "Exercise the gap after restoration, not a mismatched saved bookmark")
                    store.drafts[target] = changed
                    appeared.fulfill()
                })
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.shutdown()
        }
        await fulfillment(of: [appeared], timeout: 5)
        await waitForCondition(timeout: 5) {
            self.findInput(window).map { $0.text.utf8.elementsEqual(changed.utf8) } == true
        }
        let input = try XCTUnwrap(findInput(window))
        request.value += 1
        await waitForCondition(timeout: 5) { input.isFirstResponder }
        XCTAssertEqual(input.selectedRange, NSRange(location: changed.utf16.count, length: 0),
                       "A retired bookmark must not select inside the replacement draft: \(Array(changed.utf8))")
        if let userCaret {
            input.selectedRange = NSRange(location: userCaret, length: 0)
            input.delegate?.textViewDidChangeSelection?(input)
            request.dismissals += 1
            await waitForCondition(timeout: 5) { !input.isFirstResponder }
            request.value += 1
            await waitForCondition(timeout: 5) { input.isFirstResponder }
            XCTAssertEqual(input.selectedRange, NSRange(location: userCaret, length: 0))
        }
        input.insertText("q")
        let expected = userCaret == 0 ? "q" + changed : changed + "q"
        await waitForCondition(timeout: 5) {
            (store.drafts[target] ?? "").utf8.elementsEqual(expected.utf8)
        }
        XCTAssertEqual(Array(input.text.utf8), Array(expected.utf8))
        XCTAssertEqual(Array((store.drafts[target] ?? "").utf8), Array(expected.utf8))
        await store.sendDraft(to: target)
        XCTAssertEqual(service.requests.count, 1)
        XCTAssertEqual(Array(try XCTUnwrap(service.requests.first).text.utf8), Array(expected.utf8))
    }

    private func exerciseRemount(draft: String, savedDraft: String, bookmark: CompanionComposerSelection,
                                 expectedSelection: NSRange, expectedEdit: String, userCaret: Int? = nil) async throws {
        let service = UnicodeService()
        let store = CompanionStore(service: service)
        let hosts = CompanionPreviewService.hosts(now: .now)
        let target = CompanionPreviewService.target
        store.apply(.hosts(hosts))
        await store.load(target)
        store.drafts[target] = draft
        let agent = try XCTUnwrap(hosts[0].agent(for: target))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let request = FocusRequest()
        let memory = CompanionComposerMemory()
        let controller = UIHostingController(rootView: Composer(store: store, agent: agent, request: request, memory: memory))
        window.frame = scene.screen.bounds
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
            store.shutdown()
        }
        await waitForCondition(timeout: 5) {
            request.appearances == 1 && self.findInput(window) != nil
        }
        let original = try XCTUnwrap(findInput(window))
        request.mounted = false
        await waitForCondition(timeout: 5) {
            request.disappearances == 1 && original.window == nil
        }
        memory.selection = bookmark
        memory.selectionDraft = savedDraft
        request.mounted = true
        await waitForCondition(timeout: 5) {
            request.appearances == 2 && self.findInput(window) != nil
        }
        controller.view.layoutIfNeeded()
        let input = try XCTUnwrap(findInput(window))
        XCTAssertFalse(input === original, "Restoration must exercise a new native field")
        XCTAssertEqual(Array(input.text.utf8), Array(draft.utf8))
        XCTAssertEqual(input.selectedRange, expectedSelection, "Restore after native creation, before focus")
        request.value += 1
        await waitForCondition(timeout: 5) { input.isFirstResponder }
        XCTAssertEqual(input.selectedRange, expectedSelection)
        if let userCaret {
            input.selectedRange = NSRange(location: userCaret, length: 0)
            input.delegate?.textViewDidChangeSelection?(input)
            request.dismissals += 1
            await waitForCondition(timeout: 5) { !input.isFirstResponder }
            request.value += 1
            await waitForCondition(timeout: 5) { input.isFirstResponder }
            XCTAssertEqual(input.selectedRange, NSRange(location: userCaret, length: 0))
        }
        input.insertText("q")
        await waitForCondition(timeout: 5) { store.drafts[target] != draft }
        XCTAssertEqual(Array(input.text.utf8), Array(expectedEdit.utf8))
        XCTAssertEqual(Array((store.drafts[target] ?? "").utf8), Array(expectedEdit.utf8))
        await store.sendDraft(to: target)
        XCTAssertEqual(service.requests.count, 1)
        XCTAssertEqual(Array(try XCTUnwrap(service.requests.first).text.utf8), Array(expectedEdit.utf8))
    }

    func testAppComposerFocusRequestPreservesNonBMPDraftsDuringNativeInsertion() async throws {
        for draft in Self.drafts {
            let service = UnicodeService()
            let store = CompanionStore(service: service)
            let hosts = CompanionPreviewService.hosts(now: .now)
            let target = CompanionPreviewService.target
            store.apply(.hosts(hosts))
            await store.load(target)
            store.drafts[target] = draft
            let agent = try XCTUnwrap(hosts[0].agent(for: target))
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let previousWindow = scene.windows.first(where: \.isKeyWindow)
            let window = UIWindow(windowScene: scene)
            let request = FocusRequest()
            let appeared = expectation(description: "The real composer appeared")
            let controller = UIHostingController(rootView: Composer(store: store, agent: agent, request: request)
                .onAppear { appeared.fulfill() })
            window.frame = scene.screen.bounds
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
                previousWindow?.makeKey()
                store.shutdown()
            }
            await fulfillment(of: [appeared], timeout: 5)
            controller.view.layoutIfNeeded()
            let input = try XCTUnwrap(findInput(window))
            XCTAssertEqual(Array(input.text.utf8), Array(draft.utf8))
            request.value += 1
            await waitForCondition(timeout: 5) { input.isFirstResponder }
            XCTAssertEqual(input.selectedRange, NSRange(location: draft.utf16.count, length: 0))
            input.insertText("q")
            await waitForCondition(timeout: 5) { store.drafts[target] == draft + "q" }
            XCTAssertEqual(Array(input.text.utf8), Array((draft + "q").utf8))
            XCTAssertEqual(Array((store.drafts[target] ?? "").utf8), Array((draft + "q").utf8))
            try await renderTypedEdit()
            await store.sendDraft(to: target)
            XCTAssertEqual(service.requests.count, 1)
            XCTAssertEqual(Array(try XCTUnwrap(service.requests.first).text.utf8), Array((draft + "q").utf8))
            await waitForCondition(timeout: 5) { input.text.isEmpty }
            XCTAssertTrue(input.isFirstResponder, "Send retains the existing editing focus")
            input.insertText(draft)
            await waitForCondition(timeout: 5) { store.drafts[target] == draft }
            XCTAssertEqual(Array(input.text.utf8), Array(draft.utf8))
            XCTAssertEqual(Array((store.drafts[target] ?? "").utf8), Array(draft.utf8))
            try await renderTypedEdit()
            await store.sendDraft(to: target)
            XCTAssertEqual(service.requests.count, 2)
            XCTAssertEqual(Array(try XCTUnwrap(service.requests.last).text.utf8), Array(draft.utf8))
            await waitForCondition(timeout: 5) { input.text.isEmpty }
            let selectionDraft = "a" + draft + "b"
            input.insertText(selectionDraft)
            await waitForCondition(timeout: 5) { store.drafts[target] == selectionDraft }
            input.selectedRange = NSRange(location: 1, length: draft.utf16.count)
            input.delegate?.textViewDidChangeSelection?(input)
            request.dismissals += 1
            await waitForCondition(timeout: 5) { !input.isFirstResponder }
            request.value += 1
            await waitForCondition(timeout: 5) { input.isFirstResponder }
            XCTAssertEqual(input.selectedRange, NSRange(location: 1, length: draft.utf16.count),
                "A user-placed grapheme selection survives programmatic refocus")
            input.insertText("q")
            await waitForCondition(timeout: 5) { store.drafts[target] == "aqb" }
            XCTAssertEqual(Array(input.text.utf8), Array("aqb".utf8))
            XCTAssertEqual(Array((store.drafts[target] ?? "").utf8), Array("aqb".utf8))
        }
    }
}

@MainActor private final class UnicodeService: CompanionService {
    nonisolated deinit {}
    var requests: [CompanionSendRequest] = []
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory { .init(items: [], lastSequence: 0) }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt {
        requests.append(request)
        return .init(clientCommandID: request.clientCommandID)
    }
    func upload(_ image: CompanionImageAttachment, target: CompanionTarget) async throws -> String { image.id }
    func reconnect(hostID: String) async {}
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt {
        throw CompanionServiceError.unavailable("Synthetic Unicode service does not spawn agents.")
    }
}
