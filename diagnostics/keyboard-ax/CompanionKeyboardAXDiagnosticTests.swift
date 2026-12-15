import XCTest
import SwiftUI
import Combine
@testable import ClubhouseGo

// Diagnostic-only: receipts do not call XCTest until all focus phases complete.
@MainActor final class CompanionKeyboardAXDiagnosticTests: XCTestCase {
    func testAXObservation() async throws { try await exercise(size: .accessibility1) }
    func testAXFailureCaptureControl() async throws { try await exercise(size: .accessibility1, injectFailure: true) }
    private func exercise(size: DynamicTypeSize, injectFailure: Bool = false) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let service = CompanionPreviewService(showsDispatcher: true)
        let store = CompanionStore(service: service)
        var hosts = CompanionPreviewService.hosts(now: .now, dispatcher: true)
        // Global build probes can also hear retained presenters from a previous fixture. Give
        // this chat its own host identity, including the worker used by the switch control.
        let hostID = "keyboard-\(UUID().uuidString)"
        hosts[0].id = hostID
        hosts[0].dispatcher?.agent?.id.hostID = hostID
        for project in hosts[0].projects.indices {
            for agent in hosts[0].projects[project].agents.indices {
                hosts[0].projects[project].agents[agent].id.hostID = hostID
            }
        }
        let target = try XCTUnwrap(hosts[0].dispatcher?.agent?.id)
        hosts[0].projects[0].agents[0].status = .approval
        store.apply(.hosts(hosts)); await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        let other = try XCTUnwrap(hosts[0].projects[0].agents.first)
        let items: [CompanionTimelineItem] = (0..<100).map {
            .message(.init(id: "keyboard-\($0)", role: .assistant, text: "Settled **history** with a content link https://example.com."))
        }
        store.apply(.timeline(target, items: items, sequence: 5_000, reset: true, sessionID: "keyboard"))
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        // Appearance is fixed while this fixture changes keyboard state and available room.
        window.overrideUserInterfaceStyle = .light
        var action = "mount"
        var counts: [String: Int] = [:]
        var otherFixturePending = 0
        var frames: [String: CGRect] = [:]
        let layoutProbe = CompanionLayoutProbe { frames[$0] = $1 }
        var menuValues: [Bool] = [], headerValues: [Bool] = []
        var footerAvailable: Double?
        let oldFooterAvailable = CompanionConversationBuildProbe.recordFooterAvailableHeight
        CompanionConversationBuildProbe.recordFooterAvailableHeight = { current, height in
            if current == target {
                if footerAvailable != height { print("KEYBOARD_AX_AVAILABLE t=\(ProcessInfo.processInfo.systemUptime) action=\(action) old=\(String(describing: footerAvailable)) new=\(height)") }
                footerAvailable = height
            }
        }
        defer { CompanionConversationBuildProbe.recordFooterAvailableHeight = oldFooterAvailable }
        let oldFocus = CompanionComposerFocusProbe.record
        CompanionComposerFocusProbe.record = { event, current, focused in
            guard current == target || current == other.id else { return }
            print("KEYBOARD_AX_FOCUS t=\(ProcessInfo.processInfo.systemUptime) action=\(action) event=\(event.rawValue) focused=\(focused) key=\(window.isKeyWindow) app=\(UIApplication.shared.applicationState.rawValue) scene=\(scene.activationState.rawValue)")
        }
        defer { CompanionComposerFocusProbe.record = oldFocus }
        let oldBody = CompanionConversationBuildProbe.record
        let oldChrome = CompanionConversationBuildProbe.recordChrome
        let oldPreviews = CompanionConversationBuildProbe.recordContentPreviews
        CompanionConversationBuildProbe.record = { kind, current in
            if current == target { counts[kind == .body ? "conversation" : "timeline", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordContentPreviews = { current in
            if current == target { counts["previews", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordChrome = { kind, current in
            if current == target { counts[String(describing: kind), default: 0] += 1 }
            else if current == CompanionPreviewService.dispatcherTarget, kind == .pendingDecisions { otherFixturePending += 1 }
        }
        let controller = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active).environment(\.dynamicTypeSize, size).environment(\.colorScheme, .light).environment(\.companionLayoutProbe, layoutProbe))
        // Real focus/notifications still drive visibility. The geometry controls also run with a
        // known viewport reduction, even when the simulator has a hardware keyboard attached.
        let room = KeyboardAXRoomController(hosted: controller)
        window.frame = scene.screen.bounds; window.rootViewController = room; window.makeKeyAndVisible()
        defer {
            window.endEditing(true)
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
            CompanionConversationBuildProbe.record = oldBody
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordContentPreviews = oldPreviews
            NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: nil)
            store.stop()
        }
        var keyboardEnd: CGRect?
        var nativeKeyboardIntersectsWindow = false
        var trackedEditors: [UITextView] = []
        let editingTokens = [UITextView.textDidBeginEditingNotification, UITextView.textDidEndEditingNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                MainActor.assumeIsolated {
                    guard let editor = note.object as? UITextView,
                          editor.window === window || trackedEditors.contains(where: { $0 === editor }) else { return }
                    print("KEYBOARD_AX_NATIVE_FOCUS t=\(ProcessInfo.processInfo.systemUptime) action=\(action) event=\(name.rawValue) editor=\(ObjectIdentifier(editor)) first=\(editor.isFirstResponder) attached=\(editor.window === window) key=\(window.isKeyWindow)")
                }
            }
        }
        defer { editingTokens.forEach(NotificationCenter.default.removeObserver) }
        let roomTokens = [UIResponder.keyboardWillShowNotification, UIResponder.keyboardWillHideNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { room.setKeyboardVisible(name == UIResponder.keyboardWillShowNotification) }
            }
        }
        defer { roomTokens.forEach(NotificationCenter.default.removeObserver) }
        let geometryNotifications = [UIResponder.keyboardWillShowNotification, UIResponder.keyboardDidShowNotification,
            UIResponder.keyboardWillHideNotification, UIResponder.keyboardDidHideNotification,
            UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidChangeFrameNotification]
        let geometryTokens = geometryNotifications.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                MainActor.assumeIsolated {
                    keyboardEnd = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
                    if name == UIResponder.keyboardDidShowNotification, let end = keyboardEnd {
                        nativeKeyboardIntersectsWindow = window.bounds.intersection(
                            window.screen.coordinateSpace.convert(end, to: window)).height > 0.5
                    }
                    print("KEYBOARD_FRAME t=\(ProcessInfo.processInfo.systemUptime) action=\(action) key=\(window.isKeyWindow) app=\(UIApplication.shared.applicationState.rawValue) size=\(size) notification=\(name.rawValue) begin=\(String(describing: note.userInfo?[UIResponder.keyboardFrameBeginUserInfoKey])) end=\(String(describing: keyboardEnd)) window=\(window.bounds) controller=\(controller.view.bounds) safe=\(controller.view.safeAreaInsets)")
                }
            }
        }
        defer { geometryTokens.forEach(NotificationCenter.default.removeObserver) }
        func settle(quietTicks: Int = 16) async throws {
            var last: [String: Int] = [:], quiet = 0
            var lastFrames: [String: CGRect] = [:]
            var lastAvailable: Double?
            for _ in 0..<150 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                // A quiet counter alone can precede the last native layout. Require the actual
                // frame and available-height receipts to stay stable across these layout ticks too.
                quiet = last == counts && lastFrames == frames && lastAvailable == footerAvailable ? quiet + 1 : 0
                last = counts
                lastFrames = frames
                lastAvailable = footerAvailable
                if quiet >= quietTicks { return }
            }
            print("KEYBOARD_AX_UNSETTLED action=\(action)")
        }
        func input(in view: UIView) -> UITextView? {
            (view as? UITextView) ?? view.subviews.lazy.compactMap { input(in: $0) }.first
        }
        func state(_ label: String) {
            let current = input(in: window)
            let stored = trackedEditors.first
            print("KEYBOARD_AX_STATE t=\(ProcessInfo.processInfo.systemUptime) action=\(action) label=\(label) current=\(String(describing: current.map(ObjectIdentifier.init))) first=\(current?.isFirstResponder == true) stored=\(String(describing: stored.map(ObjectIdentifier.init))) storedFirst=\(stored?.isFirstResponder == true) storedAttached=\(stored?.window === window) key=\(window.isKeyWindow) app=\(UIApplication.shared.applicationState.rawValue) scene=\(scene.activationState.rawValue)")
        }
        func assertQuiet(_ phase: String, emptyTray: Bool = true) {
            state(phase)
            let converted = keyboardEnd.map { window.screen.coordinateSpace.convert($0, to: window) }
            let intersection = converted.map { window.bounds.intersection($0) }
            print("KEYBOARD_GEOMETRY controlled=\(room.controlsAvailableRoom) size=\(size) phase=\(phase) footerAvailable=\(String(describing: footerAvailable)) frameScreen=\(String(describing: keyboardEnd)) frameWindow=\(String(describing: converted)) overlap=\(String(describing: intersection)) windowBounds=\(window.bounds) windowFrame=\(window.frame) controllerFrame=\(controller.view.frame) controllerBounds=\(controller.view.bounds) safe=\(controller.view.safeAreaInsets) editor=\(String(describing: input(in: window).map { $0.convert($0.bounds, to: window) })) end=\(String(describing: frames["\(target.agentID)/companion-transcript-end"]))")
            print("KEYBOARD_OBSERVATION size=\(size) phase=\(phase) counts=\(counts) otherFixturePending=\(otherFixturePending) menus=\(menuValues) header=\(headerValues) visible=\(input(in: window)?.isFirstResponder == true)")
            for key in ["conversation", "timeline", "previews"] + (emptyTray ? ["pendingDecisions"] : []) {
                receiptEqual(counts[key, default: 0], 0, "\(phase): \(key) must stay quiet")
            }
        }
        try await settle(quietTicks: 20)
        for key in ["conversation", "timeline", "previews", "grantFooter", "pendingDecisions"] {
            receiptGreaterThan(counts[key, default: 0], 0, "Mounted positive control: \(key)")
        }
        let editor = try XCTUnwrap(input(in: window))
        trackedEditors.append(editor)
        state("mounted")
        let endKey = "\(target.agentID)/companion-transcript-end"
        let closedEndHeight = try XCTUnwrap(frames[endKey]).height
        let closedAvailableHeight = try XCTUnwrap(footerAvailable)
        for repeatIndex in 1...2 {
            // First prove a fixed reduction independent of Simulator settings. The second pair
            // uses native keyboard avoidance when the first real frame intersected the window.
            room.controlsAvailableRoom = repeatIndex == 1 || !nativeKeyboardIntersectsWindow
            counts = [:]; otherFixturePending = 0; menuValues = []; headerValues = []
            action = "show-\(repeatIndex)"
        let shown = note( UIResponder.keyboardDidShowNotification)
            state("before-become"); receiptTrue(editor.becomeFirstResponder()); state("after-become")
            _ = await shown.wait(seconds: 10)
            try await settle()
            receiptTrue(editor.isFirstResponder)
            assertQuiet("show-\(repeatIndex)")
            if injectFailure && repeatIndex == 1 {
                state("before-intentional-XCTest-failure")
                XCTFail("Intentional failure-capture control; not a product acceptance assertion")
                state("after-intentional-XCTest-failure")
            }
            receiptLessThan(try XCTUnwrap(footerAvailable), closedAvailableHeight,
                              "The footer receives less available room while editing")
            if room.controlsAvailableRoom {
                receiptEqual(closedAvailableHeight - (try XCTUnwrap(footerAvailable)),
                               Double(KeyboardAXRoomController.keyboardInset), accuracy: 0.5,
                               "The footer receives the known reduction in available room")
            }
            if size.isAccessibilitySize {
                receiptLessThan(try XCTUnwrap(frames[endKey]).height, closedEndHeight,
                                  "The end spacer still caps itself to the smaller accessibility viewport")
            }
            receiptGreaterThan(counts["grantFooter", default: 0], 0, "Footer responds to native available room")

            counts = [:]; otherFixturePending = 0; menuValues = []; headerValues = []
            action = "hide-\(repeatIndex)"
        let hidden = note( UIResponder.keyboardDidHideNotification)
            state("before-resign"); receiptTrue(editor.resignFirstResponder()); state("after-resign")
            _ = await hidden.wait(seconds: 10)
            try await settle()
            assertQuiet("hide-\(repeatIndex)")
            receiptEqual(try XCTUnwrap(footerAvailable), closedAvailableHeight, accuracy: 0.5,
                           "The footer restores its available room after dismissal")
            if size.isAccessibilitySize {
                receiptEqual(try XCTUnwrap(frames[endKey]).height, closedEndHeight, accuracy: 0.5,
                               "The end spacer restores its roomy height")
            }
        }

        // The empty mounted sheet host must acquire real fit inputs when a request arrives during editing.
        // Keep these geometry controls deterministic even with a hardware keyboard attached.
        room.controlsAvailableRoom = true
        action = "show-for-request"
        let shownForRequest = note( UIResponder.keyboardDidShowNotification)
        state("before-become"); receiptTrue(editor.becomeFirstResponder()); state("after-become")
        _ = await shownForRequest.wait(seconds: 10)
        try await settle()
        counts = [:]; otherFixturePending = 0
        var approval = CompanionApproval(id: "keyboard-request", toolName: "Edit", summary: "Request arriving while editing",
            options: [.init(id: "allow", label: "Allow once", kind: .allowOnce)])
        action = "request-arrival"
        store.apply(.upsert(target, .approval(approval), sequence: 5_001))
        try await settle()
        receiptGreaterThan(counts["pendingDecisions", default: 0], 0, "New request renders in the previously empty tray")
        let tray = try XCTUnwrap(frames["\(target.agentID)/companion-pinned-decision"])
        receiptGreaterThanOrEqual(tray.height, 44, "The new request has real controls, not an empty fit budget")
        receiptLessThanOrEqual(tray.maxY, editor.convert(editor.bounds, to: window).minY + 1)
        receiptTrue(editor === input(in: window) && editor.isFirstResponder, "Request arrival preserves the native editor")
        counts = [:]; otherFixturePending = 0
        action = "hide-with-request"
        let hiddenWithRequest = note( UIResponder.keyboardDidHideNotification)
        state("before-resign"); receiptTrue(editor.resignFirstResponder()); state("after-resign")
        _ = await hiddenWithRequest.wait(seconds: 10)
        try await settle()
        assertQuiet("hide-with-request", emptyTray: false)
        receiptGreaterThan(counts["pendingDecisions", default: 0], 0, "Nonempty tray expands with its real budget")
        counts = [:]; otherFixturePending = 0
        action = "show-with-request"
        let shownWithRequest = note( UIResponder.keyboardDidShowNotification)
        state("before-become"); receiptTrue(editor.becomeFirstResponder()); state("after-become")
        _ = await shownWithRequest.wait(seconds: 10)
        try await settle()
        assertQuiet("show-with-request", emptyTray: false)
        receiptGreaterThan(counts["pendingDecisions", default: 0], 0, "Nonempty tray compacts with its real budget")
        let compactTray = try XCTUnwrap(frames["\(target.agentID)/companion-pinned-decision"])
        receiptGreaterThanOrEqual(compactTray.height, 44)
        receiptLessThanOrEqual(compactTray.maxY, editor.convert(editor.bounds, to: window).minY + 1)
        action = "resolve-request"
        state("before-resolution")
        approval.resolution = .allowed
        store.apply(.upsert(target, .approval(approval), sequence: 5_002))
        try await settle()
        counts = [:]; otherFixturePending = 0
        action = "hide-after-emptying-tray"
        let hiddenAfterRequest = note( UIResponder.keyboardDidHideNotification)
        state("before-resign"); receiptTrue(editor.resignFirstResponder()); state("after-resign")
        _ = await hiddenAfterRequest.wait(seconds: 10)
        try await settle()
        assertQuiet("hide-after-emptying-tray")

        // Hardware focus is not software-keyboard visibility. A frame-only change (rotation/interactive
        // movement) must not publish another visibility transition or rebuild the transcript.
        counts = [:]; otherFixturePending = 0; menuValues = []
        NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        try await settle()
        assertQuiet("frame-only")

        // A newly mounted chat must inherit an already-visible keyboard, without waiting for another show.
        action = "show-for-switch"
        let shownForSwitch = note( UIResponder.keyboardDidShowNotification)
        state("before-become"); receiptTrue(editor.becomeFirstResponder()); state("after-become")
        _ = await shownForSwitch.wait(seconds: 10)
        try await settle()
        menuValues = []
        action = "switch-chat"
        controller.rootView = NavigationStack {
            CompanionConversationView(store: store, agent: other)
        }.environment(\.scenePhase, .active).environment(\.dynamicTypeSize, size).environment(\.colorScheme, .light).environment(\.companionLayoutProbe, layoutProbe)
        try await settle()
        let switchedEditor = try XCTUnwrap(input(in: window))
        trackedEditors.append(switchedEditor)
        state("switched")
        receiptTrue(switchedEditor.isFirstResponder, "Switching the chat keeps the native keyboard open")
        action = "hide-after-switch"
        let hiddenAfterSwitch = note( UIResponder.keyboardDidHideNotification)
        receiptTrue(switchedEditor.resignFirstResponder())
        _ = await hiddenAfterSwitch.wait(seconds: 10)
        try await settle()
    }

    private func note(_ name: Notification.Name) -> KeyboardAXNote { KeyboardAXNote(name: name) }
    private func receiptTrue(_ value: Bool, _ message: String = "") { if !value { print("KEYBOARD_AX_CHECK false \(message)") } }
    private func receiptFalse(_ value: Bool, _ message: String = "") { receiptTrue(!value, message) }
    private func receiptEqual<T: Equatable>(_ a: T, _ b: T, _ message: String = "") { if a != b { print("KEYBOARD_AX_CHECK unequal a=\(a) b=\(b) \(message)") } }
    private func receiptEqual<T: BinaryFloatingPoint>(_ a: T, _ b: T, accuracy: T, _ message: String = "") { if abs(a-b) > accuracy { print("KEYBOARD_AX_CHECK outsideAccuracy a=\(a) b=\(b) \(message)") } }
    private func receiptGreaterThan<T: Comparable>(_ a: T, _ b: T, _ message: String = "") { receiptTrue(a>b, message) }
    private func receiptLessThan<T: Comparable>(_ a: T, _ b: T, _ message: String = "") { receiptTrue(a<b, message) }
    private func receiptGreaterThanOrEqual<T: Comparable>(_ a: T, _ b: T, _ message: String = "") { receiptTrue(a>=b, message) }
    private func receiptLessThanOrEqual<T: Comparable>(_ a: T, _ b: T, _ message: String = "") { receiptTrue(a<=b, message) }
}
@MainActor final class CompanionKeyboardAXStableBannerDiagnosticTests: XCTestCase {
    func testAXStableBanner() async throws { try await exercise(size: .accessibility1) }
    private func exercise(size: DynamicTypeSize, injectFailure: Bool = false) async throws {
        let previousFreeze = CompanionConversationBuildProbe.keyboardAXFreezeBanner
        CompanionConversationBuildProbe.keyboardAXFreezeBanner = true
        defer { CompanionConversationBuildProbe.keyboardAXFreezeBanner = previousFreeze }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let service = CompanionPreviewService(showsDispatcher: true)
        let store = CompanionStore(service: service)
        var hosts = CompanionPreviewService.hosts(now: .now, dispatcher: true)
        // Global build probes can also hear retained presenters from a previous fixture. Give
        // this chat its own host identity, including the worker used by the switch control.
        let hostID = "keyboard-\(UUID().uuidString)"
        hosts[0].id = hostID
        hosts[0].dispatcher?.agent?.id.hostID = hostID
        for project in hosts[0].projects.indices {
            for agent in hosts[0].projects[project].agents.indices {
                hosts[0].projects[project].agents[agent].id.hostID = hostID
            }
        }
        let target = try XCTUnwrap(hosts[0].dispatcher?.agent?.id)
        hosts[0].projects[0].agents[0].status = .approval
        store.apply(.hosts(hosts)); await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        let other = try XCTUnwrap(hosts[0].projects[0].agents.first)
        let items: [CompanionTimelineItem] = (0..<100).map {
            .message(.init(id: "keyboard-\($0)", role: .assistant, text: "Settled **history** with a content link https://example.com."))
        }
        store.apply(.timeline(target, items: items, sequence: 5_000, reset: true, sessionID: "keyboard"))
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        // Appearance is fixed while this fixture changes keyboard state and available room.
        window.overrideUserInterfaceStyle = .light
        var action = "mount"
        var counts: [String: Int] = [:]
        var otherFixturePending = 0
        var frames: [String: CGRect] = [:]
        let layoutProbe = CompanionLayoutProbe { frames[$0] = $1 }
        var menuValues: [Bool] = [], headerValues: [Bool] = []
        var footerAvailable: Double?
        let oldFooterAvailable = CompanionConversationBuildProbe.recordFooterAvailableHeight
        CompanionConversationBuildProbe.recordFooterAvailableHeight = { current, height in
            if current == target {
                if footerAvailable != height { print("KEYBOARD_AX_AVAILABLE t=\(ProcessInfo.processInfo.systemUptime) action=\(action) old=\(String(describing: footerAvailable)) new=\(height)") }
                footerAvailable = height
            }
        }
        defer { CompanionConversationBuildProbe.recordFooterAvailableHeight = oldFooterAvailable }
        let oldFocus = CompanionComposerFocusProbe.record
        CompanionComposerFocusProbe.record = { event, current, focused in
            guard current == target || current == other.id else { return }
            print("KEYBOARD_AX_FOCUS t=\(ProcessInfo.processInfo.systemUptime) action=\(action) event=\(event.rawValue) focused=\(focused) key=\(window.isKeyWindow) app=\(UIApplication.shared.applicationState.rawValue) scene=\(scene.activationState.rawValue)")
        }
        defer { CompanionComposerFocusProbe.record = oldFocus }
        let oldBody = CompanionConversationBuildProbe.record
        let oldChrome = CompanionConversationBuildProbe.recordChrome
        let oldPreviews = CompanionConversationBuildProbe.recordContentPreviews
        CompanionConversationBuildProbe.record = { kind, current in
            if current == target { counts[kind == .body ? "conversation" : "timeline", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordContentPreviews = { current in
            if current == target { counts["previews", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordChrome = { kind, current in
            if current == target { counts[String(describing: kind), default: 0] += 1 }
            else if current == CompanionPreviewService.dispatcherTarget, kind == .pendingDecisions { otherFixturePending += 1 }
        }
        let controller = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active).environment(\.dynamicTypeSize, size).environment(\.colorScheme, .light).environment(\.companionLayoutProbe, layoutProbe))
        // Real focus/notifications still drive visibility. The geometry controls also run with a
        // known viewport reduction, even when the simulator has a hardware keyboard attached.
        let room = KeyboardAXRoomController(hosted: controller)
        window.frame = scene.screen.bounds; window.rootViewController = room; window.makeKeyAndVisible()
        defer {
            window.endEditing(true)
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
            CompanionConversationBuildProbe.record = oldBody
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordContentPreviews = oldPreviews
            NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: nil)
            store.stop()
        }
        var keyboardEnd: CGRect?
        var nativeKeyboardIntersectsWindow = false
        var trackedEditors: [UITextView] = []
        let editingTokens = [UITextView.textDidBeginEditingNotification, UITextView.textDidEndEditingNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                MainActor.assumeIsolated {
                    guard let editor = note.object as? UITextView,
                          editor.window === window || trackedEditors.contains(where: { $0 === editor }) else { return }
                    print("KEYBOARD_AX_NATIVE_FOCUS t=\(ProcessInfo.processInfo.systemUptime) action=\(action) event=\(name.rawValue) editor=\(ObjectIdentifier(editor)) first=\(editor.isFirstResponder) attached=\(editor.window === window) key=\(window.isKeyWindow)")
                }
            }
        }
        defer { editingTokens.forEach(NotificationCenter.default.removeObserver) }
        let roomTokens = [UIResponder.keyboardWillShowNotification, UIResponder.keyboardWillHideNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { room.setKeyboardVisible(name == UIResponder.keyboardWillShowNotification) }
            }
        }
        defer { roomTokens.forEach(NotificationCenter.default.removeObserver) }
        let geometryNotifications = [UIResponder.keyboardWillShowNotification, UIResponder.keyboardDidShowNotification,
            UIResponder.keyboardWillHideNotification, UIResponder.keyboardDidHideNotification,
            UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidChangeFrameNotification]
        let geometryTokens = geometryNotifications.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                MainActor.assumeIsolated {
                    keyboardEnd = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
                    if name == UIResponder.keyboardDidShowNotification, let end = keyboardEnd {
                        nativeKeyboardIntersectsWindow = window.bounds.intersection(
                            window.screen.coordinateSpace.convert(end, to: window)).height > 0.5
                    }
                    print("KEYBOARD_FRAME t=\(ProcessInfo.processInfo.systemUptime) action=\(action) key=\(window.isKeyWindow) app=\(UIApplication.shared.applicationState.rawValue) size=\(size) notification=\(name.rawValue) begin=\(String(describing: note.userInfo?[UIResponder.keyboardFrameBeginUserInfoKey])) end=\(String(describing: keyboardEnd)) window=\(window.bounds) controller=\(controller.view.bounds) safe=\(controller.view.safeAreaInsets)")
                }
            }
        }
        defer { geometryTokens.forEach(NotificationCenter.default.removeObserver) }
        func settle(quietTicks: Int = 16) async throws {
            var last: [String: Int] = [:], quiet = 0
            var lastFrames: [String: CGRect] = [:]
            var lastAvailable: Double?
            for _ in 0..<150 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                // A quiet counter alone can precede the last native layout. Require the actual
                // frame and available-height receipts to stay stable across these layout ticks too.
                quiet = last == counts && lastFrames == frames && lastAvailable == footerAvailable ? quiet + 1 : 0
                last = counts
                lastFrames = frames
                lastAvailable = footerAvailable
                if quiet >= quietTicks { return }
            }
            print("KEYBOARD_AX_UNSETTLED action=\(action)")
        }
        func input(in view: UIView) -> UITextView? {
            (view as? UITextView) ?? view.subviews.lazy.compactMap { input(in: $0) }.first
        }
        func state(_ label: String) {
            let current = input(in: window)
            let stored = trackedEditors.first
            print("KEYBOARD_AX_STATE t=\(ProcessInfo.processInfo.systemUptime) action=\(action) label=\(label) current=\(String(describing: current.map(ObjectIdentifier.init))) first=\(current?.isFirstResponder == true) stored=\(String(describing: stored.map(ObjectIdentifier.init))) storedFirst=\(stored?.isFirstResponder == true) storedAttached=\(stored?.window === window) key=\(window.isKeyWindow) app=\(UIApplication.shared.applicationState.rawValue) scene=\(scene.activationState.rawValue)")
        }
        func assertQuiet(_ phase: String, emptyTray: Bool = true) {
            state(phase)
            let converted = keyboardEnd.map { window.screen.coordinateSpace.convert($0, to: window) }
            let intersection = converted.map { window.bounds.intersection($0) }
            print("KEYBOARD_GEOMETRY controlled=\(room.controlsAvailableRoom) size=\(size) phase=\(phase) footerAvailable=\(String(describing: footerAvailable)) frameScreen=\(String(describing: keyboardEnd)) frameWindow=\(String(describing: converted)) overlap=\(String(describing: intersection)) windowBounds=\(window.bounds) windowFrame=\(window.frame) controllerFrame=\(controller.view.frame) controllerBounds=\(controller.view.bounds) safe=\(controller.view.safeAreaInsets) editor=\(String(describing: input(in: window).map { $0.convert($0.bounds, to: window) })) end=\(String(describing: frames["\(target.agentID)/companion-transcript-end"]))")
            print("KEYBOARD_OBSERVATION size=\(size) phase=\(phase) counts=\(counts) otherFixturePending=\(otherFixturePending) menus=\(menuValues) header=\(headerValues) visible=\(input(in: window)?.isFirstResponder == true)")
            for key in ["conversation", "timeline", "previews"] + (emptyTray ? ["pendingDecisions"] : []) {
                receiptEqual(counts[key, default: 0], 0, "\(phase): \(key) must stay quiet")
            }
        }
        try await settle(quietTicks: 20)
        for key in ["conversation", "timeline", "previews", "grantFooter", "pendingDecisions"] {
            receiptGreaterThan(counts[key, default: 0], 0, "Mounted positive control: \(key)")
        }
        let editor = try XCTUnwrap(input(in: window))
        trackedEditors.append(editor)
        state("mounted")
        let endKey = "\(target.agentID)/companion-transcript-end"
        let closedEndHeight = try XCTUnwrap(frames[endKey]).height
        let closedAvailableHeight = try XCTUnwrap(footerAvailable)
        for repeatIndex in 1...2 {
            // First prove a fixed reduction independent of Simulator settings. The second pair
            // uses native keyboard avoidance when the first real frame intersected the window.
            room.controlsAvailableRoom = repeatIndex == 1 || !nativeKeyboardIntersectsWindow
            counts = [:]; otherFixturePending = 0; menuValues = []; headerValues = []
            action = "show-\(repeatIndex)"
        let shown = note( UIResponder.keyboardDidShowNotification)
            state("before-become"); receiptTrue(editor.becomeFirstResponder()); state("after-become")
            _ = await shown.wait(seconds: 10)
            try await settle()
            receiptTrue(editor.isFirstResponder)
            assertQuiet("show-\(repeatIndex)")
            if injectFailure && repeatIndex == 1 {
                state("before-intentional-XCTest-failure")
                XCTFail("Intentional failure-capture control; not a product acceptance assertion")
                state("after-intentional-XCTest-failure")
            }
            receiptLessThan(try XCTUnwrap(footerAvailable), closedAvailableHeight,
                              "The footer receives less available room while editing")
            if room.controlsAvailableRoom {
                receiptEqual(closedAvailableHeight - (try XCTUnwrap(footerAvailable)),
                               Double(KeyboardAXRoomController.keyboardInset), accuracy: 0.5,
                               "The footer receives the known reduction in available room")
            }
            if size.isAccessibilitySize {
                receiptLessThan(try XCTUnwrap(frames[endKey]).height, closedEndHeight,
                                  "The end spacer still caps itself to the smaller accessibility viewport")
            }
            receiptGreaterThan(counts["grantFooter", default: 0], 0, "Footer responds to native available room")

            counts = [:]; otherFixturePending = 0; menuValues = []; headerValues = []
            action = "hide-\(repeatIndex)"
        let hidden = note( UIResponder.keyboardDidHideNotification)
            state("before-resign"); receiptTrue(editor.resignFirstResponder()); state("after-resign")
            _ = await hidden.wait(seconds: 10)
            try await settle()
            assertQuiet("hide-\(repeatIndex)")
            receiptEqual(try XCTUnwrap(footerAvailable), closedAvailableHeight, accuracy: 0.5,
                           "The footer restores its available room after dismissal")
            if size.isAccessibilitySize {
                receiptEqual(try XCTUnwrap(frames[endKey]).height, closedEndHeight, accuracy: 0.5,
                               "The end spacer restores its roomy height")
            }
        }

        // The empty mounted sheet host must acquire real fit inputs when a request arrives during editing.
        // Keep these geometry controls deterministic even with a hardware keyboard attached.
        room.controlsAvailableRoom = true
        action = "show-for-request"
        let shownForRequest = note( UIResponder.keyboardDidShowNotification)
        state("before-become"); receiptTrue(editor.becomeFirstResponder()); state("after-become")
        _ = await shownForRequest.wait(seconds: 10)
        try await settle()
        counts = [:]; otherFixturePending = 0
        var approval = CompanionApproval(id: "keyboard-request", toolName: "Edit", summary: "Request arriving while editing",
            options: [.init(id: "allow", label: "Allow once", kind: .allowOnce)])
        action = "request-arrival"
        store.apply(.upsert(target, .approval(approval), sequence: 5_001))
        try await settle()
        receiptGreaterThan(counts["pendingDecisions", default: 0], 0, "New request renders in the previously empty tray")
        let tray = try XCTUnwrap(frames["\(target.agentID)/companion-pinned-decision"])
        receiptGreaterThanOrEqual(tray.height, 44, "The new request has real controls, not an empty fit budget")
        receiptLessThanOrEqual(tray.maxY, editor.convert(editor.bounds, to: window).minY + 1)
        receiptTrue(editor === input(in: window) && editor.isFirstResponder, "Request arrival preserves the native editor")
        counts = [:]; otherFixturePending = 0
        action = "hide-with-request"
        let hiddenWithRequest = note( UIResponder.keyboardDidHideNotification)
        state("before-resign"); receiptTrue(editor.resignFirstResponder()); state("after-resign")
        _ = await hiddenWithRequest.wait(seconds: 10)
        try await settle()
        assertQuiet("hide-with-request", emptyTray: false)
        receiptGreaterThan(counts["pendingDecisions", default: 0], 0, "Nonempty tray expands with its real budget")
        counts = [:]; otherFixturePending = 0
        action = "show-with-request"
        let shownWithRequest = note( UIResponder.keyboardDidShowNotification)
        state("before-become"); receiptTrue(editor.becomeFirstResponder()); state("after-become")
        _ = await shownWithRequest.wait(seconds: 10)
        try await settle()
        assertQuiet("show-with-request", emptyTray: false)
        receiptGreaterThan(counts["pendingDecisions", default: 0], 0, "Nonempty tray compacts with its real budget")
        let compactTray = try XCTUnwrap(frames["\(target.agentID)/companion-pinned-decision"])
        receiptGreaterThanOrEqual(compactTray.height, 44)
        receiptLessThanOrEqual(compactTray.maxY, editor.convert(editor.bounds, to: window).minY + 1)
        action = "resolve-request"
        state("before-resolution")
        approval.resolution = .allowed
        store.apply(.upsert(target, .approval(approval), sequence: 5_002))
        try await settle()
        counts = [:]; otherFixturePending = 0
        action = "hide-after-emptying-tray"
        let hiddenAfterRequest = note( UIResponder.keyboardDidHideNotification)
        state("before-resign"); receiptTrue(editor.resignFirstResponder()); state("after-resign")
        _ = await hiddenAfterRequest.wait(seconds: 10)
        try await settle()
        assertQuiet("hide-after-emptying-tray")

        // Hardware focus is not software-keyboard visibility. A frame-only change (rotation/interactive
        // movement) must not publish another visibility transition or rebuild the transcript.
        counts = [:]; otherFixturePending = 0; menuValues = []
        NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        try await settle()
        assertQuiet("frame-only")

        // A newly mounted chat must inherit an already-visible keyboard, without waiting for another show.
        action = "show-for-switch"
        let shownForSwitch = note( UIResponder.keyboardDidShowNotification)
        state("before-become"); receiptTrue(editor.becomeFirstResponder()); state("after-become")
        _ = await shownForSwitch.wait(seconds: 10)
        try await settle()
        menuValues = []
        action = "switch-chat"
        controller.rootView = NavigationStack {
            CompanionConversationView(store: store, agent: other)
        }.environment(\.scenePhase, .active).environment(\.dynamicTypeSize, size).environment(\.colorScheme, .light).environment(\.companionLayoutProbe, layoutProbe)
        try await settle()
        let switchedEditor = try XCTUnwrap(input(in: window))
        trackedEditors.append(switchedEditor)
        state("switched")
        receiptTrue(switchedEditor.isFirstResponder, "Switching the chat keeps the native keyboard open")
        action = "hide-after-switch"
        let hiddenAfterSwitch = note( UIResponder.keyboardDidHideNotification)
        receiptTrue(switchedEditor.resignFirstResponder())
        _ = await hiddenAfterSwitch.wait(seconds: 10)
        try await settle()
    }

    private func note(_ name: Notification.Name) -> KeyboardAXNote { KeyboardAXNote(name: name) }
    private func receiptTrue(_ value: Bool, _ message: String = "") { if !value { print("KEYBOARD_AX_CHECK false \(message)") } }
    private func receiptFalse(_ value: Bool, _ message: String = "") { receiptTrue(!value, message) }
    private func receiptEqual<T: Equatable>(_ a: T, _ b: T, _ message: String = "") { if a != b { print("KEYBOARD_AX_CHECK unequal a=\(a) b=\(b) \(message)") } }
    private func receiptEqual<T: BinaryFloatingPoint>(_ a: T, _ b: T, accuracy: T, _ message: String = "") { if abs(a-b) > accuracy { print("KEYBOARD_AX_CHECK outsideAccuracy a=\(a) b=\(b) \(message)") } }
    private func receiptGreaterThan<T: Comparable>(_ a: T, _ b: T, _ message: String = "") { receiptTrue(a>b, message) }
    private func receiptLessThan<T: Comparable>(_ a: T, _ b: T, _ message: String = "") { receiptTrue(a<b, message) }
    private func receiptGreaterThanOrEqual<T: Comparable>(_ a: T, _ b: T, _ message: String = "") { receiptTrue(a>=b, message) }
    private func receiptLessThanOrEqual<T: Comparable>(_ a: T, _ b: T, _ message: String = "") { receiptTrue(a<=b, message) }
}
@MainActor final class CompanionKeyboardAXStableURLDiagnosticTests: XCTestCase {
    func testAXStableOuterURL() async throws { try await exercise(size: .accessibility1) }
    private func exercise(size: DynamicTypeSize, injectFailure: Bool = false) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let service = CompanionPreviewService(showsDispatcher: true)
        let store = CompanionStore(service: service)
        var hosts = CompanionPreviewService.hosts(now: .now, dispatcher: true)
        // Global build probes can also hear retained presenters from a previous fixture. Give
        // this chat its own host identity, including the worker used by the switch control.
        let hostID = "keyboard-\(UUID().uuidString)"
        hosts[0].id = hostID
        hosts[0].dispatcher?.agent?.id.hostID = hostID
        for project in hosts[0].projects.indices {
            for agent in hosts[0].projects[project].agents.indices {
                hosts[0].projects[project].agents[agent].id.hostID = hostID
            }
        }
        let target = try XCTUnwrap(hosts[0].dispatcher?.agent?.id)
        hosts[0].projects[0].agents[0].status = .approval
        store.apply(.hosts(hosts)); await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        let other = try XCTUnwrap(hosts[0].projects[0].agents.first)
        let items: [CompanionTimelineItem] = (0..<100).map {
            .message(.init(id: "keyboard-\($0)", role: .assistant, text: "Settled **history** with a content link https://example.com."))
        }
        store.apply(.timeline(target, items: items, sequence: 5_000, reset: true, sessionID: "keyboard"))
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        // Appearance is fixed while this fixture changes keyboard state and available room.
        window.overrideUserInterfaceStyle = .light
        var action = "mount"
        var counts: [String: Int] = [:]
        var otherFixturePending = 0
        var frames: [String: CGRect] = [:]
        let layoutProbe = CompanionLayoutProbe { frames[$0] = $1 }
        var menuValues: [Bool] = [], headerValues: [Bool] = []
        var footerAvailable: Double?
        let oldFooterAvailable = CompanionConversationBuildProbe.recordFooterAvailableHeight
        CompanionConversationBuildProbe.recordFooterAvailableHeight = { current, height in
            if current == target {
                if footerAvailable != height { print("KEYBOARD_AX_AVAILABLE t=\(ProcessInfo.processInfo.systemUptime) action=\(action) old=\(String(describing: footerAvailable)) new=\(height)") }
                footerAvailable = height
            }
        }
        defer { CompanionConversationBuildProbe.recordFooterAvailableHeight = oldFooterAvailable }
        let oldFocus = CompanionComposerFocusProbe.record
        CompanionComposerFocusProbe.record = { event, current, focused in
            guard current == target || current == other.id else { return }
            print("KEYBOARD_AX_FOCUS t=\(ProcessInfo.processInfo.systemUptime) action=\(action) event=\(event.rawValue) focused=\(focused) key=\(window.isKeyWindow) app=\(UIApplication.shared.applicationState.rawValue) scene=\(scene.activationState.rawValue)")
        }
        defer { CompanionComposerFocusProbe.record = oldFocus }
        let oldBody = CompanionConversationBuildProbe.record
        let oldChrome = CompanionConversationBuildProbe.recordChrome
        let oldPreviews = CompanionConversationBuildProbe.recordContentPreviews
        CompanionConversationBuildProbe.record = { kind, current in
            if current == target { counts[kind == .body ? "conversation" : "timeline", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordContentPreviews = { current in
            if current == target { counts["previews", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordChrome = { kind, current in
            if current == target { counts[String(describing: kind), default: 0] += 1 }
            else if current == CompanionPreviewService.dispatcherTarget, kind == .pendingDecisions { otherFixturePending += 1 }
        }
        let controller = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active).environment(\.dynamicTypeSize, size).environment(\.colorScheme, .light).environment(\.openURL, KeyboardAXStableURL.action).environment(\.companionLayoutProbe, layoutProbe))
        // Real focus/notifications still drive visibility. The geometry controls also run with a
        // known viewport reduction, even when the simulator has a hardware keyboard attached.
        let room = KeyboardAXRoomController(hosted: controller)
        window.frame = scene.screen.bounds; window.rootViewController = room; window.makeKeyAndVisible()
        defer {
            window.endEditing(true)
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
            CompanionConversationBuildProbe.record = oldBody
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordContentPreviews = oldPreviews
            NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: nil)
            store.stop()
        }
        var keyboardEnd: CGRect?
        var nativeKeyboardIntersectsWindow = false
        var trackedEditors: [UITextView] = []
        let editingTokens = [UITextView.textDidBeginEditingNotification, UITextView.textDidEndEditingNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                MainActor.assumeIsolated {
                    guard let editor = note.object as? UITextView,
                          editor.window === window || trackedEditors.contains(where: { $0 === editor }) else { return }
                    print("KEYBOARD_AX_NATIVE_FOCUS t=\(ProcessInfo.processInfo.systemUptime) action=\(action) event=\(name.rawValue) editor=\(ObjectIdentifier(editor)) first=\(editor.isFirstResponder) attached=\(editor.window === window) key=\(window.isKeyWindow)")
                }
            }
        }
        defer { editingTokens.forEach(NotificationCenter.default.removeObserver) }
        let roomTokens = [UIResponder.keyboardWillShowNotification, UIResponder.keyboardWillHideNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { room.setKeyboardVisible(name == UIResponder.keyboardWillShowNotification) }
            }
        }
        defer { roomTokens.forEach(NotificationCenter.default.removeObserver) }
        let geometryNotifications = [UIResponder.keyboardWillShowNotification, UIResponder.keyboardDidShowNotification,
            UIResponder.keyboardWillHideNotification, UIResponder.keyboardDidHideNotification,
            UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidChangeFrameNotification]
        let geometryTokens = geometryNotifications.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                MainActor.assumeIsolated {
                    keyboardEnd = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
                    if name == UIResponder.keyboardDidShowNotification, let end = keyboardEnd {
                        nativeKeyboardIntersectsWindow = window.bounds.intersection(
                            window.screen.coordinateSpace.convert(end, to: window)).height > 0.5
                    }
                    print("KEYBOARD_FRAME t=\(ProcessInfo.processInfo.systemUptime) action=\(action) key=\(window.isKeyWindow) app=\(UIApplication.shared.applicationState.rawValue) size=\(size) notification=\(name.rawValue) begin=\(String(describing: note.userInfo?[UIResponder.keyboardFrameBeginUserInfoKey])) end=\(String(describing: keyboardEnd)) window=\(window.bounds) controller=\(controller.view.bounds) safe=\(controller.view.safeAreaInsets)")
                }
            }
        }
        defer { geometryTokens.forEach(NotificationCenter.default.removeObserver) }
        func settle(quietTicks: Int = 16) async throws {
            var last: [String: Int] = [:], quiet = 0
            var lastFrames: [String: CGRect] = [:]
            var lastAvailable: Double?
            for _ in 0..<150 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                // A quiet counter alone can precede the last native layout. Require the actual
                // frame and available-height receipts to stay stable across these layout ticks too.
                quiet = last == counts && lastFrames == frames && lastAvailable == footerAvailable ? quiet + 1 : 0
                last = counts
                lastFrames = frames
                lastAvailable = footerAvailable
                if quiet >= quietTicks { return }
            }
            print("KEYBOARD_AX_UNSETTLED action=\(action)")
        }
        func input(in view: UIView) -> UITextView? {
            (view as? UITextView) ?? view.subviews.lazy.compactMap { input(in: $0) }.first
        }
        func state(_ label: String) {
            let current = input(in: window)
            let stored = trackedEditors.first
            print("KEYBOARD_AX_STATE t=\(ProcessInfo.processInfo.systemUptime) action=\(action) label=\(label) current=\(String(describing: current.map(ObjectIdentifier.init))) first=\(current?.isFirstResponder == true) stored=\(String(describing: stored.map(ObjectIdentifier.init))) storedFirst=\(stored?.isFirstResponder == true) storedAttached=\(stored?.window === window) key=\(window.isKeyWindow) app=\(UIApplication.shared.applicationState.rawValue) scene=\(scene.activationState.rawValue)")
        }
        func assertQuiet(_ phase: String, emptyTray: Bool = true) {
            state(phase)
            let converted = keyboardEnd.map { window.screen.coordinateSpace.convert($0, to: window) }
            let intersection = converted.map { window.bounds.intersection($0) }
            print("KEYBOARD_GEOMETRY controlled=\(room.controlsAvailableRoom) size=\(size) phase=\(phase) footerAvailable=\(String(describing: footerAvailable)) frameScreen=\(String(describing: keyboardEnd)) frameWindow=\(String(describing: converted)) overlap=\(String(describing: intersection)) windowBounds=\(window.bounds) windowFrame=\(window.frame) controllerFrame=\(controller.view.frame) controllerBounds=\(controller.view.bounds) safe=\(controller.view.safeAreaInsets) editor=\(String(describing: input(in: window).map { $0.convert($0.bounds, to: window) })) end=\(String(describing: frames["\(target.agentID)/companion-transcript-end"]))")
            print("KEYBOARD_OBSERVATION size=\(size) phase=\(phase) counts=\(counts) otherFixturePending=\(otherFixturePending) menus=\(menuValues) header=\(headerValues) visible=\(input(in: window)?.isFirstResponder == true)")
            for key in ["conversation", "timeline", "previews"] + (emptyTray ? ["pendingDecisions"] : []) {
                receiptEqual(counts[key, default: 0], 0, "\(phase): \(key) must stay quiet")
            }
        }
        try await settle(quietTicks: 20)
        for key in ["conversation", "timeline", "previews", "grantFooter", "pendingDecisions"] {
            receiptGreaterThan(counts[key, default: 0], 0, "Mounted positive control: \(key)")
        }
        let editor = try XCTUnwrap(input(in: window))
        trackedEditors.append(editor)
        state("mounted")
        let endKey = "\(target.agentID)/companion-transcript-end"
        let closedEndHeight = try XCTUnwrap(frames[endKey]).height
        let closedAvailableHeight = try XCTUnwrap(footerAvailable)
        for repeatIndex in 1...2 {
            // First prove a fixed reduction independent of Simulator settings. The second pair
            // uses native keyboard avoidance when the first real frame intersected the window.
            room.controlsAvailableRoom = repeatIndex == 1 || !nativeKeyboardIntersectsWindow
            counts = [:]; otherFixturePending = 0; menuValues = []; headerValues = []
            action = "show-\(repeatIndex)"
        let shown = note( UIResponder.keyboardDidShowNotification)
            state("before-become"); receiptTrue(editor.becomeFirstResponder()); state("after-become")
            _ = await shown.wait(seconds: 10)
            try await settle()
            receiptTrue(editor.isFirstResponder)
            assertQuiet("show-\(repeatIndex)")
            if injectFailure && repeatIndex == 1 {
                state("before-intentional-XCTest-failure")
                XCTFail("Intentional failure-capture control; not a product acceptance assertion")
                state("after-intentional-XCTest-failure")
            }
            receiptLessThan(try XCTUnwrap(footerAvailable), closedAvailableHeight,
                              "The footer receives less available room while editing")
            if room.controlsAvailableRoom {
                receiptEqual(closedAvailableHeight - (try XCTUnwrap(footerAvailable)),
                               Double(KeyboardAXRoomController.keyboardInset), accuracy: 0.5,
                               "The footer receives the known reduction in available room")
            }
            if size.isAccessibilitySize {
                receiptLessThan(try XCTUnwrap(frames[endKey]).height, closedEndHeight,
                                  "The end spacer still caps itself to the smaller accessibility viewport")
            }
            receiptGreaterThan(counts["grantFooter", default: 0], 0, "Footer responds to native available room")

            counts = [:]; otherFixturePending = 0; menuValues = []; headerValues = []
            action = "hide-\(repeatIndex)"
        let hidden = note( UIResponder.keyboardDidHideNotification)
            state("before-resign"); receiptTrue(editor.resignFirstResponder()); state("after-resign")
            _ = await hidden.wait(seconds: 10)
            try await settle()
            assertQuiet("hide-\(repeatIndex)")
            receiptEqual(try XCTUnwrap(footerAvailable), closedAvailableHeight, accuracy: 0.5,
                           "The footer restores its available room after dismissal")
            if size.isAccessibilitySize {
                receiptEqual(try XCTUnwrap(frames[endKey]).height, closedEndHeight, accuracy: 0.5,
                               "The end spacer restores its roomy height")
            }
        }

        // The empty mounted sheet host must acquire real fit inputs when a request arrives during editing.
        // Keep these geometry controls deterministic even with a hardware keyboard attached.
        room.controlsAvailableRoom = true
        action = "show-for-request"
        let shownForRequest = note( UIResponder.keyboardDidShowNotification)
        state("before-become"); receiptTrue(editor.becomeFirstResponder()); state("after-become")
        _ = await shownForRequest.wait(seconds: 10)
        try await settle()
        counts = [:]; otherFixturePending = 0
        var approval = CompanionApproval(id: "keyboard-request", toolName: "Edit", summary: "Request arriving while editing",
            options: [.init(id: "allow", label: "Allow once", kind: .allowOnce)])
        action = "request-arrival"
        store.apply(.upsert(target, .approval(approval), sequence: 5_001))
        try await settle()
        receiptGreaterThan(counts["pendingDecisions", default: 0], 0, "New request renders in the previously empty tray")
        let tray = try XCTUnwrap(frames["\(target.agentID)/companion-pinned-decision"])
        receiptGreaterThanOrEqual(tray.height, 44, "The new request has real controls, not an empty fit budget")
        receiptLessThanOrEqual(tray.maxY, editor.convert(editor.bounds, to: window).minY + 1)
        receiptTrue(editor === input(in: window) && editor.isFirstResponder, "Request arrival preserves the native editor")
        counts = [:]; otherFixturePending = 0
        action = "hide-with-request"
        let hiddenWithRequest = note( UIResponder.keyboardDidHideNotification)
        state("before-resign"); receiptTrue(editor.resignFirstResponder()); state("after-resign")
        _ = await hiddenWithRequest.wait(seconds: 10)
        try await settle()
        assertQuiet("hide-with-request", emptyTray: false)
        receiptGreaterThan(counts["pendingDecisions", default: 0], 0, "Nonempty tray expands with its real budget")
        counts = [:]; otherFixturePending = 0
        action = "show-with-request"
        let shownWithRequest = note( UIResponder.keyboardDidShowNotification)
        state("before-become"); receiptTrue(editor.becomeFirstResponder()); state("after-become")
        _ = await shownWithRequest.wait(seconds: 10)
        try await settle()
        assertQuiet("show-with-request", emptyTray: false)
        receiptGreaterThan(counts["pendingDecisions", default: 0], 0, "Nonempty tray compacts with its real budget")
        let compactTray = try XCTUnwrap(frames["\(target.agentID)/companion-pinned-decision"])
        receiptGreaterThanOrEqual(compactTray.height, 44)
        receiptLessThanOrEqual(compactTray.maxY, editor.convert(editor.bounds, to: window).minY + 1)
        action = "resolve-request"
        state("before-resolution")
        approval.resolution = .allowed
        store.apply(.upsert(target, .approval(approval), sequence: 5_002))
        try await settle()
        counts = [:]; otherFixturePending = 0
        action = "hide-after-emptying-tray"
        let hiddenAfterRequest = note( UIResponder.keyboardDidHideNotification)
        state("before-resign"); receiptTrue(editor.resignFirstResponder()); state("after-resign")
        _ = await hiddenAfterRequest.wait(seconds: 10)
        try await settle()
        assertQuiet("hide-after-emptying-tray")

        // Hardware focus is not software-keyboard visibility. A frame-only change (rotation/interactive
        // movement) must not publish another visibility transition or rebuild the transcript.
        counts = [:]; otherFixturePending = 0; menuValues = []
        NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        try await settle()
        assertQuiet("frame-only")

        // A newly mounted chat must inherit an already-visible keyboard, without waiting for another show.
        action = "show-for-switch"
        let shownForSwitch = note( UIResponder.keyboardDidShowNotification)
        state("before-become"); receiptTrue(editor.becomeFirstResponder()); state("after-become")
        _ = await shownForSwitch.wait(seconds: 10)
        try await settle()
        menuValues = []
        action = "switch-chat"
        controller.rootView = NavigationStack {
            CompanionConversationView(store: store, agent: other)
        }.environment(\.scenePhase, .active).environment(\.dynamicTypeSize, size).environment(\.colorScheme, .light).environment(\.openURL, KeyboardAXStableURL.action).environment(\.companionLayoutProbe, layoutProbe)
        try await settle()
        let switchedEditor = try XCTUnwrap(input(in: window))
        trackedEditors.append(switchedEditor)
        state("switched")
        receiptTrue(switchedEditor.isFirstResponder, "Switching the chat keeps the native keyboard open")
        action = "hide-after-switch"
        let hiddenAfterSwitch = note( UIResponder.keyboardDidHideNotification)
        receiptTrue(switchedEditor.resignFirstResponder())
        _ = await hiddenAfterSwitch.wait(seconds: 10)
        try await settle()
    }

    private func note(_ name: Notification.Name) -> KeyboardAXNote { KeyboardAXNote(name: name) }
    private func receiptTrue(_ value: Bool, _ message: String = "") { if !value { print("KEYBOARD_AX_CHECK false \(message)") } }
    private func receiptFalse(_ value: Bool, _ message: String = "") { receiptTrue(!value, message) }
    private func receiptEqual<T: Equatable>(_ a: T, _ b: T, _ message: String = "") { if a != b { print("KEYBOARD_AX_CHECK unequal a=\(a) b=\(b) \(message)") } }
    private func receiptEqual<T: BinaryFloatingPoint>(_ a: T, _ b: T, accuracy: T, _ message: String = "") { if abs(a-b) > accuracy { print("KEYBOARD_AX_CHECK outsideAccuracy a=\(a) b=\(b) \(message)") } }
    private func receiptGreaterThan<T: Comparable>(_ a: T, _ b: T, _ message: String = "") { receiptTrue(a>b, message) }
    private func receiptLessThan<T: Comparable>(_ a: T, _ b: T, _ message: String = "") { receiptTrue(a<b, message) }
    private func receiptGreaterThanOrEqual<T: Comparable>(_ a: T, _ b: T, _ message: String = "") { receiptTrue(a>=b, message) }
    private func receiptLessThanOrEqual<T: Comparable>(_ a: T, _ b: T, _ message: String = "") { receiptTrue(a<=b, message) }
}
/// A fixed child viewport keeps the layout acceptance independent of Simulator keyboard settings.
/// Its short viewport ends above the native keyboard, so the inset is never applied twice.
@MainActor private final class KeyboardAXRoomController: UIViewController {
    static let keyboardInset: CGFloat = 320
    private let hosted: UIViewController
    private var keyboardVisible = false
    var controlsAvailableRoom = true

    init(hosted: UIViewController) {
        self.hosted = hosted
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(hosted)
        view.addSubview(hosted.view)
        hosted.didMove(toParent: self)
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        hosted.view.frame = CGRect(x: 0, y: 0, width: view.bounds.width,
            height: min(800, view.bounds.height) - (keyboardVisible && controlsAvailableRoom ? Self.keyboardInset : 0))
    }
    func setKeyboardVisible(_ visible: Bool) {
        keyboardVisible = visible
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }
}

@MainActor private final class KeyboardAXNote {
    private var token: NSObjectProtocol?
    private var received = false
    private let name: Notification.Name
    init(name: Notification.Name) {
        self.name = name
        token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.received = true }
        }
    }
    func wait(seconds: Double) async -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        while !received && ProcessInfo.processInfo.systemUptime < end { try? await Task.sleep(for: .milliseconds(20)) }
        if let token { NotificationCenter.default.removeObserver(token); self.token = nil }
        print("KEYBOARD_AX_NOTE t=\(ProcessInfo.processInfo.systemUptime) name=\(name.rawValue) received=\(received)")
        return received
    }
}
@MainActor private enum KeyboardAXStableURL {
    static let action = OpenURLAction { _ in .discarded }
}
