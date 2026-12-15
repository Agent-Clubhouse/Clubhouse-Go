import XCTest
import SwiftUI
import Combine
@testable import ClubhouseGo

@MainActor final class CompanionKeyboardCauseDiagnosticTests: XCTestCase {
    private func unusedReentrantLayoutPublicationLeavesBothMountedReadersAtCommittedValue() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: AnyView(Color.clear))
        window.frame = scene.screen.bounds; window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func render() async throws {
            for _ in 0..<5 { window.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        }
        // Either subscriber may receive the outer event first. Each ordering must finish at the owner.
        for iteration in 0..<8 {
            let layout = CompanionTranscriptLayoutState(atLatest: true)
            var received: [Int: CompanionTranscriptLayoutState.Value] = [:]
            var triggered = false
            func reenter(_ sample: CompanionTranscriptLayoutState.Value) {
                if !triggered && !sample.atLatest && sample.limit == nil {
                    triggered = true
                    layout.limit = 123
                }
            }
            let first = layout.changes.sink(receiveValue: reenter)
            defer { first.cancel() }
            host.rootView = AnyView(HStack {
                CompanionTranscriptLayoutReader(layout: layout) { sample in
                    let _ = received[0] = sample
                    Color.clear.frame(width: 1, height: 1)
                }
                CompanionTranscriptLayoutReader(layout: layout) { sample in
                    let _ = received[1] = sample
                    Color.clear.frame(width: 1, height: 1)
                }
            }.id(iteration))
            try await render()
            XCTAssertEqual(received[0], layout.value, "First real reader mounted")
            XCTAssertEqual(received[1], layout.value, "Second real reader mounted")
            let second = layout.changes.sink(receiveValue: reenter)
            defer { second.cancel() }
            layout.recordAtLatest(false)
            try await render()
            XCTAssertTrue(triggered)
            XCTAssertEqual(layout.value.limit, 123)
            XCTAssertEqual(received[0], layout.value, "First reader rejects an older outer signal")
            XCTAssertEqual(received[1], layout.value, "Second reader rejects an older outer signal")
            // The equality guard deliberately emits nothing for a repeated measurement; no rescue event.
            layout.limit = 123
            layout.recordAtLatest(false)
            try await render()
            XCTAssertEqual(received[0], layout.value)
            XCTAssertEqual(received[1], layout.value)
        }
    }

    private func unusedReentrantKeyboardPublicationLeavesBothMenusAtCommittedVisibility() async throws {
        let owner = CompanionKeyboardVisibility.shared
        NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: nil)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: AnyView(Color.clear))
        let oldProbe = CompanionConversationBuildProbe.recordKeyboardConsumer
        var received: [String: Bool] = [:]
        CompanionConversationBuildProbe.recordKeyboardConsumer = { kind, target, value in
            if case .menus = kind, target.hostID == "reentrant-keyboard" { received[target.agentID] = value }
        }
        window.frame = scene.screen.bounds; window.rootViewController = host; window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
            CompanionConversationBuildProbe.recordKeyboardConsumer = oldProbe
            NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: nil)
        }
        func render() async throws {
            for _ in 0..<5 { window.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        }
        for iteration in 0..<8 {
            var triggered = false
            func reenter(_ visible: Bool) {
                if visible && !triggered {
                    triggered = true
                    NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: nil)
                }
            }
            let first = owner.changes.sink(receiveValue: reenter)
            defer { first.cancel() }
            let a = CompanionTarget(hostID: "reentrant-keyboard", projectID: "p", agentID: "first-\(iteration)")
            let b = CompanionTarget(hostID: "reentrant-keyboard", projectID: "p", agentID: "second-\(iteration)")
            host.rootView = AnyView(HStack {
                CompanionKeyboardMenuEnvironment(target: a) { Color.clear.frame(width: 1, height: 1) }
                CompanionKeyboardMenuEnvironment(target: b) { Color.clear.frame(width: 1, height: 1) }
            }.id(iteration))
            try await render()
            XCTAssertEqual(received[a.agentID], false, "First real menu mounted")
            XCTAssertEqual(received[b.agentID], false, "Second real menu mounted")
            let second = owner.changes.sink(receiveValue: reenter)
            defer { second.cancel() }
            NotificationCenter.default.post(name: UIResponder.keyboardWillShowNotification, object: nil)
            try await render()
            XCTAssertTrue(triggered)
            XCTAssertFalse(owner.isVisible)
            XCTAssertEqual(received[a.agentID], owner.isVisible)
            XCTAssertEqual(received[b.agentID], owner.isVisible)
            NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: nil)
            try await render()
            XCTAssertEqual(received[a.agentID], owner.isVisible, "An identical notification cannot be needed to repair a reader")
            XCTAssertEqual(received[b.agentID], owner.isVisible)
        }
    }

    private func unusedAlreadyVisible() async throws {
        try await exerciseColdAttachment(duringTransition: false)
    }

    private func unusedFirstChat() async throws {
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
            object: nil, queue: .main) { _ in MainActor.assumeIsolated { didShow = true; print("KEYBOARD_CAUSE_COLD_DID_SHOW t=\(ProcessInfo.processInfo.systemUptime)") } }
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
            print("KEYBOARD_CAUSE_COLD_MOUNT_ENTER t=\(ProcessInfo.processInfo.systemUptime) didShow=\(didShow)")
            guard mountedBeforeDidShow == nil else { return }
            mountedBeforeDidShow = !didShow
            let chat = UIHostingController(rootView: NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active))
            // Keep the non-chat field attached and focused while the first chat mounts above it.
            nonChat.addChild(chat); nonChat.view.addSubview(chat.view)
            chat.view.frame = nonChat.view.bounds; chat.didMove(toParent: nonChat)
            print("KEYBOARD_CAUSE_COLD_MOUNT_RETURN t=\(ProcessInfo.processInfo.systemUptime) didShow=\(didShow)")
        }
        if duringTransition {
            attachToken = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillShowNotification,
                object: nil, queue: .main) { _ in MainActor.assumeIsolated { mountChat() } }
        }
        // App initialization starts monitoring before any chat/menu consumer exists.
        let shown = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil)
        print("KEYBOARD_CAUSE_COLD_FOCUS_ENTER t=\(ProcessInfo.processInfo.systemUptime)")
        XCTAssertTrue(field.becomeFirstResponder())
        print("KEYBOARD_CAUSE_COLD_FOCUS_RETURN t=\(ProcessInfo.processInfo.systemUptime) first=\(field.isFirstResponder)")
        await fulfillment(of: [shown], timeout: 10)
        print("KEYBOARD_CAUSE_COLD_WAIT_RETURN t=\(ProcessInfo.processInfo.systemUptime) didShow=\(didShow) first=\(field.isFirstResponder)")
        for _ in 0..<50 { try await Task.sleep(for: .milliseconds(100)) }
        print("KEYBOARD_CAUSE_COLD_LATE_OBSERVATION t=\(ProcessInfo.processInfo.systemUptime) didShow=\(didShow) first=\(field.isFirstResponder)")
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

    func testAXDefaultCause() async throws { try await diagnosed { try await exercise(size: .accessibility1) } }
    func testAXForcedLateHeaderCause() async throws { try await diagnosed { try await exercise(size: .accessibility1, forcesLateHeader: true) } }
    func testAXNoInputCause() async throws { try await diagnosed { try await exercise(size: .accessibility1, noInput: true) } }
    func testAXObservedHeaderSettledCause() async throws { try await diagnosed { try await exercise(size: .accessibility1, observesHeader: true) } }
    func testZColdMountCause() async throws { try await diagnosed { try await exerciseColdAttachment(duringTransition: true) } }
    func testNormalCause() async throws { try await diagnosed { try await exercise(size: .large) } }

    private func diagnosed(_ work: () async throws -> Void) async throws {
        CompanionConversationBuildProbe.traceKeyboardCause = true
        let names = [UIResponder.keyboardWillShowNotification, UIResponder.keyboardDidShowNotification,
            UIResponder.keyboardWillHideNotification, UIResponder.keyboardDidHideNotification,
            UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidChangeFrameNotification]
        let tokens = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { note in
                print("KEYBOARD_CAUSE_NATIVE t=\(ProcessInfo.processInfo.systemUptime) name=\(name.rawValue) main=\(Thread.isMainThread) begin=\(String(describing: note.userInfo?[UIResponder.keyboardFrameBeginUserInfoKey])) end=\(String(describing: note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey]))")
            }
        }
        defer { tokens.forEach(NotificationCenter.default.removeObserver); CompanionConversationBuildProbe.traceKeyboardCause = false }
        print("KEYBOARD_CAUSE_TEST_BEGIN t=\(ProcessInfo.processInfo.systemUptime)")
        try await work()
        print("KEYBOARD_CAUSE_TEST_RETURN t=\(ProcessInfo.processInfo.systemUptime)")
    }

    private func exercise(size: DynamicTypeSize, observesHeader: Bool = false, noInput: Bool = false, forcesLateHeader: Bool = false) async throws {
        CompanionConversationBuildProbe.deferKeyboardCauseHeaderSettlement = forcesLateHeader
        defer { CompanionConversationBuildProbe.deferKeyboardCauseHeaderSettlement = false }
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
        var counts: [String: Int] = [:]
        var samples: [(phase: String, counts: [String: Int], emptyTray: Bool)] = []
        var originalEditor: UITextView?
        var otherFixturePending = 0
        var frames: [String: CGRect] = [:]
        let layoutProbe = CompanionLayoutProbe { frames[$0] = $1 }
        var menuValues: [Bool] = [], headerValues: [Bool] = []
        var footerAvailable: Double?
        let oldFooterAvailable = CompanionConversationBuildProbe.recordFooterAvailableHeight
        CompanionConversationBuildProbe.recordFooterAvailableHeight = { current, height in
            if current == target { footerAvailable = height }
        }
        defer { CompanionConversationBuildProbe.recordFooterAvailableHeight = oldFooterAvailable }
        var ownerReceipts = 0
        var ownerReceipt: AnyCancellable?
        func trackOwner() {
            ownerReceipt?.cancel()
            ownerReceipts = 0
            // Events are signals: nested delivery may carry an older payload. Production
            // consumers read committed state; their visibility assertions below are the oracle.
            ownerReceipt = CompanionKeyboardVisibility.shared.changes.dropFirst().sink { _ in ownerReceipts += 1 }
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
            else if current == CompanionPreviewService.dispatcherTarget, kind == .pendingDecisions { otherFixturePending += 1 }
        }
        CompanionConversationBuildProbe.recordKeyboardConsumer = { kind, current, value in
            guard current == target || current == other.id else { return }
            switch kind {
            case .menus: menuValues.append(value)
            case .header: headerValues.append(value)
            }
        }
        let controller = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active).environment(\.dynamicTypeSize, size).environment(\.colorScheme, .light).environment(\.companionLayoutProbe, layoutProbe))
        // Real focus/notifications still drive visibility. The geometry controls also run with a
        // known viewport reduction, even when the simulator has a hardware keyboard attached.
        let room = KeyboardRoomController(hosted: controller)
        window.frame = scene.screen.bounds; window.rootViewController = room; window.makeKeyAndVisible()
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
        var keyboardEnd: CGRect?
        var nativeKeyboardIntersectsWindow = false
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
                    print("KEYBOARD_FRAME size=\(size) notification=\(name.rawValue) begin=\(String(describing: note.userInfo?[UIResponder.keyboardFrameBeginUserInfoKey])) end=\(String(describing: keyboardEnd)) window=\(window.bounds) controller=\(controller.view.bounds) safe=\(controller.view.safeAreaInsets)")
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
            XCTFail("Keyboard fixture did not settle")
        }
        func input(in view: UIView) -> UITextView? {
            (view as? UITextView) ?? view.subviews.lazy.compactMap { input(in: $0) }.first
        }
        func recordPhase(_ phase: String, emptyTray: Bool = true) {
            let converted = keyboardEnd.map { window.screen.coordinateSpace.convert($0, to: window) }
            let intersection = converted.map { window.bounds.intersection($0) }
            print("KEYBOARD_GEOMETRY controlled=\(room.controlsAvailableRoom) size=\(size) phase=\(phase) footerAvailable=\(String(describing: footerAvailable)) frameScreen=\(String(describing: keyboardEnd)) frameWindow=\(String(describing: converted)) overlap=\(String(describing: intersection)) windowBounds=\(window.bounds) windowFrame=\(window.frame) controllerFrame=\(controller.view.frame) controllerBounds=\(controller.view.bounds) safe=\(controller.view.safeAreaInsets) editor=\(String(describing: input(in: window).map { $0.convert($0.bounds, to: window) })) end=\(String(describing: frames["\(target.agentID)/companion-transcript-end"]))")
            print("KEYBOARD_CAUSE_PHASE_END t=\(ProcessInfo.processInfo.systemUptime) size=\(size) phase=\(phase)")
            print("KEYBOARD_OBSERVATION size=\(size) phase=\(phase) counts=\(counts) otherFixturePending=\(otherFixturePending) menus=\(menuValues) header=\(headerValues) visible=\(CompanionKeyboardVisibility.shared.isVisible)")
            samples.append((phase, counts, emptyTray))
            let current = input(in: window)
            print("KEYBOARD_FOCUS phase=\(phase) current=\(String(describing: current.map(ObjectIdentifier.init))) first=\(current?.isFirstResponder == true) original=\(String(describing: originalEditor.map(ObjectIdentifier.init))) originalFirst=\(originalEditor?.isFirstResponder == true) originalAttached=\(originalEditor?.window === window) key=\(window.isKeyWindow) app=\(UIApplication.shared.applicationState.rawValue)")
        }
        try await settle(quietTicks: 20)
        for key in ["conversation", "timeline", "previews", "grantFooter", "pendingDecisions"] {
            XCTAssertGreaterThan(counts[key, default: 0], 0, "Mounted positive control: \(key)")
        }
        XCTAssertFalse(menuValues.isEmpty)
        XCTAssertFalse(headerValues.isEmpty)
        let editor = try XCTUnwrap(input(in: window))
        originalEditor = editor
        let endKey = "\(target.agentID)/companion-transcript-end"
        let closedEndHeight = try XCTUnwrap(frames[endKey]).height
        let closedAvailableHeight = try XCTUnwrap(footerAvailable)
        if noInput {
            print("KEYBOARD_CAUSE_RESET t=\(ProcessInfo.processInfo.systemUptime) phase=no-input")
            counts = [:]
            try await Task.sleep(for: .milliseconds(1200))
            try await settle()
            recordPhase("no-input")
            XCTAssertEqual(counts["conversation", default: 0], 0, "No-input diagnostic conversation")
            XCTAssertEqual(counts["timeline", default: 0], 0, "No-input diagnostic timeline")
            return
        }
        for repeatIndex in 1...2 {
            // First prove a fixed reduction independent of Simulator settings. The second pair
            // uses native keyboard avoidance when the first real frame intersected the window.
            room.controlsAvailableRoom = repeatIndex == 1 || !nativeKeyboardIntersectsWindow
            if observesHeader {
                try await HostedHeaderSettlement.wait(in: window, target: target, title: agent.displayName) { counts.values.reduce(0, +) }
                try await settle()
            }
            print("KEYBOARD_CAUSE_RESET t=\(ProcessInfo.processInfo.systemUptime) repeat=\(repeatIndex) room=\(room.controlsAvailableRoom)")
            counts = [:]; otherFixturePending = 0; menuValues = []; headerValues = []
            trackOwner()
            let shown = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil)
            if forcesLateHeader && repeatIndex == 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    print("KEYBOARD_CAUSE_FORCE_HEADER_RELEASE t=\(ProcessInfo.processInfo.systemUptime)")
                    CompanionConversationBuildProbe.deferKeyboardCauseHeaderSettlement = false
                    func sample(_ view: UIView) {
                        (view as? CompanionToolbarIdentityCenter.Anchor)?.requestSample()
                        view.subviews.forEach(sample)
                    }
                    sample(window)
                }
            }
            XCTAssertTrue(editor.becomeFirstResponder())
            await fulfillment(of: [shown], timeout: 10)
            try await settle()
            XCTAssertTrue(editor.isFirstResponder)
            XCTAssertEqual(ownerReceipts, 1, "The owner publishes native show once")
            recordPhase("show-\(repeatIndex)")
            XCTAssertLessThan(try XCTUnwrap(footerAvailable), closedAvailableHeight,
                              "The footer receives less available room while editing")
            if room.controlsAvailableRoom {
                XCTAssertEqual(closedAvailableHeight - (try XCTUnwrap(footerAvailable)),
                               Double(KeyboardRoomController.keyboardInset), accuracy: 0.5,
                               "The footer receives the known reduction in available room")
            }
            XCTAssertTrue(menuValues.contains(true), "Menu placement observes keyboard show")
            if size.isAccessibilitySize {
                XCTAssertTrue(headerValues.contains(true), "Large-text banner compacts")
                XCTAssertLessThan(try XCTUnwrap(frames[endKey]).height, closedEndHeight,
                                  "The end spacer still caps itself to the smaller accessibility viewport")
            }
            XCTAssertGreaterThan(counts["grantFooter", default: 0], 0, "Footer responds to native available room")

            if observesHeader {
                try await HostedHeaderSettlement.wait(in: window, target: target, title: agent.displayName) { counts.values.reduce(0, +) }
                try await settle()
            }
            print("KEYBOARD_CAUSE_RESET t=\(ProcessInfo.processInfo.systemUptime) repeat=\(repeatIndex) room=\(room.controlsAvailableRoom)")
            counts = [:]; otherFixturePending = 0; menuValues = []; headerValues = []
            trackOwner()
            let hidden = expectation(forNotification: UIResponder.keyboardDidHideNotification, object: nil)
            XCTAssertTrue(editor.resignFirstResponder())
            await fulfillment(of: [hidden], timeout: 10)
            try await settle()
            recordPhase("hide-\(repeatIndex)")
            XCTAssertEqual(try XCTUnwrap(footerAvailable), closedAvailableHeight, accuracy: 0.5,
                           "The footer restores its available room after dismissal")
            XCTAssertEqual(ownerReceipts, 1, "The owner publishes native hide once")
            XCTAssertTrue(menuValues.contains(false), "Menu placement observes keyboard hide")
            if size.isAccessibilitySize {
                XCTAssertTrue(headerValues.contains(false), "Large-text banner expands")
                XCTAssertEqual(try XCTUnwrap(frames[endKey]).height, closedEndHeight, accuracy: 0.5,
                               "The end spacer restores its roomy height")
            }
        }

        // The empty mounted sheet host must acquire real fit inputs when a request arrives during editing.
        // Keep these geometry controls deterministic even with a hardware keyboard attached.
        room.controlsAvailableRoom = true
        let shownForRequest = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil)
        XCTAssertTrue(editor.becomeFirstResponder())
        await fulfillment(of: [shownForRequest], timeout: 10)
        try await settle()
        counts = [:]; otherFixturePending = 0
        var approval = CompanionApproval(id: "keyboard-request", toolName: "Edit", summary: "Request arriving while editing",
            options: [.init(id: "allow", label: "Allow once", kind: .allowOnce)])
        store.apply(.upsert(target, .approval(approval), sequence: 5_001))
        try await settle()
        XCTAssertGreaterThan(counts["pendingDecisions", default: 0], 0, "New request renders in the previously empty tray")
        let tray = try XCTUnwrap(frames["\(target.agentID)/companion-pinned-decision"])
        XCTAssertGreaterThanOrEqual(tray.height, 44, "The new request has real controls, not an empty fit budget")
        XCTAssertLessThanOrEqual(tray.maxY, editor.convert(editor.bounds, to: window).minY + 1)
        XCTAssertTrue(editor === input(in: window) && editor.isFirstResponder, "Request arrival preserves the native editor")
        if observesHeader {
            try await HostedHeaderSettlement.wait(in: window, target: target, title: agent.displayName) { counts.values.reduce(0, +) }
            try await settle()
        }
        print("KEYBOARD_CAUSE_RESET t=\(ProcessInfo.processInfo.systemUptime) phase=hide-with-request")
        counts = [:]; otherFixturePending = 0
        let hiddenWithRequest = expectation(forNotification: UIResponder.keyboardDidHideNotification, object: nil)
        XCTAssertTrue(editor.resignFirstResponder())
        await fulfillment(of: [hiddenWithRequest], timeout: 10)
        try await settle()
        recordPhase("hide-with-request", emptyTray: false)
        XCTAssertGreaterThan(counts["pendingDecisions", default: 0], 0, "Nonempty tray expands with its real budget")
        if observesHeader {
            try await HostedHeaderSettlement.wait(in: window, target: target, title: agent.displayName) { counts.values.reduce(0, +) }
            try await settle()
        }
        print("KEYBOARD_CAUSE_RESET t=\(ProcessInfo.processInfo.systemUptime) phase=show-with-request")
        counts = [:]; otherFixturePending = 0
        let shownWithRequest = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil)
        XCTAssertTrue(editor.becomeFirstResponder())
        await fulfillment(of: [shownWithRequest], timeout: 10)
        try await settle()
        XCTAssertTrue(editor === input(in: window) && editor.isFirstResponder, "The populated tray preserves native focus on re-show")
        recordPhase("show-with-request", emptyTray: false)
        XCTAssertGreaterThan(counts["pendingDecisions", default: 0], 0, "Nonempty tray compacts with its real budget")
        let compactTray = try XCTUnwrap(frames["\(target.agentID)/companion-pinned-decision"])
        XCTAssertGreaterThanOrEqual(compactTray.height, 44)
        XCTAssertLessThanOrEqual(compactTray.maxY, editor.convert(editor.bounds, to: window).minY + 1)
        approval.resolution = .allowed
        store.apply(.upsert(target, .approval(approval), sequence: 5_002))
        try await settle()
        if observesHeader {
            try await HostedHeaderSettlement.wait(in: window, target: target, title: agent.displayName) { counts.values.reduce(0, +) }
            try await settle()
        }
        print("KEYBOARD_CAUSE_RESET t=\(ProcessInfo.processInfo.systemUptime) phase=hide-after-empty")
        counts = [:]; otherFixturePending = 0
        let hiddenAfterRequest = expectation(forNotification: UIResponder.keyboardDidHideNotification, object: nil)
        XCTAssertTrue(editor.resignFirstResponder())
        await fulfillment(of: [hiddenAfterRequest], timeout: 10)
        try await settle()
        recordPhase("hide-after-emptying-tray")

        // Hardware focus is not software-keyboard visibility. A frame-only change (rotation/interactive
        // movement) must not publish another visibility transition or rebuild the transcript.
        counts = [:]; otherFixturePending = 0; menuValues = []
        NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        try await settle()
        recordPhase("frame-only")
        XCTAssertTrue(menuValues.isEmpty)

        // A newly mounted chat must inherit an already-visible keyboard, without waiting for another show.
        let shownForSwitch = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil)
        XCTAssertTrue(editor.becomeFirstResponder())
        await fulfillment(of: [shownForSwitch], timeout: 10)
        try await settle()
        menuValues = []
        controller.rootView = NavigationStack {
            CompanionConversationView(store: store, agent: other)
        }.environment(\.scenePhase, .active).environment(\.dynamicTypeSize, size).environment(\.colorScheme, .light).environment(\.companionLayoutProbe, layoutProbe)
        try await settle()
        XCTAssertTrue(menuValues.contains(true), "New chat inherits live keyboard state")
        let switchedEditor = try XCTUnwrap(input(in: window))
        XCTAssertTrue(switchedEditor.isFirstResponder, "Switching the chat keeps the native keyboard open")
        let hiddenAfterSwitch = expectation(forNotification: UIResponder.keyboardDidHideNotification, object: nil)
        XCTAssertTrue(switchedEditor.resignFirstResponder())
        await fulfillment(of: [hiddenAfterSwitch], timeout: 10)
        try await settle()
        XCTAssertEqual(menuValues.last, false)

        // Evaluate immutable phase receipts after native focus work. XCTest failure diagnostics
        // must not perturb the keyboard sequence that the remaining controls are measuring.
        var failures: [String] = []
        for sample in samples {
            for key in ["conversation", "timeline"] {
                let count = sample.counts[key, default: 0]
                if count != 0 { failures.append("\(sample.phase): \(key)=\(count), expected 0") }
            }
            // #1307: the identical hosted AX fixture on main measured 2–4 preview updates
            // per transition; this PR measured at most 2. Keep that tighter ceiling while
            // existing layout/context updates remain. Normal-size preview stays exactly zero.
            let maximumPreview = size.isAccessibilitySize && sample.phase != "frame-only" ? 2 : 0
            let previews = sample.counts["previews", default: 0]
            if !(0...maximumPreview).contains(previews) {
                failures.append("\(sample.phase): previews=\(previews), expected 0...\(maximumPreview) (AX baseline: #1307)")
            }
            if sample.emptyTray && !size.isAccessibilitySize {
                let pending = sample.counts["pendingDecisions", default: 0]
                if pending != 0 { failures.append("\(sample.phase): empty pendingDecisions=\(pending), expected 0") }
            }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }
}

/// A fixed child viewport keeps the layout acceptance independent of Simulator keyboard settings.
/// Its short viewport ends above the native keyboard, so the inset is never applied twice.
@MainActor private final class KeyboardRoomController: UIViewController {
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
