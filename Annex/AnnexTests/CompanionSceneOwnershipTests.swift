import AnnexTestSupport
import XCTest
import SwiftUI
import Framebriar
import FramebriarUI
import Darwin
@testable import ClubhouseTransport
@testable import ClubhouseGo

/// All reports, enrollment, defaults and desktop traffic are synthetic and local to this test.
@MainActor final class CompanionSceneOwnershipTests: XCTestCase {
    func testBackgroundFlushesTheLatestDraftBeforeSuspensionAndReload() async throws {
        let suite = "go-draft-background-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 0))
        let persistence = SceneDraftPersistence()
        let store = CompanionStore(service: CompanionPreviewService(), draftPersistence: persistence, clock: clock.clock)
        let preferences = CompanionPreferences(defaults: defaults)
        CompanionSceneTestSupport.makeStoreAndPreferences = { (store, preferences) }
        var restoredRegistrations = false
        CompanionSceneTestSupport.restoreRegistrations = { restoredRegistrations = true; return [] }
        let owner = CompanionStateLifetime { CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false, graceDuration: .zero) }
        let runtime = owner.value
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: CompanionAppRoot(runtimeLifetime: owner).environment(\.scenePhase, .active))
        window.rootViewController = controller; window.makeKeyAndVisible()
        defer {
            window.rootViewController = nil; window.isHidden = true; previous?.makeKey()
            store.stop()
            CompanionSceneTestSupport.makeStoreAndPreferences = nil
            CompanionSceneTestSupport.restoreRegistrations = nil
            defaults.removePersistentDomain(forName: suite)
        }
        try await wait { restoredRegistrations && !runtime.isRestoring }
        await runtime.lifecycle.settle()
        let target = CompanionTarget(hostID: "synthetic", projectID: "draft", agentID: "worker")
        let exact = "e\u{301} 👩🏽‍💻\nLast edit before background  "
        store.drafts[target] = exact
        await clock.waitForSleepers()
        XCTAssertEqual(persistence.saveCount, 0)
        controller.rootView = CompanionAppRoot(runtimeLifetime: owner).environment(\.scenePhase, .background)
        try await wait { persistence.saveCount == 1 }
        XCTAssertEqual(clock.now, Date(timeIntervalSince1970: 0), "The debounce clock never advanced")
        let restored = CompanionStore(service: CompanionPreviewService(), draftPersistence: persistence)
        defer { restored.stop() }
        XCTAssertTrue(restored.drafts[target]?.utf8.elementsEqual(exact.utf8) == true)
    }

    func testLiveConnectionTraceReservesBoundedLifecycleEvidenceWithoutIdentifiers() async throws {
        let source = AnnexTelemetry()
        source.setEnabled(true)
        let peer = UUID()
        let span = source.begin(.http)
        span.identifier(.peerInstanceID, peer)
        span.number(.responseBytes, 900)
        span.end()
        let connection = try XCTUnwrap(source.snapshot().records.last)
        source.record(.background, event: .transitionWaiting)
        let background = try XCTUnwrap(source.snapshot().records.last)
        source.record(.command, event: .rejected)
        let excluded = try XCTUnwrap(source.snapshot().records.last)
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let trace = CompanionLiveConnectionTrace(openOutput: {
            Darwin.open(file.path, O_WRONLY | O_CREAT | O_TRUNC | O_NONBLOCK | O_CLOEXEC, 0o600)
        })
        addTeardownBlock { await trace.stop(); try FileManager.default.removeItem(at: file) }
        trace.append(excluded)
        await trace.drain()
        XCTAssertEqual(trace.snapshot.written, 0, "Command metadata is outside this diagnostic capture")
        trace.append(connection)
        await trace.drain()
        let line = try XCTUnwrap(try String(contentsOf: file, encoding: .utf8).split(separator: "\n").first)
        let data = Data(line.dropFirst("[live-connect] ".count).utf8)
        let fields = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["at", "operation", "durationMs", "failure", "events"])
        XCTAssertFalse(line.lowercased().contains(peer.uuidString.lowercased()))
        XCTAssertFalse(line.contains("responseBytes"), "Arbitrary record metadata does not enter the stdout projection")
        for index in 1..<256 {
            trace.append(connection)
            if index % 32 == 0 { await trace.drain() }
        }
        trace.append(connection); trace.append(connection)
        await trace.drain()
        for index in 0..<64 {
            trace.append(background)
            if index % 32 == 31 { await trace.drain() }
        }
        trace.append(background); trace.append(background)
        await trace.drain()
        let captured = try String(contentsOf: file, encoding: .utf8)
        XCTAssertEqual(captured.components(separatedBy: "capture-limit group=connection").count - 1, 1)
        XCTAssertEqual(captured.components(separatedBy: "capture-limit group=lifecycle").count - 1, 1)
        XCTAssertTrue(captured.contains("transitionWaiting"), "Routine spans cannot exhaust suspension evidence")
        XCTAssertEqual(trace.snapshot.written, 320)
        XCTAssertEqual(trace.snapshot.dropped, 0)
        let fresh = CompanionLiveConnectionTrace(openOutput: { Darwin.open("/dev/null", O_WRONLY | O_NONBLOCK | O_CLOEXEC) })
        fresh.append(background)
        await fresh.drain()
        XCTAssertEqual(fresh.snapshot.written, 1, "A fresh launch owns a fresh budget")
        await fresh.stop()
    }

    func testFullTracePipeNeverBlocksProducersAndCoalescesCountedDrops() async throws {
        var descriptors: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&descriptors), 0)
        let readFD = descriptors[0], writeFD = descriptors[1]
        for descriptor in descriptors {
            let flags = fcntl(descriptor, F_GETFL)
            XCTAssertGreaterThanOrEqual(flags, 0)
            XCTAssertEqual(fcntl(descriptor, F_SETFL, flags | O_NONBLOCK), 0)
        }
        let fill = [UInt8](repeating: 120, count: 4096)
        while fill.withUnsafeBytes({ Darwin.write(writeFD, $0.baseAddress, $0.count) }) > 0 {}
        XCTAssertEqual(errno, EAGAIN)
        let trace = CompanionLiveConnectionTrace(openOutput: { writeFD })
        addTeardownBlock { await trace.stop(); Darwin.close(readFD) }
        let source = AnnexTelemetry()
        source.setEnabled(true)
        source.record(.background, event: .scenePhaseObserved)
        let record = try XCTUnwrap(source.snapshot().records.last)
        let started = ContinuousClock.now
        for _ in 0..<64 { trace.append(record) }
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(250),
                          "A blocked reader must not delay the main-actor producer")
        await trace.drain()
        XCTAssertEqual(trace.snapshot.buffered, 0)
        XCTAssertEqual(trace.snapshot.written, 0)
        XCTAssertEqual(trace.snapshot.dropped, 64)
        XCTAssertEqual(trace.snapshot.outputAvailable, true)
        var bytes = [UInt8](repeating: 0, count: 4096)
        while Darwin.read(readFD, &bytes, bytes.count) > 0 {}
        XCTAssertEqual(errno, EAGAIN)
        await trace.drain()
        let count = Darwin.read(readFD, &bytes, bytes.count)
        XCTAssertGreaterThan(count, 0)
        let marker = String(decoding: bytes.prefix(max(0, count)), as: UTF8.self)
        XCTAssertEqual(marker.trimmingCharacters(in: .whitespacesAndNewlines),
                       "[live-connect] dropped-count=64 total=64")
        await trace.drain()
        XCTAssertEqual(Darwin.read(readFD, &bytes, bytes.count), -1, "One coalesced marker, not one write per drop")
        XCTAssertEqual(errno, EAGAIN)
    }

    func testUnavailableTraceOutputDropsWithoutBlockingFallback() async throws {
        let source = AnnexTelemetry()
        source.setEnabled(true)
        source.record(.disconnect, event: .disconnectStarted)
        let record = try XCTUnwrap(source.snapshot().records.last)
        let trace = CompanionLiveConnectionTrace(openOutput: { -1 })
        trace.append(record)
        await trace.drain()
        XCTAssertEqual(trace.snapshot.outputAvailable, false)
        XCTAssertEqual(trace.snapshot.dropped, 1)
        XCTAssertEqual(trace.snapshot.written, 0)
        await trace.stop()
    }

    func testNativeSocketCompletionTraceIncludesOnlyItsCloseCode() async throws {
        let source = AnnexTelemetry()
        source.setEnabled(true)
        let span = source.begin(.websocket)
        span.event(.socketTaskCompleted)
        span.number(.webSocketCloseCode, 1001)
        span.number(.responseBytes, 900)
        span.identifier(.peerInstanceID, UUID())
        span.end()
        let record = try XCTUnwrap(source.snapshot().records.last)
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let trace = CompanionDiagnosticTrace(openOutput: {
            Darwin.open(file.path, O_WRONLY | O_CREAT | O_TRUNC | O_NONBLOCK | O_CLOEXEC, 0o600)
        })
        addTeardownBlock { await trace.stop(); try FileManager.default.removeItem(at: file) }
        trace.append(record)
        await trace.drain()
        let line = try XCTUnwrap(try String(contentsOf: file, encoding: .utf8).split(separator: "\n").first)
        let fields = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line.dropFirst("[live-connect] ".count).utf8)) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["at", "operation", "durationMs", "failure", "events", "webSocketCloseCode"])
        XCTAssertEqual(fields["webSocketCloseCode"] as? Int, 1001)
        XCTAssertEqual(fields["events"] as? [String], ["socketTaskCompleted"])
    }

    func testBlockedStdoutNeverDelaysTraceProducers() async throws {
        let source = AnnexTelemetry()
        source.setEnabled(true)
        source.record(.background, event: .scenePhaseObserved)
        let record = try XCTUnwrap(source.snapshot().records.last)
        let trace = CompanionLiveConnectionTrace(openOutput: { -1 })
        var descriptors: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&descriptors), 0)
        let readFD = descriptors[0], writeFD = descriptors[1]
        let savedStdout = dup(STDOUT_FILENO)
        XCTAssertGreaterThanOrEqual(savedStdout, 0)
        defer {
            XCTAssertEqual(dup2(savedStdout, STDOUT_FILENO), STDOUT_FILENO)
            Darwin.close(savedStdout)
            Darwin.close(writeFD)
            Darwin.close(readFD)
        }
        let flags = fcntl(writeFD, F_GETFL)
        XCTAssertGreaterThanOrEqual(flags, 0)
        XCTAssertEqual(fcntl(writeFD, F_SETFL, flags | O_NONBLOCK), 0)
        let fill = [UInt8](repeating: 120, count: 4096)
        while fill.withUnsafeBytes({ Darwin.write(writeFD, $0.baseAddress, $0.count) }) > 0 {}
        XCTAssertEqual(errno, EAGAIN)
        XCTAssertEqual(fcntl(writeFD, F_SETFL, flags & ~O_NONBLOCK), 0)
        XCTAssertEqual(fcntl(readFD, F_SETFL, fcntl(readFD, F_GETFL) | O_NONBLOCK), 0)
        XCTAssertEqual(dup2(writeFD, STDOUT_FILENO), STDOUT_FILENO)
        let rescued = DispatchGroup()
        rescued.enter()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(1)) {
            var bytes = [UInt8](repeating: 0, count: 4096)
            while Darwin.read(readFD, &bytes, bytes.count) > 0 {}
            rescued.leave()
        }
        let started = ContinuousClock.now
        for _ in 0..<64 { trace.append(record) }
        let duration = started.duration(to: .now)
        XCTAssertEqual(dup2(savedStdout, STDOUT_FILENO), STDOUT_FILENO)
        XCTAssertLessThan(duration, .milliseconds(250), "The actual stdout FD must not stall producers")
        await withCheckedContinuation { continuation in
            rescued.notify(queue: .global()) { continuation.resume() }
        }
        await trace.drain()
        XCTAssertEqual(trace.snapshot.outputAvailable, false)
        XCTAssertEqual(trace.snapshot.dropped, 64)
        XCTAssertEqual(trace.snapshot.written, 0)
        await trace.stop()
    }

    func testBuiltManifestRequiresOneScene() throws {
        let manifest = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "UIApplicationSceneManifest") as? [String: Any])
        XCTAssertEqual(manifest["UIApplicationSupportsMultipleScenes"] as? Bool, false)
        XCTAssertFalse(UIApplication.shared.supportsMultipleScenes)
    }

    func testSceneActivationOwnership() async throws {
        guard ProcessInfo.processInfo.arguments.contains("--scene-runtime-testing") else {
            throw XCTSkip("Requires isolated scene test launch argument")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let config = try Configuration(gameID: "scene-fixture")
        let fileStore = try FileFeedbackStore(directory: directory)
        try fileStore.save([
            QueuedFeedback(feedback: ReviewedFeedback(configuration: config, notes: "Queued scene fixture"), nextAttemptAt: Date(timeIntervalSince1970: 4_000_000_000), enrollmentRef: "scene-enrollment"),
            QueuedFeedback(feedback: ReviewedFeedback(configuration: config, notes: "Held scene fixture"), blocked: true, enrollmentRef: "previous-enrollment", heldForEnrollment: true)
        ], scope: config.storageScope)
        let queueFile = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let originalQueue = try Data(contentsOf: queueFile)
        let enrollment = SceneEnrollment()
        let network = SceneHTTP()
        let source = AnnexTelemetry()
        var runtimes: [CompanionRuntime] = []
        var transports: [SceneTransport] = []
        var registrations: [Task<Void, Never>] = []
        CompanionSceneTestSupport.makeFeedback = {
            let client = try! Client(configuration: config, transport: network, enrollmentStore: enrollment,
                                     feedbackStore: FileFeedbackStore(directory: directory))
            return CompanionFeedback.compose(client: client, source: source, telemetryTransport: network, observeAppLifecycle: false, metricKitEnabled: false)
        }
        let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "scene.invalid", port: 443), verifiedHostID: Array(repeating: "ab", count: 16).joined(separator: ":"),
                                       verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
        CompanionSceneTestSupport.didCreateRuntime = { runtime in
            runtimes.append(runtime)
            let transport = SceneTransport(); transports.append(transport)
            registrations.append(Task { await runtime.service.register(.init(host: host, alias: "Synthetic desktop", transport: transport)) })
        }
        defer {
            for runtime in runtimes { runtime.appTelemetry?.stop(); runtime.service.remove(hostID: host.hostID) }
            CompanionSceneTestSupport.makeFeedback = nil
            CompanionSceneTestSupport.didCreateRuntime = nil
            try? FileManager.default.removeItem(at: directory)
        }
        CompanionSceneTestSupport.ready = true
        try await wait { runtimes.count == 1 }
        for task in registrations { await task.value }
        print("SCENE_BEFORE runtimes=\(runtimes.count) clients=\(Set(runtimes.compactMap { $0.feedback.map { ObjectIdentifier($0.client) } }).count) bridges=\(runtimes.compactMap(\.appTelemetry).count) sessions=\(UIApplication.shared.openSessions.count)")
        var activationError: Error?
        UIApplication.shared.requestSceneSessionActivation(nil, userActivity: nil, options: nil) { activationError = $0 }
        let multiple = UIApplication.shared.supportsMultipleScenes
        XCTAssertFalse(multiple)
        try await Task.sleep(for: .seconds(3))
        for task in registrations { await task.value }
        let counts = await transports.asyncCounts()
        let clients = Set(runtimes.compactMap { $0.feedback.map { ObjectIdentifier($0.client) } }).count
        print("SCENE_AFTER supportsMultiple=\(multiple) runtimes=\(runtimes.count) clients=\(clients) bridges=\(runtimes.compactMap(\.appTelemetry).count) transports=\(transports.count) hostConnectCounts=\(counts) sessions=\(UIApplication.shared.openSessions.count) connectedScenes=\(UIApplication.shared.connectedScenes.count) activationError=\(activationError.map { String(describing: $0) } ?? "none")")
        XCTAssertEqual(runtimes.count, 1)
        XCTAssertEqual(UIApplication.shared.connectedScenes.filter { $0 is UIWindowScene }.count, 1)
        XCTAssertEqual(clients, runtimes.count)
        XCTAssertEqual(transports.count, runtimes.count)
        XCTAssertEqual(counts, [1])
        XCTAssertNotNil(activationError)
        XCTAssertEqual((activationError as NSError?)?.domain, "UISceneErrorDomain")
        XCTAssertEqual(try Data(contentsOf: queueFile), originalQueue)
        let client = try XCTUnwrap(runtimes.first?.feedback?.client)
        let status = await client.status()
        XCTAssertEqual(status.queued, 2); XCTAssertEqual(status.heldForEnrollment, 1)
        XCTAssertTrue(client.enrollmentSignal.isEnrolled(at: Date()))
        XCTAssertEqual(client.enrollmentSignal.enrollmentRef, try enrollment.load(scope: config.storageScope).enrollmentRef)
    }

    func testRootReplacementReusesAppOwnedRuntimeAndFeedback() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let config = try Configuration(gameID: "scene-fixture")
        let enrollment = SceneEnrollment(), network = SceneHTTP(), source = AnnexTelemetry()
        var runtimes: [WeakSceneObject<CompanionRuntime>] = []
        var clients: [WeakSceneObject<Client>] = []
        var bridges: [WeakSceneObject<CompanionTelemetry>] = []
        var transports: [SceneTransport] = []
        var registrationTasks: [Task<Void, Never>] = []
        var activePumps = 0, peakPumps = 0, pumpStarts = 0
        CompanionSceneTestSupport.feedbackPumpChanged = { started in
            activePumps += started ? 1 : -1
            if started { pumpStarts += 1 }
            peakPumps = max(peakPumps, activePumps)
        }
        CompanionSceneTestSupport.makeFeedback = {
            let client = try! Client(configuration: config, transport: network, enrollmentStore: enrollment,
                                     feedbackStore: FileFeedbackStore(directory: directory))
            clients.append(WeakSceneObject(client))
            return CompanionFeedback.compose(client: client, source: source, telemetryTransport: network, observeAppLifecycle: false, metricKitEnabled: false)
        }
        let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "scene.invalid", port: 443), verifiedHostID: Array(repeating: "ab", count: 16).joined(separator: ":"),
                                       verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
        CompanionSceneTestSupport.didCreateRuntime = { runtime in
            runtimes.append(WeakSceneObject(runtime))
            if let bridge = runtime.appTelemetry { bridges.append(WeakSceneObject(bridge)) }
            let transport = SceneTransport(); transports.append(transport)
            let service = runtime.service
            registrationTasks.append(Task { await service.register(.init(host: host, alias: "Synthetic desktop", transport: transport)) })
        }
        let isolated = ProcessInfo.processInfo.arguments.contains("--scene-runtime-testing")
        // Normal CI uses a synthetic app owner in its own window. The isolated scene launch
        // additionally exercises the actual ClubhouseGoApp State owner and its first window.
        var owner: CompanionStateLifetime<CompanionRuntime>?
        let window: UIWindow
        if isolated {
            CompanionSceneTestSupport.ready = true
            try await wait { CompanionSceneTestSupport.runtimeLifetime != nil && runtimes.count == 1 }
            owner = CompanionSceneTestSupport.runtimeLifetime
            window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.windows.first { $0.isKeyWindow })
        } else {
            owner = CompanionStateLifetime { CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false, graceDuration: .zero) }
            XCTAssertTrue(clients.isEmpty, "A lifetime holder must not eagerly create feedback")
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView: CompanionAppRoot(runtimeLifetime: try XCTUnwrap(owner)).environment(\.scenePhase, .active))
            window.makeKeyAndVisible()
        }
        defer {
            window.rootViewController = nil
            for runtime in runtimes { runtime.value?.appTelemetry?.stop(); runtime.value?.service.remove(hostID: host.hostID); runtime.value?.store.stop() }
            CompanionSceneTestSupport.makeFeedback = nil
            CompanionSceneTestSupport.didCreateRuntime = nil
            CompanionSceneTestSupport.feedbackPumpChanged = nil
            try? FileManager.default.removeItem(at: directory)
        }
        try await wait { runtimes.count == 1 && activePumps == 1 }
        for task in registrationTasks { await task.value }
        let first = try XCTUnwrap(runtimes.first?.value)
        let preview = CompanionPreviewService()
        var events = preview.events().makeAsyncIterator()
        let initial = await events.next()
        first.store.apply(try XCTUnwrap(initial))
        let target = try XCTUnwrap(first.store.hosts.first?.projects.first?.agents.first?.id)
        first.store.drafts[target] = "Synthetic lifetime draft 👩🏽‍💻"
        first.store.selection = target
        let presenter = first.feedbackPresenter
        var setPhase: ((ScenePhase) -> Void)?
        for cycle in 1...2 {
            let lifetime = try XCTUnwrap(owner)
            let controller = UIHostingController(rootView: CompanionAppRoot(runtimeLifetime: lifetime).environment(\.scenePhase, .active))
            window.rootViewController = controller
            setPhase = { [weak controller] phase in controller?.rootView = CompanionAppRoot(runtimeLifetime: lifetime).environment(\.scenePhase, phase) }
            window.makeKeyAndVisible()
            try await wait { pumpStarts >= cycle + 1 && activePumps == 1 }
            for task in registrationTasks { await task.value }
            XCTAssertEqual(runtimes.count, 1); XCTAssertEqual(clients.count, 1); XCTAssertEqual(bridges.count, 1)
            XCTAssertTrue(runtimes[0].value === first)
            XCTAssertEqual(clients.filter { $0.value != nil }.count, 1)
            XCTAssertEqual(bridges.filter { $0.value != nil }.count, 1)
            let telemetry = try XCTUnwrap(first.appTelemetry?.telemetry)
            let beforeLogs = telemetry.stats().ringLogs
            source.record(.foreground)
            XCTAssertEqual(telemetry.stats().ringLogs, beforeLogs + 1, "One source record must have one bridge observer")
            XCTAssertTrue(first.feedbackPresenter === presenter)
            XCTAssertEqual(first.store.drafts[target], "Synthetic lifetime draft 👩🏽‍💻")
            // This synthetic desktop is not in the pairing registry. The root intentionally
            // prunes its placeholder selection, while the process-owned draft remains.
            XCTAssertNil(first.store.selection)
            let connectionCounts = await transports.asyncCounts()
            XCTAssertEqual(connectionCounts, [1])
            // Exercise the real root/presenter notification path, not the shake fixture.
            NotificationCenter.default.post(name: UIApplication.userDidTakeScreenshotNotification, object: nil)
            func promptCount() -> Int {
                window.windowScene?.windows.filter { !$0.isHidden && String(describing: type(of: $0)).contains("PassthroughWindow") }.count ?? 0
            }
            try await wait { promptCount() > 0 }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(promptCount(), 1, "A screenshot after root replacement must produce exactly one prompt")
            print("CLIENT_OWNER_SCREENSHOT cycle=\(cycle) prompts=\(promptCount()) runtimes=\(runtimes.count) clients=\(clients.count)")
            // The process-owned presenter resolves the replacement window at presentation time.
            presenter.sendFeedback(from: window)
            try await wait { window.rootViewController?.presentedViewController?.view.window === window }
            XCTAssertEqual(window.rootViewController?.presentedViewController?.view.window, window)
            window.rootViewController?.dismiss(animated: false)
            try await wait { window.rootViewController?.presentedViewController == nil }
            print("CLIENT_OWNER cycle=\(cycle) runtime=\(runtimes.count) client=\(clients.count) bridge=\(bridges.count) liveClient=\(clients.filter { $0.value != nil }.count) connects=\(await transports.asyncCounts()) activePumps=\(activePumps) peakPumps=\(peakPumps) pumpStarts=\(pumpStarts) draft=true unpairedSelectionCleared=\(first.store.selection == nil) presenter=true actualAppOwner=\(isolated)")
        }
        XCTAssertEqual(activePumps, 1)
        XCTAssertEqual(peakPumps, 1, "Replacement must cancel the old root pump before starting another")
        XCTAssertEqual(transports.count, 1)
        setPhase?(.background)
        try await wait { activePumps == 0 }
        await first.lifecycle.settle()
        let startsBeforeReturn = pumpStarts
        window.rootViewController = UIHostingController(rootView: CompanionAppRoot(runtimeLifetime: try XCTUnwrap(owner)).environment(\.scenePhase, .active))
        try await wait { pumpStarts == startsBeforeReturn + 1 && activePumps == 1 }
        await first.lifecycle.settle()
        let resumedConnections = await transports.asyncCounts()
        XCTAssertEqual(resumedConnections, [2], "A new active root must resume the backgrounded process runtime exactly once")
        XCTAssertEqual(peakPumps, 1)
        XCTAssertEqual(runtimes.count, 1)
        XCTAssertEqual(clients.count, 1)
        print("CLIENT_OWNER phase=background-foreground activePumps=\(activePumps) peakPumps=\(peakPumps) starts=\(pumpStarts) connects=\(await transports.asyncCounts())")
        window.rootViewController = nil
        if !isolated { window.isHidden = true }
        try await wait { activePumps == 0 }
        if !isolated {
            addTeardownBlock { @MainActor in
                try await self.wait { runtimes.allSatisfy { $0.value == nil } }
            }
        }
    }

    func testSyntheticRuntimeDoesNotSubscribeToMetricKit() throws {
        let config = try Configuration(gameID: "scene-fixture")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        CompanionSceneTestSupport.makeFeedback = {
            let network = SceneHTTP()
            let client = try! Client(configuration: config, transport: network, enrollmentStore: SceneEnrollment(),
                                     feedbackStore: FileFeedbackStore(directory: directory))
            return CompanionFeedback.compose(client: client, source: AnnexTelemetry(), telemetryTransport: network,
                                             observeAppLifecycle: false, metricKitEnabled: false)
        }
        defer {
            CompanionSceneTestSupport.makeFeedback = nil
            try? FileManager.default.removeItem(at: directory)
        }
        let runtime = CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false, graceDuration: .zero)
        let telemetry = try XCTUnwrap(runtime.appTelemetry)
        defer { telemetry.stop() }
        XCTAssertFalse(telemetry.isMetricKitStarted, "Synthetic runtime startup must not register with MetricKit")
        telemetry.start()
        XCTAssertFalse(telemetry.isMetricKitStarted, "Repeated startup must preserve the injected opt-out")
    }

    func testReplacingRootOwnersReleasesEveryPreviousRuntime() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let config = try Configuration(gameID: "scene-fixture")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let enrollment = SceneEnrollment(), source = AnnexTelemetry()
        var feedbackReleases: [XCTestExpectation] = []
        CompanionSceneTestSupport.makeFeedback = {
            let released = self.expectation(description: "Feedback client and telemetry transport released")
            feedbackReleases.append(released)
            let network = SceneHTTP(released: released)
            let client = try! Client(configuration: config, transport: network, enrollmentStore: enrollment,
                                     feedbackStore: FileFeedbackStore(directory: directory))
            return CompanionFeedback.compose(client: client, source: source, telemetryTransport: network, observeAppLifecycle: false, metricKitEnabled: false)
        }
        var runtimes: [WeakSceneObject<CompanionRuntime>] = []
        var presenters: [WeakSceneObject<CompanionFeedbackPresenter>] = []
        var clients: [WeakSceneObject<Client>] = []
        var bridges: [WeakSceneObject<CompanionTelemetry>] = []
        defer {
            window.rootViewController = nil; window.isHidden = true
            CompanionSceneTestSupport.makeFeedback = nil
            try? FileManager.default.removeItem(at: directory)
        }
        for _ in 0..<5 {
            let previousRelease = feedbackReleases.last
            let lifetime = CompanionStateLifetime { CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false, graceDuration: .zero) }
            let runtime = lifetime.value
            runtimes.append(WeakSceneObject(runtime))
            presenters.append(WeakSceneObject(runtime.feedbackPresenter))
            clients.append(WeakSceneObject(try XCTUnwrap(runtime.feedback?.client)))
            bridges.append(WeakSceneObject(try XCTUnwrap(runtime.appTelemetry)))
            window.rootViewController = UIHostingController(rootView: CompanionAppRoot(runtimeLifetime: lifetime).environment(\.scenePhase, .active))
            window.makeKeyAndVisible()
            try await wait { runtimes.last?.value?.restoredHostIDs != nil }
            if let previousRelease { await fulfillment(of: [previousRelease], timeout: 30) }
            XCTAssertTrue(runtimes.dropLast().allSatisfy { $0.value == nil }, "Previous runtimes must deallocate")
            XCTAssertTrue(presenters.dropLast().allSatisfy { $0.value == nil }, "Previous feedback presenters must deallocate")
            XCTAssertTrue(clients.dropLast().allSatisfy { $0.value == nil }, "Previous feedback clients must deallocate")
            XCTAssertTrue(bridges.dropLast().allSatisfy { $0.value == nil }, "Previous telemetry bridges must deallocate")
        }
        window.rootViewController = nil
        window.isHidden = true
        await fulfillment(of: [try XCTUnwrap(feedbackReleases.last)], timeout: 30)
        XCTAssertTrue(runtimes.allSatisfy { $0.value == nil }, "All runtimes must deallocate after unmounting")
        XCTAssertTrue(presenters.allSatisfy { $0.value == nil }, "All feedback presenters must deallocate after unmounting")
        XCTAssertTrue(clients.allSatisfy { $0.value == nil }, "All feedback clients must deallocate after unmounting")
        XCTAssertTrue(bridges.allSatisfy { $0.value == nil }, "All telemetry bridges must deallocate after unmounting")
    }

    func testRetainedVoicePresentationDoesNotOwnRuntime() throws {
        var runtime: CompanionRuntime? = CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false, graceDuration: .zero)
        weak var previousRuntime = runtime
        // Presentation callbacks can outlive a root during SwiftUI teardown; keeping the presentation
        // must not keep the process owner, its feedback presenter, or transport loop alive.
        var presentation = try XCTUnwrap(runtime).makeVoiceHost(enabled: true)
        withExtendedLifetime(presentation) {
            runtime = nil
            XCTAssertNil(previousRuntime, "A retained voice presentation must not own the app runtime")
            guard previousRuntime == nil else { return }
            // An obsolete presentation is harmless after its runtime has gone.
            presentation.target = CompanionTarget(hostID: "scene-fixture", projectID: "qa", agentID: "retired")
            presentation.minimized = true
            XCTAssertNil(presentation.target)
            XCTAssertFalse(presentation.minimized)
            presentation.willStart()
            presentation.didGoLive()
        }
    }

    func testRuntimeReleaseStopsAnActiveTransportLoop() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "teardown.invalid", port: 443),
                                       verifiedHostID: Array(repeating: "cd", count: 16).joined(separator: ":"),
                                       verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "cd", count: 32)))
        let credentials = MemoryAnnexCredentialStore()
        await credentials.save(try AnnexCredential(bearerToken: "qa-only"), for: host.hostID)
        let clock = AnnexManualClock(), io = SceneOfflineIO()
        var transport: AnnexTransport? = AnnexTransport(host: host, credentials: credentials, io: io, clock: clock.clock)
        weak var previousTransport = transport
        var owner: CompanionStateLifetime<CompanionRuntime>? = CompanionStateLifetime {
            CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false, graceDuration: .zero)
        }
        weak var previousRuntime = try XCTUnwrap(owner).value
        window.rootViewController = UIHostingController(rootView: CompanionAppRoot(runtimeLifetime: try XCTUnwrap(owner)).environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        try await wait { previousRuntime?.restoredHostIDs != nil }
        await previousRuntime?.service.register(.init(host: host, alias: "QA desktop", transport: try XCTUnwrap(transport)))
        try await wait { clock.sleeperCount > 0 }
        transport = nil
        window.rootViewController = nil
        window.isHidden = true
        owner = nil
        try await wait { previousRuntime == nil }
        await CompanionIconStore.shared.remove(host: host.hostID)
        try await Task.sleep(for: .milliseconds(200))
        let pendingBeforeAdvance = clock.sleeperCount
        let requestsBeforeAdvance = await io.count
        clock.advance(by: .seconds(60))
        try await Task.sleep(for: .milliseconds(200))
        let requestsAfterAdvance = await io.count
        print("QA_RUNTIME_TEARDOWN runtimeReleased=\(previousRuntime == nil) transportAlive=\(previousTransport != nil) sleepers=\(pendingBeforeAdvance) requestsBefore=\(requestsBeforeAdvance) requestsAfter=\(requestsAfterAdvance)")
        XCTAssertEqual(pendingBeforeAdvance, 0, "Destroying the runtime must cancel its transport retry loop")
        XCTAssertEqual(requestsAfterAdvance, requestsBeforeAdvance, "An old runtime must not continue network retries")
        XCTAssertNil(previousTransport, "The active transport must not retain itself after its owner ends")
        await previousTransport?.disconnect()
    }

    func testColdRootPhasesRestoreOneConnection() async throws {
        let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "scene.invalid", port: 443), verifiedHostID: Array(repeating: "ab", count: 16).joined(separator: ":"),
                                       verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for (initialPhase, preSuspended) in [(ScenePhase.active, false), (.inactive, false), (.background, false), (.active, true)] {
            let transport = SceneTransport()
            var enteredRestore = false, releaseRestore = false, restoreCalls = 0
            CompanionSceneTestSupport.restoreRegistrations = {
                restoreCalls += 1; enteredRestore = true
                while !releaseRestore { try await Task.sleep(for: .milliseconds(5)) }
                return [.init(host: host, alias: "Synthetic restored desktop", transport: transport)]
            }
            let owner = CompanionStateLifetime { CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false, graceDuration: .zero) }
            let runtime = owner.value
            if preSuspended { runtime.lifecycle.update(.background); await runtime.lifecycle.settle() }
            let window = UIWindow(windowScene: scene)
            let controller = UIHostingController(rootView: CompanionAppRoot(runtimeLifetime: owner).environment(\.scenePhase, initialPhase))
            window.rootViewController = controller; window.makeKeyAndVisible()
            defer {
                window.rootViewController = nil; window.isHidden = true
                runtime.store.stop(); runtime.service.remove(hostID: host.hostID)
                CompanionSceneTestSupport.restoreRegistrations = nil
            }
            try await wait { enteredRestore }
            // Hold restoration until the root has applied its initial phase. No transport
            // exists in LiveService yet; an early resume cannot race a restore into two connects.
            await runtime.lifecycle.settle()
            releaseRestore = true
            try await wait { !runtime.isRestoring }
            await runtime.lifecycle.settle()
            let beforeActive = await transport.connectCount
            if initialPhase == .background { XCTAssertEqual(beforeActive, 0) }
            controller.rootView = CompanionAppRoot(runtimeLifetime: owner).environment(\.scenePhase, .active)
            try await Task.sleep(for: .milliseconds(100))
            await runtime.lifecycle.settle()
            for _ in 0..<100 {
                if await transport.connectCount > 0 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let afterActive = await transport.connectCount
            XCTAssertEqual(afterActive, 1, "Cold launch must connect exactly once")
            XCTAssertEqual(restoreCalls, 1)
            XCTAssertEqual(runtime.restoredHostIDs, Set([host.hostID]))
            print("CLIENT_COLD phase=\(initialPhase) preSuspended=\(preSuspended) restoreCalls=\(restoreCalls) beforeActive=\(beforeActive) afterActive=\(afterActive)")
        }
    }

    func testQATeardownSettlesQueuedTransitionsBeforeFinalDisconnect() async throws {
        let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "qa-order.invalid", port: 443),
                                       verifiedHostID: Array(repeating: "de", count: 16).joined(separator: ":"),
                                       verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "de", count: 32)))
        let transport = SceneShutdownGateTransport()
        var runtime: CompanionRuntime? = CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false, graceDuration: .zero)
        weak var previousRuntime = runtime
        weak var previousService = runtime?.service
        addTeardownBlock {
            await transport.releaseDisconnect()
            await CompanionIconStore.shared.remove(host: host.hostID)
        }
        await runtime?.service.register(.init(host: host, alias: "QA ordering", transport: transport))
        runtime?.lifecycle.update(.background)
        try await waitAsync { await transport.disconnectCount == 1 }
        runtime?.lifecycle.update(.active)
        runtime = nil
        XCTAssertNil(previousRuntime)
        await transport.releaseDisconnect()
        try await wait { previousService == nil }
        let calls = await transport.calls
        print("QA_SHUTDOWN_ORDER \(calls)")
        XCTAssertEqual(calls, ["connect", "disconnect", "disconnect", "connect", "disconnect"])
    }

    func testQADyingRuntimeMustNotOfferFeedbackOverItsReplacement() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let preference = CompanionScreenshotFeedback.preferenceKey
        let previousPreference = UserDefaults.standard.object(forKey: preference)
        UserDefaults.standard.set(true, forKey: preference)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let config = try Configuration(gameID: "scene-fixture")
        let enrollment = SceneEnrollment(), network = SceneHTTP(), source = AnnexTelemetry()
        CompanionSceneTestSupport.makeFeedback = {
            let client = try! Client(configuration: config, transport: network, enrollmentStore: enrollment,
                                     feedbackStore: FileFeedbackStore(directory: directory))
            return CompanionFeedback.compose(client: client, source: source, telemetryTransport: network, observeAppLifecycle: false, metricKitEnabled: false)
        }
        let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "qa-prompt.invalid", port: 443),
                                       verifiedHostID: Array(repeating: "df", count: 16).joined(separator: ":"),
                                       verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "df", count: 32)))
        let transport = SceneShutdownGateTransport()
        addTeardownBlock {
            await transport.releaseDisconnect()
            await CompanionIconStore.shared.remove(host: host.hostID)
        }
        defer {
            window.rootViewController = nil
            window.isHidden = true
            if let previousPreference { UserDefaults.standard.set(previousPreference, forKey: preference) }
            else { UserDefaults.standard.removeObject(forKey: preference) }
            CompanionSceneTestSupport.makeFeedback = nil
            try? FileManager.default.removeItem(at: directory)
        }
        var owner: CompanionStateLifetime<CompanionRuntime>? = CompanionStateLifetime {
            CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false, graceDuration: .zero)
        }
        weak var previousRuntime = try XCTUnwrap(owner).value
        weak var previousPresenter = previousRuntime?.feedbackPresenter
        window.rootViewController = UIHostingController(rootView: CompanionAppRoot(runtimeLifetime: try XCTUnwrap(owner)).environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        try await wait { previousRuntime?.restoredHostIDs != nil }
        await previousRuntime?.feedback?.update()
        XCTAssertEqual(previousRuntime?.feedback?.status?.canSubmit, true)
        await previousRuntime?.service.register(.init(host: host, alias: "QA prompt", transport: transport))
        window.rootViewController = nil
        owner = nil
        try await wait { previousRuntime == nil }
        try await waitAsync { await transport.disconnectCount == 1 }
        let replacementOwner = CompanionStateLifetime { CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false, graceDuration: .zero) }
        let replacement = replacementOwner.value
        window.rootViewController = UIHostingController(rootView: CompanionAppRoot(runtimeLifetime: replacementOwner).environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        try await wait { replacement.restoredHostIDs != nil }
        await replacement.feedback?.update()
        XCTAssertEqual(replacement.feedback?.status?.canSubmit, true)
        NotificationCenter.default.post(name: UIApplication.userDidTakeScreenshotNotification, object: nil)
        func promptCount() -> Int {
            scene.windows.filter { !$0.isHidden && String(describing: type(of: $0)).contains("PassthroughWindow") }.count
        }
        try await wait { promptCount() > 0 }
        try await Task.sleep(for: .milliseconds(100))
        print("QA_DYING_PRESENTER runtimeReleased=\(previousRuntime == nil) oldPresenterAlive=\(previousPresenter != nil) promptCount=\(promptCount())")
        XCTAssertEqual(promptCount(), 1, "Only the replacement runtime may offer feedback")
        await transport.releaseDisconnect()
        try await wait { previousPresenter == nil }
        replacement.appTelemetry?.stop()
        replacement.service.remove(hostID: host.hostID)
    }

    func testQAShutdownPreservesReplacementHostIconFetcherAndTransport() async throws {
        let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "qa-replacement.invalid", port: 443),
                                       verifiedHostID: Array(repeating: "e0", count: 16).joined(separator: ":"),
                                       verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "e0", count: 32)))
        var oldTransport: SceneShutdownGateTransport? = SceneShutdownGateTransport()
        weak var previousTransport = oldTransport
        var runtime: CompanionRuntime? = CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false, graceDuration: .zero)
        weak var previousService = runtime?.service
        await runtime?.service.register(.init(host: host, alias: "Old", transport: try XCTUnwrap(oldTransport)))
        runtime = nil
        try await waitAsync { await oldTransport?.disconnectCount == 1 }
        let replacementTransport = SceneShutdownGateTransport()
        await replacementTransport.releaseDisconnect()
        let replacement = CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false, graceDuration: .zero)
        await replacement.service.register(.init(host: host, alias: "Replacement", transport: replacementTransport))
        await oldTransport?.releaseDisconnect()
        try await wait { previousService == nil }
        oldTransport = nil
        try await wait { previousTransport == nil }
        let key = CompanionIconReference.inline(host: host.hostID, kind: .agent, id: "qa-icon", data: Data([0]))
        _ = await CompanionIconStore.shared.image(for: key, points: 32)
        let iconReadCount = await replacementTransport.iconReadCount
        let calls = await replacementTransport.calls
        print("QA_REPLACEMENT oldTransportReleased=\(previousTransport == nil) calls=\(calls) iconReads=\(iconReadCount)")
        XCTAssertEqual(iconReadCount, 1)
        XCTAssertEqual(calls, ["connect"])
        XCTAssertEqual(replacement.service.registeredHostIDs, Set([host.hostID]))
        await replacement.service.shutdown()
        await CompanionIconStore.shared.remove(host: host.hostID)
    }

    private func waitAsync(_ condition: () async -> Bool) async throws {
        for _ in 0..<500 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("QA asynchronous fixture did not reach expected state")
    }

    func testOneClientKeepsQueueAndEnrollmentCoherentAcrossCallers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = try Configuration(gameID: "scene-fixture")
        let store = try FileFeedbackStore(directory: directory)
        let enrollment = SceneEnrollment(), network = SceneHTTP()
        let a = try Client(configuration: config, transport: network, enrollmentStore: enrollment, feedbackStore: store)
        let b = a
        let first = try ReviewedFeedback(configuration: config, notes: "Synthetic A")
        let second = try ReviewedFeedback(configuration: config, notes: "Synthetic B")
        try await a.enqueue(first, enrollmentRef: "scene-enrollment")
        try await b.enqueue(second, enrollmentRef: "scene-enrollment")
        XCTAssertEqual(try store.load(scope: config.storageScope).map(\.feedback.id), [first.id, second.id])
        let aStatus = await a.status(), bStatus = await b.status()
        XCTAssertEqual(aStatus.queued, 2); XCTAssertEqual(bStatus.queued, 2)
        await a.resume()
        try await a.flush(); try await b.flush()
        let ids = await network.reportIDs
        XCTAssertEqual(ids, [first.id.uuidString.lowercased(), second.id.uuidString.lowercased()])
        XCTAssertTrue(try store.load(scope: config.storageScope).isEmpty)
        _ = try await a.disconnect()
        XCTAssertFalse(a.enrollmentSignal.isEnrolled(at: Date()))
        XCTAssertFalse(b.enrollmentSignal.isEnrolled(at: Date()))
        XCTAssertFalse(try enrollment.load(scope: config.storageScope).enrolled)
    }

    func testUpgradePersistence() async throws {
        let phase = ProcessInfo.processInfo.environment["CLUBHOUSE_SCENE_UPGRADE_PHASE"] ?? "roundtrip"
        let suite = "scene-upgrade-" + UUID().uuidString
        let defaults = phase == "roundtrip" ? try XCTUnwrap(UserDefaults(suiteName: suite)) : .standard
        let root = phase == "roundtrip" ? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            : try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        defer {
            if phase == "roundtrip" { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        }
        let directory = root.appendingPathComponent("Framebriar")
        let expected = root.appendingPathComponent("scene-upgrade-expected.json")
        let config = try Configuration(gameID: "scene-fixture")
        let store = try FileFeedbackStore(directory: directory)
        let target = CompanionTarget(hostID: "fixture-host", projectID: "fixture-project", agentID: "fixture-agent")
        let text = "Saved before upgrade: café 👩🏽‍💻 日本語\nsecond line 🏠"
        let drafts = CompanionLocalDrafts(defaults: defaults)
        if phase != "verify" {
            let first = try ReviewedFeedback(configuration: config, notes: "Synthetic queued before upgrade")
            let held = try ReviewedFeedback(configuration: config, notes: "Synthetic held before upgrade")
            try store.save([
                QueuedFeedback(feedback: first, attempts: 3, nextAttemptAt: Date(timeIntervalSince1970: 4_000_000_000), enrollmentRef: "scene-enrollment"),
                QueuedFeedback(feedback: held, attempts: 2, blocked: true, enrollmentRef: "previous-enrollment", heldForEnrollment: true)
            ], scope: config.storageScope)
            drafts.save([target: text])
            defaults.set(true, forKey: CompanionInstallReset.markerKey)
            let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
            try Data(contentsOf: file).write(to: expected)
            print("UPGRADE_SEEDED reports=2 held=1 drafts=1 sessions=\(UIApplication.shared.openSessions.count)")
        }
        if phase != "seed" {
            var deletedServices: [String] = []
            XCTAssertFalse(CompanionInstallReset.clearLeftoversIfFreshInstall(defaults: defaults, domain: phase == "roundtrip" ? suite : Bundle.main.bundleIdentifier, delete: { deletedServices.append($0) }))
            XCTAssertTrue(deletedServices.isEmpty)
            let client = try Client(configuration: config, transport: SceneHTTP(), enrollmentStore: SceneEnrollment(), feedbackStore: store)
            let status = await client.status()
            XCTAssertEqual(status.queued, 2); XCTAssertEqual(status.heldForEnrollment, 1)
            let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
            XCTAssertEqual(try Data(contentsOf: file), try Data(contentsOf: expected))
            let restored = CompanionStore(service: CompanionPreviewService(), draftPersistence: drafts)
            XCTAssertEqual(restored.drafts[target], text)
            let items = try store.load(scope: config.storageScope)
            XCTAssertEqual(items.map(\.enrollmentRef), ["scene-enrollment", "previous-enrollment"])
            XCTAssertEqual(items.map(\.attempts), [3, 2])
            print("UPGRADE_VERIFIED byteIdentical=true reports=2 held=1 ids=\(items.map { $0.feedback.id.uuidString }) unicodeDraft=true sessions=\(UIApplication.shared.openSessions.count) connected=\(UIApplication.shared.connectedScenes.count)")
        }
    }

    private func wait(_ message: String = "Scene fixture did not reach expected state", until condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail(message)
    }
}

nonisolated private final class SceneEnrollment: EnrollmentStore, @unchecked Sendable {
    private let lock = NSLock()
    private var record = EnrollmentRecord(refreshToken: String(repeating: "r", count: 43), expiresAt: SceneFixtureValues.expiry, enrolled: true, notice: .connected, enrollmentRef: "scene-enrollment")
    func load(scope: String) throws -> EnrollmentRecord { lock.withLock { record } }
    func save(_ record: EnrollmentRecord, scope: String) throws { lock.withLock { self.record = record } }
}
private actor SceneHTTP: HTTPTransport {
    // A per-runtime transport cannot release until both the Client and telemetry graph release it.
    private let released: XCTestExpectation?
    init(released: XCTestExpectation? = nil) { self.released = released }
    deinit { released?.fulfill() }
    private(set) var reportIDs: [String] = []
    func send(_ request: URLRequest) throws -> HTTPResponse {
        let path = request.url!.path
        let object: [String: Any]
        if path.hasSuffix("/reports") {
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            reportIDs.append(body["id"] as! String)
            object = ["id": body["id"]!, "status": "ready", "gameId": "scene-fixture"]
        } else if path.hasSuffix("access/refresh") {
            object = ["v": 1, "scopeVersion": 2, "gameId": "scene-fixture", "token": String(repeating: "b", count: 43), "refreshToken": String(repeating: "r", count: 43), "expiresAt": Date().addingTimeInterval(3600).ISO8601Format(), "refreshExpiresAt": SceneFixtureValues.expiry.ISO8601Format()]
        } else if path.hasSuffix("access/disconnect") { object = ["v": 1, "disconnected": true] }
        else if path.contains("/otlp/") { object = [:] }
        else { throw FramebriarError.network }
        return HTTPResponse(status: 200, headers: ["content-type": "application/json"], body: try JSONSerialization.data(withJSONObject: object))
    }
}
private actor SceneOfflineIO: AnnexIO {
    private(set) var count = 0
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        count += 1
        throw URLError(.notConnectedToInternet)
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket {
        throw URLError(.notConnectedToInternet)
    }
}

private actor SceneShutdownGateTransport: AnnexTransporting {
    private var gate: CheckedContinuation<Void, Never>?
    private var holdFirstDisconnect = true
    private(set) var disconnectCount = 0
    private(set) var iconReadCount = 0
    private(set) var calls: [String] = []
    func events() -> AsyncThrowingStream<AnnexTransportEvent, Error> { AsyncThrowingStream { _ in } }
    func connect() { calls.append("connect") }
    func disconnect() async {
        disconnectCount += 1
        calls.append("disconnect")
        if holdFirstDisconnect {
            await withCheckedContinuation { gate = $0 }
        }
    }
    func releaseDisconnect() {
        holdFirstDisconnect = false
        gate?.resume()
        gate = nil
    }
    func read(_ route: AnnexReadRoute) throws -> AnnexJSON { throw AnnexTransportError.disconnected }
    func execute(_ command: AnnexCommand) throws -> AnnexCommandReceipt { throw AnnexTransportError.disconnected }
    func icon(kind: String, id: String, version: String, ifNoneMatch: String?) throws -> AnnexHTTPResponse {
        iconReadCount += 1
        throw AnnexTransportError.unsupportedCapability("QA icon probe")
    }
}

private actor SceneTransport: AnnexTransporting {
    private(set) var connectCount = 0
    func events() -> AsyncThrowingStream<AnnexTransportEvent, Error> { AsyncThrowingStream { _ in } }
    func connect() { connectCount += 1 }
    func disconnect() {}
    func read(_ route: AnnexReadRoute) throws -> AnnexJSON { throw AnnexTransportError.disconnected }
    func execute(_ command: AnnexCommand) throws -> AnnexCommandReceipt { throw AnnexTransportError.disconnected }
}
private extension Array where Element == SceneTransport {
    func asyncCounts() async -> [Int] {
        var counts: [Int] = []
        for transport in self { counts.append(await transport.connectCount) }
        return counts
    }
}

nonisolated private enum SceneFixtureValues { static let expiry = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 86400) }

@MainActor private final class SceneDraftPersistence: CompanionDraftPersistence {
    var values: [CompanionTarget: String] = [:]
    var saveCount = 0
    func load() -> [CompanionTarget: String] { values }
    func record(_ text: String?, for target: CompanionTarget) { values[target] = text }
    func save(_ drafts: [CompanionTarget: String]) { saveCount += 1; values = drafts }
}

@MainActor private final class WeakSceneObject<Value: AnyObject> {
    nonisolated deinit {}
    weak var value: Value?
    init(_ value: Value) { self.value = value }
}
