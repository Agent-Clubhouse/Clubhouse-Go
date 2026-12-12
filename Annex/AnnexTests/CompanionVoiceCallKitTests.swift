import AVFoundation
import CallKit
import WebRTC
import SwiftUI
import UIKit
import XCTest
@testable import ClubhouseGo

/// #1040: the system call UI (CallKit) for outgoing voice calls, driven through a fake provider/controller seam.
/// Real lock-screen, car and incoming-call behaviour is device-only (see the issue's device checklist).
@MainActor final class CompanionVoiceCallKitTests: XCTestCase {
    /// Stands in for both CXProvider and CXCallController. Requested transactions are recorded and, like the system,
    /// performed on the adapter; the system's own actions (lock screen, car, another call) use `systemPerforms`.
    @MainActor private final class FakeSystem: CompanionCallKitProviding, CompanionCallKitRequesting, CompanionSystemCallListing {
        nonisolated deinit {}
        weak var callKit: CompanionCallKitVoiceCall?
        /// Action kinds whose transaction the system refuses: "start", "end", "mute", "held".
        var refused: Set<String> = []
        var performsRequests = true
        var activatesAudioOnStart = true
        private(set) var requested: [CXCallAction] = []
        private(set) var performed: [(kind: String, fulfilled: Bool)] = []
        private(set) var prepares = 0
        private(set) var updates: [CXCallUpdate] = []
        private(set) var connecting: [UUID] = []
        private(set) var connected: [UUID] = []
        private(set) var ended: [(id: UUID, reason: CXCallEndedReason)] = []
        /// What `CXCallObserver` would list: each started call, whether outgoing, and how many times it ended.
        private(set) var listed: [(id: UUID, outgoing: Bool, ends: Int)] = []
        /// The error a refused transaction throws (default: CXErrorCodeRequestTransactionError.unentitled).
        var refusal: Error = NSError(domain: CXErrorDomainRequestTransaction, code: 1)
        func lists(_ id: UUID) -> Bool { listed.contains { $0.id == id && $0.outgoing && $0.ends == 0 } }
        // CXCallObserver stand-in.
        var onChange: (@MainActor () -> Void)?
        func listsOutgoingCall(_ id: UUID) -> Bool { lists(id) }
        /// Holds back the call list's change for a started call until `deliverListing()` (a late observer callback).
        var delaysListing = false
        /// Never lists a started call (the #1073 device symptom).
        var neverLists = false
        private var heldListing: UUID?
        /// Whether the call list was already subscribed when the start transaction was requested.
        private(set) var subscribedAtStartRequest: Bool?
        func deliverListing() {
            guard let id = heldListing else { return }
            heldListing = nil
            listed.append((id, true, 0))
            onChange?()
        }
        private func endListed(_ id: UUID) {
            if let index = listed.firstIndex(where: { $0.id == id }) { listed[index].ends += 1; onChange?() }
        }

        func setDelegate(_ delegate: any CXProviderDelegate) {}
        func prepare() { prepares += 1 }
        func reportOutgoingCall(_ id: UUID, startedConnectingAt date: Date?) { connecting.append(id) }
        func reportOutgoingCall(_ id: UUID, connectedAt date: Date?) { connected.append(id) }
        func reportCall(_ id: UUID, updated update: CXCallUpdate) { updates.append(update) }
        func reportCall(_ id: UUID, endedAt date: Date?, reason: CXCallEndedReason) { ended.append((id, reason)); endListed(id) }

        func request(_ transaction: CXTransaction) async throws {
            let actions = transaction.actions.compactMap { $0 as? CXCallAction }
            requested.append(contentsOf: actions)
            if actions.contains(where: { $0 is CXStartCallAction }) { subscribedAtStartRequest = onChange != nil }
            if actions.contains(where: { refused.contains(Self.kind($0)) }) {
                throw refusal
            }
            guard performsRequests else { return }
            for action in actions { _ = systemPerforms(action) }
        }

        @discardableResult func systemPerforms(_ action: CXCallAction) -> Bool {
            guard let callKit else { return false }
            let fulfilled = callKit.handle(action)
            performed.append((Self.kind(action), fulfilled))
            guard fulfilled else { return false }
            // What the system does with the audio session after each fulfilled action.
            if let start = action as? CXStartCallAction, !neverLists {
                if delaysListing { heldListing = start.callUUID } else { listed.append((start.callUUID, true, 0)); onChange?() }
            }
            if let end = action as? CXEndCallAction { endListed(end.callUUID) }
            switch action {
            case is CXStartCallAction where activatesAudioOnStart: callKit.audioSessionActivated()
            case is CXEndCallAction: callKit.audioSessionDeactivated()
            case let hold as CXSetHeldCallAction: hold.isOnHold ? callKit.audioSessionDeactivated() : callKit.audioSessionActivated()
            default: break
            }
            return true
        }

        func requests(_ kind: String) -> [CXCallAction] { requested.filter { Self.kind($0) == kind } }

        static func kind(_ action: CXCallAction) -> String {
            switch action {
            case is CXStartCallAction: "start"
            case is CXEndCallAction: "end"
            case is CXSetMutedCallAction: "mute"
            case is CXSetHeldCallAction: "held"
            default: "other"
            }
        }
    }

    /// Records the live backend's AVAudioSession/RTCAudioSession calls (ordering invariants from #1045).
    @MainActor private final class RecordingDriver: CompanionVoiceRTCAudioDriver {
        enum Call: Equatable {
            case manualAudio(Bool), lock, unlock, category, sessionActive(Bool), didActivate, didDeactivate
            case audioEnabled(Bool), override(AVAudioSession.PortOverride), addDelegate, removeDelegate
        }
        nonisolated deinit {}
        var currentOutputPort: CompanionVoiceAudioPortKind = .builtInReceiver
        /// Makes the port override throw (after activation), as a route change can mid-activation.
        var overrideFails = false
        private(set) var calls: [Call] = []
        func count(_ call: Call) -> Int { calls.filter { $0 == call }.count }
        func requestMicrophone() async -> Bool { true }
        func setUseManualAudio(_ enabled: Bool) { calls.append(.manualAudio(enabled)) }
        func lockForConfiguration() { calls.append(.lock) }
        func unlockForConfiguration() { calls.append(.unlock) }
        func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
            XCTAssertEqual(category, .playAndRecord); XCTAssertEqual(mode, .voiceChat); XCTAssertEqual(options, [.allowBluetoothHFP])
            calls.append(.category)
        }
        func setSessionActive(_ active: Bool, notifyOthers: Bool) throws { calls.append(.sessionActive(active)) }
        func audioSessionDidActivate() { calls.append(.didActivate) }
        func audioSessionDidDeactivate() { calls.append(.didDeactivate) }
        func setAudioEnabled(_ enabled: Bool) { calls.append(.audioEnabled(enabled)) }
        func overrideOutputAudioPort(_ override: AVAudioSession.PortOverride) throws {
            calls.append(.override(override))
            if overrideFails { throw NSError(domain: NSOSStatusErrorDomain, code: -50) }
            currentOutputPort = override == .speaker ? .builtInSpeaker : .builtInReceiver
        }
        func addRTCDelegate(_ delegate: RTCAudioSessionDelegate) { calls.append(.addDelegate) }
        func removeRTCDelegate(_ delegate: RTCAudioSessionDelegate) { calls.append(.removeDelegate) }
        func reset() { calls = [] }
    }

    private struct Harness {
        let controller: CompanionVoiceController
        let callKit: CompanionCallKitVoiceCall
        let system: FakeSystem
        let broker: CompanionMockVoiceBroker
        let peer: CompanionMockVoicePeer
    }

    private let callID = UUID(uuidString: "00000000-0000-0000-0000-000000001040")!

    private func makeHarness(audio: (any CompanionVoiceAudio)? = nil, system: FakeSystem? = nil,
                             startTimeout: Duration = .seconds(5), registrationTimeout: Duration? = nil,
                             disclosureAccepted: Bool = true) -> Harness {
        let audio = audio ?? CompanionMockVoiceAudio(), system = system ?? FakeSystem()
        let id = callID
        let callKit = CompanionCallKitVoiceCall(provider: system, requester: system, makeUUID: { id }, startTimeout: startTimeout,
                                                callList: system, registrationTimeout: registrationTimeout)
        system.callKit = callKit
        let broker = CompanionMockVoiceBroker(), peer = CompanionMockVoicePeer()
        let controller = CompanionVoiceController(
            broker: broker, makePeer: { peer }, audio: audio, pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: disclosureAccepted ? CompanionVoiceController.disclosureVersion : 0),
            systemCall: callKit)
        return Harness(controller: controller, callKit: callKit, system: system, broker: broker, peer: peer)
    }

    private func startLive(_ h: Harness) async {
        await h.controller.start(hostID: "host-secret-id", hostName: "Mason's MacBook Pro", targetName: "Navi")
        XCTAssertEqual(h.controller.phase, .live)
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    // MARK: Configuration and privacy

    func testConfigurationKeepsCallsOutOfRecentsAndNamesOnlyTheAgent() async {
        let configuration = CompanionCallKitVoiceCall.makeConfiguration()
        XCTAssertFalse(configuration.includesCallsInRecents)
        XCTAssertFalse(configuration.supportsVideo)
        XCTAssertEqual(configuration.supportedHandleTypes, [.generic])
        XCTAssertEqual(configuration.maximumCallGroups, 1)
        XCTAssertEqual(configuration.maximumCallsPerCallGroup, 1)

        let handle = CompanionCallKitVoiceCall.makeHandle()
        XCTAssertEqual(handle.type, .generic)
        XCTAssertEqual(handle.value, "Dispatcher")
        let update = CompanionCallKitVoiceCall.makeCallUpdate()
        XCTAssertEqual(update.localizedCallerName, "Dispatcher")
        XCTAssertEqual(update.remoteHandle?.type, .generic)
        XCTAssertEqual(update.remoteHandle?.value, handle.value)
        XCTAssertTrue(update.supportsHolding)
        XCTAssertFalse(update.hasVideo)

        // What a real call sends: the agent's name as the handle and caller name; no computer, person or id.
        let h = makeHarness()
        await startLive(h)
        defer { h.controller.shutdown() }
        let start = try! XCTUnwrap(h.system.requests("start").first as? CXStartCallAction)
        XCTAssertEqual(start.handle.type, .generic)
        XCTAssertEqual(start.handle.value, "Navi")
        XCTAssertNil(start.contactIdentifier, "no Contacts match")
        XCTAssertFalse(start.isVideo)
        XCTAssertEqual(h.system.updates.map(\.localizedCallerName), ["Navi"])
        XCTAssertEqual(h.system.updates.map { $0.remoteHandle?.value }, ["Navi"])
        XCTAssertEqual(h.system.updates.first?.remoteHandle?.type, .generic)
        let shown = [start.handle.value] + h.system.updates.flatMap { [$0.localizedCallerName ?? "", $0.remoteHandle?.value ?? ""] }
        for detail in ["Mason", "MacBook", "host-secret-id"] {
            XCTAssertFalse(shown.contains { $0.contains(detail) }, "\(detail) reached CallKit")
        }
    }

    // MARK: Who the call is with (lock screen, in-call UI, Dynamic Island)

    func testConfigurationCarriesTheWaveformTemplateIcon() throws {
        let data = try XCTUnwrap(CompanionCallKitVoiceCall.makeConfiguration().iconTemplateImageData)
        XCTAssertEqual(Array(data.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], "PNG data")
        let image = try XCTUnwrap(UIImage(data: data)?.cgImage)
        XCTAssertEqual(image.width, 120); XCTAssertEqual(image.height, 120)
        // A template mask (only alpha is used): clear corners, and a glyph covering a real share of the square.
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                              bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let alpha = Array(UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self), count: image.width * image.height))
        XCTAssertEqual(alpha[0], 0); XCTAssertEqual(alpha[alpha.count - 1], 0)
        let opaque = Double(alpha.filter { $0 > 200 }.count) / Double(alpha.count)
        XCTAssertGreaterThan(opaque, 0.05, "the waveform is drawn"); XCTAssertLessThan(opaque, 0.7, "not a filled square")
    }

    func testCallerNameNamesTheAgentAndTheOthersPresent() {
        XCTAssertEqual(CompanionVoiceCallIdentity.callerName(primary: "Navi", others: []), "Navi")
        XCTAssertEqual(CompanionVoiceCallIdentity.callerName(primary: "Navi", others: ["Studio Dispatcher"]), "Navi + Studio Dispatcher")
        XCTAssertEqual(CompanionVoiceCallIdentity.callerName(primary: "Navi", others: ["Atlas", "Orion"]), "Navi + 2 others")
        XCTAssertEqual(CompanionVoiceCallIdentity.callerName(primary: "Navi", others: ["Atlas", " ", "Orion", "Lab"]), "Navi + 3 others")
        // Blank names: the agent falls back to "Dispatcher"; a blank other isn't counted.
        XCTAssertEqual(CompanionVoiceCallIdentity.callerName(primary: " \n\t", others: []), "Dispatcher")
        XCTAssertEqual(CompanionVoiceCallIdentity.callerName(primary: "", others: ["", "Atlas"]), "Dispatcher + Atlas")
        // One line, trimmed.
        XCTAssertEqual(CompanionVoiceCallIdentity.callerName(primary: "  Navi\nBot ", others: []), "Navi Bot")
    }

    func testCallerNameChangesAreReportedOnceAndOnlyForTheLiveCall() async {
        let h = makeHarness()
        // Before any call: nothing to update.
        h.callKit.updateCallerName("Early")
        XCTAssertTrue(h.system.updates.isEmpty)
        await startLive(h)
        defer { h.controller.shutdown() }
        XCTAssertEqual(h.system.updates.map(\.localizedCallerName), ["Navi"], "the start replaced the earlier name")

        // A rename during the call: one update; the same name again sends nothing.
        h.controller.updateTargetName("Navigator")
        h.controller.updateTargetName("Navigator")
        h.controller.updateTargetName("  ")
        XCTAssertEqual(h.controller.targetName, "Navigator")
        XCTAssertEqual(h.system.updates.map(\.localizedCallerName), ["Navi", "Navigator"])
        XCTAssertEqual(h.system.updates.last?.remoteHandle?.value, "Navigator")
        XCTAssertTrue(h.system.updates.last?.supportsHolding == true, "each update keeps the call's capabilities")

        h.controller.end()
        await settle()
        let count = h.system.updates.count
        h.controller.updateTargetName("Later")
        h.controller.setGroupOtherNames(["Atlas"])
        XCTAssertEqual(h.system.updates.count, count, "no update after the call ended")
    }

    func testANameChangeWhileTheSystemAnswersTheStartGoesOutWithTheStart() async {
        let system = FakeSystem()
        system.performsRequests = false
        let h = makeHarness(system: system)
        defer { h.controller.shutdown() }
        let started = Task { await h.controller.start(hostID: "h", hostName: "Mac", targetName: "Navi") }
        await settle()
        h.callKit.updateCallerName("Navi + Atlas")
        XCTAssertTrue(system.updates.isEmpty, "nothing is reported before the system starts the call")
        let start = try! XCTUnwrap(system.requests("start").first as? CXStartCallAction)
        XCTAssertEqual(start.handle.value, "Navi")
        system.systemPerforms(start)
        await started.value
        XCTAssertEqual(system.updates.map(\.localizedCallerName), ["Navi + Atlas"])
    }

    func testARenameWhileTheDisclosureIsUpNamesTheSystemCall() async {
        let h = makeHarness(disclosureAccepted: false)
        defer { h.controller.shutdown() }
        await h.controller.start(hostID: "h", hostName: "Mac", targetName: "Navi")
        XCTAssertEqual(h.controller.phase, .disclosure)
        XCTAssertTrue(h.system.requests("start").isEmpty, "no system call before the disclosure is accepted")
        // The Dispatcher is renamed while the person reads the disclosure (the host's onChange fires once).
        h.controller.updateTargetName("Navigator")
        XCTAssertEqual(h.controller.targetName, "Navigator", "the call screen shows the new name")
        XCTAssertTrue(h.system.updates.isEmpty)
        await h.controller.acceptDisclosure()
        XCTAssertEqual(h.controller.phase, .live)
        let start = try! XCTUnwrap(h.system.requests("start").first as? CXStartCallAction)
        XCTAssertEqual(start.handle.value, "Navigator")
        XCTAssertEqual(h.system.updates.map(\.localizedCallerName), ["Navigator"])
        XCTAssertEqual(h.system.updates.map { $0.remoteHandle?.value }, ["Navigator"])
    }

    func testARenameWhileTheDisclosureIsShownAgainNamesTheNextSystemCall() async {
        let h = makeHarness()
        defer { h.controller.shutdown() }
        // The computer wants a newer disclosure: the call shows it again and its system call ends.
        h.broker.startResults = [.fail(.disclosureRequired)]
        await h.controller.start(hostID: "h", hostName: "Mac", targetName: "Navi")
        XCTAssertEqual(h.controller.phase, .disclosure)
        XCTAssertEqual((h.system.requests("start").first as? CXStartCallAction)?.handle.value, "Navi")
        h.controller.updateTargetName("Navigator")
        await h.controller.acceptDisclosure()
        XCTAssertEqual(h.controller.phase, .live)
        let starts = h.system.requests("start").compactMap { $0 as? CXStartCallAction }
        XCTAssertEqual(starts.map(\.handle.value), ["Navi", "Navigator"])
        XCTAssertEqual(h.system.updates.last?.localizedCallerName, "Navigator")
        XCTAssertEqual(h.system.updates.last?.remoteHandle?.value, "Navigator")
    }

    /// The real host wiring: the store renames the agent while the disclosure is up, and the call that follows uses it.
    @Observable final class HostFlags {
        nonisolated deinit {}
        var minimized = true
        var target: CompanionTarget?
        var laidOut = false
    }
    private struct HostFixture: View {
        let voice: CompanionVoiceController
        let store: CompanionStore
        @Bindable var flags: HostFlags
        @State private var availability = CompanionVoiceMockScenario.makeAvailability()
        var body: some View {
            Color.clear.modifier(CompanionVoiceHost(voice: voice, store: store, enabled: true, target: $flags.target,
                                                    minimized: $flags.minimized, availability: availability))
                .onGeometryChange(for: Bool.self, of: { $0.size.width > 0 }) { flags.laidOut = $0 }
        }
    }

    func testAStoreRenameDuringTheDisclosureReachesTheSystemCall() async throws {
        try await storeRenameDuringTheDisclosure(minimized: false)
    }

    /// Hidden behind the app, the host passes the rename on itself.
    func testAStoreRenameDuringAHiddenDisclosureReachesTheSystemCall() async throws {
        try await storeRenameDuringTheDisclosure(minimized: true)
    }

    private func storeRenameDuringTheDisclosure(minimized: Bool) async throws {
        let h = makeHarness(disclosureAccepted: false)
        let store = CompanionStore(service: CompanionPreviewService())
        var hosts = CompanionPreviewService.hosts(now: .now)
        let (hostIndex, projectIndex) = try XCTUnwrap(hosts.indices.lazy.compactMap { host in
            hosts[host].projects.firstIndex { !$0.agents.isEmpty }.map { (host, $0) } }.first)
        let target = hosts[hostIndex].projects[projectIndex].agents[0].id
        store.apply(.hosts(hosts))
        let original = try XCTUnwrap(store.agent(for: target)?.displayName)
        let flags = HostFlags()
        flags.target = target
        let (_, controller, close) = try CompanionMediaRouteHarness.host(HostFixture(voice: h.controller, store: store, flags: flags))
        defer { close(); h.controller.shutdown(); store.shutdown() }
        let mounted = await CompanionMediaRouteHarness.waitUntil { flags.laidOut && controller.view.window != nil }
        XCTAssertTrue(mounted, "the host is on screen before the call starts")
        await h.controller.start(hostID: target.hostID, hostName: "Mac", targetName: original)
        XCTAssertEqual(h.controller.phase, .disclosure)
        let covered = await CompanionMediaRouteHarness.waitUntil { controller.presentedViewController != nil }
        XCTAssertTrue(covered, "the disclosure covers the app")
        if minimized {
            flags.minimized = true
            let hidden = await CompanionMediaRouteHarness.waitUntil { controller.presentedViewController == nil }
            XCTAssertTrue(hidden, "the call is hidden behind the app")
        }

        hosts[hostIndex].projects[projectIndex].agents[0].name = "Renamed agent"
        store.apply(.hosts(hosts))
        XCTAssertEqual(store.agent(for: target)?.displayName, "Renamed agent")
        let followed = await CompanionMediaRouteHarness.waitUntil { h.controller.targetName == "Renamed agent" }
        XCTAssertTrue(followed, "the store's rename reaches the call")
        await h.controller.acceptDisclosure()
        XCTAssertEqual((h.system.requests("start").first as? CXStartCallAction)?.handle.value, "Renamed agent")
        XCTAssertEqual(h.system.updates.map(\.localizedCallerName), ["Renamed agent"])
    }

    func testTheInAppPathNeverTouchesTheSystemName() async {
        let system = FakeSystem()
        system.refused = ["start"]
        let h = makeHarness(system: system)
        await startLive(h)
        defer { h.controller.shutdown() }
        XCTAssertFalse(h.controller.usesSystemCall)
        h.controller.updateTargetName("Navigator")
        XCTAssertTrue(system.updates.isEmpty)
    }

    // MARK: Start → fulfil → didActivate

    func testStartFulfilsThenDidActivateEnablesWebRTCAudioInOrder() async {
        let driver = RecordingDriver()
        let audio = CompanionSystemVoiceAudio(backend: CompanionLiveVoiceAudioBackend(driver: driver))
        let system = FakeSystem()
        system.activatesAudioOnStart = false
        let h = makeHarness(audio: audio, system: system)
        await startLive(h)
        defer { h.controller.shutdown() }

        XCTAssertTrue(h.controller.usesSystemCall)
        XCTAssertEqual(h.system.prepares, 1)
        XCTAssertEqual(h.system.performed.first?.kind, "start")
        XCTAssertEqual(h.system.performed.first?.fulfilled, true)
        XCTAssertEqual(h.system.connecting, [callID])
        XCTAssertEqual(h.system.connected, [callID], "the call reports connected once WebRTC connects")
        // Inside the start action: manual audio, then the category. The system activates the session, not the app.
        XCTAssertEqual(driver.calls, [.manualAudio(true), .lock, .category, .unlock])
        XCTAssertFalse(driver.calls.contains(.audioEnabled(true)), "WebRTC audio waits for didActivate")

        driver.reset()
        h.callKit.audioSessionActivated()
        XCTAssertEqual(driver.calls, [.manualAudio(true), .lock, .didActivate, .audioEnabled(true), .override(.none), .unlock, .addDelegate])
        XCTAssertFalse(driver.calls.contains(.sessionActive(true)))

        // App End: WebRTC audio released, the session itself is left to the system (no setActive(false)).
        driver.reset()
        h.controller.end()
        XCTAssertFalse(driver.calls.contains(.sessionActive(false)))
        XCTAssertTrue(driver.calls.contains(.audioEnabled(false)))
        XCTAssertEqual(driver.calls.filter { $0 == .didDeactivate }.count, 1)
        await settle()
        // The system's didDeactivate after the End is harmless and never deactivates WebRTC twice.
        XCTAssertEqual(driver.calls.filter { $0 == .didDeactivate }.count, 1)
    }

    // MARK: Mute

    func testSystemMuteAndAppMuteStayInSync() async {
        let h = makeHarness()
        await startLive(h)
        defer { h.controller.shutdown() }
        XCTAssertTrue(h.peer.microphoneEnabled)

        // Lock screen Mute → the app's mute.
        XCTAssertTrue(h.system.systemPerforms(CXSetMutedCallAction(call: callID, muted: true)))
        XCTAssertTrue(h.controller.isMuted)
        XCTAssertFalse(h.peer.microphoneEnabled)
        await settle()
        XCTAssertTrue(h.system.requests("mute").isEmpty, "the system's own mute is not echoed back")

        // In-app Unmute → a CallKit mute transaction, performed once with no loop.
        h.controller.toggleMute()
        XCTAssertFalse(h.controller.isMuted)
        XCTAssertTrue(h.peer.microphoneEnabled)
        await settle()
        let unmute = h.system.requests("mute").compactMap { $0 as? CXSetMutedCallAction }
        XCTAssertEqual(unmute.map(\.isMuted), [false])
        XCTAssertEqual(unmute.first?.callUUID, callID)

        h.controller.toggleMute()
        await settle()
        XCTAssertEqual(h.system.requests("mute").compactMap { ($0 as? CXSetMutedCallAction)?.isMuted }, [false, true])
        XCTAssertTrue(h.controller.isMuted)
        XCTAssertEqual(h.controller.phase, .live)
    }

    // MARK: Hold

    func testSystemHoldPausesAndResumeContinuesWithoutEnding() async {
        let audio = CompanionMockVoiceAudio()
        let h = makeHarness(audio: audio)
        await startLive(h)
        defer { h.controller.shutdown() }
        XCTAssertEqual(audio.systemActivations, 1)

        XCTAssertTrue(h.system.systemPerforms(CXSetHeldCallAction(call: callID, onHold: true)))
        XCTAssertTrue(h.controller.isOnHold)
        XCTAssertTrue(h.controller.isInterrupted)
        XCTAssertFalse(h.peer.microphoneEnabled)
        XCTAssertEqual(audio.systemDeactivations, 1)
        XCTAssertEqual(h.controller.phase, .live)
        await settle()
        XCTAssertTrue(h.broker.hangUps.isEmpty, "hold never ends the call")
        XCTAssertTrue(h.system.requests("mute").isEmpty, "hold shows as hold, not mute")

        // In-app Resume asks the system; its resume (setHeld false + didActivate) brings the mic back.
        h.controller.resumeAfterInterruption()
        await settle()
        XCTAssertEqual(h.system.requests("held").compactMap { ($0 as? CXSetHeldCallAction)?.isOnHold }, [false])
        XCTAssertFalse(h.controller.isOnHold)
        XCTAssertFalse(h.controller.isInterrupted)
        XCTAssertTrue(h.peer.microphoneEnabled)
        XCTAssertEqual(audio.systemActivations, 2)
        XCTAssertEqual(audio.activations, 0, "the app never activates the session itself on the CallKit path")
        XCTAssertEqual(h.controller.phase, .live)
    }

    func testSystemRefusingResumeKeepsTheCallHeld() async {
        let h = makeHarness()
        h.system.refused = ["held"]
        await startLive(h)
        defer { h.controller.shutdown() }
        h.system.systemPerforms(CXSetHeldCallAction(call: callID, onHold: true))
        h.controller.resumeAfterInterruption()
        await settle()
        XCTAssertTrue(h.controller.isOnHold)
        XCTAssertFalse(h.peer.microphoneEnabled)
        XCTAssertEqual(h.controller.phase, .live)
    }

    func testHoldAndResumeRestoreTheSpeaker() async {
        let driver = RecordingDriver()
        let audio = CompanionSystemVoiceAudio(backend: CompanionLiveVoiceAudioBackend(driver: driver))
        let h = makeHarness(audio: audio)
        await startLive(h)
        defer { h.controller.shutdown() }
        h.controller.setSpeaker(true)
        XCTAssertEqual(h.controller.route, .speaker)

        h.system.systemPerforms(CXSetHeldCallAction(call: callID, onHold: true))
        XCTAssertTrue(audio.speakerOn, "hold keeps the person's speaker choice")
        driver.reset()
        h.system.systemPerforms(CXSetHeldCallAction(call: callID, onHold: false))
        // Re-applied only after WebRTC audio is enabled (#1045).
        let enabled = driver.calls.firstIndex(of: .audioEnabled(true))
        let speaker = driver.calls.firstIndex(of: .override(.speaker))
        XCTAssertNotNil(enabled); XCTAssertNotNil(speaker)
        if let enabled, let speaker { XCTAssertLessThan(enabled, speaker) }
        XCTAssertEqual(h.controller.route, .speaker)
        XCTAssertTrue(audio.speakerOn)
    }

    // MARK: End

    func testSystemEndUsesTheSameHangUpPathAsTheInAppEnd() async {
        var finalized: [CompanionVoiceCallRecord] = []
        let h = makeHarness()
        h.controller.onFinalized = { finalized.append($0) }
        await startLive(h)
        defer { h.controller.shutdown() }
        let session = try! XCTUnwrap(h.controller.sessionID)

        XCTAssertTrue(h.system.systemPerforms(CXEndCallAction(call: callID)))
        await settle()
        XCTAssertEqual(h.controller.phase, .idle, "End returns straight to the previous view (#1070)")
        XCTAssertEqual(h.broker.hangUps, [session])
        XCTAssertEqual(finalized.count, 1)
        XCTAssertTrue(h.system.requests("end").isEmpty, "the system already ended its call")
        XCTAssertTrue(h.system.ended.isEmpty)
        XCTAssertFalse(h.controller.usesSystemCall)
        XCTAssertNil(h.callKit.callID)
    }

    func testAppEndReportsToCallKit() async {
        let h = makeHarness()
        await startLive(h)
        defer { h.controller.shutdown() }
        let session = try! XCTUnwrap(h.controller.sessionID)

        h.controller.end()
        await settle()
        XCTAssertEqual(h.controller.phase, .idle, "End returns straight to the previous view (#1070)")
        XCTAssertEqual(h.broker.hangUps, [session])
        XCTAssertEqual(h.system.requests("end").map(\.callUUID), [callID])
        // The system performs the End it was asked for: no second hang-up or finalization.
        XCTAssertEqual(h.system.performed.last?.kind, "end")
        XCTAssertEqual(h.system.performed.last?.fulfilled, true)
        XCTAssertEqual(h.controller.phase, .idle, "End returns straight to the previous view (#1070)")
        XCTAssertEqual(h.broker.hangUps, [session])
    }

    /// #1070: whichever control ends the call first, the call tears down exactly once; the other End is a no-op.
    func testCrossControlEndTearsDownExactlyOnce() async {
        for systemFirst in [true, false] {
            var finalized: [CompanionVoiceCallRecord] = []
            var released = 0
            let h = makeHarness()
            h.controller.onFinalized = { finalized.append($0) }
            h.controller.onReleased = { released += 1 }
            await startLive(h)
            let session = try! XCTUnwrap(h.controller.sessionID)
            if systemFirst {
                XCTAssertTrue(h.system.systemPerforms(CXEndCallAction(call: callID)))
                h.controller.end() // the in-app End, tapped before the screen went away
            } else {
                h.system.performsRequests = false // the system's End for this call arrives late, on its own
                h.controller.end()
                await settle()
                XCTAssertTrue(h.system.systemPerforms(CXEndCallAction(call: callID)), "late system End is acknowledged")
            }
            await settle()
            XCTAssertEqual(h.controller.phase, .idle, "systemFirst=\(systemFirst)")
            XCTAssertFalse(h.controller.isPresented)
            XCTAssertEqual(h.broker.hangUps, [session], "systemFirst=\(systemFirst): one hang-up")
            XCTAssertEqual(finalized.count, 1, "systemFirst=\(systemFirst): one finalization")
            XCTAssertEqual(released, 1, "systemFirst=\(systemFirst): one release")
            XCTAssertEqual(h.system.requests("end").count, systemFirst ? 0 : 1)
            XCTAssertNil(h.callKit.callID)
            h.controller.shutdown()
        }
    }

    /// The system call UI's Mute and Hold drive the same state the in-app controls show, and the in-app Mute is
    /// mirrored back; End from either then still tears down once.
    func testSystemMuteAndHoldDriveTheInAppStateThenEndOnce() async {
        var finalized: [CompanionVoiceCallRecord] = []
        let h = makeHarness()
        h.controller.onFinalized = { finalized.append($0) }
        await startLive(h)
        XCTAssertTrue(h.system.systemPerforms(CXSetMutedCallAction(call: callID, muted: true)))
        XCTAssertTrue(h.controller.isMuted)
        XCTAssertFalse(h.peer.microphoneEnabled)
        h.controller.toggleMute()
        await settle()
        XCTAssertFalse(h.controller.isMuted)
        XCTAssertTrue(h.peer.microphoneEnabled)
        XCTAssertEqual((h.system.requests("mute").last as? CXSetMutedCallAction)?.isMuted, false, "in-app Unmute shows on the lock screen")
        XCTAssertTrue(h.system.systemPerforms(CXSetHeldCallAction(call: callID, onHold: true)))
        XCTAssertTrue(h.controller.isOnHold)
        XCTAssertTrue(h.controller.isMuted, "held: the mic is off")
        XCTAssertEqual(h.controller.phase, .live)
        XCTAssertTrue(h.system.systemPerforms(CXSetHeldCallAction(call: callID, onHold: false)))
        XCTAssertFalse(h.controller.isOnHold)
        XCTAssertFalse(h.controller.isMuted)
        XCTAssertTrue(h.peer.microphoneEnabled)
        h.controller.end()
        h.controller.end()
        await settle()
        XCTAssertEqual(h.controller.phase, .idle)
        XCTAssertEqual(h.broker.hangUps.count, 1)
        XCTAssertEqual(finalized.count, 1)
        XCTAssertEqual(h.system.requests("end").count, 1)
        h.controller.shutdown()
    }

    func testRemoteEndAndFailureAreReportedNotRequested() async {
        let h = makeHarness()
        await startLive(h)
        h.controller.handle(.ended(.lifetimeCap, sessionID: nil), hostID: "host-secret-id")
        await settle()
        XCTAssertTrue(h.system.requests("end").isEmpty)
        XCTAssertEqual(h.system.ended.map(\.id), [callID])
        XCTAssertEqual(h.system.ended.first?.reason, .remoteEnded)
        XCTAssertEqual(CompanionCallKitVoiceCall.endedReason(.failed(.network)), .failed)
        XCTAssertEqual(CompanionCallKitVoiceCall.endedReason(.ended(.lostConnection)), .failed)
        h.controller.shutdown()
    }

    func testRefusedEndTransactionStillEndsTheSystemCall() async {
        let h = makeHarness()
        h.system.refused = ["end"]
        await startLive(h)
        h.controller.end()
        await settle()
        XCTAssertEqual(h.controller.phase, .idle, "End returns straight to the previous view (#1070)")
        XCTAssertEqual(h.system.ended.map(\.id), [callID])
        h.controller.shutdown()
    }

    // MARK: Fallback

    func testRefusedStartFallsBackToTheInAppPath() async {
        let audio = CompanionMockVoiceAudio()
        let system = FakeSystem()
        system.refused = ["start"]
        let h = makeHarness(audio: audio, system: system)
        await startLive(h)
        defer { h.controller.shutdown() }
        XCTAssertFalse(h.controller.usesSystemCall)
        XCTAssertEqual(audio.activations, 1, "the app activates its own session, as before CallKit")
        XCTAssertFalse(audio.systemPrepared)
        XCTAssertTrue(h.peer.microphoneEnabled)

        // Nothing else goes to CallKit for this call.
        h.controller.toggleMute()
        h.controller.end()
        await settle()
        XCTAssertEqual(h.system.requested.count, 1)
        XCTAssertTrue(h.system.ended.isEmpty)
        XCTAssertEqual(h.broker.hangUps.count, 1)
    }

    func testStartThatNeverPerformsTimesOutToTheInAppPath() async {
        let audio = CompanionMockVoiceAudio()
        let system = FakeSystem()
        system.performsRequests = false
        let h = makeHarness(audio: audio, system: system, startTimeout: .milliseconds(50))
        await startLive(h)
        defer { h.controller.shutdown() }
        XCTAssertFalse(h.controller.usesSystemCall)
        XCTAssertEqual(audio.activations, 1)
        // A late start action from the system is refused, so no second call appears.
        XCTAssertFalse(h.callKit.handle(CXStartCallAction(call: callID, handle: CompanionCallKitVoiceCall.makeHandle())))
    }

    func testFailedAudioPrepareFailsTheStartAndFallsBack() async {
        let audio = CompanionMockVoiceAudio()
        audio.activationFails = true
        let h = makeHarness(audio: audio)
        await h.controller.start(hostID: "h", hostName: "Mac", targetName: "Dispatcher")
        defer { h.controller.shutdown() }
        XCTAssertEqual(h.system.performed.first?.kind, "start")
        XCTAssertEqual(h.system.performed.first?.fulfilled, false)
        XCTAssertFalse(h.controller.usesSystemCall)
        // The fallback's own activation fails the same way: the existing readable failure.
        XCTAssertEqual(h.controller.phase, .failed(.audioUnavailable))
    }

    func testNoSystemCallKeepsTheInAppPath() async {
        let audio = CompanionMockVoiceAudio()
        let controller = CompanionVoiceController(
            broker: CompanionMockVoiceBroker(), makePeer: { CompanionMockVoicePeer() }, audio: audio,
            pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion))
        await controller.start(hostID: "h", hostName: "Mac", targetName: "Dispatcher")
        XCTAssertEqual(controller.phase, .live)
        XCTAssertFalse(controller.usesSystemCall)
        XCTAssertEqual(audio.activations, 1)
        controller.shutdown()
    }

    // MARK: Interruptions and routes

    func testIncomingPhoneCallHoldsThenEndAndAcceptHangsUp() async {
        let audio = CompanionMockVoiceAudio()
        let h = makeHarness(audio: audio)
        await startLive(h)
        defer { h.controller.shutdown() }
        let session = try! XCTUnwrap(h.controller.sessionID)

        // A phone call rings: the audio session is interrupted and the system holds this call ("Hold & Accept").
        audio.send(.interruptionBegan)
        XCTAssertTrue(h.controller.isInterrupted)
        XCTAssertTrue(h.system.systemPerforms(CXSetHeldCallAction(call: callID, onHold: true)))
        XCTAssertFalse(h.peer.microphoneEnabled)
        XCTAssertEqual(h.controller.phase, .live)
        await settle()
        XCTAssertTrue(h.broker.hangUps.isEmpty)

        // The person then picks End on the held call (or "End & Accept"): the same hang-up path.
        XCTAssertTrue(h.system.systemPerforms(CXEndCallAction(call: callID)))
        await settle()
        XCTAssertEqual(h.controller.phase, .idle, "End returns straight to the previous view (#1070)")
        XCTAssertEqual(h.broker.hangUps, [session])
    }

    func testInterruptionThatResumesByItselfReactivatesWithoutCallKitHold() async {
        let audio = CompanionMockVoiceAudio()
        let h = makeHarness(audio: audio)
        await startLive(h)
        defer { h.controller.shutdown() }
        audio.send(.interruptionBegan)
        XCTAssertFalse(h.peer.microphoneEnabled)
        audio.send(.interruptionEnded(shouldResume: true))
        XCTAssertFalse(h.controller.isInterrupted)
        XCTAssertTrue(h.peer.microphoneEnabled)
        XCTAssertEqual(audio.activations, 0, "CallKit owns activation; the app never activates the session itself")
        await settle()
        XCTAssertTrue(h.system.requests("held").isEmpty)
        XCTAssertTrue(h.system.requests("mute").isEmpty)
    }

    func testRouteLossSafetyMuteShowsInTheSystemCallUI() async {
        let audio = CompanionMockVoiceAudio()
        let h = makeHarness(audio: audio)
        await startLive(h)
        defer { h.controller.shutdown() }
        audio.send(.routeChanged(.bluetooth, deviceRemoved: false))
        audio.send(.routeChanged(.receiver, deviceRemoved: true))
        XCTAssertTrue(h.controller.isMuted)
        XCTAssertEqual(h.controller.route, .receiver)
        await settle()
        XCTAssertEqual(h.system.requests("mute").compactMap { ($0 as? CXSetMutedCallAction)?.isMuted }, [true])
        // Unmuting from the lock screen is the person's choice and clears the safety mute, like the in-app button.
        h.system.systemPerforms(CXSetMutedCallAction(call: callID, muted: false))
        XCTAssertFalse(h.controller.isMuted)
        XCTAssertTrue(h.peer.microphoneEnabled)
    }

    func testProviderResetEndsTheCallLikeASystemEnd() async {
        let h = makeHarness()
        await startLive(h)
        defer { h.controller.shutdown() }
        h.callKit.providerDidReset()
        await settle()
        XCTAssertEqual(h.controller.phase, .idle, "End returns straight to the previous view (#1070)")
        XCTAssertEqual(h.broker.hangUps.count, 1)
    }

    // MARK: Review fixes (#1040): CallKit owns setActive; non-hold deactivation; #1045 echo across hold

    /// Live backend over the recording driver, plus a way to post the AVAudioSession notifications it observes.
    private func makeLiveAudio() -> (CompanionSystemVoiceAudio, RecordingDriver) {
        let driver = RecordingDriver()
        return (CompanionSystemVoiceAudio(backend: CompanionLiveVoiceAudioBackend(driver: driver)), driver)
    }

    private func postInterruption(_ type: AVAudioSession.InterruptionType, shouldResume: Bool = false) async {
        var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
        if type == .ended { info[AVAudioSessionInterruptionOptionKey] = shouldResume ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : 0 }
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: info)
        await settle()
    }

    func testNonHoldInterruptionOnTheCallKitPathNeverActivatesTheSession() async {
        let (audio, driver) = makeLiveAudio()
        let h = makeHarness(audio: audio)
        await startLive(h)
        defer { h.controller.shutdown() }
        driver.reset()

        // Siri or an alarm that resumes by itself.
        await postInterruption(.began)
        XCTAssertTrue(h.controller.isInterrupted)
        XCTAssertFalse(h.peer.microphoneEnabled)
        await postInterruption(.ended, shouldResume: true)
        XCTAssertFalse(h.controller.isInterrupted)
        XCTAssertTrue(h.peer.microphoneEnabled)

        // One that doesn't: the in-app Resume (not held) brings the mic back without setActive either.
        await postInterruption(.began)
        await postInterruption(.ended, shouldResume: false)
        XCTAssertTrue(h.controller.isInterrupted)
        h.controller.resumeAfterInterruption()
        XCTAssertFalse(h.controller.isInterrupted)
        XCTAssertTrue(h.peer.microphoneEnabled)

        XCTAssertFalse(driver.calls.contains(.sessionActive(true)), "CallKit owns setActive")
        XCTAssertEqual(h.controller.phase, .live)
    }

    func testMediaResetOnTheCallKitPathReconfiguresWithoutActivating() async {
        let (audio, driver) = makeLiveAudio()
        let h = makeHarness(audio: audio)
        await startLive(h)
        defer { h.controller.shutdown() }
        driver.reset()
        NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        await settle()
        XCTAssertTrue(driver.calls.contains(.category), "the category is set again")
        XCTAssertFalse(driver.calls.contains(.sessionActive(true)))
        XCTAssertEqual(h.controller.phase, .live)
    }

    /// Negative control: on the in-app-only fallback the app does activate the session itself, as before CallKit.
    func testFallbackPathStillActivatesTheSessionOnResumeAndReset() async {
        let (audio, driver) = makeLiveAudio()
        let system = FakeSystem()
        system.refused = ["start"]
        let h = makeHarness(audio: audio, system: system)
        await startLive(h)
        defer { h.controller.shutdown() }
        XCTAssertFalse(h.controller.usesSystemCall)
        driver.reset()
        await postInterruption(.began)
        await postInterruption(.ended, shouldResume: true)
        XCTAssertEqual(driver.calls.filter { $0 == .sessionActive(true) }.count, 1)
        NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        await settle()
        XCTAssertEqual(driver.calls.filter { $0 == .sessionActive(true) }.count, 2)
    }

    func testDeclinedIncomingCallReturnsToLiveAndUnmuted() async {
        let audio = CompanionMockVoiceAudio()
        let h = makeHarness(audio: audio)
        await startLive(h)
        defer { h.controller.shutdown() }

        // The phone rings: interruption, the system takes the audio without holding this call, then gives it back.
        audio.send(.interruptionBegan)
        h.callKit.audioSessionDeactivated()
        XCTAssertTrue(h.controller.isInterrupted)
        XCTAssertFalse(h.controller.isOnHold)
        XCTAssertFalse(h.peer.microphoneEnabled)
        h.callKit.audioSessionActivated()   // no interruptionEnded arrives
        XCTAssertFalse(h.controller.isInterrupted)
        XCTAssertFalse(h.controller.isMuted)
        XCTAssertTrue(h.peer.microphoneEnabled)
        XCTAssertEqual(h.controller.phase, .live)
        XCTAssertEqual(audio.activations, 0)
    }

    func testDeactivationAloneAlsoPausesThenRecovers() async {
        let h = makeHarness()
        await startLive(h)
        defer { h.controller.shutdown() }
        h.callKit.audioSessionDeactivated()
        XCTAssertTrue(h.controller.isInterrupted)
        XCTAssertFalse(h.peer.microphoneEnabled)
        // While the system holds the audio, an in-app Resume waits for didActivate instead of forcing it.
        h.controller.resumeAfterInterruption()
        XCTAssertTrue(h.controller.isInterrupted)
        h.callKit.audioSessionActivated()
        XCTAssertFalse(h.controller.isInterrupted)
        XCTAssertTrue(h.peer.microphoneEnabled)
    }

    /// A person's mute survives a non-hold deactivation and reactivation (negative control for the unmute).
    func testReactivationKeepsThePersonsMute() async {
        let h = makeHarness()
        await startLive(h)
        defer { h.controller.shutdown() }
        h.controller.toggleMute()
        h.callKit.audioSessionDeactivated()
        h.callKit.audioSessionActivated()
        XCTAssertTrue(h.controller.isMuted)
        XCTAssertFalse(h.peer.microphoneEnabled)
    }

    /// Backend whose `.override` echoes are queued until the test delivers them (like NotificationCenter on main).
    @MainActor private final class EchoBackend: CompanionVoiceAudioSessionBackend {
        nonisolated deinit {}
        var onInterruption: (@MainActor (CompanionVoiceInterruptionEvent) -> Void)?
        var onRouteChange: (@MainActor (CompanionVoiceRouteChangeReason) -> Void)?
        var onMediaServicesReset: (@MainActor () -> Void)?
        var onWebRTCReconfigure: (@MainActor () -> Void)?
        var currentOutputPort: CompanionVoiceAudioPortKind = .builtInReceiver
        private(set) var setActiveCalls = 0
        private var queued: [@MainActor () -> Void] = []
        var queuedCount: Int { queued.count }
        func requestMicrophone() async -> Bool { true }
        func activateSession(speakerOverride: Bool) throws { setActiveCalls += 1 }
        func deactivateSession() {}
        func applySpeakerOverride(_ on: Bool) throws { currentOutputPort = on ? .builtInSpeaker : .builtInReceiver; queueEcho() }
        func startObserving() {}
        func stopObserving() {}
        func configureSystemSession() throws {}
        func systemSessionDidActivate(speakerOverride: Bool) throws {
            currentOutputPort = speakerOverride ? .builtInSpeaker : .builtInReceiver
            if speakerOverride { queueEcho() }
        }
        func systemSessionDidDeactivate() {}
        func releaseSystemSession(audioWasActive: Bool) {}
        private func queueEcho() { queued.append { [weak self] in self?.onRouteChange?(.override) } }
        func deliverEchoes() { let echoes = queued; queued = []; echoes.forEach { $0() } }
        func userPicks(_ port: CompanionVoiceAudioPortKind) { currentOutputPort = port; onRouteChange?(.override) }
    }

    func testSpeakerOverrideEchoAcrossHoldAndResumeKeepsTheSpeaker() async {
        let backend = EchoBackend()
        let audio = CompanionSystemVoiceAudio(backend: backend)
        let h = makeHarness(audio: audio)
        await startLive(h)
        defer { h.controller.shutdown() }
        h.controller.setSpeaker(true)
        backend.deliverEchoes()
        XCTAssertTrue(audio.speakerOn)

        h.system.systemPerforms(CXSetHeldCallAction(call: callID, onHold: true))
        h.system.systemPerforms(CXSetHeldCallAction(call: callID, onHold: false))
        XCTAssertEqual(backend.queuedCount, 1, "resume re-applies the speaker; its echo is still in flight")
        // VoiceProcessingIO resets the output to the receiver before the queued echo runs.
        backend.currentOutputPort = .builtInReceiver
        backend.deliverEchoes()
        XCTAssertTrue(audio.speakerOn, "our own echo never clears the person's speaker choice (#1045 token)")
        XCTAssertEqual(backend.setActiveCalls, 0)

        // Negative control: a real pick of iPhone in the route picker (no token left) does turn the speaker off.
        backend.userPicks(.builtInReceiver)
        XCTAssertFalse(audio.speakerOn)
        XCTAssertEqual(h.controller.route, .receiver)
    }

    // MARK: #1073 release ownership, rollback, start receipt and system registration

    private func liveAudio() -> (RecordingDriver, CompanionSystemVoiceAudio) {
        let driver = RecordingDriver()
        return (driver, CompanionSystemVoiceAudio(backend: CompanionLiveVoiceAudioBackend(driver: driver)))
    }

    /// P1: shutdown after an active CallKit call released once; it must never release again or deactivate the
    /// session the system owns, and the system's later didDeactivate changes nothing.
    func testShutdownOfAnActiveSystemCallReleasesExactlyOnce() async {
        let (driver, audio) = liveAudio()
        let h = makeHarness(audio: audio)
        await startLive(h)
        XCTAssertTrue(h.controller.usesSystemCall)
        driver.reset()
        h.controller.shutdown()
        await settle()
        h.callKit.audioSessionDeactivated()
        audio.systemAudioDeactivated()
        XCTAssertEqual(driver.count(.didDeactivate), 1, "\(driver.calls)")
        XCTAssertEqual(driver.count(.sessionActive(false)), 0, "CallKit owns the session: \(driver.calls)")
        XCTAssertEqual(driver.count(.audioEnabled(false)), 1, "\(driver.calls)")
        audio.deactivate()
        XCTAssertEqual(driver.count(.didDeactivate), 1, "a further release is a no-op")
        XCTAssertEqual(driver.count(.sessionActive(false)), 0)
    }

    /// P1, held: the hold already deactivated WebRTC audio; shutdown and the system's later didDeactivate add nothing.
    func testShutdownOfAHeldSystemCallReleasesExactlyOnce() async {
        let (driver, audio) = liveAudio()
        let h = makeHarness(audio: audio)
        await startLive(h)
        driver.reset()
        XCTAssertTrue(h.system.systemPerforms(CXSetHeldCallAction(call: callID, onHold: true)))
        XCTAssertEqual(driver.count(.didDeactivate), 1)
        h.controller.shutdown()
        await settle()
        h.callKit.audioSessionDeactivated()
        XCTAssertEqual(driver.count(.didDeactivate), 1, "\(driver.calls)")
        XCTAssertEqual(driver.count(.sessionActive(false)), 0, "\(driver.calls)")
    }

    /// The in-app-only path still deactivates the session it activated, once.
    func testInAppPathShutdownDeactivatesItsOwnSessionOnce() async {
        let (driver, audio) = liveAudio()
        let system = FakeSystem()
        system.refused = ["start"]
        let h = makeHarness(audio: audio, system: system)
        await startLive(h)
        XCTAssertFalse(h.controller.usesSystemCall)
        driver.reset()
        h.controller.shutdown()
        XCTAssertEqual(driver.count(.didDeactivate), 1, "\(driver.calls)")
        XCTAssertEqual(driver.count(.sessionActive(false)), 1, "\(driver.calls)")
    }

    /// P2: a port override that throws after activation is rolled back inside the backend, so WebRTC's
    /// activation and the app's session stay balanced and a later release adds nothing.
    func testThrowingOverrideRollsBackTheInAppActivation() {
        let (driver, audio) = liveAudio()
        driver.overrideFails = true
        XCTAssertThrowsError(try audio.activate())
        XCTAssertEqual(driver.count(.didActivate), 1)
        XCTAssertEqual(driver.count(.didDeactivate), 1, "\(driver.calls)")
        XCTAssertEqual(driver.count(.sessionActive(true)), 1)
        XCTAssertEqual(driver.count(.sessionActive(false)), 1, "\(driver.calls)")
        XCTAssertEqual(driver.calls.last, .unlock, "rolled back inside the configuration lock")
        audio.deactivate()
        XCTAssertEqual(driver.count(.didDeactivate), 1, "nothing left to release")
        XCTAssertEqual(driver.count(.sessionActive(false)), 1)
    }

    func testThrowingOverrideRollsBackTheSystemActivationWithoutTouchingTheSession() throws {
        let (driver, audio) = liveAudio()
        try audio.prepareForSystemCall()
        driver.overrideFails = true
        XCTAssertThrowsError(try audio.systemAudioActivated())
        XCTAssertEqual(driver.count(.didActivate), 1)
        XCTAssertEqual(driver.count(.didDeactivate), 1, "\(driver.calls)")
        XCTAssertEqual(driver.count(.sessionActive(false)), 0, "the system owns the session")
        audio.deactivate()
        audio.systemAudioDeactivated()
        XCTAssertEqual(driver.count(.didDeactivate), 1, "\(driver.calls)")
        XCTAssertEqual(driver.count(.sessionActive(false)), 0)
    }

    /// Device evidence for #1073: audio live, no system call. A successful start must register exactly one outgoing
    /// system call (what CXCallObserver lists), which ends exactly once; the receipt records every stage.
    func testSuccessfulStartRegistersOneSystemCallThatEndsOnce() async {
        let h = makeHarness()
        await startLive(h)
        defer { h.controller.shutdown() }
        XCTAssertEqual(h.system.listed.count, 1)
        XCTAssertEqual(h.system.listed.first?.outgoing, true)
        XCTAssertTrue(h.system.lists(callID), "the system lists the live outgoing call")
        let receipt = try! XCTUnwrap(h.callKit.receipt?.summary)
        XCTAssertNil(receipt.fallback, "\(receipt.fields)")
        for stage in [CompanionSystemCallStage.requested, .accepted, .startAction, .audioPrepared, .fulfilled, .didActivate, .connected, .registered] {
            XCTAssertTrue(receipt.stages.contains(stage), "\(stage) in \(receipt.fields)")
        }
        h.controller.end()
        await settle()
        h.controller.shutdown()
        await settle()
        XCTAssertEqual(h.system.listed.count, 1)
        XCTAssertEqual(h.system.listed.first?.ends, 1, "ends exactly once")
        XCTAssertNil(h.callKit.receipt?.summary.fallback, "a connected call's receipt keeps its success")
    }

    /// The call list is subscribed before the start is requested, so a change delivered mid-start is never lost.
    func testTheCallListIsSubscribedBeforeTheStartRequest() async {
        let h = makeHarness()
        await startLive(h)
        defer { h.controller.shutdown() }
        XCTAssertEqual(h.system.subscribedAtStartRequest, true)
    }

    /// The system's list changes AFTER the call connects (late observer delivery): the receipt waits, then records
    /// the registration from the callback instead of calling it missing.
    func testALateCallListChangeStillRecordsTheRegistration() async {
        let system = FakeSystem()
        system.delaysListing = true
        let h = makeHarness(system: system, registrationTimeout: .seconds(2))
        await startLive(h)
        defer { h.controller.shutdown() }
        XCTAssertTrue(h.callKit.awaitsRegistration)
        XCTAssertEqual(h.callKit.receipt?.summary.isFinished, false)
        XCTAssertFalse(h.callKit.receipt?.summary.stages.contains(.registered) ?? true)
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(h.callKit.receipt?.summary.isFinished, false, "still waiting inside the bound")
        system.deliverListing()
        XCTAssertFalse(h.callKit.awaitsRegistration)
        let receipt = try! XCTUnwrap(h.callKit.receipt?.summary)
        XCTAssertNil(receipt.fallback, "\(receipt.fields)")
        XCTAssertEqual(receipt.stages.suffix(2), [.connected, .registered])
        XCTAssertTrue(receipt.isFinished)
        XCTAssertEqual(CompanionSystemCallReceiptLog.last, receipt, "mirrored into the local receipt log")
    }

    /// No change within the bound: not registered. A change after the deadline can't flip the finished receipt.
    func testAStartTheSystemNeverListsIsRecordedAsNotRegisteredAfterTheBound() async {
        let system = FakeSystem()
        system.delaysListing = true
        let h = makeHarness(system: system, registrationTimeout: .milliseconds(150))
        await startLive(h)
        defer { h.controller.shutdown() }
        XCTAssertNil(h.callKit.receipt?.summary.fallback, "not decided before the bound")
        let decided = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(2)) { h.callKit.receipt?.summary.isFinished == true }
        XCTAssertTrue(decided)
        XCTAssertEqual(h.callKit.receipt?.summary.fallback, .notRegistered)
        system.deliverListing()
        XCTAssertEqual(h.callKit.receipt?.summary.fallback, .notRegistered, "a late change after the bound is ignored")
        XCTAssertTrue(h.callKit.receipt?.summary.readout.contains("connected, not in the system call list") ?? false)
    }

    /// Ending while the receipt waits resolves it from the list as it stands, once, with no stray deadline after.
    func testEndingWhileWaitingForTheListSettlesTheReceiptOnce() async {
        let system = FakeSystem()
        system.neverLists = true
        let h = makeHarness(system: system, registrationTimeout: .seconds(2))
        await startLive(h)
        XCTAssertTrue(h.callKit.awaitsRegistration)
        h.controller.end()
        await settle()
        XCTAssertFalse(h.callKit.awaitsRegistration)
        XCTAssertEqual(h.callKit.receipt?.summary.fallback, .notRegistered)
        h.controller.shutdown()
    }

    /// Pending start A ends, start B begins, then A's start resumes: B's receipt must stay B's.
    func testASupersededStartLeavesTheNewerReceiptAlone() async {
        let system = FakeSystem()
        system.performsRequests = false
        var ids = [UUID(), UUID()]
        let callKit = CompanionCallKitVoiceCall(provider: system, requester: system, makeUUID: { ids.removeFirst() },
                                                startTimeout: .milliseconds(400), callList: system)
        system.callKit = callKit
        let a = Task { await callKit.startCall() }
        await settle()
        let attemptA = try! XCTUnwrap(callKit.receipt?.summary.attempt)
        callKit.callEnded(.ended(.hangup))
        // B starts in the same main-actor turn, so A's resumed start runs after B's receipt exists.
        let startedB = await callKit.startCall()
        let startedA = await a.value
        XCTAssertFalse(startedA)
        XCTAssertFalse(startedB)
        let b = try! XCTUnwrap(callKit.receipt?.summary)
        XCTAssertEqual(b.attempt, attemptA + 1)
        XCTAssertEqual(b.fallback, .timeout, "B ends on its own timeout, not A's resumed start: \(b.fields)")
        XCTAssertEqual(CompanionSystemCallReceiptLog.entries.first { $0.attempt == attemptA }?.fallback, .cancelled)
    }

    func testFallbackReceiptsNameTheReason() async {
        // Rejected: CXErrorDomainRequestTransaction / unentitled (1), recorded as a label and the code only.
        let rejected = FakeSystem()
        rejected.refused = ["start"]
        let h1 = makeHarness(system: rejected)
        await startLive(h1)
        XCTAssertEqual(h1.callKit.receipt?.summary.fallback, .requestRejected)
        XCTAssertEqual(h1.callKit.receipt?.summary.error, CompanionSystemCallError(label: .requestTransaction, code: 1))
        XCTAssertEqual(h1.callKit.receipt?.summary.error?.transactionCode, .unentitled)
        h1.controller.shutdown()
        // Timeout.
        let silent = FakeSystem()
        silent.performsRequests = false
        let h2 = makeHarness(system: silent, startTimeout: .milliseconds(50))
        await startLive(h2)
        XCTAssertEqual(h2.callKit.receipt?.summary.fallback, .timeout)
        XCTAssertNil(h2.callKit.receipt?.summary.error)
        h2.controller.shutdown()
        // The voice-chat category couldn't be configured inside the start action.
        let audio = CompanionMockVoiceAudio()
        audio.activationFails = true
        let h3 = makeHarness(audio: audio)
        await h3.controller.start(hostID: "h", hostName: "Mac", targetName: "Dispatcher")
        XCTAssertEqual(h3.callKit.receipt?.summary.fallback, .prepareCategoryFailed)
        h3.controller.shutdown()
        // Every receipt string is a fixed label or a number.
        for fields in [h1, h2, h3].compactMap({ $0.callKit.receipt?.summary.fields }) {
            for field in fields { XCTAssertNotNil(field.range(of: "^[a-z]+=[A-Za-z0-9-]+$", options: .regularExpression), field) }
        }
    }

    /// The real system call list in a signed simulator build. Where the simulator has no call service, the receipt
    /// names the reason and the test is skipped (device checks cover the rest).
    func testRealCallObserverListsTheStartedCall() async throws {
        let callKit = CompanionCallKitVoiceCall(provider: CompanionLiveCallKitProvider(), requester: CompanionLiveCallKitRequester())
        let controller = CompanionVoiceController(
            broker: CompanionMockVoiceBroker(), makePeer: { CompanionMockVoicePeer() }, audio: CompanionMockVoiceAudio(),
            pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion), systemCall: callKit)
        await controller.start(hostID: "h", hostName: "Mac", targetName: "Dispatcher")
        let receipt = try XCTUnwrap(callKit.receipt?.summary)
        CompanionMediaRouteHarness.attach("real CallKit receipt: \(receipt.fields.joined(separator: " "))", name: "Real CallKit start", to: self)
        guard controller.usesSystemCall else {
            controller.shutdown()
            throw XCTSkip("Simulator CallKit fell back: \(receipt.fields.joined(separator: " "))")
        }
        let id = try XCTUnwrap(callKit.callID)
        let list = CompanionLiveSystemCallList()
        let listed = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) { list.listsOutgoingCall(id) }
        XCTAssertTrue(listed, "the system lists the outgoing call")
        let registered = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) { callKit.receipt?.summary.isFinished == true }
        XCTAssertTrue(registered)
        XCTAssertEqual(callKit.receipt?.summary.stages.last, .registered, "\(callKit.receipt?.summary.fields ?? [])")
        controller.end()
        let ended = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) { !list.listsOutgoingCall(id) }
        XCTAssertTrue(ended, "the system call ends")
        controller.shutdown()
    }

    // MARK: Group calls (Agent-Clubhouse/Clubhouse#5189): one system call for the whole group

    private func makeGroup(_ h: Harness) -> (CompanionGroupCallController, CompanionMockGroupCallTransport, () -> [CompanionMockVoicePeer]) {
        let transport = CompanionMockGroupCallTransport()
        var peers: [CompanionMockVoicePeer] = []
        let group = CompanionGroupCallController(voice: h.controller, transport: transport,
                                                 makePeer: { let peer = CompanionMockVoicePeer(); peer.level = 0; peers.append(peer); return peer },
                                                 isEnabled: { true })
        return (group, transport, { peers })
    }

    private func add(_ group: CompanionGroupCallController, _ transport: CompanionMockGroupCallTransport) async {
        await group.beginAdd()
        group.select("mock-host-b")
        await group.review()
        guard case .confirming(let consent)? = group.sheet else { return XCTFail("no consent") }
        await group.addParticipant(consent: consent)
        await settle()
        transport.join(transport.legIDs[1])
        await settle()
    }

    func testAddingADispatcherKeepsTheOneSystemCall() async {
        let h = makeHarness()
        await startLive(h)
        let (group, transport, peers) = makeGroup(h)
        defer { group.shutdown(); h.controller.shutdown() }
        await add(group, transport)
        XCTAssertTrue(group.isGroup)
        XCTAssertEqual(h.system.requests("start").count, 1, "no second system call")
        XCTAssertTrue(h.system.requests("end").isEmpty)
        XCTAssertTrue(h.system.ended.isEmpty)
        XCTAssertEqual(h.system.connected, [callID])
        XCTAssertTrue(h.controller.usesSystemCall)
        // The system call UI names the added Dispatcher with the primary; never its computer or id.
        XCTAssertEqual(h.system.updates.last?.localizedCallerName, "Navi + Atlas")
        XCTAssertEqual(h.system.updates.last?.remoteHandle?.value, "Navi + Atlas")
        let shown = h.system.updates.flatMap { [$0.localizedCallerName ?? "", $0.remoteHandle?.value ?? ""] }
        XCTAssertFalse(shown.contains { $0.contains("mock-host-b") })

        // The lock screen's Mute closes every leg's microphone.
        group.address(transport.legIDs[1])
        await settle()
        XCTAssertEqual(peers().last?.microphoneEnabled, true)
        XCTAssertTrue(h.system.systemPerforms(CXSetMutedCallAction(call: callID, muted: true)))
        XCTAssertEqual(peers().last?.microphoneEnabled, false)
        XCTAssertFalse(h.peer.microphoneEnabled)
        XCTAssertTrue(h.system.systemPerforms(CXSetMutedCallAction(call: callID, muted: false)))
        XCTAssertEqual(peers().last?.microphoneEnabled, true)
    }

    func testTheSystemNameFollowsWhoIsPresent() async {
        let h = makeHarness()
        await startLive(h)
        let (group, transport, _) = makeGroup(h)
        defer { group.shutdown(); h.controller.shutdown() }
        await add(group, transport)
        XCTAssertEqual(group.presentOtherNames, ["Atlas"])
        XCTAssertEqual(h.system.updates.map(\.localizedCallerName), ["Navi", "Navi + Atlas"])

        // The added Dispatcher leaves: back to the agent alone, reported once.
        transport.leave(transport.legIDs[1])
        await settle()
        XCTAssertEqual(group.presentOtherNames, [])
        XCTAssertEqual(h.system.updates.map(\.localizedCallerName), ["Navi", "Navi + Atlas", "Navi"])
        XCTAssertEqual(h.system.requests("start").count, 1, "still the one system call")
    }

    func testTheSystemsEndEndsTheWholeGroupOnce() async {
        let h = makeHarness()
        await startLive(h)
        let (group, transport, peers) = makeGroup(h)
        defer { group.shutdown(); h.controller.shutdown() }
        await add(group, transport)
        XCTAssertTrue(h.system.systemPerforms(CXEndCallAction(call: callID)))
        await settle()
        XCTAssertEqual(h.controller.phase, .idle)
        XCTAssertFalse(group.isGroup)
        XCTAssertEqual(peers().last?.closeCount, 1)
        XCTAssertEqual(transport.controls.filter { $0 == .endAll }.count, 1)
        XCTAssertTrue(h.peer.closed)
    }

    func testEndAllInTheAppEndsTheOneSystemCall() async {
        let h = makeHarness()
        await startLive(h)
        let (group, transport, peers) = makeGroup(h)
        defer { group.shutdown(); h.controller.shutdown() }
        await add(group, transport)
        group.endAll()
        await settle()
        XCTAssertEqual(h.system.requests("end").count, 1)
        XCTAssertEqual(peers().last?.closeCount, 1)
        XCTAssertEqual(transport.controls.filter { $0 == .endAll }.count, 1)
    }

    func testAFailedAddLeavesTheSystemCallUntouched() async {
        let h = makeHarness()
        await startLive(h)
        let (group, transport, peers) = makeGroup(h)
        defer { group.shutdown(); h.controller.shutdown() }
        transport.addFailure = .hostOffline
        await group.beginAdd()
        group.select("mock-host-b")
        await group.review()
        guard case .confirming(let consent)? = group.sheet else { return XCTFail("no consent") }
        let updates = h.system.updates.count
        await group.addParticipant(consent: consent)
        await settle()
        XCTAssertFalse(group.isGroup)
        XCTAssertEqual(h.system.requests("start").count, 1)
        XCTAssertTrue(h.system.requests("end").isEmpty && h.system.requests("mute").isEmpty && h.system.requests("held").isEmpty)
        XCTAssertEqual(h.system.updates.count, updates)
        XCTAssertEqual(h.controller.phase, .live)
        XCTAssertTrue(h.peer.microphoneEnabled)
        XCTAssertEqual(peers().last?.closeCount, 1)
    }

    func testGroupCallsNeedVoiceOn() {
        let defaults = UserDefaults.standard
        let voice = defaults.object(forKey: CompanionVoiceSetting.key), groupValue = defaults.object(forKey: CompanionVoiceGroupSetting.key)
        defer { defaults.set(voice, forKey: CompanionVoiceSetting.key); defaults.set(groupValue, forKey: CompanionVoiceGroupSetting.key) }
        defaults.set(false, forKey: CompanionVoiceSetting.key)
        defaults.set(true, forKey: CompanionVoiceGroupSetting.key)
        if !CompanionVoiceMockScenario.isRequested { XCTAssertFalse(CompanionVoiceGroupSetting.isEnabled) }
        defaults.set(true, forKey: CompanionVoiceSetting.key)
        XCTAssertTrue(CompanionVoiceGroupSetting.isEnabled)
        defaults.set(false, forKey: CompanionVoiceGroupSetting.key)
        if !CompanionVoiceGroupMockScenario.isRequested { XCTAssertFalse(CompanionVoiceGroupSetting.isEnabled) }
    }
}
