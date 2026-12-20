import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Client identities cost an RSA key each; two shared ones serve every test here (same / changed identity).
private final class RepairIdentities: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [AnnexClientIdentity]?
    func get() async throws -> [AnnexClientIdentity] {
        if let made = lock.withLock({ made }) { return made }
        let fresh = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[AnnexClientIdentity], Error>) in
            DispatchQueue.global().async {
                continuation.resume(with: Result { [try AnnexClientIdentity.ephemeral(), try AnnexClientIdentity.ephemeral()] })
            }
        }
        return lock.withLock { if made == nil { made = fresh }; return made! }
    }
}
private let repairIdentities = RepairIdentities()

/// The real LiveService, live voice broker and voice controller, wired as the app root wires them, over scripted
/// transports that record every voice request per pairing/route. Media, path and permission are mocks.
@MainActor private final class RepairHarness {
    static let hostID = LiveServiceHarness.hostID
    static let otherHostID = "fe:dc:ba:98:76:54:32:10:fe:dc:ba:98:76:54:32:10"
    let service: CompanionLiveService
    let store: CompanionStore
    let broker: CompanionLiveVoiceBroker
    let controller: CompanionVoiceController
    let audio = CompanionMockVoiceAudio()
    let path = CompanionMockVoicePath()
    let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
    final class Box { var peers: [CompanionMockVoicePeer] = []; var finalized: [CompanionVoiceCallRecord] = [] }
    let box = Box()
    var peer: CompanionMockVoicePeer { box.peers.last! }
    let identity: AnnexClientIdentity
    let otherIdentity: AnnexClientIdentity
    let original: ScriptedAnnexTransport
    let first: AnnexTransportRegistry.Registration

    init() async throws {
        let identities = try await repairIdentities.get()
        identity = identities[0]; otherIdentity = identities[1]
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/harness-icons/\(UUID().uuidString)")
        let service = CompanionLiveService(iconStore: CompanionIconStore(directory: root))
        self.service = service
        store = CompanionStore(service: service)
        store.start()
        broker = CompanionLiveVoiceBroker(binding: { [weak service] in service?.voiceBinding(hostID: $0) },
                                          heartbeat: { [weak service] binding, sessionID, seq, playbackDrained in
            guard let service else { throw AnnexTransportError.disconnected }
            try await service.voiceHeartbeat(binding: binding, sessionID: sessionID, seq: seq, playbackDrained: playbackDrained)
        }) { [weak service] binding, route, body in
            guard let service else { throw AnnexTransportError.disconnected }
            return try await service.voice(binding: binding, route: route, body: body)
        }
        let box = box
        controller = CompanionVoiceController(
            broker: broker,
            makePeer: { let peer = CompanionMockVoicePeer(); box.peers.append(peer); return peer },
            audio: audio, pathMonitor: path,
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion),
            clock: clock.clock)
        controller.onFinalized = { box.finalized.append($0) }
        // As CompanionRuntime.wireVoice does.
        service.onVoicePairingReplaced = { [weak controller] in controller?.pairingReplaced($0) }
        original = await ScriptedAnnexTransport()
        await original.setVoiceTag("old")
        first = try Self.registration(original, identity: identity)
        await service.register(first)
    }

    static func host(_ address: String = "127.0.0.1", hostID: String = hostID, pin: String = String(repeating: "01", count: 32)) throws -> TrustedAnnexHost {
        try TrustedAnnexHost(endpoint: AnnexEndpoint(host: address, port: 8443), verifiedHostID: hostID,
                             verifiedCertificatePin: AnnexCertificatePin(sha256: pin))
    }
    static func registration(_ transport: ScriptedAnnexTransport, identity: AnnexClientIdentity?, host: TrustedAnnexHost? = nil) throws -> AnnexTransportRegistry.Registration {
        AnnexTransportRegistry.Registration(clientIdentity: identity, host: try host ?? Self.host(), alias: "Studio Mac", transport: transport)
    }
    /// The registry's relocate: same host ID, pin, identity and incarnation, a new route and transport.
    func relocation(of previous: AnnexTransportRegistry.Registration, to transport: ScriptedAnnexTransport) throws -> AnnexTransportRegistry.Registration {
        var moved = AnnexTransportRegistry.Registration(clientIdentity: previous.clientIdentity, host: try Self.host("100.81.200.13", pin: previous.host.certificatePin.sha256),
                                                        alias: previous.alias, transport: transport)
        moved.pairingIncarnation = previous.pairingIncarnation
        return moved
    }
    /// The registry's pair/restore for the same desktop: a new pairing incarnation (and a new credential).
    func repair() async throws -> ScriptedAnnexTransport {
        let fresh = await ScriptedAnnexTransport()
        await fresh.setVoiceTag("new")
        await service.register(try Self.registration(fresh, identity: identity))
        return fresh
    }

    func start() async { await controller.start(hostID: Self.hostID, hostName: "Studio Mac", targetName: "Navi") }
    func say(_ text: String, session: String) {
        controller.handle(.transcript(speaker: .voice, text: text, itemID: nil, isFinal: true, sessionID: session), hostID: Self.hostID)
    }
    func stop() { store.stop(); service.remove(hostID: Self.hostID); service.remove(hostID: Self.otherHostID) }
}

@MainActor private func settle() async { for _ in 0..<20 { await Task.yield() } }
@MainActor private func until(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<1000 { if await condition() { return true }; try? await Task.sleep(for: .milliseconds(2)) }
    return false
}
private let renegotiateUnsupported = AnnexHTTPResponse(status: 409, data: Data(#"{"error":"renegotiate_unsupported"}"#.utf8))

enum RepairPhase: String, CaseIterable, Sendable { case permissionPending, connecting, live, resuming }

@Suite @MainActor struct CompanionVoiceRepairTests {
    /// A same-host re-pair ends the call locally before the new transport is installed: transcript cleared,
    /// one finalization, media released and never reopened, and nothing for the old session over either pairing.
    @Test(arguments: RepairPhase.allCases)
    func sameHostRepairEndsTheCallFailClosed(phase: RepairPhase) async throws {
        let h = try await RepairHarness()
        defer { h.stop() }
        var starting: Task<Void, Never>?
        switch phase {
        case .permissionPending:
            h.audio.permissionNotDetermined = true
            starting = Task { await h.start() }
            #expect(await until { h.audio.isAskingPermission })
        case .connecting:
            await h.original.holdVoiceRequest(number: 1)
            starting = Task { await h.start() }
            #expect(await until { await h.original.isVoiceHeld })
            #expect(h.controller.phase == .connecting)
        case .live:
            await h.start()
            #expect(h.controller.phase == .live)
            h.say("Hello from the old session", session: "old-1")
            #expect(!h.controller.lines.isEmpty)
        case .resuming:
            await h.start()
            h.say("Hello from the old session", session: "old-1")
            await h.original.scriptVoice([renegotiateUnsupported])
            await h.original.holdVoiceRequest(number: 3)
            h.peer.drop()
            #expect(await until { await h.original.isVoiceHeld })
            #expect(h.controller.phase == .reconnecting)
            #expect(await h.original.voiceRoutes == [.start, .reoffer(sessionID: "old-1"), .start])
        }
        let peersBefore = h.box.peers.count
        let oldRoutes = await h.original.voiceRoutes

        let fresh = try await h.repair()

        #expect(h.controller.phase == .ended(.stoppedOnPhone))
        #expect(h.controller.lines.isEmpty)
        #expect(h.box.finalized.count == 1)
        #expect(!h.audio.active)
        #expect(!h.path.running)
        #expect(h.box.peers.allSatisfy { $0.closed && !$0.microphoneEnabled })
        #expect(!h.controller.keepsConnectionInBackground)

        // Let every held reply from the old pairing land now.
        if phase == .permissionPending { h.audio.answerPermission(true) }
        await h.original.releaseVoice()
        await starting?.value
        await settle()

        #expect(h.controller.phase == .ended(.stoppedOnPhone))
        #expect(h.box.finalized.count == 1)
        #expect(h.box.peers.count == peersBefore, "No new peer (no audio) after the re-pair")
        #expect(!h.audio.active)
        #expect(await fresh.voiceRoutes.isEmpty, "Zero requests for the old session over the new pairing")
        #expect(await h.original.voiceRoutes == oldRoutes, "No DELETE or resume after the re-pair, even on the old pairing")
        // No automatic fresh call or resume: the person starts a new one, which uses the new pairing.
        await h.start()
        #expect(h.controller.phase == .live)
        #expect(await fresh.voiceRoutes == [.start])
        #expect(await h.original.voiceRoutes == oldRoutes)
    }

    /// Superseded callbacks from the old call arriving after the re-pair are ignored and send nothing.
    @Test func hostileSupersededCallbacksAfterRepairAreIgnored() async throws {
        let h = try await RepairHarness()
        defer { h.stop() }
        await h.start()
        let oldPeer = h.peer
        let freshTransport = try await h.repair()
        let fresh = try #require(h.service.voiceBinding(hostID: RepairHarness.hostID))
        let oldRoutes = await h.original.voiceRoutes
        #expect(oldRoutes == [.start])

        oldPeer.onStateChange?(.connected); oldPeer.drop()
        h.path.change()
        h.say("late transcript", session: "old-1")
        h.controller.handle(.attention(agentID: "agent", sessionID: "old-1"), hostID: RepairHarness.hostID)
        h.controller.handle(.ended(.revoked, sessionID: "old-1"), hostID: RepairHarness.hostID)
        await h.controller.reconnect()
        // The broker itself refuses old-session work at send time, whatever asks for it.
        await h.broker.hangUp(hostID: RepairHarness.hostID, sessionID: "old-1")
        await #expect(throws: CompanionVoiceFailure.notPaired) {
            _ = try await h.broker.reoffer(hostID: RepairHarness.hostID, sessionID: "old-1", offerSDP: "v=0 hostile")
        }
        await #expect(throws: CompanionVoiceFailure.notPaired) {
            _ = try await h.broker.start(hostID: RepairHarness.hostID, .init(offerSDP: "v=0 hostile", clientSessionID: "c", disclosureVersion: 1, resumeOf: "old-1"))
        }
        // A request bound to the old pairing is refused by the service even if a caller kept its binding.
        let stale = CompanionVoicePairingBinding(hostID: RepairHarness.hostID, incarnation: h.first.pairingIncarnation, epoch: fresh.epoch)
        #expect(stale != fresh)
        await #expect(throws: AnnexTransportError.credentialMissing) {
            _ = try await h.service.voice(binding: stale, route: .hangUp(sessionID: "old-1"), body: nil)
        }
        await settle()

        #expect(h.controller.phase == .ended(.stoppedOnPhone))
        #expect(h.controller.lines.isEmpty && h.controller.attention.isEmpty)
        #expect(h.box.finalized.count == 1)
        #expect(h.box.peers.count == 1 && !h.audio.active)
        #expect(await h.original.voiceRoutes == oldRoutes)
        #expect(await freshTransport.voiceRoutes.isEmpty)
    }

    /// Another desktop's registration (new or replaced) never touches this call.
    @Test func unrelatedHostRegistrationLeavesTheCallUnchanged() async throws {
        let h = try await RepairHarness()
        defer { h.stop() }
        await h.start()
        h.say("Still here", session: "old-1")
        let other = await ScriptedAnnexTransport()
        await h.service.register(try RepairHarness.registration(other, identity: h.otherIdentity, host: RepairHarness.host("10.0.0.9", hostID: RepairHarness.otherHostID, pin: String(repeating: "02", count: 32))))
        await h.service.register(try RepairHarness.registration(await ScriptedAnnexTransport(), identity: h.otherIdentity, host: RepairHarness.host("10.0.0.9", hostID: RepairHarness.otherHostID, pin: String(repeating: "02", count: 32))))
        await settle()
        #expect(h.controller.phase == .live)
        #expect(h.controller.lines.map(\.text) == ["Still here"])
        #expect(h.box.finalized.isEmpty)
        #expect(h.audio.active && h.peer.microphoneEnabled)
        // The call's own pairing still carries its requests.
        h.path.change()
        #expect(await until { await h.original.voiceRoutes.count == 2 })
        #expect(await h.original.voiceRoutes == [.start, .reoffer(sessionID: "old-1")])
        #expect(await other.voiceRoutes.isEmpty)
        #expect(h.controller.phase == .live)
    }

    /// A route-only relocation of the same pairing (same host ID, pin, client identity and incarnation) keeps the
    /// call; later requests use the new route, and an answer arriving late on the old route is fenced by the
    /// controller's attempt generation.
    @Test func samePairingRelocationKeepsTheCallAndFencesOldRouteAnswers() async throws {
        let h = try await RepairHarness()
        defer { h.stop() }
        await h.start()
        h.say("Before the move", session: "old-1")
        // The network drops: the ICE-restart PUT goes out on the old route and its answer is held.
        await h.original.holdVoiceRequest(number: 2)
        h.path.change()
        #expect(await until { await h.original.isVoiceHeld })
        #expect(h.controller.phase == .reconnecting)

        let moved = await ScriptedAnnexTransport()
        await moved.setVoiceTag("moved")
        let relocated = try h.relocation(of: h.first, to: moved)
        #expect(relocated.continuesPairing(of: h.first))
        #expect(!h.service.replacesVoicePairing(relocated))
        await h.service.register(relocated)
        #expect(h.controller.phase == .reconnecting)
        #expect(h.box.finalized.isEmpty)
        #expect(h.controller.lines.map(\.text) == ["Before the move"])

        // ICE recovers on its own, then the new network triggers a fresh re-offer over the new route.
        h.peer.onStateChange?(.connected)
        #expect(h.controller.phase == .live)
        h.path.change()
        #expect(await until { await moved.voiceRoutes.count == 1 })
        #expect(await until { h.peer.answers.contains("v=0 moved-reanswer-1") })
        // The old route's late answer belongs to a superseded attempt and is ignored.
        await h.original.releaseVoice()
        await settle()
        #expect(!h.peer.answers.contains("v=0 old-reanswer-2"))
        #expect(h.controller.phase == .live)
        #expect(await moved.voiceRoutes == [.reoffer(sessionID: "old-1")])
        #expect(await h.original.voiceRoutes == [.start, .reoffer(sessionID: "old-1")])
        #expect(h.box.finalized.isEmpty)
        // Hang-up goes over the relocated route of the same pairing.
        h.controller.end()
        #expect(await until { await moved.voiceRoutes.count == 2 })
        #expect(await moved.voiceRoutes.last == .hangUp(sessionID: "old-1"))
        #expect(h.box.finalized.count == 1)
    }

    /// Same host ID and incarnation but a different certificate pin, client identity or no proven identity:
    /// not a continuation, so the call ends fail-closed. (The registry's relocate cannot produce these; only a
    /// pairing, which also mints a new incarnation, can change pin or identity.)
    @Test(arguments: ["pin", "identity", "unknownIdentity"])
    func changedTrustOrIdentityOnTheSameHostEndsTheCall(change: String) async throws {
        let h = try await RepairHarness()
        defer { h.stop() }
        await h.start()
        h.say("Before", session: "old-1")
        let replacement = await ScriptedAnnexTransport()
        var changed = try h.relocation(of: h.first, to: replacement)
        switch change {
        case "pin":
            changed = try RepairHarness.registration(replacement, identity: h.identity, host: RepairHarness.host("100.81.200.13", pin: String(repeating: "09", count: 32)))
            changed.pairingIncarnation = h.first.pairingIncarnation
        case "identity": changed.clientIdentity = h.otherIdentity
        default: changed.clientIdentity = nil
        }
        #expect(changed.pairingIncarnation == h.first.pairingIncarnation)
        #expect(!changed.continuesPairing(of: h.first))
        await h.service.register(changed)
        await settle()
        #expect(h.controller.phase == .ended(.stoppedOnPhone))
        #expect(h.controller.lines.isEmpty)
        #expect(h.box.finalized.count == 1)
        #expect(!h.audio.active)
        #expect(await replacement.voiceRoutes.isEmpty)
        #expect(await h.original.voiceRoutes == [.start])
    }

    /// A pairing attempt for the call's host retires the installed transport at its start (fail closed): the call
    /// ends without a DELETE, and nothing can be sent for the host until a registration is installed again.
    @Test func pairingStartRetiresTheInstalledTransportAndEndsTheCall() async throws {
        let h = try await RepairHarness()
        defer { h.stop() }
        await h.start()
        h.say("Before", session: "old-1")
        let binding = try #require(h.service.voiceBinding(hostID: RepairHarness.hostID))
        h.service.beginPairing(hostID: RepairHarness.hostID)
        #expect(h.controller.phase == .ended(.stoppedOnPhone))
        #expect(h.controller.lines.isEmpty && h.box.finalized.count == 1)
        #expect(h.service.voiceBinding(hostID: RepairHarness.hostID) == nil)
        #expect(!h.service.hasRegistration(h.first))
        h.controller.end()
        await #expect(throws: AnnexTransportError.credentialMissing) {
            _ = try await h.service.voice(binding: binding, route: .hangUp(sessionID: "old-1"), body: nil)
        }
        // Other registration paths cannot reinstall the host while it is being paired.
        await h.service.register(h.first)
        #expect(!h.service.hasRegistration(h.first))
        await settle()
        #expect(await h.original.voiceRoutes == [.start])
        // A failed pairing (nothing committed) asks for a re-sync, which reinstalls the registry's registration.
        #expect(h.service.finishPairing(hostID: RepairHarness.hostID, committed: nil))
        await h.service.register(h.first)
        #expect(h.service.hasRegistration(h.first))
        await h.start()
        #expect(h.controller.phase == .live)
        #expect(await h.original.voiceRoutes == [.start, .start])
        #expect(h.box.finalized.count == 1)
    }

    /// The normal success path does not over-retire: the installed new pairing stays bound for new calls.
    @Test func completedPairingKeepsTheNewBinding() async throws {
        let h = try await RepairHarness()
        defer { h.stop() }
        h.service.beginPairing(hostID: RepairHarness.hostID)
        let fresh = await ScriptedAnnexTransport()
        await fresh.setVoiceTag("new")
        let committed = try RepairHarness.registration(fresh, identity: h.identity)
        await h.service.register(committed, duringPairing: true)
        #expect(!h.service.finishPairing(hostID: RepairHarness.hostID, committed: committed))
        let binding = try #require(h.service.voiceBinding(hostID: RepairHarness.hostID))
        #expect(binding.incarnation == committed.pairingIncarnation)
        await h.start()
        #expect(h.controller.phase == .live)
        #expect(await fresh.voiceRoutes == [.start])
        #expect(await h.original.voiceRoutes.isEmpty)
        #expect(h.box.finalized.isEmpty)
    }
}

// MARK: - Cancel after the registry committed (real registry, real transports, recorded routes and bearers)

/// One desktop route (endpoint + pinned certificate + client identity) as seen by a real `AnnexTransport`: records
/// every request with its Authorization header. Labelled fixture tokens only.
private actor RouteRecordingIO: AnnexIO {
    struct Sent: Equatable, Sendable { let method: String; let path: String; let authorization: String? }
    private(set) var sent: [Sent] = []
    private var starts = 0
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        let path = request.url?.path ?? ""
        sent.append(.init(method: request.httpMethod ?? "", path: path, authorization: request.value(forHTTPHeaderField: "Authorization")))
        guard path.hasPrefix("/api/v1/mobile/voice/") else { throw URLError(.cannotConnectToHost) }
        switch request.httpMethod {
        case "POST":
            starts += 1
            return .init(status: 200, data: Data(#"{"sessionId":"s\#(starts)","answerSdp":"v=0 answer"}"#.utf8))
        case "PUT": return .init(status: 200, data: Data(#"{"answerSdp":"v=0 reanswer"}"#.utf8))
        default: return .init(status: 204, data: Data())
        }
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket { throw URLError(.cannotConnectToHost) }
    /// After `before`, the old route may only see the old transport's own reconnect probes with the OLD bearer
    /// (its socket fails here, so it retries until the registry's commit disconnects it). No chat, command, voice,
    /// or any request with another bearer.
    static func onlyOwnReconnects(_ sent: [Sent], after before: [Sent]) -> Bool {
        sent.starts(with: before) && sent.dropFirst(before.count).allSatisfy {
            $0.method == "GET" && $0.path == "/api/v1/identity" && $0.authorization == "Bearer old-bearer"
        }
    }
}

private actor RegistrationGate {
    private var waiting: CheckedContinuation<Void, Never>?
    private var open = false
    var isWaiting: Bool { waiting != nil }
    func hold() async { if !open { await withCheckedContinuation { waiting = $0 } } }
    func release() { open = true; waiting?.resume(); waiting = nil }
}

enum CommitCancel: String, CaseIterable, Sendable {
    /// Invitation path: register is called from a cancelled task and abandons installation.
    case cancelledRegister
    /// Plain path: pair() throws CancellationError after the commit and never calls register.
    case noRegister
}

@Suite @MainActor struct CompanionVoiceRepairCommitCancelTests {
    static let oldPin = String(repeating: "0a", count: 32)
    static let newPin = String(repeating: "0b", count: 32)

    /// Forces the state: a pairing for host H starts, the registry commits a NEW pairing (new endpoint, new pin, new
    /// identity, credential store now "new-bearer"), and the pairing is cancelled before the service installs it.
    /// No route — voice, a chat read, a stale archive reader, a stale in-flight registration — may then send the new
    /// bearer to the OLD endpoint/pin/identity. The call finalizes once and capture never reopens. A re-sync then
    /// installs the committed pairing and new explicit calls work over it; an unrelated host is untouched.
    @Test(arguments: CommitCancel.allCases)
    func committedRepairThatIsNotInstalledFailsClosedOnEveryRoute(path: CommitCancel) async throws {
        let identities = try await repairIdentities.get()
        let oldHost = try RepairHarness.host("127.0.0.1", pin: Self.oldPin)
        let newHost = try RepairHarness.host("100.81.200.13", pin: Self.newPin)
        let oldIO = RouteRecordingIO(), newIO = RouteRecordingIO(), otherIO = RouteRecordingIO()
        let credentials = MemoryAnnexCredentialStore()
        await credentials.save(try AnnexCredential(bearerToken: "old-bearer"), for: oldHost.hostID)
        await credentials.save(try AnnexCredential(bearerToken: "other-bearer"), for: RepairHarness.otherHostID)
        let otherID = RepairHarness.otherHostID, oldPin = Self.oldPin
        let registry = AnnexTransportRegistry(credentials: credentials, pairings: nil, pairingIO: { host, _ in
            host.hostID == otherID ? otherIO : host.certificatePin.sha256 == oldPin ? oldIO : newIO
        })
        let old = try await registry.restore(host: oldHost, alias: "Studio Mac", clientIdentity: identities[0])
        let other = try await registry.restore(host: RepairHarness.host("10.0.0.9", hostID: RepairHarness.otherHostID, pin: String(repeating: "0c", count: 32)),
                                               alias: "Other Mac", clientIdentity: identities[1])

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/harness-icons/\(UUID().uuidString)")
        let service = CompanionLiveService(iconStore: CompanionIconStore(directory: root))
        defer {
            service.remove(hostID: oldHost.hostID); service.remove(hostID: RepairHarness.otherHostID)
            // Stop every real transport's reconnect loop (their fixture sockets always fail), including the replaced
            // old one the registry no longer lists, so nothing keeps running into later suites.
            Task { await registry.disconnectAll(); await old.transport.disconnect(); await other.transport.disconnect() }
        }
        let broker = CompanionLiveVoiceBroker(binding: { [weak service] in service?.voiceBinding(hostID: $0) }) { [weak service] binding, route, body in
            guard let service else { throw AnnexTransportError.disconnected }
            return try await service.voice(binding: binding, route: route, body: body)
        }
        let audio = CompanionMockVoiceAudio(), pathMonitor = CompanionMockVoicePath()
        final class Box { var peers: [CompanionMockVoicePeer] = []; var finalized = 0 }
        let box = Box()
        let controller = CompanionVoiceController(broker: broker, makePeer: { let p = CompanionMockVoicePeer(); box.peers.append(p); return p },
            audio: audio, pathMonitor: pathMonitor,
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion))
        controller.onFinalized = { _ in box.finalized += 1 }
        service.onVoicePairingReplaced = { [weak controller] in controller?.pairingReplaced($0) }
        await service.register(old)
        await service.register(other)
        let target = CompanionTarget(hostID: oldHost.hostID, projectID: "project", agentID: "agent")
        let otherTarget = CompanionTarget(hostID: RepairHarness.otherHostID, projectID: "project", agentID: "agent")

        // Live call and a chat read on the old pairing; an archive reader is held across the re-pair.
        await controller.start(hostID: oldHost.hostID, hostName: "Studio Mac", targetName: "Navi")
        #expect(controller.phase == .live)
        controller.handle(.transcript(speaker: .voice, text: "Before", itemID: nil, isFinal: true, sessionID: "s1"), hostID: oldHost.hostID)
        _ = try? await service.history(for: target)
        let staleArchive = try service.archive(for: target, sessionID: "older")
        // A registration of the OLD pairing still in flight when the pairing starts (e.g. a sync pass).
        let gate = RegistrationGate()
        let staleRegister = Task { @MainActor in await service.register(old, beforeIconWork: { await gate.hold() }) }
        for _ in 0..<200 where !(await gate.isWaiting) { await Task.yield() }
        #expect(await gate.isWaiting)
        let before = await oldIO.sent
        #expect(before.allSatisfy { $0.authorization == "Bearer old-bearer" })
        #expect(before.contains { $0.method == "POST" } && before.contains { $0.method == "GET" })

        // pair(): begin, the registry commits the NEW pairing, then cancellation before install.
        service.beginPairing(hostID: oldHost.hostID)
        // As the registry's commit does: the replaced transport is disconnected (its own reconnect loop stops). The
        // commit saves first and disconnects after; that narrow on-wire window is the documented desktop residual,
        // so the fixture disconnects first to test only the phone's routes.
        await old.transport.disconnect()
        await credentials.save(try AnnexCredential(bearerToken: "new-bearer"), for: oldHost.hostID)
        let committed = try await registry.restore(host: newHost, alias: "Studio Mac", clientIdentity: identities[1])
        #expect(!committed.continuesPairing(of: old))
        switch path {
        case .cancelledRegister:
            let registering = Task { @MainActor in await service.register(committed, duringPairing: true) }
            registering.cancel()
            await registering.value
        case .noRegister: break
        }
        #expect(service.finishPairing(hostID: oldHost.hostID, committed: committed), "Not installed: re-sync required")
        await gate.release()
        await staleRegister.value
        #expect(!service.hasRegistration(old) && !service.hasRegistration(committed), "No stale registration resurrected")
        #expect(service.voiceBinding(hostID: oldHost.hostID) == nil)

        // Every route for H: voice (End, late callbacks, hang-up/re-offer/resume, a new start), a chat read, the
        // stale archive reader, a command.
        controller.end()
        box.peers.first?.drop(); pathMonitor.change()
        await broker.hangUp(hostID: oldHost.hostID, sessionID: "s1")
        _ = try? await broker.reoffer(hostID: oldHost.hostID, sessionID: "s1", offerSDP: "v=0 late")
        _ = try? await broker.start(hostID: oldHost.hostID, .init(offerSDP: "v=0 late", clientSessionID: "late", disclosureVersion: 1, resumeOf: "s1"))
        await #expect(throws: CompanionVoiceFailure.notPaired) {
            _ = try await broker.start(hostID: oldHost.hostID, .init(offerSDP: "v=0 new", clientSessionID: "new", disclosureVersion: 1, resumeOf: nil))
        }
        await #expect(throws: (any Error).self) { _ = try await service.history(for: target) }
        await #expect(throws: (any Error).self) { _ = try await staleArchive.load(before: nil) }
        for _ in 0..<40 { await Task.yield() }

        let oldSent = await oldIO.sent
        #expect(!oldSent.contains { $0.authorization == "Bearer new-bearer" }, "The new bearer never reaches the old endpoint/pin: \(oldSent)")
        #expect(RouteRecordingIO.onlyOwnReconnects(oldSent, after: before), "Nothing on the old route after the pairing started but the old transport's own old-bearer reconnect probes: \(oldSent)")
        #expect(await newIO.sent.isEmpty, "Nothing for the old session over the new pairing")
        #expect(box.finalized == 1)
        #expect(box.peers.count == 1 && !audio.active && !pathMonitor.running, "Capture never reopens")

        // Unrelated host intact throughout.
        _ = try? await service.history(for: otherTarget)
        #expect(service.hasRegistration(other))
        let otherSent = await otherIO.sent
        #expect(otherSent.allSatisfy { $0.authorization == "Bearer other-bearer" })
        #expect(otherSent.contains { $0.path == "/api/v1/mobile/agents/agent/chat" })

        // The re-sync installs the registry's committed pairing; new explicit work uses it.
        let current = try #require(await registry.all().first { $0.host.hostID == oldHost.hostID })
        #expect(current.transportID == committed.transportID)
        await service.register(current)
        #expect(service.hasRegistration(current))
        controller.dismiss()
        await controller.start(hostID: oldHost.hostID, hostName: "Studio Mac", targetName: "Navi")
        #expect(controller.phase == .live)
        _ = try? await service.history(for: target)
        let newSent = await newIO.sent
        #expect(newSent.allSatisfy { $0.authorization == "Bearer new-bearer" })
        #expect(newSent.contains { $0.method == "POST" && $0.path == "/api/v1/mobile/voice/session" })
        #expect(newSent.contains { $0.path == "/api/v1/mobile/agents/agent/chat" })
        #expect(RouteRecordingIO.onlyOwnReconnects(await oldIO.sent, after: before))
        #expect(box.finalized == 1)
        controller.end()
        #expect(box.finalized == 2)
    }
}

// MARK: - A registration read before a completed re-pair (restore / sync loops)

enum StaleSnapshot: String, CaseIterable, Sendable {
    /// Restore loop: the launch snapshot is read, then the person re-pairs while the loop is still on another host.
    case readBeforePairing
    /// Sync pass: the registry is read while the pairing is in progress but before it commits.
    case readDuringPairing
}

@Suite @MainActor struct CompanionVoiceRepairStaleSnapshotTests {
    /// The re-pair commits AND installs the new pairing; then a loop registers the OLD registration it read earlier.
    /// The service refuses it without touching anything: the new pairing stays installed, its call continues, and
    /// no request (identity, chat, voice) ever carries the new bearer over the old endpoint/pin/identity. An
    /// unrelated host registered from the same snapshot is unaffected.
    @Test(arguments: StaleSnapshot.allCases)
    func staleRegistrationAfterCompletedRepairIsRefusedWithoutTeardown(read: StaleSnapshot) async throws {
        let identities = try await repairIdentities.get()
        let oldHost = try RepairHarness.host("127.0.0.1", pin: CompanionVoiceRepairCommitCancelTests.oldPin)
        let newHost = try RepairHarness.host("100.81.200.13", pin: CompanionVoiceRepairCommitCancelTests.newPin)
        let oldIO = RouteRecordingIO(), newIO = RouteRecordingIO(), otherIO = RouteRecordingIO()
        let credentials = MemoryAnnexCredentialStore()
        await credentials.save(try AnnexCredential(bearerToken: "old-bearer"), for: oldHost.hostID)
        await credentials.save(try AnnexCredential(bearerToken: "other-bearer"), for: RepairHarness.otherHostID)
        let otherID = RepairHarness.otherHostID, oldPin = CompanionVoiceRepairCommitCancelTests.oldPin
        let registry = AnnexTransportRegistry(credentials: credentials, pairings: nil, pairingIO: { host, _ in
            host.hostID == otherID ? otherIO : host.certificatePin.sha256 == oldPin ? oldIO : newIO
        })
        let old = try await registry.restore(host: oldHost, alias: "Studio Mac", clientIdentity: identities[0])
        let other = try await registry.restore(host: RepairHarness.host("10.0.0.9", hostID: RepairHarness.otherHostID, pin: String(repeating: "0c", count: 32)),
                                               alias: "Other Mac", clientIdentity: identities[1])
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/harness-icons/\(UUID().uuidString)")
        let service = CompanionLiveService(iconStore: CompanionIconStore(directory: root))
        defer {
            service.remove(hostID: oldHost.hostID); service.remove(hostID: RepairHarness.otherHostID)
            // Stop every real transport's reconnect loop (their fixture sockets always fail), including the replaced
            // old one the registry no longer lists, so nothing keeps running into later suites.
            Task { await registry.disconnectAll(); await old.transport.disconnect(); await other.transport.disconnect() }
        }
        let broker = CompanionLiveVoiceBroker(binding: { [weak service] in service?.voiceBinding(hostID: $0) }) { [weak service] binding, route, body in
            guard let service else { throw AnnexTransportError.disconnected }
            return try await service.voice(binding: binding, route: route, body: body)
        }
        final class Box { var finalized = 0 }
        let box = Box()
        let controller = CompanionVoiceController(broker: broker, makePeer: { CompanionMockVoicePeer() },
            audio: CompanionMockVoiceAudio(), pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion))
        controller.onFinalized = { _ in box.finalized += 1 }
        service.onVoicePairingReplaced = { [weak controller] in controller?.pairingReplaced($0) }
        await service.register(old)
        await service.register(other)
        let target = CompanionTarget(hostID: oldHost.hostID, projectID: "project", agentID: "agent")
        let otherTarget = CompanionTarget(hostID: RepairHarness.otherHostID, projectID: "project", agentID: "agent")
        _ = try? await service.history(for: target)

        // The loop captures its snapshot and reads the registry (R0), at the case's moment.
        var snapshot = service.pairingSnapshot()
        var staleRead = try #require(await registry.all().first { $0.host.hostID == oldHost.hostID })
        service.beginPairing(hostID: oldHost.hostID)
        if read == .readDuringPairing {
            snapshot = service.pairingSnapshot()
            staleRead = try #require(await registry.all().first { $0.host.hostID == oldHost.hostID })
        }
        #expect(staleRead.transportID == old.transportID)
        let before = await oldIO.sent
        #expect(before.allSatisfy { $0.authorization == "Bearer old-bearer" })

        // The re-pair commits the NEW pairing and installs it; the pairing ends normally.
        // As the registry's commit does: the replaced transport is disconnected (its own reconnect loop stops). The
        // commit saves first and disconnects after; that narrow on-wire window is the documented desktop residual,
        // so the fixture disconnects first to test only the phone's routes.
        await old.transport.disconnect()
        await credentials.save(try AnnexCredential(bearerToken: "new-bearer"), for: oldHost.hostID)
        let committed = try await registry.restore(host: newHost, alias: "Studio Mac", clientIdentity: identities[1])
        await service.register(committed, duringPairing: true)
        #expect(!service.finishPairing(hostID: oldHost.hostID, committed: committed))
        #expect(service.hasRegistration(committed))
        // A call on the new pairing.
        await controller.start(hostID: oldHost.hostID, hostName: "Studio Mac", targetName: "Navi")
        #expect(controller.phase == .live)
        let binding = try #require(service.voiceBinding(hostID: oldHost.hostID))

        // The loop resumes and registers what it read: refused, nothing torn down.
        #expect(!service.isCurrent(snapshot, hostID: oldHost.hostID))
        #expect(service.isCurrent(snapshot, hostID: RepairHarness.otherHostID), "Generations are per host")
        await service.register(staleRead, observedBefore: snapshot)
        await service.register(other, observedBefore: snapshot)
        for _ in 0..<40 { await Task.yield() }
        #expect(service.hasRegistration(committed), "The completed pairing stays installed")
        #expect(!service.hasRegistration(old))
        #expect(service.voiceBinding(hostID: oldHost.hostID) == binding, "The new pairing's call binding is untouched")
        #expect(controller.phase == .live)
        #expect(box.finalized == 0)

        // Non-voice and voice routes after the stale register go over the new pairing only.
        _ = try? await service.history(for: target)
        controller.end()
        #expect(box.finalized == 1)
        let oldSent = await oldIO.sent
        #expect(!oldSent.contains { $0.authorization == "Bearer new-bearer" }, "The new bearer never reaches the old endpoint/pin: \(oldSent)")
        #expect(RouteRecordingIO.onlyOwnReconnects(oldSent, after: before), "Nothing on the old route after the pairing started but the old transport's own old-bearer reconnect probes: \(oldSent)")
        let newSent = await newIO.sent
        #expect(newSent.allSatisfy { $0.authorization == "Bearer new-bearer" })
        #expect(newSent.contains { $0.path == "/api/v1/mobile/agents/agent/chat" })
        #expect(newSent.contains { $0.method == "POST" && $0.path == "/api/v1/mobile/voice/session" })

        // Unrelated host intact; a fresh loop pass (new snapshot, current registry) is a no-op for H.
        #expect(service.hasRegistration(other))
        _ = try? await service.history(for: otherTarget)
        #expect(await otherIO.sent.allSatisfy { $0.authorization == "Bearer other-bearer" })
        let fresh = service.pairingSnapshot()
        let current = try #require(await registry.all().first { $0.host.hostID == oldHost.hostID })
        #expect(current.transportID == committed.transportID && service.hasRegistration(current))
        await service.register(current, observedBefore: fresh)
        #expect(service.hasRegistration(committed))
    }
}

/// C1 heartbeats ride the pairing the session started on: after a re-pair, the old session's beats never go
/// out with the new pairing (nor at all), and a new call beats over the new pairing only.
@Suite(.timeLimit(.minutes(1))) @MainActor struct CompanionVoiceHeartbeatPairingTests {
    @Test func heartbeatsStayOnTheSessionsOwnPairing() async throws {
        let h = try await RepairHarness()
        defer { h.stop() }
        await h.start()
        #expect(h.controller.phase == .live)
        let oldSession = try #require(h.controller.sessionID)
        #expect(await until { await h.original.voiceHeartbeats.count >= 1 })
        h.clock.advance(by: .seconds(10))
        #expect(await until { await h.original.voiceHeartbeats.count >= 2 })
        #expect(await h.original.voiceHeartbeats.map(\.sessionID) == [oldSession, oldSession])
        #expect(await h.original.voiceHeartbeats.map(\.seq) == [1, 2])

        let fresh = try await h.repair()
        await settle()
        let oldCount = await h.original.voiceHeartbeats.count
        for _ in 0..<6 { h.clock.advance(by: .seconds(10)); await settle() }
        #expect(await h.original.voiceHeartbeats.count == oldCount, "Nothing more for the old session")
        #expect(await fresh.voiceHeartbeats.isEmpty, "The new pairing never carries the old session's beats")
        // A heartbeat for the old session asked of the broker directly is refused too.
        await h.broker.heartbeat(hostID: RepairHarness.hostID, sessionID: oldSession, seq: 99)
        #expect(await fresh.voiceHeartbeats.isEmpty)
        #expect(await h.original.voiceHeartbeats.count == oldCount)

        h.controller.dismiss()
        await h.start()
        #expect(h.controller.phase == .live)
        let newSession = try #require(h.controller.sessionID)
        #expect(await until { await fresh.voiceHeartbeats.count >= 1 })
        #expect(await fresh.voiceHeartbeats.map(\.sessionID) == [newSession])
        #expect(await fresh.voiceHeartbeats.map(\.seq) == [1])
        h.controller.end()
    }

    /// A session id the broker never started gets no beat (it never sends for an unknown session).
    @Test func noBeatForASessionTheBrokerDidNotStart() async throws {
        let h = try await RepairHarness()
        defer { h.stop() }
        await h.broker.heartbeat(hostID: RepairHarness.hostID, sessionID: "vb_" + String(repeating: "0", count: 32), seq: 1)
        #expect(await h.original.voiceHeartbeats.isEmpty)
    }

    /// #1062: the post-goodbye `playbackDrained: true` beat rides the session's own pairing with the next `seq`.
    @Test func playbackDrainedHeartbeatRidesSessionsOwnPairing() async throws {
        let h = try await RepairHarness()
        defer { h.stop() }
        await h.start()
        #expect(h.controller.phase == .live)
        let session = try #require(h.controller.sessionID)
        #expect(await until { await h.original.voiceHeartbeats.count >= 1 })

        h.peer.level = 0.4
        h.controller.handle(.ending(sessionID: session), hostID: RepairHarness.hostID)
        await settle()
        h.peer.level = 0
        for _ in 0..<12 {
            h.clock.advance(by: .milliseconds(50))
            await settle()
        }
        #expect(await until { await h.original.voiceHeartbeats.contains(where: { $0.playbackDrained }) })
        let beats = await h.original.voiceHeartbeats
        #expect(beats.count == 2)
        #expect(beats[0].sessionID == session && beats[0].seq == 1 && !beats[0].playbackDrained)
        #expect(beats[1].sessionID == session && beats[1].seq == 2 && beats[1].playbackDrained)
        h.controller.end()
    }
}

/// Broker-only scripts isolate cleanup ordering from media and real credentials/sockets.
@MainActor private final class PendingHangUpHarness {
    static let host = "pending-host"
    var bindings = [PendingHangUpHarness.host: CompanionVoicePairingBinding(hostID: PendingHangUpHarness.host, incarnation: UUID(), epoch: UUID())]
    var routes: [AnnexVoiceRoute] = []
    var sentBindings: [CompanionVoicePairingBinding] = []
    var deleteResult: Result<AnnexHTTPResponse, Error> = .success(.init(status: 204, data: Data()))
    var onDelete: (() -> Void)?
    let clock = AnnexManualClock()
    var stallDeletes = false
    var activeDeletes = 0
    var cancelledDeletes = 0
    var holdNextDelete = false
    var heldDelete: CheckedContinuation<Void, Never>?
    private var nextSession = 0
    private var storedBroker: CompanionLiveVoiceBroker?
    var broker: CompanionLiveVoiceBroker {
        if let storedBroker { return storedBroker }
        let broker = CompanionLiveVoiceBroker(binding: { [weak self] in self?.bindings[$0] }, clock: clock.clock) { [weak self] pairing, route, _ in
            guard let self else { throw CompanionVoiceFailure.notPaired }
            return try await self.send(pairing, route)
        }
        storedBroker = broker
        return broker
    }

    private func send(_ pairing: CompanionVoicePairingBinding, _ route: AnnexVoiceRoute) async throws -> AnnexHTTPResponse {
        routes.append(route); sentBindings.append(pairing)
        if case .hangUp = route {
            let result = deleteResult
            if stallDeletes {
                activeDeletes += 1
                defer { activeDeletes -= 1 }
                do { try await clock.clock.sleep(.seconds(60)) }
                catch { cancelledDeletes += 1; throw error }
            }
            if holdNextDelete {
                holdNextDelete = false
                await withCheckedContinuation { heldDelete = $0 }
            }
            onDelete?()
            return try result.get()
        }
        nextSession += 1
        return .init(status: 200, data: Data("{\"sessionId\":\"s\(nextSession)\",\"answerSdp\":\"v=0 answer\"}".utf8))
    }
    @discardableResult func start(resumeOf: String? = nil, host: String = PendingHangUpHarness.host) async throws -> CompanionVoiceSession {
        try await broker.start(hostID: host, .init(offerSDP: "v=0 offer", clientSessionID: UUID().uuidString,
                                                disclosureVersion: 2, resumeOf: resumeOf))
    }
    func hangUp(_ id: String = "s1") async { await broker.hangUp(hostID: Self.host, sessionID: id) }
}

extension CompanionVoiceRepairTests {
    @Test(arguments: [false, true])
    func endDuringCleanupPreventsPhantomOrSupersedingPost(startB: Bool) async throws {
        let h = PendingHangUpHarness()
        try await h.start(); try await h.start()
        h.deleteResult = .failure(AnnexTransportError.disconnected)
        await h.hangUp("s1"); await h.hangUp("s2")
        h.deleteResult = .success(.init(status: 204, data: Data()))
        h.holdNextDelete = true
        let audio = CompanionMockVoiceAudio()
        let controller = CompanionVoiceController(broker: h.broker, makePeer: { CompanionMockVoicePeer() },
            audio: audio, pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion), clock: h.clock.clock)
        let startA = Task { await controller.start(hostID: PendingHangUpHarness.host, hostName: "Computer", targetName: "Dispatcher") }
        #expect(await until { h.heldDelete != nil })
        #expect(controller.phase == .connecting)
        controller.end()
        #expect(controller.phase == .idle)
        if startB {
            await controller.start(hostID: PendingHangUpHarness.host, hostName: "Computer", targetName: "Dispatcher")
            #expect(controller.phase == .live && controller.sessionID == "s3")
        }
        let routesBeforeRelease = h.routes
        h.heldDelete?.resume(); h.heldDelete = nil
        await startA.value
        #expect(h.routes == routesBeforeRelease, "Ended A sends neither another DELETE nor a stale replace_own POST")
        #expect(h.routes.filter { $0 == .start }.count == (startB ? 3 : 2))
        #expect(controller.phase == (startB ? .live : .idle))
        #expect(audio.active == startB)
        if startB { #expect(controller.sessionID == "s3") }
        controller.end()
    }

    @Test(arguments: [false, true])
    func preStartCleanupStopsOnFirstTransientFailure(serverError: Bool) async throws {
        let h = PendingHangUpHarness()
        for _ in 0..<3 { try await h.start() }
        h.deleteResult = .failure(AnnexTransportError.disconnected)
        for n in 1...3 { await h.hangUp("s\(n)") }
        h.routes.removeAll()
        if serverError { h.deleteResult = .success(.init(status: 503, data: Data())) }
        try await h.start()
        #expect(h.routes == [.hangUp(sessionID: "s1"), .start], "Remaining cleanup must not multiply offline latency")
        h.routes.removeAll()
        h.deleteResult = .success(.init(status: 204, data: Data()))
        try await h.start()
        #expect(h.routes == [.hangUp(sessionID: "s1"), .hangUp(sessionID: "s2"), .hangUp(sessionID: "s3"), .start])
    }

    @Test func cleanupBudgetCancelsAndJoinsStalledDeleteThenPostsRetainingPendingItems() async throws {
        let h = PendingHangUpHarness()
        for _ in 0..<3 { try await h.start() }
        h.deleteResult = .failure(AnnexTransportError.disconnected)
        for n in 1...3 { await h.hangUp("s\(n)") }
        h.routes.removeAll()
        h.stallDeletes = true
        let starting = Task { try await h.start() }
        await h.clock.waitForSleeper(due: CompanionLiveVoiceBroker.pendingHangUpFlushBudget)
        await h.clock.waitForSleeper(due: .seconds(60))
        #expect(h.routes == [.hangUp(sessionID: "s1")] && h.activeDeletes == 1)
        h.clock.advance(by: CompanionLiveVoiceBroker.pendingHangUpFlushBudget)
        _ = try await starting.value
        #expect(h.routes == [.hangUp(sessionID: "s1"), .start])
        #expect(h.activeDeletes == 0 && h.cancelledDeletes == 1, "No cleanup task survives the budget")
        #expect(await until { h.clock.sleeperCount == 0 })
        h.stallDeletes = false
        h.deleteResult = .success(.init(status: 204, data: Data()))
        h.routes.removeAll()
        try await h.start()
        #expect(h.routes == [.hangUp(sessionID: "s1"), .hangUp(sessionID: "s2"), .hangUp(sessionID: "s3"), .start],
                "Cancellation must retain the unacknowledged item and every unattempted item")
    }

    /// Every sub-500 reply acknowledges cleanup, including already-gone and auth refusals.
    @Test(arguments: [200, 204, 404, 410, 401, 403])
    func acknowledgedHangUpIsNotFlushedAgain(status: Int) async throws {
        let h = PendingHangUpHarness()
        try await h.start()
        h.deleteResult = .success(.init(status: status, data: Data()))
        await h.hangUp()
        try await h.start()
        #expect(h.routes == [.start, .hangUp(sessionID: "s1"), .start])
    }

    @Test(arguments: [204, 404, 410])
    func offlineHangUpFlushesBeforeFreshStartAndAcknowledgementClearsIt(status: Int) async throws {
        let h = PendingHangUpHarness()
        try await h.start()
        h.deleteResult = .failure(AnnexTransportError.disconnected)
        await h.hangUp()
        h.deleteResult = .success(.init(status: status, data: Data()))
        try await h.start()
        try await h.start()
        #expect(h.routes == [.start, .hangUp(sessionID: "s1"), .hangUp(sessionID: "s1"), .start, .start])
        #expect(Set(h.sentBindings).count == 1)
    }

    @Test(arguments: [CompanionVoiceFailure.network, .notPaired, .requestRejected, .updateDesktop, .busy])
    func onlyTransientThrownHangUpFailuresAreRetained(failure: CompanionVoiceFailure) async throws {
        let h = PendingHangUpHarness()
        try await h.start()
        h.deleteResult = .failure(failure)
        await h.hangUp()
        h.deleteResult = .success(.init(status: 204, data: Data()))
        try await h.start()
        let deletes = h.routes.filter { $0 == .hangUp(sessionID: "s1") }
        #expect(deletes.count == (failure == .network ? 2 : 1))
    }

    @Test(arguments: [false, true])
    func serverHangUpFailuresRemainPendingAcrossFreshStarts(thrown: Bool) async throws {
        let h = PendingHangUpHarness()
        try await h.start()
        h.deleteResult = thrown ? .failure(AnnexTransportError.rejected(status: 503, code: nil))
            : .success(.init(status: 503, data: Data()))
        await h.hangUp()
        try await h.start()
        h.deleteResult = .success(.init(status: 204, data: Data()))
        try await h.start()
        try await h.start()
        #expect(h.routes == [.start, .hangUp(sessionID: "s1"), .hangUp(sessionID: "s1"), .start,
                             .hangUp(sessionID: "s1"), .start, .start])
    }

    @Test func reconnectFlushesWhileOriginalSocketDeleteIsStillStalled() async throws {
        let h = PendingHangUpHarness()
        try await h.start()
        h.deleteResult = .failure(AnnexTransportError.disconnected)
        h.holdNextDelete = true
        let oldSocket = Task { await h.hangUp() }
        #expect(await until { h.heldDelete != nil })
        h.deleteResult = .success(.init(status: 204, data: Data()))
        try await h.start()
        #expect(h.routes == [.start, .hangUp(sessionID: "s1"), .hangUp(sessionID: "s1"), .start])
        h.heldDelete?.resume(); h.heldDelete = nil
        await oldSocket.value
        try await h.start()
        #expect(h.routes.last == .start && h.routes.count == 5, "Late failure must not resurrect an acknowledged DELETE")
    }

    @Test(arguments: [false, true])
    func pendingHangUpNeverCrossesAReplacementOrRemovedPairing(removed: Bool) async throws {
        let h = PendingHangUpHarness()
        try await h.start()
        h.deleteResult = .failure(AnnexTransportError.disconnected)
        await h.hangUp()
        let old = h.bindings[PendingHangUpHarness.host]
        h.bindings[PendingHangUpHarness.host] = removed ? nil : .init(hostID: PendingHangUpHarness.host, incarnation: UUID(), epoch: UUID())
        if removed {
            await #expect(throws: CompanionVoiceFailure.notPaired) { try await h.start() }
            h.bindings[PendingHangUpHarness.host] = old
        }
        try await h.start()
        #expect(h.routes == [.start, .hangUp(sessionID: "s1"), .start], "No old DELETE even if a removed binding is later restored")
    }

    @Test(arguments: [false, true])
    func pairingChangeWhileFlushingPreventsPost(removed: Bool) async throws {
        let h = PendingHangUpHarness()
        try await h.start()
        h.deleteResult = .failure(AnnexTransportError.disconnected)
        await h.hangUp()
        h.onDelete = { [weak h] in
            h?.bindings[PendingHangUpHarness.host] = removed ? nil : .init(hostID: PendingHangUpHarness.host, incarnation: UUID(), epoch: UUID())
        }
        await #expect(throws: CompanionVoiceFailure.notPaired) { try await h.start() }
        #expect(h.routes == [.start, .hangUp(sessionID: "s1"), .hangUp(sessionID: "s1")])
        h.onDelete = nil
    }

    @Test func resumeAndOtherHostsDoNotFlushPendingHangUps() async throws {
        let h = PendingHangUpHarness()
        try await h.start()
        try await h.start()
        h.deleteResult = .failure(AnnexTransportError.disconnected)
        await h.hangUp()
        h.bindings["other-host"] = .init(hostID: "other-host", incarnation: UUID(), epoch: UUID())
        try await h.start(host: "other-host")
        try await h.start(resumeOf: "s2")
        #expect(h.routes == [.start, .start, .hangUp(sessionID: "s1"), .start, .start])
        h.deleteResult = .success(.init(status: 204, data: Data()))
        try await h.start()
        #expect(Array(h.routes.suffix(2)) == [.hangUp(sessionID: "s1"), .start])
    }

    @Test func pendingHangUpsAreBoundedAndOldestEntriesAreEvicted() async throws {
        let h = PendingHangUpHarness()
        // Create before hanging up so no fresh-start flush intervenes.
        for _ in 0..<(CompanionLiveVoiceBroker.maximumSessions + 2) { try await h.start() }
        h.deleteResult = .failure(AnnexTransportError.disconnected)
        for n in 3...(CompanionLiveVoiceBroker.maximumSessions + 2) { await h.hangUp("s\(n)") }
        // Add two more retained sessions to force pending cleanup eviction as well.
        for _ in 0..<2 {
            let session = try await h.start()
            await h.hangUp(session.sessionID)
        }
        h.routes.removeAll()
        h.deleteResult = .success(.init(status: 204, data: Data()))
        try await h.start()
        let expected = (5...(CompanionLiveVoiceBroker.maximumSessions + 4)).map { AnnexVoiceRoute.hangUp(sessionID: "s\($0)") }
        #expect(h.routes == expected + [.start])
    }
}
