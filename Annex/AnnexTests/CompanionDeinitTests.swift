import XCTest
import SwiftUI
import AVFoundation
import WebKit
import ClubhouseTransport
@testable import ClubhouseGo

private enum DeinitTestLocal { @TaskLocal static var marker = 0 }

/// No OS/runtime guard: CI exercises the same no-current-task release on its installed runtime.
@MainActor final class CompanionDeinitTests: XCTestCase {
    func testRealHoldersReleaseInsideSynchronousTaskLocalWithoutACurrentTask() async {
        print("DEINIT_REGRESSION runtime=\(ProcessInfo.processInfo.operatingSystemVersionString)")
        await withCheckedContinuation { done in
            DispatchQueue.main.async {
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertFalse(withUnsafeCurrentTask { $0 != nil })
                DeinitTestLocal.$marker.withValue(1) {
                    for _ in 0..<100 {
                        Self.releaseHolders()
                    }
                }
                let source = AnnexTelemetry(); source.setEnabled(true)
                AnnexTelemetry.$current.withValue(source.begin(.navigation)) { Self.releaseHolders() }
                done.resume()
            }
        }
    }

    func testRuntimeWithProviderFlowReleasesInsideTaskLocalWithoutACurrentTask() async {
        await withCheckedContinuation { done in
            DispatchQueue.main.async {
                XCTAssertFalse(withUnsafeCurrentTask { $0 != nil })
                DeinitTestLocal.$marker.withValue(1) {
                    Self.releaseHolders(includeProviderFlow: true)
                }
                done.resume()
            }
        }
    }

    func testQAPopulatedStoreOutlivesRuntimeThenReleasesWithoutACurrentTask() async throws {
        var runtime: CompanionRuntime? = CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false)
        var retainedStore = runtime?.store
        weak var previousRuntime = runtime
        weak var previousPresenter = runtime?.feedbackPresenter
        _ = retainedStore?.providerV2Flow(for: .init(hostID: "qa", projectID: "qa", agentID: "qa"), requestedRuntime: "terminal")
        runtime = nil
        for _ in 0..<500 {
            if previousPresenter == nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(previousRuntime)
        XCTAssertNil(previousPresenter, "Runtime's MainActor teardown must have completed")
        XCTAssertNotNil(retainedStore)
        await withCheckedContinuation { done in
            DispatchQueue.main.async {
                XCTAssertFalse(withUnsafeCurrentTask { $0 != nil })
                print("QA_RETAINED_STORE runtimeReleased=\(previousRuntime == nil) teardownCompleted=\(previousPresenter == nil)")
                DeinitTestLocal.$marker.withValue(1) { retainedStore = nil }
                print("QA_RETAINED_STORE completed")
                done.resume()
            }
        }
    }

    /// The real root owner disappears while voice is suspended or live. Retain only voice to deliver
    /// hostile late callbacks: cleanup must come from Runtime, not the controller's ARC lifetime.
    func testVoiceOwnerReleaseFencesLateCallbacks() async throws {
        for scenario in ["permission", "start", "live", "resume"] {
            let broker = CompanionMockVoiceBroker()
            let audio = CompanionMockVoiceAudio()
            let path = CompanionMockVoicePath()
            var peers: [CompanionMockVoicePeer] = []
            let voice = CompanionVoiceController(broker: broker, makePeer: {
                let peer = CompanionMockVoicePeer(); peers.append(peer); return peer
            }, audio: audio, pathMonitor: path,
               disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion))
            var records: [CompanionVoiceCallRecord] = []
            voice.onFinalized = { records.append($0) }
            var owner: CompanionStateLifetime<CompanionRuntime>? = CompanionStateLifetime {
                CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false, voice: voice)
            }
            weak var runtime = owner?.value
            audio.permissionNotDetermined = scenario == "permission"
            broker.holdStart = scenario == "start"
            let starting = Task { await voice.start(hostID: "host-a", hostName: "Mac", targetName: "Dispatcher") }
            for _ in 0..<500 {
                if audio.isAskingPermission || broker.heldCount > 0 || voice.phase == .live { break }
                await Task.yield()
            }
            if scenario == "permission" { XCTAssertTrue(audio.isAskingPermission) }
            if scenario == "start" { XCTAssertEqual(broker.heldCount, 1) }
            if scenario == "live" || scenario == "resume" { XCTAssertEqual(voice.phase, .live) }
            var resuming: Task<Void, Never>?
            if scenario == "resume" {
                await starting.value
                broker.reofferResults = [.fail(.renegotiateUnsupported)]
                broker.holdStart = true
                resuming = Task { await voice.reconnect() }
                for _ in 0..<500 where broker.heldCount == 0 { await Task.yield() }
                XCTAssertEqual(broker.heldCount, 1)
            }
            let latePeer = peers.last?.onStateChange
            let latePath = path.onChange
            let lateAudio = audio.onEvent
            owner = nil
            for _ in 0..<500 where records.isEmpty { await Task.yield() }
            XCTAssertNil(runtime, scenario)
            XCTAssertEqual(records.count, 1, scenario)
            XCTAssertFalse(audio.active, scenario)
            XCTAssertFalse(path.running, scenario)
            XCTAssertTrue(peers.allSatisfy { $0.closed && !$0.microphoneEnabled }, scenario)
            audio.answerPermission(true)
            broker.release()
            await starting.value
            await resuming?.value
            latePeer?(.connected); latePeer?(.failed); latePath?()
            lateAudio?(.reset)
            voice.handle(.transcript(speaker: .person, text: "late", itemID: nil, isFinal: true, sessionID: nil), hostID: "host-a")
            voice.shutdown()
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(records.count, 1, scenario)
            XCTAssertFalse(audio.active, scenario)
            XCTAssertFalse(path.running, scenario)
            XCTAssertTrue(voice.lines.isEmpty, scenario)
            XCTAssertTrue(peers.allSatisfy { $0.closed && !$0.microphoneEnabled }, scenario)
            if scenario == "permission" { XCTAssertTrue(broker.starts.isEmpty) }
            if scenario == "start" { XCTAssertEqual(broker.hangUps, ["mock-session-1"]) }
            if scenario == "resume" { XCTAssertEqual(Set(broker.hangUps), ["mock-session-1", "mock-session-2"]) }
        }
    }

    func testVoiceStartedRuntimeRemovesTerminationObserverOnOwnerRelease() async throws {
        let notifications = VoiceTerminationNotifications()
        let broker = CompanionMockVoiceBroker(), audio = CompanionMockVoiceAudio(), path = CompanionMockVoicePath()
        let peer = CompanionMockVoicePeer()
        let voice = CompanionVoiceController(broker: broker, makePeer: { peer }, audio: audio, pathMonitor: path,
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion))
        var records: [CompanionVoiceCallRecord] = []
        voice.onFinalized = { records.append($0) }
        var runtime: CompanionRuntime? = CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false,
            voice: voice, terminationNotifications: notifications)
        await runtime?.start()
        await runtime?.start() // guarded: one termination and one protected-data observer
        XCTAssertEqual(notifications.installed, 2)
        await voice.start(hostID: "host-a", hostName: "Mac", targetName: "Dispatcher")
        XCTAssertEqual(voice.phase, .live)
        let latePeer = peer.onStateChange, latePath = path.onChange, lateAudio = audio.onEvent
        weak var released = runtime
        // An unlock delivered just before release leaves a re-apply pending; it must not keep the runtime alive.
        notifications.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        XCTAssertEqual(notifications.delivered, 1)
        runtime = nil
        for _ in 0..<500 where notifications.removed < 2 { await Task.yield() }
        XCTAssertNil(released)
        XCTAssertEqual(notifications.removed, 2)
        XCTAssertTrue(notifications.removedOnMain)
        XCTAssertEqual(records.count, 1)
        notifications.post(name: UIApplication.willTerminateNotification, object: nil)
        notifications.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        latePeer?(.connected); latePeer?(.failed); latePath?(); lateAudio?(.reset)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(notifications.delivered, 1, "removed tokens must not deliver the late notifications")
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(broker.starts.count, 1)
        XCTAssertTrue(peer.closed && !peer.microphoneEnabled)
        XCTAssertFalse(audio.active || path.running)
    }

    /// #1129: both were isolated deinits, which abort on iOS 26.0 when released like this.
    func testMediaPlaybackReleasedWithoutACurrentTaskStopsPlayingAndDeletesItsFile() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("deinit-media-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try await CompanionMediaSyntheticFixtures.steadyH264(frames: 120, to: file)
        let player = AVPlayer(url: file)
        var playback: CompanionMediaPlayback? = CompanionMediaPlayback()
        playback?.adopt(file: file)
        playback?.adopt(player: player, for: "fixture")
        weak var released = playback
        player.play()
        let advanced = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(10)) { player.currentTime().seconds > 0 }
        XCTAssertTrue(advanced, "The player is playing before its owner is released")
        XCTAssertNotEqual(player.rate, 0)
        await withCheckedContinuation { done in
            DispatchQueue.main.async {
                XCTAssertFalse(withUnsafeCurrentTask { $0 != nil })
                DeinitTestLocal.$marker.withValue(1) { playback = nil }
                done.resume()
            }
        }
        XCTAssertNil(released)
        let stopped = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            player.rate == 0 && player.currentItem == nil && !FileManager.default.fileExists(atPath: file.path)
        }
        XCTAssertTrue(stopped, "rate=\(player.rate) hasItem=\(player.currentItem != nil) fileExists=\(FileManager.default.fileExists(atPath: file.path))")
    }

    func testHTMLSchemeHandlerReleasedWithoutACurrentTaskRemovesItsRetiredRuleLists() async throws {
        let rules: WKContentRuleListStore = WKContentRuleListStore.default()
        let identifier = "deinit-rules-\(UUID().uuidString)"
        _ = try await rules.compileContentRuleList(forIdentifier: identifier,
            encodedContentRuleList: #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#)
        func stored() async -> Bool {
            let identifiers: [String]? = await rules.availableIdentifiers()
            return identifiers?.contains(identifier) == true
        }
        let compiled = await stored()
        XCTAssertTrue(compiled)
        var document: CompanionHTMLSandbox.Document? = CompanionHTMLSandbox.Document()
        document?.retiredRuleIdentifiers = [identifier]
        weak var released = document
        await withCheckedContinuation { done in
            DispatchQueue.main.async {
                XCTAssertFalse(withUnsafeCurrentTask { $0 != nil })
                DeinitTestLocal.$marker.withValue(1) { document = nil }
                done.resume()
            }
        }
        XCTAssertNil(released)
        var remaining = true
        for _ in 0..<250 where remaining {
            try await Task.sleep(for: .milliseconds(20))
            remaining = await stored()
        }
        XCTAssertFalse(remaining, "The retired compiled rule list is removed")
    }

    /// #1144: isolated deinit aborts on iOS 26.0 when released without a current task inside a task-local scope.
    func testHeaderReflowRecorderReleasedWithoutACurrentTaskInvalidatesDisplayLink() async throws {
        var recorder: CompanionHeaderReflowRecorder? = CompanionHeaderReflowRecorder()
        recorder?.beginPhase()
        weak var link = recorder?.displayLink
        XCTAssertNotNil(link, "beginPhase installs a display link")
        weak var released = recorder
        await withCheckedContinuation { done in
            DispatchQueue.main.async {
                XCTAssertFalse(withUnsafeCurrentTask { $0 != nil })
                DeinitTestLocal.$marker.withValue(1) { recorder = nil }
                done.resume()
            }
        }
        XCTAssertNil(released)
        let invalidated = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) { link == nil }
        XCTAssertTrue(invalidated, "deinit invalidates and releases the display link on MainActor")
    }

    @inline(never) private static func releaseHolders(includeProviderFlow: Bool = false) {
        let queue = CompanionDecisionQueue { _ in .attempted }
        let transcript = CompanionTranscriptExpansion()
        let part = transcript.part(messageID: "fixture", index: 0)
        let holder = CompanionStateLifetime { queue }
        XCTAssertTrue(holder.value === queue)
        XCTAssertTrue(part.isOpen(for: "fixture"))
        let bookmark = CompanionReadingBookmark()
        bookmark.position.offset = 123
        bookmark.viewport.frames = ["fixture": 0...100]
        let viewport = CompanionReadingViewport()
        viewport.metrics = .init(offset: 1, contentHeight: 100, containerHeight: 50)
        let projection = CompanionTimelineProjection()
        XCTAssertEqual(projection.rows(for: .init(items: [.notice(id: "fixture", text: "fixture")])).count, 1)
        let service = CompanionLiveService()
        let lifecycle = CompanionLifecycle { active in
            if active { await service.resume() }
            else { await service.suspend() }
        }
        let runtime = CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false)
        if includeProviderFlow {
            let target = CompanionTarget(hostID: "qa", projectID: "qa", agentID: "qa")
            _ = runtime.store.providerV2Flow(for: target, requestedRuntime: "terminal")
            _ = runtime.store.timelineProjection(for: target).rows(for: .init(items: [.notice(id: "qa", text: "qa")]))
            runtime.store.readingBookmark(for: target).viewport.frames = ["qa": 0...100]
            _ = runtime.store.transcriptExpansion(for: target).part(messageID: "qa", index: 0)
        }
        withExtendedLifetime((holder, queue, transcript, part, bookmark, viewport, projection, lifecycle, runtime)) {}
    }

    func testRenderedLifetimeDoesNotConstructDiscardedValues() {
        var count = 0
        let make = { count += 1; return count }
        let controller = UIHostingController(rootView: DeinitLifetimeView(make: make))
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
        let window = UIWindow(windowScene: scene); window.rootViewController = controller; window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        for _ in 0..<20 {
            controller.rootView = DeinitLifetimeView(make: make)
            controller.view.layoutIfNeeded()
        }
        XCTAssertEqual(count, 1)
    }
}

@MainActor private struct DeinitLifetimeView: View {
    @State private var lifetime: CompanionStateLifetime<Int>
    init(make: @escaping () -> Int) { _lifetime = State(initialValue: CompanionStateLifetime(make)) }
    var body: some View { Text("Value \(lifetime.value)") }
}

/// The custom center has no other observers, so removal is directly observable, not just inferred from weak self.
nonisolated private final class VoiceTerminationNotifications: NotificationCenter, @unchecked Sendable {
    private let lock = NSLock()
    private var counts = (installed: 0, removed: 0, delivered: 0, main: true)
    var installed: Int { lock.withLock { counts.installed } }
    var removed: Int { lock.withLock { counts.removed } }
    var delivered: Int { lock.withLock { counts.delivered } }
    var removedOnMain: Bool { lock.withLock { counts.main } }
    override func addObserver(forName name: NSNotification.Name?, object obj: Any?, queue: OperationQueue?, using block: @escaping @Sendable (Notification) -> Void) -> NSObjectProtocol {
        lock.withLock { counts.installed += 1 }
        return super.addObserver(forName: name, object: obj, queue: queue) { [weak self] note in
            self?.lock.withLock { self?.counts.delivered += 1 }
            block(note)
        }
    }
    override func removeObserver(_ observer: Any) {
        lock.withLock { counts.removed += 1; counts.main = counts.main && Thread.isMainThread }
        super.removeObserver(observer)
    }
}
