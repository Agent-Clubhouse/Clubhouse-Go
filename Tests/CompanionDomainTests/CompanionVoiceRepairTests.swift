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
        broker = CompanionLiveVoiceBroker(binding: { [weak service] in service?.voiceBinding(hostID: $0) }) { [weak service] binding, route, body in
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

    /// A pairing that failed without returning a registration is treated as possibly committed (fail closed).
    @Test func failedPairingAttemptFailsClosed() async throws {
        let h = try await RepairHarness()
        defer { h.stop() }
        await h.start()
        h.service.holdVoice(hostID: RepairHarness.hostID)
        h.service.finishVoicePairing(hostID: RepairHarness.hostID, committed: nil)
        #expect(h.controller.phase == .ended(.stoppedOnPhone))
        #expect(h.box.finalized.count == 1)
        await settle()
        #expect(await h.original.voiceRoutes == [.start])
    }

    /// The normal success path does not over-retire: the installed new pairing stays bound for new calls.
    @Test func completedPairingKeepsTheNewBinding() async throws {
        let h = try await RepairHarness()
        defer { h.stop() }
        h.service.holdVoice(hostID: RepairHarness.hostID)
        let fresh = await ScriptedAnnexTransport()
        await fresh.setVoiceTag("new")
        let committed = try RepairHarness.registration(fresh, identity: h.identity)
        await h.service.register(committed)
        h.service.finishVoicePairing(hostID: RepairHarness.hostID, committed: committed)
        let binding = try #require(h.service.voiceBinding(hostID: RepairHarness.hostID))
        #expect(binding.incarnation == committed.pairingIncarnation)
        await h.start()
        #expect(h.controller.phase == .live)
        #expect(await fresh.voiceRoutes == [.start])
        #expect(await h.original.voiceRoutes.isEmpty)
        #expect(h.box.finalized.isEmpty)
    }

    /// While a pairing for the call's host is in progress (the registry may already hold the new credential),
    /// voice requests for that host are refused rather than sent with whatever credential the store now has.
    @Test func voiceHoldDuringPairingRefusesRequests() async throws {
        let h = try await RepairHarness()
        defer { h.stop() }
        await h.start()
        h.service.holdVoice(hostID: RepairHarness.hostID)
        #expect(h.service.voiceBinding(hostID: RepairHarness.hostID) == nil)
        h.controller.end()
        await settle()
        #expect(await h.original.voiceRoutes == [.start], "The DELETE is skipped while the pairing is held")
        h.service.releaseVoiceHold(hostID: RepairHarness.hostID)
        #expect(h.service.voiceBinding(hostID: RepairHarness.hostID) != nil)
        #expect(h.box.finalized.count == 1)
    }
}

// MARK: - F1: cancel after the registry committed (real registry, real transports, recorded bearers)

/// Records every voice request a real `AnnexTransport` sends, with its Authorization header. Fake tokens only.
private actor BearerRecordingIO: AnnexIO {
    struct Sent: Equatable, Sendable { let method: String; let path: String; let authorization: String? }
    private(set) var sent: [Sent] = []
    private var starts = 0
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        let path = request.url?.path ?? ""
        guard path.hasPrefix("/api/v1/mobile/voice/") else { throw URLError(.cannotConnectToHost) }
        sent.append(.init(method: request.httpMethod ?? "", path: path, authorization: request.value(forHTTPHeaderField: "Authorization")))
        switch request.httpMethod {
        case "POST":
            starts += 1
            return .init(status: 200, data: Data(#"{"sessionId":"s\#(starts)","answerSdp":"v=0 answer"}"#.utf8))
        case "PUT": return .init(status: 200, data: Data(#"{"answerSdp":"v=0 reanswer"}"#.utf8))
        default: return .init(status: 204, data: Data())
        }
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket { throw URLError(.cannotConnectToHost) }
}

enum CommitCancel: String, CaseIterable, Sendable {
    /// Invitation path: register is called from a cancelled task and abandons installation.
    case cancelledRegister
    /// Plain path: pair() throws CancellationError after the commit and never calls register.
    case noRegister
}

@Suite @MainActor struct CompanionVoiceRepairCommitCancelTests {
    /// Forces the F1 state: the registry and the per-host credential store hold the NEW pairing and bearer while the
    /// service still has the OLD transport installed (which reads the credential store at send time) and the call
    /// is live. pair()'s cancellation then finishes the pairing. Nothing for the old session may carry the new
    /// bearer; capture never reopens; the call finalizes once.
    @Test(arguments: CommitCancel.allCases)
    func cancelAfterCommitNeverSendsTheNewBearerForTheOldSession(path: CommitCancel) async throws {
        let identity = try await repairIdentities.get()[0]
        let host = try RepairHarness.host()
        let io = BearerRecordingIO()
        let credentials = MemoryAnnexCredentialStore()
        await credentials.save(try AnnexCredential(bearerToken: "old-bearer"), for: host.hostID)
        let registry = AnnexTransportRegistry(credentials: credentials, pairings: nil, pairingIO: { _, _ in io })
        let old = try await registry.restore(host: host, alias: "Studio Mac", clientIdentity: identity)

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/harness-icons/\(UUID().uuidString)")
        let service = CompanionLiveService(iconStore: CompanionIconStore(directory: root))
        defer { service.remove(hostID: host.hostID) }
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
        await controller.start(hostID: host.hostID, hostName: "Studio Mac", targetName: "Navi")
        #expect(controller.phase == .live)
        controller.handle(.transcript(speaker: .voice, text: "Before", itemID: nil, isFinal: true, sessionID: "s1"), hostID: host.hostID)
        #expect(await io.sent == [.init(method: "POST", path: "/api/v1/mobile/voice/session", authorization: "Bearer old-bearer")])

        // AppRoot pair(): hold, then the registry commits the new pairing (new credential stored, new registration).
        service.holdVoice(hostID: host.hostID)
        await credentials.save(try AnnexCredential(bearerToken: "new-bearer"), for: host.hostID)
        let committed = try await registry.restore(host: host, alias: "Studio Mac", clientIdentity: identity)
        #expect(committed.pairingIncarnation != old.pairingIncarnation)
        #expect(service.hasRegistration(old) && !service.hasRegistration(committed), "F1 state: service still holds the old transport")
        #expect(controller.phase == .live, "Precondition: nothing has ended the call yet")

        switch path {
        case .cancelledRegister:
            let registering = Task { @MainActor in await service.register(committed) }
            registering.cancel()
            await registering.value
            #expect(service.hasRegistration(old) && !service.hasRegistration(committed), "The cancelled registration is abandoned")
            // Register's own ordering ends the call, before pair() finishes.
            #expect(controller.phase == .ended(.stoppedOnPhone))
        case .noRegister:
            break
        }
        service.finishVoicePairing(hostID: host.hostID, committed: committed)

        #expect(controller.phase == .ended(.stoppedOnPhone))
        #expect(controller.lines.isEmpty)
        #expect(box.finalized == 1)
        #expect(!audio.active && !pathMonitor.running)
        #expect(box.peers.count == 1 && box.peers.allSatisfy { $0.closed && !$0.microphoneEnabled })

        // Everything that could still act for the old session: the person's End, late peer/path callbacks, the
        // broker's hang-up/re-offer/resume and a direct service send with the session's binding.
        controller.end()
        box.peers.first?.drop(); pathMonitor.change()
        await broker.hangUp(hostID: host.hostID, sessionID: "s1")
        _ = try? await broker.reoffer(hostID: host.hostID, sessionID: "s1", offerSDP: "v=0 late")
        _ = try? await broker.start(hostID: host.hostID, .init(offerSDP: "v=0 late", clientSessionID: "late", disclosureVersion: 1, resumeOf: "s1"))
        for _ in 0..<40 { await Task.yield() }

        let sent = await io.sent
        #expect(!sent.contains { $0.authorization == "Bearer new-bearer" }, "Zero requests carry the new bearer for the old session")
        #expect(sent.count == 1, "Nothing after the commit for the old session: \(sent)")
        #expect(box.finalized == 1)
        #expect(box.peers.count == 1 && !audio.active, "Capture never reopens")
        #expect(controller.phase == .idle, "End on an ended call only closes it")
    }
}
