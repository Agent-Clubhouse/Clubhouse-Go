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

    /// Observed composer evidence, from the DEBUG probes the product already exposes for hosted focus regressions.
    /// A person's next keystroke, focus change or Send always follows SwiftUI committing the previous one; a test that
    /// acts within the same frame can race it. Two such races surfaced once 10 ms condition polling replaced the ~1 s
    /// predicate gap that had always hidden them (#975): a dismissal right after a focus request was dropped before
    /// the composer's FocusState committed, and a Send in the same turn as `insertText` left the field holding the
    /// sent text. So focus steps wait for the committed FocusState and typed edits for the composer's re-render.
    @MainActor private final class ComposerEvidence {
        /// The composer's committed FocusState: set on appear, cleared on disappear, updated on each change.
        var focused: Bool?
        var renders = 0
    }
    private var evidence = ComposerEvidence()
    private var previousFocusProbe: ((CompanionComposerFocusProbe.Event, CompanionTarget, Bool) -> Void)?
    private var previousChromeProbe: ((CompanionConversationBuildProbe.ChromeKind, CompanionTarget) -> Void)?

    override func setUp() async throws {
        try await super.setUp()
        let evidence = ComposerEvidence()
        self.evidence = evidence
        previousFocusProbe = CompanionComposerFocusProbe.record
        previousChromeProbe = CompanionConversationBuildProbe.recordChrome
        CompanionComposerFocusProbe.record = { event, _, focused in
            switch event {
            case .appeared, .focusChanged: evidence.focused = focused
            case .disappeared: evidence.focused = nil
            default: break
            }
        }
        CompanionConversationBuildProbe.recordChrome = { kind, _ in if kind == .composer { evidence.renders += 1 } }
    }

    override func tearDown() async throws {
        CompanionComposerFocusProbe.record = previousFocusProbe
        CompanionConversationBuildProbe.recordChrome = previousChromeProbe
        try await super.tearDown()
    }

    /// A requested focus or dismissal has landed only when UIKit's first responder and SwiftUI's FocusState agree.
    private func waitForFocus(_ focused: Bool, of input: UITextView, file: StaticString = #filePath, line: UInt = #line) async {
        let evidence = evidence
        await waitForCondition(timeout: 5, "composer focus \(focused) committed", file: file, line: line) {
            input.isFirstResponder == focused && evidence.focused == focused
        }
    }

    /// Types like the keyboard, then waits for the store to hold the edit and for a composer render that follows it.
    /// The binding setter runs synchronously inside `insertText`, so any later render reflects the edit.
    private func type(_ text: String, into input: UITextView, file: StaticString = #filePath, line: UInt = #line,
                      until condition: @MainActor () -> Bool) async {
        let evidence = evidence, rendersBefore = evidence.renders
        input.insertText(text)
        await waitForCondition(timeout: 5, "typed edit stored and rendered", file: file, line: line) {
            condition() && evidence.renders > rendersBefore
        }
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
        await waitForFocus(true, of: input)
        XCTAssertEqual(input.selectedRange, NSRange(location: changed.utf16.count, length: 0),
                       "A retired bookmark must not select inside the replacement draft: \(Array(changed.utf8))")
        if let userCaret {
            input.selectedRange = NSRange(location: userCaret, length: 0)
            input.delegate?.textViewDidChangeSelection?(input)
            request.dismissals += 1
            await waitForFocus(false, of: input)
            request.value += 1
            await waitForFocus(true, of: input)
            XCTAssertEqual(input.selectedRange, NSRange(location: userCaret, length: 0))
        }
        let expected = userCaret == 0 ? "q" + changed : changed + "q"
        await type("q", into: input) { (store.drafts[target] ?? "").utf8.elementsEqual(expected.utf8) }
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
        await waitForFocus(true, of: input)
        XCTAssertEqual(input.selectedRange, expectedSelection)
        if let userCaret {
            input.selectedRange = NSRange(location: userCaret, length: 0)
            input.delegate?.textViewDidChangeSelection?(input)
            request.dismissals += 1
            await waitForFocus(false, of: input)
            request.value += 1
            await waitForFocus(true, of: input)
            XCTAssertEqual(input.selectedRange, NSRange(location: userCaret, length: 0))
        }
        await type("q", into: input) { store.drafts[target] != draft }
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
            await waitForFocus(true, of: input)
            XCTAssertEqual(input.selectedRange, NSRange(location: draft.utf16.count, length: 0))
            await type("q", into: input) { store.drafts[target] == draft + "q" }
            XCTAssertEqual(Array(input.text.utf8), Array((draft + "q").utf8))
            XCTAssertEqual(Array((store.drafts[target] ?? "").utf8), Array((draft + "q").utf8))
            await store.sendDraft(to: target)
            XCTAssertEqual(service.requests.count, 1)
            XCTAssertEqual(Array(try XCTUnwrap(service.requests.first).text.utf8), Array((draft + "q").utf8))
            await waitForCondition(timeout: 5) { input.text.isEmpty }
            XCTAssertTrue(input.isFirstResponder, "Send retains the existing editing focus")
            await type(draft, into: input) { store.drafts[target] == draft }
            XCTAssertEqual(Array(input.text.utf8), Array(draft.utf8))
            XCTAssertEqual(Array((store.drafts[target] ?? "").utf8), Array(draft.utf8))
            await store.sendDraft(to: target)
            XCTAssertEqual(service.requests.count, 2)
            XCTAssertEqual(Array(try XCTUnwrap(service.requests.last).text.utf8), Array(draft.utf8))
            await waitForCondition(timeout: 5) { input.text.isEmpty }
            let selectionDraft = "a" + draft + "b"
            await type(selectionDraft, into: input) { store.drafts[target] == selectionDraft }
            input.selectedRange = NSRange(location: 1, length: draft.utf16.count)
            input.delegate?.textViewDidChangeSelection?(input)
            request.dismissals += 1
            await waitForFocus(false, of: input)
            request.value += 1
            await waitForFocus(true, of: input)
            XCTAssertEqual(input.selectedRange, NSRange(location: 1, length: draft.utf16.count),
                "A user-placed grapheme selection survives programmatic refocus")
            await type("q", into: input) { store.drafts[target] == "aqb" }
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
