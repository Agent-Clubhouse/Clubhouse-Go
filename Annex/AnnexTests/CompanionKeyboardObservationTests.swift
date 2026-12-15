import XCTest
import SwiftUI
import Combine
@testable import ClubhouseGo

@MainActor final class CompanionKeyboardObservationTests: XCTestCase {
    func testAKeyboardAlreadyVisibleBeforeFirstChatConsumerAttaches() async throws {
        try await exerciseColdAttachment(duringTransition: false)
    }

    func testFirstChatAttachesDuringKeyboardShow() async throws {
        try await exerciseColdAttachment(duringTransition: true)
    }

    private func exerciseColdAttachment(duringTransition: Bool) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let nonChat = UIViewController()
        let field = UITextField(frame: CGRect(x: 20, y: 100, width: 250, height: 44))
        nonChat.view.addSubview(field)
        window.frame = scene.screen.bounds; window.rootViewController = nonChat; window.makeKeyAndVisible()
        let oldKeyboard = CompanionConversationBuildProbe.recordKeyboardConsumer
        let store = CompanionStore(service: CompanionPreviewService(showsDispatcher: true))
        let target = CompanionPreviewService.dispatcherTarget
        let hosts = CompanionPreviewService.hosts(now: .now, dispatcher: true)
        store.apply(.hosts(hosts)); await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        var menuValues: [Bool] = []
        var didShow = false
        var mountedBeforeDidShow: Bool?
        var attachToken: NSObjectProtocol?
        let didShowToken = NotificationCenter.default.addObserver(forName: UIResponder.keyboardDidShowNotification,
            object: nil, queue: .main) { _ in MainActor.assumeIsolated { didShow = true } }
        defer {
            if let attachToken { NotificationCenter.default.removeObserver(attachToken) }
            NotificationCenter.default.removeObserver(didShowToken)
            window.endEditing(true); window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
            CompanionConversationBuildProbe.recordKeyboardConsumer = oldKeyboard
            store.stop()
        }
        CompanionConversationBuildProbe.recordKeyboardConsumer = { kind, current, value in
            if current == target, case .menus = kind { menuValues.append(value) }
        }
        func mountChat() {
            guard mountedBeforeDidShow == nil else { return }
            mountedBeforeDidShow = !didShow
            let chat = UIHostingController(rootView: NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active))
            // Keep the non-chat field attached and focused while the first chat mounts above it.
            nonChat.addChild(chat); nonChat.view.addSubview(chat.view)
            chat.view.frame = nonChat.view.bounds; chat.didMove(toParent: nonChat)
        }
        if duringTransition {
            attachToken = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillShowNotification,
                object: nil, queue: .main) { _ in MainActor.assumeIsolated { mountChat() } }
        }
        // App initialization starts monitoring before any chat/menu consumer exists.
        let shown = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil)
        XCTAssertTrue(field.becomeFirstResponder())
        await fulfillment(of: [shown], timeout: 10)
        XCTAssertTrue(CompanionKeyboardVisibility.shared.isVisible)
        if !duringTransition { mountChat() }
        for _ in 0..<50 where menuValues.last != true {
            window.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(mountedBeforeDidShow, duringTransition, "The fixture exercises the requested native transition phase")
        XCTAssertEqual(menuValues.last, true, "Attaching during or after show ends with the visible keyboard value")
        if !duringTransition { XCTAssertEqual(menuValues.first, true, "An already-visible keyboard seeds the first body") }
        XCTAssertTrue(field.isFirstResponder)
        let hidden = expectation(forNotification: UIResponder.keyboardDidHideNotification, object: nil)
        XCTAssertTrue(field.resignFirstResponder())
        await fulfillment(of: [hidden], timeout: 10)
    }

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
        var frames: [String: CGRect] = [:]
        let layoutProbe = CompanionLayoutProbe { frames[$0] = $1 }
        var menuValues: [Bool] = [], headerValues: [Bool] = []
        var ownerReceipts = 0
        var ownerReceipt: AnyCancellable?
        func trackOwner() {
            ownerReceipt?.cancel()
            ownerReceipts = 0
            ownerReceipt = CompanionKeyboardVisibility.shared.changes.dropFirst().sink { value in
                XCTAssertEqual(CompanionKeyboardVisibility.shared.isVisible, value, "Publication reads committed source state")
                ownerReceipts += 1
            }
        }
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
        }.environment(\.scenePhase, .active).environment(\.dynamicTypeSize, size).environment(\.companionLayoutProbe, layoutProbe))
        window.frame = scene.screen.bounds; window.rootViewController = controller; window.makeKeyAndVisible()
        defer {
            window.endEditing(true)
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
            CompanionConversationBuildProbe.record = oldBody
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordContentPreviews = oldPreviews
            CompanionConversationBuildProbe.recordKeyboardConsumer = oldKeyboard
            NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: nil)
            ownerReceipt?.cancel()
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
        func assertQuiet(_ phase: String, emptyTray: Bool = true) {
            print("KEYBOARD_OBSERVATION size=\(size) phase=\(phase) counts=\(counts) menus=\(menuValues) header=\(headerValues) visible=\(CompanionKeyboardVisibility.shared.isVisible)")
            for key in ["conversation", "timeline", "previews"] + (emptyTray ? ["pendingDecisions"] : []) {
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
        let endKey = "\(target.agentID)/companion-transcript-end"
        let closedEndHeight = try XCTUnwrap(frames[endKey]).height
        for repeatIndex in 1...2 {
            counts = [:]; menuValues = []; headerValues = []
            trackOwner()
            let shown = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil)
            XCTAssertTrue(editor.becomeFirstResponder())
            await fulfillment(of: [shown], timeout: 10)
            try await settle()
            XCTAssertTrue(editor.isFirstResponder)
            XCTAssertEqual(ownerReceipts, 1, "The owner publishes native show once")
            assertQuiet("show-\(repeatIndex)")
            XCTAssertTrue(menuValues.contains(true), "Menu placement observes keyboard show")
            if size.isAccessibilitySize {
                XCTAssertTrue(headerValues.contains(true), "Large-text banner compacts")
                XCTAssertLessThan(try XCTUnwrap(frames[endKey]).height, closedEndHeight,
                                  "The end spacer still caps itself to the smaller accessibility viewport")
            }
            XCTAssertGreaterThan(counts["grantFooter", default: 0], 0, "Footer responds to native available room")

            counts = [:]; menuValues = []; headerValues = []
            trackOwner()
            let hidden = expectation(forNotification: UIResponder.keyboardDidHideNotification, object: nil)
            XCTAssertTrue(editor.resignFirstResponder())
            await fulfillment(of: [hidden], timeout: 10)
            try await settle()
            assertQuiet("hide-\(repeatIndex)")
            XCTAssertEqual(ownerReceipts, 1, "The owner publishes native hide once")
            XCTAssertTrue(menuValues.contains(false), "Menu placement observes keyboard hide")
            if size.isAccessibilitySize {
                XCTAssertTrue(headerValues.contains(false), "Large-text banner expands")
                XCTAssertEqual(try XCTUnwrap(frames[endKey]).height, closedEndHeight, accuracy: 0.5,
                               "The end spacer restores its roomy height")
            }
        }

        // The empty mounted sheet host must acquire real fit inputs when a request arrives during editing.
        let shownForRequest = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil)
        XCTAssertTrue(editor.becomeFirstResponder())
        await fulfillment(of: [shownForRequest], timeout: 10)
        try await settle()
        counts = [:]
        var approval = CompanionApproval(id: "keyboard-request", toolName: "Edit", summary: "Request arriving while editing",
            options: [.init(id: "allow", label: "Allow once", kind: .allowOnce)])
        store.apply(.upsert(target, .approval(approval), sequence: 5_001))
        try await settle()
        XCTAssertGreaterThan(counts["pendingDecisions", default: 0], 0, "New request renders in the previously empty tray")
        let tray = try XCTUnwrap(frames["\(target.agentID)/companion-pinned-decision"])
        XCTAssertGreaterThanOrEqual(tray.height, 44, "The new request has real controls, not an empty fit budget")
        XCTAssertLessThanOrEqual(tray.maxY, editor.convert(editor.bounds, to: window).minY + 1)
        XCTAssertTrue(editor === input(in: window) && editor.isFirstResponder, "Request arrival preserves the native editor")
        counts = [:]
        let hiddenWithRequest = expectation(forNotification: UIResponder.keyboardDidHideNotification, object: nil)
        XCTAssertTrue(editor.resignFirstResponder())
        await fulfillment(of: [hiddenWithRequest], timeout: 10)
        try await settle()
        assertQuiet("hide-with-request", emptyTray: false)
        XCTAssertGreaterThan(counts["pendingDecisions", default: 0], 0, "Nonempty tray expands with its real budget")
        counts = [:]
        let shownWithRequest = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil)
        XCTAssertTrue(editor.becomeFirstResponder())
        await fulfillment(of: [shownWithRequest], timeout: 10)
        try await settle()
        assertQuiet("show-with-request", emptyTray: false)
        XCTAssertGreaterThan(counts["pendingDecisions", default: 0], 0, "Nonempty tray compacts with its real budget")
        let compactTray = try XCTUnwrap(frames["\(target.agentID)/companion-pinned-decision"])
        XCTAssertGreaterThanOrEqual(compactTray.height, 44)
        XCTAssertLessThanOrEqual(compactTray.maxY, editor.convert(editor.bounds, to: window).minY + 1)
        approval.resolution = .allowed
        store.apply(.upsert(target, .approval(approval), sequence: 5_002))
        try await settle()
        counts = [:]
        let hiddenAfterRequest = expectation(forNotification: UIResponder.keyboardDidHideNotification, object: nil)
        XCTAssertTrue(editor.resignFirstResponder())
        await fulfillment(of: [hiddenAfterRequest], timeout: 10)
        try await settle()
        assertQuiet("hide-after-emptying-tray")

        // Hardware focus is not software-keyboard visibility. A frame-only change (rotation/interactive
        // movement) must not publish another visibility transition or rebuild the transcript.
        counts = [:]; menuValues = []
        NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        try await settle()
        assertQuiet("frame-only")
        XCTAssertTrue(menuValues.isEmpty)

        // A newly mounted chat must inherit an already-visible keyboard, without waiting for another show.
        let shownForSwitch = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil)
        XCTAssertTrue(editor.becomeFirstResponder())
        await fulfillment(of: [shownForSwitch], timeout: 10)
        try await settle()
        menuValues = []
        controller.rootView = NavigationStack {
            CompanionConversationView(store: store, agent: other)
        }.environment(\.scenePhase, .active).environment(\.dynamicTypeSize, size).environment(\.companionLayoutProbe, layoutProbe)
        try await settle()
        XCTAssertTrue(menuValues.contains(true), "New chat inherits live keyboard state")
        let switchedEditor = try XCTUnwrap(input(in: window))
        XCTAssertTrue(switchedEditor.isFirstResponder, "Switching the chat keeps the native keyboard open")
        let hiddenAfterSwitch = expectation(forNotification: UIResponder.keyboardDidHideNotification, object: nil)
        XCTAssertTrue(switchedEditor.resignFirstResponder())
        await fulfillment(of: [hiddenAfterSwitch], timeout: 10)
        try await settle()
        XCTAssertEqual(menuValues.last, false)
    }
}
