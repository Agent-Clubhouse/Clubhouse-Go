#if DEBUG
import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

// DEBUG-only fakes for voice calls (#1024): the whole call flow, every broker error and the
// network-switch path run in unit tests and the simulator with no computer, key or real audio.

/// Scripted broker. Each call pops the next scripted result; an empty script succeeds.
@MainActor final class CompanionMockVoiceBroker: CompanionVoiceBroker {
    nonisolated deinit {}
    enum Result { case ok, fail(CompanionVoiceFailure) }
    var startResults: [Result] = []
    var reofferResults: [Result] = []
    private(set) var starts: [CompanionVoiceStartRequest] = []
    private(set) var reoffers: [(sessionID: String, offer: String)] = []
    private(set) var hangUps: [String] = []
    private var sessions = 0
    /// Called after a successful start, so a demo can stream events for the new session.
    var onStarted: (@MainActor (String, String) -> Void)?
    /// Holds `start` until released, to test superseded attempts.
    var holdStart = false
    private var held: [CheckedContinuation<Void, Never>] = []

    func release() { let waiting = held; held = []; waiting.forEach { $0.resume() } }
    var heldCount: Int { held.count }

    func start(hostID: String, _ request: CompanionVoiceStartRequest) async throws -> CompanionVoiceSession {
        starts.append(request)
        if holdStart { await withCheckedContinuation { held.append($0) } }
        if !startResults.isEmpty, case .fail(let failure) = startResults.removeFirst() { throw failure }
        sessions += 1
        let id = "mock-session-\(sessions)"
        onStarted?(hostID, id)
        return .init(sessionID: id, answerSDP: "v=0 mock-answer-\(sessions)", expiresAt: nil)
    }

    func reoffer(hostID: String, sessionID: String, offerSDP: String) async throws -> String {
        reoffers.append((sessionID, offerSDP))
        if !reofferResults.isEmpty, case .fail(let failure) = reofferResults.removeFirst() { throw failure }
        return "v=0 mock-reanswer"
    }

    func hangUp(hostID: String, sessionID: String) async { hangUps.append(sessionID) }

    struct Heartbeat: Equatable {
        let hostID: String
        let sessionID: String
        let seq: Int
        var playbackDrained: Bool = false
    }
    private(set) var heartbeats: [Heartbeat] = []
    func heartbeat(hostID: String, sessionID: String, seq: Int, playbackDrained: Bool) async {
        heartbeats.append(.init(hostID: hostID, sessionID: sessionID, seq: seq, playbackDrained: playbackDrained))
    }
}

/// A peer that "connects" as soon as it has an answer, unless told otherwise.
@MainActor final class CompanionMockVoicePeer: CompanionVoicePeer {
    nonisolated deinit {}
    var onStateChange: (@MainActor (CompanionVoicePeerState) -> Void)?
    var connectsOnAnswer = true
    private(set) var offers: [Bool] = []
    private(set) var answers: [String] = []
    private(set) var microphoneEnabled = false
    private(set) var closed = false

    func makeOffer(iceRestart: Bool) async throws -> String {
        offers.append(iceRestart)
        return "v=0 mock-offer-\(offers.count)\(iceRestart ? " ice-restart" : "")"
    }
    func accept(answerSDP: String) async throws {
        answers.append(answerSDP)
        if connectsOnAnswer { onStateChange?(.connected) }
    }
    func setMicrophoneEnabled(_ enabled: Bool) { microphoneEnabled = enabled }
    /// A gentle synthetic level so the simulator's ring moves; tests can pin it.
    private(set) var levelReads = 0
    var level: Double? = nil
    func remoteAudioLevel() async -> Double {
        levelReads += 1
        return level ?? (0.35 + 0.3 * sin(Date().timeIntervalSinceReferenceDate * 6))
    }
    /// The drain monitor's reads, counted apart from the activity ring's.
    private(set) var outputLevelReads = 0
    func remoteOutputLevel() async -> Double {
        outputLevelReads += 1
        return level ?? (0.35 + 0.3 * sin(Date().timeIntervalSinceReferenceDate * 6))
    }
    var onClose: (() -> Void)?
    func close() { closed = true; closeCount += 1; microphoneEnabled = false; remoteAudioEnabled = false; onClose?() }
    func drop() { onStateChange?(.disconnected) }
    /// Group calls (#5189): every close is counted, so teardown can be proven exactly once.
    private(set) var closeCount = 0
    private(set) var remoteAudioEnabled = true
    func setRemoteAudioEnabled(_ enabled: Bool) { remoteAudioEnabled = enabled }
}

@MainActor final class CompanionMockVoiceAudio: CompanionVoiceAudio {
    nonisolated deinit {}
    var onEvent: (@MainActor (CompanionVoiceAudioEvent) -> Void)?
    var route: CompanionVoiceRoute = .receiver
    var microphoneAllowed = true
    var activationFails = false
    private(set) var active = false
    private(set) var permissionRequests = 0
    /// "Not determined": the iOS prompt stays up until `answerPermission` is called.
    var permissionNotDetermined = false
    private var pendingPermission: CheckedContinuation<Bool, Never>?
    var isAskingPermission: Bool { pendingPermission != nil }
    func requestMicrophone() async -> Bool {
        permissionRequests += 1
        guard permissionNotDetermined else { return microphoneAllowed }
        return await withCheckedContinuation { pendingPermission = $0 }
    }
    func answerPermission(_ allowed: Bool) {
        permissionNotDetermined = false
        microphoneAllowed = allowed
        let pending = pendingPermission; pendingPermission = nil
        pending?.resume(returning: allowed)
    }
    func activate() throws {
        if activationFails { throw CompanionVoiceFailure.audioUnavailable }
        activations += 1
        active = true
    }
    var onDeactivate: (() -> Void)?
    func deactivate() { active = false; systemPrepared = false; deactivations += 1; onDeactivate?() }
    func setSpeaker(_ on: Bool) { route = on ? .speaker : .receiver }
    func send(_ event: CompanionVoiceAudioEvent) { onEvent?(event) }
    // System call UI path (#1040).
    private(set) var systemPrepared = false
    private(set) var systemActivations = 0
    private(set) var systemDeactivations = 0
    private(set) var activations = 0
    private(set) var deactivations = 0
    func prepareForSystemCall() throws {
        if activationFails { throw CompanionVoiceFailure.audioUnavailable }
        systemPrepared = true
    }
    func systemAudioActivated() throws {
        if activationFails { throw CompanionVoiceFailure.audioUnavailable }
        systemActivations += 1
        active = true
    }
    func systemAudioDeactivated() { systemDeactivations += 1; active = false }
}

@MainActor final class CompanionMockVoicePath: CompanionVoicePathMonitoring {
    nonisolated deinit {}
    var onChange: (@MainActor () -> Void)?
    private(set) var running = false
    func start() { running = true }
    func stop() { running = false }
    func change() { onChange?() }
}

/// Models the PROPOSED after-call summary/transcript shape (see CompanionVoiceAfterCall.swift). This is a fixture,
/// not backend acceptance: the broker contract isn't agreed and the shipped source is unavailable.
@MainActor final class CompanionMockVoiceSummarySource: CompanionVoiceSummarySource {
    nonisolated deinit {}
    enum SummaryResult { case status(CompanionVoiceSummaryStatus), fail(CompanionVoiceFailure) }
    var isAvailable = true
    /// Each read pops the next result; the last one repeats.
    var summaryResults: [SummaryResult] = [.status(.pending), .status(.written("Checked the build: step 3 of 5, tests next. River asked to run the tests."))]
    /// Pages by cursor: nil is the first page.
    var pages: [String?: CompanionVoiceTranscriptPage] = [:]
    var transcriptFailure: CompanionVoiceFailure?
    private(set) var summaryReads: [String] = []
    private(set) var transcriptReads: [String?] = []

    func summary(hostID: String, sessionID: String) async throws -> CompanionVoiceSummaryStatus {
        summaryReads.append(sessionID)
        let result = summaryResults.count > 1 ? summaryResults.removeFirst() : summaryResults.first ?? .status(.unavailable)
        switch result {
        case .status(let status): return status
        case .fail(let failure): throw failure
        }
    }
    func transcript(hostID: String, sessionID: String, cursor: String?) async throws -> CompanionVoiceTranscriptPage {
        transcriptReads.append(cursor)
        if let transcriptFailure { throw transcriptFailure }
        return pages[cursor] ?? .init(turns: [], nextCursor: nil)
    }

    /// The `--voice-mock` scenario: the summary is written on the second read; the transcript has two pages.
    static func scenario() -> CompanionMockVoiceSummarySource {
        let source = CompanionMockVoiceSummarySource()
        source.pages = [
            nil: .init(turns: [.init(at: nil, speaker: .person, text: "What is the build doing?"),
                               .init(at: nil, speaker: .voice, text: "The build agent is on step 3 of 5. Tests are next.")],
                       nextCursor: "mock-cursor-2"),
            "mock-cursor-2": .init(turns: [.init(at: nil, speaker: .voice, text: "River wants to run the tests; I've put the approval on your screen.")],
                                   nextCursor: nil),
        ]
        return source
    }
}

/// Models the PROPOSED catalog shape (see CompanionVoiceCatalog.swift). Fixture data, not a verified catalog:
/// the real list, its size and its default come from the computer once the contract is agreed.
@MainActor final class CompanionMockVoiceCatalogSource: CompanionVoiceCatalogSource {
    nonisolated deinit {}
    var isAvailable = true
    var failure: CompanionVoiceFailure?
    var fixture = CompanionVoiceCatalog(
        providers: [
            .init(id: "mock-live", name: "Voice service (mock)", isAvailable: true, unavailableReason: nil),
            .init(id: "copilot-voice", name: "Copilot (mock)", isAvailable: true, unavailableReason: nil),
            .init(id: "mock-other", name: "Other service (mock)", isAvailable: false, unavailableReason: "No key on your computer."),
        ],
        voices: [
            .init(id: "mock-marin", name: "Marin (mock)", providerID: "mock-live"),
            .init(id: "mock-cedar", name: "Cedar (mock)", providerID: "mock-live"),
            .init(id: "mock-copilot", name: "Copilot voice (mock)", providerID: "copilot-voice"),
            .init(id: "mock-other-1", name: "Other (mock)", providerID: "mock-other"),
        ],
        defaultVoiceID: "mock-marin")
    private(set) var catalogReads = 0
    private(set) var intros: [(voiceID: String, name: String)] = []

    func catalog(hostID: String) async throws -> CompanionVoiceCatalog {
        catalogReads += 1
        if let failure { throw failure }
        return fixture
    }
    /// Written from the Dispatcher's name (and personality when known). Text only: no audio, no provider, no spend.
    func testIntro(hostID: String, voiceID: String, dispatcherName: String, personality: String?) async throws -> String {
        intros.append((voiceID, dispatcherName))
        if let failure { throw failure }
        let voice = fixture.voice(voiceID)?.name ?? voiceID
        let style = personality.map { " \($0)" } ?? ""
        return "Hi, I'm \(dispatcherName).\(style) This is how I'd sound as \(voice). Ask me what your projects are doing."
    }
}

@MainActor final class CompanionMemoryVoiceDisclosure: CompanionVoiceDisclosureStore {
    nonisolated deinit {}
    var acceptedVersion: Int
    init(acceptedVersion: Int = 0) { self.acceptedVersion = acceptedVersion }
}

/// Simulator and UI-test flow: a mock call that talks back, raises one approval and can switch networks.
/// Launch arguments: `--voice-mock` (enables the setting and the fake broker), `--voice-mock-error=<code>`
/// (first start fails with that broker code), `--voice-mock-accepted` (skip the disclosure), `--voice-mock-stream`
/// (no approval; instead the Dispatcher streams many long replies token by token, for the pinned-stage tests).
@MainActor enum CompanionVoiceMockScenario {
    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains("--voice-mock") }

    static func makeController(emitAttentionFor agentID: String? = nil) -> CompanionVoiceController {
        let arguments = ProcessInfo.processInfo.arguments
        let broker = CompanionMockVoiceBroker()
        if let code = arguments.first(where: { $0.hasPrefix("--voice-mock-error=") })?.split(separator: "=").last.map(String.init) {
            let failure = code == "404" ? .updateDesktop
                : CompanionVoiceWire.failure(code: code, retryAfter: 30) ?? .unknown(code: code)
            broker.startResults = [.fail(failure)]
        }
        let path = CompanionMockVoicePath()
        let controller = CompanionVoiceController(
            broker: broker, makePeer: { CompanionMockVoicePeer() }, audio: CompanionMockVoiceAudio(), pathMonitor: path,
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: arguments.contains("--voice-mock-accepted") ? CompanionVoiceController.disclosureVersion : 0),
            summarySource: CompanionMockVoiceSummarySource.scenario(),
            settings: CompanionVoiceSettingsModel(source: CompanionMockVoiceCatalogSource()))
        controller.deferRelease = CompanionVoiceController.releaseAfterDismissal
        broker.onStarted = { [weak controller] hostID, session in
            Task { @MainActor in
                let script: [CompanionVoiceEvent] = [
                    .mode(standby: false, sessionID: session),
                    .transcript(speaker: .person, text: "What is the build doing?", itemID: "u1", isFinal: true, sessionID: session),
                    .transcript(speaker: .voice, text: "The build agent is on step 3 of 5. ", itemID: "a1", isFinal: false, sessionID: session),
                    .transcript(speaker: .voice, text: "Tests are next.", itemID: "a1", isFinal: true, sessionID: session)
                ]
                for event in script {
                    try? await Task.sleep(for: .milliseconds(150))
                    controller?.handle(event, hostID: hostID)
                }
                if arguments.contains("--voice-mock-stream") {
                    await streamReplies(controller: controller, hostID: hostID, session: session)
                } else if let agentID {
                    try? await Task.sleep(for: .milliseconds(150))
                    controller?.handle(.attention(agentID: agentID, sessionID: session), hostID: hostID)
                }
            }
        }
        mockPath = path
        return controller
    }
    /// Lines the streaming scenario says, each streamed a word at a time. The last line is always "Stream done."
    static let streamLineCount = 16
    static func streamLine(_ index: Int) -> String {
        index == streamLineCount - 1 ? "Stream done."
            : "Line \(index + 1): the build agent finished another long step and is now checking every test target, "
            + "the release notes and the archive, so this reply wraps across several lines on an iPhone."
    }

    private static func streamReplies(controller: CompanionVoiceController?, hostID: String, session: String) async {
        for index in 0..<streamLineCount {
            let words = streamLine(index).split(separator: " ", omittingEmptySubsequences: false)
            for (n, word) in words.enumerated() {
                try? await Task.sleep(for: .milliseconds(25))
                guard let controller, controller.phase.holdsMicrophone else { return }
                let last = n == words.count - 1
                controller.handle(.transcript(speaker: .voice, text: String(word) + (last ? "" : " "), itemID: "s\(index)",
                                              isFinal: last, sessionID: session), hostID: hostID)
            }
            if index < streamLineCount - 1 {
                controller?.handle(.transcript(speaker: .person, text: "Then tell me about part \(index + 2) of the build",
                                               itemID: "p\(index)", isFinal: true, sessionID: session), hostID: hostID)
            }
        }
    }

    /// Every computer can take a call, answered without any network.
    static func makeAvailability() -> CompanionVoiceAvailability {
        let incarnation = UUID(), epoch = UUID()
        return CompanionVoiceAvailability(
            binding: { .init(hostID: $0, incarnation: incarnation, epoch: epoch) },
            fetch: { _ in
                AnnexHTTPResponse(status: 200, data: Data(
                    #"{"availability":{"voice":{"enabled":true,"disclosureVersion":\#(CompanionVoiceController.disclosureVersion),"reasons":[]}},"providers":[]}"#.utf8))
            })
    }

    /// The UI test's "Switch network" control reaches the fake path monitor through this.
    static var mockPath: CompanionMockVoicePath?
}
#endif
