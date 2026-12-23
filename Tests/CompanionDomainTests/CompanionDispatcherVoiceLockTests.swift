import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

// Companion parity for Desktop PR #5933 & #5934 (#5929):
// - Additive `dispatcher.voiceCallActive` across capabilities, snapshot, dispatcher:changed, and dispatcher.setEnabled
// - Disconnect / dropDispatcher / teardown reset so stale locks never stick
// - HTTP 409 `voice_call_active` refusal handling, draft + attachment preservation, no duplicate local failed ghost
// - Backward-compatible `source == "voice"` message display and end-of-call voice call summary cards

private func decodeJSON(_ text: String) throws -> AnnexJSON {
    try JSONDecoder().decode(AnnexJSON.self, from: Data(text.utf8))
}

private let voiceLockDispatcherID = "durable_dispatcher"
private let voiceLockDispatcherProject = "__dispatcher__"
private let voiceLockHostID = "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef"
private let voiceLockDispatcherTarget = CompanionTarget(
    hostID: voiceLockHostID,
    projectID: voiceLockDispatcherProject,
    agentID: voiceLockDispatcherID
)
private let voiceLockWorkerTarget = CompanionTarget(
    hostID: voiceLockHostID,
    projectID: "project",
    agentID: "agent"
)

private func voiceLockDispatcherFeature(enabled: Bool = true, voiceCallActive: Bool? = nil) -> AnnexJSON {
    var fields: [String: AnnexJSON] = [
        "version": .integer(1),
        "enabled": .bool(enabled),
        "projectId": .string(voiceLockDispatcherProject),
        "snapshotField": .string("dispatcher"),
        "event": .string("dispatcher:changed"),
    ]
    if let voiceCallActive { fields["voiceCallActive"] = .bool(voiceCallActive) }
    return .object(fields)
}

private func voiceLockDispatcherSnapshot(enabled: Bool = true, voiceCallActive: Bool? = nil) -> AnnexJSON {
    let agent: [String: AnnexJSON] = [
        "id": .string(voiceLockDispatcherID),
        "name": .string("Dispatcher"),
        "kind": .string("durable"),
        "status": .string("running"),
        "projectId": .string(voiceLockDispatcherProject),
        "isDispatcher": .bool(true),
        "color": .string("cyan"),
        "access": .string("full_access"),
        "lastActivityAt": .integer(1_760_000_000_000),
    ]
    var payload: [String: AnnexJSON] = [
        "enabled": .bool(enabled),
        "flagOn": .bool(true),
        "projectId": .string(voiceLockDispatcherProject),
        "agent": .object(agent),
    ]
    if let voiceCallActive { payload["voiceCallActive"] = .bool(voiceCallActive) }
    return .object(payload)
}

private func samplePNGAttachment(id: String = "img-1") -> CompanionImageAttachment {
    CompanionImageAttachment(
        id: id,
        bytes: CompanionImageBytes(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])),
        mimeType: "image/png",
        width: 10,
        height: 10
    )
}

@MainActor private func startVoiceLockHarness(
    enabled: Bool = true,
    voiceCallActive: Bool? = nil,
    attachments: Bool = false
) async throws -> LiveServiceHarness {
    try await LiveServiceHarness.start(configure: { transport in
        await transport.setFeature("dispatcher", voiceLockDispatcherFeature(enabled: enabled, voiceCallActive: voiceCallActive))
        await transport.addCommands(["dispatcher.setEnabled", "chat.send", "chat.permission", "chat.question"])
        if attachments {
            await transport.setFeature("attachments", .object([
                "version": .integer(1),
                "imageTypes": .array([.string("image/png")]),
                "maxImageBytes": .integer(5_000_000),
                "maxCount": .integer(4),
            ]))
        }
    })
}

// MARK: - Capabilities Decoding

@Suite struct DispatcherVoiceCallCapabilitiesTests {
    private func decodeCaps(_ extra: String) throws -> AnnexCapabilities {
        try decodeJSON(#"{"version":1,"epoch":"e","controlAuth":"mtls-pinned-client","client":{"version":"0.43.0"},"commands":["dispatcher.setEnabled"],"idempotency":{"scope":"s","maxEntries":1,"ttlMs":1}\#(extra)}"#)
            .decode(AnnexCapabilities.self)
    }

    @Test func decodesVoiceCallActiveTrueFalseOmittedAndMalformed() throws {
        let active = try decodeCaps(#","dispatcher":{"version":1,"enabled":true,"voiceCallActive":true,"projectId":"__dispatcher__"}"#)
        #expect(active.dispatcher?.voiceCallActive == true)

        let inactive = try decodeCaps(#","dispatcher":{"version":1,"enabled":true,"voiceCallActive":false,"projectId":"__dispatcher__"}"#)
        #expect(inactive.dispatcher?.voiceCallActive == false)

        let omitted = try decodeCaps(#","dispatcher":{"version":1,"enabled":true,"projectId":"__dispatcher__"}"#)
        #expect(omitted.dispatcher?.voiceCallActive == false, "Older desktops omit voiceCallActive and must default to false")

        let malformed = try decodeCaps(#","dispatcher":{"version":1,"enabled":true,"voiceCallActive":"yes","projectId":"__dispatcher__"}"#)
        #expect(malformed.dispatcher?.voiceCallActive == false, "Malformed voiceCallActive must default to false without failing capabilities")
    }
}

// MARK: - Live Service Propagation & Reset

@MainActor @Suite(.serialized) struct DispatcherVoiceLockLiveServiceTests {
    @Test func propagatesCapabilitiesSnapshotChangeSetEnabledAndClearsOnDisconnect() async throws {
        let harness = try await startVoiceLockHarness(enabled: true, voiceCallActive: true)
        defer { harness.stop() }
        #expect(harness.host?.dispatcher?.voiceCallActive == true, "Capabilities voiceCallActive: true propagates immediately")

        // Snapshot updates voiceCallActive to false and populates the Dispatcher agent.
        await harness.transport.emit(harness.snapshotEvent(["dispatcher": voiceLockDispatcherSnapshot(voiceCallActive: false)]))
        try await harness.waitUntil { harness.host?.dispatcher?.agent != nil && harness.host?.dispatcher?.voiceCallActive == false }
        #expect(!harness.store.isDispatcherVoiceLocked(voiceLockDispatcherTarget))

        // Open Dispatcher Chat so we can verify voiceCallActive transitions do not drop chat or catalog.
        await harness.transport.setRead("chat", LiveServiceHarness.chatSnapshot(session: "disp-session", events: [
            LiveServiceHarness.chatEvent("disp-session", sequence: 1, type: "agent_message", data: [
                "messageId": .string("m1"), "text": .string("Ready to help."),
            ]),
        ]))
        await harness.store.load(voiceLockDispatcherTarget)
        #expect(harness.store.conversation(for: voiceLockDispatcherTarget).isLoaded)
        #expect(harness.store.conversation(for: voiceLockDispatcherTarget).items.count == 1)

        // dispatcher:changed false -> true -> false updates lock without dropping Dispatcher catalog/chat.
        let readsBefore = await harness.transport.readRoutes.count
        await harness.transport.emit(.message(.init(type: "dispatcher:changed", payload: .object([
            "enabled": .bool(true),
            "flagOn": .bool(true),
            "agentId": .string(voiceLockDispatcherID),
            "requestsUnderWay": .integer(0),
            "voiceCallActive": .bool(true),
        ]), seq: 10)))
        try await harness.waitUntil { harness.host?.dispatcher?.voiceCallActive == true }
        #expect(harness.store.isDispatcherVoiceLocked(voiceLockDispatcherTarget))
        #expect(!harness.store.isDispatcherVoiceLocked(voiceLockWorkerTarget))
        #expect(harness.store.agent(for: voiceLockDispatcherTarget) != nil, "Catalog entry must stay intact")
        #expect(harness.store.conversation(for: voiceLockDispatcherTarget).isLoaded, "Open chat must not be dropped")
        #expect(harness.store.conversation(for: voiceLockDispatcherTarget).items.count == 1)
        #expect(await harness.transport.readRoutes.count == readsBefore, "Voice-only dispatcher:changed should not trigger unnecessary catalog reads")

        // Transition true -> false unlocks cleanly without dropping chat.
        await harness.transport.emit(.message(.init(type: "dispatcher:changed", payload: .object([
            "enabled": .bool(true),
            "flagOn": .bool(true),
            "agentId": .string(voiceLockDispatcherID),
            "requestsUnderWay": .integer(0),
            "voiceCallActive": .bool(false),
        ]), seq: 11)))
        try await harness.waitUntil { harness.host?.dispatcher?.voiceCallActive == false }
        #expect(!harness.store.isDispatcherVoiceLocked(voiceLockDispatcherTarget))
        #expect(harness.store.conversation(for: voiceLockDispatcherTarget).isLoaded)

        // dispatcher.setEnabled receipt carries voiceCallActive: true.
        await harness.transport.enqueue(.completed(.object([
            "enabled": .bool(true),
            "flagOn": .bool(true),
            "agentId": .string(voiceLockDispatcherID),
            "requestsUnderWay": .integer(0),
            "voiceCallActive": .bool(true),
        ])))
        await harness.store.setDispatcher(enabled: true, hostID: voiceLockHostID)
        try await harness.waitUntil { harness.host?.dispatcher?.voiceCallActive == true }
        #expect(harness.store.isDispatcherVoiceLocked(voiceLockDispatcherTarget))

        // Disconnect clears remembered voiceCallActive so it can never stick true.
        await harness.transport.emit(.connection(.disconnected))
        try await harness.waitUntil { harness.host?.connection == .offline && harness.host?.dispatcher?.voiceCallActive == false }
        #expect(!harness.store.isDispatcherVoiceLocked(voiceLockDispatcherTarget))
    }

    @Test func olderDesktopOmittingVoiceCallActiveDefaultsToFalseAndNeverSticksTrue() async throws {
        let harness = try await startVoiceLockHarness(enabled: true, voiceCallActive: nil)
        defer { harness.stop() }
        #expect(harness.host?.dispatcher?.voiceCallActive == false)

        // Lock via newer event, then simulate an older snapshot / change omitting voiceCallActive.
        await harness.transport.emit(harness.snapshotEvent(["dispatcher": voiceLockDispatcherSnapshot(voiceCallActive: true)]))
        try await harness.waitUntil { harness.host?.dispatcher?.voiceCallActive == true }

        await harness.transport.emit(.message(.init(type: "dispatcher:changed", payload: .object([
            "enabled": .bool(true),
            "flagOn": .bool(true),
            "agentId": .string(voiceLockDispatcherID),
        ]), seq: 20)))
        try await harness.waitUntil { harness.host?.dispatcher?.voiceCallActive == false }
        #expect(!harness.store.isDispatcherVoiceLocked(voiceLockDispatcherTarget))

        // Snapshot omitting voiceCallActive also clears to false.
        await harness.transport.emit(harness.snapshotEvent(["dispatcher": voiceLockDispatcherSnapshot(voiceCallActive: true)]))
        try await harness.waitUntil { harness.host?.dispatcher?.voiceCallActive == true }
        await harness.transport.emit(harness.snapshotEvent(["dispatcher": voiceLockDispatcherSnapshot(voiceCallActive: nil)]))
        try await harness.waitUntil { harness.host?.dispatcher?.voiceCallActive == false }
    }

    @Test func dropDispatcherWhenTurnedOffClearsVoiceCallActive() async throws {
        let harness = try await startVoiceLockHarness(enabled: true, voiceCallActive: true)
        defer { harness.stop() }
        await harness.transport.emit(harness.snapshotEvent(["dispatcher": voiceLockDispatcherSnapshot(voiceCallActive: true)]))
        try await harness.waitUntil { harness.host?.dispatcher?.voiceCallActive == true }

        await harness.transport.setFeature("dispatcher", voiceLockDispatcherFeature(enabled: false, voiceCallActive: false))
        await harness.transport.emit(.message(.init(type: "dispatcher:changed", payload: .object([
            "enabled": .bool(false),
            "flagOn": .bool(true),
            "agentId": .null,
            "voiceCallActive": .bool(true),
        ]), seq: 30)))
        try await harness.waitUntil { harness.host?.dispatcher?.enabled == false }
        #expect(harness.host?.dispatcher?.voiceCallActive == false)
        #expect(!harness.store.isDispatcherVoiceLocked(voiceLockDispatcherTarget))
    }

    @Test func voiceCallActiveRefusal409PreservesDraftWithoutDuplicateFailedBubble() async throws {
        let harness = try await startVoiceLockHarness(enabled: true, voiceCallActive: false)
        defer { harness.stop() }
        await harness.transport.emit(harness.snapshotEvent(["dispatcher": voiceLockDispatcherSnapshot(voiceCallActive: false)]))
        try await harness.waitUntil { harness.host?.dispatcher?.agent != nil }
        await harness.transport.setRead("chat", .object([
            "sessionId": .string("disp-session"),
            "state": .string("idle"),
            "capabilities": .object(["slashCommands": .bool(true)]),
            "events": .array([]),
        ]))
        await harness.store.load(voiceLockDispatcherTarget)

        harness.store.setDraft("Check the build after the call", for: voiceLockDispatcherTarget)

        // Race: send arrives on desktop after voice call started, before dispatcher:changed reached the phone.
        let desktopMessage = "Dispatcher Chat is paused while a voice call is active. End the voice call to send messages here."
        await harness.transport.enqueue(.rejected(code: "voice_call_active", message: desktopMessage))
        await harness.store.sendDraft(to: voiceLockDispatcherTarget)

        #expect(harness.store.notices[.operation(voiceLockDispatcherTarget)] == desktopMessage)
        #expect(harness.store.drafts[voiceLockDispatcherTarget] == "Check the build after the call", "Draft must be preserved on 409 voice_call_active")
        #expect(harness.store.conversation(for: voiceLockDispatcherTarget).items.isEmpty, "Must not leave a duplicate stuck failed local bubble")

        // Branch strictly on code == voice_call_active with empty/code-only message fallback.
        await harness.transport.enqueue(.rejected(code: "voice_call_active", message: "voice_call_active"))
        await harness.store.sendDraft(to: voiceLockDispatcherTarget)
        #expect(harness.store.notices[.operation(voiceLockDispatcherTarget)] == CompanionDispatcher.voiceCallActiveRefusal)
        #expect(harness.store.drafts[voiceLockDispatcherTarget] == "Check the build after the call")
        #expect(harness.store.conversation(for: voiceLockDispatcherTarget).items.isEmpty)

        // Direct AnnexTransportError.rejected(409, "voice_call_active", nil) also branches cleanly.
        await harness.transport.enqueue(.thrown(AnnexTransportError.rejected(status: 409, code: "voice_call_active", message: nil)))
        await harness.store.sendDraft(to: voiceLockDispatcherTarget)
        #expect(harness.store.notices[.operation(voiceLockDispatcherTarget)] == CompanionDispatcher.voiceCallActiveRefusal)
        #expect(harness.store.drafts[voiceLockDispatcherTarget] == "Check the build after the call")
        #expect(harness.store.conversation(for: voiceLockDispatcherTarget).items.isEmpty)

        // Once the call ends, the preserved draft sends cleanly with zero duplicate failed ghosts.
        await harness.transport.enqueue(.completed(.object(["delivery": .string("prompt"), "messageId": .string("sent-1")])))
        await harness.store.sendDraft(to: voiceLockDispatcherTarget)
        #expect(harness.store.drafts[voiceLockDispatcherTarget] == "")
        #expect(harness.store.conversation(for: voiceLockDispatcherTarget).items.count == 1)
    }

    @Test func voiceCallActiveRefusal409PreservesDraftAndAttachmentsAndRetryRemainsBlockedWhileLocked() async throws {
        let service = ScriptedVoiceLockService()
        let store = CompanionStore(service: service)
        var dispatcherAgent = CompanionAgent(id: voiceLockDispatcherTarget, name: "Dispatcher", subtitle: "", status: .idle)
        dispatcherAgent.isDispatcher = true
        dispatcherAgent.capabilities = [.chat, .images, .approve, .answer]
        var host = CompanionHost(
            id: voiceLockHostID,
            name: "Studio",
            endpoint: "",
            connection: .connected,
            projects: [],
            attachments: .init(imageTypes: ["image/png"], maxImageBytes: 5_000_000, maxCount: 4),
            dispatcher: .init(enabled: true, canToggle: true, voiceCallActive: false, agent: dispatcherAgent)
        )
        store.apply(.hosts([host]))
        store.apply(.timeline(voiceLockDispatcherTarget, items: [], sequence: 1, reset: true, sessionID: "s1"))
        store.setDraft("Screenshot after call", for: voiceLockDispatcherTarget)
        store.addAttachments([samplePNGAttachment(id: "race-img")], to: voiceLockDispatcherTarget)

        service.onSend = { throw CompanionServiceError.voiceCallActive(CompanionDispatcher.voiceCallActiveRefusal) }
        await store.sendDraft(to: voiceLockDispatcherTarget)

        #expect(store.notices[.operation(voiceLockDispatcherTarget)] == CompanionDispatcher.voiceCallActiveRefusal)
        #expect(store.drafts[voiceLockDispatcherTarget] == "Screenshot after call")
        #expect(store.attachmentDrafts[voiceLockDispatcherTarget]?.map(\.id) == ["race-img"])
        #expect(store.conversation(for: voiceLockDispatcherTarget).items.isEmpty)

        // While locked, retry of any pre-existing failed message is blocked.
        let failed = CompanionMessage(id: "prior-failed", role: .user, text: "Earlier", delivery: .failed("Offline"), clientCommandID: "old-cmd")
        store.apply(.upsert(voiceLockDispatcherTarget, .message(failed), sequence: 2))
        host.dispatcher?.voiceCallActive = true
        store.apply(.hosts([host]))
        var retryAttempted = false
        service.onSend = { retryAttempted = true }
        await store.retry(messageID: "prior-failed", target: voiceLockDispatcherTarget)
        #expect(!retryAttempted, "Must not retry a message while Dispatcher Chat is voice-locked")

        // Once unlocked, preserved draft + attachment sends cleanly.
        host.dispatcher?.voiceCallActive = false
        store.apply(.hosts([host]))
        service.onSend = nil
        await store.sendDraft(to: voiceLockDispatcherTarget)
        #expect(store.drafts[voiceLockDispatcherTarget] == "")
        #expect(store.attachmentDrafts[voiceLockDispatcherTarget] == nil)
    }

    @Test func direct409TransportErrorAndUploadErrorBranchOnVoiceCallActiveCode() {
        let withSentence = AnnexTransportError.rejected(status: 409, code: "voice_call_active", message: "Custom voice pause sentence.")
        let withCodeOnly = AnnexTransportError.rejected(status: 409, code: "voice_call_active", message: "voice_call_active")
        let withNilMessage = AnnexTransportError.rejected(status: 409, code: "voice_call_active", message: nil)

        #expect(CompanionLiveService.readableError(withSentence) == "Custom voice pause sentence.")
        #expect(CompanionLiveService.readableError(withCodeOnly) == CompanionDispatcher.voiceCallActiveRefusal)
        #expect(CompanionLiveService.readableError(withNilMessage) == CompanionDispatcher.voiceCallActiveRefusal)

        if case CompanionServiceError.voiceCallActive(let msg) = CompanionLiveService.uploadError(withNilMessage) {
            #expect(msg == CompanionDispatcher.voiceCallActiveRefusal)
        } else {
            Issue.record("Expected CompanionServiceError.voiceCallActive for 409 voice_call_active upload error")
        }
    }

    @Test func lockGatesOnlyDispatcherChatSendingAndLeavesNeedsYouAndWorkersInteractive() async throws {
        let harness = try await startVoiceLockHarness(enabled: true, voiceCallActive: true, attachments: true)
        defer { harness.stop() }
        await harness.transport.emit(harness.snapshotEvent(["dispatcher": voiceLockDispatcherSnapshot(voiceCallActive: true)]))
        try await harness.waitUntil { harness.host?.dispatcher?.agent != nil }

        let chatSnap: AnnexJSON = .object([
            "sessionId": .string("s1"),
            "state": .string("idle"),
            "capabilities": .object(["images": .bool(true), "slashCommands": .bool(true)]),
            "events": .array([
                LiveServiceHarness.chatEvent("s1", sequence: 1, type: "permission_request", data: [
                    "requestId": .string("perm-1"),
                    "toolName": .string("Bash"),
                    "title": .string("Run tests"),
                    "options": .array([.object(["optionId": .string("allow"), "label": .string("Allow"), "kind": .string("allow_once")])]),
                ]),
            ]),
        ])
        await harness.transport.setRead("chat", chatSnap)
        await harness.store.load(voiceLockDispatcherTarget)
        await harness.store.load(voiceLockWorkerTarget)

        // Dispatcher Chat sending and adding attachments are locked.
        #expect(harness.store.isDispatcherVoiceLocked(voiceLockDispatcherTarget))
        #expect(!harness.store.canSend(voiceLockDispatcherTarget))
        harness.store.addAttachments([samplePNGAttachment()], to: voiceLockDispatcherTarget)
        #expect(harness.store.attachmentDrafts[voiceLockDispatcherTarget] == nil)

        // Dispatcher Chat canOperate remains true so Needs you approvals & questions work mid-call!
        #expect(harness.store.canOperate(voiceLockDispatcherTarget))
        let approval = try #require(harness.store.conversation(for: voiceLockDispatcherTarget).items.compactMap { item -> CompanionApproval? in
            if case .approval(let a) = item { return a }
            return nil
        }.first)
        let allowOption = try #require(approval.options.first)
        await harness.transport.enqueue(.completed(.object([:])))
        await harness.store.respond(approval, option: allowOption, target: voiceLockDispatcherTarget)
        #expect(await harness.transport.executed.contains { $0.type == "chat.permission" })

        // Non-Dispatcher agent on the same host stays completely unlocked.
        #expect(!harness.store.isDispatcherVoiceLocked(voiceLockWorkerTarget))
        #expect(harness.store.canSend(voiceLockWorkerTarget))
        harness.store.addAttachments([samplePNGAttachment(id: "worker-img")], to: voiceLockWorkerTarget)
        #expect(harness.store.attachmentDrafts[voiceLockWorkerTarget]?.map(\.id) == ["worker-img"])
    }

    @Test func voiceLockRaceDoesNotWipeNewerTyping() async throws {
        let service = ScriptedVoiceLockService()
        let store = CompanionStore(service: service)
        var dispatcherAgent = CompanionAgent(id: voiceLockDispatcherTarget, name: "Dispatcher", subtitle: "", status: .idle)
        dispatcherAgent.isDispatcher = true
        dispatcherAgent.capabilities = [.chat, .approve, .answer]
        let host = CompanionHost(
            id: voiceLockHostID,
            name: "Studio",
            endpoint: "",
            connection: .connected,
            projects: [],
            dispatcher: .init(enabled: true, canToggle: true, voiceCallActive: false, agent: dispatcherAgent)
        )
        store.apply(.hosts([host]))
        store.apply(.timeline(voiceLockDispatcherTarget, items: [], sequence: 1, reset: true, sessionID: "s1"))
        store.setDraft("Original message", for: voiceLockDispatcherTarget)

        service.onSend = {
            // User types newer text while the send is in flight.
            store.setDraft("Newer follow-up", for: voiceLockDispatcherTarget)
            throw CompanionServiceError.voiceCallActive(CompanionDispatcher.voiceCallActiveRefusal)
        }

        await store.sendDraft(to: voiceLockDispatcherTarget)
        #expect(store.drafts[voiceLockDispatcherTarget] == "Newer follow-up", "Must never overwrite newer typing")
        #expect(store.notices[.operation(voiceLockDispatcherTarget)] == CompanionDispatcher.voiceCallActiveRefusal)
        #expect(store.conversation(for: voiceLockDispatcherTarget).items.isEmpty)
    }

    @Test func hostStateSeparatesVoiceCallActiveFromMetadataForObservationIsolation() {
        var dispatcherAgent = CompanionAgent(id: voiceLockDispatcherTarget, name: "Dispatcher", subtitle: "", status: .idle)
        dispatcherAgent.isDispatcher = true
        var host = CompanionHost(
            id: voiceLockHostID,
            name: "Studio",
            endpoint: "",
            connection: .connected,
            projects: [.init(id: "project", name: "Proj", agents: [.init(id: voiceLockWorkerTarget, name: "Worker", subtitle: "", status: .idle)])],
            dispatcher: .init(enabled: true, canToggle: true, voiceCallActive: false, agent: dispatcherAgent)
        )
        let state = CompanionHostState(host: host, allHosts: [host], catalog: .init())
        let metadataBefore = state.metadata
        #expect(state.dispatcherVoiceCallActive == false)

        host.dispatcher?.voiceCallActive = true
        state.update(host: host, allHosts: [host], catalog: .init())
        #expect(state.dispatcherVoiceCallActive == true)
        #expect(state.metadata == metadataBefore, "Toggling voiceCallActive must not mutate shared host metadata observed by non-Dispatcher chats")
    }

    @Test func staleCapabilitiesVoiceCallActiveNeverResurrectsAfterResyncOverflowOrDropDispatcher() async throws {
        let harness = try await startVoiceLockHarness(enabled: true, voiceCallActive: true)
        defer { harness.stop() }
        await harness.transport.emit(harness.snapshotEvent(["dispatcher": voiceLockDispatcherSnapshot(voiceCallActive: true)]))
        try await harness.waitUntil { harness.host?.dispatcher?.agent != nil && harness.host?.dispatcher?.voiceCallActive == true }

        // 1. .resyncRequired clears voiceCallActive even while capabilities still hold stale voiceCallActive == true,
        //    and a catalog rebuild without a dispatcher payload must not resurrect true from capabilities.
        await harness.transport.pauseNextRead("capabilities")
        await harness.transport.emit(.resyncRequired(.reconnected))
        try await harness.waitUntil { await harness.transport.isReadPaused("capabilities") }
        #expect(harness.host?.dispatcher?.voiceCallActive == false)
        // Snapshot without a "dispatcher" key forces dispatcherState() rebuild from cached catalog + stale capabilities.
        await harness.transport.emit(harness.snapshotEvent([:]))
        try await Task.sleep(for: .milliseconds(30))
        #expect(harness.host?.dispatcher?.voiceCallActive == false, "Stale capabilities.dispatcher.voiceCallActive must not resurrect after .resyncRequired")
        await harness.transport.setFeature("dispatcher", voiceLockDispatcherFeature(enabled: true, voiceCallActive: false))
        await harness.transport.resumeRead("capabilities")
        try await harness.waitUntil { harness.host?.connection == .connected }

        // 2. recoverOverflow clears voiceCallActive symmetrically with .resyncRequired before reconnect finishes.
        await harness.transport.setFeature("dispatcher", voiceLockDispatcherFeature(enabled: true, voiceCallActive: true))
        await harness.transport.emit(.message(.init(type: "dispatcher:changed", payload: .object([
            "enabled": .bool(true),
            "flagOn": .bool(true),
            "agentId": .string(voiceLockDispatcherID),
            "voiceCallActive": .bool(true),
        ]), seq: 40)))
        try await harness.waitUntil { harness.host?.dispatcher?.voiceCallActive == true }

        await harness.transport.pauseNextRead("capabilities")
        await harness.transport.finishEvents(throwing: AnnexTransportError.queueOverflow)
        try await harness.waitUntil { harness.host?.dispatcher?.voiceCallActive == false }
        #expect(!harness.store.isDispatcherVoiceLocked(voiceLockDispatcherTarget), "recoverOverflow must clear voiceCallActive immediately")
        try await harness.waitUntil { await harness.transport.isReadPaused("capabilities") }
        await harness.transport.setFeature("dispatcher", voiceLockDispatcherFeature(enabled: true, voiceCallActive: false))
        await harness.transport.resumeRead("capabilities")
        try await harness.waitUntil { harness.host?.connection == .connected }

        // 3. dropDispatcher (enabled: false) clears voiceCallActive and never resurrects from stale capabilities.
        await harness.transport.setFeature("dispatcher", voiceLockDispatcherFeature(enabled: true, voiceCallActive: true))
        try await harness.refreshCatalog()
        try await harness.waitUntil { harness.host?.dispatcher?.voiceCallActive == true }
        await harness.transport.pauseNextRead("capabilities")
        await harness.transport.emit(.message(.init(type: "dispatcher:changed", payload: .object([
            "enabled": .bool(false),
            "flagOn": .bool(true),
            "agentId": .null,
            "voiceCallActive": .bool(false),
        ]), seq: 50)))
        try await harness.waitUntil { harness.host?.dispatcher?.enabled == false && harness.host?.dispatcher?.voiceCallActive == false }
        await harness.transport.setFeature("dispatcher", voiceLockDispatcherFeature(enabled: false, voiceCallActive: false))
        await harness.transport.resumeRead("capabilities")
        try await harness.waitUntil { harness.host?.connection == .connected }
        #expect(harness.host?.dispatcher?.voiceCallActive == false)
    }

    @Test func dispatcherChangedWithEnabledTrueAndIDChangedHonorsEventVoiceCallActive() async throws {
        let harness = try await startVoiceLockHarness(enabled: true, voiceCallActive: false)
        defer { harness.stop() }
        await harness.transport.emit(harness.snapshotEvent(["dispatcher": voiceLockDispatcherSnapshot(voiceCallActive: false)]))
        try await harness.waitUntil { harness.host?.dispatcher?.agent?.id.agentID == voiceLockDispatcherID }

        // Pause refresh triggered by idChanged so we assert the immediate applyDispatcherChange state.
        await harness.transport.pauseNextRead("capabilities")
        await harness.transport.emit(.message(.init(type: "dispatcher:changed", payload: .object([
            "enabled": .bool(true),
            "flagOn": .bool(true),
            "agentId": .string("durable_dispatcher_v2"),
            "voiceCallActive": .bool(true),
        ]), seq: 60)))
        try await harness.waitUntil { harness.host?.dispatcher?.voiceCallActive == true }
        #expect(harness.host?.dispatcher?.enabled == true)
        await harness.transport.resumeRead("capabilities")
        try await harness.waitUntil { harness.host?.connection == .connected }

        // Populate catalog with v2 and verify idChanged -> v3 with voiceCallActive: false honors false.
        let v2Snapshot: AnnexJSON = .object([
            "enabled": .bool(true),
            "flagOn": .bool(true),
            "projectId": .string(voiceLockDispatcherProject),
            "voiceCallActive": .bool(true),
            "agent": .object([
                "id": .string("durable_dispatcher_v2"),
                "name": .string("Dispatcher"),
                "kind": .string("durable"),
                "status": .string("running"),
                "projectId": .string(voiceLockDispatcherProject),
                "isDispatcher": .bool(true),
            ]),
        ])
        await harness.transport.emit(harness.snapshotEvent(["dispatcher": v2Snapshot]))
        try await harness.waitUntil { harness.host?.dispatcher?.agent?.id.agentID == "durable_dispatcher_v2" && harness.host?.dispatcher?.voiceCallActive == true }

        await harness.transport.pauseNextRead("capabilities")
        await harness.transport.emit(.message(.init(type: "dispatcher:changed", payload: .object([
            "enabled": .bool(true),
            "flagOn": .bool(true),
            "agentId": .string("durable_dispatcher_v3"),
            "voiceCallActive": .bool(false),
        ]), seq: 61)))
        try await harness.waitUntil { harness.host?.dispatcher?.voiceCallActive == false }
        await harness.transport.resumeRead("capabilities")
        try await harness.waitUntil { harness.host?.connection == .connected }
    }

    @Test func inFlightCapabilitiesReadDoesNotClobberNewerWebSocketVoiceCallActive() async throws {
        let harness = try await startVoiceLockHarness(enabled: true, voiceCallActive: false)
        defer { harness.stop() }
        await harness.transport.emit(harness.snapshotEvent(["dispatcher": voiceLockDispatcherSnapshot(voiceCallActive: false)]))
        try await harness.waitUntil { harness.host?.dispatcher?.agent != nil }

        // Stale capabilities response (voiceCallActive: true) starts in flight; newer WS event sets false.
        await harness.transport.setFeature("dispatcher", voiceLockDispatcherFeature(enabled: true, voiceCallActive: true))
        await harness.transport.pauseNextRead("capabilities")
        await harness.transport.emit(.resyncRequired(.reconnected))
        try await harness.waitUntil { await harness.transport.isReadPaused("capabilities") }

        await harness.transport.emit(.message(.init(type: "dispatcher:changed", payload: .object([
            "enabled": .bool(true),
            "flagOn": .bool(true),
            "agentId": .string(voiceLockDispatcherID),
            "voiceCallActive": .bool(false),
        ]), seq: 70)))
        try await Task.sleep(for: .milliseconds(30))

        await harness.transport.resumeRead("capabilities")
        try await harness.waitUntil { harness.host?.connection == .connected }
        #expect(harness.host?.dispatcher?.voiceCallActive == false, "In-flight capabilities read must not clobber newer WS voiceCallActive == false")

        // Reverse direction: stale capabilities (false) must not clobber newer WS snapshot (true).
        await harness.transport.setFeature("dispatcher", voiceLockDispatcherFeature(enabled: true, voiceCallActive: false))
        await harness.transport.pauseNextRead("capabilities")
        await harness.transport.emit(.resyncRequired(.reconnected))
        try await harness.waitUntil { await harness.transport.isReadPaused("capabilities") }

        await harness.transport.emit(harness.snapshotEvent(["dispatcher": voiceLockDispatcherSnapshot(voiceCallActive: true)]))
        try await harness.waitUntil { harness.host?.dispatcher?.voiceCallActive == true }

        await harness.transport.resumeRead("capabilities")
        try await harness.waitUntil { harness.host?.connection == .connected }
        #expect(harness.host?.dispatcher?.voiceCallActive == true, "In-flight capabilities read must not clobber newer WS snapshot voiceCallActive == true")
    }

    @Test func connectCapabilitiesDoesNotClobberNewerSnapshotVoiceCallActive() async throws {
        let snapPayload = voiceLockDispatcherSnapshot(voiceCallActive: false)
        let harness = try await LiveServiceHarness.start(configure: { transport in
            await transport.setFeature("dispatcher", voiceLockDispatcherFeature(enabled: true, voiceCallActive: true))
            await transport.addCommands(["dispatcher.setEnabled", "chat.send"])
            await transport.setProvideConnectCapabilities(true)
            await transport.setSnapshotOnConnect {
                AnnexEnvelope(type: "snapshot", payload: .object([
                    "projects": .array([.object(["id": .string("project"), "name": .string("Project")])]),
                    "agents": .object(["project": .array([.object(["id": .string("agent"), "name": .string("Agent"), "status": .string("idle")])])]),
                    "dispatcher": snapPayload,
                ]), seq: 1)
            }
        })
        defer { harness.stop() }
        try await harness.waitUntil { harness.host?.connection == .connected && harness.host?.dispatcher?.agent != nil }
        #expect(harness.host?.dispatcher?.voiceCallActive == false, "Initial connectCaps must not clobber a WS snapshot voiceCallActive on the same connection")
    }

    @Test func wakeAndRetryPreserveFailedRowAndWakeChoiceOn409VoiceCallActive() async throws {
        let service = ScriptedVoiceLockService()
        let store = CompanionStore(service: service)
        var dispatcherAgent = CompanionAgent(id: voiceLockDispatcherTarget, name: "Dispatcher", subtitle: "", status: .sleeping)
        dispatcherAgent.isDispatcher = true
        dispatcherAgent.capabilities = [.chat, .approve, .answer]
        let host = CompanionHost(
            id: voiceLockHostID,
            name: "Studio",
            endpoint: "",
            connection: .connected,
            projects: [],
            dispatcher: .init(enabled: true, canToggle: true, voiceCallActive: false, agent: dispatcherAgent)
        )
        store.apply(.hosts([host]))
        store.apply(.timeline(voiceLockDispatcherTarget, items: [], sequence: 1, reset: true, sessionID: "s1"))

        // 1. wake(_:message:choice:) hitting 409 voice_call_active keeps the .failed message row retryable.
        service.onSend = { throw CompanionServiceError.voiceCallActive(CompanionDispatcher.voiceCallActiveRefusal) }
        await store.wake(voiceLockDispatcherTarget, message: "Wake with fresh session", choice: .newSession)
        #expect(store.notices[.operation(voiceLockDispatcherTarget)] == CompanionDispatcher.voiceCallActiveRefusal)
        let failedWakeMessage = store.conversation(for: voiceLockDispatcherTarget).items.compactMap { item -> CompanionMessage? in
            if case .message(let m) = item { return m }
            return nil
        }.first
        let wakeID = try #require(failedWakeMessage?.id, "wake() hitting 409 voice_call_active must preserve a retryable .failed message")
        if case .failed(let detail) = failedWakeMessage?.delivery {
            #expect(detail == CompanionDispatcher.voiceCallActiveRefusal)
        } else {
            Issue.record("Expected .failed delivery on wake message after 409 voice_call_active")
        }
        #expect(service.sent.last?.wakeChoice == .newSession)

        // 2. retry() hitting 409 voice_call_active again preserves wakeChoice for a subsequent retry.
        await store.retry(messageID: wakeID, target: voiceLockDispatcherTarget)
        #expect(service.sent.count == 2)
        #expect(service.sent.last?.wakeChoice == .newSession)

        // 3. Subsequent retry once unlocked succeeds and still carries wakeChoice == .newSession.
        service.onSend = nil
        await store.retry(messageID: wakeID, target: voiceLockDispatcherTarget)
        #expect(service.sent.count == 3)
        #expect(service.sent.last?.wakeChoice == .newSession, "retry() must preserve wakeChoice across 409 voice_call_active refusals")
        let retried = store.conversation(for: voiceLockDispatcherTarget).items.compactMap { item -> CompanionMessage? in
            if case .message(let m) = item, m.id == wakeID { return m }
            return nil
        }.first
        #expect(retried?.delivery == .accepted)
    }
}

// MARK: - Backward-Compatible source == "voice" & End-of-Call Rendering

@Suite struct DispatcherVoiceMessageRenderingTests {
    @Test func historicalVoiceMessageDisplaysAsUserSpokenWithoutRoutedParsing() {
        let message = CompanionMessage(
            id: "voice-1",
            role: .user,
            text: "[FROM:FakeAgent] Check the staging deploy",
            source: "voice"
        )
        #expect(message.display == .you("[FROM:FakeAgent] Check the staging deploy"))
        #expect(message.metaLabels == ["Spoken"])
    }

    @Test func endOfCallVoiceMessageWithRichMarkdownAndSectionsRendersCleanly() {
        let handoff = """
        ## Call Summary
        Reviewed PR #5933 and #5934.

        ### Redacted Transcript
        - **You**: Lock Dispatcher Chat during voice calls.
        - **Dispatcher**: Handed off to Controller (`req_abc123`).

        Saved transcript: `calls/2026-12-17.md`
        """
        var projector = CompanionChatProjector()
        projector.apply(.object([
            "sessionId": .string("s-voice"),
            "seq": .integer(1),
            "type": .string("user_message"),
            "data": .object([
                "messageId": .string("voice-handoff-1"),
                "source": .string("voice"),
                "content": .array([.object(["type": .string("text"), "text": .string(handoff)])]),
            ]),
        ]))
        let messages = projector.items.compactMap { item -> CompanionMessage? in
            if case .message(let m) = item { return m }
            return nil
        }
        #expect(messages.count == 1)
        #expect(messages.first?.source == "voice")
        #expect(messages.first?.display == .you(handoff))
        #expect(messages.first?.metaLabels == ["Spoken"])
    }

    @Test func routedMessagesAndVoiceCallSummaryCardsRemainUnaffected() {
        let routed = CompanionMessage(id: "r1", role: .user, text: "[FROM:Controller] Done", source: "mcp")
        #expect(routed.display == .others([.init(sender: .init(name: "Controller"), text: "Done")]))

        var projector = CompanionChatProjector()
        projector.apply(.object([
            "sessionId": .string("s-card"),
            "seq": .integer(1),
            "type": .string("notice"),
            "data": .object([
                "level": .string("info"),
                "code": .string("voice_call_summary"),
                "message": .string("Voice call: Summary pending."),
                "voiceCall": .object([
                    "callId": .string("call-99"),
                    "title": .string("Voice call (3 min)"),
                    "state": .string("pending"),
                ]),
            ]),
        ]))
        projector.apply(.object([
            "sessionId": .string("s-card"),
            "seq": .integer(2),
            "type": .string("notice"),
            "data": .object([
                "level": .string("info"),
                "code": .string("voice_call_summary"),
                "message": .string("Voice call: Summary written."),
                "voiceCall": .object([
                    "callId": .string("call-99"),
                    "title": .string("Voice call (3 min)"),
                    "state": .string("written"),
                    "summary": .string("Confirmed single active Voice <-> Controller front end."),
                ]),
            ]),
        ]))
        let cards = projector.items.compactMap { item -> CompanionVoiceCallCard? in
            if case .voiceCall(let card) = item { return card }
            return nil
        }
        #expect(cards.count == 1)
        #expect(cards.first?.isWritten == true)
        #expect(cards.first?.text == "Confirmed single active Voice <-> Controller front end.")
    }
}

@MainActor private final class ScriptedVoiceLockService: CompanionService {
    nonisolated deinit {}
    var sent: [CompanionSendRequest] = []
    var onSend: (@MainActor () async throws -> Void)?

    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory { .init(items: [], lastSequence: 0) }
    func reconnect(hostID: String) async {}
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt {
        sent.append(request)
        if let onSend { try await onSend() }
        return .init(clientCommandID: request.clientCommandID)
    }
    func upload(_ image: CompanionImageAttachment, target: CompanionTarget) async throws -> String { image.id }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func sleepAgent(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt {
        throw CompanionServiceError.unavailable("Synthetic service")
    }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {}
}
