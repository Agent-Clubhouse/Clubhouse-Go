import XCTest
import SwiftUI
@testable import ClubhouseGo

@MainActor final class CompanionKeyboardObservationTests: XCTestCase {
    func testNativeKeyboardTransitionsKeepTranscriptQuiet() async throws {
        try await exercise(size: .large)
    }

    func testAccessibilityKeyboardConsumersAndChatSwitch() async throws {
        try await exercise(size: .accessibility1)
    }

    private func exercise(size: DynamicTypeSize) async throws {
        let service = CompanionPreviewService(showsDispatcher: true)
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.dispatcherTarget
        var hosts = CompanionPreviewService.hosts(now: .now, dispatcher: true)
        hosts[0].projects[0].agents[0].status = .approval
        store.apply(.hosts(hosts)); await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        let other = try XCTUnwrap(hosts[0].projects[0].agents.first)
        let items: [CompanionTimelineItem] = (0..<100).map {
            .message(.init(id: "keyboard-\($0)", role: .assistant, text: "Settled **history** with a content link https://example.com."))
        }
        store.apply(.timeline(target, items: items, sequence: 5_000, reset: true, sessionID: "keyboard"))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        var counts: [String: Int] = [:]
        var menuValues: [Bool] = [], headerValues: [Bool] = []
        let oldBody = CompanionConversationBuildProbe.record
        let oldChrome = CompanionConversationBuildProbe.recordChrome
        let oldPreviews = CompanionConversationBuildProbe.recordContentPreviews
        let oldKeyboard = CompanionConversationBuildProbe.recordKeyboardConsumer
        CompanionConversationBuildProbe.record = { kind, current in
            if current == target { counts[kind == .body ? "conversation" : "timeline", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordContentPreviews = { current in
            if current == target { counts["previews", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordChrome = { kind, current in
            if current == target { counts[String(describing: kind), default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordKeyboardConsumer = { kind, _, value in
            switch kind {
            case .menus: menuValues.append(value)
            case .header: headerValues.append(value)
            }
        }
        let controller = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active).environment(\.dynamicTypeSize, size))
        window.frame = scene.screen.bounds; window.rootViewController = controller; window.makeKeyAndVisible()
        defer {
            window.endEditing(true)
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
            CompanionConversationBuildProbe.record = oldBody
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordContentPreviews = oldPreviews
            CompanionConversationBuildProbe.recordKeyboardConsumer = oldKeyboard
            store.stop()
        }
        func settle() async throws {
            var last: [String: Int] = [:], quiet = 0
            for _ in 0..<150 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                quiet = last == counts ? quiet + 1 : 0
                last = counts
                if quiet >= 20 { return }
            }
            XCTFail("Keyboard fixture did not settle")
        }
        func input(in view: UIView) -> UITextView? {
            (view as? UITextView) ?? view.subviews.lazy.compactMap { input(in: $0) }.first
        }
        func assertQuiet(_ phase: String) {
            print("KEYBOARD_OBSERVATION size=\(size) phase=\(phase) counts=\(counts)")
            for key in ["conversation", "timeline", "previews", "pendingDecisions"] {
                XCTAssertEqual(counts[key, default: 0], 0, "\(phase): \(key) must stay quiet")
            }
        }
        try await settle()
        for key in ["conversation", "timeline", "previews", "grantFooter", "pendingDecisions"] {
            XCTAssertGreaterThan(counts[key, default: 0], 0, "Mounted positive control: \(key)")
        }
        XCTAssertFalse(menuValues.isEmpty)
        XCTAssertFalse(headerValues.isEmpty)
        let editor = try XCTUnwrap(input(in: window))
        for repeatIndex in 1...2 {
            counts = [:]; menuValues = []; headerValues = []
            let shown = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil)
            XCTAssertTrue(editor.becomeFirstResponder())
            await fulfillment(of: [shown], timeout: 10)
            try await settle()
            XCTAssertTrue(editor.isFirstResponder)
            assertQuiet("show-\(repeatIndex)")
            XCTAssertTrue(menuValues.contains(true), "Menu placement observes keyboard show")
            if size.isAccessibilitySize { XCTAssertTrue(headerValues.contains(true), "Large-text banner compacts") }
            XCTAssertGreaterThan(counts["grantFooter", default: 0], 0, "Footer responds to native available room")

            counts = [:]; menuValues = []; headerValues = []
            let hidden = expectation(forNotification: UIResponder.keyboardDidHideNotification, object: nil)
            XCTAssertTrue(editor.resignFirstResponder())
            await fulfillment(of: [hidden], timeout: 10)
            try await settle()
            assertQuiet("hide-\(repeatIndex)")
            XCTAssertTrue(menuValues.contains(false), "Menu placement observes keyboard hide")
            if size.isAccessibilitySize { XCTAssertTrue(headerValues.contains(false), "Large-text banner expands") }
        }

        // Hardware focus is not software-keyboard visibility. A frame-only change (rotation/interactive
        // movement) must not publish another visibility transition or rebuild the transcript.
        counts = [:]; menuValues = []
        NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        try await settle()
        assertQuiet("frame-only")
        XCTAssertTrue(menuValues.isEmpty)

        // A newly mounted chat must inherit an already-visible keyboard, without waiting for another show.
        NotificationCenter.default.post(name: UIResponder.keyboardWillShowNotification, object: nil)
        try await settle()
        menuValues = []
        controller.rootView = NavigationStack {
            CompanionConversationView(store: store, agent: other)
        }.environment(\.scenePhase, .active).environment(\.dynamicTypeSize, size)
        try await settle()
        XCTAssertTrue(menuValues.contains(true), "New chat inherits live keyboard state")
        NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: nil)
        try await settle()
        XCTAssertEqual(menuValues.last, false)
    }
}
