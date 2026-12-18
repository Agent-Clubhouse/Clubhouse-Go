import XCTest
import SwiftUI
import UIKit
import ClubhouseTransport
@testable import ClubhouseGo

/// Hosted iOS 26.5 verification for inline mid-call Dispatcher Chat lock (#5929 / Desktop PR #5934):
/// - Dispatcher Chat composer disables text input, Send, hardware Return, slash menu (/clear), attach, and paste when `voiceCallActive == true`.
/// - Concise inline disabled reason renders inside the composer without adding any top banner or status bar.
/// - Non-Dispatcher agent chats remain fully enabled on the same host during an active voice call.
/// - `Needs you` approval and question cards remain interactive on Dispatcher Chat during an active voice call.
/// - Toggling `voiceCallActive` causes 0 settled-transcript redraws on Dispatcher Chat and 0 redraws on non-Dispatcher chats.
@MainActor final class CompanionDispatcherVoiceLockHostedTests: XCTestCase {
    private func makeKeyWindow(size: CGSize = CGSize(width: 430, height: 932)) throws -> (window: UIWindow, previous: UIWindow?) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        return (window, previous)
    }

    private func pump(_ window: UIWindow, cycles: Int = 15, stepMs: Int = 20) async throws {
        for _ in 0..<cycles {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(stepMs))
        }
    }

    private func findInput(in view: UIView) -> UITextView? {
        (view as? UITextView) ?? view.subviews.lazy.compactMap(findInput(in:)).first
    }

    private func accessibilityElements(in root: Any) -> [NSObject] {
        var found: [NSObject] = []
        var visited: Set<ObjectIdentifier> = []
        func walk(_ node: Any) {
            let obj = node as AnyObject
            guard visited.insert(ObjectIdentifier(obj)).inserted else { return }
            if let ns = obj as? NSObject { found.append(ns) }
            if let view = obj as? UIView {
                for sub in view.subviews { walk(sub) }
            }
            if let ns = obj as? NSObject {
                if let elements = ns.accessibilityElements {
                    for child in elements { walk(child) }
                }
                let count = ns.accessibilityElementCount()
                if count > 0, count != NSNotFound {
                    for index in 0..<count {
                        if let child = ns.accessibilityElement(at: index) { walk(child) }
                    }
                }
            }
        }
        walk(root)
        return found
    }

    private func accessibilityIdentifier(of element: NSObject) -> String? {
        if let identified = element as? UIAccessibilityIdentification, let id = identified.accessibilityIdentifier {
            return id
        }
        let selector = NSSelectorFromString("accessibilityIdentifier")
        if element.responds(to: selector),
           let value = element.perform(selector)?.takeUnretainedValue() as? String {
            return value
        }
        return nil
    }

    private func findElement(identifier: String, in window: UIWindow) -> NSObject? {
        accessibilityElements(in: window).first { accessibilityIdentifier(of: $0) == identifier }
    }

    private func makeHosts(voiceCallActive: Bool, now: Date = Date(timeIntervalSince1970: 1_760_000_000)) -> [CompanionHost] {
        var hosts = CompanionPreviewService.hosts(now: now, dispatcher: true)
        hosts[0].attachments = .init(imageTypes: ["image/png"], maxImageBytes: 5_000_000, maxCount: 4)
        hosts[0].dispatcher?.voiceCallActive = voiceCallActive
        if var disp = hosts[0].dispatcher?.agent {
            disp.status = .idle
            disp.capabilities = [.chat, .steer, .queue, .approve, .answer, .images, .slashCommands]
            disp.slashCommands = [.init(name: "clear", description: "Start a fresh context"), .init(name: "compact")]
            hosts[0].dispatcher?.agent = disp
        }
        for pIdx in hosts[0].projects.indices {
            for aIdx in hosts[0].projects[pIdx].agents.indices {
                hosts[0].projects[pIdx].agents[aIdx].status = .idle
                hosts[0].projects[pIdx].agents[aIdx].capabilities = [.chat, .steer, .queue, .approve, .answer, .images, .slashCommands]
                hosts[0].projects[pIdx].agents[aIdx].slashCommands = [.init(name: "clear", description: "Start a fresh context")]
            }
        }
        return hosts
    }

    private func pressHardwareReturn(_ input: UITextView) {
        let press = VoiceLockReturnPress()
        input.pressesBegan([press], with: nil)
        input.pressesEnded([press], with: nil)
    }

    // MARK: - 1. Dispatcher Chat Inline Lock & Unlock

    func testDispatcherChatComposerLocksInlineDuringVoiceCallAndUnlocksCleanly() async throws {
        let service = VoiceLockHostedServiceSpy()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.dispatcherTarget
        store.apply(.hosts(makeHosts(voiceCallActive: false)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        var latestSnapshot: CompanionConversationComposer.VoiceLockProbe.Snapshot?
        let oldProbe = CompanionConversationComposer.VoiceLockProbe.onRender
        CompanionConversationComposer.VoiceLockProbe.onRender = { snapshot in
            if snapshot.target == target { latestSnapshot = snapshot }
        }

        let priorPasteboardItems = UIPasteboard.general.items
        let (window, previous) = try makeKeyWindow()
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            UIPasteboard.general.items = priorPasteboardItems
            CompanionConversationComposer.VoiceLockProbe.onRender = oldProbe
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.shutdown()
        }

        try await pump(window, cycles: 20)
        let input = try XCTUnwrap(findInput(in: window))
        XCTAssertTrue(input.isEditable && input.isUserInteractionEnabled, "Dispatcher composer starts enabled")
        XCTAssertTrue(store.canSend(target))

        // Open the /clear slash menu while unlocked.
        store.setDraft("/cl", for: target)
        XCTAssertTrue(input.becomeFirstResponder())
        try await pump(window, cycles: 15)
        let unlockedSnap = try XCTUnwrap(latestSnapshot)
        XCTAssertFalse(unlockedSnap.isVoiceLocked)
        XCTAssertTrue(unlockedSnap.sendEnabled)
        XCTAssertFalse(unlockedSnap.attachDisabled)
        XCTAssertEqual(unlockedSnap.slashCommandsVisible, ["clear"], "/clear slash menu must appear while unlocked")
        XCTAssertNil(unlockedSnap.caption, "No lock caption while unlocked")

        // Engage mid-call voice lock.
        store.apply(.hosts(makeHosts(voiceCallActive: true)))
        try await pump(window, cycles: 20)

        XCTAssertTrue(store.isDispatcherVoiceLocked(target))
        XCTAssertFalse(store.canSend(target))
        XCTAssertTrue(store.canOperate(target), "canOperate must remain true for Needs you and voice controls")
        XCTAssertFalse(input.isFirstResponder, "Focus must be dismissed when voice lock engages")
        XCTAssertFalse(input.isEditable, "UITextView.isEditable must be false while voice-locked")

        let lockedSnap = try XCTUnwrap(latestSnapshot)
        XCTAssertTrue(lockedSnap.isVoiceLocked)
        XCTAssertFalse(lockedSnap.sendEnabled, "Send button must be disabled while voice-locked")
        XCTAssertTrue(lockedSnap.attachDisabled, "Attach button must be disabled while voice-locked")
        XCTAssertTrue(lockedSnap.slashCommandsVisible.isEmpty, "Slash menu including /clear must hide when voice-locked")
        XCTAssertEqual(lockedSnap.caption, CompanionDispatcher.voiceCallInlineLockReason,
                       "Inline disabled reason must show in composer caption")
        XCTAssertEqual(lockedSnap.placeholder, CompanionDispatcher.voiceCallInlineLockReason,
                       "Inline disabled reason must show in composer placeholder")

        // Strict UX rule: NO top recovery/status banner added while voice-locked on a connected host.
        XCTAssertFalse(CompanionRecoveryStatus(connection: .connected, isLoading: false,
                                               requiresResync: false, error: nil).isVisible)
        XCTAssertNil(findElement(identifier: "companion-recovery-details", in: window))
        XCTAssertNil(findElement(identifier: "companion-recovery-retry", in: window))

        // Image paste and hardware Return are blocked while locked.
        UIPasteboard.general.image = UIImage(data: CompanionSampleImage.png(index: 0))
        XCTAssertFalse(input.canPerformAction(#selector(UIResponder.paste(_:)), withSender: nil), "Image paste must be refused while locked")
        pressHardwareReturn(input)
        try await pump(window, cycles: 10)
        XCTAssertTrue(service.sent.isEmpty, "Hardware Return must not send while voice-locked")

        store.addAttachments([
            CompanionImageAttachment(id: "locked-img", bytes: CompanionImageBytes(CompanionSampleImage.png(index: 0)),
                                     mimeType: "image/png", width: 10, height: 10)
        ], to: target)
        XCTAssertNil(store.attachmentDrafts[target], "Attachment addition must be blocked while voice-locked")

        // Unlock when the voice call ends.
        store.apply(.hosts(makeHosts(voiceCallActive: false)))
        try await pump(window, cycles: 20)

        XCTAssertFalse(store.isDispatcherVoiceLocked(target))
        XCTAssertTrue(store.canSend(target))
        let unlockedInput = try XCTUnwrap(findInput(in: window))
        XCTAssertTrue(unlockedInput.isEditable && unlockedInput.isUserInteractionEnabled, "Composer unlocks cleanly after call ends")
        let relockedSnap = try XCTUnwrap(latestSnapshot)
        XCTAssertFalse(relockedSnap.isVoiceLocked)
        XCTAssertTrue(relockedSnap.sendEnabled, "Send button re-enables with existing draft after unlock")
        XCTAssertFalse(relockedSnap.attachDisabled, "Attach button re-enables after unlock")
        XCTAssertNil(relockedSnap.caption)
    }

    // MARK: - 2. Non-Dispatcher Agent Composer Unaffected

    func testNonDispatcherAgentComposerStaysInteractiveWhenVoiceCallIsActive() async throws {
        let service = VoiceLockHostedServiceSpy()
        let store = CompanionStore(service: service)
        let workerTarget = CompanionPreviewService.target
        store.apply(.hosts(makeHosts(voiceCallActive: true)))
        await store.load(workerTarget)
        let worker = try XCTUnwrap(store.agent(for: workerTarget))

        var latestSnapshot: CompanionConversationComposer.VoiceLockProbe.Snapshot?
        let oldProbe = CompanionConversationComposer.VoiceLockProbe.onRender
        CompanionConversationComposer.VoiceLockProbe.onRender = { snapshot in
            if snapshot.target == workerTarget { latestSnapshot = snapshot }
        }

        let (window, previous) = try makeKeyWindow()
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: worker)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionConversationComposer.VoiceLockProbe.onRender = oldProbe
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.shutdown()
        }

        try await pump(window, cycles: 20)
        XCTAssertFalse(store.isDispatcherVoiceLocked(workerTarget))
        XCTAssertTrue(store.canSend(workerTarget))

        let input = try XCTUnwrap(findInput(in: window))
        XCTAssertTrue(input.isEditable && input.isUserInteractionEnabled, "Non-Dispatcher composer must remain enabled")

        store.setDraft("Run unit tests", for: workerTarget)
        try await pump(window, cycles: 10)
        let snap = try XCTUnwrap(latestSnapshot)
        XCTAssertFalse(snap.isVoiceLocked)
        XCTAssertTrue(snap.sendEnabled)
        XCTAssertFalse(snap.attachDisabled)
        XCTAssertNil(snap.caption)

        await store.sendDraft(to: workerTarget)
        XCTAssertEqual(service.sent.map(\.text), ["Run unit tests"])
    }

    // MARK: - 3. Needs You Approval & Question Cards Stay Interactive on Dispatcher Chat

    func testDispatcherNeedsYouApprovalsAndQuestionsRemainInteractiveDuringVoiceCall() async throws {
        let service = VoiceLockHostedServiceSpy()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.dispatcherTarget
        store.apply(.hosts(makeHosts(voiceCallActive: true)))
        await store.load(target)

        let approval = CompanionApproval(
            id: "perm-voice-1",
            toolName: "Bash",
            summary: "git status",
            title: "Run deploy check",
            options: [.init(id: "allow", label: "Allow", kind: .allowOnce)]
        )
        let question = CompanionQuestion(
            id: "q-voice-1",
            prompts: [.init(
                id: "env",
                text: "Which environment?",
                options: [.init(id: "staging", label: "Staging", detail: nil)],
                allowsMultiple: false,
                allowsFreeText: false
            )]
        )
        store.apply(.timeline(target, items: [.approval(approval), .question(question)], sequence: 10, reset: true, sessionID: "s-voice-dec"))
        let agent = try XCTUnwrap(store.agent(for: target))

        let (window, previous) = try makeKeyWindow()
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.shutdown()
        }

        try await pump(window, cycles: 20)
        XCTAssertTrue(store.isDispatcherVoiceLocked(target))
        XCTAssertFalse(store.canSend(target))
        XCTAssertTrue(store.canOperate(target))

        // Respond to both the pending approval and question while voiceCallActive == true.
        await store.respond(approval, option: approval.options[0], target: target)
        await store.answer(question, answers: ["env": .choices(["staging"])], target: target)

        XCTAssertEqual(service.answeredApprovals, ["perm-voice-1:allow"])
        XCTAssertEqual(service.answeredQuestions, ["q-voice-1"])
    }

    // MARK: - 4. Performance Isolation (#1289, #1316/#1331)

    func testVoiceCallActiveToggleNeverRedrawsSettledTranscriptOrNonDispatcherChat() async throws {
        let service = CompanionPreviewService(showsDispatcher: true)
        let store = CompanionStore(service: service)
        let dispatcherTarget = CompanionPreviewService.dispatcherTarget
        store.apply(.hosts(makeHosts(voiceCallActive: false)))
        await store.load(dispatcherTarget)
        let dispatcher = try XCTUnwrap(store.agent(for: dispatcherTarget))

        let settled: [CompanionTimelineItem] = (0..<8).map {
            .message(.init(id: "voice-settled-\($0)", role: $0.isMultiple(of: 2) ? .user : .assistant, text: "Settled item \($0)"))
        }
        store.apply(.timeline(dispatcherTarget, items: settled + [.message(.init(id: "voice-tail", role: .assistant, text: "Latest reply"))],
                              sequence: 8_000, reset: true, sessionID: "voice-iso"))

        var counts: [String: Int] = [:]
        let oldBody = CompanionConversationBuildProbe.record
        let oldChrome = CompanionConversationBuildProbe.recordChrome
        let oldMessage = CompanionConversationBuildProbe.recordMessage
        let oldSettled = CompanionConversationBuildProbe.recordSettledSection
        CompanionConversationBuildProbe.record = { kind, target in
            counts["\(target.agentID):\(kind == .body ? "body" : "timeline")", default: 0] += 1
        }
        CompanionConversationBuildProbe.recordChrome = { kind, target in
            counts["\(target.agentID):\(kind == .header ? "header" : "composer")", default: 0] += 1
        }
        CompanionConversationBuildProbe.recordMessage = { counts[$0, default: 0] += 1 }
        CompanionConversationBuildProbe.recordSettledSection = { target, _ in
            counts["\(target.agentID):settled-section", default: 0] += 1
        }

        let (window, previous) = try makeKeyWindow()
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: dispatcher)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionConversationBuildProbe.record = oldBody
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordMessage = oldMessage
            CompanionConversationBuildProbe.recordSettledSection = oldSettled
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }

        try await HostedHeaderSettlement.wait(in: window, target: dispatcherTarget, title: dispatcher.displayName) {
            counts.values.reduce(0, +)
        }
        try await pump(window, cycles: 25)
        XCTAssertGreaterThan(counts["\(dispatcherTarget.agentID):settled-section", default: 0], 0, "Settled section must have mounted")
        XCTAssertGreaterThan(counts["voice-settled-0", default: 0], 0, "Settled rows must have mounted")

        // Toggle voiceCallActive false -> true -> false on Dispatcher Chat: ZERO settled-transcript redraws!
        counts = [:]
        store.apply(.hosts(makeHosts(voiceCallActive: true)))
        try await pump(window, cycles: 20)
        store.apply(.hosts(makeHosts(voiceCallActive: false)))
        try await pump(window, cycles: 20)

        XCTAssertGreaterThan(counts["\(dispatcherTarget.agentID):composer", default: 0], 0, "Composer must update for voice lock")
        XCTAssertEqual(counts["\(dispatcherTarget.agentID):settled-section", default: 0], 0,
                       "Toggling voiceCallActive must never rebuild the settled transcript section")
        for index in 0..<8 {
            XCTAssertEqual(counts["voice-settled-\(index)", default: 0], 0,
                           "Toggling voiceCallActive must never redraw settled row \(index)")
        }

        // Now mount a non-Dispatcher agent on the same host and verify toggling voiceCallActive does ZERO work on it.
        let workerTarget = CompanionPreviewService.target
        await store.load(workerTarget)
        let worker = try XCTUnwrap(store.agent(for: workerTarget))
        store.apply(.timeline(workerTarget, items: settled + [.message(.init(id: "worker-tail", role: .assistant, text: "Worker reply"))],
                              sequence: 9_000, reset: true, sessionID: "worker-iso"))
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: worker)
        }.environment(\.scenePhase, .active))
        try await HostedHeaderSettlement.wait(in: window, target: workerTarget, title: worker.displayName) {
            counts.values.reduce(0, +)
        }
        try await pump(window, cycles: 25)

        counts = [:]
        store.apply(.hosts(makeHosts(voiceCallActive: true)))
        try await pump(window, cycles: 20)
        store.apply(.hosts(makeHosts(voiceCallActive: false)))
        try await pump(window, cycles: 20)

        XCTAssertEqual(counts["\(workerTarget.agentID):body", default: 0], 0,
                       "Non-Dispatcher conversation body must ignore Dispatcher voiceCallActive toggles")
        XCTAssertEqual(counts["\(workerTarget.agentID):composer", default: 0], 0,
                       "Non-Dispatcher composer must ignore Dispatcher voiceCallActive toggles")
        XCTAssertEqual(counts["\(workerTarget.agentID):settled-section", default: 0], 0,
                       "Non-Dispatcher settled transcript must ignore Dispatcher voiceCallActive toggles")
    }

    // MARK: - 5. Failed Row Retry State Updates Cleanly in Settled & Tail Sections

    func testFailedMessageRowInSettledAndTailUpdatesCanRetryWhenVoiceCallActiveToggles() async throws {
        let service = CompanionPreviewService(showsDispatcher: true)
        let store = CompanionStore(service: service)
        let dispatcherTarget = CompanionPreviewService.dispatcherTarget
        store.apply(.hosts(makeHosts(voiceCallActive: false)))
        await store.load(dispatcherTarget)
        let dispatcher = try XCTUnwrap(store.agent(for: dispatcherTarget))

        var settled: [CompanionTimelineItem] = (0..<8).map { index in
            if index == 2 {
                return .message(.init(
                    id: "voice-failed-settled",
                    role: .user,
                    text: "Settled failed message",
                    delivery: .failed("Offline"),
                    clientCommandID: "cmd-settled-failed"
                ))
            }
            return .message(.init(
                id: "voice-ok-settled-\(index)",
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: "Settled item \(index)"
            ))
        }
        let tailFailed = CompanionTimelineItem.message(.init(
            id: "voice-failed-tail",
            role: .user,
            text: "Tail failed message",
            delivery: .failed("Offline"),
            clientCommandID: "cmd-tail-failed"
        ))
        settled.append(tailFailed)
        store.apply(.timeline(dispatcherTarget, items: settled, sequence: 10_000, reset: true, sessionID: "voice-failed-iso"))

        var messageCounts: [String: Int] = [:]
        var settledSectionCount = 0
        let oldMessage = CompanionConversationBuildProbe.recordMessage
        let oldSettled = CompanionConversationBuildProbe.recordSettledSection
        CompanionConversationBuildProbe.recordMessage = { messageCounts[$0, default: 0] += 1 }
        CompanionConversationBuildProbe.recordSettledSection = { target, _ in
            if target == dispatcherTarget { settledSectionCount += 1 }
        }

        let (window, previous) = try makeKeyWindow()
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: dispatcher)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionConversationBuildProbe.recordMessage = oldMessage
            CompanionConversationBuildProbe.recordSettledSection = oldSettled
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }

        try await HostedHeaderSettlement.wait(in: window, target: dispatcherTarget, title: dispatcher.displayName) {
            settledSectionCount + messageCounts.values.reduce(0, +)
        }
        try await pump(window, cycles: 25)
        XCTAssertGreaterThan(settledSectionCount, 0)
        XCTAssertGreaterThan(messageCounts["voice-failed-settled", default: 0], 0)
        XCTAssertGreaterThan(messageCounts["voice-failed-tail", default: 0], 0)

        // Toggle voiceCallActive false -> true: canRetry flips true -> false.
        // Only the failed rows (settled + tail) should update; non-failed settled rows must stay at 0 redraws.
        messageCounts = [:]
        settledSectionCount = 0
        store.apply(.hosts(makeHosts(voiceCallActive: true)))
        try await pump(window, cycles: 20)

        XCTAssertFalse(store.canSend(dispatcherTarget))
        XCTAssertGreaterThan(settledSectionCount, 0, "Settled section with a failed message must update when canRetry changes")
        XCTAssertGreaterThan(messageCounts["voice-failed-settled", default: 0], 0,
                             "Failed settled row must update its canRetry state when voiceCallActive engages")
        XCTAssertGreaterThan(messageCounts["voice-failed-tail", default: 0], 0,
                             "Failed tail row must update its canRetry state when voiceCallActive engages")
        for index in 0..<8 where index != 2 {
            XCTAssertEqual(messageCounts["voice-ok-settled-\(index)", default: 0], 0,
                           "Non-failed settled row \(index) must not redraw when only canRetry changes")
        }

        // Toggle voiceCallActive true -> false: canRetry flips false -> true cleanly.
        messageCounts = [:]
        settledSectionCount = 0
        store.apply(.hosts(makeHosts(voiceCallActive: false)))
        try await pump(window, cycles: 20)

        XCTAssertTrue(store.canSend(dispatcherTarget))
        XCTAssertGreaterThan(settledSectionCount, 0, "Settled section with a failed message must update when canRetry re-enables")
        XCTAssertGreaterThan(messageCounts["voice-failed-settled", default: 0], 0,
                             "Failed settled row must update its canRetry state when voiceCallActive clears")
        XCTAssertGreaterThan(messageCounts["voice-failed-tail", default: 0], 0,
                             "Failed tail row must update its canRetry state when voiceCallActive clears")
        for index in 0..<8 where index != 2 {
            XCTAssertEqual(messageCounts["voice-ok-settled-\(index)", default: 0], 0,
                           "Non-failed settled row \(index) must not redraw when only canRetry re-enables")
        }
    }
}

private final class VoiceLockReturnKey: UIKey {
    private let _keyCode: UIKeyboardHIDUsage
    init(keyCode: UIKeyboardHIDUsage = .keyboardReturnOrEnter) { _keyCode = keyCode; super.init() }
    required init?(coder: NSCoder) { nil }
    override var keyCode: UIKeyboardHIDUsage { _keyCode }
    override var modifierFlags: UIKeyModifierFlags { [] }
    override var characters: String { "\r" }
    override var charactersIgnoringModifiers: String { "\r" }
}

private final class VoiceLockReturnPress: UIPress {
    private let returnKey = VoiceLockReturnKey()
    override var key: UIKey? { returnKey }
}

@MainActor private final class VoiceLockHostedServiceSpy: CompanionService {
    nonisolated deinit {}
    var sent: [CompanionSendRequest] = []
    var answeredApprovals: [String] = []
    var answeredQuestions: [String] = []

    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        .init(
            items: [],
            lastSequence: 0,
            sessionID: "s-\(target.agentID)",
            capabilities: [.chat, .steer, .queue, .approve, .answer, .images, .slashCommands]
        )
    }
    func reconnect(hostID: String) async {}
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt {
        sent.append(request)
        return .init(clientCommandID: request.clientCommandID)
    }
    func upload(_ image: CompanionImageAttachment, target: CompanionTarget) async throws -> String { image.id }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func sleepAgent(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt {
        throw CompanionServiceError.unavailable("Synthetic service")
    }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {
        answeredApprovals.append("\(approvalID):\(optionID)")
    }
    func answer(_ questionID: String, answers: [String: CompanionAnswer], target: CompanionTarget, clientCommandID: String) async throws {
        answeredQuestions.append(questionID)
    }
}
