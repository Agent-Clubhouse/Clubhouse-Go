import AnnexTestSupport
import Foundation
import Security
import XCTest
import SwiftUI
import Testing
@testable import ClubhouseGo
@testable import ClubhouseTransport

private actor NetworkServiceTransport: AnnexTransporting {
    private var continuation: AsyncThrowingStream<AnnexTransportEvent, Error>.Continuation?
    var offersNetwork: Bool
    private(set) var networkReads = 0
    private(set) var helperPermissionResponses: [String] = []
    private(set) var managedHookRequests: [String] = []
    func managedHooks(projectID: String, agentID: String, body: Data) -> AnnexHTTPResponse {
        managedHookRequests.append("\(projectID)|\(agentID)|\(String(decoding: body, as: UTF8.self))")
        return .init(status: 200, data: Data("reply".utf8))
    }
    let network: AnnexNetworkSnapshot
    init(offersNetwork: Bool, network: AnnexNetworkSnapshot) { self.offersNetwork = offersNetwork; self.network = network }
    func events() -> AsyncThrowingStream<AnnexTransportEvent, Error> {
        let pair = AsyncThrowingStream<AnnexTransportEvent, Error>.makeStream()
        continuation = pair.continuation
        return pair.stream
    }
    func connect() { continuation?.yield(.connection(.connected)) }
    func disconnect() { continuation?.yield(.connection(.disconnected)) }
    func emit(_ event: AnnexTransportEvent) { continuation?.yield(event) }
    func read(_ route: AnnexReadRoute) throws -> AnnexJSON {
        switch route {
        case .capabilities:
            var value: [String: AnnexJSON] = ["version": .integer(1), "epoch": .string("e"), "controlAuth": .string("mtls-pinned-client"), "client": .object(["version": .string("0.43.0")]),
                "controlAvailable": .bool(true), "commands": .array([]), "idempotency": .object(["scope": .string("peer-and-epoch"), "maxEntries": .integer(1), "ttlMs": .integer(1)])]
            if offersNetwork { value["network"] = .object(["version": .integer(1), "path": .string("/api/v1/mobile/network"), "membersPath": .string("/api/v1/mobile/network/members"), "event": .string("network:changed"), "pairField": .string("network")]) }
            return .object(value)
        case .network:
            networkReads += 1
            return try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(network))
        default: return .object(["projects": .array([])])
        }
    }
    func respondToHelperPermission(agentID: String, requestID: String, allow: Bool) {
        helperPermissionResponses.append("\(agentID)|\(requestID)|\(allow)")
    }
    func execute(_ command: AnnexCommand) throws -> AnnexCommandReceipt { throw AnnexTransportError.disconnected }
}

/// One agent whose chat is live, or saved from a session that has ended.
private actor ChatControlsTransport: AnnexTransporting {
    private var live = true
    func endSession() { live = false }
    func events() -> AsyncThrowingStream<AnnexTransportEvent, Error> { .init { $0.yield(.connection(.connected)) } }
    func connect() {}
    func disconnect() {}
    func read(_ route: AnnexReadRoute) throws -> AnnexJSON {
        let json = switch route {
        case .capabilities: #"{"version":1,"epoch":"e","controlAuth":"mtls-pinned-client","client":{"version":"0.43.0"},"controlAvailable":true,"commands":["chat.send","agent.start"],"idempotency":{"scope":"peer","maxEntries":1,"ttlMs":1}}"#
        case .projects: #"[{"id":"p","name":"Project"}]"#
        case .agents: #"[{"id":"a","name":"Agent","kind":"durable","status":"running"}]"#
        case .chat: #"{"agentId":"a","sessionId":"s","lastSeq":0,"events":[],"readOnly":\#(!live),"canStart":\#(!live),"capabilities":{"slashCommands":true},"chatControls":{"model":"opus"},"slashCommands":[{"name":"review"}]}"#
        default: throw AnnexTransportError.unsupportedCapability("ChatControlsTransport")
        }
        return try JSONDecoder().decode(AnnexJSON.self, from: Data(json.utf8))
    }
    func execute(_ command: AnnexCommand) throws -> AnnexCommandReceipt { throw AnnexTransportError.disconnected }
}

@MainActor @Suite(.serialized) struct CompanionNetworkTests {
    private func view() -> AnnexNetworkSnapshot { .init(version: 1, joined: true, members: [], removals: []) }
    private func registration(_ transport: any AnnexTransporting) throws -> AnnexTransportRegistry.Registration {
        .init(host: try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 7432),
                                        verifiedHostID: "aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa",
                                        verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32))), alias: "Studio", transport: transport)
    }
    @Test func authenticatedNetworkEventAndEveryReconnectReadReachMembership() async throws {
        let service = CompanionLiveService()
        let transport = NetworkServiceTransport(offersNetwork: true, network: view())
        var snapshots: [AnnexNetworkSnapshot] = []
        service.onNetwork = { _, snapshot in snapshots.append(snapshot) }
        try await service.register(registration(transport))
        #expect(await eventually { snapshots.count == 1 })
        let payload = try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(view()))
        await transport.emit(.message(.init(type: "network:changed", payload: payload)))
        #expect(await eventually { snapshots.count == 2 })
        await transport.emit(.connection(.reconnecting(attempt: 1, delaySeconds: 1)))
        await transport.emit(.connection(.connected))
        #expect(await eventually { snapshots.count == 3 })
        #expect(await transport.networkReads == 2)
        await service.suspend()
    }
    @Test func noCapabilityNeverReadsNetworkAndOfflineUsesExistingHostState() async throws {
        let service = CompanionLiveService()
        let transport = NetworkServiceTransport(offersNetwork: false, network: view())
        let store = CompanionStore(service: service)
        store.start()
        try await service.register(registration(transport))
        #expect(await eventually { store.hosts.first?.connection == .connected })
        #expect(await transport.networkReads == 0)
        await transport.emit(.connection(.disconnected))
        #expect(await eventually { store.hosts.first?.connection == .offline })
        #expect(store.hosts.first?.connection.canOperate == false)
        await service.suspend()
        store.stop()
    }
    @Test func onlyALiveChatOffersTheSlashMenuAndModelControls() async throws {
        let service = CompanionLiveService()
        let transport = ChatControlsTransport()
        let store = CompanionStore(service: service)
        store.start()
        let host = try registration(transport)
        await service.register(host)
        let target = CompanionTarget(hostID: host.host.hostID, projectID: "p", agentID: "a")
        #expect(await eventually { store.agent(for: target) != nil })
        _ = try await service.history(for: target)
        #expect(await eventually { store.agent(for: target)?.slashCommands?.map(\.name) == ["review"] })
        #expect(store.agent(for: target)?.chatControls?.model == "opus")
        await transport.endSession()
        _ = try await service.history(for: target)
        #expect(await eventually { store.agent(for: target)?.slashCommands == nil })
        #expect(store.agent(for: target)?.chatControls == nil)
        #expect(store.agent(for: target)?.capabilities.contains(.wake) == true, "The saved chat still loaded")
        await service.suspend()
        store.stop()
    }
    @Test func onlyExplicitNetworkRevocationTriggersTheRemovalCallback() async throws {
        let service = CompanionLiveService()
        let transport = NetworkServiceTransport(offersNetwork: false, network: view())
        var refused: [String] = []
        service.onNetworkRefusal = { refused.append($0) }
        let host = try registration(transport)
        await service.register(host)
        await transport.emit(.connection(.failed(.unauthorized)))
        await transport.emit(.connection(.failed(.rejected(status: 401, code: "peer_not_paired"))))
        #expect(await eventually { refused == [host.host.hostID] })
        await service.suspend()
    }
}

private actor NetworkRuntimeSocket: AnnexWebSocket {
    private let showsDispatcher: Bool
    private var first = true
    private var closed = false
    private var pending: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    init(showsDispatcher: Bool = false) { self.showsDispatcher = showsDispatcher }
    func receive() async throws -> Data {
        if closed { throw AnnexTransportError.disconnected }
        if first {
            first = false
            if showsDispatcher {
                return Data(#"{"type":"snapshot","lastSeq":0,"payload":{"projects":[],"agents":{},"quickAgents":{},"lastSeq":0,"dispatcher":{"enabled":true,"flagOn":true,"projectId":"__dispatcher__","agent":{"id":"dispatcher","name":"Recovered Navi","kind":"durable","status":"running","projectId":"__dispatcher__","isDispatcher":true}}}}"#.utf8)
            }
            return Data(#"{"type":"snapshot","lastSeq":0,"payload":{"projects":[],"agents":{},"quickAgents":{},"lastSeq":0}}"#.utf8)
        }
        if !pending.isEmpty { return pending.removeFirst() }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }
    func push(_ value: AnnexNetworkSnapshot) throws {
        let payload = try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(value))
        let data = try JSONEncoder().encode(AnnexEnvelope(type: "network:changed", payload: payload))
        if let waiter { self.waiter = nil; waiter.resume(returning: data) }
        else { pending.append(data) }
    }
    func send(_ data: Data) {}
    func ping() {}
    func close() { closed = true; waiter?.resume(throwing: AnnexTransportError.disconnected); waiter = nil }
}

private actor NetworkRuntimeIO: AnnexIO {
    let desktop: AnnexClientIdentity
    let hostID: String
    let showsDispatcher: Bool
    /// Each pairing gets its own fixture bearer ("fixture-1", "fixture-2", ...) so tests can tell pairings apart.
    let distinctPairingTokens: Bool
    var view: AnnexNetworkSnapshot
    private(set) var identityReads = 0
    private(set) var pairRequests = 0
    /// Voice broker requests with the bearer they carried (fixture tokens only).
    struct VoiceRequest: Equatable, Sendable { let method: String; let path: String; let authorization: String? }
    private(set) var voiceRequests: [VoiceRequest] = []
    private var socket: NetworkRuntimeSocket?
    init(desktop: AnnexClientIdentity, view: AnnexNetworkSnapshot, showsDispatcher: Bool = false, distinctPairingTokens: Bool = false) throws {
        self.desktop = desktop
        self.hostID = try desktop.fingerprint
        self.view = view
        self.showsDispatcher = showsDispatcher
        self.distinctPairingTokens = distinctPairingTokens
    }
    private func localized(_ view: AnnexNetworkSnapshot) -> AnnexNetworkSnapshot {
        let members = view.members.map { member in
            AnnexNetworkMember(fingerprint: member.fingerprint, publicKey: member.publicKey, name: member.name,
                               icon: member.icon, color: member.color, kind: member.kind, hosts: member.hosts,
                               port: member.port, certFingerprint: member.certFingerprint, certPem: member.certPem,
                               online: member.online, isSelf: member.fingerprint == hostID,
                               joinedAt: member.joinedAt, pairingId: member.pairingId)
        }
        return .init(version: view.version, joined: view.joined, members: members, removals: view.removals)
    }
    func change(_ view: AnnexNetworkSnapshot) async throws { self.view = view; try await socket?.push(localized(view)) }
    /// Introduction requests (client certificate only, no bearer) wait until released, like a computer asleep.
    private var holdsIntroductions = false
    private var heldIntroductions: [CheckedContinuation<Void, Never>] = []
    private(set) var introductionRequests = 0
    func holdIntroductions() { holdsIntroductions = true }
    func releaseIntroductions() {
        holdsIntroductions = false
        for held in heldIntroductions { held.resume() }
        heldIntroductions.removeAll()
    }
    func perform(_ request: URLRequest) async throws -> AnnexHTTPResponse {
        let path = request.url?.path ?? ""
        if path.contains("/mobile/network"), request.value(forHTTPHeaderField: "Authorization") == nil {
            introductionRequests += 1
            if holdsIntroductions { await withCheckedContinuation { heldIntroductions.append($0) } }
        }
        let value: AnnexJSON
        if path.hasPrefix("/api/v1/mobile/voice/") {
            voiceRequests.append(.init(method: request.httpMethod ?? "", path: path, authorization: request.value(forHTTPHeaderField: "Authorization")))
            switch request.httpMethod {
            case "POST": return .init(status: 200, data: Data(#"{"sessionId":"native-s\#(voiceRequests.count)","answerSdp":"v=0 answer"}"#.utf8))
            case "PUT": return .init(status: 200, data: Data(#"{"answerSdp":"v=0 reanswer"}"#.utf8))
            default: return .init(status: 204, data: Data())
            }
        }
        if path == "/pair" {
            pairRequests += 1
            value = .object(["token": .string(distinctPairingTokens ? "fixture-\(pairRequests)" : "fixture-only"), "publicKey": .string(desktop.pairingIdentity.publicKeyBase64), "fingerprint": .string(try desktop.fingerprint),
                "alias": .string("Studio"), "tlsCertificateFingerprint": .string(desktop.certificateFingerprint), "mobileProtocolVersion": .integer(1),
                "pairingMode": .string("persistent"), "network": .integer(1),
                "pairing": .object(["id": .string("phone"), "joinedAt": .string("2026-11-08T10:00:00.000Z")]),
                "serverPairing": .object(["id": .string("desktop"), "joinedAt": .string("2026-11-08T10:00:00.000Z")])])
        } else if path == "/api/v1/identity" {
            identityReads += 1
            value = .object(["publicKey": .string(desktop.pairingIdentity.publicKeyBase64), "fingerprint": .string(try desktop.fingerprint)])
        } else if path.hasSuffix("/capabilities") {
            let base = try JSONDecoder().decode(AnnexJSON.self, from: Data(#"{"version":1,"epoch":"e","controlAuth":"mtls-pinned-client","client":{"version":"0.43.0"},"controlAvailable":true,"commands":[],"idempotency":{"scope":"peer-and-epoch","maxEntries":1,"ttlMs":1},"network":{"version":1,"path":"/api/v1/mobile/network","membersPath":"/api/v1/mobile/network/members","event":"network:changed","pairField":"network"}}"#.utf8))
            if showsDispatcher, case .object(var fields) = base {
                fields["dispatcher"] = .object(["version": .integer(1), "enabled": .bool(true), "flagOn": .bool(true),
                    "projectId": .string("__dispatcher__"), "snapshotField": .string("dispatcher")])
                value = .object(fields)
            } else { value = base }
        } else if path.hasSuffix("/network/members") {
            value = .object(["added": .array([]), "skipped": .array([])])
        } else if path.hasSuffix("/network") {
            value = try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(localized(view)))
        } else { value = .object(["projects": .array([])]) }
        return .init(status: 200, data: try JSONEncoder().encode(value))
    }
    func openWebSocket(_ request: URLRequest) -> any AnnexWebSocket {
        let socket = NetworkRuntimeSocket(showsDispatcher: showsDispatcher); self.socket = socket; return socket
    }
}

extension CompanionNetworkTests {
    /// #1348: the runtime's own wiring, with the newly paired computer never answering its introduction.
    @Test func anUnansweredIntroductionHoldsNeitherConnectedNorLaterEvents() async throws {
        let identities = try (0..<3).map { _ in try AnnexClientIdentity.ephemeral() }
        let members = try identities.map { identity in
            AnnexNetworkMember(fingerprint: try identity.fingerprint, publicKey: identity.pairingIdentity.publicKeyBase64, name: "Desktop", icon: "computer", color: "indigo", kind: "desktop", hosts: ["127.0.0.1"], port: 7432,
                               certFingerprint: identity.certificateFingerprint, certPem: "-----BEGIN CERTIFICATE-----\n" + identity.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
                               online: true, isSelf: false, joinedAt: "2026-11-08T10:00:00.000Z", pairingId: "desktop")
        }
        let ios = try zip(identities, members).map { try NetworkRuntimeIO(desktop: $0, view: .init(version: 1, joined: true, members: [$1], removals: [])) }
        let byHost = Dictionary(uniqueKeysWithValues: zip(members.map(\.fingerprint), ios))
        let awake = members[0], sleeping = members[1], third = members[2]
        let pairings = MemoryAnnexPairingStore()
        let registry = AnnexTransportRegistry(credentials: MemoryAnnexCredentialStore(), pairings: pairings, pairingIO: { host, _ in byHost[host.hostID]! })
        let runtime = CompanionRuntime(registry: registry, persistsDrafts: false)
        await runtime.start()
        try await runtime.pair(host: awake.trustedHost(), pin: "123456", name: "Studio", remember: true)
        #expect(await eventually { runtime.store.hosts.first { $0.id == awake.fingerprint }?.connection == .connected })
        await ios[1].holdIntroductions()
        try await runtime.pair(host: sleeping.trustedHost(), pin: "123456", name: "Laptop", remember: true)
        // The awake computer reports, which starts the introduction, and then reports a third computer.
        try await ios[0].change(.init(version: 1, joined: true, members: [awake], removals: []))
        #expect(await eventually { await ios[1].introductionRequests == 1 })
        try await ios[0].change(.init(version: 1, joined: true, members: [awake, third], removals: []))
        #expect(await eventually { runtime.store.hosts.first { $0.id == third.fingerprint }?.connection == .connected })
        #expect(runtime.store.hosts.first { $0.id == awake.fingerprint }?.connection == .connected)
        #expect(await pairings.loadAll().first { $0.host.hostID == sleeping.fingerprint }?.network?.needsIntroduction == true)
        await ios[1].releaseIntroductions()
        #expect(await eventually { await pairings.loadAll().first { $0.host.hostID == sleeping.fingerprint }?.network?.needsIntroduction == false })
        await runtime.service.suspend()
        runtime.store.stop()
        await registry.disconnectAll()
    }

    @Test func qa341RuntimeKeepsALaterPairingAndRebindsAReplacementTransport() async throws {
        let a = try AnnexClientIdentity.ephemeral(), b = try AnnexClientIdentity.ephemeral()
        func member(_ identity: AnnexClientIdentity, isSelf: Bool) throws -> AnnexNetworkMember {
            .init(fingerprint: try identity.fingerprint, publicKey: identity.pairingIdentity.publicKeyBase64, name: "Desktop", icon: "computer", color: "indigo", kind: "desktop", hosts: ["127.0.0.1"], port: 7432,
                  certFingerprint: identity.certificateFingerprint, certPem: "-----BEGIN CERTIFICATE-----\n" + identity.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
                  online: true, isSelf: isSelf, joinedAt: "2026-11-08T10:00:00.000Z", pairingId: "desktop")
        }
        let memberA = try member(a, isSelf: true), memberB = try member(b, isSelf: false)
        let initial = AnnexNetworkSnapshot(version: 1, joined: true, members: [memberA, memberB], removals: [])
        let ioA = try NetworkRuntimeIO(desktop: a, view: initial), ioB = try NetworkRuntimeIO(desktop: b, view: initial)
        let pairings = MemoryAnnexPairingStore()
        let registry = AnnexTransportRegistry(credentials: MemoryAnnexCredentialStore(), pairings: pairings, pairingIO: { host, _ in host.hostID == memberA.fingerprint ? ioA : ioB })
        let runtime = CompanionRuntime(registry: registry, persistsDrafts: false)
        await runtime.start()
        try await runtime.pair(host: memberA.trustedHost(), pin: "123456", name: "Studio", remember: true)
        #expect(await eventually { runtime.store.hosts.count == 2 && runtime.store.hosts.allSatisfy { $0.connection == .connected } })
        let repaired = memberB.keepingPairing(id: "new-desktop", joinedAt: "2026-11-08T10:01:00.000Z")
        let removal = AnnexNetworkRemoval(fingerprint: memberB.fingerprint, removedAt: "2026-11-08T12:00:00.000Z", pairingId: "desktop", joinedAt: memberB.joinedAt)
        try await ioA.change(.init(version: 1, joined: true, members: [memberA, repaired], removals: [removal]))
        #expect(await eventually { await pairings.loadAll().first { $0.host.hostID == memberB.fingerprint }?.network?.member?.pairingId == "new-desktop" })
        #expect(await eventually { runtime.store.hosts.first { $0.id == memberB.fingerprint }?.connection == .connected })
        // Re-pairing can replace a transport without changing its host ID. A
        // subsequent membership refresh must bind and connect that replacement.
        let readsBefore = await ioB.identityReads
        let replacement = try await registry.pair(host: memberB.trustedHost(), pin: "123456", alias: "Phone", persistence: .persistent)
        #expect(!runtime.service.hasRegistration(replacement))
        try await ioA.change(.init(version: 1, joined: true, members: [memberA, repaired], removals: [removal]))
        #expect(await eventually {
            guard let current = await registry.all().first(where: { $0.host.hostID == replacement.host.hostID }) else { return false }
            // Pair returns a value snapshot. Membership reconciliation may update its authenticated
            // scope without changing this replacement transport's identity.
            return current.transportID == replacement.transportID && runtime.service.hasRegistration(current)
        })
        #expect(await eventually { await ioB.identityReads > readsBefore })
        // Also replace the sender from inside its own event callback. Rebinding
        // cancels that callback's task, but must still connect the new transport.
        let receiveNetwork = runtime.service.onNetwork
        let sourceReadsBefore = await ioA.identityReads
        var replaceSource = true
        runtime.service.onNetwork = { hostID, view in
            if hostID == memberA.fingerprint && replaceSource {
                replaceSource = false
                do { try await registry.pair(host: memberA.trustedHost(), pin: "123456", alias: "Phone", persistence: .persistent) }
                catch { Issue.record(error) }
            }
            await receiveNetwork?(hostID, view)
        }
        try await ioA.change(.init(version: 1, joined: true, members: [memberA, repaired], removals: [removal]))
        #expect(await eventually { await ioA.identityReads > sourceReadsBefore })
        #expect(await eventually {
            let saved = await pairings.loadAll()
            return saved.count == 2 && saved.allSatisfy { $0.network?.needsIntroduction == false }
        }, "Replacement membership exchanges must complete; malformed acknowledgements leave reconciliation pending")
        await runtime.service.suspend()
        runtime.store.stop()
        await registry.disconnectAll()
    }

    /// #1238: Caller 2 arriving while Caller 1 is suspended after reading a stale `registry.all()`
    /// list must force a fresh pass and wait until that pass installs the replacement registration.
    @Test func concurrentSyncNetworkRegistrationsNeverDropsUpdateAfterStaleRead() async throws {
        let a = try AnnexClientIdentity.ephemeral()
        let memberA = AnnexNetworkMember(fingerprint: try a.fingerprint, publicKey: a.pairingIdentity.publicKeyBase64, name: "Studio", icon: "computer", color: "indigo", kind: "desktop", hosts: ["127.0.0.1"], port: 7432,
                                         certFingerprint: a.certificateFingerprint, certPem: "-----BEGIN CERTIFICATE-----\n" + a.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
                                         online: true, isSelf: true, joinedAt: "2026-11-08T10:00:00.000Z", pairingId: "desktop")
        let ioA = try NetworkRuntimeIO(desktop: a, view: .init(version: 1, joined: true, members: [memberA], removals: []))
        let registry = AnnexTransportRegistry(credentials: MemoryAnnexCredentialStore(), pairings: MemoryAnnexPairingStore(), pairingIO: { _, _ in ioA })
        let runtime = CompanionRuntime(registry: registry, persistsDrafts: false)
        await runtime.start()
        let deliveries = NetworkDeliveries(runtime.service)
        try await runtime.pair(host: memberA.trustedHost(), pin: "123456", name: "Studio", remember: true)
        #expect(await eventually { runtime.store.hosts.count == 1 && runtime.store.hosts.allSatisfy { $0.connection == .connected } })
        #expect(await eventually { deliveries.areSettled(for: [memberA.fingerprint]) })

        let gate = SyncReadGate()
        let sync1 = Task { @MainActor in
            await runtime.syncNetworkRegistrations(afterRead: { await gate.recordReadAndPauseFirst() })
        }
        await gate.waitUntilPaused()

        // Registry advances while Caller 1 still holds the stale pre-update list.
        let replacement = try await registry.pair(host: memberA.trustedHost(), pin: "123456", alias: "Phone", persistence: .persistent)
        #expect(!runtime.service.hasRegistration(replacement))

        // On MainActor, yielding + finishing `sync2Entered` and entering `syncNetworkRegistrations()` runs
        // atomically up to `await task.value`, guaranteeing Caller 2 coalesces before Caller 1 resumes.
        let (sync2Entered, signalSync2Entered) = AsyncStream<Void>.makeStream()
        let sync2 = Task { @MainActor in
            signalSync2Entered.yield()
            signalSync2Entered.finish()
            await runtime.syncNetworkRegistrations()
        }
        for await _ in sync2Entered {}
        gate.release()
        await sync2.value
        // Must already be installed when Caller 2 returns (no polling).
        let current = try #require(await registry.all().first(where: { $0.host.hostID == memberA.fingerprint }))
        #expect(current.transportID == replacement.transportID)
        #expect(runtime.service.hasRegistration(current))
        await sync1.value
        #expect(gate.readCount >= 2)

        await runtime.service.suspend()
        runtime.store.stop()
        await registry.disconnectAll()
    }

    /// #1238: cancelling the caller that started the shared sync must not drop a concurrent waiter's
    /// update, and a host held in `isPairing` must let the sync loop terminate cleanly.
    @Test func cancellingFirstSyncCallerKeepsWaiterSyncAliveAndPairingHoldTerminates() async throws {
        let a = try AnnexClientIdentity.ephemeral()
        let memberA = AnnexNetworkMember(fingerprint: try a.fingerprint, publicKey: a.pairingIdentity.publicKeyBase64, name: "Studio", icon: "computer", color: "indigo", kind: "desktop", hosts: ["127.0.0.1"], port: 7432,
                                         certFingerprint: a.certificateFingerprint, certPem: "-----BEGIN CERTIFICATE-----\n" + a.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
                                         online: true, isSelf: true, joinedAt: "2026-11-08T10:00:00.000Z", pairingId: "desktop")
        let ioA = try NetworkRuntimeIO(desktop: a, view: .init(version: 1, joined: true, members: [memberA], removals: []))
        let registry = AnnexTransportRegistry(credentials: MemoryAnnexCredentialStore(), pairings: MemoryAnnexPairingStore(), pairingIO: { _, _ in ioA })
        let runtime = CompanionRuntime(registry: registry, persistsDrafts: false)
        await runtime.start()
        let deliveries = NetworkDeliveries(runtime.service)
        try await runtime.pair(host: memberA.trustedHost(), pin: "123456", name: "Studio", remember: true)
        #expect(await eventually { runtime.store.hosts.count == 1 && runtime.store.hosts.allSatisfy { $0.connection == .connected } })
        #expect(await eventually { deliveries.areSettled(for: [memberA.fingerprint]) })

        let gate = SyncReadGate()
        let sync1 = Task { @MainActor in
            await runtime.syncNetworkRegistrations(afterRead: { await gate.recordReadAndPauseFirst() })
        }
        await gate.waitUntilPaused()

        let replacement = try await registry.pair(host: memberA.trustedHost(), pin: "123456", alias: "Phone", persistence: .persistent)
        #expect(!runtime.service.hasRegistration(replacement))
        let (sync2Entered, signalSync2Entered) = AsyncStream<Void>.makeStream()
        let sync2 = Task { @MainActor in
            signalSync2Entered.yield()
            signalSync2Entered.finish()
            await runtime.syncNetworkRegistrations()
        }
        for await _ in sync2Entered {}

        sync1.cancel()
        gate.release()
        await sync2.value
        let current = try #require(await registry.all().first(where: { $0.host.hostID == memberA.fingerprint }))
        #expect(current.transportID == replacement.transportID)
        #expect(runtime.service.hasRegistration(current))
        await sync1.value

        // A host held in `isPairing` is skipped: the loop exits cleanly instead of spinning,
        // and a later sync after releasing the hold installs the replacement.
        runtime.service.beginPairing(hostID: memberA.fingerprint)
        let heldReplacement = try await registry.pair(host: memberA.trustedHost(), pin: "123456", alias: "Phone", persistence: .persistent)
        await runtime.syncNetworkRegistrations()
        #expect(!runtime.service.hasRegistration(heldReplacement))
        #expect(runtime.service.finishPairing(hostID: memberA.fingerprint, committed: nil))
        await runtime.syncNetworkRegistrations()
        let afterHold = try #require(await registry.all().first(where: { $0.host.hostID == memberA.fingerprint }))
        #expect(afterHold.transportID == heldReplacement.transportID)
        #expect(runtime.service.hasRegistration(afterHold))

        await runtime.service.suspend()
        runtime.store.stop()
        await registry.disconnectAll()
    }

    @Test func runtimeConnectsLearnedMembersAndRemovesThemWithoutAnotherPairing() async throws {
        let a = try AnnexClientIdentity.ephemeral()
        let b = try AnnexClientIdentity.ephemeral()
        func member(_ identity: AnnexClientIdentity, self isSelf: Bool) throws -> AnnexNetworkMember {
            .init(fingerprint: try identity.fingerprint, publicKey: identity.pairingIdentity.publicKeyBase64, name: isSelf ? "Studio" : "Travel", icon: "computer", color: "indigo", kind: "desktop", hosts: ["127.0.0.1"], port: 7432,
                  certFingerprint: identity.certificateFingerprint, certPem: "-----BEGIN CERTIFICATE-----\n" + identity.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
                  online: isSelf, isSelf: isSelf, joinedAt: "2026-11-08T10:00:00.000Z", pairingId: "desktop")
        }
        let memberA = try member(a, self: true), memberB = try member(b, self: false)
        let initial = AnnexNetworkSnapshot(version: 1, joined: true, members: [memberA, memberB], removals: [])
        let ioA = try NetworkRuntimeIO(desktop: a, view: initial)
        let ioB = try NetworkRuntimeIO(desktop: b, view: initial)
        let registry = AnnexTransportRegistry(credentials: MemoryAnnexCredentialStore(), pairings: MemoryAnnexPairingStore(), pairingIO: { host, _ in host.hostID == memberA.fingerprint ? ioA : ioB })
        let runtime = CompanionRuntime(registry: registry, persistsDrafts: false)
        await runtime.start()
        try await runtime.pair(host: memberA.trustedHost(), pin: "123456", name: "Studio", remember: true)
        #expect(await eventually { runtime.store.hosts.count == 2 && runtime.store.hosts.allSatisfy { $0.connection == .connected } })
        #expect(await ioB.identityReads > 0)
        #expect(await ioB.pairRequests == 0)
        let removed = AnnexNetworkSnapshot(version: 1, joined: true, members: [memberA], removals: [
            .init(fingerprint: memberB.fingerprint, removedAt: "2026-11-08T12:00:00.000Z", pairingId: "desktop", joinedAt: memberB.joinedAt)
        ])
        try await ioA.change(removed)
        #expect(await eventually { runtime.store.hosts.map(\.id) == [memberA.fingerprint] })
        #expect(await registry.transport(for: memberB.fingerprint) == nil)
        // A stale view from A cannot resurrect B on its next reconnect.
        try await ioA.change(initial)
        await runtime.service.reconnect(hostID: memberA.fingerprint)
        #expect(await eventually { runtime.store.hosts.first?.connection == .connected })
        #expect(runtime.store.hosts.map(\.id) == [memberA.fingerprint])
        await runtime.service.suspend()
        runtime.store.stop()
        await registry.disconnectAll()
    }

    /// #1053 Option A regression: a locked Keychain during background network sync produces no alert,
    /// coalesces per host/incarnation without losing revocations, and re-applies once on unlock.
    @Test func lockedBackgroundNetworkSyncDefersWithoutAlertAndAppliesRevocationOnUnlock() async throws {
        let a = try AnnexClientIdentity.ephemeral(), b = try AnnexClientIdentity.ephemeral()
        func member(_ identity: AnnexClientIdentity, isSelf: Bool) throws -> AnnexNetworkMember {
            .init(fingerprint: try identity.fingerprint, publicKey: identity.pairingIdentity.publicKeyBase64, name: isSelf ? "Studio" : "Travel", icon: "computer", color: "indigo", kind: "desktop", hosts: ["127.0.0.1"], port: 7432,
                  certFingerprint: identity.certificateFingerprint, certPem: "-----BEGIN CERTIFICATE-----\n" + identity.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
                  online: isSelf, isSelf: isSelf, joinedAt: "2026-11-08T10:00:00.000Z", pairingId: "desktop")
        }
        let memberA = try member(a, isSelf: true), memberB = try member(b, isSelf: false)
        let initial = AnnexNetworkSnapshot(version: 1, joined: true, members: [memberA, memberB], removals: [])
        let ioA = try NetworkRuntimeIO(desktop: a, view: initial), ioB = try NetworkRuntimeIO(desktop: b, view: initial)
        let pairings = LockablePairingStore()
        let notifications = NotificationCenter()
        var protectedDataAvailable = true
        let registry = AnnexTransportRegistry(credentials: MemoryAnnexCredentialStore(), pairings: pairings, pairingIO: { host, _ in host.hostID == memberA.fingerprint ? ioA : ioB })
        let runtime = CompanionRuntime(registry: registry, persistsDrafts: false, terminationNotifications: notifications,
                                       isProtectedDataAvailable: { protectedDataAvailable }, graceDuration: .zero)
        await runtime.start()
        try await runtime.pair(host: memberA.trustedHost(), pin: "123456", name: "Studio", remember: true)
        #expect(await eventually { runtime.store.hosts.count == 2 && runtime.store.hosts.allSatisfy { $0.connection == .connected } })
        #expect(runtime.restoreError == nil)
        #expect(runtime.networkError == nil)

        // Simulate screen sleep / locked Keychain while a call keeps the connection alive.
        protectedDataAvailable = false
        await pairings.setFault(errSecInteractionNotAllowed)
        let removed = AnnexNetworkSnapshot(version: 1, joined: true, members: [memberA], removals: [
            .init(fingerprint: memberB.fingerprint, removedAt: "2026-11-08T12:00:00.000Z", pairingId: "desktop", joinedAt: memberB.joinedAt)
        ])
        try await ioA.change(removed)
        #expect(await eventually { await registry.hasDeferredNetworkSync() })
        #expect(runtime.restoreError == nil)
        #expect(runtime.networkError == nil)
        // Option A boundary: persist-before-delete keeps B registered until unlock.
        #expect(await registry.transport(for: memberB.fingerprint) != nil)

        // A second snapshot while still locked (without repeating B's removal) coalesces without losing B's revocation.
        try await ioA.change(initial)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(runtime.restoreError == nil)
        #expect(runtime.networkError == nil)
        #expect(await registry.hasDeferredNetworkSync())

        // Device unlocks: protectedDataDidBecomeAvailable re-applies once without needing another snapshot.
        await pairings.setFault(nil)
        protectedDataAvailable = true
        notifications.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        #expect(await eventually { runtime.store.hosts.map(\.id) == [memberA.fingerprint] })
        #expect(await registry.transport(for: memberB.fingerprint) == nil)
        #expect(await !registry.hasDeferredNetworkSync())
        #expect(runtime.restoreError == nil)
        #expect(runtime.networkError == nil)

        // Foreground after unlock is a clean no-op with no alert.
        runtime.enterForeground()
        try? await Task.sleep(for: .milliseconds(150))
        #expect(runtime.restoreError == nil)
        #expect(runtime.networkError == nil)

        await runtime.service.suspend()
        runtime.store.stop()
        await registry.disconnectAll()
    }

    /// Real, unlocked, and persistent re-apply failures surface in `networkError` (never launch `restoreError`).
    /// Like any visible alert, the network alert fences `externalLaunchRestorationReady` until it is acknowledged (#1154).
    @Test func unlockedAndPersistentNetworkSyncFailuresSurfaceInNetworkErrorOnly() async throws {
        let a = try AnnexClientIdentity.ephemeral(), b = try AnnexClientIdentity.ephemeral()
        func member(_ identity: AnnexClientIdentity, isSelf: Bool, name: String? = nil) throws -> AnnexNetworkMember {
            .init(fingerprint: try identity.fingerprint, publicKey: identity.pairingIdentity.publicKeyBase64, name: name ?? (isSelf ? "Studio" : "Travel"), icon: "computer", color: "indigo", kind: "desktop", hosts: ["127.0.0.1"], port: 7432,
                  certFingerprint: identity.certificateFingerprint, certPem: "-----BEGIN CERTIFICATE-----\n" + identity.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
                  online: isSelf, isSelf: isSelf, joinedAt: "2026-11-08T10:00:00.000Z", pairingId: "desktop")
        }
        let memberA = try member(a, isSelf: true), memberB = try member(b, isSelf: false)
        let initial = AnnexNetworkSnapshot(version: 1, joined: true, members: [memberA, memberB], removals: [])
        /// A view that is not saved yet: an unchanged one needs no Keychain access, so it cannot fail (#1350).
        func renamed(_ name: String) throws -> AnnexNetworkSnapshot {
            .init(version: 1, joined: true, members: [memberA, try member(b, isSelf: false, name: name)], removals: [])
        }
        let ioA = try NetworkRuntimeIO(desktop: a, view: initial), ioB = try NetworkRuntimeIO(desktop: b, view: initial)
        let pairings = LockablePairingStore()
        let notifications = NotificationCenter()
        var protectedDataAvailable = true
        let registry = AnnexTransportRegistry(credentials: MemoryAnnexCredentialStore(), pairings: pairings, pairingIO: { host, _ in host.hostID == memberA.fingerprint ? ioA : ioB })
        let runtime = CompanionRuntime(registry: registry, persistsDrafts: false, terminationNotifications: notifications,
                                       isProtectedDataAvailable: { protectedDataAvailable }, graceDuration: .zero)
        await runtime.start()
        let deliveries = NetworkDeliveries(runtime.service)
        try await runtime.pair(host: memberA.trustedHost(), pin: "123456", name: "Studio", remember: true)
        #expect(await eventually { runtime.store.hosts.count == 2 && runtime.store.hosts.allSatisfy { $0.connection == .connected } })
        #expect(await eventually { deliveries.areSettled(for: [memberA.fingerprint, memberB.fingerprint]) })
        #expect(runtime.externalLaunchRestorationReady)

        // 1. Unlocked app in the background (policy is locked-only): even -25308 is not deferred silently;
        //    it surfaces in networkError, never restoreError, and the view is kept for a retry.
        runtime.enterBackground()
        await pairings.setFault(errSecInteractionNotAllowed)
        let unsaved = try renamed("Travel 1")
        await runtime.service.onNetwork?(memberA.fingerprint, unsaved)
        #expect(runtime.networkError != nil)
        #expect(runtime.restoreError == nil)
        #expect(!runtime.externalLaunchRestorationReady)
        runtime.acknowledgeNetworkError()
        #expect(runtime.networkError == nil)
        #expect(runtime.externalLaunchRestorationReady)
        await pairings.setFault(nil)
        deliveries.reset()
        runtime.enterForeground()
        #expect(await eventually { await !registry.hasDeferredNetworkSync() })
        // The reconnect reads the network again; that must not meet the next step's failure.
        #expect(await eventually { deliveries.areSettled(for: [memberA.fingerprint, memberB.fingerprint]) })
        #expect(runtime.networkError == nil)

        // 2. Non-lock Keychain failure while locked (errSecIO) surfaces immediately in networkError.
        protectedDataAvailable = false
        await pairings.setFault(errSecIO)
        try await ioA.change(renamed("Travel 2"))
        #expect(await eventually { runtime.networkError != nil })
        #expect(runtime.restoreError == nil)
        runtime.acknowledgeNetworkError()

        // 3. Locked -25308 defers silently; if it STILL fails at unlock it surfaces once and is kept, and the
        //    next foreground applies it.
        await pairings.setFault(errSecInteractionNotAllowed)
        try await ioA.change(renamed("Travel 3"))
        #expect(await eventually { await registry.hasDeferredNetworkSync() })
        try? await Task.sleep(for: .milliseconds(150))
        #expect(runtime.networkError == nil)
        protectedDataAvailable = true
        notifications.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        #expect(await eventually { runtime.networkError != nil })
        #expect(runtime.restoreError == nil)
        #expect(await registry.hasDeferredNetworkSync())
        runtime.acknowledgeNetworkError()
        await pairings.setFault(nil)
        runtime.enterForeground()
        #expect(await eventually { await !registry.hasDeferredNetworkSync() })
        #expect(runtime.networkError == nil)
        #expect(runtime.store.hosts.count == 2)

        await runtime.service.suspend()
        runtime.store.stop()
        await registry.disconnectAll()
    }

    /// The phone locks after a sync arrived but before it is saved: kept for the unlock like one that arrived locked.
    @Test func lockingWhileANetworkSyncIsSavingDefersItWithoutAnAlert() async throws {
        let a = try AnnexClientIdentity.ephemeral(), b = try AnnexClientIdentity.ephemeral()
        func member(_ identity: AnnexClientIdentity, isSelf: Bool) throws -> AnnexNetworkMember {
            .init(fingerprint: try identity.fingerprint, publicKey: identity.pairingIdentity.publicKeyBase64, name: isSelf ? "Studio" : "Travel", icon: "computer", color: "indigo", kind: "desktop", hosts: ["127.0.0.1"], port: 7432,
                  certFingerprint: identity.certificateFingerprint, certPem: "-----BEGIN CERTIFICATE-----\n" + identity.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
                  online: isSelf, isSelf: isSelf, joinedAt: "2026-11-08T10:00:00.000Z", pairingId: "desktop")
        }
        let memberA = try member(a, isSelf: true), memberB = try member(b, isSelf: false)
        let initial = AnnexNetworkSnapshot(version: 1, joined: true, members: [memberA, memberB], removals: [])
        let ioA = try NetworkRuntimeIO(desktop: a, view: initial), ioB = try NetworkRuntimeIO(desktop: b, view: initial)
        let pairings = LockablePairingStore()
        let notifications = NotificationCenter()
        var protectedDataAvailable = true
        let registry = AnnexTransportRegistry(credentials: MemoryAnnexCredentialStore(), pairings: pairings, pairingIO: { host, _ in host.hostID == memberA.fingerprint ? ioA : ioB })
        let runtime = CompanionRuntime(registry: registry, persistsDrafts: false, terminationNotifications: notifications,
                                       isProtectedDataAvailable: { protectedDataAvailable }, graceDuration: .zero)
        await runtime.start()
        let deliveries = NetworkDeliveries(runtime.service)
        try await runtime.pair(host: memberA.trustedHost(), pin: "123456", name: "Studio", remember: true)
        #expect(await eventually { runtime.store.hosts.count == 2 && runtime.store.hosts.allSatisfy { $0.connection == .connected } })
        #expect(await eventually { deliveries.areSettled(for: [memberA.fingerprint, memberB.fingerprint]) })

        await pairings.holdNextSave()
        let removed = AnnexNetworkSnapshot(version: 1, joined: true, members: [memberA], removals: [
            .init(fingerprint: memberB.fingerprint, removedAt: "2026-11-08T12:00:00.000Z", pairingId: "desktop", joinedAt: memberB.joinedAt)
        ])
        let deliver = try #require(runtime.service.onNetwork)
        let sync = Task { await deliver(memberA.fingerprint, removed) }
        #expect(await eventually { await pairings.isHoldingSave })
        protectedDataAvailable = false
        await pairings.setFault(errSecInteractionNotAllowed)
        await pairings.releaseSave()
        await sync.value
        #expect(runtime.networkError == nil)
        #expect(runtime.restoreError == nil)
        #expect(await registry.hasDeferredNetworkSync())
        #expect(await registry.transport(for: memberB.fingerprint) != nil)

        await pairings.setFault(nil)
        protectedDataAvailable = true
        notifications.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        #expect(await eventually { runtime.store.hosts.map(\.id) == [memberA.fingerprint] })
        #expect(await registry.transport(for: memberB.fingerprint) == nil)
        #expect(runtime.networkError == nil)

        await runtime.service.suspend()
        runtime.store.stop()
        await registry.disconnectAll()
    }
}

@MainActor private final class SyncReadGate {
    private(set) var readCount = 0
    private var paused = false
    private let (pausedStream, pausedContinuation) = AsyncStream<Void>.makeStream()
    private let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()

    func recordReadAndPauseFirst() async {
        readCount += 1
        guard !paused else { return }
        paused = true
        pausedContinuation.yield()
        pausedContinuation.finish()
        for await _ in releaseStream {}
    }

    func waitUntilPaused() async {
        for await _ in pausedStream {}
    }

    func release() {
        releaseContinuation.yield()
        releaseContinuation.finish()
    }
}

/// Counts the network views the runtime has finished applying. Every connect is followed by a read, and a view delivered
/// while another is being applied is queued: its call returns at once and the first caller gets its error. Tests that
/// check what one delivery does wait for those reads first.
@MainActor private final class NetworkDeliveries {
    private var active = 0
    private var finished: Set<String> = []
    init(_ service: CompanionLiveService) {
        let deliver = service.onNetwork
        service.onNetwork = { [self] hostID, snapshot in
            active += 1
            await deliver?(hostID, snapshot)
            active -= 1
            finished.insert(hostID)
        }
    }
    func areSettled(for hostIDs: Set<String>) -> Bool { active == 0 && finished.isSuperset(of: hostIDs) }
    func reset() { finished = [] }
}

/// Exercises the actual Runtime pairing completion and mounted AppRoot/Root handoff after a failed restore.
@MainActor final class CompanionDispatcherLaunchRecoveryTests: XCTestCase {
    func testHelperPermissionResponseForwardsOnlyThroughALiveLease() async throws {
        let base = NetworkServiceTransport(offersNetwork: false, network: .init(version: 1, joined: true, members: [], removals: []))
        let lease = CompanionLeasedTransport(base)
        try await lease.respondToHelperPermission(agentID: "helper", requestID: "request", allow: true)
        let forwarded = await base.helperPermissionResponses
        XCTAssertEqual(forwarded, ["helper|request|true"])
        lease.retire()
        do {
            try await lease.respondToHelperPermission(agentID: "helper", requestID: "stale", allow: false)
            XCTFail("A retired lease must refuse helper permission responses")
        } catch AnnexTransportError.credentialMissing {
        } catch {
            XCTFail("Unexpected retired-lease failure: \(error)")
        }
        let afterRetirement = await base.helperPermissionResponses
        XCTAssertEqual(afterRetirement, forwarded, "Retired permission responses must not reach the transport")
    }

    func testManagedHooksForwardOnceAndOnlyThroughALiveLease() async throws {
        let base = NetworkServiceTransport(offersNetwork: false, network: .init(version: 1, joined: true, members: [], removals: []))
        let lease = CompanionLeasedTransport(base)
        let response = try await lease.managedHooks(projectID: "project", agentID: "agent", body: Data("body".utf8))
        XCTAssertEqual(response.data, Data("reply".utf8))
        let forwarded = await base.managedHookRequests
        XCTAssertEqual(forwarded, ["project|agent|body"])
        lease.retire()
        do {
            _ = try await lease.managedHooks(projectID: "project", agentID: "agent", body: Data("stale".utf8))
            XCTFail("A retired lease must refuse managed hook requests")
        } catch AnnexTransportError.credentialMissing {
        } catch {
            XCTFail("Unexpected retired-lease failure: \(error)")
        }
        let afterRetirement = await base.managedHookRequests
        XCTAssertEqual(afterRetirement, forwarded, "Retired hook requests must not reach the transport")
    }

    private func cachedHost(id: String = "cached-studio", name: String = "Cached Navi") -> CompanionHost {
        var agent = CompanionAgent(id: .init(hostID: id, projectID: CompanionDispatcher.defaultProjectID, agentID: "dispatcher"),
                                   name: name, subtitle: "", status: .idle)
        agent.isDispatcher = true
        return CompanionHost(id: id, name: "Studio", endpoint: "", connection: .connected, projects: [],
                             dispatcher: .init(enabled: true, agent: agent))
    }

    private func seed(_ runtime: CompanionRuntime, host: CompanionHost) throws {
        runtime.preferences.dispatcherDesktops = [try XCTUnwrap(CompanionDispatcherDesktop(host: host))]
        runtime.preferences.lastDispatcherHostID = host.id
        runtime.preferences.lastHostID = host.id
        runtime.preferences.lastTab = .dispatcher
    }

    private func pairingFixture() throws -> (owner: CompanionStateLifetime<CompanionRuntime>, host: TrustedAnnexHost) {
        let identity = try AnnexClientIdentity.ephemeral()
        let member = AnnexNetworkMember(fingerprint: try identity.fingerprint,
            publicKey: identity.pairingIdentity.publicKeyBase64, name: "Recovered desktop", icon: "computer", color: "indigo",
            kind: "desktop", hosts: ["127.0.0.1"], port: 7432, certFingerprint: identity.certificateFingerprint,
            certPem: "-----BEGIN CERTIFICATE-----\n" + identity.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
            online: true, isSelf: true, joinedAt: "2026-11-08T10:00:00.000Z", pairingId: "desktop")
        let io = try NetworkRuntimeIO(desktop: identity, view: .init(version: 1, joined: true, members: [], removals: []), showsDispatcher: true)
        let registry = AnnexTransportRegistry(credentials: MemoryAnnexCredentialStore(), pairings: MemoryAnnexPairingStore(),
            pairingIO: { _, _ in io })
        return (CompanionStateLifetime { CompanionRuntime(registry: registry, persistsDrafts: false, graceDuration: .zero) }, try member.trustedHost())
    }

    private func mount<Content: View>(_ view: Content, cleanup: @escaping @MainActor () async -> Void) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let controller = UIHostingController(rootView: view)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor [weak controller] in
            window.isHidden = true; window.rootViewController = nil; original?.makeKey()
            CompanionSceneTestSupport.restoreRegistrations = nil
            let inbox = CompanionDispatcherLaunchInbox.shared
            if let pending = inbox.pending { inbox.consume(pending.id) }
            await cleanup()
            // The process-wide launch inbox is observed by every live root. Until this root's graph is
            // released it can still resolve (and consume) the next test's request with its final authority.
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while controller != nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
            XCTAssertNil(controller, "A torn-down root must release its graph before another test uses the launch inbox")
        }
        return window
    }

    private func mountRuntime(_ owner: CompanionStateLifetime<CompanionRuntime>,
                              file: StaticString = #filePath, line: UInt = #line) async throws -> UIWindow {
        let runtime = owner.value
        let appeared = MountAppearanceLatch()
        let window = try mount(
            CompanionAppRoot(runtimeLifetime: owner)
                .environment(\.scenePhase, .active)
                .onAppear { appeared.appeared = true }
        ) {
            runtime.store.shutdown()
            await runtime.lifecycle.settle()
            await runtime.service.shutdown()
            await runtime.registry.disconnectAll()
        }
        // Separate cold SwiftUI root appearance from the subsequent recovery-handoff timeout:
        // the first CompanionAppRoot mount in a hosted shard can stall >10 s on a loaded runner (#1225).
        try await waitUntil(timeout: 30, file: file, line: line, diagnostics: {
            "mount appearance (appeared=\(appeared.appeared), isKey=\(window.isKeyWindow), hasRoot=\(window.rootViewController != nil), isRestoring=\(runtime.isRestoring), hasRestoreError=\(runtime.restoreError != nil))"
        }) { appeared.appeared }
        return window
    }

    /// OCR of the mounted window. `ready` only gates when OCR starts, so synchronous main-thread OCR passes do not
    /// compete with the mount they wait for; the gate and the OCR share one 10 s budget, keeping 2 s for OCR.
    private func waitForRendered(_ text: String, in window: UIWindow, after ready: (@MainActor () -> Bool)? = nil) async throws {
        let start = ContinuousClock.now
        let deadline = start.advanced(by: .seconds(10))
        func elapsedMS(since instant: ContinuousClock.Instant) -> Int { Int((ContinuousClock.now - instant) / .milliseconds(1)) }
        if let ready {
            let gateDeadline = deadline.advanced(by: .seconds(-2))
            var gated = ready()
            while !gated, ContinuousClock.now < gateDeadline {
                try await Task.sleep(for: .milliseconds(20)); gated = ready()
            }
            print("RENDER_GATE \(text): ready=\(gated) afterMS=\(elapsedMS(since: start))")
        }
        var image: UIImage?
        var recognized = ""
        var passes: [Int] = []
        repeat {
            let pass = ContinuousClock.now
            let shown = window.render()
            image = shown
            recognized = try ScreenText.joined(in: shown)
            passes.append(elapsedMS(since: pass))
            if recognized.contains(text) { break }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < deadline
        if ready != nil { print("RENDER_OCR \(text): passesMS=\(passes) totalMS=\(elapsedMS(since: start))") }
        attach(try XCTUnwrap(image), named: "Actual mounted root — \(text)")
        XCTAssertTrue(recognized.contains(text), "Expected visible \(text); OCR: \(recognized)")
    }

    /// #1010: during a cold launch's restore, the capsule stays off a visible cached Dispatcher's title but still shows
    /// on Home when no computers are known yet.
    func testRestoringCapsuleIsHiddenOverTheCachedDispatcher() async throws {
        try await assertRestoringCapsule(tab: .dispatcher, visible: false)
    }

    func testRestoringCapsuleShowsOnHomeWithNoComputers() async throws {
        try await assertRestoringCapsule(tab: .home, visible: true)
    }

    private func assertRestoringCapsule(tab: CompanionTab, visible: Bool) async throws {
        let owner = CompanionStateLifetime { CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false) }
        let runtime = owner.value
        try seed(runtime, host: cachedHost())
        runtime.preferences.lastTab = tab
        var restore: CheckedContinuation<[AnnexTransportRegistry.Registration], any Error>?
        CompanionSceneTestSupport.restoreRegistrations = { try await withCheckedThrowingContinuation { restore = $0 } }
        defer { restore?.resume(returning: []); restore = nil }
        let window = try await mountRuntime(owner)
        try await waitUntil { restore != nil && runtime.isRestoring }
        XCTAssertTrue(runtime.store.hosts.isEmpty, "Restore holds before any computer is known")
        if visible {
            try await waitForRendered("Restoring computers", in: window)
        } else {
            try await Task.sleep(for: .milliseconds(400))
            let text = try recognizedText(in: window)
            XCTAssertFalse(text.contains("Restoring computers"), "The capsule covers the cached Dispatcher; OCR: \(text)")
        }
        restore?.resume(returning: []); restore = nil
        try await waitUntil { !runtime.isRestoring }
    }

    private func recognizedText(in window: UIWindow) throws -> String {
        let image = window.render()
        attach(image, named: "Actual mounted root — restoring")
        return try ScreenText.joined(in: image)
    }

    func testSlowRuntimeRestoreKeepsUnknownAuthoritySelectionAndExternalRequestPending() async throws {
        let owner = CompanionStateLifetime { CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false) }
        let runtime = owner.value, cached = cachedHost()
        try seed(runtime, host: cached)
        var restore: CheckedContinuation<[AnnexTransportRegistry.Registration], any Error>?
        CompanionSceneTestSupport.restoreRegistrations = { try await withCheckedThrowingContinuation { restore = $0 } }
        let inbox = CompanionDispatcherLaunchInbox.shared
        if let pending = inbox.pending { inbox.consume(pending.id) }
        inbox.submit(.appIntent)
        let request = try XCTUnwrap(inbox.pending)
        defer { restore?.resume(returning: []); restore = nil }
        _ = try await mountRuntime(owner)
        try await waitUntil { restore != nil && runtime.isRestoring && runtime.store.selection == cached.dispatcher?.agent?.id }
        // A bounded observation window includes the initial empty service report and SwiftUI effects.
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(runtime.restoredHostIDs)
        XCTAssertEqual(runtime.preferences.lastTab, .dispatcher)
        XCTAssertEqual(runtime.preferences.lastDispatcherHostID, cached.id)
        XCTAssertEqual(runtime.store.selection, cached.dispatcher?.agent?.id)
        XCTAssertEqual(inbox.pending?.id, request.id, "Unknown authority cannot launch or consume a cached external target")
        restore?.resume(returning: []); restore = nil
        try await waitUntil { !runtime.isRestoring }
    }

    func testRuntimeMissingEntitlementKeepsAuthorityUnknownAndNeverLaunchesCachedTarget() async throws {
        let owner = CompanionStateLifetime { CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false) }
        let runtime = owner.value, cached = cachedHost()
        try seed(runtime, host: cached)
        CompanionSceneTestSupport.restoreRegistrations = { throw AnnexTransportError.persistenceFailed(-34018) }
        let inbox = CompanionDispatcherLaunchInbox.shared
        if let pending = inbox.pending { inbox.consume(pending.id) }
        inbox.submit(.appIntent)
        let request = try XCTUnwrap(inbox.pending)
        let window = try await mountRuntime(owner)
        try await waitUntil { runtime.restoreError != nil && !runtime.isRestoring && runtime.store.selection == cached.dispatcher?.agent?.id }
        XCTAssertNil(runtime.restoredHostIDs)
        XCTAssertEqual(runtime.launchKeychainDiagnostic?.restoreKind, "persistenceFailed")
        XCTAssertEqual(runtime.launchKeychainDiagnostic?.restoreStatus, -34018)
        XCTAssertEqual(inbox.pending?.id, request.id)
        XCTAssertEqual(runtime.preferences.lastDispatcherHostID, cached.id)
        XCTAssertEqual(runtime.preferences.lastTab, .dispatcher)
        // A person can only press OK once the restore alert has finished appearing. Acknowledging
        // mid-transition made UIKit refuse the next sheet ("while a presentation is in progress").
        var presentedAlert: UIAlertController?
        try await waitUntil {
            guard let alert = window.rootViewController?.presentedViewController as? UIAlertController,
                  !alert.isBeingPresented, alert.transitionCoordinator == nil else { return false }
            presentedAlert = alert
            return true
        }
        // Like OK: the alert animates away and its binding acknowledges, then the launch result presents.
        let alert = try XCTUnwrap(presentedAlert)
        XCTAssertEqual(alert.title, "Could not restore computers")
        alert.dismiss(animated: true)
        try await waitUntil { runtime.restoreError == nil && inbox.pending == nil }
        XCTAssertNil(runtime.restoredHostIDs)
        XCTAssertTrue(runtime.externalLaunchRestorationFailed)
        try await waitForRendered("No Dispatcher available", in: window)
    }

    func testKnownEmptyRuntimeRestorePrunesCachedDispatcherAndTab() async throws {
        let owner = CompanionStateLifetime { CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false) }
        let runtime = owner.value
        try seed(runtime, host: cachedHost())
        CompanionSceneTestSupport.restoreRegistrations = { [] }
        _ = try await mountRuntime(owner)
        try await waitUntil { runtime.restoredHostIDs == [] && runtime.preferences.dispatcherDesktops == [] && runtime.preferences.lastTab == .home }
        XCTAssertFalse(runtime.externalLaunchRestorationFailed)
        XCTAssertNil(runtime.store.selection)
    }

    func testRuntimeSuspendAndReconnectKeepVerifiedPairingAuthority() async throws {
        let fixture = try pairingFixture(), runtime = fixture.owner.value
        CompanionSceneTestSupport.restoreRegistrations = { [] }
        _ = try await mountRuntime(fixture.owner)
        try await waitUntil { runtime.restoredHostIDs == [] && !runtime.isRestoring }
        try await runtime.pair(host: fixture.host, pin: "123456", name: "Studio", remember: true)
        try await waitUntil { runtime.store.hosts.first?.dispatcher?.agent != nil && runtime.preferences.dispatcherDesktops?.first?.id == fixture.host.hostID }
        let target = try XCTUnwrap(runtime.store.hosts.first?.dispatcher?.agent?.id)
        runtime.store.selection = target
        try await waitUntil { runtime.preferences.lastTab == .dispatcher }
        let verified = Set([fixture.host.hostID])
        XCTAssertEqual(runtime.restoredHostIDs, verified)
        runtime.lifecycle.update(.background)
        await runtime.lifecycle.settle()
        try await waitUntil { runtime.store.hosts.first?.connection == .offline }
        XCTAssertEqual(runtime.restoredHostIDs, verified, "Suspension does not revoke pairing authority")
        XCTAssertEqual(runtime.store.selection, target)
        XCTAssertEqual(runtime.preferences.lastTab, .dispatcher)
        runtime.lifecycle.update(.active)
        await runtime.lifecycle.settle()
        try await waitUntil { runtime.store.hosts.first?.connection == .connected }
        XCTAssertEqual(runtime.restoredHostIDs, verified, "A reconnect cannot publish an empty pairing set")
        XCTAssertEqual(runtime.store.selection, target)
        XCTAssertEqual(runtime.preferences.lastTab, .dispatcher)
    }

    func testRuntimeForgetPrunesThePreviouslyVerifiedDispatcherThroughAppRoot() async throws {
        let fixture = try pairingFixture(), runtime = fixture.owner.value
        CompanionSceneTestSupport.restoreRegistrations = { [] }
        _ = try await mountRuntime(fixture.owner)
        try await waitUntil { runtime.restoredHostIDs == [] && !runtime.isRestoring }
        try await runtime.pair(host: fixture.host, pin: "123456", name: "Studio", remember: true)
        try await waitUntil { runtime.store.hosts.first?.dispatcher?.agent != nil && runtime.preferences.dispatcherDesktops?.first?.id == fixture.host.hostID }
        let host = try XCTUnwrap(runtime.store.hosts.first)
        let target = try XCTUnwrap(host.dispatcher?.agent?.id)
        runtime.store.selection = target
        try await waitUntil { runtime.preferences.lastTab == .dispatcher && runtime.preferences.dispatcherDesktops?.first?.id == host.id }
        XCTAssertEqual(runtime.restoredHostIDs, Set([host.id]))
        try await runtime.forget(hostID: host.id)
        try await waitUntil { runtime.restoredHostIDs == [] && runtime.preferences.dispatcherDesktops == [] && runtime.preferences.lastTab == .home }
        XCTAssertNil(runtime.store.selection)
    }

    func testRootPreservesUnknownAuthorityThenAdmitsKnownTargetAndPrunesKnownEmpty() async throws {
        let store = CompanionStore(service: CompanionLiveService())
        let preferences = CompanionPreferences(defaults: UserDefaults(suiteName: "dispatcher-authority-root-test")!)
        let host = cachedHost(), target = try XCTUnwrap(host.dispatcher?.agent?.id)
        preferences.dispatcherDesktops = [try XCTUnwrap(CompanionDispatcherDesktop(host: host))]
        preferences.lastTab = .dispatcher; preferences.lastDispatcherHostID = host.id
        // Like mountRuntime, a foreground-active scene: since #937 the Dispatcher is a root presentation that
        // attaches only while the scene is active, and a bare hosting controller reports `.background`.
        func root(_ ids: Set<String>?, ready: Bool) -> AnyView {
            AnyView(CompanionRootView(store: store, preferences: preferences, onPair: {}, onSettings: {},
                                      pairedHostIDs: ids, externalLaunchReady: ready)
                .environment(\.scenePhase, .active))
        }
        let inbox = CompanionDispatcherLaunchInbox.shared
        if let pending = inbox.pending { inbox.consume(pending.id) }
        inbox.submit(.appIntent)
        let request = try XCTUnwrap(inbox.pending)
        let window = try mount(root(nil, ready: false)) { store.shutdown() }
        let controller = try XCTUnwrap(window.rootViewController as? UIHostingController<AnyView>)
        try await waitUntil { store.selection == target }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(preferences.lastTab, .dispatcher)
        XCTAssertEqual(inbox.pending?.id, request.id)
        controller.rootView = root([host.id], ready: true)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(inbox.pending?.id, request.id, "Verified pairing alone cannot launch before the current report")
        XCTAssertEqual(preferences.lastTab, .dispatcher)
        store.apply(.hosts([host]))
        try await waitUntil { inbox.pending == nil && store.selection == target }
        try await waitForRendered("Cached Navi", in: window)
        controller.rootView = root([], ready: true)
        try await waitUntil { preferences.dispatcherDesktops == [] && preferences.lastTab == .home }
        XCTAssertNil(store.selection)
    }

    func testAcknowledgedRestoreFailureThenSuccessfulPairOpensTheNewlyVerifiedDispatcher() async throws {
        let fixture = try pairingFixture(), owner = fixture.owner, runtime = owner.value
        // A stale cached desktop must never join the newly established authority set.
        try seed(runtime, host: cachedHost())
        let inbox = CompanionDispatcherLaunchInbox.shared
        if let pending = inbox.pending { inbox.consume(pending.id) }
        CompanionSceneTestSupport.restoreRegistrations = { throw AnnexTransportError.persistenceFailed(-34018) }
        let window = try await mountRuntime(owner)
        try await waitUntil(diagnostics: {
            "restoreError=\(runtime.restoreError ?? "nil"), isRestoring=\(runtime.isRestoring), restoredHostIDs=\(String(describing: runtime.restoredHostIDs))"
        }) { runtime.restoreError != nil && !runtime.isRestoring }
        XCTAssertNil(runtime.restoredHostIDs)
        XCTAssertFalse(runtime.externalLaunchRestorationReady, "The visible alert fences the external request")
        // This is the same action invoked by AppRoot's alert button and dismissal binding.
        runtime.acknowledgeRestoreError()
        XCTAssertTrue(runtime.externalLaunchRestorationReady)
        XCTAssertTrue(runtime.externalLaunchRestorationFailed)
        try await runtime.pair(host: fixture.host, pin: "123456", name: "Recovered desktop", remember: true)
        XCTAssertEqual(runtime.restoredHostIDs, Set([fixture.host.hostID]), "Only the successful current pairing restores authority")
        XCTAssertFalse(runtime.externalLaunchRestorationFailed)
        try await waitUntil { runtime.store.hosts.first(where: { $0.id == fixture.host.hostID })?.dispatcher?.agent != nil }
        let agent = try XCTUnwrap(runtime.store.hosts.first?.dispatcher?.agent)
        // A NEW external invocation must travel through the mounted AppRoot/Root and open this target.
        // The opened conversation's header (which shows the name) has rendered and the window has stopped animating.
        let headerRendered = ChromeRenderLatch()
        let previousChromeProbe = CompanionConversationBuildProbe.recordChrome
        CompanionConversationBuildProbe.recordChrome = { kind, target in
            if kind == .header, target == agent.id { headerRendered.at = headerRendered.at ?? ContinuousClock.now }
        }
        defer { CompanionConversationBuildProbe.recordChrome = previousChromeProbe }
        let opened = ContinuousClock.now
        inbox.submit(.appIntent)
        try await waitUntil { runtime.store.selection == agent.id && inbox.pending == nil }
        XCTAssertEqual(runtime.preferences.lastTab, .dispatcher)
        XCTAssertEqual(runtime.preferences.lastDispatcherHostID, fixture.host.hostID)
        // Finite animations (the presentation, layout transitions) must settle; endlessly repeating ones such as a
        // progress spinner never do and do not move the content OCR reads.
        func finiteAnimations(_ layer: CALayer) -> [String] {
            let own = (layer.animationKeys() ?? []).filter { key in
                guard let animation = layer.animation(forKey: key) else { return false }
                return animation.repeatCount != .infinity && animation.repeatDuration != .infinity
            }.map { "\(type(of: layer)).\($0)" }
            return own + (layer.sublayers ?? []).flatMap(finiteAnimations)
        }
        try await waitForRendered("Recovered Navi", in: window) {
            headerRendered.gateChecks += 1
            let running = finiteAnimations(window.layer)
            let ready = headerRendered.at != nil && running.isEmpty
            if ready || headerRendered.gateChecks % 50 == 0 {
                let header = headerRendered.at.map { String(Int(($0 - opened) / .milliseconds(1))) } ?? "none"
                print("RENDER_PROBE headerAfterOpenMS=\(header) finiteAnimations=\(running.count) \(running.prefix(4).joined(separator: ","))")
            }
            return ready
        }
    }

    private func waitUntil(timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line,
                           diagnostics: (() -> String)? = nil, _ condition: @MainActor () -> Bool) async throws {
        if condition() { return }
        let start = ContinuousClock.now
        let outcome = await withoutActuallyEscaping(condition) { condition in
            await MainQueueConditionPoll.run(timeout: timeout) { condition() }
        }
        if outcome == .met { return }
        let elapsedMS = Int((ContinuousClock.now - start) / .milliseconds(1))
        let detail = diagnostics.map { "; \($0())" } ?? ""
        _ = try XCTUnwrap(nil as Bool?,
                          "The actual runtime and mounted root must advance the recovery handoff (\(outcome) after \(elapsedMS) ms, timeout \(Int(timeout)) s\(detail))",
                          file: file, line: line)
    }
}

extension CompanionDispatcherLaunchRecoveryTests {
    private func presentedAlert(in window: UIWindow) async throws -> UIAlertController {
        var found: UIAlertController?
        try await waitUntil {
            var controller = window.rootViewController
            while let next = controller?.presentedViewController { controller = next }
            found = controller as? UIAlertController
            return found != nil
        }
        return try XCTUnwrap(found)
    }

    func testANewerPairingLinkTellsTheOpenPairingSheetToUpdate() async throws {
        let runtime = CompanionRuntime(registry: AnnexTransportRegistry(pairings: MemoryAnnexPairingStore()), persistsDrafts: false)
        let window = try mount(CompanionPairingSheet(runtime: runtime)) { runtime.store.shutdown(); await runtime.service.shutdown() }
        XCTAssertFalse(runtime.openPairingURL(try XCTUnwrap(URL(string: "clubhousego://open?v=2"))), "Other links stay ignored")
        XCTAssertFalse(runtime.pairingLinkNeedsUpdate)
        XCTAssertTrue(runtime.openPairingURL(try XCTUnwrap(URL(string: "clubhousego://pair?v=2"))))
        XCTAssertNil(runtime.pairingInvitation)
        let alert = try await presentedAlert(in: window)
        XCTAssertEqual(alert.title, "Couldn't pair this computer")
        XCTAssertEqual(alert.message, "Update Clubhouse Go to pair with this computer.")
    }

    func testAFailedNetworkSaveIsNotReportedAsAFailedRestore() async throws {
        let desktop = try AnnexClientIdentity.ephemeral()
        let member = AnnexNetworkMember(fingerprint: try desktop.fingerprint,
            publicKey: desktop.pairingIdentity.publicKeyBase64, name: "Studio", icon: "computer", color: "indigo",
            kind: "desktop", hosts: ["127.0.0.1"], port: 7432, certFingerprint: desktop.certificateFingerprint,
            certPem: "-----BEGIN CERTIFICATE-----\n" + desktop.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
            online: true, isSelf: true, joinedAt: "2026-11-08T10:00:00.000Z", pairingId: "desktop")
        let io = try NetworkRuntimeIO(desktop: desktop, view: .init(version: 1, joined: true, members: [member], removals: []))
        let pairings = RefusingPairingStore()
        let registry = AnnexTransportRegistry(credentials: MemoryAnnexCredentialStore(), pairings: pairings, pairingIO: { _, _ in io })
        let owner = CompanionStateLifetime { CompanionRuntime(registry: registry, persistsDrafts: false) }
        let runtime = owner.value
        CompanionSceneTestSupport.restoreRegistrations = { [] }
        let window = try await mountRuntime(owner)
        try await waitUntil { !runtime.isRestoring && runtime.restoredHostIDs != nil }
        try await runtime.pair(host: member.trustedHost(), pin: "123456", name: "Studio", remember: true)
        XCTAssertNil(runtime.networkError)
        await pairings.refuse()
        await runtime.service.onNetworkRefusal?(member.fingerprint)
        XCTAssertNotNil(runtime.networkError)
        XCTAssertNil(runtime.restoreError)
        XCTAssertFalse(runtime.externalLaunchRestorationReady, "The visible alert still fences an external request")
        try pressOK(try await settledAlert(in: window, titled: "Couldn't update your computers"))
        try await waitUntil { runtime.networkError == nil }
        XCTAssertTrue(runtime.externalLaunchRestorationReady)
    }
}

extension CompanionDispatcherLaunchRecoveryTests {
    /// The topmost alert once it has finished appearing, other than `previous`.
    private func settledAlert(in window: UIWindow, after previous: UIAlertController? = nil,
                              titled title: String, file: StaticString = #filePath, line: UInt = #line) async throws -> UIAlertController {
        var found: UIAlertController?
        try await waitUntil(file: file, line: line) {
            var controller = window.rootViewController
            while let next = controller?.presentedViewController { controller = next }
            guard let alert = controller as? UIAlertController, alert !== previous, alert.title == title,
                  !alert.isBeingPresented, !alert.isBeingDismissed, alert.transitionCoordinator == nil else { return false }
            found = alert
            return true
        }
        return try XCTUnwrap(found, file: file, line: line)
    }

    /// What a tap on OK does: UIKit dismisses the alert and runs the button's action.
    private func pressOK(_ alert: UIAlertController) throws {
        let action = try XCTUnwrap(alert.actions.first { $0.title == "OK" })
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let block = try XCTUnwrap(action.value(forKey: "handler"))
        let handler = unsafeBitCast(block as AnyObject, to: Handler.self)
        alert.dismiss(animated: true) { handler(action) }
    }

    private func mountedRootWithNoErrors() async throws -> (runtime: CompanionRuntime, window: UIWindow) {
        let owner = CompanionStateLifetime { CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false) }
        let runtime = owner.value
        CompanionSceneTestSupport.restoreRegistrations = { [] }
        let window = try await mountRuntime(owner)
        try await waitUntil { !runtime.isRestoring && runtime.restoredHostIDs != nil }
        return (runtime, window)
    }

    func testOneOKAcknowledgesOnlyTheErrorItsAlertShowed() async throws {
        let (runtime, window) = try await mountedRootWithNoErrors()
        runtime.restoreError = "Restore failed."
        runtime.networkError = "Network save failed."
        let first = try await settledAlert(in: window, titled: "Could not restore computers")
        try pressOK(first)
        try await waitUntil { runtime.restoreError == nil }
        // The second alert really presents, with its own error still there.
        let second = try await settledAlert(in: window, after: first, titled: "Couldn't update your computers")
        XCTAssertEqual(second.message, "Network save failed.")
        XCTAssertEqual(runtime.networkError, "Network save failed.", "Not acknowledged before anyone saw it")
        try pressOK(second)
        try await waitUntil { runtime.networkError == nil }
        // Control: with nothing left, nothing else comes up.
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertNil(window.rootViewController?.presentedViewController)
    }

    func testARestoreFailureArrivingUnderTheNetworkAlertWaitsForItsTurn() async throws {
        let (runtime, window) = try await mountedRootWithNoErrors()
        runtime.networkError = "Network save failed."
        let network = try await settledAlert(in: window, titled: "Couldn't update your computers")
        runtime.restoreError = "Restore failed."
        // The alert that is up stays; swapping it in the same pass would leave the restore alert never shown.
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertTrue(window.rootViewController?.presentedViewController === network)
        XCTAssertEqual(network.message, "Network save failed.")
        XCTAssertEqual(runtime.restoreError, "Restore failed.", "Not acknowledged before anyone saw it")
        try pressOK(network)
        try await waitUntil { runtime.networkError == nil }
        let restore = try await settledAlert(in: window, after: network, titled: "Could not restore computers")
        XCTAssertEqual(restore.message, "Restore failed.")
        try pressOK(restore)
        try await waitUntil { runtime.restoreError == nil }
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertNil(window.rootViewController?.presentedViewController)
    }

    func testANetworkErrorArrivingUnderTheRestoreAlertWaitsForItsTurn() async throws {
        let (runtime, window) = try await mountedRootWithNoErrors()
        runtime.restoreError = "Restore failed."
        let restore = try await settledAlert(in: window, titled: "Could not restore computers")
        runtime.networkError = "Network save failed."
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertTrue(window.rootViewController?.presentedViewController === restore)
        try pressOK(restore)
        try await waitUntil { runtime.restoreError == nil }
        let network = try await settledAlert(in: window, after: restore, titled: "Couldn't update your computers")
        XCTAssertEqual(network.message, "Network save failed.")
        try pressOK(network)
        try await waitUntil { runtime.networkError == nil }
    }
}

/// An in-memory pairing store that starts refusing writes, as a locked Keychain would.
private actor RefusingPairingStore: AnnexPairingStore {
    private let inner = MemoryAnnexPairingStore()
    private var refusing = false
    func refuse() { refusing = true }
    func loadAll() async throws -> [AnnexSavedPairing] { await inner.loadAll() }
    func save(_ pairing: AnnexSavedPairing) async throws {
        if refusing { throw AnnexTransportError.persistenceFailed(-34018) }
        await inner.save(pairing)
    }
    func remove(hostID: String) async throws {
        if refusing { throw AnnexTransportError.persistenceFailed(-34018) }
        await inner.remove(hostID: hostID)
    }
}

/// The real runtime's registration paths end a voice call only for an actual re-pair of the call's own desktop:
/// AppRoot pair() and the membership-sync "changed" loop both reach voice before the new transport is installed.
/// A same-pairing relocation and another desktop's re-pair leave the call alone.
@MainActor final class CompanionVoiceRepairRuntimeTests: XCTestCase {

    func testRuntimeRepairEndsVoiceButRelocateAndOtherDesktopsKeepIt() async throws {
        let a = try AnnexClientIdentity.ephemeral(), b = try AnnexClientIdentity.ephemeral()
        func member(_ identity: AnnexClientIdentity, isSelf: Bool) throws -> AnnexNetworkMember {
            .init(fingerprint: try identity.fingerprint, publicKey: identity.pairingIdentity.publicKeyBase64, name: "Desktop", icon: "computer", color: "indigo", kind: "desktop", hosts: ["127.0.0.1"], port: 7432,
                  certFingerprint: identity.certificateFingerprint, certPem: "-----BEGIN CERTIFICATE-----\n" + identity.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
                  online: true, isSelf: isSelf, joinedAt: "2026-11-08T10:00:00.000Z", pairingId: "desktop")
        }
        let memberA = try member(a, isSelf: true), memberB = try member(b, isSelf: false)
        let view = AnnexNetworkSnapshot(version: 1, joined: true, members: [memberA, memberB], removals: [])
        let ioA = try NetworkRuntimeIO(desktop: a, view: view), ioB = try NetworkRuntimeIO(desktop: b, view: view)
        let registry = AnnexTransportRegistry(credentials: MemoryAnnexCredentialStore(), pairings: MemoryAnnexPairingStore(),
                                              pairingIO: { host, _ in host.hostID == memberA.fingerprint ? ioA : ioB })
        let broker = CompanionMockVoiceBroker(), audio = CompanionMockVoiceAudio(), path = CompanionMockVoicePath()
        var peers: [CompanionMockVoicePeer] = []
        let voice = CompanionVoiceController(broker: broker, makePeer: { let peer = CompanionMockVoicePeer(); peers.append(peer); return peer },
            audio: audio, pathMonitor: path, disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion))
        var records: [CompanionVoiceCallRecord] = []
        voice.onFinalized = { records.append($0) }
        let runtime = CompanionRuntime(registry: registry, persistsDrafts: false, voice: voice)
        addTeardownBlock { @MainActor in
            voice.shutdown()
            runtime.store.shutdown()
            await runtime.service.shutdown()
            await registry.disconnectAll()
        }
        await runtime.start()
        try await runtime.pair(host: memberA.trustedHost(), pin: "123456", name: "Studio", remember: true)
        let connected = await eventually { runtime.store.hosts.count == 2 && runtime.store.hosts.allSatisfy { $0.connection == .connected } }
        XCTAssertTrue(connected)

        // A live call on desktop A.
        await voice.start(hostID: memberA.fingerprint, hostName: "Studio", targetName: "Dispatcher")
        XCTAssertEqual(voice.phase, .live)
        voice.handle(.transcript(speaker: .voice, text: "Kept", itemID: nil, isFinal: true, sessionID: "mock-session-1"), hostID: memberA.fingerprint)

        // Same pairing, new route (network move): the call stays live.
        let registeredBefore = await registry.all()
        let before = try XCTUnwrap(registeredBefore.first { $0.host.hostID == memberA.fingerprint })
        let moved = await runtime.switchToAnsweringRoutes(resolveRoute: { registration in
            guard registration.host.hostID == memberA.fingerprint else { return registration }
            return (try? await registry.relocate(hostID: registration.host.hostID, to: AnnexEndpoint(host: "localhost", port: 7432, route: .localNetwork))) ?? registration
        })
        XCTAssertEqual(moved, [memberA.fingerprint])
        let registeredAfter = await registry.all()
        let after = try XCTUnwrap(registeredAfter.first { $0.host.hostID == memberA.fingerprint })
        XCTAssertNotEqual(after.transportID, before.transportID)
        XCTAssertTrue(after.continuesPairing(of: before))
        XCTAssertTrue(runtime.service.hasRegistration(after))
        XCTAssertEqual(voice.phase, .live)
        XCTAssertEqual(voice.lines.map(\.text), ["Kept"])
        XCTAssertTrue(records.isEmpty)

        // Another desktop re-paired and picked up by the membership-sync loop: A's call is unaffected.
        let replacementB = try await registry.pair(host: memberB.trustedHost(), pin: "123456", alias: "Phone", persistence: .persistent)
        try await ioA.change(view)
        let syncedB = await eventually {
            guard let current = await registry.all().first(where: { $0.host.hostID == memberB.fingerprint }) else { return false }
            return current.transportID == replacementB.transportID && runtime.service.hasRegistration(current)
        }
        XCTAssertTrue(syncedB)
        XCTAssertEqual(voice.phase, .live)
        XCTAssertEqual(voice.lines.map(\.text), ["Kept"])
        XCTAssertTrue(records.isEmpty)

        // AppRoot pair() of the call's own desktop: a new pairing incarnation ends the call, without a DELETE.
        let hangUpsBefore = broker.hangUps
        try await runtime.pair(host: memberA.trustedHost(), pin: "123456", name: "Studio", remember: true)
        XCTAssertEqual(voice.phase, .ended(.stoppedOnPhone))
        XCTAssertTrue(voice.lines.isEmpty)
        XCTAssertEqual(records.count, 1)
        // The peer's close and the audio release run just after the end, once the call screen has gone (#1166).
        let released = await eventually { !(audio.active || path.running) && peers.allSatisfy { $0.closed && !$0.microphoneEnabled } }
        XCTAssertTrue(released, "Capture and audio are released and every peer is closed")
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(broker.hangUps, hangUpsBefore, "The re-pair end sends no DELETE")
        XCTAssertEqual(broker.starts.count, 1, "No automatic fresh call or resume")

        // Membership-sync path: a call on B ends when B's re-pair is registered by the "changed" loop.
        voice.dismiss()
        await voice.start(hostID: memberB.fingerprint, hostName: "Desktop", targetName: "Dispatcher")
        XCTAssertEqual(voice.phase, .live)
        let repairedB = try await registry.pair(host: memberB.trustedHost(), pin: "123456", alias: "Phone", persistence: .persistent)
        try await ioA.change(view)
        let ended = await eventually { voice.phase == .ended(.stoppedOnPhone) }
        XCTAssertTrue(ended)
        let syncedRepair = await eventually {
            guard let current = await registry.all().first(where: { $0.host.hostID == memberB.fingerprint }) else { return false }
            return current.transportID == repairedB.transportID && runtime.service.hasRegistration(current)
        }
        XCTAssertTrue(syncedRepair)
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records.last?.hostID, memberB.fingerprint)
        // The peer's close and the audio release run just after the end, once the call screen has gone (#1166).
        let releasedB = await eventually { !(audio.active || path.running) && peers.allSatisfy { $0.closed && !$0.microphoneEnabled } }
        XCTAssertTrue(releasedB, "Capture and audio are released and every peer is closed")
        XCTAssertEqual(broker.starts.count, 2)
    }
}

/// Holds the pairing store's next save after `armed` returns true, so a test can cancel pair() inside the
/// registry's commit: after the desktop answered the pairing, before the new registration reaches the service.
private actor HeldPairingStore: AnnexPairingStore {
    private let base = MemoryAnnexPairingStore()
    private var armed: (@Sendable () async -> Bool)?
    private var held: CheckedContinuation<Void, Never>?
    var isHeld: Bool { held != nil }
    func holdNextSave(when condition: @escaping @Sendable () async -> Bool) { armed = condition }
    func release() { held?.resume(); held = nil }
    func loadAll() async -> [AnnexSavedPairing] { await base.loadAll() }
    func save(_ pairing: AnnexSavedPairing) async {
        if let armed, await armed() {
            self.armed = nil
            await withCheckedContinuation { held = $0 }
        }
        await base.save(pairing)
    }
    func remove(hostID: String) async { await base.remove(hostID: hostID) }
}

/// Throws configurable Keychain persistence errors (e.g. errSecInteractionNotAllowed while locked, or errSecIO).
private actor LockablePairingStore: AnnexPairingStore {
    private let base = MemoryAnnexPairingStore()
    private var faultStatus: OSStatus?
    func setFault(_ status: OSStatus?) { faultStatus = status }
    private var holdsNextSave = false
    private var heldSave: CheckedContinuation<Void, Never>?
    var isHoldingSave: Bool { heldSave != nil }
    /// The next save waits for `releaseSave()`, then meets whatever fault is set by then.
    func holdNextSave() { holdsNextSave = true }
    func releaseSave() { heldSave?.resume(); heldSave = nil }
    private func check() throws {
        if let faultStatus { throw AnnexTransportError.persistenceFailed(faultStatus) }
    }
    func loadAll() async throws -> [AnnexSavedPairing] { try check(); return await base.loadAll() }
    func save(_ pairing: AnnexSavedPairing) async throws {
        if holdsNextSave { holdsNextSave = false; await withCheckedContinuation { heldSave = $0 } }
        try check(); await base.save(pairing)
    }
    func remove(hostID: String) async throws { try check(); await base.remove(hostID: hostID) }
}

/// Saves, then holds after the next save once `armed` returns true: the registry has stored the NEW credential and
/// not yet replaced its registration, so any transport still installed for the host would send the new bearer.
private actor HeldCredentialStore: AnnexCredentialStore {
    private let base = MemoryAnnexCredentialStore()
    private var armed: (@Sendable () async -> Bool)?
    private var held: CheckedContinuation<Void, Never>?
    var isHeld: Bool { held != nil }
    func holdAfterNextSave(when condition: @escaping @Sendable () async -> Bool) { armed = condition }
    func release() { held?.resume(); held = nil }
    func credential(for hostID: String) async -> AnnexCredential? { await base.credential(for: hostID) }
    func save(_ credential: AnnexCredential, for hostID: String) async {
        await base.save(credential, for: hostID)
        if let armed, await armed() {
            self.armed = nil
            await withCheckedContinuation { held = $0 }
        }
    }
    func remove(for hostID: String) async { await base.remove(for: hostID) }
}

/// Every request on every route the registry builds (one tag per `pairingIO` call, i.e. per pairing/restore
/// transport) with the bearer it carried. Labelled fixture tokens only.
private final class TaggedRequestLog: @unchecked Sendable {
    struct Entry: Equatable, Sendable { let route: Int; let path: String; let authorization: String? }
    private let lock = NSLock()
    private var routes = 0
    private var log: [Entry] = []
    var entries: [Entry] { lock.withLock { log } }
    var routeCount: Int { lock.withLock { routes } }
    /// `voice.heartbeat` frames sent on each route's event socket.
    struct Beat: Equatable, Sendable { let route: Int; let sessionID: String; let seq: Int64 }
    private var sentBeats: [Beat] = []
    var beats: [Beat] { lock.withLock { sentBeats } }
    func recordSent(_ route: Int, _ data: Data) {
        guard let frame = try? JSONDecoder().decode(AnnexJSON.self, from: data), frame["type"]?.string == "voice.heartbeat",
              let session = frame["payload"]?["sessionId"]?.string, case .integer(let seq)? = frame["payload"]?["seq"] else { return }
        lock.withLock { sentBeats.append(.init(route: route, sessionID: session, seq: seq)) }
    }
    func io(_ base: NetworkRuntimeIO) -> TaggedRuntimeIO {
        let route = lock.withLock { routes += 1; return routes }
        return TaggedRuntimeIO(base: base, route: route, log: self)
    }
    func record(_ route: Int, _ request: URLRequest) {
        let entry = Entry(route: route, path: request.url?.path ?? "", authorization: request.value(forHTTPHeaderField: "Authorization"))
        lock.withLock { log.append(entry) }
    }
}

private struct TaggedRuntimeIO: AnnexIO {
    let base: NetworkRuntimeIO
    let route: Int
    let log: TaggedRequestLog
    func perform(_ request: URLRequest) async throws -> AnnexHTTPResponse {
        log.record(route, request)
        return try await base.perform(request)
    }
    func openWebSocket(_ request: URLRequest) async throws -> any AnnexWebSocket {
        log.record(route, request)
        return TaggedRuntimeSocket(base: await base.openWebSocket(request), route: route, log: log)
    }
}

/// Records what the phone sends on a route's event socket; everything else passes through.
private struct TaggedRuntimeSocket: AnnexWebSocket {
    let base: any AnnexWebSocket
    let route: Int
    let log: TaggedRequestLog
    func receive() async throws -> Data { try await base.receive() }
    func send(_ data: Data) async throws { log.recordSent(route, data); try await base.send(data) }
    func ping() async throws { try await base.ping() }
    func close() async { await base.close() }
}

/// F1: a re-pair that the registry commits but whose pair() is cancelled before the service installs it.
/// The real runtime, registry, transports and live voice broker; the desktop records every voice request's bearer.
@MainActor final class CompanionVoiceRepairCancelRuntimeTests: XCTestCase {

    func testCancelledRepairAfterCommitNeverSendsTheNewBearerForTheOldSession() async throws {
        let a = try AnnexClientIdentity.ephemeral()
        let memberA = AnnexNetworkMember(fingerprint: try a.fingerprint, publicKey: a.pairingIdentity.publicKeyBase64, name: "Desktop", icon: "computer", color: "indigo",
            kind: "desktop", hosts: ["127.0.0.1"], port: 7432, certFingerprint: a.certificateFingerprint,
            certPem: "-----BEGIN CERTIFICATE-----\n" + a.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
            online: true, isSelf: true, joinedAt: "2026-11-08T10:00:00.000Z", pairingId: "desktop")
        let io = try NetworkRuntimeIO(desktop: a, view: .init(version: 1, joined: true, members: [memberA], removals: []), distinctPairingTokens: true)
        let store = HeldPairingStore(), credentials = HeldCredentialStore(), log = TaggedRequestLog()
        let registry = AnnexTransportRegistry(credentials: credentials, pairings: store, pairingIO: { _, _ in log.io(io) })
        // The live voice graph exactly as CompanionRuntime.makeLiveVoice builds it, bound to the runtime's service.
        final class ServiceRef { weak var service: CompanionLiveService? }
        let ref = ServiceRef()
        let broker = CompanionLiveVoiceBroker(binding: { ref.service?.voiceBinding(hostID: $0) }, heartbeat: { binding, sessionID, seq, playbackDrained in
            guard let service = ref.service else { throw AnnexTransportError.disconnected }
            try await service.voiceHeartbeat(binding: binding, sessionID: sessionID, seq: seq, playbackDrained: playbackDrained)
        }) { binding, route, body in
            guard let service = ref.service else { throw AnnexTransportError.disconnected }
            return try await service.voice(binding: binding, route: route, body: body)
        }
        let audio = CompanionMockVoiceAudio(), path = CompanionMockVoicePath()
        var peers: [CompanionMockVoicePeer] = []
        let voice = CompanionVoiceController(broker: broker, makePeer: { let peer = CompanionMockVoicePeer(); peers.append(peer); return peer },
            audio: audio, pathMonitor: path, disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion))
        var records = 0
        voice.onFinalized = { _ in records += 1 }
        let runtime = CompanionRuntime(registry: registry, persistsDrafts: false, voice: voice)
        ref.service = runtime.service
        addTeardownBlock { @MainActor in
            await store.release()
            await credentials.release()
            voice.shutdown()
            runtime.store.shutdown()
            await runtime.service.shutdown()
            await registry.disconnectAll()
        }
        await runtime.start()
        try await runtime.pair(host: memberA.trustedHost(), pin: "123456", name: "Studio", remember: true)
        let connected = await eventually { runtime.store.hosts.first?.connection == .connected }
        XCTAssertTrue(connected)

        await voice.start(hostID: memberA.fingerprint, hostName: "Studio", targetName: "Dispatcher")
        XCTAssertEqual(voice.phase, .live)
        let sessionID = try XCTUnwrap(voice.sessionID)
        voice.handle(.transcript(speaker: .voice, text: "Before", itemID: nil, isFinal: true, sessionID: sessionID), hostID: memberA.fingerprint)
        let started = await io.voiceRequests
        XCTAssertEqual(started.map(\.authorization), ["Bearer fixture-1"])
        let target = CompanionTarget(hostID: memberA.fingerprint, projectID: "project", agentID: "agent")
        _ = try? await runtime.service.history(for: target)
        // The routes (transports) of the first pairing; every later route belongs to a later pairing.
        let oldRoutes = log.routeCount
        // C1: the first heartbeat follows the start answer, on the session's own pairing's event socket.
        let firstBeat = await eventually { log.beats.contains { $0.sessionID == sessionID } }
        XCTAssertTrue(firstBeat, "The first voice.heartbeat follows the start answer")
        XCTAssertEqual(log.beats.first { $0.sessionID == sessionID }?.seq, 1)
        XCTAssertTrue(log.beats.allSatisfy { $0.route <= oldRoutes })
        XCTAssertTrue(log.entries.contains { $0.route <= oldRoutes && $0.path.hasSuffix("/chat") && $0.authorization == "Bearer fixture-1" },
                      "The non-voice probe reaches the old route before the re-pair")

        // Re-pair the call's own desktop; hold the registry's commit right AFTER it stored the new credential (and
        // before it replaced its registration), cancel pair() there, then let the commit finish.
        await credentials.holdAfterNextSave(when: { await io.pairRequests >= 2 })
        let pairing = Task { @MainActor in try await runtime.pair(host: memberA.trustedHost(), pin: "123456", name: "Studio", remember: true) }
        let held = await eventually { await credentials.isHeld }
        XCTAssertTrue(held, "The second pairing must reach the registry commit")
        // The pairing's start retired the installed transport and ended the call (fail closed).
        XCTAssertEqual(voice.phase, .ended(.stoppedOnPhone))
        XCTAssertNil(runtime.service.voiceBinding(hostID: memberA.fingerprint))
        // A shared non-voice route while the new credential is already stored: nothing may go out on the old route.
        _ = try? await runtime.service.history(for: target)
        pairing.cancel()
        await credentials.release()
        do { try await pairing.value; XCTFail("pair() must observe the cancellation after the commit") }
        catch { XCTAssertTrue(error is CancellationError, "\(error)") }

        // The registry committed the new pairing; pair() was cancelled before installing it. The service had no
        // transport for the host from the pairing's start, and the re-sync then installs the committed pairing.
        let registered = await registry.all()
        let committed = try XCTUnwrap(registered.first { $0.host.hostID == memberA.fingerprint })
        let pairRequests = await io.pairRequests
        XCTAssertEqual(pairRequests, 2)
        let installed = await eventually { runtime.service.hasRegistration(committed) }
        XCTAssertTrue(installed, "The re-sync installs the committed pairing")

        // The call ended once, transcript cleared, capture released.
        XCTAssertEqual(voice.phase, .ended(.stoppedOnPhone))
        XCTAssertTrue(voice.lines.isEmpty)
        XCTAssertEqual(records, 1)
        // The peer's close and the audio release run just after the end, once the call screen has gone (#1166).
        let released = await eventually { !(audio.active || path.running) && peers.allSatisfy { $0.closed && !$0.microphoneEnabled } }
        XCTAssertTrue(released, "Capture and audio are released and every peer is closed")

        // Everything that could still act for the old session.
        voice.end()
        peers.last?.drop(); path.change()
        await broker.hangUp(hostID: memberA.fingerprint, sessionID: sessionID)
        _ = try? await broker.reoffer(hostID: memberA.fingerprint, sessionID: sessionID, offerSDP: "v=0 late")
        _ = try? await broker.start(hostID: memberA.fingerprint, .init(offerSDP: "v=0 late", clientSessionID: "late", disclosureVersion: 1, resumeOf: sessionID))
        for _ in 0..<50 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(100))

        let sent = await io.voiceRequests
        XCTAssertFalse(sent.contains { $0.authorization == "Bearer fixture-2" }, "Zero requests carry the new bearer for the old session: \(sent)")
        let onOldRoutes = log.entries.filter { $0.route <= oldRoutes }
        XCTAssertFalse(onOldRoutes.contains { $0.authorization == "Bearer fixture-2" }, "No route of the old pairing ever carries the new bearer: \(onOldRoutes)")
        XCTAssertEqual(sent, started, "Nothing sent for the old session after the commit")
        XCTAssertEqual(records, 1)
        XCTAssertEqual(peers.count, 1, "Capture never reopens")
        XCTAssertFalse(audio.active)

        // A new call the person starts uses the installed new pairing.
        voice.dismiss()
        await voice.start(hostID: memberA.fingerprint, hostName: "Studio", targetName: "Dispatcher")
        XCTAssertEqual(voice.phase, .live)
        let after = await io.voiceRequests
        XCTAssertEqual(after.count, started.count + 1)
        XCTAssertEqual(after.last?.method, "POST")
        XCTAssertEqual(after.last?.authorization, "Bearer fixture-2")
        XCTAssertEqual(records, 1)
        // The new call beats over the installed new pairing; the old session never beats on it.
        let newSession = try XCTUnwrap(voice.sessionID)
        let newBeat = await eventually { log.beats.contains { $0.sessionID == newSession } }
        XCTAssertTrue(newBeat)
        XCTAssertTrue(log.beats.filter { $0.sessionID == newSession }.allSatisfy { $0.route > oldRoutes && $0.seq >= 1 })
        XCTAssertFalse(log.beats.contains { $0.sessionID == sessionID && $0.route > oldRoutes }, "The old session's beats never ride the new pairing: \(log.beats)")
        // The non-voice probe now goes over the installed new pairing.
        _ = try? await runtime.service.history(for: target)
        XCTAssertTrue(log.entries.contains { $0.route > oldRoutes && $0.path.hasSuffix("/chat") && $0.authorization == "Bearer fixture-2" })
        XCTAssertFalse(log.entries.contains { $0.route <= oldRoutes && $0.authorization == "Bearer fixture-2" })
    }

    /// A1: the launch restore read R0; the person re-pairs while restore is still running (pairing is not gated on
    /// restoring) and R1 commits and installs; then the restore loop reaches R0. It is refused without teardown:
    /// R1 stays installed and no route of R0 ever carries the new bearer, voice or not.
    func testStaleRestoreSnapshotAfterCompletedRepairIsRefused() async throws {
        let a = try AnnexClientIdentity.ephemeral()
        let memberA = AnnexNetworkMember(fingerprint: try a.fingerprint, publicKey: a.pairingIdentity.publicKeyBase64, name: "Desktop", icon: "computer", color: "indigo",
            kind: "desktop", hosts: ["127.0.0.1"], port: 7432, certFingerprint: a.certificateFingerprint,
            certPem: "-----BEGIN CERTIFICATE-----\n" + a.certificateDER.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
            online: true, isSelf: true, joinedAt: "2026-11-08T10:00:00.000Z", pairingId: "desktop")
        let io = try NetworkRuntimeIO(desktop: a, view: .init(version: 1, joined: true, members: [memberA], removals: []), distinctPairingTokens: true)
        let log = TaggedRequestLog()
        let registry = AnnexTransportRegistry(credentials: MemoryAnnexCredentialStore(), pairings: MemoryAnnexPairingStore(), pairingIO: { _, _ in log.io(io) })
        let runtime = CompanionRuntime(registry: registry, persistsDrafts: false)
        final class Launch { var stale: AnnexTransportRegistry.Registration?; var oldRoutes = 0; var repaired = false }
        let launch = Launch()
        addTeardownBlock { @MainActor in
            CompanionSceneTestSupport.restoreRegistrations = nil
            runtime.store.shutdown()
            await runtime.service.shutdown()
            await registry.disconnectAll()
        }
        CompanionSceneTestSupport.restoreRegistrations = { @MainActor in
            // What the launch read from the registry: the first pairing (R0).
            let stale = try await registry.pair(host: memberA.trustedHost(), pin: "123456", alias: "Studio", persistence: .persistent)
            launch.stale = stale; launch.oldRoutes = log.routeCount
            // The person re-pairs before the restore loop reaches this host: R1 commits and is installed.
            try await runtime.pair(host: memberA.trustedHost(), pin: "123456", name: "Studio", remember: true)
            launch.repaired = true
            return [stale]
        }
        await runtime.start()
        XCTAssertTrue(launch.repaired)
        let stale = try XCTUnwrap(launch.stale)
        let registered = await registry.all()
        let current = try XCTUnwrap(registered.first { $0.host.hostID == memberA.fingerprint })
        XCTAssertNotEqual(current.transportID, stale.transportID)
        let connected = await eventually { runtime.store.hosts.first?.connection == .connected }
        XCTAssertTrue(connected)
        XCTAssertTrue(runtime.service.hasRegistration(current), "The completed re-pair stays installed")
        XCTAssertFalse(runtime.service.hasRegistration(stale), "The stale launch registration is refused")
        // A non-voice shared route after the stale register goes over the new pairing only.
        let target = CompanionTarget(hostID: memberA.fingerprint, projectID: "project", agentID: "agent")
        _ = try? await runtime.service.history(for: target)
        try? await Task.sleep(for: .milliseconds(100))
        let oldRoutes = launch.oldRoutes
        XCTAssertFalse(log.entries.contains { $0.route <= oldRoutes && $0.authorization == "Bearer fixture-2" },
                       "No route of the stale pairing ever carries the new bearer: \(log.entries.filter { $0.route <= oldRoutes })")
        XCTAssertTrue(log.entries.contains { $0.route > oldRoutes && $0.path.hasSuffix("/chat") && $0.authorization == "Bearer fixture-2" })
        XCTAssertTrue(runtime.service.hasRegistration(current))
    }
}

/// When a conversation chrome probe first fired, for gating OCR on the actual render.
@MainActor private final class ChromeRenderLatch {
    var at: ContinuousClock.Instant?
    var gateChecks = 0
}

/// Tracks whether a mounted `CompanionAppRoot` completed its initial SwiftUI appearance (#1225).
@MainActor private final class MountAppearanceLatch {
    var appeared = false
}
