import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@MainActor private final class SpySystemCall: CompanionVoiceSystemCall {
    nonisolated deinit {}
    var onAction: (@MainActor (CompanionVoiceSystemCallAction) -> Bool)?
    var startResult = true
    var activateDuringStart = true
    private(set) var starts = 0
    private(set) var connectedReports = 0
    private(set) var mutedReports: [Bool] = []
    private(set) var callerNames: [String] = []
    private(set) var resumeRequests = 0
    private(set) var refusedReasons: [CompanionSystemCallFallback] = []
    private(set) var endedOutcomes: [CompanionVoicePhase] = []

    func startCall() async -> Bool {
        starts += 1
        guard startResult else { return false }
        let prepared = onAction?(.prepareAudio) ?? false
        guard prepared else { return false }
        if activateDuringStart {
            _ = onAction?(.audioActivated)
        }
        return true
    }

    func reportConnected() { connectedReports += 1 }
    func reportMuted(_ muted: Bool) { mutedReports.append(muted) }
    func updateCallerName(_ name: String) { callerNames.append(name) }
    func requestResume() { resumeRequests += 1 }
    func startRefused(_ reason: CompanionSystemCallFallback, error: Error?) { refusedReasons.append(reason) }
    func callEnded(_ outcome: CompanionVoicePhase) { endedOutcomes.append(outcome) }
}

@MainActor private final class FailingCatalogSource: CompanionVoiceCatalogSource {
    nonisolated deinit {}
    var isAvailable: Bool { true }
    let catalogToReturn: CompanionVoiceCatalog
    var failIntro = false

    init(catalog: CompanionVoiceCatalog) { self.catalogToReturn = catalog }
    func catalog(hostID: String) async throws -> CompanionVoiceCatalog { catalogToReturn }
    func testIntro(hostID: String, voiceID: String, dispatcherName: String, personality: String?) async throws -> String {
        if failIntro { throw CompanionVoiceFailure.updateDesktop }
        return "Hello from \(dispatcherName) using \(voiceID)"
    }
}

@Suite("Voice domain coverage")
@MainActor
struct CompanionVoiceDomainCoverageTests {

    // MARK: - CompanionVoice: Value Types & Disclosure Storage

    @Test func voiceRouteLabelsAttentionIDAndDefaultsDisclosure() {
        #expect(CompanionVoiceRoute.receiver.label(for: .phone) == "iPhone")
        #expect(CompanionVoiceRoute.speaker.label(for: .phone) == "Speaker")
        #expect(CompanionVoiceRoute.headphones.label(for: .phone) == "Headphones")
        #expect(CompanionVoiceRoute.bluetooth.label(for: .phone) == "Bluetooth")
        #expect(CompanionVoiceRoute.car.label(for: .phone) == "Car")
        #expect(CompanionVoiceRoute.other.label(for: .phone) == "Audio")

        let attention = CompanionVoiceAttention(hostID: "host-1", agentID: "agent-7")
        #expect(attention.id == "host-1/agent-7")

        let suiteName = "CompanionVoiceDomainCoverageTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = CompanionVoiceDefaultsDisclosure(defaults: defaults)
        #expect(store.acceptedVersion == 0)
        store.acceptedVersion = 2
        #expect(store.acceptedVersion == 2)
    }

    // MARK: - CompanionVoiceController: System Call (CallKit) Lifecycle & Actions

    @Test func systemCallHoldMuteDeactivateActivateRenameAndEnd() async {
        let broker = CompanionMockVoiceBroker()
        let audio = CompanionMockVoiceAudio()
        let path = CompanionMockVoicePath()
        let system = SpySystemCall()
        var peers: [CompanionMockVoicePeer] = []
        let controller = CompanionVoiceController(
            broker: broker,
            makePeer: { let p = CompanionMockVoicePeer(); peers.append(p); return p },
            audio: audio,
            pathMonitor: path,
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion),
            systemCall: system
        )

        await controller.start(hostID: "h1", hostName: "Mac", targetName: "Navi")
        #expect(controller.phase == .live)
        #expect(controller.usesSystemCall)
        #expect(system.connectedReports == 1)

        // System-initiated mute toggles mic; repeating same mute value is idempotent
        #expect(system.onAction?(.setMuted(true)) == true)
        #expect(controller.isMuted)
        #expect(peers.last?.microphoneEnabled == false)
        let muteCount = system.mutedReports.count
        #expect(system.onAction?(.setMuted(true)) == true)
        #expect(system.mutedReports.count == muteCount)

        // Route-loss mute is cleared by deliberate system unmute
        #expect(system.onAction?(.setMuted(false)) == true)
        #expect(!controller.isMuted)
        audio.send(.routeChanged(.receiver, deviceRemoved: true))
        #expect(controller.isMuted)
        #expect(system.onAction?(.setMuted(false)) == true)
        #expect(!controller.isMuted)

        // Non-hold audio deactivation interrupts without ending; activation restores mic
        #expect(system.onAction?(.audioDeactivated) == true)
        #expect(controller.isInterrupted)
        #expect(peers.last?.microphoneEnabled == false)
        // resumeAfterInterruption while systemAudioActive == false waits for system activation
        controller.resumeAfterInterruption()
        #expect(controller.isInterrupted)
        #expect(system.onAction?(.audioActivated) == true)
        #expect(!controller.isInterrupted)
        #expect(peers.last?.microphoneEnabled == true)

        // Non-hold interruption while systemAudioActive == true can be resumed directly
        audio.send(.interruptionBegan)
        #expect(controller.isInterrupted)
        controller.resumeAfterInterruption()
        #expect(!controller.isInterrupted)
        #expect(peers.last?.microphoneEnabled == true)

        // Hold pauses call without ending; resumeAfterInterruption asks CallKit to resume
        #expect(system.onAction?(.setHeld(true)) == true)
        #expect(controller.isOnHold)
        #expect(controller.isInterrupted)
        #expect(controller.phase == .live)
        controller.resumeAfterInterruption()
        #expect(system.resumeRequests == 1)
        #expect(system.onAction?(.setHeld(false)) == true)
        #expect(!controller.isOnHold)
        #expect(!controller.isInterrupted)

        // Target rename & group other names update CallKit caller name; blank/duplicate ignored
        let namesBefore = system.callerNames.count
        controller.updateTargetName("   ")
        controller.updateTargetName("Navi")
        #expect(system.callerNames.count == namesBefore)
        controller.updateTargetName("Atlas")
        #expect(controller.targetName == "Atlas")
        #expect(system.callerNames.last == "Atlas")

        controller.setGroupOtherNames(["Nova"])
        #expect(system.callerNames.last == "Atlas + Nova")

        // Audio reset under system call calls prepareForSystemCall (not activate)
        let activateBefore = audio.active
        audio.send(.reset)
        #expect(controller.phase == .live)
        #expect(audio.active == activateBefore)

        // System-initiated end terminates the call cleanly
        #expect(system.onAction?(.end) == true)
        #expect(controller.phase == .idle)
        #expect(system.endedOutcomes == [.ended(.hangup)])

        // Late audioDeactivated and end after call ended are safe no-ops
        #expect(system.onAction?(.audioDeactivated) == true)
        #expect(system.onAction?(.end) == true)
        #expect(system.onAction?(.setMuted(true)) == false)
        #expect(system.onAction?(.setHeld(true)) == false)
    }

    @Test func systemCallPrepareGuardAndAudioResetFailuresFailCleanly() async {
        // 1) prepareAudio rejected when phase != .connecting
        let system = SpySystemCall()
        let audio = CompanionMockVoiceAudio()
        let controller = CompanionVoiceController(
            broker: CompanionMockVoiceBroker(),
            makePeer: { CompanionMockVoicePeer() },
            audio: audio,
            pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion),
            systemCall: system
        )
        #expect(system.onAction?(.prepareAudio) == false)
        #expect(system.refusedReasons == [.prepareGuardRejected])

        // 2) prepareForSystemCall failure records prepareCategoryFailed
        audio.activationFails = true
        await controller.start(hostID: "h1", hostName: "Mac", targetName: "Navi")
        #expect(system.refusedReasons.contains(.prepareCategoryFailed))

        // 3) Non-system audio reset failure ends call with .audioUnavailable
        let plainAudio = CompanionMockVoiceAudio()
        let plainController = CompanionVoiceController(
            broker: CompanionMockVoiceBroker(),
            makePeer: { CompanionMockVoicePeer() },
            audio: plainAudio,
            pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion)
        )
        await plainController.start(hostID: "h1", hostName: "Mac", targetName: "Navi")
        #expect(plainController.phase == .live)
        plainAudio.activationFails = true
        plainAudio.send(.reset)
        #expect(plainController.phase == .failed(.audioUnavailable))
    }

    // MARK: - CompanionVoiceGroup: Labels, Candidate Pricing, Unavailable Transport

    @Test func groupParticipantStatusLabelsAndCandidateFormatting() {
        let expected: [(CompanionGroupParticipantStatus, String)] = [
            (.connecting, "Connecting"),
            (.listening, "Listening"),
            (.waiting, "Waiting"),
            (.speaking, "Speaking"),
            (.muted, "Muted"),
            (.paused, "Reconnecting"),
            (.left, "Left"),
            (.ended, "Ended"),
            (.unknown, "Unavailable")
        ]
        for (status, label) in expected {
            #expect(status.label == label)
        }

        let priced = CompanionGroupCallCandidate(
            hostID: "host-b", label: "Atlas", providerID: "openai", providerLabel: "OpenAI",
            audioRecipient: "OpenAI", voice: "marin", voiceLabel: "Marin",
            activePerMinute: 0.06, requiresDataChannel: false, phoneJoinable: true
        )
        #expect(priced.id == "host-b")
        #expect(priced.priceText == "About $0.06 a minute")
        #expect(priced.isDisclosed)

        let unpriced = CompanionGroupCallCandidate(
            hostID: "host-c", label: "Nova", providerID: "local", providerLabel: "Local",
            audioRecipient: "Local host", voice: "alloy", voiceLabel: "Alloy",
            activePerMinute: nil, requiresDataChannel: false, phoneJoinable: true
        )
        #expect(unpriced.priceText == "Not priced")

        let unavailable = CompanionGroupCallUnavailable(hostID: "host-d", label: "Offline", reason: .hostOffline)
        #expect(unavailable.id == "host-d")
    }

    @Test func unavailableGroupCallTransportRejectsEveryOperationAsHostOutdated() async {
        let transport = CompanionUnavailableGroupCallTransport()
        #expect(transport.capability(hostID: "h1") == nil)

        await #expect(throws: CompanionGroupCallError.hostOutdated) {
            _ = try await transport.hosts(primaryHostID: "h1", sessionID: "s1")
        }
        await #expect(throws: CompanionGroupCallError.hostOutdated) {
            _ = try await transport.prepareAdd(primaryHostID: "h1", sessionID: "s1", hostID: "h2")
        }
        await #expect(throws: CompanionGroupCallError.hostOutdated) {
            _ = try await transport.add(primaryHostID: "h1", consentID: "c1", offerSDP: "v=0")
        }
        await #expect(throws: CompanionGroupCallError.hostOutdated) {
            _ = try await transport.snapshot(primaryHostID: "h1", callID: "g1")
        }
        await #expect(throws: CompanionGroupCallError.hostOutdated) {
            try await transport.control(primaryHostID: "h1", callID: "g1", .endAll)
        }
    }

    // MARK: - CompanionVoiceCatalog & SettingsModel

    @Test func voiceCatalogHidesCopilotAndUnavailableSourceFailsClosed() async {
        let catalog = CompanionVoiceCatalog(
            providers: [
                .init(id: "openai", name: "OpenAI", isAvailable: true, unavailableReason: nil),
                .init(id: "gemini", name: "Gemini", isAvailable: true, unavailableReason: nil),
                .init(id: "copilot-voice", name: "Copilot", isAvailable: true, unavailableReason: nil),
                .init(id: "offline", name: "Offline", isAvailable: false, unavailableReason: "No key")
            ],
            voices: [
                .init(id: "marin", name: "Marin", providerID: "openai"),
                .init(id: "aoede", name: "Aoede", providerID: "gemini"),
                .init(id: "cop-1", name: "Copilot 1", providerID: "copilot-voice")
            ],
            defaultVoiceID: "marin"
        )

        #expect(catalog.voices(for: "copilot-voice").isEmpty)
        #expect(catalog.voices(for: "gemini").map(\.id) == ["aoede"])

        let unavailable = CompanionUnavailableVoiceCatalogSource()
        #expect(!unavailable.isAvailable)
        let empty = try? await unavailable.catalog(hostID: "h1")
        #expect(empty?.providers.isEmpty == true)
        await #expect(throws: CompanionVoiceFailure.updateDesktop) {
            _ = try await unavailable.testIntro(hostID: "h1", voiceID: "v1", dispatcherName: "Navi", personality: nil)
        }

        // SettingsModel: switching provider picks that provider's first voice when defaultVoiceID belongs elsewhere
        let suiteName = "CompanionVoiceCatalogCoverage.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let source = FailingCatalogSource(catalog: catalog)
        let settings = CompanionVoiceSettingsModel(source: source, defaults: defaults)
        await settings.load(hostID: "h1")
        #expect(settings.providerID == "openai" && settings.voiceID == "marin")

        // Unavailable or hidden provider selection is ignored
        settings.selectProvider("offline")
        settings.selectProvider("copilot-voice")
        #expect(settings.providerID == "openai")

        // Switching to gemini falls back to gemini's first voice ("aoede")
        settings.selectProvider("gemini")
        #expect(settings.providerID == "gemini" && settings.voiceID == "aoede")

        // testVoice failure sets intro = .failed
        source.failIntro = true
        await settings.testVoice(hostID: "h1", dispatcherName: "Navi", personality: nil)
        #expect(settings.intro == .failed)
    }

    // MARK: - CompanionVoiceGroupWire: Notices, Unavailable Hosts, Consent Failure

    @Test func groupWireDecodesNoticesUnavailableHostsAndRejectsMalformedConsent() throws {
        // hosts response with unavailable host
        let hostsJSON = """
        {"eligible":[],"unavailable":[{"hostId":"h2","label":"Work Mac","reason":"group_calls_off"},{"hostId":"bad id!","label":"Bad","reason":"host_offline"}]}
        """
        let hosts = try CompanionVoiceGroupWire.hosts(from: AnnexHTTPResponse(status: 200, data: Data(hostsJSON.utf8)))
        #expect(hosts.eligible.isEmpty)
        #expect(hosts.unavailable.count == 1)
        #expect(hosts.unavailable[0].hostID == "h2")
        #expect(hosts.unavailable[0].reason == .groupCallsOff)

        // consent missing required fields fails
        let badConsent = #"{"id":"c1","participants":[]}"#
        #expect(throws: CompanionGroupCallError.failed) {
            _ = try CompanionVoiceGroupWire.consent(from: AnnexHTTPResponse(status: 200, data: Data(badConsent.utf8)))
        }

        // snapshot with joined/left notices (both floating-point and integer timestamps)
        let snapJSON = """
        {
          "callId":"call-1","seq":2,"state":"active","capS":1800,"remainingS":1790,
          "primaryHostId":"h1","addressedId":"leg-1","audibleId":null,"personMuted":false,
          "participants":[],
          "transcript":[],
          "notices":[
            {"id":"n1","kind":"joined","participantId":"leg-2","label":"Atlas","at":1700000000.5},
            {"id":"n2","kind":"left","participantId":"leg-2","label":"Atlas","at":1700000060}
          ]
        }
        """
        let snapshot = try CompanionVoiceGroupWire.snapshot(from: AnnexHTTPResponse(status: 200, data: Data(snapJSON.utf8)))
        #expect(snapshot.notices.count == 2)
        #expect(snapshot.notices[0].kind == .joined && snapshot.notices[0].at == 1700000000.5)
        #expect(snapshot.notices[1].kind == .left && snapshot.notices[1].at == 1700000060.0)
    }

    // MARK: - CompanionPreferences: Collapsed Agent Filtering

    @Test func preferencesCollapsedAgentsFiltersMatchingRows() {
        let suiteName = "CompanionPreferencesCoverage.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = CompanionPreferences(defaults: defaults, systemDeviceName: "Test iPhone")
        let targetA = CompanionTarget(hostID: "h1", projectID: "p1", agentID: "a1")
        let targetB = CompanionTarget(hostID: "h1", projectID: "p1", agentID: "a2")
        prefs.toggleAgentCollapsed(targetA)

        let tree = CompanionAgentTree.build([
            CompanionAgent(id: targetA, name: "Alpha", subtitle: "", status: .working),
            CompanionAgent(id: targetB, name: "Beta", subtitle: "", status: .working)
        ], sort: .custom, held: nil, lastActivity: \.lastActivity)
        #expect(prefs.collapsedAgents(in: tree.active) == [targetA])
    }

    // MARK: - CompanionVoiceMockScenario Helpers

    @Test func voiceMockScenarioStreamLinesAndAvailability() async {
        #expect(CompanionVoiceMockScenario.streamLine(0).hasPrefix("Line 1:"))
        #expect(CompanionVoiceMockScenario.streamLine(CompanionVoiceMockScenario.streamLineCount - 1) == "Stream done.")

        let availability = CompanionVoiceMockScenario.makeAvailability()
        await availability.refresh(hostID: "mock-host", enabledLocally: true)?.value
        #expect(availability.showsCall(hostID: "mock-host", enabledLocally: true))
    }
}
